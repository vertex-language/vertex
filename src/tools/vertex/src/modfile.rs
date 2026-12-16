//! The `vs.mod` format: one directive per line, as in Go's `go.mod`.
//!
//! ```text
//! // Native windows, input, clipboard and dialogs.
//! module window
//! version 0.1.0
//! vertex 0.1
//!
//! require darwin git https://github.com/vertex-language/darwin tag v0.1.0
//! require (
//!     http git https://github.com/vertex-language/http
//!     "@acme/log" path ../log
//! )
//!
//! link System
//! ```
//!
//! Tokens are separated by spaces; `"…"` quotes one (with `\"` and `\\`), and
//! `//` at the start of a token begins a comment. `require`, `link` and
//! `workspace` also take a block: `(` ending the line, one entry per line,
//! then `)` on a line of its own.
//!
//! A `require` or `link` needed on some targets only takes `@cfg(...)`, as
//! source does: at the start of its line, on lines of their own above it, or
//! on a `require (` block (whose entries may add their own, all of which must
//! hold). It may test the target only (see [`crate::cfg`]):
//!
//! ```text
//! @cfg(target_os = "macos") require darwin git https://github.com/vertex-language/darwin
//! @cfg(target_os = "windows")
//! require windows git https://github.com/vertex-language/windows
//! @cfg(target_os = "macos") link AppKit
//! ```
//!
//! `vertex add` and `vertex remove` change only the `require` lines they
//! touch ([`patch`]), so comments, blank lines and order survive.

use std::collections::BTreeMap;

use crate::cfg::Cfg;
use crate::manifest::{DepOptions, DepSpec, Feature, Link, Manifest, ModuleInfo, WorkspaceInfo, validate_module_name};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Token {
    pub text: String,
    pub quoted: bool,
}

impl Token {
    fn is(&self, bare: &str) -> bool {
        !self.quoted && self.text == bare
    }
}

/// A line's tokens, and the byte offset where its `//` comment starts.
pub fn tokenize(line: &str) -> Result<(Vec<Token>, Option<usize>), String> {
    let mut tokens = Vec::new();
    let mut chars = line.char_indices().peekable();
    while let Some(&(i, c)) = chars.peek() {
        if c.is_whitespace() {
            chars.next();
            continue;
        }
        if line[i..].starts_with("//") {
            return Ok((tokens, Some(i)));
        }
        let mut text = String::new();
        if c == '"' {
            chars.next();
            loop {
                match chars.next() {
                    Some((_, '"')) => break,
                    Some((_, '\\')) => match chars.next() {
                        Some((_, e @ ('"' | '\\'))) => text.push(e),
                        _ => return Err("a quoted string can only escape `\\\"` and `\\\\`".to_string()),
                    },
                    Some((_, ch)) => text.push(ch),
                    None => return Err("a quoted string is never closed".to_string()),
                }
            }
            tokens.push(Token { text, quoted: true });
        } else {
            while let Some(&(_, ch)) = chars.peek() {
                if ch.is_whitespace() || ch == '"' {
                    break;
                }
                text.push(ch);
                chars.next();
            }
            tokens.push(Token { text, quoted: false });
        }
    }
    Ok((tokens, None))
}

/// `s` as one token: bare when it can be, else quoted.
pub fn quote(s: &str) -> String {
    let bare = !s.is_empty()
        && !s.starts_with("//")
        && s != "("
        && s != ")"
        && !s.chars().any(|c| c.is_whitespace() || c == '"' || c == '\\');
    if bare {
        return s.to_string();
    }
    let mut out = String::from("\"");
    for c in s.chars() {
        if c == '"' || c == '\\' {
            out.push('\\');
        }
        out.push(c);
    }
    out.push('"');
    out
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Kind {
    Require,
    Link,
    Workspace,
}

/// Where the `require` entries sit in the text, so [`patch`] can change
/// them and leave every other line as it was.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Layout {
    /// Each dependency's line.
    deps: BTreeMap<String, DepLine>,
    /// Each `require` block.
    blocks: Vec<Block>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct DepLine {
    /// The line (0-based).
    line: usize,
    /// `@cfg(...) ` written on the line itself, kept when it is rewritten.
    prefix: String,
    /// `@cfg(...)` lines above it that apply to it alone.
    attr_lines: Vec<usize>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Block {
    open: usize,
    close: usize,
    /// `@cfg(...)` lines above `require (`, and whether there were any.
    attr_lines: Vec<usize>,
    gated: bool,
}

/// Splits the `@cfg(...)` attributes off the start of `line`: their
/// predicates, the attribute text itself, and the rest of the line.
fn split_attrs(line: &str) -> Result<(Vec<Cfg>, &str, &str), String> {
    let body = line.trim_start();
    let mut cfgs = Vec::new();
    let mut rest = body;
    while rest.starts_with('@') {
        let Some(after) = rest.strip_prefix("@cfg(") else {
            let name: String = rest.chars().take_while(|c| *c != '(' && !c.is_whitespace()).collect();
            return Err(format!("unknown attribute `{name}`: `vs.mod` takes only `@cfg(...)`"));
        };
        let (mut depth, mut in_str, mut end) = (1, false, None);
        for (i, c) in after.char_indices() {
            match c {
                '"' => in_str = !in_str,
                '(' if !in_str => depth += 1,
                ')' if !in_str => {
                    depth -= 1;
                    if depth == 0 {
                        end = Some(i);
                        break;
                    }
                }
                _ => {}
            }
        }
        let end = end.ok_or("`@cfg(` is never closed with `)`")?;
        cfgs.push(Cfg::parse(&after[..end])?);
        rest = after[end + 1..].trim_start();
    }
    Ok((cfgs, &body[..body.len() - rest.len()], rest))
}

/// Every predicate in `cfgs` at once, or `None` for none.
fn all_of(mut cfgs: Vec<Cfg>) -> Option<Cfg> {
    match cfgs.len() {
        0 => None,
        1 => cfgs.pop(),
        _ => Some(Cfg::All(cfgs)),
    }
}

fn both(a: &Option<Cfg>, b: Option<Cfg>) -> Option<Cfg> {
    match (a, b) {
        (Some(a), Some(b)) => Some(Cfg::and(a.clone(), b)),
        (Some(a), None) => Some(a.clone()),
        (None, b) => b,
    }
}

/// An open block: its kind, `(` line, condition and attribute lines.
struct Open {
    kind: Kind,
    line: usize,
    cfg: Option<Cfg>,
    attr_lines: Vec<usize>,
}

/// Parses a `vs.mod` in this format. Errors name the line.
pub fn parse(text: &str) -> Result<(Manifest, Layout), String> {
    let mut layout = Layout::default();
    let mut module: Option<String> = None;
    let mut version: Option<String> = None;
    let mut vertex: Option<String> = None;
    let mut module_type: Option<String> = None;
    let mut members: Option<Vec<String>> = None;
    let mut dependencies = BTreeMap::new();
    let mut cfgs = BTreeMap::new();
    let mut options = BTreeMap::new();
    let mut features: BTreeMap<String, Feature> = BTreeMap::new();
    let mut links = Vec::new();
    let mut block: Option<Open> = None;
    // `@cfg` lines waiting for the line they apply to.
    let mut pending: Vec<Cfg> = Vec::new();
    let mut pending_lines: Vec<usize> = Vec::new();

    for (i, raw) in text.lines().enumerate() {
        let at = |e: String| format!("line {}: {e}", i + 1);
        let (attrs, prefix, rest) = split_attrs(raw).map_err(at)?;
        let (toks, _) = tokenize(rest).map_err(at)?;
        if toks.is_empty() {
            if !attrs.is_empty() {
                pending.extend(attrs);
                pending_lines.push(i);
            }
            continue;
        }
        let mut line_cfgs = std::mem::take(&mut pending);
        line_cfgs.extend(attrs);
        let line_cfg = all_of(line_cfgs);
        let attr_lines = std::mem::take(&mut pending_lines);
        let not_here = |what: &str| at(format!("`@cfg` can't apply to {what}"));

        let mut entry = |kind: Kind, args: &[Token], cfg: Option<Cfg>, attr_lines: Vec<usize>| -> Result<(), String> {
            match kind {
                Kind::Require => {
                    let (name, spec, opts) = parse_require(args)?;
                    if dependencies.insert(name.clone(), spec).is_some() {
                        return Err(format!("`{name}` is required twice"));
                    }
                    if !opts.is_plain() {
                        options.insert(name.clone(), opts);
                    }
                    if let Some(c) = cfg {
                        cfgs.insert(name.clone(), c);
                    }
                    layout.deps.insert(name, DepLine { line: i, prefix: prefix.to_string(), attr_lines });
                }
                Kind::Link => links.extend(args.iter().map(|t| Link { name: t.text.clone(), cfg: cfg.clone() })),
                Kind::Workspace => {
                    if cfg.is_some() {
                        return Err("`@cfg` can't apply to workspace members".to_string());
                    }
                    members.get_or_insert_with(Vec::new).extend(args.iter().map(|t| t.text.clone()))
                }
            }
            Ok(())
        };
        if let Some(open) = &block {
            if toks.len() == 1 && toks[0].is(")") {
                if line_cfg.is_some() {
                    return Err(not_here("`)`"));
                }
                if open.kind == Kind::Require {
                    layout.blocks.push(Block {
                        open: open.line,
                        close: i,
                        attr_lines: open.attr_lines.clone(),
                        gated: open.cfg.is_some(),
                    });
                }
                block = None;
            } else {
                let cfg = both(&open.cfg, line_cfg);
                entry(open.kind, &toks, cfg, attr_lines).map_err(at)?;
            }
            continue;
        }
        let (head, args) = (&toks[0], &toks[1..]);
        let kind = match head.text.as_str() {
            _ if head.quoted => None,
            "require" => Some(Kind::Require),
            "link" => Some(Kind::Link),
            "workspace" => Some(Kind::Workspace),
            _ => None,
        };
        if args.len() == 1 && args[0].is("(") {
            match kind {
                Some(Kind::Workspace) if line_cfg.is_some() => return Err(not_here("a `workspace` block")),
                Some(kind) => block = Some(Open { kind, line: i, cfg: line_cfg, attr_lines }),
                None => return Err(at(format!("`{}` doesn't take a `(` block", head.text))),
            }
            continue;
        }
        let one = |what: &str| -> Result<String, String> {
            match args {
                [value] => Ok(value.text.clone()),
                _ => Err(format!("`{what}` takes one value: `{what} VALUE`")),
            }
        };
        let set = |slot: &mut Option<String>, what: &str| -> Result<(), String> {
            if slot.is_some() {
                return Err(format!("`{what}` is set twice"));
            }
            *slot = Some(one(what)?);
            Ok(())
        };
        if kind.is_none() && line_cfg.is_some() {
            return Err(not_here(&format!("`{}`: only `require` and `link` can be conditional", head.text)));
        }
        match (kind, head.text.as_str()) {
            (Some(kind), _) => {
                if args.is_empty() {
                    return Err(at(format!("`{}` needs a value, or `(` to start a block", head.text)));
                }
                entry(kind, args, line_cfg, attr_lines).map_err(at)?;
            }
            (None, "module") if !head.quoted => set(&mut module, "module").map_err(at)?,
            (None, "version") if !head.quoted => set(&mut version, "version").map_err(at)?,
            (None, "vertex") if !head.quoted => set(&mut vertex, "vertex").map_err(at)?,
            (None, "feature") if !head.quoted => {
                let (name, feature) = parse_feature(args).map_err(at)?;
                if features.insert(name.clone(), feature).is_some() {
                    return Err(at(format!("feature `{name}` is declared twice")));
                }
            }
            (None, "type") if !head.quoted => {
                set(&mut module_type, "type").map_err(at)?;
                if module_type.as_deref() != Some("macro") {
                    return Err(at("`type` can only be `macro`: `type macro` makes a module of procedural macros".to_string()));
                }
            }
            (None, other) => {
                return Err(at(format!(
                    "unknown directive `{other}`: expected `module`, `version`, `vertex`, `type`, `feature`, `require`, `link` or `workspace`"
                )));
            }
        }
    }
    if let Some(open) = block {
        let name = match open.kind {
            Kind::Require => "require",
            Kind::Link => "link",
            Kind::Workspace => "workspace",
        };
        return Err(format!("line {}: `{name} (` is never closed with `)`", open.line + 1));
    }
    if let Some(&line) = pending_lines.first() {
        return Err(format!("line {}: `@cfg` must come before a `require` or `link`", line + 1));
    }

    let module = match module {
        Some(name) => {
            validate_module_name(&name)?;
            Some(ModuleInfo {
                name,
                version: version.unwrap_or_else(|| "0.1.0".to_string()),
                vertex,
                is_macro: module_type.is_some(),
            })
        }
        None if version.is_some() || vertex.is_some() || module_type.is_some() => {
            return Err("`version`, `vertex` and `type` describe a module: add a `module NAME` line".to_string());
        }
        None => None,
    };
    if module.is_none() && members.is_none() {
        return Err("a `vs.mod` needs a `module NAME` line (or `workspace` for a workspace)".to_string());
    }
    let workspace = members.map(|members| WorkspaceInfo { members });
    // What a feature names must exist: a feature, or an optional dependency.
    for (name, f) in &features {
        for item in &f.enables {
            let dep = item.split_once('/').map(|(d, _)| d.trim_end_matches('?'));
            match dep {
                Some(d) if !dependencies.contains_key(d) => {
                    return Err(format!("feature `{name}` turns on a feature of `{d}`, which isn't required"));
                }
                Some(_) => {}
                None if features.contains_key(item) => {}
                None if options.get(item).is_some_and(|o: &DepOptions| o.optional) => {}
                None if dependencies.contains_key(item) => {
                    return Err(format!(
                        "feature `{name}` names `{item}`, which is always built: mark its `require` `optional`"
                    ));
                }
                None => return Err(format!("feature `{name}` names `{item}`, which is neither a feature nor a dependency")),
            }
        }
    }
    let m = Manifest { module, workspace, dependencies, cfgs, links, options, features, origin: None };
    Ok((m, layout))
}

/// A feature's name: letters, digits, `_` and `-`, as Cargo's.
pub fn validate_feature_name(name: &str) -> Result<(), String> {
    let ok = name.chars().next().is_some_and(|c| c.is_ascii_alphanumeric() || c == '_')
        && name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-');
    if !ok {
        return Err(format!("`{name}` isn't a feature name: use letters, digits, `_` and `-`"));
    }
    Ok(())
}

/// `NAME [default] [= ITEM …]`.
fn parse_feature(args: &[Token]) -> Result<(String, Feature), String> {
    let Some((name, mut rest)) = args.split_first() else {
        return Err("`feature` needs a name: `feature NAME [default] [= ITEM …]`".to_string());
    };
    validate_feature_name(&name.text)?;
    let mut feature = Feature::default();
    if let Some((first, after)) = rest.split_first()
        && first.is("default")
    {
        feature.default = true;
        rest = after;
    }
    match rest.split_first() {
        None => {}
        Some((eq, items)) if eq.is("=") => {
            if items.is_empty() {
                return Err(format!("`feature {} =` needs what it turns on after `=`", name.text));
            }
            for item in items {
                let text = item.text.trim_end_matches(',');
                let (dep, feat) = match text.split_once('/') {
                    Some((d, f)) => (d.trim_end_matches('?'), Some(f)),
                    None => (text, None),
                };
                if feat.is_some() {
                    validate_module_name(dep)?;
                }
                validate_feature_name(feat.unwrap_or(dep)).or_else(|e| if feat.is_none() { validate_module_name(dep) } else { Err(e) })?;
                feature.enables.push(text.to_string());
            }
        }
        Some((other, _)) => {
            return Err(format!("unexpected `{}` in `feature {}`: write `feature NAME [default] [= ITEM …]`", other.text, name.text));
        }
    }
    Ok((name.text.clone(), feature))
}

/// `NAME git URL [rev R | tag T | branch B] [dir D]`, `NAME path DIR`, or
/// `NAME VERSION`, then `optional`, `features A,B` and `nodefault` in any
/// order.
fn parse_require(args: &[Token]) -> Result<(String, DepSpec, DepOptions), String> {
    let Some((name, rest)) = args.split_first() else {
        return Err("`require` needs a module: `require NAME git URL` or `require NAME path DIR`".to_string());
    };
    let name = name.text.clone();
    validate_module_name(&name)?;
    let mut opts = DepOptions::default();
    let mut spec_args: Vec<Token> = Vec::new();
    let mut it = rest.iter();
    while let Some(t) = it.next() {
        if t.is("optional") {
            opts.optional = true;
        } else if t.is("nodefault") {
            opts.no_default = true;
        } else if t.is("features") {
            let list = it.next().ok_or_else(|| format!("`features` needs a list for `{name}`: `features a,b`"))?;
            for f in list.text.split(',').filter(|f| !f.is_empty()) {
                validate_feature_name(f)?;
                if !opts.features.iter().any(|g| g == f) {
                    opts.features.push(f.to_string());
                }
            }
        } else {
            spec_args.push(t.clone());
        }
    }
    let rest = &spec_args[..];
    let spec = match rest {
        [kind, dir] if kind.is("path") => DepSpec::Path { path: dir.text.clone() },
        [kind, url, options @ ..] if kind.is("git") => {
            let (mut rev, mut tag, mut branch, mut dir) = (None, None, None, None);
            let mut it = options.iter();
            while let Some(key) = it.next() {
                let slot = match key.text.as_str() {
                    "rev" if !key.quoted => &mut rev,
                    "tag" if !key.quoted => &mut tag,
                    "branch" if !key.quoted => &mut branch,
                    "dir" if !key.quoted => &mut dir,
                    other => {
                        return Err(format!(
                            "unknown option `{other}` for `{name}`: expected `rev`, `tag`, `branch` or `dir`"
                        ));
                    }
                };
                let value = it.next().ok_or_else(|| format!("`{}` needs a value", key.text))?;
                if slot.replace(value.text.clone()).is_some() {
                    return Err(format!("`{}` is given twice for `{name}`", key.text));
                }
            }
            if usize::from(rev.is_some()) + usize::from(tag.is_some()) + usize::from(branch.is_some()) > 1 {
                return Err(format!("`{name}` can name at most one of `rev`, `tag` or `branch`"));
            }
            DepSpec::Git { url: url.text.clone(), rev, tag, branch, dir }
        }
        [version] if !version.is("git") && !version.is("path") => DepSpec::Registry { version: version.text.clone() },
        _ => {
            return Err(format!(
                "after `require {name}` write `git URL`, `path DIR` or a version (`require {name} git https://…`)"
            ));
        }
    };
    Ok((name, spec, opts))
}

/// A `require` entry without the `require`: `NAME git URL tag T`, then its
/// options.
pub fn require_entry(name: &str, spec: &DepSpec, opts: Option<&DepOptions>) -> String {
    let mut out = spec_entry(name, spec);
    if let Some(o) = opts {
        if o.optional {
            out.push_str(" optional");
        }
        if !o.features.is_empty() {
            out.push_str(&format!(" features {}", quote(&o.features.join(","))));
        }
        if o.no_default {
            out.push_str(" nodefault");
        }
    }
    out
}

fn spec_entry(name: &str, spec: &DepSpec) -> String {
    let mut out = quote(name);
    match spec {
        DepSpec::Registry { version } => {
            out.push(' ');
            out.push_str(&quote(version));
        }
        DepSpec::Path { path } => {
            out.push_str(" path ");
            out.push_str(&quote(path));
        }
        DepSpec::Git { url, rev, tag, branch, dir } => {
            out.push_str(" git ");
            out.push_str(&quote(url));
            for (key, value) in [("rev", rev), ("tag", tag), ("branch", branch), ("dir", dir)] {
                if let Some(v) = value {
                    out.push_str(&format!(" {key} {}", quote(v)));
                }
            }
        }
    }
    out
}

/// `@cfg(c) `, the attribute put before an entry, or nothing.
fn cfg_prefix(cfg: Option<&Cfg>) -> String {
    cfg.map(|c| format!("@cfg({c}) ")).unwrap_or_default()
}

/// A whole new `vs.mod` for `m`.
pub fn render(m: &Manifest) -> String {
    let mut sections: Vec<String> = Vec::new();
    if let Some(module) = &m.module {
        let mut s = format!("module {}\nversion {}\n", quote(&module.name), quote(&module.version));
        if let Some(v) = &module.vertex {
            s.push_str(&format!("vertex {}\n", quote(v)));
        }
        if module.is_macro {
            s.push_str("type macro\n");
        }
        sections.push(s);
    }
    if !m.features.is_empty() {
        let mut s = String::new();
        for (name, f) in &m.features {
            s.push_str(&format!("feature {name}"));
            if f.default {
                s.push_str(" default");
            }
            if !f.enables.is_empty() {
                s.push_str(" = ");
                s.push_str(&f.enables.iter().map(|e| quote(e)).collect::<Vec<_>>().join(" "));
            }
            s.push('\n');
        }
        sections.push(s);
    }
    // Each item is its attribute prefix and its text.
    let block = |head: &str, items: Vec<(String, String)>| -> String {
        match items.as_slice() {
            [(pre, one)] => format!("{pre}{head} {one}\n"),
            _ => format!(
                "{head} (\n{}\n)\n",
                items.iter().map(|(pre, i)| format!("    {pre}{i}")).collect::<Vec<_>>().join("\n")
            ),
        }
    };
    if !m.dependencies.is_empty() {
        sections.push(block(
            "require",
            m.dependencies.iter().map(|(n, s)| (cfg_prefix(m.cfgs.get(n)), require_entry(n, s, m.options.get(n)))).collect(),
        ));
    }
    if !m.links.is_empty() {
        // Unconditional libraries on one line, then one line per condition.
        let mut groups: Vec<(Option<&Cfg>, Vec<String>)> = Vec::new();
        for link in &m.links {
            match groups.iter_mut().find(|(c, _)| *c == link.cfg.as_ref()) {
                Some((_, names)) => names.push(quote(&link.name)),
                None => groups.push((link.cfg.as_ref(), vec![quote(&link.name)])),
            }
        }
        groups.sort_by_key(|(c, _)| c.is_some());
        let lines: Vec<String> =
            groups.iter().map(|(c, names)| format!("{}link {}\n", cfg_prefix(*c), names.join(" "))).collect();
        sections.push(lines.concat());
    }
    if let Some(ws) = &m.workspace
        && !ws.members.is_empty()
    {
        sections.push(block("workspace", ws.members.iter().map(|d| (String::new(), quote(d))).collect()));
    }
    sections.join("\n")
}

/// A module's requirements: each dependency, and the `@cfg` of those
/// required only on some targets.
#[derive(Clone, Copy)]
pub struct Requires<'a> {
    pub deps: &'a BTreeMap<String, DepSpec>,
    pub cfgs: &'a BTreeMap<String, Cfg>,
    pub options: &'a BTreeMap<String, DepOptions>,
}

/// `text`, parsed into `layout` with requirements `old`, changed to require
/// `new` instead: changed entries are rewritten in place (keeping their
/// comment and `@cfg`), removed ones deleted with their `@cfg` lines, and
/// added ones put after the last `require` entry. An entry whose `@cfg`
/// changed is removed and added again. Every other line is kept as it was.
pub fn patch(text: &str, layout: &Layout, old: Requires<'_>, new: Requires<'_>) -> String {
    let originals: Vec<&str> = text.lines().collect();
    let mut lines: Vec<Option<String>> = originals.iter().map(|l| Some(l.to_string())).collect();
    let in_block = |at: usize| layout.blocks.iter().find(|b| b.open < at && at < b.close);

    let mut readded: Vec<&String> = Vec::new();
    for (name, dl) in &layout.deps {
        let gone = match new.deps.get(name) {
            None => true,
            Some(_) if old.cfgs.get(name) != new.cfgs.get(name) => {
                readded.push(name);
                true
            }
            Some(spec) if old.deps.get(name) != Some(spec) || old.options.get(name) != new.options.get(name) => {
                let raw = originals[dl.line];
                let indent: String = raw.chars().take_while(|c| c.is_whitespace()).collect();
                let comment = tokenize(raw).ok().and_then(|(_, c)| c).map(|c| format!(" {}", &raw[c..])).unwrap_or_default();
                let head = if in_block(dl.line).is_some() { "" } else { "require " };
                lines[dl.line] = Some(format!("{indent}{}{head}{}{comment}", dl.prefix, require_entry(name, spec, new.options.get(name))));
                false
            }
            Some(_) => false,
        };
        if gone {
            lines[dl.line] = None;
            for &a in &dl.attr_lines {
                lines[a] = None;
            }
        }
    }
    // A block whose entries were all removed goes too.
    for b in &layout.blocks {
        let entries: Vec<usize> = layout.deps.values().map(|d| d.line).filter(|&at| b.open < at && at < b.close).collect();
        if !entries.is_empty() && entries.iter().all(|&at| lines[at].is_none()) {
            lines[b.open] = None;
            lines[b.close] = None;
            for &a in &b.attr_lines {
                lines[a] = None;
            }
        }
    }

    // Each added entry, with its `@cfg` prefix.
    let added: Vec<(String, String)> = new
        .deps
        .iter()
        .filter(|(n, _)| !layout.deps.contains_key(*n) || readded.contains(n))
        .map(|(n, s)| (cfg_prefix(new.cfgs.get(n)), require_entry(n, s, new.options.get(n))))
        .collect();
    let mut before: BTreeMap<usize, Vec<String>> = BTreeMap::new();
    let mut at_end: Vec<String> = Vec::new();
    if !added.is_empty() {
        // Not into a conditional block: its condition would apply to them.
        let live_block = layout
            .blocks
            .iter()
            .rev()
            .find(|b| !b.gated && lines[b.open].is_some() && lines[b.close].is_some());
        // After the last entry left, or after the block holding it.
        let last_entry = layout
            .deps
            .values()
            .map(|d| d.line)
            .filter(|&at| lines[at].is_some())
            .map(|at| in_block(at).map_or(at, |b| b.close))
            .max();
        match (live_block, last_entry) {
            (Some(b), _) => {
                let indent = layout
                    .deps
                    .values()
                    .find(|d| b.open < d.line && d.line < b.close)
                    .map(|d| originals[d.line].chars().take_while(|c| c.is_whitespace()).collect::<String>())
                    .unwrap_or_else(|| "    ".to_string());
                before.entry(b.close).or_default().extend(added.iter().map(|(pre, e)| format!("{indent}{pre}{e}")));
            }
            (None, Some(at)) => {
                let new_lines: Vec<String> = added.iter().map(|(pre, e)| format!("{pre}require {e}")).collect();
                if at + 1 < lines.len() {
                    before.entry(at + 1).or_default().extend(new_lines);
                } else {
                    at_end.extend(new_lines);
                }
            }
            (None, None) => {
                if lines.iter().rev().flatten().next().is_some_and(|l| !l.trim().is_empty()) {
                    at_end.push(String::new());
                }
                match added.as_slice() {
                    [(pre, one)] => at_end.push(format!("{pre}require {one}")),
                    _ => {
                        at_end.push("require (".to_string());
                        at_end.extend(added.iter().map(|(pre, e)| format!("    {pre}{e}")));
                        at_end.push(")".to_string());
                    }
                }
            }
        }
    }

    let mut out = String::new();
    for (i, line) in lines.into_iter().enumerate() {
        for extra in before.remove(&i).unwrap_or_default() {
            out.push_str(&extra);
            out.push('\n');
        }
        if let Some(line) = line {
            out.push_str(&line);
            out.push('\n');
        }
    }
    for extra in at_end {
        out.push_str(&extra);
        out.push('\n');
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn req<'a>(deps: &'a BTreeMap<String, DepSpec>, cfgs: &'a BTreeMap<String, Cfg>) -> Requires<'a> {
        static NONE: std::sync::OnceLock<BTreeMap<String, DepOptions>> = std::sync::OnceLock::new();
        Requires { deps, cfgs, options: NONE.get_or_init(BTreeMap::new) }
    }

    fn cfg(text: &str) -> Cfg {
        Cfg::parse(text).unwrap()
    }

    fn deps(m: &Manifest) -> Vec<String> {
        m.dependencies.iter().map(|(n, s)| require_entry(n, s, m.options.get(n))).collect()
    }

    #[test]
    fn features_and_require_options() {
        let text = "module serial\nversion 1.0.0\n\nfeature std default\nfeature derive = serial_derive\nfeature rc\nfeature everything = derive rc json/arbitrary json?/raw\n\nrequire serial_derive path ../derive optional\nrequire json path ../json nodefault features a,b\n";
        let (m, _) = parse(text).unwrap();
        assert_eq!(m.features["std"], Feature { default: true, enables: vec![] });
        assert_eq!(m.features["derive"].enables, ["serial_derive"]);
        assert_eq!(m.features["everything"].enables, ["derive", "rc", "json/arbitrary", "json?/raw"]);
        assert!(m.options["serial_derive"].optional);
        assert_eq!(m.options["json"], DepOptions { optional: false, features: vec!["a".into(), "b".into()], no_default: true });
        assert_eq!(deps(&m), ["json path ../json features a,b nodefault", "serial_derive path ../derive optional"]);
        // What `render` writes, `parse` reads back the same.
        let mut fresh = m.clone();
        fresh.origin = None;
        let (again, _) = parse(&render(&fresh)).unwrap();
        assert_eq!((again.features, again.options), (m.features, m.options));

        let bad = |t: &str| parse(&format!("module m\n{t}\n")).unwrap_err();
        assert!(bad("feature a = nothing").contains("neither a feature nor a dependency"), "{}", bad("feature a = nothing"));
        assert!(bad("require x path ../x\nfeature a = x").contains("mark its `require` `optional`"));
        assert!(bad("feature a = y/z").contains("isn't required"));
        assert!(bad("feature a\nfeature a").contains("declared twice"));
        assert!(bad("feature a b").contains("unexpected `b`"));
        assert!(bad("type library").contains("can only be `macro`"));
    }

    #[test]
    fn parses_directives_blocks_and_comments() {
        let text = "// window\nmodule window // the name\nversion 0.2.0\nvertex 0.1\n\nrequire darwin git https://github.com/vertex-language/darwin tag v0.1.0\nrequire (\n    http git https://x.dev/http dir sub // pinned\n    \"@acme/log\" path \"../my log\"\n)\n\nlink System Foundation\n";
        let (m, _) = parse(text).unwrap();
        let module = m.module.as_ref().unwrap();
        assert_eq!((module.name.as_str(), module.version.as_str(), module.vertex.as_deref()), ("window", "0.2.0", Some("0.1")));
        assert_eq!(
            deps(&m),
            [
                "@acme/log path \"../my log\"".to_string(),
                "darwin git https://github.com/vertex-language/darwin tag v0.1.0".to_string(),
                "http git https://x.dev/http dir sub".to_string(),
            ]
        );
        assert_eq!(m.links.iter().map(|l| l.name.as_str()).collect::<Vec<_>>(), ["System", "Foundation"]);
    }

    #[test]
    fn errors_name_the_line() {
        assert_eq!(parse("module a\nfrob x\n").unwrap_err().split(':').next(), Some("line 2"));
        assert!(parse("module a\nrequire b git u tag t rev r\n").unwrap_err().contains("at most one"));
        assert!(parse("module a\nrequire (\n  b path ../b\n").unwrap_err().contains("never closed"));
        assert!(parse("version 1.0.0\n").unwrap_err().contains("module NAME"));
        assert!(parse("module a\nrequire b\n").unwrap_err().contains("after `require b`"));
    }

    #[test]
    fn renders_what_it_parses() {
        let text = "module app\nversion 0.1.0\nvertex 0.1\n\nrequire (\n    a path ../a\n    b git https://x.dev/b branch main\n)\n\nlink System\n";
        let (m, _) = parse(text).unwrap();
        assert_eq!(render(&m), text);
    }

    #[test]
    fn patch_keeps_comments_and_other_lines() {
        let none = BTreeMap::new();
        let text = "// My app.\nmodule app\n\n// Pinned for the TLS fix.\nrequire http git https://x.dev/http tag v1 // keep\nrequire log path ../log\n";
        let (m, layout) = parse(text).unwrap();
        let mut new = m.dependencies.clone();
        new.insert("http".into(), DepSpec::Git { url: "https://x.dev/http".into(), rev: None, tag: Some("v2".into()), branch: None, dir: None });
        new.remove("log");
        new.insert("json".into(), DepSpec::Path { path: "../json".into() });
        assert_eq!(
            patch(text, &layout, req(&m.dependencies, &none), req(&new, &none)),
            "// My app.\nmodule app\n\n// Pinned for the TLS fix.\nrequire http git https://x.dev/http tag v2 // keep\nrequire json path ../json\n"
        );
    }

    #[test]
    fn patch_adds_into_a_block_and_drops_an_emptied_one() {
        let none = BTreeMap::new();
        let text = "module app\n\nrequire (\n\ta path ../a\n)\n";
        let (m, layout) = parse(text).unwrap();
        let mut new = m.dependencies.clone();
        new.insert("b".into(), DepSpec::Path { path: "../b".into() });
        assert_eq!(
            patch(text, &layout, req(&m.dependencies, &none), req(&new, &none)),
            "module app\n\nrequire (\n\ta path ../a\n\tb path ../b\n)\n"
        );
        assert_eq!(patch(text, &layout, req(&m.dependencies, &none), req(&BTreeMap::new(), &none)), "module app\n\n");
    }

    #[test]
    fn patch_appends_the_first_require() {
        let none = BTreeMap::new();
        let (m, layout) = parse("module app\nversion 0.1.0\n").unwrap();
        let mut new = BTreeMap::new();
        new.insert("a".to_string(), DepSpec::Path { path: "../a".into() });
        assert_eq!(
            patch("module app\nversion 0.1.0\n", &layout, req(&m.dependencies, &none), req(&new, &none)),
            "module app\nversion 0.1.0\n\nrequire a path ../a\n"
        );
    }

    #[test]
    fn quotes_only_when_needed() {
        assert_eq!(quote("@acme/web"), "@acme/web");
        assert_eq!(quote("https://x.dev/a"), "https://x.dev/a");
        assert_eq!(quote("my dir"), "\"my dir\"");
        assert_eq!(quote(""), "\"\"");
        assert_eq!(tokenize("a \"b \\\"c\" // d").unwrap().0.iter().map(|t| t.text.as_str()).collect::<Vec<_>>(), ["a", "b \"c"]);
    }

    const GATED: &str = "module window\n\nrequire core path ../core\n@cfg(target_os = \"macos\") require darwin git https://x.dev/darwin\n\n// Win32.\n@cfg(target_os = \"windows\")\nrequire windows git https://x.dev/windows // bindings\n\n@cfg(unix)\nrequire (\n    posix path ../posix\n    @cfg(target_os = \"linux\") wayland path ../wayland\n)\n\n@cfg(target_os = \"macos\") link AppKit\nlink c\n";

    #[test]
    fn cfg_gates_requires_and_links() {
        let (m, _) = parse(GATED).unwrap();
        assert_eq!(m.dependencies.len(), 5);
        assert_eq!(m.cfgs.get("core"), None);
        assert_eq!(m.cfgs["darwin"], cfg("target_os = \"macos\""));
        assert_eq!(m.cfgs["windows"], cfg("target_os = \"windows\""));
        assert_eq!(m.cfgs["posix"], cfg("unix"));
        // A block's condition and the entry's both apply.
        assert_eq!(m.cfgs["wayland"], cfg("all(unix, target_os = \"linux\")"));
        assert_eq!(m.links.len(), 2);
        assert_eq!((m.links[0].name.as_str(), m.links[0].cfg.clone()), ("AppKit", Some(cfg("target_os = \"macos\""))));
        assert_eq!((m.links[1].name.as_str(), m.links[1].cfg.clone()), ("c", None));
    }

    #[test]
    fn cfg_errors() {
        assert!(parse("module a\n@cfg(unix) module b\n").unwrap_err().contains("only `require` and `link`"));
        assert!(parse("module a\n@cfg(unix)\n").unwrap_err().contains("must come before"));
        assert!(parse("module a\n@cfg(debug_assertions) require b path ../b\n").unwrap_err().contains("target only"));
        assert!(parse("module a\n@test require b path ../b\n").unwrap_err().contains("only `@cfg"));
        assert!(parse("module a\n@cfg(unix require b path ../b\n").unwrap_err().contains("never closed"));
        assert!(parse("workspace (\n  @cfg(unix) a\n)\n").unwrap_err().contains("workspace members"));
        assert!(parse("module a\nrequire (\n  b path ../b\n@cfg(unix) )\n").unwrap_err().starts_with("line 4"));
    }

    #[test]
    fn renders_conditions() {
        let (m, _) = parse(GATED).unwrap();
        let text = render(&m);
        assert!(text.contains("    @cfg(target_os = \"windows\") windows git https://x.dev/windows\n"), "{text}");
        assert!(text.contains("    @cfg(all(unix, target_os = \"linux\")) wayland path ../wayland\n"), "{text}");
        assert!(text.contains("link c\n@cfg(target_os = \"macos\") link AppKit\n"), "{text}");
        let (again, _) = parse(&text).unwrap();
        assert_eq!((again.dependencies, again.cfgs, again.links.len()), (m.dependencies, m.cfgs, 2));
    }

    #[test]
    fn patch_keeps_conditions() {
        let (m, layout) = parse(GATED).unwrap();
        let old = req(&m.dependencies, &m.cfgs);
        // Changing a gated entry keeps its `@cfg` and comment.
        let mut deps = m.dependencies.clone();
        deps.insert("windows".into(), DepSpec::Git { url: "https://x.dev/windows".into(), rev: None, tag: Some("v1".into()), branch: None, dir: None });
        let out = patch(GATED, &layout, old, req(&deps, &m.cfgs));
        assert!(out.contains("// Win32.\n@cfg(target_os = \"windows\")\nrequire windows git https://x.dev/windows tag v1 // bindings\n"), "{out}");
        // Removing one takes its `@cfg` line too; a block emptied goes with its own.
        let mut deps = m.dependencies.clone();
        deps.remove("windows");
        deps.remove("posix");
        deps.remove("wayland");
        let out = patch(GATED, &layout, old, req(&deps, &m.cfgs));
        assert!(!out.contains("windows") && !out.contains("@cfg(unix)") && !out.contains("require ("), "{out}");
        assert!(out.contains("// Win32.\n"), "{out}");
        // Added entries go after the gated block, not into it.
        let mut deps = m.dependencies.clone();
        let mut cfgs = m.cfgs.clone();
        deps.insert("json".into(), DepSpec::Path { path: "../json".into() });
        deps.insert("win2".into(), DepSpec::Path { path: "../win2".into() });
        cfgs.insert("win2".into(), cfg("windows"));
        let out = patch(GATED, &layout, old, req(&deps, &cfgs));
        assert!(out.contains("    @cfg(target_os = \"linux\") wayland path ../wayland\n)\nrequire json path ../json\n@cfg(windows) require win2 path ../win2\n"), "{out}");
        let (again, _) = parse(&out).unwrap();
        assert_eq!(again.cfgs.get("json"), None);
        assert_eq!(again.cfgs["win2"], cfg("windows"));
        // A changed condition: removed and added again.
        let mut cfgs = m.cfgs.clone();
        cfgs.insert("darwin".into(), cfg("any(target_os = \"macos\", target_os = \"ios\")"));
        let out = patch(GATED, &layout, old, req(&m.dependencies, &cfgs));
        let (again, _) = parse(&out).unwrap();
        assert_eq!(again.cfgs["darwin"], cfgs["darwin"]);
        assert_eq!(again.dependencies, m.dependencies);
    }
}
