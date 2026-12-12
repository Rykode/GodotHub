//! Three-way merge of Godot text resources (`.tscn` / `.tres`) for a conflicted merge.
//!
//! The result starts as a copy of "ours" (so its layout is kept) and takes over what "theirs" changed relative to
//! the common base. Values are compared as normalised text (`scene_diff`): `ExtResource` ids are compared by path
//! and `SubResource` ids by a pairing of the sub resources of all three sides, so renumbering is never a conflict.
//! Text taken from "theirs" is rewritten into the id space of the result before it is written.
//!
//! Conflicts: a property both sides changed to different values, a node both sides added with different content,
//! a node one side deleted and the other edited, header fields, and connection attributes. Everything else merges
//! on its own. Renames and moves are not tracked: they are a delete plus an add.
//!
//! The same [`merge_docs`] runs for the preview and for the apply step; apply refuses to write when a conflict has
//! no resolution, and never writes text that does not parse back into the merged model.

use std::collections::{HashMap, HashSet};
use std::path::{Component, Path};

use serde::{Deserialize, Serialize};

use crate::godot_text::{self, ExtRes, GodotDoc, Node, Props, SecKind, SecRef, SubRes};
use crate::scene_diff::{
    self, content_hash, display, empty_like, node_key, node_signature, normalise, parse_ref, prop_map, ConnChange, Ctx, Mode,
    NodeChange, ResChange,
};

fn clip_text(s: String, max: usize) -> String {
    if s.chars().count() > max {
        let cut: String = s.chars().take(max).collect();
        format!("{cut}…")
    } else {
        s
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ConflictKind {
    /// A property (or type, instance) of a node both sides changed.
    Property,
    /// A whole node: added on both sides differently, or deleted on one side and edited on the other.
    Node,
    SubResource,
    /// A property in the `[resource]` body of a `.tres`.
    Resource,
    Header,
    Connection,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NodeConflict {
    /// Node path (`.`, `Child`, `Child/Grand`), `sub:<id>`, `resource`, `header` or `connection:<...>`.
    pub path: String,
    /// The property; `None` for a whole node or connection. `@type` and `@instance` are the node's own attributes.
    pub key: Option<String>,
    pub kind: ConflictKind,
    /// Readable values (resource ids shown as paths, clipped). `None` is "not set" or, for a whole node, "deleted".
    pub ours: Option<String>,
    pub theirs: Option<String>,
    pub base: Option<String>,
    /// Source text of the value in the id space of the result: what a choice writes, and what a custom edit starts from.
    pub ours_raw: Option<String>,
    pub theirs_raw: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct SceneMerge {
    /// What the merge takes over from "theirs" without asking, as a diff against "ours".
    pub auto_resolved: Vec<NodeChange>,
    pub auto_resources: Vec<ResChange>,
    pub auto_connections: Vec<ConnChange>,
    pub conflicts: Vec<NodeConflict>,
    /// Set when the file cannot be merged by node: the caller uses the text conflict editor.
    pub fallback_reason: Option<String>,
}

impl SceneMerge {
    pub fn fallback(reason: impl Into<String>) -> Self {
        SceneMerge { fallback_reason: Some(reason.into()), ..Default::default() }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum MergeChoice {
    Ours,
    Theirs,
    Custom,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Resolution {
    pub path: String,
    pub key: Option<String>,
    pub choice: MergeChoice,
    /// The value for [`MergeChoice::Custom`] (properties only).
    pub custom: Option<String>,
}

// ---------------------------------------------------------------------------------------------------------
// reference rewriting

/// Calls `f(is_ext, id)` for every `ExtResource(..)` / `SubResource(..)` reference outside string literals and
/// replaces the id when it returns one.
fn rewrite_refs(value: &str, f: &mut dyn FnMut(bool, &str) -> Option<String>) -> String {
    let chars: Vec<char> = value.chars().collect();
    let mut out = String::with_capacity(value.len());
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if c == '"' {
            out.push(c);
            i += 1;
            while i < chars.len() {
                let d = chars[i];
                out.push(d);
                i += 1;
                if d == '\\' && i < chars.len() {
                    out.push(chars[i]);
                    i += 1;
                } else if d == '"' {
                    break;
                }
            }
            continue;
        }
        if c.is_alphabetic() || c == '_' {
            let start = i;
            while i < chars.len() && (chars[i].is_alphanumeric() || chars[i] == '_') {
                i += 1;
            }
            let word: String = chars[start..i].iter().collect();
            if word == "ExtResource" || word == "SubResource" {
                if let Some((id, next)) = parse_ref(&chars, i) {
                    let quoted = chars[i..next].contains(&'"');
                    if let Some(new_id) = f(word == "ExtResource", &id) {
                        let quote = quoted || !new_id.chars().all(|c| c.is_ascii_digit());
                        if quote {
                            out.push_str(&format!("{word}(\"{new_id}\")"));
                        } else {
                            out.push_str(&format!("{word}({new_id})"));
                        }
                        i = next;
                        continue;
                    }
                }
            }
            out.push_str(&word);
            continue;
        }
        out.push(c);
        i += 1;
    }
    out
}

fn fresh_id(used: &HashSet<String>, want: &str) -> String {
    if !used.contains(want) {
        return want.to_string();
    }
    if !want.is_empty() && want.chars().all(|c| c.is_ascii_digit()) {
        let max = used.iter().filter_map(|s| s.parse::<u64>().ok()).max().unwrap_or(0);
        return (max + 1).to_string();
    }
    let mut n = 2;
    loop {
        let candidate = format!("{want}_{n}");
        if !used.contains(&candidate) {
            return candidate;
        }
        n += 1;
    }
}

/// Moves text from "theirs" into the id space of the result. Resources of "theirs" that the result does not have
/// are created on first use.
struct Remap<'a> {
    theirs: &'a GodotDoc,
    ours_ext_by_path: HashMap<String, String>,
    ext_map: HashMap<String, String>,
    sub_map: HashMap<String, String>,
    used_ext: HashSet<String>,
    used_sub: HashSet<String>,
    new_ext: Vec<ExtRes>,
    new_sub: Vec<SubRes>,
}

impl<'a> Remap<'a> {
    fn new(ours: &GodotDoc, theirs: &'a GodotDoc) -> Self {
        let mut ours_ext_by_path = HashMap::new();
        for e in &ours.ext_resources {
            ours_ext_by_path.entry(e.path.clone()).or_insert_with(|| e.id.clone());
        }
        Remap {
            theirs,
            ours_ext_by_path,
            ext_map: HashMap::new(),
            sub_map: HashMap::new(),
            used_ext: ours.ext_resources.iter().map(|e| e.id.clone()).collect(),
            used_sub: ours.sub_resources.iter().map(|s| s.id.clone()).collect(),
            new_ext: Vec::new(),
            new_sub: Vec::new(),
        }
    }

    fn ext(&mut self, id: &str) -> Option<String> {
        if let Some(m) = self.ext_map.get(id) {
            return Some(m.clone());
        }
        let theirs = self.theirs;
        let e = theirs.ext_resources.iter().find(|e| e.id == id)?;
        let new_id = match self.ours_ext_by_path.get(&e.path) {
            Some(existing) => existing.clone(),
            None => {
                let new_id = fresh_id(&self.used_ext, &e.id);
                self.used_ext.insert(new_id.clone());
                let mut copy = e.clone();
                copy.id = new_id.clone();
                self.ours_ext_by_path.insert(e.path.clone(), new_id.clone());
                self.new_ext.push(copy);
                new_id
            }
        };
        self.ext_map.insert(id.to_string(), new_id.clone());
        Some(new_id)
    }

    fn sub(&mut self, id: &str) -> Option<String> {
        if let Some(m) = self.sub_map.get(id) {
            return Some(m.clone());
        }
        let theirs = self.theirs;
        let s = theirs.sub_resources.iter().find(|s| s.id == id)?;
        let new_id = fresh_id(&self.used_sub, &s.id);
        self.used_sub.insert(new_id.clone());
        // Registered before its own properties are rewritten, so a reference cycle ends here.
        self.sub_map.insert(id.to_string(), new_id.clone());
        let props: Props = s.props.iter().map(|(k, v)| (k.clone(), self.value(v))).collect();
        let mut copy = s.clone();
        copy.id = new_id.clone();
        copy.props = props;
        self.new_sub.push(copy);
        Some(new_id)
    }

    fn value(&mut self, v: &str) -> String {
        let mut f = |is_ext: bool, id: &str| if is_ext { self.ext(id) } else { self.sub(id) };
        rewrite_refs(v, &mut f)
    }
}

/// Every resource id the document refers to.
fn collect_refs(doc: &GodotDoc, extra_subs: &[SubRes]) -> (HashSet<String>, HashSet<String>) {
    let mut ext = HashSet::new();
    let mut sub = HashSet::new();
    let scan = |v: &str, ext: &mut HashSet<String>, sub: &mut HashSet<String>| {
        rewrite_refs(v, &mut |is_ext, id| {
            if is_ext {
                ext.insert(id.to_string());
            } else {
                sub.insert(id.to_string());
            }
            None
        });
    };
    for n in &doc.nodes {
        if let Some(i) = &n.instance {
            scan(i, &mut ext, &mut sub);
        }
        for (_, v) in &n.props {
            scan(v, &mut ext, &mut sub);
        }
    }
    for s in &doc.sub_resources {
        for (_, v) in &s.props {
            scan(v, &mut ext, &mut sub);
        }
    }
    if let Some(r) = &doc.resource {
        for (_, v) in &r.props {
            scan(v, &mut ext, &mut sub);
        }
    }
    for c in &doc.connections {
        if let Some(b) = &c.binds {
            scan(b, &mut ext, &mut sub);
        }
    }
    // Sub resources that are only reachable through other, not yet added ones.
    loop {
        let before = (ext.len(), sub.len());
        for s in extra_subs {
            if sub.contains(&s.id) {
                for (_, v) in &s.props {
                    scan(v, &mut ext, &mut sub);
                }
            }
        }
        if (ext.len(), sub.len()) == before {
            break;
        }
    }
    (ext, sub)
}

// ---------------------------------------------------------------------------------------------------------
// layout editing: `doc.layout` decides what `serialize` writes

fn rank(kind: SecKind) -> u8 {
    match kind {
        SecKind::Ext => 0,
        SecKind::Sub => 1,
        SecKind::Resource => 2,
        SecKind::Node => 3,
        SecKind::Conn => 4,
        SecKind::Editable => 5,
        SecKind::Other => 6,
    }
}

fn within_gap(doc: &GodotDoc, kind: SecKind) -> usize {
    for w in doc.layout.windows(2) {
        if w[0].kind == kind && w[1].kind == kind {
            return w[0].gap;
        }
    }
    match kind {
        SecKind::Ext | SecKind::Conn | SecKind::Editable => 0,
        _ => 1,
    }
}

/// Registers the section `(kind, idx)` that was just put into its vector.
fn layout_insert(doc: &mut GodotDoc, kind: SecKind, idx: usize) {
    for r in doc.layout.iter_mut() {
        if r.kind == kind && r.idx >= idx {
            r.idx += 1;
        }
    }
    let after = doc.layout.iter().position(|r| r.kind == kind && idx > 0 && r.idx == idx - 1);
    let before = doc.layout.iter().position(|r| r.kind == kind && r.idx == idx + 1);
    let gap_inside = within_gap(doc, kind);
    let (pos, gap) = if let Some(p) = after {
        let e = doc.layout[p];
        let next_same = doc.layout.get(p + 1).is_some_and(|n| n.kind == kind);
        let gap = e.gap;
        if !next_same {
            doc.layout[p].gap = gap_inside;
        }
        (p + 1, gap)
    } else if let Some(p) = before {
        (p, gap_inside)
    } else {
        // First section of its kind: after the last section that normally comes before it.
        match doc.layout.iter().rposition(|r| rank(r.kind) < rank(kind)) {
            Some(p) => {
                let gap = doc.layout[p].gap;
                if gap == 0 {
                    doc.layout[p].gap = 1;
                }
                (p + 1, gap)
            }
            None => (0, 1),
        }
    };
    doc.layout.insert(pos, SecRef { kind, idx, gap });
}

/// Unregisters the section `(kind, idx)`; the caller removes it from its vector.
fn layout_remove(doc: &mut GodotDoc, kind: SecKind, idx: usize) {
    if let Some(p) = doc.layout.iter().position(|r| r.kind == kind && r.idx == idx) {
        let gone = doc.layout.remove(p);
        let prev_same = p > 0 && doc.layout[p - 1].kind == kind;
        let next_same = doc.layout.get(p).is_some_and(|n| n.kind == kind);
        if prev_same && !next_same {
            doc.layout[p - 1].gap = gone.gap;
        }
    }
    for r in doc.layout.iter_mut() {
        if r.kind == kind && r.idx > idx {
            r.idx -= 1;
        }
    }
}

fn add_ext(doc: &mut GodotDoc, e: ExtRes) {
    doc.ext_resources.push(e);
    layout_insert(doc, SecKind::Ext, doc.ext_resources.len() - 1);
}

fn add_sub(doc: &mut GodotDoc, s: SubRes) {
    doc.sub_resources.push(s);
    layout_insert(doc, SecKind::Sub, doc.sub_resources.len() - 1);
}

fn add_node_at(doc: &mut GodotDoc, at: usize, n: Node) {
    doc.nodes.insert(at, n);
    layout_insert(doc, SecKind::Node, at);
}

fn drop_node(doc: &mut GodotDoc, idx: usize) {
    layout_remove(doc, SecKind::Node, idx);
    doc.nodes.remove(idx);
}

fn add_conn(doc: &mut GodotDoc, c: godot_text::Connection) {
    doc.connections.push(c);
    layout_insert(doc, SecKind::Conn, doc.connections.len() - 1);
}

fn drop_conn(doc: &mut GodotDoc, idx: usize) {
    layout_remove(doc, SecKind::Conn, idx);
    doc.connections.remove(idx);
}

fn add_editable(doc: &mut GodotDoc, path: String) {
    doc.editable.push(path);
    doc.editable_meta.push(Default::default());
    layout_insert(doc, SecKind::Editable, doc.editable.len() - 1);
}

fn drop_editable(doc: &mut GodotDoc, idx: usize) {
    layout_remove(doc, SecKind::Editable, idx);
    doc.editable.remove(idx);
    doc.editable_meta.remove(idx);
}

// ---------------------------------------------------------------------------------------------------------
// sub resource matching

struct SubKey<'a> {
    id: &'a str,
    ty: &'a str,
    hash: u64,
}

fn sub_keys<'a>(doc: &'a GodotDoc, ctx: &Ctx) -> Vec<SubKey<'a>> {
    doc.sub_resources
        .iter()
        .map(|s| SubKey { id: &s.id, ty: &s.type_, hash: content_hash(&s.type_, &s.props, ctx) })
        .collect()
}

/// Pairs sub resources of two sides: same id and content, same content, (`loose`) same id and type, then the only
/// two left of one type. Returns `(a, b)` index pairs.
fn pair_tiers(a: &[SubKey], b: &[SubKey], loose: bool) -> Vec<(usize, usize)> {
    let mut used_a = vec![false; a.len()];
    let mut used_b = vec![false; b.len()];
    let mut pairs = Vec::new();
    let take = |i: usize, j: usize, ua: &mut Vec<bool>, ub: &mut Vec<bool>, pairs: &mut Vec<(usize, usize)>| {
        ua[i] = true;
        ub[j] = true;
        pairs.push((i, j));
    };
    for i in 0..a.len() {
        if let Some(j) = (0..b.len()).find(|&j| !used_b[j] && b[j].id == a[i].id && b[j].hash == a[i].hash) {
            take(i, j, &mut used_a, &mut used_b, &mut pairs);
        }
    }
    for i in 0..a.len() {
        if used_a[i] {
            continue;
        }
        if let Some(j) = (0..b.len()).find(|&j| !used_b[j] && b[j].hash == a[i].hash) {
            take(i, j, &mut used_a, &mut used_b, &mut pairs);
        }
    }
    if loose {
        for i in 0..a.len() {
            if used_a[i] {
                continue;
            }
            if let Some(j) = (0..b.len()).find(|&j| !used_b[j] && b[j].id == a[i].id && b[j].ty == a[i].ty) {
                take(i, j, &mut used_a, &mut used_b, &mut pairs);
            }
        }
        for i in 0..a.len() {
            if used_a[i] {
                continue;
            }
            let same_a = (0..a.len()).filter(|&x| !used_a[x] && a[x].ty == a[i].ty).count();
            let cands: Vec<usize> = (0..b.len()).filter(|&j| !used_b[j] && b[j].ty == a[i].ty).collect();
            if same_a == 1 && cands.len() == 1 {
                take(i, cands[0], &mut used_a, &mut used_b, &mut pairs);
            }
        }
    }
    pairs
}

struct SubMatch {
    /// base index -> index on the other side
    b_o: Vec<Option<usize>>,
    b_t: Vec<Option<usize>>,
    /// ours index -> theirs index, for sub resources neither paired with the base
    o_t: Vec<(usize, usize)>,
}

/// Pairs the sub resources of the three sides and gives every group one canonical key, so that
/// `SubResource("a")` and `SubResource("b")` compare equal when they are the same resource.
fn match_subs(base: &GodotDoc, cb: &mut Ctx, ours: &GodotDoc, co: &mut Ctx, theirs: &GodotDoc, ct: &mut Ctx) -> SubMatch {
    let (kb, ko, kt) = (sub_keys(base, cb), sub_keys(ours, co), sub_keys(theirs, ct));
    let mut b_o = vec![None; base.sub_resources.len()];
    let mut b_t = vec![None; base.sub_resources.len()];
    let mut o_in_base = vec![false; ours.sub_resources.len()];
    let mut t_in_base = vec![false; theirs.sub_resources.len()];
    for (b, o) in pair_tiers(&kb, &ko, true) {
        b_o[b] = Some(o);
        o_in_base[o] = true;
    }
    for (b, t) in pair_tiers(&kb, &kt, true) {
        b_t[b] = Some(t);
        t_in_base[t] = true;
    }
    let rest_o: Vec<usize> = (0..ours.sub_resources.len()).filter(|&i| !o_in_base[i]).collect();
    let rest_t: Vec<usize> = (0..theirs.sub_resources.len()).filter(|&i| !t_in_base[i]).collect();
    let sub_o: Vec<SubKey> = rest_o.iter().map(|&i| SubKey { id: ko[i].id, ty: ko[i].ty, hash: ko[i].hash }).collect();
    let sub_t: Vec<SubKey> = rest_t.iter().map(|&i| SubKey { id: kt[i].id, ty: kt[i].ty, hash: kt[i].hash }).collect();
    let o_t: Vec<(usize, usize)> = pair_tiers(&sub_o, &sub_t, false).into_iter().map(|(a, b)| (rest_o[a], rest_t[b])).collect();

    let mut canon_b = vec![String::new(); base.sub_resources.len()];
    let mut canon_o = vec![String::new(); ours.sub_resources.len()];
    let mut canon_t = vec![String::new(); theirs.sub_resources.len()];
    for b in 0..base.sub_resources.len() {
        let key = format!("b{b}");
        canon_b[b] = key.clone();
        if let Some(o) = b_o[b] {
            canon_o[o] = key.clone();
        }
        if let Some(t) = b_t[b] {
            canon_t[t] = key;
        }
    }
    for (n, &(o, t)) in o_t.iter().enumerate() {
        let key = format!("x{n}");
        canon_o[o] = key.clone();
        canon_t[t] = key;
    }
    for (i, c) in canon_o.iter_mut().enumerate() {
        if c.is_empty() {
            *c = format!("o{i}");
        }
    }
    for (i, c) in canon_t.iter_mut().enumerate() {
        if c.is_empty() {
            *c = format!("t{i}");
        }
    }
    let apply = |ctx: &mut Ctx, doc: &GodotDoc, canon: &[String]| {
        for (s, c) in doc.sub_resources.iter().zip(canon) {
            if let Some(e) = ctx.sub.get_mut(s.id.as_str()) {
                e.1 = c.clone();
            }
        }
    };
    apply(cb, base, &canon_b);
    apply(co, ours, &canon_o);
    apply(ct, theirs, &canon_t);
    SubMatch { b_o, b_t, o_t }
}

// ---------------------------------------------------------------------------------------------------------
// merge engine

enum Pick {
    Ours,
    Theirs,
    Custom(String),
}

enum Out {
    Ours,
    Theirs,
    Conflict,
}

fn three_way(base: Option<&str>, ours: Option<&str>, theirs: Option<&str>) -> Out {
    if ours == theirs {
        Out::Ours
    } else if ours == base {
        Out::Theirs
    } else if theirs == base {
        Out::Ours
    } else {
        Out::Conflict
    }
}

struct Eng<'r> {
    res: HashMap<(String, Option<String>), &'r Resolution>,
    conflicts: Vec<NodeConflict>,
    error: Option<String>,
}

impl<'r> Eng<'r> {
    fn new(resolutions: &'r [Resolution]) -> Self {
        let res = resolutions.iter().map(|r| ((r.path.clone(), r.key.clone()), r)).collect();
        Eng { res, conflicts: Vec::new(), error: None }
    }

    /// Records the conflict and returns the user's choice (ours while there is none).
    fn pick(&mut self, c: NodeConflict, allow_custom: bool) -> Pick {
        let k = (c.path.clone(), c.key.clone());
        self.conflicts.push(c);
        match self.res.get(&k) {
            None => Pick::Ours,
            Some(r) => match r.choice {
                MergeChoice::Ours => Pick::Ours,
                MergeChoice::Theirs => Pick::Theirs,
                MergeChoice::Custom => match &r.custom {
                    Some(v) if allow_custom && !v.trim().is_empty() => Pick::Custom(v.trim().to_string()),
                    _ => {
                        self.error.get_or_insert_with(|| format!("no usable custom value for {}", k.0));
                        Pick::Ours
                    }
                },
            },
        }
    }
}

fn set_prop(out: &mut Props, key: &str, value: Option<String>) {
    let pos = out.iter().position(|(k, _)| k == key);
    match (pos, value) {
        (Some(p), Some(v)) => out[p].1 = v,
        (Some(p), None) => {
            out.remove(p);
        }
        (None, Some(v)) => out.push((key.to_string(), v)),
        (None, None) => {}
    }
}

#[allow(clippy::too_many_arguments)]
fn merge_props(
    eng: &mut Eng,
    rm: &mut Remap,
    path: &str,
    kind: ConflictKind,
    base: &Props,
    cb: &Ctx,
    ours: &Props,
    co: &Ctx,
    theirs: &Props,
    ct: &Ctx,
    out: &mut Props,
) {
    let (pb, po, pt) = (prop_map(base), prop_map(ours), prop_map(theirs));
    let mut keys: Vec<&str> = Vec::new();
    let mut seen = HashSet::new();
    for (k, _) in ours.iter().chain(theirs.iter()) {
        if !k.is_empty() && seen.insert(k.as_str()) {
            keys.push(k.as_str());
        }
    }
    for k in keys {
        let (b, o, t) = (pb.get(k).copied(), po.get(k).copied(), pt.get(k).copied());
        let nb = b.map(|v| normalise(v, cb, Mode::Compare));
        let no = o.map(|v| normalise(v, co, Mode::Compare));
        let nt = t.map(|v| normalise(v, ct, Mode::Compare));
        match three_way(nb.as_deref(), no.as_deref(), nt.as_deref()) {
            Out::Ours => {}
            Out::Theirs => set_prop(out, k, t.map(|v| rm.value(v))),
            Out::Conflict => {
                let theirs_raw = t.map(|v| rm.value(v));
                let c = NodeConflict {
                    path: path.to_string(),
                    key: Some(k.to_string()),
                    kind,
                    ours: o.map(|v| display(v, co)),
                    theirs: t.map(|v| display(v, ct)),
                    base: b.map(|v| display(v, cb)),
                    ours_raw: o.map(str::to_string),
                    theirs_raw: theirs_raw.clone(),
                };
                match eng.pick(c, true) {
                    Pick::Ours => {}
                    Pick::Theirs => set_prop(out, k, theirs_raw),
                    Pick::Custom(v) => set_prop(out, k, Some(v)),
                }
            }
        }
    }
}

fn describe_node(n: &Node, ctx: &Ctx) -> String {
    let mut lines = Vec::new();
    if let Some(t) = &n.type_ {
        lines.push(t.clone());
    }
    if let Some(i) = &n.instance {
        lines.push(format!("instance {}", display(i, ctx)));
    }
    if !n.groups.is_empty() {
        lines.push(format!("groups {}", n.groups.join(", ")));
    }
    let shown: Vec<_> = n.props.iter().filter(|(k, _)| !k.is_empty()).collect();
    for (k, v) in shown.iter().take(10) {
        lines.push(format!("{k} = {}", clip_text(display(v, ctx), 120)));
    }
    if shown.len() > 10 {
        lines.push(format!("… {} more", shown.len() - 10));
    }
    if lines.is_empty() {
        lines.push("(empty node)".into());
    }
    lines.join("\n")
}

fn parent_of(n: &Node) -> Option<&str> {
    n.parent.as_deref()
}

fn node_conflict(path: &str, ours: Option<String>, theirs: Option<String>, base: Option<String>) -> NodeConflict {
    NodeConflict {
        path: path.to_string(),
        key: None,
        kind: ConflictKind::Node,
        ours,
        theirs,
        base,
        ours_raw: None,
        theirs_raw: None,
    }
}

fn theirs_node(rm: &mut Remap, n: &Node) -> Node {
    let mut copy = n.clone();
    copy.instance = n.instance.as_ref().map(|i| rm.value(i));
    copy.props = n.props.iter().map(|(k, v)| (k.clone(), if k.is_empty() { v.clone() } else { rm.value(v) })).collect();
    copy
}

fn is_descendant(key: &str, ancestor: &str) -> bool {
    ancestor == "." && key != "." || key.starts_with(&format!("{ancestor}/"))
}

/// Where a node with `parent` goes: after everything below its parent, so it is the parent's last child.
fn insert_position(doc: &GodotDoc, parent: Option<&str>) -> usize {
    let Some(p) = parent else { return doc.nodes.len() };
    let mut last = None;
    for (i, n) in doc.nodes.iter().enumerate() {
        let k = node_key(n);
        if k == p || is_descendant(&k, p) {
            last = Some(i);
        }
    }
    last.map(|i| i + 1).unwrap_or(doc.nodes.len())
}

fn first_index(keys: &[String]) -> HashMap<&str, usize> {
    let mut m = HashMap::new();
    for (i, k) in keys.iter().enumerate() {
        m.entry(k.as_str()).or_insert(i);
    }
    m
}

fn conn_id(c: &godot_text::Connection) -> String {
    format!("{} {} -> {}.{}", c.signal, c.from, c.to, c.method)
}

fn conn_describe(c: &godot_text::Connection, ctx: &Ctx) -> String {
    let flags = c.flags.clone().unwrap_or_else(|| "default flags".into());
    match &c.binds {
        Some(b) => format!("flags = {flags}, binds = {}", display(b, ctx)),
        None => format!("flags = {flags}"),
    }
}

fn same_text(a: Option<&str>, b: Option<&str>) -> bool {
    a.map(str::trim) == b.map(str::trim)
}

pub struct Merged {
    pub doc: GodotDoc,
    pub conflicts: Vec<NodeConflict>,
}

/// Merges `theirs` into `ours` relative to `base` (`None` when both sides added the file). `Err` is a reason the
/// file cannot be merged by node, or a resolution that cannot be applied.
pub fn merge_docs(base: Option<&GodotDoc>, ours: &GodotDoc, theirs: &GodotDoc, resolutions: &[Resolution]) -> Result<Merged, String> {
    let empty;
    let base_doc: &GodotDoc = match base {
        Some(b) => b,
        None => {
            empty = empty_like(ours);
            &empty
        }
    };
    let has_base = base.is_some();
    if ours.header.kind != theirs.header.kind {
        return Err("one side is a scene and the other a resource".into());
    }
    if ours.other != theirs.other || (has_base && base_doc.other != ours.other) {
        return Err("sections this resolver does not know differ between the sides".into());
    }
    if ours.resource.is_some() != theirs.resource.is_some() {
        return Err("only one side has a [resource] section".into());
    }

    let mut cb = Ctx::new(base_doc);
    let mut co = Ctx::new(ours);
    let mut ct = Ctx::new(theirs);
    let sm = match_subs(base_doc, &mut cb, ours, &mut co, theirs, &mut ct);
    let (cb, co, ct) = (&cb, &co, &ct);

    let mut doc = ours.clone();
    let mut eng = Eng::new(resolutions);
    let mut rm = Remap::new(ours, theirs);
    let ours_counts = (ours.ext_resources.len(), ours.sub_resources.len());
    let mut prune_ext: Vec<String> = Vec::new();
    let mut prune_sub: Vec<String> = Vec::new();

    // header
    {
        let hb = has_base.then_some(&base_doc.header);
        let (ho, ht) = (&ours.header, &theirs.header);
        let fields: [(&str, Option<String>, Option<String>, Option<String>); 3] = [
            ("uid", hb.and_then(|h| h.uid.clone()), ho.uid.clone(), ht.uid.clone()),
            ("format", hb.map(|h| h.format.to_string()), Some(ho.format.to_string()), Some(ht.format.to_string())),
            ("type", hb.and_then(|h| h.type_.clone()), ho.type_.clone(), ht.type_.clone()),
        ];
        for (name, b, o, t) in fields {
            match three_way(b.as_deref(), o.as_deref(), t.as_deref()) {
                Out::Ours => {}
                Out::Theirs => apply_header(&mut doc, name, t.clone()),
                Out::Conflict => {
                    let c = NodeConflict {
                        path: "header".into(),
                        key: Some(name.to_string()),
                        kind: ConflictKind::Header,
                        ours: o.clone(),
                        theirs: t.clone(),
                        base: b.clone(),
                        ours_raw: o.clone(),
                        theirs_raw: t.clone(),
                    };
                    if let Pick::Theirs = eng.pick(c, false) {
                        apply_header(&mut doc, name, t.clone());
                    }
                }
            }
        }
    }

    // external resources: matched by path, ids are only labels
    for e in &base_doc.ext_resources {
        let in_theirs = theirs.ext_resources.iter().any(|t| t.path == e.path);
        if let Some(o) = ours.ext_resources.iter().find(|o| o.path == e.path) {
            if !in_theirs && o.type_ == e.type_ && o.uid == e.uid {
                prune_ext.push(o.id.clone());
            }
        }
    }
    // type or uid changes of a resource that both sides keep: "theirs" wins only when "ours" left it alone
    for (i, o) in ours.ext_resources.iter().enumerate() {
        let b = base_doc.ext_resources.iter().find(|b| b.path == o.path);
        let t = theirs.ext_resources.iter().find(|t| t.path == o.path);
        if let (Some(b), Some(t)) = (b, t) {
            if o.type_ == b.type_ && t.type_ != b.type_ {
                doc.ext_resources[i].type_ = t.type_.clone();
            }
            if o.uid == b.uid && t.uid != b.uid {
                doc.ext_resources[i].uid = t.uid.clone();
            }
        }
    }

    // sub resources. The id map is filled first, so a property that points at a later paired resource is remapped
    // instead of copied as a duplicate.
    for (bi, _) in base_doc.sub_resources.iter().enumerate() {
        if let (Some(oi), Some(ti)) = (sm.b_o[bi], sm.b_t[bi]) {
            rm.sub_map.insert(theirs.sub_resources[ti].id.clone(), ours.sub_resources[oi].id.clone());
        }
    }
    for &(oi, ti) in &sm.o_t {
        rm.sub_map.insert(theirs.sub_resources[ti].id.clone(), ours.sub_resources[oi].id.clone());
    }
    for (bi, bs) in base_doc.sub_resources.iter().enumerate() {
        match (sm.b_o[bi], sm.b_t[bi]) {
            (Some(oi), Some(ti)) => {
                let (os, ts) = (&ours.sub_resources[oi], &theirs.sub_resources[ti]);
                let mut props = doc.sub_resources[oi].props.clone();
                merge_props(&mut eng, &mut rm, &format!("sub:{}", os.id), ConflictKind::SubResource, &bs.props, cb, &os.props, co, &ts.props, ct, &mut props);
                doc.sub_resources[oi].props = props;
            }
            (Some(oi), None) => {
                let os = &ours.sub_resources[oi];
                if content_hash(&os.type_, &os.props, co) == content_hash(&bs.type_, &bs.props, cb) {
                    prune_sub.push(os.id.clone());
                }
            }
            _ => {}
        }
    }

    // nodes
    let keys_b: Vec<String> = base_doc.nodes.iter().map(node_key).collect();
    let keys_o: Vec<String> = ours.nodes.iter().map(node_key).collect();
    let keys_t: Vec<String> = theirs.nodes.iter().map(node_key).collect();
    let (ib, io, it) = (first_index(&keys_b), first_index(&keys_o), first_index(&keys_t));
    let mut remove: Vec<usize> = Vec::new();
    let mut inserts: Vec<Node> = Vec::new();
    for (i, on) in ours.nodes.iter().enumerate() {
        let key = &keys_o[i];
        if io.get(key.as_str()) != Some(&i) {
            continue;
        }
        let b = ib.get(key.as_str()).map(|&j| &base_doc.nodes[j]);
        let t = it.get(key.as_str()).map(|&j| &theirs.nodes[j]);
        match (b, t) {
            (Some(bn), Some(tn)) => {
                merge_node(&mut eng, &mut rm, &mut doc.nodes[i], key, bn, cb, on, co, tn, ct);
            }
            (Some(bn), None) => {
                if node_signature(bn, cb) != node_signature(on, co) {
                    let c = node_conflict(key, Some(describe_node(on, co)), None, Some(describe_node(bn, cb)));
                    if let Pick::Theirs = eng.pick(c, false) {
                        remove.push(i);
                    }
                } else {
                    remove.push(i);
                }
            }
            (None, Some(tn)) => {
                if node_signature(on, co) != node_signature(tn, ct) {
                    let c = node_conflict(key, Some(describe_node(on, co)), Some(describe_node(tn, ct)), None);
                    if let Pick::Theirs = eng.pick(c, false) {
                        let mut n = theirs_node(&mut rm, tn);
                        n.name = on.name.clone();
                        n.parent = on.parent.clone();
                        n.meta = on.meta.clone();
                        n.meta.groups_raw = None;
                        doc.nodes[i] = n;
                    }
                }
            }
            (None, None) => {}
        }
    }
    for (j, tn) in theirs.nodes.iter().enumerate() {
        let key = &keys_t[j];
        if it.get(key.as_str()) != Some(&j) || io.contains_key(key.as_str()) {
            continue;
        }
        match ib.get(key.as_str()).map(|&b| &base_doc.nodes[b]) {
            None => inserts.push(theirs_node(&mut rm, tn)),
            Some(bn) => {
                if node_signature(bn, cb) != node_signature(tn, ct) {
                    let c = node_conflict(key, None, Some(describe_node(tn, ct)), Some(describe_node(bn, cb)));
                    if let Pick::Theirs = eng.pick(c, false) {
                        inserts.push(theirs_node(&mut rm, tn));
                    }
                }
            }
        }
    }
    remove.sort_unstable();
    for &i in remove.iter().rev() {
        drop_node(&mut doc, i);
    }
    for n in inserts {
        let at = insert_position(&doc, parent_of(&n));
        add_node_at(&mut doc, at, n);
    }

    // connections: sets of (signal, from, to, method)
    let ckey = |c: &godot_text::Connection| (c.signal.clone(), c.from.clone(), c.to.clone(), c.method.clone());
    let find = |d: &GodotDoc, k: &(String, String, String, String)| d.connections.iter().position(|c| &ckey(c) == k);
    let mut conn_remove: Vec<usize> = Vec::new();
    let mut conn_add: Vec<godot_text::Connection> = Vec::new();
    for (i, oc) in ours.connections.iter().enumerate() {
        let k = ckey(oc);
        let (b, t) = (find(base_doc, &k), find(theirs, &k));
        let path = format!("connection:{}", conn_id(oc));
        match (b, t) {
            (Some(bi), Some(ti)) => {
                let (bc, tc) = (&base_doc.connections[bi], &theirs.connections[ti]);
                let nb = bc.binds.as_ref().map(|v| normalise(v, cb, Mode::Compare));
                let no = oc.binds.as_ref().map(|v| normalise(v, co, Mode::Compare));
                let nt = tc.binds.as_ref().map(|v| normalise(v, ct, Mode::Compare));
                let attrs: [(&str, Option<String>, Option<String>, Option<String>, bool); 2] = [
                    ("flags", bc.flags.as_ref().map(|s| s.trim().to_string()), oc.flags.as_ref().map(|s| s.trim().to_string()), tc.flags.as_ref().map(|s| s.trim().to_string()), false),
                    ("binds", nb, no, nt, true),
                ];
                for (name, vb, vo, vt, is_binds) in attrs {
                    let take = |eng_pick: Option<Pick>, doc: &mut GodotDoc, rm: &mut Remap| {
                        let new = if is_binds { tc.binds.as_ref().map(|v| rm.value(v)) } else { tc.flags.clone() };
                        match eng_pick {
                            Some(Pick::Theirs) | None => {
                                if is_binds {
                                    doc.connections[i].binds = new;
                                } else {
                                    doc.connections[i].flags = new;
                                }
                            }
                            _ => {}
                        }
                    };
                    match three_way(vb.as_deref(), vo.as_deref(), vt.as_deref()) {
                        Out::Ours => {}
                        Out::Theirs => take(None, &mut doc, &mut rm),
                        Out::Conflict => {
                            let (ours_raw, theirs_raw) = if is_binds { (oc.binds.clone(), tc.binds.as_ref().map(|v| rm.value(v))) } else { (oc.flags.clone(), tc.flags.clone()) };
                            let (dis_o, dis_t, dis_b) = if is_binds {
                                (oc.binds.as_ref().map(|v| display(v, co)), tc.binds.as_ref().map(|v| display(v, ct)), bc.binds.as_ref().map(|v| display(v, cb)))
                            } else {
                                (oc.flags.clone(), tc.flags.clone(), bc.flags.clone())
                            };
                            let c = NodeConflict {
                                path: path.clone(),
                                key: Some(name.to_string()),
                                kind: ConflictKind::Connection,
                                ours: dis_o,
                                theirs: dis_t,
                                base: dis_b,
                                ours_raw,
                                theirs_raw,
                            };
                            let pk = eng.pick(c, false);
                            take(Some(pk), &mut doc, &mut rm);
                        }
                    }
                }
            }
            (Some(bi), None) => {
                let bc = &base_doc.connections[bi];
                let unchanged = same_text(bc.flags.as_deref(), oc.flags.as_deref())
                    && bc.binds.as_ref().map(|v| normalise(v, cb, Mode::Compare)) == oc.binds.as_ref().map(|v| normalise(v, co, Mode::Compare));
                if unchanged {
                    conn_remove.push(i);
                } else {
                    let c = NodeConflict {
                        path: path.clone(),
                        key: None,
                        kind: ConflictKind::Connection,
                        ours: Some(conn_describe(oc, co)),
                        theirs: None,
                        base: Some(conn_describe(bc, cb)),
                        ours_raw: None,
                        theirs_raw: None,
                    };
                    if let Pick::Theirs = eng.pick(c, false) {
                        conn_remove.push(i);
                    }
                }
            }
            (None, Some(ti)) => {
                // Both sides added the same signal connection; only their flags or binds can differ.
                let tc = &theirs.connections[ti];
                let same = same_text(oc.flags.as_deref(), tc.flags.as_deref())
                    && oc.binds.as_ref().map(|v| normalise(v, co, Mode::Compare)) == tc.binds.as_ref().map(|v| normalise(v, ct, Mode::Compare));
                if !same {
                    let c = NodeConflict {
                        path: path.clone(),
                        key: None,
                        kind: ConflictKind::Connection,
                        ours: Some(conn_describe(oc, co)),
                        theirs: Some(conn_describe(tc, ct)),
                        base: None,
                        ours_raw: None,
                        theirs_raw: None,
                    };
                    if let Pick::Theirs = eng.pick(c, false) {
                        doc.connections[i].flags = tc.flags.clone();
                        doc.connections[i].binds = tc.binds.as_ref().map(|v| rm.value(v));
                    }
                }
            }
            _ => {}
        }
    }
    for tc in &theirs.connections {
        let k = ckey(tc);
        if find(ours, &k).is_some() {
            continue;
        }
        let mut copy = tc.clone();
        copy.binds = tc.binds.as_ref().map(|v| rm.value(v));
        match find(base_doc, &k) {
            None => conn_add.push(copy),
            Some(bi) => {
                let bc = &base_doc.connections[bi];
                let unchanged = same_text(bc.flags.as_deref(), tc.flags.as_deref())
                    && bc.binds.as_ref().map(|v| normalise(v, cb, Mode::Compare)) == tc.binds.as_ref().map(|v| normalise(v, ct, Mode::Compare));
                if !unchanged {
                    let c = NodeConflict {
                        path: format!("connection:{}", conn_id(tc)),
                        key: None,
                        kind: ConflictKind::Connection,
                        ours: None,
                        theirs: Some(conn_describe(tc, ct)),
                        base: Some(conn_describe(bc, cb)),
                        ours_raw: None,
                        theirs_raw: None,
                    };
                    if let Pick::Theirs = eng.pick(c, false) {
                        conn_add.push(copy);
                    }
                }
            }
        }
    }
    conn_remove.sort_unstable();
    for &i in conn_remove.iter().rev() {
        drop_conn(&mut doc, i);
    }
    for c in conn_add {
        add_conn(&mut doc, c);
    }

    // editable children: sets of paths
    let mut ed_remove: Vec<usize> = Vec::new();
    for (i, p) in ours.editable.iter().enumerate() {
        if base_doc.editable.contains(p) && !theirs.editable.contains(p) {
            ed_remove.push(i);
        }
    }
    for p in &theirs.editable {
        if !ours.editable.contains(p) && !base_doc.editable.contains(p) {
            add_editable(&mut doc, p.clone());
        }
    }
    for &i in ed_remove.iter().rev() {
        drop_editable(&mut doc, i);
    }

    // the [resource] body of a .tres
    if let (Some(ro), Some(rt)) = (&ours.resource, &theirs.resource) {
        let empty_props = Props::new();
        let rb = base_doc.resource.as_ref().map(|r| &r.props).unwrap_or(&empty_props);
        let mut props = ro.props.clone();
        merge_props(&mut eng, &mut rm, "resource", ConflictKind::Resource, rb, cb, &ro.props, co, &rt.props, ct, &mut props);
        if let Some(r) = doc.resource.as_mut() {
            r.props = props;
        }
    }

    if let Some(e) = eng.error {
        return Err(e);
    }

    // resources of "theirs" that something in the result now uses
    let (used_ext, used_sub) = collect_refs(&doc, &rm.new_sub);
    let new_ext = std::mem::take(&mut rm.new_ext);
    let new_sub = std::mem::take(&mut rm.new_sub);
    for e in new_ext {
        if used_ext.contains(&e.id) {
            add_ext(&mut doc, e);
        }
    }
    for s in new_sub {
        if used_sub.contains(&s.id) {
            add_sub(&mut doc, s);
        }
    }
    // resources "theirs" dropped that nothing uses any more
    let (used_ext, used_sub) = collect_refs(&doc, &[]);
    for id in prune_ext {
        if !used_ext.contains(&id) {
            if let Some(i) = doc.ext_resources.iter().position(|e| e.id == id) {
                layout_remove(&mut doc, SecKind::Ext, i);
                doc.ext_resources.remove(i);
            }
        }
    }
    for id in prune_sub {
        if !used_sub.contains(&id) {
            if let Some(i) = doc.sub_resources.iter().position(|s| s.id == id) {
                layout_remove(&mut doc, SecKind::Sub, i);
                doc.sub_resources.remove(i);
            }
        }
    }
    if let Some(steps) = doc.header.load_steps {
        let now = (doc.ext_resources.len(), doc.sub_resources.len());
        let total = steps as i64 + (now.0 as i64 - ours_counts.0 as i64) + (now.1 as i64 - ours_counts.1 as i64);
        doc.header.load_steps = Some(total.max(1) as u32);
    }
    check_integrity(&doc)?;
    Ok(Merged { doc, conflicts: eng.conflicts })
}

fn apply_header(doc: &mut GodotDoc, name: &str, value: Option<String>) {
    match name {
        "uid" => doc.header.uid = value,
        "type" => doc.header.type_ = value,
        "format" => {
            if let Some(f) = value.and_then(|v| v.parse::<u8>().ok()) {
                doc.header.format = f;
            }
        }
        _ => {}
    }
}

/// The three-way merge of one node that exists on all sides: type, instance, groups, properties.
#[allow(clippy::too_many_arguments)]
fn merge_node(eng: &mut Eng, rm: &mut Remap, out: &mut Node, key: &str, bn: &Node, cb: &Ctx, on: &Node, co: &Ctx, tn: &Node, ct: &Ctx) {
    // type
    match three_way(bn.type_.as_deref(), on.type_.as_deref(), tn.type_.as_deref()) {
        Out::Ours => {}
        Out::Theirs => out.type_ = tn.type_.clone(),
        Out::Conflict => {
            let c = NodeConflict {
                path: key.to_string(),
                key: Some("@type".into()),
                kind: ConflictKind::Property,
                ours: on.type_.clone(),
                theirs: tn.type_.clone(),
                base: bn.type_.clone(),
                ours_raw: on.type_.clone(),
                theirs_raw: tn.type_.clone(),
            };
            if let Pick::Theirs = eng.pick(c, false) {
                out.type_ = tn.type_.clone();
            }
        }
    }
    // instance
    let nb = bn.instance.as_ref().map(|v| normalise(v, cb, Mode::Compare));
    let no = on.instance.as_ref().map(|v| normalise(v, co, Mode::Compare));
    let nt = tn.instance.as_ref().map(|v| normalise(v, ct, Mode::Compare));
    match three_way(nb.as_deref(), no.as_deref(), nt.as_deref()) {
        Out::Ours => {}
        Out::Theirs => out.instance = tn.instance.as_ref().map(|v| rm.value(v)),
        Out::Conflict => {
            let theirs_raw = tn.instance.as_ref().map(|v| rm.value(v));
            let c = NodeConflict {
                path: key.to_string(),
                key: Some("@instance".into()),
                kind: ConflictKind::Property,
                ours: on.instance.as_ref().map(|v| display(v, co)),
                theirs: tn.instance.as_ref().map(|v| display(v, ct)),
                base: bn.instance.as_ref().map(|v| display(v, cb)),
                ours_raw: on.instance.clone(),
                theirs_raw: theirs_raw.clone(),
            };
            if let Pick::Theirs = eng.pick(c, false) {
                out.instance = theirs_raw;
            }
        }
    }
    // groups: a set, so both sides' additions and removals simply combine
    let mut groups = on.groups.clone();
    for g in &bn.groups {
        if !tn.groups.contains(g) {
            groups.retain(|x| x != g);
        }
    }
    for g in &tn.groups {
        if !bn.groups.contains(g) && !groups.contains(g) {
            groups.push(g.clone());
        }
    }
    if groups != on.groups {
        out.groups = groups;
    }
    let mut props = out.props.clone();
    merge_props(eng, rm, key, ConflictKind::Property, &bn.props, cb, &on.props, co, &tn.props, ct, &mut props);
    out.props = props;
}

// ---------------------------------------------------------------------------------------------------------
// checks

/// Node keys are unique, every node has its parent, every resource reference resolves.
fn check_integrity(doc: &GodotDoc) -> Result<(), String> {
    if !doc.nodes.is_empty() {
        let mut keys = HashSet::new();
        for n in &doc.nodes {
            if !keys.insert(node_key(n)) {
                return Err(format!("two nodes would be named {}", node_key(n)));
            }
        }
        for n in &doc.nodes {
            if let Some(p) = &n.parent {
                if !keys.contains(p.as_str()) {
                    return Err(format!("{} would have no parent ({p} is gone)", node_key(n)));
                }
            }
        }
    }
    let ids_e: HashSet<&str> = doc.ext_resources.iter().map(|e| e.id.as_str()).collect();
    let ids_s: HashSet<&str> = doc.sub_resources.iter().map(|s| s.id.as_str()).collect();
    if ids_e.len() != doc.ext_resources.len() || ids_s.len() != doc.sub_resources.len() {
        return Err("two resources would share an id".into());
    }
    let (re, rs) = collect_refs(doc, &[]);
    if let Some(m) = re.iter().find(|i| !ids_e.contains(i.as_str())) {
        return Err(format!("a value refers to the external resource {m}, which is not in the file"));
    }
    if let Some(m) = rs.iter().find(|i| !ids_s.contains(i.as_str())) {
        return Err(format!("a value refers to the sub resource {m}, which is not in the file"));
    }
    Ok(())
}

/// Same content, ignoring layout and attribute order.
fn same_model(a: &GodotDoc, b: &GodotDoc) -> bool {
    a.header.kind == b.header.kind
        && a.header.format == b.header.format
        && a.header.uid == b.header.uid
        && a.header.type_ == b.header.type_
        && a.ext_resources.len() == b.ext_resources.len()
        && a.ext_resources.iter().zip(&b.ext_resources).all(|(x, y)| (&x.type_, &x.uid, &x.path, &x.id) == (&y.type_, &y.uid, &y.path, &y.id))
        && a.sub_resources.len() == b.sub_resources.len()
        && a.sub_resources.iter().zip(&b.sub_resources).all(|(x, y)| (&x.type_, &x.id, &x.props) == (&y.type_, &y.id, &y.props))
        && a.nodes.len() == b.nodes.len()
        && a.nodes
            .iter()
            .zip(&b.nodes)
            .all(|(x, y)| (&x.name, &x.type_, &x.parent, &x.instance, &x.groups, &x.props) == (&y.name, &y.type_, &y.parent, &y.instance, &y.groups, &y.props))
        && a.connections.len() == b.connections.len()
        && a.connections
            .iter()
            .zip(&b.connections)
            .all(|(x, y)| (&x.signal, &x.from, &x.to, &x.method, &x.flags, &x.binds) == (&y.signal, &y.from, &y.to, &y.method, &y.flags, &y.binds))
        && a.editable == b.editable
        && a.resource.as_ref().map(|r| &r.props) == b.resource.as_ref().map(|r| &r.props)
        && a.other == b.other
}

// ---------------------------------------------------------------------------------------------------------
// text level entry points

fn parse_side(text: &str, side: &str) -> Result<GodotDoc, String> {
    godot_text::parse(text).map_err(|e| format!("{side}: {e}"))
}

fn parse_all(base: Option<&str>, ours: &str, theirs: &str) -> Result<(Option<GodotDoc>, GodotDoc, GodotDoc), String> {
    let b = match base {
        Some(t) => Some(parse_side(t, "base")?),
        None => None,
    };
    Ok((b, parse_side(ours, "ours")?, parse_side(theirs, "theirs")?))
}

fn summarise(ours: &GodotDoc, merged: Merged) -> SceneMerge {
    let diff = scene_diff::diff_docs(ours, &merged.doc);
    SceneMerge {
        auto_resolved: diff.nodes,
        auto_resources: diff.resources,
        auto_connections: diff.connections,
        conflicts: merged.conflicts,
        fallback_reason: None,
    }
}

/// The preview of a merge of three file contents.
pub fn preview_texts(base: Option<&str>, ours: &str, theirs: &str) -> SceneMerge {
    let (b, o, t) = match parse_all(base, ours, theirs) {
        Ok(v) => v,
        Err(e) => return SceneMerge::fallback(e),
    };
    match merge_docs(b.as_ref(), &o, &t, &[]) {
        Ok(m) => summarise(&o, m),
        Err(e) => SceneMerge::fallback(e),
    }
}

/// The merged file text for the given resolutions. Every conflict needs one; the text is checked to parse back
/// into exactly the merged model.
pub fn apply_texts(base: Option<&str>, ours: &str, theirs: &str, resolutions: &[Resolution]) -> Result<String, String> {
    let (b, o, t) = parse_all(base, ours, theirs)?;
    let merged = merge_docs(b.as_ref(), &o, &t, resolutions)?;
    let have: HashSet<(&str, Option<&str>)> = resolutions.iter().map(|r| (r.path.as_str(), r.key.as_deref())).collect();
    if let Some(c) = merged.conflicts.iter().find(|c| !have.contains(&(c.path.as_str(), c.key.as_deref()))) {
        return Err(format!("{} is not resolved yet", c.path));
    }
    let text = godot_text::serialize(&merged.doc);
    let back = godot_text::parse(&text).map_err(|e| format!("the merged file would not parse ({e})"))?;
    if !same_model(&merged.doc, &back) {
        return Err("the merged file would not read back as the merge result (check the custom values)".into());
    }
    if godot_text::serialize(&back) != text {
        return Err("the merged file is not stable when written again".into());
    }
    Ok(text)
}

// ---------------------------------------------------------------------------------------------------------
// git

struct Stages {
    base: Option<String>,
    ours: String,
    theirs: String,
}

fn safe_relative(file: &str) -> Result<(), String> {
    let p = Path::new(file);
    if file.is_empty() || p.is_absolute() || p.components().any(|c| matches!(c, Component::ParentDir | Component::Prefix(_) | Component::RootDir)) {
        return Err("not a path inside the project".into());
    }
    Ok(())
}

fn read_stages(project: &str, file: &str) -> Result<Stages, String> {
    safe_relative(file)?;
    let out = crate::git_helpers::git_raw(project, ["ls-files", "-u", "--", file]).map_err(|e| e.to_string())?;
    if !out.status.success() {
        return Err(String::from_utf8_lossy(&out.stderr).trim().to_string());
    }
    let listing = String::from_utf8_lossy(&out.stdout).into_owned();
    let mut shas: [Option<String>; 3] = [None, None, None];
    for line in listing.lines() {
        let Some((head, _)) = line.split_once('\t') else { continue };
        let mut it = head.split_whitespace();
        let (_mode, sha, stage) = (it.next(), it.next(), it.next());
        if let (Some(sha), Some(Ok(s))) = (sha, stage.map(str::parse::<usize>)) {
            if (1..=3).contains(&s) {
                shas[s - 1] = Some(sha.to_string());
            }
        }
    }
    if shas.iter().all(Option::is_none) {
        return Err("the file is not in a conflicted state".into());
    }
    let (Some(ours), Some(theirs)) = (shas[1].clone(), shas[2].clone()) else {
        return Err("one side deleted the file".into());
    };
    let blob = |sha: &str| -> Result<String, String> {
        let o = crate::git_helpers::git_raw(project, ["cat-file", "blob", sha]).map_err(|e| e.to_string())?;
        if !o.status.success() {
            return Err(String::from_utf8_lossy(&o.stderr).trim().to_string());
        }
        String::from_utf8(o.stdout).map_err(|_| "the file is not valid UTF-8".to_string())
    };
    Ok(Stages { base: shas[0].as_deref().map(blob).transpose()?, ours: blob(&ours)?, theirs: blob(&theirs)? })
}

pub fn preview_sync(project: &str, file: &str) -> SceneMerge {
    match read_stages(project, file) {
        Ok(s) => preview_texts(s.base.as_deref(), &s.ours, &s.theirs),
        Err(e) => SceneMerge::fallback(e),
    }
}

/// Keeps the backup folder out of `git status` through the repository's own `info/exclude` (never a tracked file).
fn exclude_backups(project: &str) {
    const LINE: &str = ".godothub/merge-backup/";
    let Ok(rel) = crate::git_helpers::git_cmd(project, ["rev-parse", "--git-path", "info/exclude"]) else { return };
    let file = Path::new(project).join(rel.trim());
    let existing = std::fs::read_to_string(&file).unwrap_or_default();
    if existing.lines().any(|l| l.trim() == LINE) {
        return;
    }
    if let Some(parent) = file.parent() {
        let _ = std::fs::create_dir_all(parent);
    }
    let sep = if existing.is_empty() || existing.ends_with('\n') { "" } else { "\n" };
    let _ = std::fs::write(&file, format!("{existing}{sep}{LINE}\n"));
}

fn backup_conflict_file(project: &str, file: &str) -> Result<Option<std::path::PathBuf>, String> {
    let src = Path::new(project).join(file);
    let bytes = match std::fs::read(&src) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("could not read {file}: {e}")),
    };
    let dir = Path::new(project).join(".godothub").join("merge-backup");
    std::fs::create_dir_all(&dir).map_err(|e| format!("could not create the backup folder: {e}"))?;
    exclude_backups(project);
    let name = src.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "scene".into());
    let stamp = chrono::Local::now().format("%Y%m%d-%H%M%S");
    let mut target = dir.join(format!("{stamp}-{name}"));
    let mut n = 2;
    while target.exists() {
        target = dir.join(format!("{stamp}-{n}-{name}"));
        n += 1;
    }
    std::fs::write(&target, &bytes).map_err(|e| format!("could not write the backup: {e}"))?;
    Ok(Some(target))
}

/// Writes the merged file and stages it. The conflict-marker file is copied to `.godothub/merge-backup/` first, and
/// put back if staging fails.
pub fn apply_sync(project: &str, file: &str, resolutions: &[Resolution]) -> Result<(), String> {
    let s = read_stages(project, file)?;
    let text = apply_texts(s.base.as_deref(), &s.ours, &s.theirs, resolutions)?;
    let target = Path::new(project).join(file);
    let original = std::fs::read(&target).ok();
    // The merge is rebuilt from the index stages, so edits made to the file on disk since the conflict would be lost.
    if let Some(bytes) = &original {
        if !String::from_utf8_lossy(bytes).lines().any(|l| l.starts_with("<<<<<<< ")) {
            return Err(format!("{file} was changed on disk and no longer has conflict markers. Reload the merge, or stage the file as it is."));
        }
    }
    backup_conflict_file(project, file)?;
    let tmp = target.with_extension("godothub-merge.tmp");
    std::fs::write(&tmp, text.as_bytes()).map_err(|e| format!("could not write {file}: {e}"))?;
    if let Err(e) = std::fs::rename(&tmp, &target) {
        let _ = std::fs::remove_file(&tmp);
        return Err(format!("could not replace {file}: {e}"));
    }
    if let Err(e) = crate::git_helpers::git_cmd(project, ["add", "--", file]) {
        if let Some(bytes) = original {
            let _ = std::fs::write(&target, bytes);
        }
        return Err(e.to_string());
    }
    Ok(())
}

pub async fn git_scene_merge_preview(path: String, file: String) -> SceneMerge {
    tokio::task::spawn_blocking(move || preview_sync(&path, &file))
        .await
        .unwrap_or_else(|e| SceneMerge::fallback(e.to_string()))
}

pub async fn git_scene_merge_apply(path: String, file: String, resolutions: Vec<Resolution>) -> Result<(), String> {
    tokio::task::spawn_blocking(move || apply_sync(&path, &file, &resolutions))
        .await
        .map_err(|e| e.to_string())?
}

#[cfg(test)]
#[path = "scene_merge_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "scene_merge_git_tests.rs"]
mod git_tests;
