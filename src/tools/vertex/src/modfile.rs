//! The `vs.mod` format: one directive per line, as in Go's `go.mod`.
//!
//! ```text
//! // Native windows, input, clipboard and dialogs.
//! module window
//! version 0.1.0
//! vertex 0.1
//!
//! require objc git https://github.com/vertex-language/objc tag v0.1.0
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
//! `vertex add` and `vertex remove` change only the `require` lines they
//! touch ([`patch`]), so comments, blank lines and order survive.

use std::collections::BTreeMap;

use crate::manifest::{DepSpec, Manifest, ModuleInfo, WorkspaceInfo, validate_module_name};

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
    /// Each dependency's line (0-based).
    deps: BTreeMap<String, usize>,
    /// The `require (` and `)` lines of each `require` block.
    blocks: Vec<(usize, usize)>,
}

/// Parses a `vs.mod` in this format. Errors name the line.
pub fn parse(text: &str) -> Result<(Manifest, Layout), String> {
    let mut layout = Layout::default();
    let mut module: Option<String> = None;
    let mut version: Option<String> = None;
    let mut vertex: Option<String> = None;
    let mut members: Option<Vec<String>> = None;
    let mut dependencies = BTreeMap::new();
    let mut link_libs = Vec::new();
    let mut block: Option<(Kind, usize)> = None;

    for (i, raw) in text.lines().enumerate() {
        let at = |e: String| format!("line {}: {e}", i + 1);
        let (toks, _) = tokenize(raw).map_err(at)?;
        if toks.is_empty() {
            continue;
        }
        let mut entry = |kind: Kind, args: &[Token]| -> Result<(), String> {
            match kind {
                Kind::Require => {
                    let (name, spec) = parse_require(args)?;
                    if dependencies.insert(name.clone(), spec).is_some() {
                        return Err(format!("`{name}` is required twice"));
                    }
                    layout.deps.insert(name, i);
                }
                Kind::Link => link_libs.extend(args.iter().map(|t| t.text.clone())),
                Kind::Workspace => members.get_or_insert_with(Vec::new).extend(args.iter().map(|t| t.text.clone())),
            }
            Ok(())
        };
        if let Some((kind, open)) = block {
            if toks.len() == 1 && toks[0].is(")") {
                if kind == Kind::Require {
                    layout.blocks.push((open, i));
                }
                block = None;
            } else {
                entry(kind, &toks).map_err(at)?;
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
                Some(kind) => block = Some((kind, i)),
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
        match (kind, head.text.as_str()) {
            (Some(kind), _) => {
                if args.is_empty() {
                    return Err(at(format!("`{}` needs a value, or `(` to start a block", head.text)));
                }
                entry(kind, args).map_err(at)?;
            }
            (None, "module") if !head.quoted => set(&mut module, "module").map_err(at)?,
            (None, "version") if !head.quoted => set(&mut version, "version").map_err(at)?,
            (None, "vertex") if !head.quoted => set(&mut vertex, "vertex").map_err(at)?,
            (None, other) => {
                return Err(at(format!(
                    "unknown directive `{other}`: expected `module`, `version`, `vertex`, `require`, `link` or `workspace`"
                )));
            }
        }
    }
    if let Some((kind, open)) = block {
        let name = match kind {
            Kind::Require => "require",
            Kind::Link => "link",
            Kind::Workspace => "workspace",
        };
        return Err(format!("line {}: `{name} (` is never closed with `)`", open + 1));
    }

    let module = match module {
        Some(name) => {
            validate_module_name(&name)?;
            Some(ModuleInfo { name, version: version.unwrap_or_else(|| "0.1.0".to_string()), vertex })
        }
        None if version.is_some() || vertex.is_some() => {
            return Err("`version` and `vertex` describe a module: add a `module NAME` line".to_string());
        }
        None => None,
    };
    if module.is_none() && members.is_none() {
        return Err("a `vs.mod` needs a `module NAME` line (or `workspace` for a workspace)".to_string());
    }
    let workspace = members.map(|members| WorkspaceInfo { members });
    let m = Manifest { module, workspace, dependencies, link_libs, origin: None };
    Ok((m, layout))
}

/// `NAME git URL [rev R | tag T | branch B] [dir D]`, `NAME path DIR`, or
/// `NAME VERSION`.
fn parse_require(args: &[Token]) -> Result<(String, DepSpec), String> {
    let Some((name, rest)) = args.split_first() else {
        return Err("`require` needs a module: `require NAME git URL` or `require NAME path DIR`".to_string());
    };
    let name = name.text.clone();
    validate_module_name(&name)?;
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
    Ok((name, spec))
}

/// A `require` entry without the `require`: `NAME git URL tag T`.
pub fn require_entry(name: &str, spec: &DepSpec) -> String {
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

/// A whole new `vs.mod` for `m`.
pub fn render(m: &Manifest) -> String {
    let mut sections: Vec<String> = Vec::new();
    if let Some(module) = &m.module {
        let mut s = format!("module {}\nversion {}\n", quote(&module.name), quote(&module.version));
        if let Some(v) = &module.vertex {
            s.push_str(&format!("vertex {}\n", quote(v)));
        }
        sections.push(s);
    }
    let block = |head: &str, items: Vec<String>| -> String {
        match items.as_slice() {
            [one] => format!("{head} {one}\n"),
            _ => format!("{head} (\n{}\n)\n", items.iter().map(|i| format!("    {i}")).collect::<Vec<_>>().join("\n")),
        }
    };
    if !m.dependencies.is_empty() {
        sections.push(block("require", m.dependencies.iter().map(|(n, s)| require_entry(n, s)).collect()));
    }
    if !m.link_libs.is_empty() {
        sections.push(format!("link {}\n", m.link_libs.iter().map(|l| quote(l)).collect::<Vec<_>>().join(" ")));
    }
    if let Some(ws) = &m.workspace
        && !ws.members.is_empty()
    {
        sections.push(block("workspace", ws.members.iter().map(|d| quote(d)).collect()));
    }
    sections.join("\n")
}

/// `text`, parsed into `layout` with dependencies `old`, changed to require
/// `new` instead: changed entries are rewritten in place (keeping their
/// comment), removed ones deleted, and added ones put after the last
/// `require` entry. Every other line is kept as it was.
pub fn patch(text: &str, layout: &Layout, old: &BTreeMap<String, DepSpec>, new: &BTreeMap<String, DepSpec>) -> String {
    let originals: Vec<&str> = text.lines().collect();
    let mut lines: Vec<Option<String>> = originals.iter().map(|l| Some(l.to_string())).collect();
    let in_block = |at: usize| layout.blocks.iter().find(|(open, close)| *open < at && at < *close).copied();

    for (name, &at) in &layout.deps {
        match new.get(name) {
            None => lines[at] = None,
            Some(spec) if old.get(name) != Some(spec) => {
                let raw = originals[at];
                let indent: String = raw.chars().take_while(|c| c.is_whitespace()).collect();
                let comment = tokenize(raw).ok().and_then(|(_, c)| c).map(|c| format!(" {}", &raw[c..])).unwrap_or_default();
                let head = if in_block(at).is_some() { "" } else { "require " };
                lines[at] = Some(format!("{indent}{head}{}{comment}", require_entry(name, spec)));
            }
            Some(_) => {}
        }
    }
    // A block whose entries were all removed goes too.
    for &(open, close) in &layout.blocks {
        let entries: Vec<usize> = layout.deps.values().copied().filter(|&at| open < at && at < close).collect();
        if !entries.is_empty() && entries.iter().all(|&at| lines[at].is_none()) {
            lines[open] = None;
            lines[close] = None;
        }
    }

    let added: Vec<String> =
        new.iter().filter(|(n, _)| !layout.deps.contains_key(*n)).map(|(n, s)| require_entry(n, s)).collect();
    let mut before: BTreeMap<usize, Vec<String>> = BTreeMap::new();
    let mut at_end: Vec<String> = Vec::new();
    if !added.is_empty() {
        let live_block = layout.blocks.iter().rev().find(|&&(open, close)| lines[open].is_some() && lines[close].is_some());
        let last_entry = layout.deps.values().copied().filter(|&at| lines[at].is_some()).max();
        match (live_block, last_entry) {
            (Some(&(open, close)), _) => {
                let indent = layout
                    .deps
                    .values()
                    .find(|&&at| open < at && at < close)
                    .map(|&at| originals[at].chars().take_while(|c| c.is_whitespace()).collect::<String>())
                    .unwrap_or_else(|| "    ".to_string());
                before.entry(close).or_default().extend(added.iter().map(|e| format!("{indent}{e}")));
            }
            (None, Some(at)) => {
                let new_lines: Vec<String> = added.iter().map(|e| format!("require {e}")).collect();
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
                    [one] => at_end.push(format!("require {one}")),
                    _ => {
                        at_end.push("require (".to_string());
                        at_end.extend(added.iter().map(|e| format!("    {e}")));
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

    fn deps(m: &Manifest) -> Vec<String> {
        m.dependencies.iter().map(|(n, s)| require_entry(n, s)).collect()
    }

    #[test]
    fn parses_directives_blocks_and_comments() {
        let text = "// window\nmodule window // the name\nversion 0.2.0\nvertex 0.1\n\nrequire objc git https://github.com/vertex-language/objc tag v0.1.0\nrequire (\n    http git https://x.dev/http dir sub // pinned\n    \"@acme/log\" path \"../my log\"\n)\n\nlink System Foundation\n";
        let (m, _) = parse(text).unwrap();
        let module = m.module.as_ref().unwrap();
        assert_eq!((module.name.as_str(), module.version.as_str(), module.vertex.as_deref()), ("window", "0.2.0", Some("0.1")));
        assert_eq!(
            deps(&m),
            [
                "@acme/log path \"../my log\"".to_string(),
                "http git https://x.dev/http dir sub".to_string(),
                "objc git https://github.com/vertex-language/objc tag v0.1.0".to_string(),
            ]
        );
        assert_eq!(m.link_libs, ["System", "Foundation"]);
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
        let text = "// My app.\nmodule app\n\n// Pinned for the TLS fix.\nrequire http git https://x.dev/http tag v1 // keep\nrequire log path ../log\n";
        let (m, layout) = parse(text).unwrap();
        let mut new = m.dependencies.clone();
        new.insert("http".into(), DepSpec::Git { url: "https://x.dev/http".into(), rev: None, tag: Some("v2".into()), branch: None, dir: None });
        new.remove("log");
        new.insert("json".into(), DepSpec::Path { path: "../json".into() });
        assert_eq!(
            patch(text, &layout, &m.dependencies, &new),
            "// My app.\nmodule app\n\n// Pinned for the TLS fix.\nrequire http git https://x.dev/http tag v2 // keep\nrequire json path ../json\n"
        );
    }

    #[test]
    fn patch_adds_into_a_block_and_drops_an_emptied_one() {
        let text = "module app\n\nrequire (\n\ta path ../a\n)\n";
        let (m, layout) = parse(text).unwrap();
        let mut new = m.dependencies.clone();
        new.insert("b".into(), DepSpec::Path { path: "../b".into() });
        assert_eq!(patch(text, &layout, &m.dependencies, &new), "module app\n\nrequire (\n\ta path ../a\n\tb path ../b\n)\n");
        assert_eq!(patch(text, &layout, &m.dependencies, &BTreeMap::new()), "module app\n\n");
    }

    #[test]
    fn patch_appends_the_first_require() {
        let (m, layout) = parse("module app\nversion 0.1.0\n").unwrap();
        let mut new = BTreeMap::new();
        new.insert("a".to_string(), DepSpec::Path { path: "../a".into() });
        assert_eq!(patch("module app\nversion 0.1.0\n", &layout, &m.dependencies, &new), "module app\nversion 0.1.0\n\nrequire a path ../a\n");
    }

    #[test]
    fn quotes_only_when_needed() {
        assert_eq!(quote("@acme/web"), "@acme/web");
        assert_eq!(quote("https://x.dev/a"), "https://x.dev/a");
        assert_eq!(quote("my dir"), "\"my dir\"");
        assert_eq!(quote(""), "\"\"");
        assert_eq!(tokenize("a \"b \\\"c\" // d").unwrap().0.iter().map(|t| t.text.as_str()).collect::<Vec<_>>(), ["a", "b \"c"]);
    }
}
