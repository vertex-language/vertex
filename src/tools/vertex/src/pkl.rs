//! Static declarative Apple Pkl (`apple/pkl`) subset parser, formatter, and
//! comment-preserving patcher shared by `vs.mod` and `vs.sum`.
//!
//! Supported constructs (every file accepted here is valid Apple Pkl):
//! - Comments: `//`, `///`, and nested `/* ... */`
//! - Properties: `ident = value`, `ident { ... }`, `["key"] = value`, `["key"] { ... }`
//! - Listings (ordered elements): `ident { "a"; "b" }` or one element per line
//! - Separators: newlines or `;` (never `,`)
//! - Values: `"string"` (`\"`, `\\`, `\n`, `\r`, `\t`, `\u{...}`), integers, `true` / `false`, `{ ... }`

use std::collections::HashMap;
use std::fmt::Write as _;

/// Reserved words and built-in object members in Apple Pkl that must be quoted
/// as `["..."]` when used as a property key so every file stays valid Pkl.
const PKL_KEYWORDS: &[&str] = &[
    "abstract", "amends", "as", "case", "class", "const", "default", "else",
    "extends", "external", "false", "fixed", "for", "function", "hidden", "if",
    "import", "in", "is", "let", "local", "module", "new", "null", "open",
    "out", "outer", "override", "protected", "read", "record", "super",
    "switch", "this", "throw", "trace", "true", "typealias", "unknown",
    "vararg", "when",
];

/// Byte span and 1-based line number inside the source text.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Span {
    pub start: usize,
    pub end: usize,
    pub line: usize,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Document {
    pub entries: Vec<Entry>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Entry {
    Prop {
        key: String,
        value: Value,
        span: Span,
        key_line: usize,
    },
    Elem {
        value: Value,
        span: Span,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Value {
    Str(String, Span),
    Int(i64, Span),
    Bool(bool, Span),
    Block(Block),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Block {
    pub entries: Vec<Entry>,
    /// Byte span of the entire `{ ... }` block (including braces).
    pub span: Span,
    /// Byte offset immediately after `{`.
    pub open_end: usize,
    /// Byte offset of the closing `}`.
    pub close_start: usize,
}

impl Value {
    pub fn span(&self) -> Span {
        match self {
            Value::Str(_, s) | Value::Int(_, s) | Value::Bool(_, s) => *s,
            Value::Block(b) => b.span,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Value::Str(s, _) => Some(s.as_str()),
            _ => None,
        }
    }

    pub fn as_int(&self) -> Option<i64> {
        match self {
            Value::Int(n, _) => Some(*n),
            _ => None,
        }
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            Value::Bool(b, _) => Some(*b),
            _ => None,
        }
    }

    pub fn as_block(&self) -> Option<&Block> {
        match self {
            Value::Block(b) => Some(b),
            _ => None,
        }
    }

    pub fn kind_name(&self) -> &'static str {
        match self {
            Value::Str(_, _) => "a string",
            Value::Int(_, _) => "an integer",
            Value::Bool(_, _) => "a boolean",
            Value::Block(_) => "a block",
        }
    }
}

impl Block {
    /// Extracts a list of strings from a Pkl listing block (`{ "a"; "b" }`).
    pub fn as_string_list(&self, context: &str) -> Result<Vec<String>, String> {
        let mut out = Vec::new();
        for entry in &self.entries {
            match entry {
                Entry::Elem { value: Value::Str(s, _), .. } => out.push(s.clone()),
                Entry::Elem { value, span } => {
                    return Err(format!(
                        "line {}: expected a string in `{context}`, found {}",
                        span.line,
                        value.kind_name()
                    ));
                }
                Entry::Prop { key, key_line, .. } => {
                    return Err(format!(
                        "line {key_line}: unexpected property `{key}` inside list `{context}`"
                    ));
                }
            }
        }
        Ok(out)
    }

    /// Ensures every entry in this block is a property (no bare list elements)
    /// and returns `(key, value, key_line)` tuples.
    pub fn props(&self, context: &str) -> Result<Vec<(&str, &Value, usize)>, String> {
        let mut out = Vec::new();
        for entry in &self.entries {
            match entry {
                Entry::Prop { key, value, key_line, .. } => out.push((key.as_str(), value, *key_line)),
                Entry::Elem { span, .. } => {
                    return Err(format!(
                        "line {}: unexpected list element inside `{context}` (expected `key = value` or `key {{ ... }}`)",
                        span.line
                    ));
                }
            }
        }
        Ok(out)
    }

    pub fn find_prop(&self, key: &str) -> Option<&Entry> {
        self.entries.iter().find(|e| matches!(e, Entry::Prop { key: k, .. } if k == key))
    }
}

impl Document {
    pub fn props(&self) -> Result<Vec<(&str, &Value, usize)>, String> {
        let mut out = Vec::new();
        for entry in &self.entries {
            match entry {
                Entry::Prop { key, value, key_line, .. } => out.push((key.as_str(), value, *key_line)),
                Entry::Elem { span, .. } => {
                    return Err(format!(
                        "line {}: unexpected bare value at top level (expected `key = value` or `key {{ ... }}`)",
                        span.line
                    ));
                }
            }
        }
        Ok(out)
    }

    pub fn find_prop(&self, key: &str) -> Option<&Entry> {
        self.entries.iter().find(|e| matches!(e, Entry::Prop { key: k, .. } if k == key))
    }
}

/// Parses a static Pkl document from `text`.
pub fn parse(text: &str) -> Result<Document, String> {
    let tokens = lex(text)?;
    let mut p = Parser { tokens, pos: 0, text };
    let entries = p.parse_entries(false)?;
    if let Some(tok) = p.peek() {
        return Err(format!("line {}: unexpected `{}`", tok.span.line, tok.describe()));
    }
    Ok(Document { entries })
}

/// Returns whether `k` is a plain Pkl identifier that does not need `["..."]` quoting.
pub fn is_plain_key(k: &str) -> bool {
    let mut chars = k.chars();
    let Some(first) = chars.next() else { return false };
    if !(first == '_' || first.is_ascii_alphabetic()) {
        return false;
    }
    if !chars.all(|c| c == '_' || c.is_ascii_alphanumeric()) {
        return false;
    }
    !PKL_KEYWORDS.contains(&k)
}

/// Formats a property key for Apple Pkl: bare if a plain non-keyword identifier,
/// otherwise `["escaped"]`.
pub fn format_key(k: &str) -> String {
    if is_plain_key(k) {
        k.to_string()
    } else {
        format!("[{}]", format_str(k))
    }
}

/// Formats a string literal with Apple Pkl escapes.
pub fn format_str(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if c.is_control() => {
                let _ = write!(out, "\\u{{{:x}}}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// Builds an unknown-key error naming the line and suggesting the closest valid key.
pub fn unknown_key_err(line: usize, key: &str, context: &str, allowed: &[&str]) -> String {
    let mut msg = format!("line {line}: unknown key `{key}` in {context}");
    if let Some(best) = nearest_key(key, allowed) {
        let _ = write!(msg, "; did you mean `{best}`?");
    }
    msg
}

fn nearest_key<'a>(needle: &str, candidates: &[&'a str]) -> Option<&'a str> {
    let mut best: Option<(&'a str, usize)> = None;
    for &c in candidates {
        let d = edit_distance(needle, c);
        let limit = (c.len().max(needle.len()) / 2).max(2);
        if d <= limit && best.is_none_or(|(_, bd)| d < bd) {
            best = Some((c, d));
        }
    }
    best.map(|(k, _)| k)
}

fn edit_distance(a: &str, b: &str) -> usize {
    let a: Vec<char> = a.chars().collect();
    let b: Vec<char> = b.chars().collect();
    let mut prev: Vec<usize> = (0..=b.len()).collect();
    let mut curr = vec![0; b.len() + 1];
    for (i, &ca) in a.iter().enumerate() {
        curr[0] = i + 1;
        for (j, &cb) in b.iter().enumerate() {
            let cost = usize::from(ca != cb);
            curr[j + 1] = (prev[j + 1] + 1).min(curr[j] + 1).min(prev[j] + cost);
        }
        std::mem::swap(&mut prev, &mut curr);
    }
    prev[b.len()]
}

// --- Lexer ---

#[derive(Clone, Debug, PartialEq, Eq)]
enum TokKind {
    Ident(String),
    Str(String),
    Int(i64),
    Bool(bool),
    Eq,
    LBrace,
    RBrace,
    LBracket,
    RBracket,
    Semi,
    Newline,
}

#[derive(Clone, Debug)]
struct Token {
    kind: TokKind,
    span: Span,
}

impl Token {
    fn describe(&self) -> String {
        match &self.kind {
            TokKind::Ident(s) => s.clone(),
            TokKind::Str(s) => format_str(s),
            TokKind::Int(n) => n.to_string(),
            TokKind::Bool(b) => b.to_string(),
            TokKind::Eq => "=".to_string(),
            TokKind::LBrace => "{".to_string(),
            TokKind::RBrace => "}".to_string(),
            TokKind::LBracket => "[".to_string(),
            TokKind::RBracket => "]".to_string(),
            TokKind::Semi => ";".to_string(),
            TokKind::Newline => "newline".to_string(),
        }
    }
}

fn lex(text: &str) -> Result<Vec<Token>, String> {
    let bytes = text.as_bytes();
    let len = bytes.len();
    let mut i = 0;
    let mut line = 1usize;
    let mut out = Vec::new();

    while i < len {
        let b = bytes[i];
        match b {
            b' ' | b'\t' | b'\r' => {
                i += 1;
            }
            b'\n' => {
                out.push(Token {
                    kind: TokKind::Newline,
                    span: Span { start: i, end: i + 1, line },
                });
                line += 1;
                i += 1;
            }
            b'/' if i + 1 < len && bytes[i + 1] == b'/' => {
                i += 2;
                while i < len && bytes[i] != b'\n' {
                    i += 1;
                }
            }
            b'/' if i + 1 < len && bytes[i + 1] == b'*' => {
                let start_line = line;
                i += 2;
                let mut depth = 1usize;
                while i < len && depth > 0 {
                    if i + 1 < len && bytes[i] == b'/' && bytes[i + 1] == b'*' {
                        depth += 1;
                        i += 2;
                    } else if i + 1 < len && bytes[i] == b'*' && bytes[i + 1] == b'/' {
                        depth -= 1;
                        i += 2;
                    } else {
                        if bytes[i] == b'\n' {
                            line += 1;
                        }
                        i += 1;
                    }
                }
                if depth != 0 {
                    return Err(format!("line {start_line}: unclosed `/*` block comment"));
                }
            }
            b'=' => {
                out.push(Token { kind: TokKind::Eq, span: Span { start: i, end: i + 1, line } });
                i += 1;
            }
            b'{' => {
                out.push(Token { kind: TokKind::LBrace, span: Span { start: i, end: i + 1, line } });
                i += 1;
            }
            b'}' => {
                out.push(Token { kind: TokKind::RBrace, span: Span { start: i, end: i + 1, line } });
                i += 1;
            }
            b'[' => {
                out.push(Token { kind: TokKind::LBracket, span: Span { start: i, end: i + 1, line } });
                i += 1;
            }
            b']' => {
                out.push(Token { kind: TokKind::RBracket, span: Span { start: i, end: i + 1, line } });
                i += 1;
            }
            b';' => {
                out.push(Token { kind: TokKind::Semi, span: Span { start: i, end: i + 1, line } });
                i += 1;
            }
            b',' => {
                return Err(format!(
                    "line {line}: unexpected `,` (Pkl separates entries with newlines or `;`, not `,`)"
                ));
            }
            b'"' => {
                let start = i;
                let start_line = line;
                i += 1;
                let mut s = String::new();
                let mut closed = false;
                while i < len {
                    let ch = text[i..].chars().next().unwrap();
                    if ch == '"' {
                        i += 1;
                        closed = true;
                        break;
                    }
                    if ch == '\n' {
                        return Err(format!("line {start_line}: string literal is never closed"));
                    }
                    if ch == '\\' {
                        i += 1;
                        if i >= len {
                            return Err(format!("line {start_line}: unterminated escape sequence"));
                        }
                        let esc = text[i..].chars().next().unwrap();
                        i += esc.len_utf8();
                        match esc {
                            '"' => s.push('"'),
                            '\\' => s.push('\\'),
                            'n' => s.push('\n'),
                            'r' => s.push('\r'),
                            't' => s.push('\t'),
                            '(' => {
                                return Err(format!(
                                    "line {start_line}: string interpolation `\\(...)` is not supported in static `vs.mod` / `vs.sum`"
                                ));
                            }
                            'u' => {
                                if i >= len || bytes[i] != b'{' {
                                    return Err(format!("line {start_line}: expected `\\u{{...}}` unicode escape"));
                                }
                                i += 1;
                                let hex_start = i;
                                while i < len && bytes[i] != b'}' {
                                    i += 1;
                                }
                                if i >= len {
                                    return Err(format!("line {start_line}: unclosed `\\u{{...}}` escape"));
                                }
                                let hex = &text[hex_start..i];
                                i += 1; // '}'
                                let cp = u32::from_str_radix(hex, 16).map_err(|_| {
                                    format!("line {start_line}: invalid unicode escape `\\u{{{hex}}}`")
                                })?;
                                let decoded = char::from_u32(cp).ok_or_else(|| {
                                    format!("line {start_line}: invalid unicode scalar `\\u{{{hex}}}`")
                                })?;
                                s.push(decoded);
                            }
                            other => {
                                return Err(format!(
                                    "line {start_line}: unknown string escape `\\{other}` (supported: `\\\"`, `\\\\`, `\\n`, `\\r`, `\\t`, `\\u{{...}}`)"
                                ));
                            }
                        }
                    } else {
                        s.push(ch);
                        i += ch.len_utf8();
                    }
                }
                if !closed {
                    return Err(format!("line {start_line}: string literal is never closed"));
                }
                out.push(Token { kind: TokKind::Str(s), span: Span { start, end: i, line: start_line } });
            }
            b'#' if i + 1 < len && bytes[i + 1] == b'"' => {
                return Err(format!(
                    "line {line}: custom string delimiters (`#\"...\"#`) are not supported in static `vs.mod` / `vs.sum`"
                ));
            }
            b'-' | b'0'..=b'9' => {
                let start = i;
                if bytes[i] == b'-' {
                    i += 1;
                    if i >= len || !bytes[i].is_ascii_digit() {
                        return Err(format!("line {line}: unexpected `-`"));
                    }
                }
                while i < len && (bytes[i].is_ascii_digit() || bytes[i] == b'_') {
                    i += 1;
                }
                let raw = &text[start..i];
                let clean: String = raw.chars().filter(|&c| c != '_').collect();
                let n: i64 = clean.parse().map_err(|_| format!("line {line}: invalid integer `{raw}`"))?;
                out.push(Token { kind: TokKind::Int(n), span: Span { start, end: i, line } });
            }
            c if c == b'_' || c.is_ascii_alphabetic() => {
                let start = i;
                while i < len && (bytes[i] == b'_' || bytes[i].is_ascii_alphanumeric()) {
                    i += 1;
                }
                let word = &text[start..i];
                let kind = match word {
                    "true" => TokKind::Bool(true),
                    "false" => TokKind::Bool(false),
                    _ => TokKind::Ident(word.to_string()),
                };
                out.push(Token { kind, span: Span { start, end: i, line } });
            }
            _ => {
                let ch = text[i..].chars().next().unwrap();
                return Err(format!("line {line}: unexpected character `{ch}`"));
            }
        }
    }
    Ok(out)
}

// --- Parser ---

struct Parser<'a> {
    tokens: Vec<Token>,
    pos: usize,
    #[allow(dead_code)]
    text: &'a str,
}

impl Parser<'_> {
    fn peek(&self) -> Option<&Token> {
        self.tokens.get(self.pos)
    }

    fn peek_non_nl(&self) -> Option<&Token> {
        let mut p = self.pos;
        while let Some(t) = self.tokens.get(p) {
            if t.kind != TokKind::Newline {
                return Some(t);
            }
            p += 1;
        }
        None
    }

    fn skip_seps(&mut self) {
        while let Some(t) = self.peek() {
            if matches!(t.kind, TokKind::Newline | TokKind::Semi) {
                self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn skip_newlines(&mut self) {
        while let Some(t) = self.peek() {
            if t.kind == TokKind::Newline {
                self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn next(&mut self) -> Option<Token> {
        let tok = self.tokens.get(self.pos)?.clone();
        self.pos += 1;
        Some(tok)
    }

    fn parse_entries(&mut self, inside_block: bool) -> Result<Vec<Entry>, String> {
        let mut entries = Vec::new();
        let mut seen_keys: HashMap<String, usize> = HashMap::new();

        loop {
            self.skip_seps();
            let Some(tok) = self.peek() else {
                break;
            };
            if tok.kind == TokKind::RBrace {
                if inside_block {
                    break;
                }
                return Err(format!("line {}: unexpected `}}`", tok.span.line));
            }

            let entry = self.parse_one_entry()?;
            if let Entry::Prop { key, key_line, .. } = &entry {
                if let Some(&prev_line) = seen_keys.get(key) {
                    return Err(format!(
                        "line {key_line}: duplicate key `{key}` (first defined on line {prev_line})"
                    ));
                }
                seen_keys.insert(key.clone(), *key_line);
            }
            entries.push(entry);

            // After an entry, require a separator (newline / `;`) or closing `}` / EOF.
            if let Some(after) = self.peek() {
                if !matches!(after.kind, TokKind::Newline | TokKind::Semi | TokKind::RBrace) {
                    return Err(format!(
                        "line {}: expected newline or `;` before `{}`",
                        after.span.line,
                        after.describe()
                    ));
                }
            }
        }

        Ok(entries)
    }

    fn parse_one_entry(&mut self) -> Result<Entry, String> {
        let first = self.peek().unwrap().clone();
        match &first.kind {
            TokKind::Ident(ident) => {
                if matches!(
                    ident.as_str(),
                    "amends" | "import" | "class" | "function" | "for" | "when" | "if" | "new" | "module" | "local" | "hidden"
                ) {
                    return Err(format!(
                        "line {}: `{ident}` is not supported in static `vs.mod` / `vs.sum` (quote it as `[\"{ident}\"]` if it is a key)",
                        first.span.line
                    ));
                }
                if PKL_KEYWORDS.contains(&ident.as_str()) {
                    return Err(format!(
                        "line {}: `{ident}` is a reserved Pkl keyword; quote it as `[\"{ident}\"]`",
                        first.span.line
                    ));
                }
                let ident_tok = self.next().unwrap();
                let key = match ident_tok.kind {
                    TokKind::Ident(s) => s,
                    _ => unreachable!(),
                };
                self.parse_prop_rhs(key, ident_tok.span)
            }
            TokKind::LBracket => {
                let open = self.next().unwrap();
                let key_tok = self.next().ok_or_else(|| {
                    format!("line {}: expected a quoted string key after `[`", open.span.line)
                })?;
                let key = match key_tok.kind {
                    TokKind::Str(s) => s,
                    _ => {
                        return Err(format!(
                            "line {}: expected a quoted string inside `[...]`, found `{}`",
                            key_tok.span.line,
                            key_tok.describe()
                        ));
                    }
                };
                let close = self.next().ok_or_else(|| {
                    format!("line {}: expected `]` after key `\"{}\"`", open.span.line, key)
                })?;
                if close.kind != TokKind::RBracket {
                    return Err(format!(
                        "line {}: expected `]`, found `{}`",
                        close.span.line,
                        close.describe()
                    ));
                }
                self.parse_prop_rhs(key, Span { start: open.span.start, end: close.span.end, line: open.span.line })
            }
            _ => {
                // Bare list element (e.g. `"AppKit"` inside `links { "AppKit"; "Metal" }`).
                let val = self.parse_value()?;
                let span = val.span();
                Ok(Entry::Elem { value: val, span })
            }
        }
    }

    fn parse_prop_rhs(&mut self, key: String, key_span: Span) -> Result<Entry, String> {
        let Some(next_tok) = self.peek() else {
            return Err(format!(
                "line {}: expected `=` or `{{` after `{key}`",
                key_span.line
            ));
        };
        match next_tok.kind {
            TokKind::Eq => {
                self.next();
                self.skip_newlines();
                let val = self.parse_value()?;
                let end = val.span().end;
                Ok(Entry::Prop {
                    key,
                    value: val,
                    span: Span { start: key_span.start, end, line: key_span.line },
                    key_line: key_span.line,
                })
            }
            TokKind::LBrace => {
                let block = self.parse_block()?;
                let end = block.span.end;
                Ok(Entry::Prop {
                    key,
                    value: Value::Block(block),
                    span: Span { start: key_span.start, end, line: key_span.line },
                    key_line: key_span.line,
                })
            }
            _ => {
                // If user wrote `ident\n{` allow brace only on same line as Pkl requires; otherwise give clear error.
                if let Some(t) = self.peek_non_nl()
                    && t.kind == TokKind::LBrace
                {
                    return Err(format!(
                        "line {}: put `{{` on the same line as `{key}`",
                        key_span.line
                    ));
                }
                Err(format!(
                    "line {}: expected `=` or `{{` after `{key}`, found `{}`",
                    next_tok.span.line,
                    next_tok.describe()
                ))
            }
        }
    }

    fn parse_value(&mut self) -> Result<Value, String> {
        let tok = self.next().ok_or_else(|| "unexpected end of file; expected a value".to_string())?;
        match tok.kind {
            TokKind::Str(s) => Ok(Value::Str(s, tok.span)),
            TokKind::Int(n) => Ok(Value::Int(n, tok.span)),
            TokKind::Bool(b) => Ok(Value::Bool(b, tok.span)),
            TokKind::LBrace => {
                self.pos -= 1;
                Ok(Value::Block(self.parse_block()?))
            }
            TokKind::Ident(id) => Err(format!(
                "line {}: unexpected identifier `{id}` (strings must be quoted: `\"{id}\"`)",
                tok.span.line
            )),
            _ => Err(format!("line {}: expected a value, found `{}`", tok.span.line, tok.describe())),
        }
    }

    fn parse_block(&mut self) -> Result<Block, String> {
        let open = self.next().unwrap();
        debug_assert_eq!(open.kind, TokKind::LBrace);
        let entries = self.parse_entries(true)?;
        let close = self.next().ok_or_else(|| {
            format!("line {}: unclosed `{{`", open.span.line)
        })?;
        if close.kind != TokKind::RBrace {
            return Err(format!(
                "line {}: expected `}}`, found `{}`",
                close.span.line,
                close.describe()
            ));
        }
        Ok(Block {
            entries,
            span: Span { start: open.span.start, end: close.span.end, line: open.span.line },
            open_end: open.span.end,
            close_start: close.span.start,
        })
    }
}

// --- Comment-preserving text patching ---

/// Replaces or inserts `key` inside an existing `block` (like `deps { ... }`),
/// preserving all surrounding comments, blank lines, and ordering.
pub fn patch_upsert_in_block(text: &str, block: &Block, key: &str, rendered_entry: &str, indent: &str) -> String {
    if let Some(Entry::Prop { span, .. }) = block.find_prop(key) {
        let mut out = String::with_capacity(text.len() + rendered_entry.len());
        out.push_str(&text[..span.start]);
        out.push_str(&indent_multiline(rendered_entry, indent, false));
        out.push_str(&text[span.end..]);
        return out;
    }

    // Insert before the closing `}` of the block.
    let close = block.close_start;
    let is_single_line = !text[block.open_end..close].contains('\n');
    let mut out = String::with_capacity(text.len() + rendered_entry.len() + 16);
    if is_single_line && block.entries.is_empty() {
        out.push_str(&text[..block.open_end]);
        out.push('\n');
        out.push_str(&indent_multiline(rendered_entry, indent, true));
        out.push('\n');
        let outer_indent = indent.strip_suffix("    ").unwrap_or("");
        out.push_str(outer_indent);
        out.push_str(&text[close..]);
    } else if is_single_line {
        // Expand single-line `{ a = "*" }` nicely or append on a new line.
        let inner = text[block.open_end..close].trim();
        out.push_str(&text[..block.open_end]);
        out.push('\n');
        out.push_str(indent);
        out.push_str(inner);
        out.push('\n');
        out.push_str(&indent_multiline(rendered_entry, indent, true));
        out.push('\n');
        let outer_indent = indent.strip_suffix("    ").unwrap_or("");
        out.push_str(outer_indent);
        out.push_str(&text[close..]);
    } else {
        // Multi-line block: insert right before the closing brace's line indentation.
        let line_start = text[..close].rfind('\n').map_or(close, |n| n + 1);
        out.push_str(&text[..line_start]);
        if !out.ends_with('\n') {
            out.push('\n');
        }
        out.push_str(&indent_multiline(rendered_entry, indent, true));
        out.push('\n');
        out.push_str(&text[line_start..]);
    }
    out
}

/// Removes `key` from `block`, deleting the whole line (and any trailing `;` on
/// a single-line block) while keeping comments and other entries untouched.
pub fn patch_remove_in_block(text: &str, block: &Block, key: &str) -> Option<String> {
    let Entry::Prop { span, .. } = block.find_prop(key)? else { return None };
    let mut start = span.start;
    let mut end = span.end;

    // Eat trailing horizontal spaces and optional `;`.
    let bytes = text.as_bytes();
    while end < bytes.len() && (bytes[end] == b' ' || bytes[end] == b'\t') {
        end += 1;
    }
    if end < bytes.len() && bytes[end] == b';' {
        end += 1;
        while end < bytes.len() && (bytes[end] == b' ' || bytes[end] == b'\t') {
            end += 1;
        }
        let mut out = String::with_capacity(text.len());
        out.push_str(&text[..start]);
        out.push_str(&text[end..]);
        return Some(out);
    }

    // If the entry owns its whole line(s), remove the indentation and trailing newline too.
    let line_start = text[..start].rfind('\n').map_or(0, |n| n + 1);
    let only_ws_before = text[line_start..start].bytes().all(|b| b == b' ' || b == b'\t');
    let nl_after = if end < bytes.len() && bytes[end] == b'\r' {
        if end + 1 < bytes.len() && bytes[end + 1] == b'\n' {
            Some(end + 2)
        } else {
            None
        }
    } else if end < bytes.len() && bytes[end] == b'\n' {
        Some(end + 1)
    } else {
        None
    };

    if only_ws_before {
        if let Some(after_nl) = nl_after {
            start = line_start;
            end = after_nl;
        }
    }

    let mut out = String::with_capacity(text.len());
    out.push_str(&text[..start]);
    out.push_str(&text[end..]);
    Some(out)
}

/// Appends a top-level block (such as `deps {\n    ...\n}`) to the end of `text`.
pub fn patch_append_top_block(text: &str, rendered_block: &str) -> String {
    let mut out = text.to_string();
    if !out.is_empty() && !out.ends_with('\n') {
        out.push('\n');
    }
    if !out.is_empty() && !out.ends_with("\n\n") {
        out.push('\n');
    }
    out.push_str(rendered_block);
    if !out.ends_with('\n') {
        out.push('\n');
    }
    out
}

fn indent_multiline(s: &str, indent: &str, indent_first: bool) -> String {
    let mut out = String::new();
    for (idx, line) in s.lines().enumerate() {
        if idx > 0 {
            out.push('\n');
        }
        if (idx > 0 || indent_first) && !line.is_empty() {
            out.push_str(indent);
        }
        out.push_str(line);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_real_pkl_subset() {
        let src = r#"
// Header comment
/* Nested /* block */ comment */
name = "json"
version = "1.0.0"

deps {
    serial = "*"
    indexmap { optional = true }
    ["@alice/regex"] = "v0.4.0"
    json { tag = "v1.0.0"; defaultFeatures = false }
}

defaultFeatures { "std" }
links { "AppKit"; "Metal" }
"#;
        let doc = parse(src).unwrap();
        let props = doc.props().unwrap();
        assert_eq!(props.len(), 5);
        assert_eq!(props[0].0, "name");
        assert_eq!(props[0].1.as_str(), Some("json"));
        let deps = props[2].1.as_block().unwrap();
        assert_eq!(deps.props("deps").unwrap().len(), 4);
        assert_eq!(props[4].1.as_block().unwrap().as_string_list("links").unwrap(), vec!["AppKit", "Metal"]);
    }

    #[test]
    fn rejects_duplicates_commas_and_keywords() {
        assert!(parse("a = \"1\"\n[\"a\"] = \"2\"\n").unwrap_err().contains("duplicate key `a`"));
        assert!(parse("deps { a = \"*\", b = \"*\" }").unwrap_err().contains("not `,`"));
        assert!(parse("module = \"hf\"").unwrap_err().contains("not supported"));
        assert!(parse("default = false").unwrap_err().contains("reserved Pkl keyword"));
    }

    #[test]
    fn quotes_keywords_and_non_idents() {
        assert_eq!(format_key("http"), "http");
        assert_eq!(format_key("defaultFeatures"), "defaultFeatures");
        assert_eq!(format_key("@alice/regex"), "[\"@alice/regex\"]");
        assert_eq!(format_key("my-pkg"), "[\"my-pkg\"]");
        assert_eq!(format_key("read"), "[\"read\"]");
        assert_eq!(format_key("default"), "[\"default\"]");
    }

    #[test]
    fn suggests_nearest_key() {
        let err = unknown_key_err(4, "depx", "`vs.mod`", &["name", "version", "deps", "devDeps"]);
        assert!(err.contains("did you mean `deps`?"), "{err}");
    }
}
