//! Parser and serialiser for Godot text resources (`.tscn` / `.tres`, text format 2 and 3).
//!
//! The model keeps property values as source text. Layout details that matter for a lossless round trip
//! (attribute order, blank lines between sections, line endings, BOM, trailing newline, unknown sections)
//! are kept, so `serialize(parse(text)) == text` for any file written by Godot.
//!
//! Node identity path: `parent + "/" + name`, with the root node (no parent) being `"."`. Note this makes
//! a direct child of the root `"./Child"` and a grandchild `"Child/Grand"`; the path is an identity key, not
//! a Godot `NodePath`.

use std::fmt;

/// Files larger than this are not parsed; callers fall back to the text diff.
pub const MAX_BYTES: usize = 20 * 1024 * 1024;
const MAX_HEADER_LINES: usize = 64;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GodotTextError {
    Malformed { line: usize, msg: String },
    TooLarge { bytes: usize },
}

impl fmt::Display for GodotTextError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            GodotTextError::Malformed { line, msg } => write!(f, "line {line}: {msg}"),
            GodotTextError::TooLarge { bytes } => write!(f, "file too large ({bytes} bytes)"),
        }
    }
}

impl std::error::Error for GodotTextError {}

impl From<GodotTextError> for crate::error::AppError {
    fn from(e: GodotTextError) -> Self {
        crate::error::AppError::Message(e.to_string())
    }
}

pub type Result<T> = std::result::Result<T, GodotTextError>;

fn bad<T>(line: usize, msg: impl Into<String>) -> Result<T> {
    Err(GodotTextError::Malformed { line, msg: msg.into() })
}

/// Attribute layout of a section header: source order, keys written unquoted (Godot 3 `id=1`) and attributes
/// that have no typed field.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct AttrMeta {
    pub order: Vec<String>,
    pub bare: Vec<String>,
    pub extra: Vec<(String, String)>,
    pub groups_raw: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HeaderKind {
    Scene,
    Resource,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Header {
    pub kind: HeaderKind,
    pub format: u8,
    pub uid: Option<String>,
    pub load_steps: Option<u32>,
    /// `type="..."` of a `gd_resource`.
    pub type_: Option<String>,
    pub meta: AttrMeta,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExtRes {
    pub type_: Option<String>,
    pub uid: Option<String>,
    pub path: String,
    pub id: String,
    pub meta: AttrMeta,
}

/// Property lines are `(key, value)`; an entry with an empty key is a raw line (comment or blank) kept verbatim.
pub type Props = Vec<(String, String)>;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SubRes {
    pub type_: String,
    pub id: String,
    pub props: Props,
    pub meta: AttrMeta,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Node {
    pub name: String,
    pub type_: Option<String>,
    pub parent: Option<String>,
    /// Source text, e.g. `ExtResource("2_def34")`.
    pub instance: Option<String>,
    pub groups: Vec<String>,
    pub props: Props,
    pub meta: AttrMeta,
}

impl Node {
    /// Identity path: `parent + "/" + name`, `"."` for the root.
    pub fn path(&self) -> String {
        match &self.parent {
            None => ".".to_string(),
            Some(p) => format!("{p}/{}", self.name),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Connection {
    pub signal: String,
    pub from: String,
    pub to: String,
    pub method: String,
    /// Source text.
    pub flags: Option<String>,
    /// Source text.
    pub binds: Option<String>,
    pub meta: AttrMeta,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Editable {
    pub path: String,
    pub meta: AttrMeta,
}

/// The `[resource]` body of a `.tres`.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ResourceBody {
    pub props: Props,
    pub meta: AttrMeta,
}

/// Unknown section, preserved verbatim: the (possibly multi line) header text and the physical body lines.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RawSection {
    pub header: String,
    pub body: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SecKind {
    Ext,
    Sub,
    Node,
    Conn,
    Editable,
    Resource,
    Other,
}

/// Position of a section in file order, plus the blank lines that follow it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SecRef {
    pub kind: SecKind,
    pub idx: usize,
    pub gap: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GodotDoc {
    pub header: Header,
    pub ext_resources: Vec<ExtRes>,
    pub sub_resources: Vec<SubRes>,
    pub nodes: Vec<Node>,
    pub connections: Vec<Connection>,
    pub editable: Vec<String>,
    pub resource: Option<ResourceBody>,
    pub other: Vec<RawSection>,
    // layout
    pub editable_meta: Vec<AttrMeta>,
    pub layout: Vec<SecRef>,
    pub header_gap: usize,
    pub leading_blank: usize,
    pub bom: bool,
    pub crlf: bool,
    pub final_newline: bool,
}

// ---------------------------------------------------------------------------------------------------------
// scanning helpers

fn is_ws(b: u8) -> bool {
    b == b' ' || b == b'\t' || b == b'\n' || b == b'\r'
}

enum HeadScan {
    Done { tag: String, attrs: Vec<(String, String)>, rest: String },
    Incomplete,
    Bad(String),
}

/// Scans `[tag key=value ...]`. Values may contain strings with `]`, nested brackets and parentheses.
fn scan_header(s: &str) -> HeadScan {
    let b = s.as_bytes();
    let n = b.len();
    if n == 0 || b[0] != b'[' {
        return HeadScan::Bad("expected '['".into());
    }
    let mut i = 1;
    let ts = i;
    while i < n && !is_ws(b[i]) && b[i] != b']' {
        i += 1;
    }
    if i >= n {
        return HeadScan::Incomplete;
    }
    let tag = s[ts..i].to_string();
    if tag.is_empty() {
        return HeadScan::Bad("empty section name".into());
    }
    let mut attrs = Vec::new();
    loop {
        while i < n && is_ws(b[i]) {
            i += 1;
        }
        if i >= n {
            return HeadScan::Incomplete;
        }
        if b[i] == b']' {
            return HeadScan::Done { tag, attrs, rest: s[i + 1..].to_string() };
        }
        let ks = i;
        while i < n && b[i] != b'=' && !is_ws(b[i]) && b[i] != b']' {
            i += 1;
        }
        if i >= n {
            return HeadScan::Incomplete;
        }
        if b[i] != b'=' || i == ks {
            return HeadScan::Bad("expected key=value in section header".into());
        }
        let key = s[ks..i].to_string();
        i += 1;
        // `binds= [..]` has a space after the `=`.
        while i < n && (b[i] == b' ' || b[i] == b'\t') {
            i += 1;
        }
        let vs = i;
        let mut depth = 0i32;
        let mut in_str = false;
        loop {
            if i >= n {
                return HeadScan::Incomplete;
            }
            let c = b[i];
            if in_str {
                if c == b'\\' {
                    i += 2;
                    continue;
                }
                if c == b'"' {
                    in_str = false;
                }
                i += 1;
                continue;
            }
            match c {
                b'"' => in_str = true,
                b'(' | b'[' | b'{' => depth += 1,
                b')' | b'}' => {
                    depth -= 1;
                    if depth < 0 {
                        return HeadScan::Bad("unbalanced brackets in section header".into());
                    }
                }
                b']' => {
                    if depth == 0 {
                        break;
                    }
                    depth -= 1;
                }
                c if is_ws(c) && depth == 0 => break,
                _ => {}
            }
            i += 1;
        }
        if i == vs {
            return HeadScan::Bad("empty attribute value".into());
        }
        attrs.push((key, s[vs..i].to_string()));
    }
}

#[derive(Default)]
struct ValState {
    depth: i32,
    in_str: bool,
}

impl ValState {
    fn open(&self) -> bool {
        self.depth > 0 || self.in_str
    }

    /// Returns false on a closing bracket with nothing open.
    fn feed(&mut self, line: &str) -> bool {
        let b = line.as_bytes();
        let mut i = 0;
        while i < b.len() {
            let c = b[i];
            if self.in_str {
                if c == b'\\' {
                    i += 2;
                    continue;
                }
                if c == b'"' {
                    self.in_str = false;
                }
            } else {
                match c {
                    b'"' => self.in_str = true,
                    b'(' | b'[' | b'{' => self.depth += 1,
                    b')' | b']' | b'}' => {
                        self.depth -= 1;
                        if self.depth < 0 {
                            return false;
                        }
                    }
                    _ => {}
                }
            }
            i += 1;
        }
        true
    }
}

struct Body {
    props: Props,
    phys: Vec<String>,
    gap: usize,
    next: usize,
}

/// Reads body lines up to the next section header. `strict` rejects lines that are not `key = value`.
fn parse_body(lines: &[&str], mut j: usize, strict: bool) -> Result<Body> {
    let mut props: Props = Vec::new();
    let mut phys: Vec<String> = Vec::new();
    let mut pending = 0usize;
    while j < lines.len() {
        let l = lines[j];
        if l.starts_with('[') {
            break;
        }
        if l.trim().is_empty() {
            pending += 1;
            j += 1;
            continue;
        }
        for _ in 0..pending {
            props.push((String::new(), String::new()));
            phys.push(String::new());
        }
        pending = 0;
        if l.trim_start().starts_with(';') {
            props.push((String::new(), l.to_string()));
            phys.push(l.to_string());
            j += 1;
            continue;
        }
        let Some(p) = l.find('=') else {
            if strict {
                return bad(j + 1, "expected 'key = value'");
            }
            props.push((String::new(), l.to_string()));
            phys.push(l.to_string());
            j += 1;
            continue;
        };
        let key = l[..p].trim();
        if key.is_empty() {
            if strict {
                return bad(j + 1, "empty property name");
            }
            props.push((String::new(), l.to_string()));
            phys.push(l.to_string());
            j += 1;
            continue;
        }
        let first = l[p + 1..].trim_start();
        let mut val = first.to_string();
        let mut st = ValState::default();
        if !st.feed(first) {
            return bad(j + 1, "unbalanced brackets in value");
        }
        phys.push(l.to_string());
        let start = j;
        while st.open() {
            j += 1;
            if j >= lines.len() {
                return bad(start + 1, "unterminated value (unbalanced brackets or quotes)");
            }
            if !st.feed(lines[j]) {
                return bad(j + 1, "unbalanced brackets in value");
            }
            val.push('\n');
            val.push_str(lines[j]);
            phys.push(lines[j].to_string());
        }
        props.push((key.to_string(), val));
        j += 1;
    }
    Ok(Body { props, phys, gap: pending, next: j })
}

// ---------------------------------------------------------------------------------------------------------
// attribute extraction / emission

fn take_raw(items: &mut Vec<(String, String)>, key: &str) -> Option<String> {
    let pos = items.iter().position(|(k, _)| k == key)?;
    Some(items.remove(pos).1)
}

fn is_quoted(raw: &str) -> bool {
    raw.len() >= 2 && raw.starts_with('"') && raw.ends_with('"')
}

/// Takes a string attribute: quoted (inner text kept raw) or a bare token (marked in `bare`).
fn take_str(items: &mut Vec<(String, String)>, key: &str, bare: &mut Vec<String>) -> Option<String> {
    let pos = items.iter().position(|(k, _)| k == key)?;
    let raw = &items[pos].1;
    if is_quoted(raw) {
        let v = raw[1..raw.len() - 1].to_string();
        items.remove(pos);
        Some(v)
    } else if !raw.contains(['"', '(', '[', '{']) {
        let v = raw.clone();
        items.remove(pos);
        bare.push(key.to_string());
        Some(v)
    } else {
        None
    }
}

fn parse_str_list(raw: &str) -> Option<Vec<String>> {
    let t = raw.trim();
    let inner = t.strip_prefix('[')?.strip_suffix(']')?.trim();
    let mut out = Vec::new();
    if inner.is_empty() {
        return Some(out);
    }
    let b = inner.as_bytes();
    let mut i = 0;
    loop {
        while i < b.len() && is_ws(b[i]) {
            i += 1;
        }
        if i >= b.len() || b[i] != b'"' {
            return None;
        }
        i += 1;
        let s = i;
        loop {
            if i >= b.len() {
                return None;
            }
            if b[i] == b'\\' {
                i += 2;
                continue;
            }
            if b[i] == b'"' {
                break;
            }
            i += 1;
        }
        out.push(inner[s..i].to_string());
        i += 1;
        while i < b.len() && is_ws(b[i]) {
            i += 1;
        }
        if i >= b.len() {
            return Some(out);
        }
        if b[i] != b',' {
            return None;
        }
        i += 1;
    }
}

fn render_str_list(v: &[String]) -> String {
    let parts: Vec<String> = v.iter().map(|s| format!("\"{s}\"")).collect();
    format!("[{}]", parts.join(", "))
}

/// A known attribute to emit: key, value, and whether it is written quoted.
type Known<'a> = (&'a str, Option<String>, bool);

fn emit_attrs(tag: &str, meta: &AttrMeta, known: Vec<Known>) -> String {
    let mut done = vec![false; known.len()];
    let mut extra_done = vec![false; meta.extra.len()];
    let mut parts: Vec<String> = Vec::new();
    let render = |k: &Known| -> Option<String> {
        let v = k.1.as_ref()?;
        let quoted = k.2 && !meta.bare.iter().any(|b| b == k.0);
        Some(if quoted { format!("{}=\"{v}\"", k.0) } else { format!("{}={v}", k.0) })
    };
    for key in &meta.order {
        if let Some(ki) = known.iter().enumerate().position(|(i, k)| k.0 == key && !done[i] && k.1.is_some()) {
            done[ki] = true;
            parts.push(render(&known[ki]).unwrap_or_default());
        } else if let Some(ei) = meta.extra.iter().enumerate().position(|(i, (k, _))| k == key && !extra_done[i]) {
            extra_done[ei] = true;
            parts.push(format!("{}={}", meta.extra[ei].0, meta.extra[ei].1));
        }
    }
    for (i, k) in known.iter().enumerate() {
        if !done[i] {
            if let Some(s) = render(k) {
                parts.push(s);
            }
        }
    }
    for (i, (k, v)) in meta.extra.iter().enumerate() {
        if !extra_done[i] {
            parts.push(format!("{k}={v}"));
        }
    }
    if parts.is_empty() {
        format!("[{tag}]")
    } else {
        format!("[{tag} {}]", parts.join(" "))
    }
}

fn start_meta(attrs: &[(String, String)]) -> AttrMeta {
    AttrMeta { order: attrs.iter().map(|(k, _)| k.clone()).collect(), ..Default::default() }
}

fn finish_meta(mut meta: AttrMeta, rest: Vec<(String, String)>) -> AttrMeta {
    meta.extra = rest;
    meta
}

fn req(v: Option<String>, line: usize, tag: &str, key: &str) -> Result<String> {
    match v {
        Some(v) => Ok(v),
        None => bad(line, format!("[{tag}] is missing '{key}'")),
    }
}

// ---------------------------------------------------------------------------------------------------------
// parse

pub fn parse(text: &str) -> Result<GodotDoc> {
    if text.len() > MAX_BYTES {
        return Err(GodotTextError::TooLarge { bytes: text.len() });
    }
    let (bom, body) = match text.strip_prefix('\u{feff}') {
        Some(r) => (true, r),
        None => (false, text),
    };
    // Mixed endings are written back in the style most lines use, not the style of the first line.
    let (mut crlf_lines, mut lf_lines) = (0usize, 0usize);
    for (p, _) in body.match_indices('\n') {
        if p > 0 && body.as_bytes()[p - 1] == b'\r' {
            crlf_lines += 1;
        } else {
            lf_lines += 1;
        }
    }
    let crlf = crlf_lines > lf_lines;
    let final_newline = body.ends_with('\n');
    let mut lines: Vec<&str> = body.split('\n').collect();
    if final_newline {
        lines.pop();
    }
    for l in lines.iter_mut() {
        if let Some(s) = l.strip_suffix('\r') {
            *l = s;
        }
    }
    // A blank unterminated last line (only a stray CR) is the same as a terminated previous line.
    let mut final_newline = final_newline;
    if !final_newline && lines.len() > 1 && lines.last().is_some_and(|l| l.trim().is_empty()) {
        lines.pop();
        final_newline = true;
    }
    let len = lines.len();
    let mut i = 0;
    while i < len && lines[i].trim().is_empty() {
        i += 1;
    }
    if i >= len {
        return bad(1, "empty file");
    }
    let leading_blank = i;

    let mut header: Option<Header> = None;
    let mut header_gap = 0;
    let mut doc = GodotDoc {
        header: Header { kind: HeaderKind::Scene, format: 0, uid: None, load_steps: None, type_: None, meta: AttrMeta::default() },
        ext_resources: vec![],
        sub_resources: vec![],
        nodes: vec![],
        connections: vec![],
        editable: vec![],
        resource: None,
        other: vec![],
        editable_meta: vec![],
        layout: vec![],
        header_gap: 0,
        leading_blank,
        bom,
        crlf,
        final_newline,
    };

    while i < len {
        let line_no = i + 1;
        let l = lines[i];
        if !l.starts_with('[') {
            return bad(line_no, "expected a section header");
        }
        let mut acc = l.to_string();
        let mut used = 1;
        let scan = loop {
            match scan_header(&acc) {
                HeadScan::Incomplete => {
                    if i + used >= len || used >= MAX_HEADER_LINES {
                        return bad(line_no, "unterminated section header");
                    }
                    acc.push('\n');
                    acc.push_str(lines[i + used]);
                    used += 1;
                }
                other => break other,
            }
        };
        let (tag, mut attrs, rest) = match scan {
            HeadScan::Done { tag, attrs, rest } => (tag, attrs, rest),
            HeadScan::Bad(m) => return bad(line_no, m),
            HeadScan::Incomplete => unreachable!(),
        };
        if !rest.trim().is_empty() {
            return bad(line_no, "unexpected text after section header");
        }
        let known_tag = header.is_none() && (tag == "gd_scene" || tag == "gd_resource")
            || header.is_some() && matches!(tag.as_str(), "ext_resource" | "sub_resource" | "node" | "connection" | "editable" | "resource");
        if header.is_none() && !known_tag {
            return bad(line_no, "file must start with [gd_scene] or [gd_resource]");
        }
        let b = parse_body(&lines, i + used, known_tag)?;
        i = b.next;
        let mut meta = start_meta(&attrs);
        if header.is_none() {
            let kind = if tag == "gd_scene" { HeaderKind::Scene } else { HeaderKind::Resource };
            let fmt_raw = take_raw(&mut attrs, "format");
            let format = match fmt_raw.as_deref().map(str::parse::<u8>) {
                Some(Ok(v)) => v,
                _ => return bad(line_no, "header is missing a valid 'format'"),
            };
            let uid = take_str(&mut attrs, "uid", &mut meta.bare);
            let type_ = take_str(&mut attrs, "type", &mut meta.bare);
            let load_steps = match take_raw(&mut attrs, "load_steps") {
                Some(r) => match r.parse::<u32>() {
                    Ok(v) => Some(v),
                    Err(_) => {
                        attrs.push(("load_steps".into(), r));
                        None
                    }
                },
                None => None,
            };
            doc.header = Header { kind, format, uid, load_steps, type_, meta: finish_meta(meta, attrs) };
            header = Some(doc.header.clone());
            header_gap = b.gap;
            continue;
        }
        let kind;
        let idx;
        match tag.as_str() {
            "ext_resource" if known_tag => {
                let type_ = take_str(&mut attrs, "type", &mut meta.bare);
                let uid = take_str(&mut attrs, "uid", &mut meta.bare);
                let path = req(take_str(&mut attrs, "path", &mut meta.bare), line_no, "ext_resource", "path")?;
                let id = req(take_str(&mut attrs, "id", &mut meta.bare), line_no, "ext_resource", "id")?;
                doc.ext_resources.push(ExtRes { type_, uid, path, id, meta: finish_meta(meta, attrs) });
                kind = SecKind::Ext;
                idx = doc.ext_resources.len() - 1;
            }
            "sub_resource" if known_tag => {
                let type_ = req(take_str(&mut attrs, "type", &mut meta.bare), line_no, "sub_resource", "type")?;
                let id = req(take_str(&mut attrs, "id", &mut meta.bare), line_no, "sub_resource", "id")?;
                doc.sub_resources.push(SubRes { type_, id, props: b.props, meta: finish_meta(meta, attrs) });
                kind = SecKind::Sub;
                idx = doc.sub_resources.len() - 1;
            }
            "node" if known_tag => {
                let name = req(take_str(&mut attrs, "name", &mut meta.bare), line_no, "node", "name")?;
                let type_ = take_str(&mut attrs, "type", &mut meta.bare);
                let parent = take_str(&mut attrs, "parent", &mut meta.bare);
                let instance = take_raw(&mut attrs, "instance");
                let mut groups = Vec::new();
                if let Some(raw) = take_raw(&mut attrs, "groups") {
                    match parse_str_list(&raw) {
                        Some(g) => {
                            meta.groups_raw = Some(raw);
                            groups = g;
                        }
                        None => attrs.push(("groups".into(), raw)),
                    }
                }
                doc.nodes.push(Node { name, type_, parent, instance, groups, props: b.props, meta: finish_meta(meta, attrs) });
                kind = SecKind::Node;
                idx = doc.nodes.len() - 1;
            }
            "connection" if known_tag => {
                let signal = req(take_str(&mut attrs, "signal", &mut meta.bare), line_no, "connection", "signal")?;
                let from = req(take_str(&mut attrs, "from", &mut meta.bare), line_no, "connection", "from")?;
                let to = req(take_str(&mut attrs, "to", &mut meta.bare), line_no, "connection", "to")?;
                let method = req(take_str(&mut attrs, "method", &mut meta.bare), line_no, "connection", "method")?;
                let flags = take_raw(&mut attrs, "flags");
                let binds = take_raw(&mut attrs, "binds");
                doc.connections.push(Connection { signal, from, to, method, flags, binds, meta: finish_meta(meta, attrs) });
                kind = SecKind::Conn;
                idx = doc.connections.len() - 1;
            }
            "editable" if known_tag => {
                let path = req(take_str(&mut attrs, "path", &mut meta.bare), line_no, "editable", "path")?;
                doc.editable.push(path);
                doc.editable_meta.push(finish_meta(meta, attrs));
                kind = SecKind::Editable;
                idx = doc.editable.len() - 1;
            }
            "resource" if known_tag => {
                if doc.resource.is_some() {
                    return bad(line_no, "duplicate [resource] section");
                }
                doc.resource = Some(ResourceBody { props: b.props, meta: finish_meta(meta, attrs) });
                kind = SecKind::Resource;
                idx = 0;
            }
            _ => {
                doc.other.push(RawSection { header: acc, body: b.phys });
                kind = SecKind::Other;
                idx = doc.other.len() - 1;
            }
        }
        doc.layout.push(SecRef { kind, idx, gap: b.gap });
    }
    doc.header_gap = header_gap;
    Ok(doc)
}

// ---------------------------------------------------------------------------------------------------------
// serialize

fn push_props(out: &mut Vec<String>, props: &Props) {
    for (k, v) in props {
        if k.is_empty() {
            out.push(v.clone());
        } else {
            out.push(format!("{k} = {v}"));
        }
    }
}

fn push_gap(out: &mut Vec<String>, n: usize) {
    for _ in 0..n {
        out.push(String::new());
    }
}

pub fn serialize(doc: &GodotDoc) -> String {
    let mut out: Vec<String> = Vec::new();
    push_gap(&mut out, doc.leading_blank);
    let h = &doc.header;
    let tag = if h.kind == HeaderKind::Scene { "gd_scene" } else { "gd_resource" };
    out.push(emit_attrs(
        tag,
        &h.meta,
        vec![
            ("type", h.type_.clone(), true),
            ("load_steps", h.load_steps.map(|v| v.to_string()), false),
            ("format", Some(h.format.to_string()), false),
            ("uid", h.uid.clone(), true),
        ],
    ));
    push_gap(&mut out, doc.header_gap);
    for r in &doc.layout {
        match r.kind {
            SecKind::Ext => {
                let e = &doc.ext_resources[r.idx];
                out.push(emit_attrs(
                    "ext_resource",
                    &e.meta,
                    vec![
                        ("type", e.type_.clone(), true),
                        ("uid", e.uid.clone(), true),
                        ("path", Some(e.path.clone()), true),
                        ("id", Some(e.id.clone()), true),
                    ],
                ));
            }
            SecKind::Sub => {
                let s = &doc.sub_resources[r.idx];
                out.push(emit_attrs("sub_resource", &s.meta, vec![("type", Some(s.type_.clone()), true), ("id", Some(s.id.clone()), true)]));
                push_props(&mut out, &s.props);
            }
            SecKind::Node => {
                let n = &doc.nodes[r.idx];
                // A group list that is not plain strings (`&"x"`) is kept as an extra attribute and written from there.
                let kept_raw = n.groups.is_empty() && n.meta.extra.iter().any(|(k, _)| k == "groups");
                let groups = if kept_raw || (n.groups.is_empty() && !n.meta.order.iter().any(|k| k == "groups")) {
                    None
                } else {
                    match &n.meta.groups_raw {
                        Some(raw) if parse_str_list(raw).as_ref() == Some(&n.groups) => Some(raw.clone()),
                        _ => Some(render_str_list(&n.groups)),
                    }
                };
                out.push(emit_attrs(
                    "node",
                    &n.meta,
                    vec![
                        ("name", Some(n.name.clone()), true),
                        ("type", n.type_.clone(), true),
                        ("parent", n.parent.clone(), true),
                        ("instance", n.instance.clone(), false),
                        ("groups", groups, false),
                    ],
                ));
                push_props(&mut out, &n.props);
            }
            SecKind::Conn => {
                let c = &doc.connections[r.idx];
                out.push(emit_attrs(
                    "connection",
                    &c.meta,
                    vec![
                        ("signal", Some(c.signal.clone()), true),
                        ("from", Some(c.from.clone()), true),
                        ("to", Some(c.to.clone()), true),
                        ("method", Some(c.method.clone()), true),
                        ("flags", c.flags.clone(), false),
                        ("binds", c.binds.clone(), false),
                    ],
                ));
            }
            SecKind::Editable => {
                let meta = &doc.editable_meta[r.idx];
                out.push(emit_attrs("editable", meta, vec![("path", Some(doc.editable[r.idx].clone()), true)]));
            }
            SecKind::Resource => {
                if let Some(res) = &doc.resource {
                    out.push(emit_attrs("resource", &res.meta, vec![]));
                    push_props(&mut out, &res.props);
                }
            }
            SecKind::Other => {
                let raw = &doc.other[r.idx];
                out.push(raw.header.clone());
                out.extend(raw.body.iter().cloned());
            }
        }
        push_gap(&mut out, r.gap);
    }
    let mut s = out.join("\n");
    if doc.final_newline {
        s.push('\n');
    }
    if doc.crlf {
        s = s.replace('\n', "\r\n");
    }
    if doc.bom {
        s.insert(0, '\u{feff}');
    }
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    const GD4: &str = include_str!("../tests/fixtures/godot/godot4_scene.tscn");
    const GD4_CRLF: &str = include_str!("../tests/fixtures/godot/godot4_scene_crlf.tscn");
    const GD3: &str = include_str!("../tests/fixtures/godot/godot3_scene.tscn");
    const TRES: &str = include_str!("../tests/fixtures/godot/resource.tres");
    const UNKNOWN: &str = include_str!("../tests/fixtures/godot/unknown_section.tscn");

    fn all() -> Vec<(&'static str, &'static str)> {
        vec![("gd4", GD4), ("gd4crlf", GD4_CRLF), ("gd3", GD3), ("tres", TRES), ("unknown", UNKNOWN)]
    }

    #[test]
    fn parses_a_godot_4_scene_with_sub_resources_and_connections() {
        let d = parse(GD4).unwrap();
        assert_eq!(d.header.kind, HeaderKind::Scene);
        assert_eq!(d.header.format, 3);
        assert_eq!(d.header.uid.as_deref(), Some("uid://c8k2v1q4xw7ab"));
        assert_eq!(d.header.load_steps, Some(6));
        assert_eq!(d.ext_resources.len(), 3);
        assert_eq!(d.ext_resources[1].id, "2_def34");
        assert_eq!(d.ext_resources[1].uid.as_deref(), Some("uid://d4q6r8t0v2x4z"));
        assert_eq!(d.ext_resources[2].uid, None);
        assert_eq!(d.sub_resources.len(), 3);
        assert_eq!(d.sub_resources[0].type_, "RectangleShape2D");
        assert_eq!(d.nodes.len(), 7);
        assert_eq!(d.nodes[0].path(), ".");
        assert_eq!(d.nodes[1].path(), "./Player");
        assert_eq!(d.nodes[1].groups, vec!["player", "saveable"]);
        assert_eq!(d.nodes[2].path(), "Player/Sprite2D");
        assert_eq!(d.nodes[5].instance.as_deref(), Some("ExtResource(\"2_def34\")"));
        assert_eq!(d.nodes[5].type_, None);
        assert_eq!(d.nodes[6].name, "Boss ✨ Ünï");
        assert_eq!(d.connections.len(), 2);
        assert_eq!(d.connections[0].signal, "body_entered");
        assert_eq!(d.connections[0].flags.as_deref(), Some("3"));
        assert_eq!(d.connections[0].binds.as_deref(), Some("[1, \"x\"]"));
        assert_eq!(d.connections[1].flags, None);
        assert_eq!(d.editable, vec!["Slime"]);
    }

    #[test]
    fn parses_a_godot_3_format_2_scene() {
        let d = parse(GD3).unwrap();
        assert_eq!(d.header.format, 2);
        assert_eq!(d.header.uid, None);
        assert_eq!(d.ext_resources[0].id, "1");
        assert_eq!(d.nodes[1].groups, vec!["actors"]);
        assert_eq!(d.nodes[1].props[0], ("texture".to_string(), "ExtResource( 2 )".to_string()));
        assert_eq!(d.nodes[3].path(), "Sprite/Area/Shape");
        assert_eq!(serialize(&d), GD3);
    }

    #[test]
    fn parses_a_resource() {
        let d = parse(TRES).unwrap();
        assert_eq!(d.header.kind, HeaderKind::Resource);
        assert_eq!(d.header.type_.as_deref(), Some("Resource"));
        let r = d.resource.as_ref().unwrap();
        assert_eq!(r.props.len(), 4);
        assert_eq!(r.props[2], ("levels".to_string(), "[1, 2,\n3]".to_string()));
    }

    #[test]
    fn round_trip_is_byte_identical_for_a_clean_file() {
        for (name, t) in all() {
            let d = parse(t).unwrap_or_else(|e| panic!("{name}: {e}"));
            assert_eq!(serialize(&d), t, "{name}");
            assert_eq!(parse(&serialize(&d)).unwrap(), d, "{name}");
        }
    }

    #[test]
    fn preserves_unknown_sections_verbatim() {
        let d = parse(UNKNOWN).unwrap();
        assert_eq!(d.other.len(), 1);
        assert_eq!(d.other[0].header, "[future_section thing=\"a]b\" count=2]");
        assert_eq!(d.other[0].body, vec!["whatever = 1", "   odd indentation line", "list = [", "\t1,", "\t2", "]"]);
        assert_eq!(d.nodes.len(), 2);
        assert_eq!(serialize(&d), UNKNOWN);
    }

    #[test]
    fn crlf_files_round_trip() {
        let d = parse(GD4_CRLF).unwrap();
        assert!(d.crlf);
        assert!(!parse(GD4).unwrap().crlf);
        assert_eq!(serialize(&d), GD4_CRLF);
        let a = parse(GD4).unwrap();
        assert_eq!(a.nodes, d.nodes);
        let converted = GD4.replace('\n', "\r\n");
        assert_eq!(serialize(&parse(&converted).unwrap()), converted);
    }

    #[test]
    fn mixed_line_endings_are_written_in_the_majority_style() {
        let mixed = "[gd_scene format=3]\r\n\r\n[node name=\"A\" type=\"Node\"]\nx = 1\r\ny = 2\r\n";
        let d = parse(mixed).unwrap();
        assert!(d.crlf);
        assert_eq!(serialize(&d), mixed.replace("\r\n", "\n").replace('\n', "\r\n"));
        let mostly_lf = "[gd_scene format=3]\n\n[node name=\"A\" type=\"Node\"]\r\nx = 1\ny = 2\n";
        let d = parse(mostly_lf).unwrap();
        assert!(!d.crlf);
        assert!(!serialize(&d).contains('\r'));
    }

    #[test]
    fn a_space_after_equals_in_a_header_attribute_is_accepted() {
        let t = "[gd_scene format=3]\n\n[node name=\"A\" type=\"Node\"]\n\n[connection signal=\"s\" from=\".\" to=\".\" method=\"m\" binds= [1, \"x\"]]\n";
        let d = parse(t).unwrap();
        assert_eq!(d.connections[0].binds.as_deref(), Some("[1, \"x\"]"));
    }

    #[test]
    fn non_plain_groups_are_written_once() {
        let t = "[gd_scene format=3]\n\n[node name=\"A\" type=\"Node\" groups=[&\"x\"]]\n";
        let d = parse(t).unwrap();
        let out = serialize(&d);
        assert_eq!(out.matches("groups=").count(), 1, "{out}");
        assert_eq!(out, t);
    }

    #[test]
    fn multi_line_property_values_stay_attached_to_their_key() {
        let d = parse(GD4).unwrap();
        let anim = &d.sub_resources[1];
        let keys = anim.props.iter().find(|(k, _)| k == "tracks/0/keys").unwrap();
        assert!(keys.1.starts_with("{\n\"times\": PackedFloat32Array"));
        assert!(keys.1.ends_with("\n}"));
        assert_eq!(keys.1.lines().count(), 6);
        let blob = &d.sub_resources[2];
        assert_eq!(blob.props[0].1, "\"has ] and = and \\\"quotes\\\" inside\"");
        assert_eq!(blob.props[1].1, "PackedByteArray(0, 1, 2, 255, 128, 64)");
        let lib = &d.nodes[4].props[0];
        assert_eq!(lib.0, "libraries");
        assert!(lib.1.contains("SubResource(\"Animation_q9w8e\")"));
        assert_eq!(d.nodes[0].props[2].1, "[\"one\", \"two\", \"three]\"]");
    }

    #[test]
    fn malformed_header_returns_an_error_not_a_panic() {
        for t in [
            "",
            "\n\n",
            "hello",
            "[gd_scene",
            "[gd_scene format=3",
            "[gd_scene format=3]]",
            "[gd_scene]\n",
            "[gd_scene format=x]\n",
            "[node name=\"a\"]\n",
            "[gd_scene format=3]\n[node]\n",
            "[gd_scene format=3]\n[node name=\"a\" type=]\n",
            "[gd_scene format=3]\n[node name=\"a\"\nfoo = 1\n",
            "[gd_scene format=3]\n\n[node name=\"A\"]\nx = [1, 2\n",
            "[gd_scene format=3]\n\n[node name=\"A\"]\nx = \"abc\n",
            "[gd_scene format=3]\n\n[node name=\"A\"]\nx = 1]\n",
            "[gd_scene format=3]\n\n[node name=\"A\"]\njunk line\n",
        ] {
            assert!(matches!(parse(t), Err(GodotTextError::Malformed { .. })), "{t:?}");
        }
    }

    #[test]
    fn oversized_files_report_too_large() {
        let big = "a".repeat(MAX_BYTES + 1);
        assert_eq!(parse(&big), Err(GodotTextError::TooLarge { bytes: MAX_BYTES + 1 }));
        let ok = format!("[gd_scene format=3]\n\n[node name=\"A\"]\nx = \"{}\"\n", "a".repeat(1000));
        assert!(parse(&ok).is_ok());
    }

    #[test]
    fn bom_and_trailing_newline_variants_round_trip() {
        let base = "[gd_scene format=3]\n\n[node name=\"A\" type=\"Node\"]\nx = 1\n";
        let variants = [
            base.to_string(),
            format!("\u{feff}{base}"),
            base.trim_end_matches('\n').to_string(),
            format!("{base}\n"),
            format!("{base}\n\n"),
            format!("\n{base}"),
            base.replace('\n', "\r\n"),
            format!("\u{feff}{}", base.replace('\n', "\r\n").trim_end_matches("\r\n")),
        ];
        for v in &variants {
            let d = parse(v).unwrap_or_else(|e| panic!("{v:?}: {e}"));
            assert_eq!(&serialize(&d), v);
        }
        assert!(parse(&variants[1]).unwrap().bom);
        assert!(!parse(&variants[2]).unwrap().final_newline);
    }

    #[test]
    fn tabs_and_unicode_survive() {
        let t2 = "[gd_scene format=3]\n\n[node name=\"日本語\" type=\"Node\"]\ntext = \"\tx\ty\"\nmeta/ключ = \"значение\"\n";
        let d = parse(t2).unwrap();
        assert_eq!(d.nodes[0].name, "日本語");
        assert_eq!(serialize(&d), t2);
    }

    #[test]
    fn groups_without_space_keep_their_source_text() {
        let t = "[gd_scene format=3]\n\n[node name=\"A\" type=\"Node\" groups=[\"a\",\"b\"]]\n\n[node name=\"B\" type=\"Node\" parent=\".\" groups=[]]\n";
        let d = parse(t).unwrap();
        assert_eq!(d.nodes[0].groups, vec!["a", "b"]);
        assert!(d.nodes[1].groups.is_empty());
        assert_eq!(serialize(&d), t);
    }

    #[test]
    fn edits_to_the_model_are_serialised() {
        let mut d = parse(GD4).unwrap();
        d.nodes[1].groups.push("extra".into());
        d.nodes[1].name = "Hero".into();
        let s = serialize(&d);
        assert!(s.contains("[node name=\"Hero\" type=\"CharacterBody2D\" parent=\".\" groups=[\"player\", \"saveable\", \"extra\"]]"));
        let again = parse(&s).unwrap();
        assert_eq!(again.nodes[1].groups.len(), 3);
    }

    #[test]
    fn truncated_and_garbled_input_never_panics() {
        let mut seed: u64 = 0x9e3779b97f4a7c15;
        let mut next = move || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        let junk = ['[', ']', '"', '\\', '\n', '=', '(', ')', '{', '}', ' ', '\r', '✨'];
        for (_, t) in all() {
            let chars: Vec<char> = t.chars().collect();
            for cut in (0..chars.len()).step_by(7) {
                let s: String = chars[..cut].iter().collect();
                if let Ok(d) = parse(&s) {
                    assert_eq!(parse(&serialize(&d)).unwrap(), d);
                }
            }
            for _ in 0..300 {
                let mut c = chars.clone();
                for _ in 0..(1 + next() % 6) {
                    let pos = (next() as usize) % c.len();
                    match next() % 3 {
                        0 => c[pos] = junk[(next() as usize) % junk.len()],
                        1 => {
                            c.remove(pos);
                        }
                        _ => c.insert(pos, junk[(next() as usize) % junk.len()]),
                    }
                }
                let s: String = c.into_iter().collect();
                if let Ok(d) = parse(&s) {
                    let _ = serialize(&d);
                }
            }
        }
    }
}
