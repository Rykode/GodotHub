//! Semantic diff of two Godot text resources (`.tscn` / `.tres`).
//!
//! Nodes are matched by their Godot-style path (`.` for the root, `Child`, `Child/Grand`), not by file order, so
//! reordering alone changes nothing. Property values are compared as normalised source text: whitespace is
//! ignored, `ExtResource` ids are replaced by the resource path (Godot renumbers them on save) and `SubResource`
//! ids by a pairing of the sub resources of both sides, so renumbering alone is never a change. Header uids are
//! ignored. A side that does not parse (or is too large) gives a [`SceneDiff`] with `fallback_reason` set, never
//! an error.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::hash::{Hash, Hasher};

use serde::{Deserialize, Serialize};

use crate::godot_text::{self, GodotDoc, Node, Props};

/// Revision sentinel: read the file from the working tree.
pub const REV_WORKTREE: &str = "WORKTREE";
/// Revision sentinel: the index (`git show :0:path`).
pub const REV_INDEX: &str = ":0";

const MAX_DISPLAY: usize = 400;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum NodeChangeKind {
    Added,
    Removed,
    Renamed,
    Moved,
    Changed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ChangeKind {
    Added,
    Removed,
    Changed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ResKind {
    Ext,
    Sub,
    /// The `[resource]` body of a `.tres`.
    Main,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PropChange {
    pub key: String,
    pub old: Option<String>,
    pub new: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NodeChange {
    /// Godot-style path on the new side (old side for removed nodes): `.` root, `Child`, `Child/Grand`.
    pub path: String,
    /// Node name (new side; old side for removed nodes). Used to label the root.
    pub name: String,
    pub old_path: Option<String>,
    pub old_name: Option<String>,
    pub type_: Option<String>,
    /// Instanced scene path for a node that is an instance.
    pub instance: Option<String>,
    pub kind: NodeChangeKind,
    pub props: Vec<PropChange>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ResChange {
    pub kind: ChangeKind,
    pub res_kind: ResKind,
    /// Resource id on the new side (old side for removed ones); empty for [`ResKind::Main`].
    pub id: String,
    pub type_: Option<String>,
    /// `res://` path of an external resource.
    pub path: Option<String>,
    pub props: Vec<PropChange>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConnChange {
    pub kind: ChangeKind,
    pub signal: String,
    pub from: String,
    pub to: String,
    pub method: String,
    pub props: Vec<PropChange>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct SceneDiff {
    pub nodes: Vec<NodeChange>,
    pub resources: Vec<ResChange>,
    pub connections: Vec<ConnChange>,
    pub fallback_reason: Option<String>,
}

impl SceneDiff {
    pub fn fallback(reason: impl Into<String>) -> Self {
        SceneDiff {
            fallback_reason: Some(reason.into()),
            ..Default::default()
        }
    }

    pub fn is_empty(&self) -> bool {
        self.nodes.is_empty() && self.resources.is_empty() && self.connections.is_empty()
    }
}

// ---------------------------------------------------------------------------------------------------------
// normalisation

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Mode {
    /// Whitespace-free, ids replaced by stable keys: equal strings mean equal values.
    Compare,
    /// Readable: whitespace collapsed, resource ids replaced by path / type.
    Display,
    /// Like `Display`, but sub resources keep their id: used when two sides would otherwise read the same.
    DisplayIds,
}

/// Per document lookup used while normalising values.
pub(crate) struct Ctx<'a> {
    pub(crate) ext: HashMap<&'a str, &'a str>,
    /// sub id -> (type, canonical key when sub resources are paired)
    pub(crate) sub: HashMap<&'a str, (&'a str, String)>,
}

impl<'a> Ctx<'a> {
    pub(crate) fn new(doc: &'a GodotDoc) -> Self {
        let ext = doc
            .ext_resources
            .iter()
            .map(|e| (e.id.as_str(), e.path.as_str()))
            .collect();
        let sub = doc
            .sub_resources
            .iter()
            .map(|s| (s.id.as_str(), (s.type_.as_str(), String::new())))
            .collect();
        Ctx { ext, sub }
    }
}

/// Parses `( "id" )` or `( 1 )` starting at `i` (just after the identifier). Returns the id and the index after `)`.
pub(crate) fn parse_ref(chars: &[char], mut i: usize) -> Option<(String, usize)> {
    let skip = |i: &mut usize| {
        while *i < chars.len() && chars[*i].is_whitespace() {
            *i += 1;
        }
    };
    skip(&mut i);
    if chars.get(i) != Some(&'(') {
        return None;
    }
    i += 1;
    skip(&mut i);
    let mut id = String::new();
    if chars.get(i) == Some(&'"') {
        i += 1;
        while i < chars.len() && chars[i] != '"' {
            id.push(chars[i]);
            i += 1;
        }
        if chars.get(i) != Some(&'"') {
            return None;
        }
        i += 1;
    } else {
        while i < chars.len() && (chars[i].is_alphanumeric() || chars[i] == '_') {
            id.push(chars[i]);
            i += 1;
        }
        if id.is_empty() {
            return None;
        }
    }
    skip(&mut i);
    if chars.get(i) != Some(&')') {
        return None;
    }
    Some((id, i + 1))
}

pub(crate) fn normalise(value: &str, ctx: &Ctx, mode: Mode) -> String {
    let chars: Vec<char> = value.chars().collect();
    let mut out = String::with_capacity(value.len());
    let mut i = 0;
    let mut pending_space = false;
    while i < chars.len() {
        let c = chars[i];
        if c == '"' {
            // string literal, copied verbatim (escapes honoured)
            if pending_space && mode != Mode::Compare && !out.is_empty() {
                out.push(' ');
            }
            pending_space = false;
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
        if c.is_whitespace() {
            pending_space = true;
            i += 1;
            continue;
        }
        if c.is_alphabetic() {
            let start = i;
            while i < chars.len() && (chars[i].is_alphanumeric() || chars[i] == '_') {
                i += 1;
            }
            let word: String = chars[start..i].iter().collect();
            if pending_space && mode != Mode::Compare && !out.is_empty() {
                out.push(' ');
            }
            pending_space = false;
            if word == "ExtResource" || word == "SubResource" {
                if let Some((id, next)) = parse_ref(&chars, i) {
                    let is_ext = word == "ExtResource";
                    let text = if is_ext {
                        let path = ctx.ext.get(id.as_str()).copied().unwrap_or(id.as_str());
                        format!("{word}(\"{path}\")")
                    } else {
                        match ctx.sub.get(id.as_str()) {
                            Some((ty, canon)) => match mode {
                                Mode::Compare if !canon.is_empty() => format!("{word}({canon})"),
                                Mode::DisplayIds => format!("{word}({ty} {id})"),
                                _ => format!("{word}({ty})"),
                            },
                            None => format!("{word}({id})"),
                        }
                    };
                    out.push_str(&text);
                    i = next;
                    continue;
                }
            }
            out.push_str(&word);
            continue;
        }
        if pending_space && mode != Mode::Compare && !out.is_empty() {
            // keep a single space only where it separates things; none directly inside brackets
            let last = out.chars().last().unwrap_or(' ');
            if !matches!(last, '(' | '[' | '{') && !matches!(c, ')' | ']' | '}' | ',' | ':') {
                out.push(' ');
            }
        }
        pending_space = false;
        out.push(c);
        i += 1;
    }
    out
}

pub(crate) fn display(value: &str, ctx: &Ctx) -> String {
    clip(normalise(value, ctx, Mode::Display))
}

/// Old and new text of a changed property. When both read the same (two different sub resources of one type), the
/// sub resource ids are added so the change is visible.
fn display_pair(old: &str, ca: &Ctx, new: &str, cb: &Ctx) -> (String, String) {
    let (o, n) = (
        normalise(old, ca, Mode::Display),
        normalise(new, cb, Mode::Display),
    );
    if o == n {
        return (
            clip(normalise(old, ca, Mode::DisplayIds)),
            clip(normalise(new, cb, Mode::DisplayIds)),
        );
    }
    (clip(o), clip(n))
}

pub(crate) fn clip(s: String) -> String {
    if s.chars().count() > MAX_DISPLAY {
        let cut: String = s.chars().take(MAX_DISPLAY).collect();
        format!("{cut}…")
    } else {
        s
    }
}

pub(crate) fn prop_map<'a>(props: &'a Props) -> BTreeMap<&'a str, &'a str> {
    let mut m = BTreeMap::new();
    for (k, v) in props {
        if !k.is_empty() {
            m.insert(k.as_str(), v.as_str());
        }
    }
    m
}

fn diff_props(a: &Props, ca: &Ctx, b: &Props, cb: &Ctx) -> Vec<PropChange> {
    let ma = prop_map(a);
    let mb = prop_map(b);
    let mut out = Vec::new();
    // New side order first, so the list reads like the file.
    let mut seen = HashSet::new();
    for (k, _) in b {
        if k.is_empty() || !seen.insert(k.as_str()) {
            continue;
        }
        let new = mb[k.as_str()];
        match ma.get(k.as_str()) {
            Some(old) => {
                if normalise(old, ca, Mode::Compare) != normalise(new, cb, Mode::Compare) {
                    let (o, n) = display_pair(old, ca, new, cb);
                    out.push(PropChange {
                        key: k.clone(),
                        old: Some(o),
                        new: Some(n),
                    });
                }
            }
            None => out.push(PropChange {
                key: k.clone(),
                old: None,
                new: Some(display(new, cb)),
            }),
        }
    }
    for (k, _) in a {
        if k.is_empty() || !seen.insert(k.as_str()) {
            continue;
        }
        out.push(PropChange {
            key: k.clone(),
            old: Some(display(ma[k.as_str()], ca)),
            new: None,
        });
    }
    out
}

fn push_opt(out: &mut Vec<PropChange>, key: &str, old: Option<String>, new: Option<String>) {
    if old != new {
        out.push(PropChange {
            key: key.to_string(),
            old,
            new,
        });
    }
}

// ---------------------------------------------------------------------------------------------------------
// nodes

/// Godot-style node key: `.` for the root, `Child` for its children, `Child/Grand` deeper.
pub(crate) fn node_key(n: &Node) -> String {
    match n.parent.as_deref() {
        None => ".".to_string(),
        Some(".") => n.name.clone(),
        Some(p) => format!("{p}/{}", n.name),
    }
}

fn parent_key(n: &Node) -> Option<String> {
    n.parent.clone()
}

fn depth(key: &str) -> usize {
    if key == "." {
        0
    } else {
        key.matches('/').count() + 1
    }
}

fn node_instance(n: &Node, ctx: &Ctx, mode: Mode) -> Option<String> {
    n.instance.as_ref().map(|i| normalise(i, ctx, mode))
}

pub(crate) fn node_instance_path(n: &Node, ctx: &Ctx) -> Option<String> {
    let i = n.instance.as_ref()?;
    let s = normalise(i, ctx, Mode::Display);
    // ExtResource("res://x.tscn") -> res://x.tscn
    Some(
        s.strip_prefix("ExtResource(\"")
            .and_then(|r| r.strip_suffix("\")"))
            .map(str::to_string)
            .unwrap_or(s),
    )
}

pub(crate) fn sorted_groups(n: &Node) -> Vec<String> {
    let mut g = n.groups.clone();
    g.sort();
    g
}

/// Everything that identifies what a node is, besides its place in the tree: type, instance, groups, properties.
pub(crate) fn node_signature(n: &Node, ctx: &Ctx) -> String {
    let mut s = format!(
        "{}|{}|{:?}",
        n.type_.clone().unwrap_or_default(),
        node_instance(n, ctx, Mode::Compare).unwrap_or_default(),
        sorted_groups(n)
    );
    for (k, v) in prop_map(&n.props) {
        s.push('|');
        s.push_str(k);
        s.push('=');
        s.push_str(&normalise(v, ctx, Mode::Compare));
    }
    s
}

fn groups_text(g: &[String]) -> Option<String> {
    if g.is_empty() {
        None
    } else {
        Some(format!(
            "[{}]",
            g.iter()
                .map(|x| format!("\"{x}\""))
                .collect::<Vec<_>>()
                .join(", ")
        ))
    }
}

fn node_prop_changes(a: &Node, ca: &Ctx, b: &Node, cb: &Ctx) -> Vec<PropChange> {
    let mut out = Vec::new();
    push_opt(&mut out, "type", a.type_.clone(), b.type_.clone());
    if node_instance(a, ca, Mode::Compare) != node_instance(b, cb, Mode::Compare) {
        out.push(PropChange {
            key: "instance".into(),
            old: node_instance(a, ca, Mode::Display),
            new: node_instance(b, cb, Mode::Display),
        });
    }
    let (ga, gb) = (sorted_groups(a), sorted_groups(b));
    if ga != gb {
        out.push(PropChange {
            key: "groups".into(),
            old: groups_text(&ga),
            new: groups_text(&gb),
        });
    }
    out.extend(diff_props(&a.props, ca, &b.props, cb));
    out
}

fn node_change(n: &Node, ctx: &Ctx, kind: NodeChangeKind) -> NodeChange {
    NodeChange {
        path: node_key(n),
        name: n.name.clone(),
        old_path: None,
        old_name: None,
        type_: n.type_.clone(),
        instance: node_instance_path(n, ctx),
        kind,
        props: Vec::new(),
    }
}

/// Matches the nodes of both sides. Returns pairs `(index in a, index in b)`.
fn match_nodes(a: &GodotDoc, ca: &Ctx, b: &GodotDoc, cb: &Ctx) -> Vec<(usize, usize)> {
    let keys_a: Vec<String> = a.nodes.iter().map(node_key).collect();
    let keys_b: Vec<String> = b.nodes.iter().map(node_key).collect();
    let mut by_key_b: HashMap<&str, usize> = HashMap::new();
    for (i, k) in keys_b.iter().enumerate() {
        by_key_b.entry(k.as_str()).or_insert(i);
    }
    let mut used_a = vec![false; a.nodes.len()];
    let mut used_b = vec![false; b.nodes.len()];
    let mut pairs = Vec::new();
    // Old key -> new key for renamed and moved nodes, so their descendants follow.
    let mut remap: Vec<(String, String)> = Vec::new();

    for (i, k) in keys_a.iter().enumerate() {
        if let Some(&j) = by_key_b.get(k.as_str()) {
            if !used_b[j] && !used_a[i] {
                used_a[i] = true;
                used_b[j] = true;
                pairs.push((i, j));
            }
        }
    }
    let remap_key = |remap: &[(String, String)], key: &str| -> String {
        // Longest matching prefix wins.
        let mut best: Option<&(String, String)> = None;
        for r in remap {
            let hit = key == r.0 || key.starts_with(&format!("{}/", r.0));
            if hit && best.is_none_or(|b| r.0.len() > b.0.len()) {
                best = Some(r);
            }
        }
        match best {
            Some((old, new)) => format!("{new}{}", &key[old.len()..]),
            None => key.to_string(),
        }
    };

    let mut order: Vec<usize> = (0..a.nodes.len()).filter(|i| !used_a[*i]).collect();
    order.sort_by_key(|i| depth(&keys_a[*i]));
    let sigs_a: Vec<String> = order
        .iter()
        .map(|i| node_signature(&a.nodes[*i], ca))
        .collect();
    let sigs_b: Vec<String> = b.nodes.iter().map(|n| node_signature(n, cb)).collect();
    for (pos, &i) in order.iter().enumerate() {
        if used_a[i] {
            continue;
        }
        let n = &a.nodes[i];
        let mapped = remap_key(&remap, &keys_a[i]);
        // A descendant of a renamed or moved node: same node under its new parent.
        if mapped != keys_a[i] {
            if let Some(&j) = by_key_b.get(mapped.as_str()) {
                if !used_b[j] {
                    used_a[i] = true;
                    used_b[j] = true;
                    pairs.push((i, j));
                    continue;
                }
            }
        }
        let mapped_parent = parent_key(n).map(|p| remap_key(&remap, &p));
        // Rename: same parent, same type and properties, other name.
        let rename = (0..b.nodes.len()).find(|&j| {
            !used_b[j]
                && b.nodes[j].name != n.name
                && parent_key(&b.nodes[j]) == mapped_parent
                && mapped_parent.is_some()
                && sigs_b[j] == sigs_a[pos]
        });
        if let Some(j) = rename {
            used_a[i] = true;
            used_b[j] = true;
            pairs.push((i, j));
            remap.push((keys_a[i].clone(), keys_b[j].clone()));
            continue;
        }
        // Move: same name, type and properties under another parent.
        let moved = (0..b.nodes.len()).find(|&j| {
            !used_b[j]
                && b.nodes[j].name == n.name
                && parent_key(&b.nodes[j]) != mapped_parent
                && b.nodes[j].parent.is_some()
                && n.parent.is_some()
                && sigs_b[j] == sigs_a[pos]
        });
        if let Some(j) = moved {
            used_a[i] = true;
            used_b[j] = true;
            pairs.push((i, j));
            remap.push((keys_a[i].clone(), keys_b[j].clone()));
        }
    }
    // A renamed root keeps its identity.
    if let (Some(i), Some(j)) = (
        a.nodes.iter().position(|n| n.parent.is_none()),
        b.nodes.iter().position(|n| n.parent.is_none()),
    ) {
        if !used_a[i] && !used_b[j] {
            pairs.push((i, j));
        }
    }
    pairs
}

fn diff_nodes(
    a: &GodotDoc,
    ca: &Ctx,
    b: &GodotDoc,
    cb: &Ctx,
) -> (Vec<NodeChange>, HashMap<String, String>) {
    let pairs = match_nodes(a, ca, b, cb);
    let mut pair_of_b: HashMap<usize, usize> = HashMap::new();
    let mut matched_a = HashSet::new();
    let mut key_map: HashMap<String, String> = HashMap::new();
    for &(i, j) in &pairs {
        pair_of_b.insert(j, i);
        matched_a.insert(i);
        key_map.insert(node_key(&a.nodes[i]), node_key(&b.nodes[j]));
    }
    let mut out = Vec::new();
    for (j, nb) in b.nodes.iter().enumerate() {
        match pair_of_b.get(&j) {
            None => out.push(node_change(nb, cb, NodeChangeKind::Added)),
            Some(&i) => {
                let na = &a.nodes[i];
                let props = node_prop_changes(na, ca, nb, cb);
                let (ka, kb) = (node_key(na), node_key(nb));
                let kind = if na.name != nb.name {
                    Some(NodeChangeKind::Renamed)
                } else if na.parent != nb.parent
                    && ka != kb
                    && !key_map_parent_follows(&key_map, na, nb)
                {
                    Some(NodeChangeKind::Moved)
                } else if !props.is_empty() {
                    Some(NodeChangeKind::Changed)
                } else {
                    None
                };
                if let Some(kind) = kind {
                    let mut c = node_change(nb, cb, kind);
                    if matches!(kind, NodeChangeKind::Renamed | NodeChangeKind::Moved) {
                        c.old_path = Some(ka);
                        c.old_name = Some(na.name.clone());
                    }
                    c.props = props;
                    out.push(c);
                }
            }
        }
    }
    for (i, na) in a.nodes.iter().enumerate() {
        if !matched_a.contains(&i) {
            out.push(node_change(na, ca, NodeChangeKind::Removed));
        }
    }
    (out, key_map)
}

/// True when the node only "moved" because its parent was renamed or moved itself.
fn key_map_parent_follows(key_map: &HashMap<String, String>, a: &Node, b: &Node) -> bool {
    match (a.parent.as_deref(), b.parent.as_deref()) {
        (Some(pa), Some(pb)) => key_map.get(pa).is_some_and(|m| m == pb),
        _ => false,
    }
}

/// `[editable path="X"]` lines (an instanced scene opened with editable children) shown as a property of node `X`.
fn diff_editable(
    a: &GodotDoc,
    b: &GodotDoc,
    key_map: &HashMap<String, String>,
    nodes: &mut Vec<NodeChange>,
) {
    let in_b: HashSet<&str> = b.editable.iter().map(String::as_str).collect();
    let mut changes: Vec<(String, bool)> = Vec::new();
    for p in &b.editable {
        let before = a
            .editable
            .iter()
            .any(|x| key_map.get(x).map(String::as_str).unwrap_or(x.as_str()) == p);
        if !before {
            changes.push((p.clone(), true));
        }
    }
    for p in &a.editable {
        let mapped = key_map.get(p).cloned().unwrap_or_else(|| p.clone());
        if !in_b.contains(mapped.as_str()) {
            changes.push((mapped, false));
        }
    }
    for (path, on) in changes {
        let prop = PropChange {
            key: "editable".into(),
            old: if on { None } else { Some("true".into()) },
            new: if on { Some("true".into()) } else { None },
        };
        if let Some(n) = nodes.iter_mut().find(|n| n.path == path) {
            n.props.push(prop);
            continue;
        }
        let node = b
            .nodes
            .iter()
            .chain(a.nodes.iter())
            .find(|n| node_key(n) == path);
        nodes.push(NodeChange {
            name: node
                .map(|n| n.name.clone())
                .unwrap_or_else(|| path.rsplit('/').next().unwrap_or(&path).to_string()),
            type_: node.and_then(|n| n.type_.clone()),
            instance: None,
            path,
            old_path: None,
            old_name: None,
            kind: NodeChangeKind::Changed,
            props: vec![prop],
        });
    }
}

// ---------------------------------------------------------------------------------------------------------
// resources

pub(crate) fn content_hash(ty: &str, props: &Props, ctx: &Ctx) -> u64 {
    let mut h = std::collections::hash_map::DefaultHasher::new();
    ty.hash(&mut h);
    for (k, v) in prop_map(props) {
        k.hash(&mut h);
        normalise(v, ctx, Mode::Compare).hash(&mut h);
    }
    h.finish()
}

/// Pairs sub resources of both sides: same id and type, then same content, then same type in file order.
/// Returns `(a index, b index)` pairs.
fn pair_subs(a: &GodotDoc, ca: &Ctx, b: &GodotDoc, cb: &Ctx) -> Vec<(usize, usize)> {
    let mut used_a = vec![false; a.sub_resources.len()];
    let mut used_b = vec![false; b.sub_resources.len()];
    let mut pairs = Vec::new();
    for (i, sa) in a.sub_resources.iter().enumerate() {
        if let Some(j) = b
            .sub_resources
            .iter()
            .enumerate()
            .position(|(j, sb)| !used_b[j] && sb.id == sa.id && sb.type_ == sa.type_)
        {
            used_a[i] = true;
            used_b[j] = true;
            pairs.push((i, j));
        }
    }
    let ha: Vec<u64> = a
        .sub_resources
        .iter()
        .map(|s| content_hash(&s.type_, &s.props, ca))
        .collect();
    let hb: Vec<u64> = b
        .sub_resources
        .iter()
        .map(|s| content_hash(&s.type_, &s.props, cb))
        .collect();
    for i in 0..a.sub_resources.len() {
        if used_a[i] {
            continue;
        }
        if let Some(j) = (0..b.sub_resources.len()).find(|&j| !used_b[j] && hb[j] == ha[i]) {
            used_a[i] = true;
            used_b[j] = true;
            pairs.push((i, j));
        }
    }
    for i in 0..a.sub_resources.len() {
        if used_a[i] {
            continue;
        }
        if let Some(j) = (0..b.sub_resources.len())
            .find(|&j| !used_b[j] && b.sub_resources[j].type_ == a.sub_resources[i].type_)
        {
            used_a[i] = true;
            used_b[j] = true;
            pairs.push((i, j));
        }
    }
    pairs
}

fn diff_resources(a: &GodotDoc, ca: &mut Ctx, b: &GodotDoc, cb: &mut Ctx) -> Vec<ResChange> {
    let mut out = Vec::new();

    // External resources: identified by their path (ids are renumbered).
    let mut used_a = vec![false; a.ext_resources.len()];
    for eb in &b.ext_resources {
        let hit = a
            .ext_resources
            .iter()
            .enumerate()
            .position(|(i, ea)| !used_a[i] && ea.path == eb.path);
        match hit {
            Some(i) => {
                used_a[i] = true;
                let ea = &a.ext_resources[i];
                if ea.type_ != eb.type_ {
                    let mut props = Vec::new();
                    push_opt(&mut props, "type", ea.type_.clone(), eb.type_.clone());
                    out.push(ResChange {
                        kind: ChangeKind::Changed,
                        res_kind: ResKind::Ext,
                        id: eb.id.clone(),
                        type_: eb.type_.clone(),
                        path: Some(eb.path.clone()),
                        props,
                    });
                }
            }
            None => out.push(ResChange {
                kind: ChangeKind::Added,
                res_kind: ResKind::Ext,
                id: eb.id.clone(),
                type_: eb.type_.clone(),
                path: Some(eb.path.clone()),
                props: Vec::new(),
            }),
        }
    }
    for (i, ea) in a.ext_resources.iter().enumerate() {
        if !used_a[i] {
            out.push(ResChange {
                kind: ChangeKind::Removed,
                res_kind: ResKind::Ext,
                id: ea.id.clone(),
                type_: ea.type_.clone(),
                path: Some(ea.path.clone()),
                props: Vec::new(),
            });
        }
    }

    // Sub resources: pair first, then give both sides the same canonical key per pair.
    let pairs = pair_subs(a, ca, b, cb);
    for (n, &(i, j)) in pairs.iter().enumerate() {
        let key = format!("#{n}");
        if let Some(e) = ca.sub.get_mut(a.sub_resources[i].id.as_str()) {
            e.1 = key.clone();
        }
        if let Some(e) = cb.sub.get_mut(b.sub_resources[j].id.as_str()) {
            e.1 = key;
        }
    }
    for (i, sa) in a.sub_resources.iter().enumerate() {
        if !pairs.iter().any(|p| p.0 == i) {
            if let Some(e) = ca.sub.get_mut(sa.id.as_str()) {
                e.1 = format!("a{i}");
            }
        }
    }
    for (j, sb) in b.sub_resources.iter().enumerate() {
        if !pairs.iter().any(|p| p.1 == j) {
            if let Some(e) = cb.sub.get_mut(sb.id.as_str()) {
                e.1 = format!("b{j}");
            }
        }
    }
    let ca: &Ctx = ca;
    let cb: &Ctx = cb;
    let pair_of_b: HashMap<usize, usize> = pairs.iter().map(|&(i, j)| (j, i)).collect();
    for (j, sb) in b.sub_resources.iter().enumerate() {
        match pair_of_b.get(&j) {
            None => out.push(ResChange {
                kind: ChangeKind::Added,
                res_kind: ResKind::Sub,
                id: sb.id.clone(),
                type_: Some(sb.type_.clone()),
                path: None,
                props: Vec::new(),
            }),
            Some(&i) => {
                let sa = &a.sub_resources[i];
                let props = diff_props(&sa.props, ca, &sb.props, cb);
                if !props.is_empty() {
                    out.push(ResChange {
                        kind: ChangeKind::Changed,
                        res_kind: ResKind::Sub,
                        id: sb.id.clone(),
                        type_: Some(sb.type_.clone()),
                        path: None,
                        props,
                    });
                }
            }
        }
    }
    let matched: HashSet<usize> = pairs.iter().map(|p| p.0).collect();
    for (i, sa) in a.sub_resources.iter().enumerate() {
        if !matched.contains(&i) {
            out.push(ResChange {
                kind: ChangeKind::Removed,
                res_kind: ResKind::Sub,
                id: sa.id.clone(),
                type_: Some(sa.type_.clone()),
                path: None,
                props: Vec::new(),
            });
        }
    }

    // The `[resource]` body of a .tres.
    let empty = Props::new();
    let (pa, pb) = (
        a.resource.as_ref().map(|r| &r.props).unwrap_or(&empty),
        b.resource.as_ref().map(|r| &r.props).unwrap_or(&empty),
    );
    if a.resource.is_some() || b.resource.is_some() {
        let props = diff_props(pa, ca, pb, cb);
        if !props.is_empty() {
            out.push(ResChange {
                kind: ChangeKind::Changed,
                res_kind: ResKind::Main,
                id: String::new(),
                type_: b.header.type_.clone().or_else(|| a.header.type_.clone()),
                path: None,
                props,
            });
        }
    }
    out
}

// ---------------------------------------------------------------------------------------------------------
// connections

fn conn_key(signal: &str, from: &str, to: &str, method: &str) -> String {
    format!("{signal}\u{1}{from}\u{1}{to}\u{1}{method}")
}

fn diff_connections(
    a: &GodotDoc,
    b: &GodotDoc,
    key_map: &HashMap<String, String>,
) -> Vec<ConnChange> {
    let map = |p: &str| key_map.get(p).cloned().unwrap_or_else(|| p.to_string());
    let ws = |s: &Option<String>| {
        s.as_ref()
            .map(|v| v.chars().filter(|c| !c.is_whitespace()).collect::<String>())
    };
    let mut used_a = vec![false; a.connections.len()];
    let mut out = Vec::new();
    for cb in &b.connections {
        let kb = conn_key(&cb.signal, &cb.from, &cb.to, &cb.method);
        let hit = a.connections.iter().enumerate().position(|(i, ca)| {
            !used_a[i] && conn_key(&ca.signal, &map(&ca.from), &map(&ca.to), &ca.method) == kb
        });
        match hit {
            Some(i) => {
                used_a[i] = true;
                let ca = &a.connections[i];
                let mut props = Vec::new();
                if ws(&ca.flags) != ws(&cb.flags) {
                    props.push(PropChange {
                        key: "flags".into(),
                        old: ca.flags.clone(),
                        new: cb.flags.clone(),
                    });
                }
                if ws(&ca.binds) != ws(&cb.binds) {
                    props.push(PropChange {
                        key: "binds".into(),
                        old: ca.binds.clone(),
                        new: cb.binds.clone(),
                    });
                }
                if !props.is_empty() {
                    out.push(ConnChange {
                        kind: ChangeKind::Changed,
                        signal: cb.signal.clone(),
                        from: cb.from.clone(),
                        to: cb.to.clone(),
                        method: cb.method.clone(),
                        props,
                    });
                }
            }
            None => out.push(ConnChange {
                kind: ChangeKind::Added,
                signal: cb.signal.clone(),
                from: cb.from.clone(),
                to: cb.to.clone(),
                method: cb.method.clone(),
                props: Vec::new(),
            }),
        }
    }
    for (i, ca) in a.connections.iter().enumerate() {
        if !used_a[i] {
            out.push(ConnChange {
                kind: ChangeKind::Removed,
                signal: ca.signal.clone(),
                from: ca.from.clone(),
                to: ca.to.clone(),
                method: ca.method.clone(),
                props: Vec::new(),
            });
        }
    }
    out
}

// ---------------------------------------------------------------------------------------------------------
// entry points

/// Diffs two parsed documents. Never fails.
pub fn diff_docs(a: &GodotDoc, b: &GodotDoc) -> SceneDiff {
    let mut ca = Ctx::new(a);
    let mut cb = Ctx::new(b);
    // Resources first: pairing the sub resources gives both sides stable keys for `SubResource(..)` values.
    let resources = diff_resources(a, &mut ca, b, &mut cb);
    if a.other != b.other {
        // Sections this module does not model: never claim "no changes" when one of them changed.
        return SceneDiff::fallback("sections this viewer does not know changed");
    }
    let (mut nodes, key_map) = diff_nodes(a, &ca, b, &cb);
    diff_editable(a, b, &key_map, &mut nodes);
    let connections = diff_connections(a, b, &key_map);
    SceneDiff {
        nodes,
        resources,
        connections,
        fallback_reason: None,
    }
}

/// Parses both texts and diffs them. A missing side (`None`) is an empty document. A parse failure or a file over
/// the size limit gives a [`SceneDiff`] with `fallback_reason` set.
pub fn diff_texts(a: Option<&str>, b: Option<&str>) -> SceneDiff {
    let parse = |t: Option<&str>, side: &str| -> Result<Option<GodotDoc>, String> {
        match t {
            None => Ok(None),
            Some(t) => godot_text::parse(t)
                .map(Some)
                .map_err(|e| format!("{side}: {e}")),
        }
    };
    let (da, db) = match (parse(a, "old"), parse(b, "new")) {
        (Ok(a), Ok(b)) => (a, b),
        (Err(e), _) | (_, Err(e)) => return SceneDiff::fallback(e),
    };
    let proto = da.as_ref().or(db.as_ref());
    let Some(proto) = proto else {
        return SceneDiff::default();
    };
    let empty = empty_like(proto);
    diff_docs(da.as_ref().unwrap_or(&empty), db.as_ref().unwrap_or(&empty))
}

pub(crate) fn empty_like(doc: &GodotDoc) -> GodotDoc {
    GodotDoc {
        header: doc.header.clone(),
        ext_resources: Vec::new(),
        sub_resources: Vec::new(),
        nodes: Vec::new(),
        connections: Vec::new(),
        editable: Vec::new(),
        resource: if doc.resource.is_some() {
            Some(Default::default())
        } else {
            None
        },
        other: Vec::new(),
        editable_meta: Vec::new(),
        layout: Vec::new(),
        header_gap: 0,
        leading_blank: 0,
        bom: false,
        crlf: false,
        final_newline: true,
    }
}

/// Reads one side. `Ok(None)` when the file does not exist there.
fn read_side(project: &str, file: &str, rev: &str) -> Result<Option<String>, String> {
    if rev.is_empty() {
        return Ok(None);
    }
    if rev == REV_WORKTREE {
        let p = std::path::Path::new(project).join(file);
        return match std::fs::metadata(&p) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e.to_string()),
            Ok(m) if m.len() as usize > godot_text::MAX_BYTES => {
                Err(format!("file too large ({} bytes)", m.len()))
            }
            Ok(_) => std::fs::read(&p)
                .map(|b| Some(String::from_utf8_lossy(&b).into_owned()))
                .map_err(|e| e.to_string()),
        };
    }
    // `./` makes the path relative to the project folder, like the disk read and `git diff -- <file>`.
    // git object names use `/` only; a Windows path would read as a missing file.
    let file = file.replace('\\', "/");
    if rev.starts_with('-') {
        return Err("That is not a valid revision.".into());
    }
    let spec = if rev == REV_INDEX {
        format!(":0:./{file}")
    } else {
        format!("{rev}:./{file}")
    };
    let out = crate::git_helpers::git_raw(project, ["show", &spec]).map_err(|e| e.to_string())?;
    if out.status.success() {
        if out.stdout.len() > godot_text::MAX_BYTES {
            return Err(format!("file too large ({} bytes)", out.stdout.len()));
        }
        return Ok(Some(String::from_utf8_lossy(&out.stdout).into_owned()));
    }
    let err = String::from_utf8_lossy(&out.stderr).to_lowercase();
    let absent = err.contains("does not exist")
        || err.contains("exists on disk, but not in")
        || err.contains("not in the index");
    // `<commit>^` of a root commit has no parent, and a repository without commits has no HEAD: no file there.
    let no_commit = (rev.ends_with('^') || rev == "HEAD")
        && (err.contains("unknown revision")
            || err.contains("bad revision")
            || err.contains("invalid object name")
            || err.contains("ambiguous argument"));
    if absent || no_commit {
        Ok(None)
    } else {
        Err(err.trim().to_string())
    }
}

/// Scene diff of `file` between two revisions: a commit-ish, `:0` for the index, `WORKTREE` for the file on disk,
/// or an empty string for "does not exist". Never an error: problems come back as `fallback_reason`.
pub async fn git_scene_diff(path: String, file: String, rev_a: String, rev_b: String) -> SceneDiff {
    tokio::task::spawn_blocking(move || {
        let a = read_side(&path, &file, &rev_a);
        let b = read_side(&path, &file, &rev_b);
        match (a, b) {
            (Ok(a), Ok(b)) => diff_texts(a.as_deref(), b.as_deref()),
            (Err(e), _) | (_, Err(e)) => SceneDiff::fallback(e),
        }
    })
    .await
    .unwrap_or_else(|e| SceneDiff::fallback(e.to_string()))
}

// ---------------------------------------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    const BASE: &str = r#"[gd_scene load_steps=4 format=3 uid="uid://aaaa"]

[ext_resource type="Script" path="res://player.gd" id="1_abc"]
[ext_resource type="Texture2D" path="res://icon.svg" id="2_def"]

[sub_resource type="RectangleShape2D" id="RectangleShape2D_x1"]
size = Vector2(32, 48)

[node name="Level" type="Node2D"]
script = ExtResource("1_abc")

[node name="Player" type="CharacterBody2D" parent="."]
position = Vector2(64, 96)

[node name="Sprite2D" type="Sprite2D" parent="Player"]
texture = ExtResource("2_def")

[node name="Hitbox" type="CollisionShape2D" parent="Player"]
shape = SubResource("RectangleShape2D_x1")

[node name="Enemy" type="Node2D" parent="."]

[connection signal="body_entered" from="Player" to="." method="_on_body"]
"#;

    fn d(a: &str, b: &str) -> SceneDiff {
        diff_texts(Some(a), Some(b))
    }

    fn node<'a>(diff: &'a SceneDiff, path: &str) -> &'a NodeChange {
        diff.nodes
            .iter()
            .find(|n| n.path == path)
            .unwrap_or_else(|| panic!("no change for {path}: {:?}", diff.nodes))
    }

    #[test]
    fn identical_files_have_no_changes() {
        let diff = d(BASE, BASE);
        assert!(diff.is_empty(), "{diff:?}");
        assert!(diff.fallback_reason.is_none());
    }

    #[test]
    fn added_node_appears_as_added_with_its_type() {
        let b = format!("{BASE}\n[node name=\"Coin\" type=\"Area2D\" parent=\"Player\"]\n");
        let diff = d(BASE, &b);
        assert_eq!(diff.nodes.len(), 1);
        let c = node(&diff, "Player/Coin");
        assert_eq!(c.kind, NodeChangeKind::Added);
        assert_eq!(c.type_.as_deref(), Some("Area2D"));
    }

    #[test]
    fn removed_node_is_reported() {
        let b = BASE.replace("[node name=\"Enemy\" type=\"Node2D\" parent=\".\"]\n", "");
        let diff = d(BASE, &b);
        assert_eq!(diff.nodes.len(), 1);
        let c = node(&diff, "Enemy");
        assert_eq!(c.kind, NodeChangeKind::Removed);
        assert_eq!(c.type_.as_deref(), Some("Node2D"));
    }

    #[test]
    fn changed_position_is_a_prop_change_with_old_and_new() {
        let b = BASE.replace("Vector2(64, 96)", "Vector2(80, 96)");
        let diff = d(BASE, &b);
        assert_eq!(diff.nodes.len(), 1);
        let c = node(&diff, "Player");
        assert_eq!(c.kind, NodeChangeKind::Changed);
        assert_eq!(
            c.props,
            vec![PropChange {
                key: "position".into(),
                old: Some("Vector2(64, 96)".into()),
                new: Some("Vector2(80, 96)".into())
            }]
        );
    }

    #[test]
    fn whitespace_only_value_changes_are_ignored() {
        let b = BASE.replace("Vector2(64, 96)", "Vector2( 64,96 )");
        assert!(d(BASE, &b).is_empty());
    }

    #[test]
    fn reordered_nodes_alone_produce_no_changes() {
        let b = r#"[gd_scene load_steps=4 format=3 uid="uid://aaaa"]

[ext_resource type="Script" path="res://player.gd" id="1_abc"]
[ext_resource type="Texture2D" path="res://icon.svg" id="2_def"]

[sub_resource type="RectangleShape2D" id="RectangleShape2D_x1"]
size = Vector2(32, 48)

[node name="Level" type="Node2D"]
script = ExtResource("1_abc")

[node name="Enemy" type="Node2D" parent="."]

[node name="Player" type="CharacterBody2D" parent="."]
position = Vector2(64, 96)

[node name="Hitbox" type="CollisionShape2D" parent="Player"]
shape = SubResource("RectangleShape2D_x1")

[node name="Sprite2D" type="Sprite2D" parent="Player"]
texture = ExtResource("2_def")

[connection signal="body_entered" from="Player" to="." method="_on_body"]
"#;
        let diff = d(BASE, b);
        assert!(diff.is_empty(), "{diff:?}");
    }

    #[test]
    fn renumbered_ids_and_uid_changes_are_not_changes() {
        let b = BASE
            .replace("uid://aaaa", "uid://bbbb")
            .replace("1_abc", "7_zzz")
            .replace("2_def", "9_qqq")
            .replace("RectangleShape2D_x1", "RectangleShape2D_new77")
            .replace("load_steps=4", "load_steps=9");
        let diff = d(BASE, &b);
        assert!(diff.is_empty(), "{diff:?}");
    }

    #[test]
    fn swapping_the_texture_shows_resource_paths_not_ids() {
        let b = BASE.replace("res://icon.svg", "res://other.svg");
        let diff = d(BASE, &b);
        let c = node(&diff, "Player/Sprite2D");
        assert_eq!(
            c.props[0].old.as_deref(),
            Some("ExtResource(\"res://icon.svg\")")
        );
        assert_eq!(
            c.props[0].new.as_deref(),
            Some("ExtResource(\"res://other.svg\")")
        );
        assert!(diff
            .resources
            .iter()
            .any(|r| r.res_kind == ResKind::Ext && r.kind == ChangeKind::Added));
        assert!(diff
            .resources
            .iter()
            .any(|r| r.res_kind == ResKind::Ext && r.kind == ChangeKind::Removed));
    }

    #[test]
    fn renamed_node_with_same_type_parent_and_props_is_a_rename() {
        let b = BASE.replace("name=\"Enemy\"", "name=\"Boss\"");
        let diff = d(BASE, &b);
        assert_eq!(diff.nodes.len(), 1, "{diff:?}");
        let c = node(&diff, "Boss");
        assert_eq!(c.kind, NodeChangeKind::Renamed);
        assert_eq!(c.old_path.as_deref(), Some("Enemy"));
        assert_eq!(c.old_name.as_deref(), Some("Enemy"));
    }

    #[test]
    fn children_of_a_renamed_node_follow_it() {
        let b = BASE
            .replace("name=\"Player\"", "name=\"Hero\"")
            .replace("parent=\"Player\"", "parent=\"Hero\"")
            .replace("from=\"Player\"", "from=\"Hero\"");
        let diff = d(BASE, &b);
        assert_eq!(diff.nodes.len(), 1, "{diff:?}");
        assert_eq!(node(&diff, "Hero").kind, NodeChangeKind::Renamed);
        assert!(diff.connections.is_empty(), "{:?}", diff.connections);
    }

    #[test]
    fn moved_node_is_a_move_not_remove_and_add() {
        let b = BASE.replace(
            "[node name=\"Sprite2D\" type=\"Sprite2D\" parent=\"Player\"]",
            "[node name=\"Sprite2D\" type=\"Sprite2D\" parent=\"Enemy\"]",
        );
        let diff = d(BASE, &b);
        assert_eq!(diff.nodes.len(), 1, "{diff:?}");
        let c = node(&diff, "Enemy/Sprite2D");
        assert_eq!(c.kind, NodeChangeKind::Moved);
        assert_eq!(c.old_path.as_deref(), Some("Player/Sprite2D"));
    }

    #[test]
    fn sub_resource_edit_shows_under_resources_only() {
        let b = BASE.replace("Vector2(32, 48)", "Vector2(32, 64)");
        let diff = d(BASE, &b);
        assert!(diff.nodes.is_empty(), "{:?}", diff.nodes);
        assert_eq!(diff.resources.len(), 1);
        let r = &diff.resources[0];
        assert_eq!((r.res_kind, r.kind), (ResKind::Sub, ChangeKind::Changed));
        assert_eq!(r.type_.as_deref(), Some("RectangleShape2D"));
        assert_eq!(r.props[0].key, "size");
        assert_eq!(r.props[0].new.as_deref(), Some("Vector2(32, 64)"));
    }

    #[test]
    fn sub_resource_edit_with_renumbered_id_still_pairs() {
        let b = BASE
            .replace("Vector2(32, 48)", "Vector2(32, 64)")
            .replace("RectangleShape2D_x1", "RectangleShape2D_zz9");
        let diff = d(BASE, &b);
        assert!(diff.nodes.is_empty(), "{:?}", diff.nodes);
        assert_eq!(diff.resources.len(), 1);
        assert_eq!(diff.resources[0].kind, ChangeKind::Changed);
    }

    #[test]
    fn connections_added_removed_and_changed() {
        let b = BASE.replace(
            "method=\"_on_body\"]",
            "method=\"_on_body\" flags=3]\n[connection signal=\"ready\" from=\".\" to=\"Enemy\" method=\"_go\"]",
        );
        let diff = d(BASE, &b);
        assert_eq!(diff.connections.len(), 2, "{:?}", diff.connections);
        assert!(diff
            .connections
            .iter()
            .any(|c| c.kind == ChangeKind::Changed
                && c.signal == "body_entered"
                && c.props[0].key == "flags"));
        assert!(diff
            .connections
            .iter()
            .any(|c| c.kind == ChangeKind::Added && c.signal == "ready"));
        let none = BASE.replace(
            "[connection signal=\"body_entered\" from=\"Player\" to=\".\" method=\"_on_body\"]\n",
            "",
        );
        let diff = d(BASE, &none);
        assert_eq!(diff.connections.len(), 1);
        assert_eq!(diff.connections[0].kind, ChangeKind::Removed);
    }

    #[test]
    fn group_changes_are_reported() {
        let b = BASE.replace(
            "[node name=\"Enemy\" type=\"Node2D\" parent=\".\"]",
            "[node name=\"Enemy\" type=\"Node2D\" parent=\".\" groups=[\"bad\"]]",
        );
        let diff = d(BASE, &b);
        let c = node(&diff, "Enemy");
        assert_eq!(c.props[0].key, "groups");
        assert_eq!(c.props[0].new.as_deref(), Some("[\"bad\"]"));
    }

    #[test]
    fn instanced_scene_shows_its_path() {
        let a = "[gd_scene load_steps=2 format=3]\n\n[ext_resource type=\"PackedScene\" path=\"res://slime.tscn\" id=\"1_a\"]\n\n[node name=\"Level\" type=\"Node2D\"]\n";
        let b = format!("{a}\n[node name=\"Slime\" parent=\".\" instance=ExtResource(\"1_a\")]\nposition = Vector2(1, 2)\n");
        let diff = d(a, &b);
        let c = node(&diff, "Slime");
        assert_eq!(c.kind, NodeChangeKind::Added);
        assert_eq!(c.instance.as_deref(), Some("res://slime.tscn"));
    }

    #[test]
    fn tres_resource_body_changes() {
        let a = "[gd_resource type=\"Theme\" format=3]\n\n[resource]\ndefault_font_size = 12\n";
        let b = "[gd_resource type=\"Theme\" format=3]\n\n[resource]\ndefault_font_size = 14\n";
        let diff = d(a, b);
        assert_eq!(diff.resources.len(), 1);
        assert_eq!(diff.resources[0].res_kind, ResKind::Main);
        assert_eq!(diff.resources[0].props[0].new.as_deref(), Some("14"));
    }

    #[test]
    fn new_file_is_all_added_and_deleted_file_all_removed() {
        let added = diff_texts(None, Some(BASE));
        assert!(added.nodes.iter().all(|n| n.kind == NodeChangeKind::Added));
        assert_eq!(added.nodes.len(), 5);
        let removed = diff_texts(Some(BASE), None);
        assert!(removed
            .nodes
            .iter()
            .all(|n| n.kind == NodeChangeKind::Removed));
        assert_eq!(removed.nodes.len(), 5);
    }

    #[test]
    fn unparseable_file_sets_fallback_reason() {
        let diff = d(BASE, "[node name=\"A\" type=\n");
        assert!(diff.fallback_reason.is_some());
        assert!(diff.nodes.is_empty());
        let diff = d("not a scene at all", BASE);
        assert!(diff.fallback_reason.unwrap().starts_with("old: "));
    }

    #[test]
    fn too_large_file_falls_back() {
        let big = format!(
            "[gd_scene format=3]\n\n[node name=\"A\" type=\"Node\"]\nblob = \"{}\"\n",
            "x".repeat(godot_text::MAX_BYTES + 10)
        );
        let diff = d(BASE, &big);
        assert!(diff.fallback_reason.is_some());
    }

    #[test]
    fn godot3_format2_scene_diffs() {
        let a = "[gd_scene load_steps=2 format=2]\n\n[ext_resource path=\"res://a.png\" type=\"Texture\" id=1]\n\n[node name=\"Root\" type=\"Node2D\"]\n\n[node name=\"S\" type=\"Sprite\" parent=\".\"]\ntexture = ExtResource( 1 )\n";
        let b = a
            .replace("id=1", "id=5")
            .replace("ExtResource( 1 )", "ExtResource( 5 )")
            .replace("texture =", "position = Vector2( 1, 2 )\ntexture =");
        let diff = d(a, &b);
        assert_eq!(diff.nodes.len(), 1, "{diff:?}");
        assert_eq!(node(&diff, "S").props[0].key, "position");
    }

    #[test]
    fn crlf_and_lf_versions_of_a_file_are_equal() {
        let crlf = BASE.replace('\n', "\r\n");
        assert!(d(BASE, &crlf).is_empty());
    }

    #[test]
    fn editable_children_changes_are_reported_on_the_node() {
        let a = "[gd_scene format=3]\n\n[ext_resource type=\"PackedScene\" path=\"res://slime.tscn\" id=\"1_a\"]\n\n[node name=\"Level\" type=\"Node2D\"]\n\n[node name=\"Slime\" parent=\".\" instance=ExtResource(\"1_a\")]\n";
        let b = format!("{a}\n[editable path=\"Slime\"]\n");
        let diff = d(a, &b);
        assert_eq!(diff.nodes.len(), 1, "{diff:?}");
        let c = node(&diff, "Slime");
        assert_eq!(
            c.props,
            vec![PropChange {
                key: "editable".into(),
                old: None,
                new: Some("true".into())
            }]
        );
        let back = d(&b, a);
        assert_eq!(node(&back, "Slime").props[0].old.as_deref(), Some("true"));
        assert!(d(&b, &b).is_empty());
    }

    #[test]
    fn changed_unknown_sections_fall_back_instead_of_claiming_no_changes() {
        let a = format!("{BASE}\n[future_section x=1]\nfoo = 1\n");
        let b = format!("{BASE}\n[future_section x=1]\nfoo = 2\n");
        assert!(d(&a, &b).fallback_reason.is_some());
        assert!(d(&a, &a).is_empty());
    }

    #[test]
    fn swapping_to_another_sub_resource_of_the_same_type_is_visible() {
        let a = "[gd_scene format=3]\n\n[sub_resource type=\"RectangleShape2D\" id=\"R_1\"]\nsize = Vector2(1, 1)\n\n[node name=\"A\" type=\"CollisionShape2D\"]\nshape = SubResource(\"R_1\")\n";
        let b = "[gd_scene format=3]\n\n[sub_resource type=\"RectangleShape2D\" id=\"R_1\"]\nsize = Vector2(1, 1)\n\n[sub_resource type=\"RectangleShape2D\" id=\"R_2\"]\nsize = Vector2(9, 9)\n\n[node name=\"A\" type=\"CollisionShape2D\"]\nshape = SubResource(\"R_2\")\n";
        let diff = d(a, b);
        let c = node(&diff, ".");
        assert_ne!(c.props[0].old, c.props[0].new, "{c:?}");
        assert!(c.props[0].new.as_deref().unwrap().contains("R_2"));
    }
}

#[cfg(test)]
mod git_tests {
    use super::*;
    use std::fs;
    use std::path::{Path, PathBuf};

    const SCENE: &str =
        "[gd_scene format=3]\n\n[node name=\"Level\" type=\"Node2D\"]\nspeed = 1.0\n";

    fn sh(dir: &Path, args: &[&str]) -> String {
        let base = [
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t",
            "-c",
            "commit.gpgsign=false",
            "-c",
            "core.autocrlf=false",
        ];
        let all: Vec<&str> = base.iter().copied().chain(args.iter().copied()).collect();
        crate::git_helpers::git_cmd(dir.to_str().unwrap(), all).unwrap()
    }

    struct Repo {
        root: PathBuf,
        dir: PathBuf,
    }

    impl Repo {
        fn new(name: &str) -> Repo {
            let root = std::env::temp_dir()
                .join(format!("godothub-scenediff-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            let dir = root.join("repo");
            fs::create_dir_all(&dir).unwrap();
            sh(&dir, &["init", "-q"]);
            Repo { root, dir }
        }
        fn p(&self) -> String {
            self.dir.to_str().unwrap().to_string()
        }
        fn write(&self, file: &str, body: &str) {
            let t = self.dir.join(file);
            fs::create_dir_all(t.parent().unwrap()).unwrap();
            fs::write(t, body).unwrap();
        }
        fn diff(&self, file: &str, a: &str, b: &str) -> SceneDiff {
            run(git_scene_diff(self.p(), file.into(), a.into(), b.into()))
        }
    }

    fn run<F: std::future::Future>(f: F) -> F::Output {
        tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap()
            .block_on(f)
    }

    impl Drop for Repo {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.root);
        }
    }

    #[test]
    fn untracked_file_is_all_added_between_index_and_worktree() {
        let r = Repo::new("untracked");
        r.write("a.tscn", SCENE);
        let d = r.diff("a.tscn", REV_INDEX, REV_WORKTREE);
        assert!(d.fallback_reason.is_none(), "{d:?}");
        assert_eq!(d.nodes.len(), 1);
        assert_eq!(d.nodes[0].kind, NodeChangeKind::Added);
    }

    #[test]
    fn staged_new_file_in_a_repo_without_commits_compares_against_nothing() {
        let r = Repo::new("nocommit");
        r.write("a.tscn", SCENE);
        sh(&r.dir, &["add", "."]);
        let d = r.diff("a.tscn", "HEAD", REV_INDEX);
        assert!(d.fallback_reason.is_none(), "{d:?}");
        assert_eq!(d.nodes.len(), 1);
        assert_eq!(d.nodes[0].kind, NodeChangeKind::Added);
    }

    #[test]
    fn modified_staged_and_unstaged_sides() {
        let r = Repo::new("modified");
        r.write("lvl/a.tscn", SCENE);
        sh(&r.dir, &["add", "."]);
        sh(&r.dir, &["commit", "-q", "-m", "one"]);
        r.write("lvl/a.tscn", &SCENE.replace("1.0", "2.0"));
        sh(&r.dir, &["add", "."]);
        r.write("lvl/a.tscn", &SCENE.replace("1.0", "3.0"));
        let staged = r.diff("lvl/a.tscn", "HEAD", REV_INDEX);
        assert_eq!(
            staged.nodes[0].props[0].new.as_deref(),
            Some("2.0"),
            "{staged:?}"
        );
        let unstaged = r.diff("lvl/a.tscn", REV_INDEX, REV_WORKTREE);
        assert_eq!(unstaged.nodes[0].props[0].old.as_deref(), Some("2.0"));
        assert_eq!(unstaged.nodes[0].props[0].new.as_deref(), Some("3.0"));
    }

    #[test]
    fn commit_against_its_parent_including_a_root_commit_and_a_deleted_file() {
        let r = Repo::new("commits");
        r.write("a.tscn", SCENE);
        sh(&r.dir, &["add", "."]);
        sh(&r.dir, &["commit", "-q", "-m", "root"]);
        let root = sh(&r.dir, &["rev-parse", "HEAD"]).trim().to_string();
        let d = r.diff("a.tscn", &format!("{root}^"), &root);
        assert!(d.fallback_reason.is_none(), "{d:?}");
        assert_eq!(d.nodes[0].kind, NodeChangeKind::Added);
        fs::remove_file(r.dir.join("a.tscn")).unwrap();
        sh(&r.dir, &["add", "-A"]);
        sh(&r.dir, &["commit", "-q", "-m", "gone"]);
        let gone = sh(&r.dir, &["rev-parse", "HEAD"]).trim().to_string();
        let d = r.diff("a.tscn", &format!("{gone}^"), &gone);
        assert!(d.fallback_reason.is_none(), "{d:?}");
        assert_eq!(d.nodes[0].kind, NodeChangeKind::Removed);
    }

    #[test]
    fn a_bad_revision_or_broken_file_is_a_fallback_not_an_error() {
        let r = Repo::new("bad");
        r.write("a.tscn", SCENE);
        sh(&r.dir, &["add", "."]);
        sh(&r.dir, &["commit", "-q", "-m", "one"]);
        assert!(r
            .diff("a.tscn", "no-such-rev", REV_WORKTREE)
            .fallback_reason
            .is_some());
        r.write("a.tscn", "[node name=\"A\" type=\n");
        assert!(r
            .diff("a.tscn", "HEAD", REV_WORKTREE)
            .fallback_reason
            .is_some());
    }
}
