//! Procedural macros (rustc's `proc_macro_server` and its bridge).
//!
//! A `type macro` module is built as a program that serves its macros
//! (`library/std/src/macros/bridge`). vsc starts it, asks it what macros it
//! has, and sends it token streams to expand, a line per token; see the
//! bridge for the format. Running macros in their own process, as
//! rust-analyzer does, means a macro that panics or loops can't take the
//! compiler with it, and there's no ABI to agree on.
//!
//! Spans cross as numbers into a table kept for each call: 0, 1 and 2 are
//! the call site with `Transparent`, `SemiOpaque` and (for now, since a
//! macro's own module isn't one of this crate's scopes) `SemiOpaque` marks,
//! as `Span.callSite()`, `mixedSite()` and `defSite()`; the rest are the
//! input's tokens, which keep their spans.

use std::io::{BufRead, BufReader, Read, Write};
use std::path::PathBuf;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::{Arc, Mutex};

use vsc_ast::token::{Delimiter, Fragment, IdentIsRaw, Lit, LitKind, Token, TokenKind};
use vsc_ast::tokenstream::TokenBuffer;
use vsc_errors::Level;
use vsc_session::ParseSess;
use vsc_span::{ExpnId, MacroKind, Span, Symbol, Transparency};

/// One `type macro` module's program.
pub struct ProcMacroCrate {
    pub name: String,
    path: PathBuf,
    server: Mutex<Option<Server>>,
}

struct Server {
    child: Child,
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
    /// What it wrote to stderr and nobody has shown yet.
    stderr: Arc<Mutex<String>>,
    reader: Option<std::thread::JoinHandle<()>>,
}

/// A macro one of those programs serves.
pub struct ProcMacro {
    pub krate: Arc<ProcMacroCrate>,
    pub kind: MacroKind,
    pub name: Symbol,
    /// A derive's helper attributes: `@serial(…)` for `Serialize`.
    pub helpers: Vec<Symbol>,
}

impl ProcMacroCrate {
    pub fn new(name: String, path: PathBuf) -> Arc<ProcMacroCrate> {
        Arc::new(ProcMacroCrate { name, path, server: Mutex::new(None) })
    }

    /// The macros it serves.
    pub fn list(self: &Arc<Self>) -> Result<Vec<ProcMacro>, String> {
        let lines = self.request("list\n", None)?;
        let mut out = Vec::new();
        for line in lines {
            let mut words = line.split(' ');
            let kind = match words.next() {
                Some("bang") => MacroKind::Bang,
                Some("attr") => MacroKind::Attr,
                Some("derive") => MacroKind::Derive,
                _ => return Err(format!("unexpected answer `{line}`")),
            };
            let Some(name) = words.next() else { return Err(format!("unexpected answer `{line}`")) };
            out.push(ProcMacro {
                krate: self.clone(),
                kind,
                name: Symbol::intern(name),
                helpers: words.map(Symbol::intern).collect(),
            });
        }
        Ok(out)
    }

    /// Sends `request` and gives the answer's lines. Diagnostics the macro
    /// emits on the way are reported; other output goes to stderr.
    fn request(&self, request: &str, diags: Option<&mut Vec<String>>) -> Result<Vec<String>, String> {
        let mut guard = self.server.lock().unwrap();
        if guard.is_none() {
            *guard = Some(self.start()?);
        }
        let server = guard.as_mut().unwrap();
        let result = server.exchange(request, diags);
        if let Err(why) = result {
            // It died, or answered nonsense: the next call starts it again.
            let mut s = guard.take().unwrap();
            let _ = s.child.kill();
            let _ = s.child.wait();
            drop(s.stdin);
            if let Some(r) = s.reader.take() {
                let _ = r.join();
            }
            let text = std::mem::take(&mut *s.stderr.lock().unwrap());
            return Err(describe_crash(why, &text));
        }
        // What the macro printed to stderr shows as the compiler runs, as
        // in Rust.
        let text = std::mem::take(&mut *server.stderr.lock().unwrap());
        eprint!("{text}");
        result
    }

    fn start(&self) -> Result<Server, String> {
        let mut child = Command::new(&self.path)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| format!("couldn't run `{}`: {e}", self.path.display()))?;
        let stdin = child.stdin.take().unwrap();
        let stdout = BufReader::new(child.stdout.take().unwrap());
        let mut err = child.stderr.take().unwrap();
        let stderr = Arc::new(Mutex::new(String::new()));
        let keep = stderr.clone();
        let reader = std::thread::spawn(move || {
            let mut buf = [0u8; 4096];
            while let Ok(n) = err.read(&mut buf) {
                if n == 0 {
                    break;
                }
                keep.lock().unwrap().push_str(&String::from_utf8_lossy(&buf[..n]));
            }
        });
        Ok(Server { child, stdin, stdout, stderr, reader: Some(reader) })
    }
}

impl Server {
    fn exchange(&mut self, request: &str, mut diags: Option<&mut Vec<String>>) -> Result<Vec<String>, String> {
        self.stdin.write_all(request.as_bytes()).map_err(|e| e.to_string())?;
        self.stdin.flush().map_err(|e| e.to_string())?;
        let mut lines = Vec::new();
        let mut inside = false;
        loop {
            let mut line = String::new();
            let n = self.stdout.read_line(&mut line).map_err(|e| e.to_string())?;
            if n == 0 {
                return Err("it stopped".into());
            }
            let line = line.trim_end_matches(['\n', '\r']);
            if !inside {
                if line == "\u{1}VSC-BEGIN" {
                    inside = true;
                } else if let Some(d) = line.strip_prefix("\u{1}VSC-DIAG ") {
                    if let Some(diags) = diags.as_deref_mut() {
                        diags.push(d.to_string());
                    }
                } else {
                    // Whatever the macro printed.
                    eprintln!("{line}");
                }
                continue;
            }
            if line == "\u{1}VSC-END" {
                return Ok(lines);
            }
            lines.push(line.to_string());
        }
    }
}

/// What to say when a macro's program died: its panic message, as rustc
/// gives it. What it printed before that is shown as it was.
fn describe_crash(why: String, stderr: &str) -> String {
    let Some(at) = stderr.rfind("panicked at ") else {
        eprint!("{stderr}");
        return if stderr.trim().is_empty() { why } else { "it stopped".into() };
    };
    let line_start = stderr[..at].rfind('\n').map_or(0, |i| i + 1);
    eprint!("{}", &stderr[..line_start]);
    // `thread 'main' panicked at FILE:LINE:COL:` then the message.
    let after = &stderr[at..];
    let message = after.split_once('\n').map_or("", |(_, m)| m);
    let message = message.lines().take_while(|l| !l.starts_with("note:")).collect::<Vec<_>>().join("\n");
    message.trim().to_string()
}

impl ProcMacro {
    /// The output of one call. `attr` is an attribute macro's arguments.
    /// Errors are reported, and give `None`.
    pub fn expand(&self, psess: &ParseSess, attr: Option<&[Token]>, input: &[Token], call_site: Span, expn: ExpnId) -> Option<TokenBuffer> {
        let root = call_site.ctxt();
        let mut spans = vec![
            call_site.with_ctxt(root.apply_mark(expn, Transparency::Transparent)),
            call_site.with_ctxt(root.apply_mark(expn, Transparency::SemiOpaque)),
            call_site.with_ctxt(root.apply_mark(expn, Transparency::SemiOpaque)),
        ];
        let kind = match self.kind {
            MacroKind::Bang => "bang",
            MacroKind::Attr => "attr",
            MacroKind::Derive => "derive",
        };
        let mut request = format!("expand {kind} {}\n", self.name);
        if let Some(attr) = attr {
            write_stream(attr, &mut spans, &mut request);
        }
        write_stream(input, &mut spans, &mut request);
        let mut diags = Vec::new();
        let lines = match self.krate.request(&request, Some(&mut diags)) {
            Ok(lines) => lines,
            Err(why) => {
                psess
                    .dcx
                    .struct_span_err(call_site, format!("the procedural {} `{}` panicked", self.kind.descr(), self.name))
                    .with_help(format!("message: {why}"))
                    .emit();
                return None;
            }
        };
        for d in &diags {
            emit_diagnostic(psess, d, &spans, call_site);
        }
        let Some((first, rest)) = lines.split_first() else {
            psess.dcx.struct_span_err(call_site, format!("`{}` gave no answer", self.name)).emit();
            return None;
        };
        if first != "ok" {
            psess.dcx.struct_span_err(call_site, format!("couldn't expand `{}`: {first}", self.name)).emit();
            return None;
        }
        match read_stream(psess, rest, &spans, call_site) {
            Ok(mut tokens) => {
                let end = call_site.shrink_to_hi().with_ctxt(spans[0].ctxt());
                tokens.push(Token::new(TokenKind::Eof, end));
                Some(TokenBuffer::new(tokens))
            }
            Err(why) => {
                psess
                    .dcx
                    .struct_span_err(call_site, format!("the {} `{}` gave tokens that aren't Vertex: {why}", self.kind.descr(), self.name))
                    .emit();
                None
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Tokens to lines
// ---------------------------------------------------------------------------

fn span_id(span: Span, spans: &mut Vec<Span>) -> usize {
    spans.push(span);
    spans.len() - 1
}

fn flag(b: bool) -> char {
    if b { '1' } else { '0' }
}

/// Writes tokens as the bridge's lines, then `.`. Compound punctuation is
/// split, the last character `Joint` when the next token touches it, as
/// rustc's are.
fn write_stream(tokens: &[Token], spans: &mut Vec<Span>, out: &mut String) {
    use std::fmt::Write as _;
    // Where each group closes.
    let mut closes = vec![usize::MAX; tokens.len()];
    let mut stack = Vec::new();
    for (i, t) in tokens.iter().enumerate() {
        if t.kind.open_delim().is_some() {
            stack.push(i);
        } else if t.kind.close_delim().is_some()
            && let Some(o) = stack.pop()
        {
            closes[o] = i;
        }
    }
    for (i, t) in tokens.iter().enumerate() {
        let nl = flag(t.line_break_before);
        match t.kind {
            TokenKind::Eof => break,
            k if k.open_delim().is_some() => {
                let d = match k.open_delim().unwrap() {
                    Delimiter::Parenthesis => 'p',
                    Delimiter::Brace => 'b',
                    Delimiter::Bracket => 'k',
                    Delimiter::Invisible(_) => 'n',
                };
                let close = tokens.get(closes[i]).map_or(t.span, |c| c.span);
                let open = span_id(t.span, spans);
                let close_id = span_id(close, spans);
                let whole = span_id(t.span.to(close), spans);
                let _ = writeln!(out, "( {d} {open} {close_id} {whole} {nl}");
            }
            k if k.close_delim().is_some() => {
                let _ = writeln!(out, ") {nl}");
            }
            TokenKind::Ident(name, raw) => {
                let id = span_id(t.span, spans);
                let _ = writeln!(out, "i {id} {nl} {} {name}", flag(raw == IdentIsRaw::Yes));
            }
            TokenKind::Lifetime(name, raw) => {
                let id = span_id(t.span, spans);
                let _ = writeln!(out, "p {id} {nl} J '");
                let _ = writeln!(out, "i {id} 0 {} {name}", flag(raw == IdentIsRaw::Yes));
            }
            TokenKind::Literal(lit) => {
                let id = span_id(t.span, spans);
                let _ = writeln!(out, "l {id} {nl} {}", escape(&lit.to_string()));
            }
            TokenKind::DocComment(kind, _, text) => {
                // `@doc = "…"`, as Rust's `#[doc = "…"]`.
                let id = span_id(t.span, spans);
                let _ = kind;
                let text = text.to_string();
                let _ = writeln!(out, "p {id} {nl} A @");
                let _ = writeln!(out, "i {id} 0 0 doc");
                let _ = writeln!(out, "p {id} 0 A =");
                let _ = writeln!(out, "l {id} 0 {}", escape(&str_literal(&text)));
            }
            k => {
                let text = k.as_string();
                let next_touches = tokens.get(i + 1).is_some_and(|n| {
                    n.span.lo() == t.span.hi() && !n.line_break_before && is_punct(n.kind)
                });
                let id = span_id(t.span, spans);
                let chars: Vec<char> = text.chars().collect();
                for (j, c) in chars.iter().enumerate() {
                    let last = j + 1 == chars.len();
                    let joint = if last { next_touches } else { true };
                    let line = if j == 0 { nl } else { '0' };
                    let _ = writeln!(out, "p {id} {line} {} {c}", if joint { 'J' } else { 'A' });
                }
            }
        }
    }
    out.push_str(".\n");
}

fn is_punct(k: TokenKind) -> bool {
    !matches!(
        k,
        TokenKind::Ident(..)
            | TokenKind::Lifetime(..)
            | TokenKind::Literal(_)
            | TokenKind::DocComment(..)
            | TokenKind::Eof
    ) && k.open_delim().is_none()
        && k.close_delim().is_none()
}

fn escape(s: &str) -> String {
    s.replace('\\', "\\\\").replace('\n', "\\n").replace('\r', "\\r")
}

fn unescape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut chars = s.chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.next() {
                Some('n') => out.push('\n'),
                Some('r') => out.push('\r'),
                Some('1') => out.push('\u{1}'),
                Some(c) => out.push(c),
                None => {}
            }
        } else {
            out.push(c);
        }
    }
    out
}

/// `"text"`, escaped as a Vertex string.
fn str_literal(text: &str) -> String {
    let mut out = String::from("\"");
    for c in text.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 32 => out.push_str(&format!("\\u{{{:x}}}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

// ---------------------------------------------------------------------------
// Lines to tokens
// ---------------------------------------------------------------------------

/// Vertex's punctuation of more than one character, longest first.
const COMPOUND: &[(&str, TokenKind)] = &[
    ("<<=", TokenKind::ShlEq),
    (">>=", TokenKind::ShrEq),
    ("...", TokenKind::DotDotDot),
    ("..=", TokenKind::DotDotEq),
    ("<=", TokenKind::Le),
    ("==", TokenKind::EqEq),
    ("!=", TokenKind::Ne),
    (">=", TokenKind::Ge),
    ("&&", TokenKind::AndAnd),
    ("||", TokenKind::OrOr),
    ("<<", TokenKind::Shl),
    (">>", TokenKind::Shr),
    ("+=", TokenKind::PlusEq),
    ("-=", TokenKind::MinusEq),
    ("*=", TokenKind::StarEq),
    ("/=", TokenKind::SlashEq),
    ("%=", TokenKind::PercentEq),
    ("^=", TokenKind::CaretEq),
    ("&=", TokenKind::AndEq),
    ("|=", TokenKind::OrEq),
    ("..", TokenKind::DotDot),
    ("->", TokenKind::RArrow),
    ("<-", TokenKind::LArrow),
    ("=>", TokenKind::FatArrow),
];

fn single(c: char) -> Option<TokenKind> {
    Some(match c {
        '=' => TokenKind::Eq,
        '<' => TokenKind::Lt,
        '>' => TokenKind::Gt,
        '!' => TokenKind::Bang,
        '~' => TokenKind::Tilde,
        '+' => TokenKind::Plus,
        '-' => TokenKind::Minus,
        '*' => TokenKind::Star,
        '/' => TokenKind::Slash,
        '%' => TokenKind::Percent,
        '^' => TokenKind::Caret,
        '&' => TokenKind::And,
        '|' => TokenKind::Or,
        '@' => TokenKind::At,
        '.' => TokenKind::Dot,
        ',' => TokenKind::Comma,
        ';' => TokenKind::Semi,
        ':' => TokenKind::Colon,
        '#' => TokenKind::Pound,
        '$' => TokenKind::Dollar,
        '?' => TokenKind::Question,
        _ => return None,
    })
}

/// A run of punctuation, joined where the macro said and Vertex has a
/// token for it.
fn glue(run: &mut Vec<(char, Span, bool)>, out: &mut Vec<Token>) -> Result<(), String> {
    let mut i = 0;
    while i < run.len() {
        let rest: String = run[i..].iter().map(|r| r.0).collect();
        let (span, nl) = (run[i].1, run[i].2);
        if let Some((text, kind)) = COMPOUND.iter().find(|(text, _)| rest.starts_with(text)) {
            let n = text.chars().count();
            let mut t = Token::new(*kind, span.to(run[i + n - 1].1));
            t.line_break_before = nl;
            out.push(t);
            i += n;
            continue;
        }
        let kind = single(run[i].0).ok_or_else(|| format!("`{}` isn't punctuation", run[i].0))?;
        let mut t = Token::new(kind, span);
        t.line_break_before = nl;
        out.push(t);
        i += 1;
    }
    run.clear();
    Ok(())
}

enum Pending {
    Literal { at: usize, text: String },
}

/// Reads the bridge's lines, up to `.`, into tokens.
fn read_stream(psess: &ParseSess, lines: &[String], spans: &[Span], call_site: Span) -> Result<Vec<Token>, String> {
    let span = |id: &str| -> Result<Span, String> {
        let n: usize = id.parse().map_err(|_| format!("bad span `{id}`"))?;
        Ok(spans.get(n).copied().unwrap_or(spans[0]))
    };
    let _ = call_site;
    let mut out: Vec<Token> = Vec::new();
    let mut run: Vec<(char, Span, bool)> = Vec::new();
    let mut pending: Vec<Pending> = Vec::new();
    // Open groups: the close token to write.
    let mut stack: Vec<Token> = Vec::new();
    let mut lifetime = false;
    for line in lines {
        if line == "." {
            break;
        }
        let mut f = line.splitn(4, ' ');
        let tag = f.next().unwrap_or("");
        if tag != "p" && !run.is_empty() {
            if lifetime {
                return Err("`'` must be followed by a name".into());
            }
            glue(&mut run, &mut out)?;
        }
        match tag {
            "(" => {
                let mut g = line.split(' ').skip(1);
                let d = g.next().ok_or("bad group")?;
                let open = span(g.next().ok_or("bad group")?)?;
                let close = span(g.next().ok_or("bad group")?)?;
                let _whole = g.next();
                let nl = g.next() == Some("1");
                let delim = match d {
                    "p" => Delimiter::Parenthesis,
                    "b" => Delimiter::Brace,
                    "k" => Delimiter::Bracket,
                    _ => Delimiter::Invisible(Fragment::Expr),
                };
                let mut t = Token::new(TokenKind::open_for(delim), open);
                t.line_break_before = nl;
                out.push(t);
                stack.push(Token::new(TokenKind::close_for(delim), close));
            }
            ")" => {
                let mut t = stack.pop().ok_or("unbalanced group")?;
                t.line_break_before = f.next() == Some("1");
                out.push(t);
            }
            "i" => {
                let sp = span(f.next().ok_or("bad ident")?)?;
                let nl = f.next() == Some("1");
                let rest = f.next().ok_or("bad ident")?;
                let (raw, name) = rest.split_once(' ').ok_or("bad ident")?;
                if !is_ident(name) {
                    return Err(format!("`{name}` isn't a name"));
                }
                let raw = if raw == "1" { IdentIsRaw::Yes } else { IdentIsRaw::No };
                if lifetime {
                    // `'a`: Vertex writes lifetimes without the quote.
                    let (_, qs, qnl) = run.pop().unwrap();
                    lifetime = false;
                    let mut t = Token::new(TokenKind::Ident(Symbol::intern(name), raw), qs.to(sp));
                    t.line_break_before = qnl;
                    out.push(t);
                    continue;
                }
                let mut t = Token::new(TokenKind::Ident(Symbol::intern(name), raw), sp);
                t.line_break_before = nl;
                out.push(t);
            }
            "p" => {
                let sp = span(f.next().ok_or("bad punct")?)?;
                let nl = f.next() == Some("1");
                let rest = f.next().ok_or("bad punct")?;
                let (spacing, ch) = rest.split_once(' ').ok_or("bad punct")?;
                let c = ch.chars().next().ok_or("bad punct")?;
                if c == '\'' {
                    if !run.is_empty() {
                        glue(&mut run, &mut out)?;
                    }
                    run.push((c, sp, nl));
                    lifetime = true;
                    continue;
                }
                if lifetime {
                    return Err("`'` must be followed by a name".into());
                }
                run.push((c, sp, nl));
                if spacing != "J" {
                    glue(&mut run, &mut out)?;
                }
            }
            "l" => {
                let sp = span(f.next().ok_or("bad literal")?)?;
                let nl = f.next() == Some("1");
                let text = unescape(f.next().unwrap_or(""));
                let mut t = Token::new(TokenKind::Literal(Lit::new(LitKind::Err, Symbol::intern(""), None)), sp);
                t.line_break_before = nl;
                pending.push(Pending::Literal { at: out.len(), text });
                out.push(t);
            }
            _ => return Err(format!("unexpected line `{line}`")),
        }
    }
    if lifetime {
        return Err("`'` must be followed by a name".into());
    }
    if !run.is_empty() {
        glue(&mut run, &mut out)?;
    }
    if !stack.is_empty() {
        return Err("unbalanced group".into());
    }
    // Literals, lexed together. A negative one becomes `-` and the literal.
    let texts: Vec<String> = pending.iter().map(|Pending::Literal { text, .. }| text.clone()).collect();
    let lits = vsc_parse::lex_literals(psess, &texts);
    let mut inserted = 0;
    for (Pending::Literal { at, text }, lit) in pending.iter().zip(lits) {
        let at = at + inserted;
        let Some((negative, lit)) = lit else { return Err(format!("`{text}` isn't a literal")) };
        out[at].kind = TokenKind::Literal(lit);
        if negative {
            let mut minus = Token::new(TokenKind::Minus, out[at].span);
            minus.line_break_before = out[at].line_break_before;
            out[at].line_break_before = false;
            out.insert(at, minus);
            inserted += 1;
        }
    }
    Ok(out)
}

fn is_ident(s: &str) -> bool {
    let mut chars = s.chars();
    matches!(chars.next(), Some(c) if c == '_' || c.is_alphabetic()) && chars.all(|c| c == '_' || c.is_alphanumeric())
}

/// Reports a `Diagnostic` a macro emitted: `LEVEL SPAN MESSAGE`, children
/// after `\u{1}`.
fn emit_diagnostic(psess: &ParseSess, line: &str, spans: &[Span], call_site: Span) {
    let mut parts = line.split('\u{1}');
    let parse = |part: &str| -> Option<(Level, Option<Span>, String)> {
        let mut f = part.splitn(3, ' ');
        let level = match f.next()? {
            "error" => Level::Error,
            "warning" => Level::Warning,
            "note" => Level::Note,
            _ => Level::Help,
        };
        let span = f.next()?.parse::<usize>().ok().map(|n| spans.get(n).copied().unwrap_or(call_site));
        Some((level, span, unescape(f.next().unwrap_or(""))))
    };
    let Some((level, span, message)) = parts.next().and_then(parse) else { return };
    let span = span.unwrap_or(call_site);
    let mut diag = match level {
        Level::Warning => psess.dcx.struct_span_warn(span, message),
        _ => psess.dcx.struct_span_err(span, message),
    };
    for child in parts.filter_map(parse) {
        diag = match (child.0, child.1) {
            (Level::Note, Some(sp)) => diag.with_span_note(sp, child.2),
            (Level::Note, None) => diag.with_note(child.2),
            (_, _) => diag.with_help(child.2),
        };
    }
    diag.emit();
}

// ---------------------------------------------------------------------------
// The server's `main`
// ---------------------------------------------------------------------------

/// For a `type macro` module (`cfg(proc_macro)`): finds its `@macro`,
/// `@attributeMacro` and `@deriveMacro(Name, attributes(…))` functions and
/// adds a `main` that serves them (rustc's `proc_macro_harness`).
pub fn inject_server(psess: &ParseSess, krate: &mut vsc_ast::Crate) {
    use std::fmt::Write as _;
    use vsc_ast::{AttrArgs, AttrKind, ItemKind, VisibilityKind};
    use vsc_ast::tokenstream::TokenTree;

    struct Found {
        call: String,
        package: Vec<String>,
        func: String,
    }
    fn names(tts: &[TokenTree]) -> Vec<String> {
        tts.iter()
            .filter_map(|t| match t {
                TokenTree::Token(t) => match t.kind {
                    TokenKind::Ident(s, _) => Some(s.to_string()),
                    _ => None,
                },
                _ => None,
            })
            .collect()
    }
    fn collect(psess: &ParseSess, pkg: &mut vsc_ast::Package, path: &mut Vec<String>, out: &mut Vec<Found>) {
        for file in &mut pkg.files {
            for item in &mut file.items {
                let ItemKind::Fn(f) = &item.kind else { continue };
                let func = f.ident.name.to_string();
                for attr in &item.attrs {
                    let Some(name) = attr.name() else { continue };
                    let call = match name.as_str() {
                        "macro" => format!("bang(\"{func}\", "),
                        "attributeMacro" => format!("attr(\"{func}\", "),
                        "deriveMacro" => {
                            let AttrKind::Normal(n) = &attr.kind else { continue };
                            let AttrArgs::Delimited(d) = &n.args else {
                                psess.dcx.struct_span_err(attr.span, "`@deriveMacro` takes the trait's name: `@deriveMacro(Name)`").emit();
                                continue;
                            };
                            let Some(TokenTree::Token(first)) = d.tokens.first() else { continue };
                            let TokenKind::Ident(trait_name, _) = first.kind else { continue };
                            let mut helpers = Vec::new();
                            for (i, t) in d.tokens.iter().enumerate() {
                                if let TokenTree::Token(t) = t
                                    && matches!(t.kind, TokenKind::Ident(s, _) if s.as_str() == "attributes")
                                    && let Some(TokenTree::Delimited(_, _, inner)) = d.tokens.get(i + 1)
                                {
                                    helpers.extend(names(inner));
                                }
                            }
                            let helpers: Vec<String> = helpers.iter().map(|h| format!("\"{h}\"")).collect();
                            format!("derive(\"{trait_name}\", &[{}], ", helpers.join(", "))
                        }
                        _ => continue,
                    };
                    out.push(Found { call, package: path.clone(), func: func.clone() });
                }
                if !out.is_empty() && out.last().unwrap().func == func {
                    item.vis.kind = VisibilityKind::Public;
                }
            }
        }
        for child in &mut pkg.children {
            path.push(child.name.name.to_string());
            collect(psess, child, path, out);
            path.pop();
        }
    }

    let mut found = Vec::new();
    collect(psess, &mut krate.root, &mut Vec::new(), &mut found);
    let package = krate.root.files.iter().find_map(|f| f.package.as_ref().map(|p| p.name.name.to_string()));
    let mut src = String::new();
    if let Some(p) = package {
        let _ = writeln!(src, "package {p}");
    }
    src.push_str("import __vsc_macros_bridge from \"macros/bridge\"\n");
    let mut aliases: Vec<Vec<String>> = Vec::new();
    for f in &found {
        if !f.package.is_empty() && !aliases.contains(&f.package) {
            let _ = writeln!(src, "import __vsc_macros_{} from \"./{}\"", aliases.len(), f.package.join("/"));
            aliases.push(f.package.clone());
        }
    }
    src.push_str("\nfunc main() {\n    var __macros = Vec.new()\n");
    for f in &found {
        let func = match aliases.iter().position(|a| *a == f.package) {
            Some(i) if !f.package.is_empty() => format!("__vsc_macros_{i}.{}", f.func),
            _ => f.func.clone(),
        };
        let _ = writeln!(src, "    __macros.push(__vsc_macros_bridge.{}{func}))", f.call);
    }
    src.push_str("    __vsc_macros_bridge.serve(__macros)\n}\n");
    let file = vsc_parse::parse_source_str(psess, vsc_span::FileName::Custom("<procedural-macro-server>".to_string()), src);
    krate.root.files.push(file);
}
