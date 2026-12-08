//! Small, strict TOML parser and emitter for `vs.mod` and `vs.sum`.
//!
//! Supports comments, `[table]` headers, `[[array_of_tables]]`, bare and
//! quoted keys, basic/literal strings, integers, booleans, arrays, and
//! inline tables (`{ k = v, ... }`).

use std::collections::BTreeMap;

#[derive(Clone, Debug, PartialEq)]
pub enum Value {
    Str(String),
    Int(i64),
    Bool(bool),
    Array(Vec<Value>),
    Table(Table),
}

pub type Table = BTreeMap<String, Value>;

impl Value {
    pub fn as_str(&self) -> Option<&str> {
        match self {
            Value::Str(s) => Some(s),
            _ => None,
        }
    }

    pub fn as_int(&self) -> Option<i64> {
        match self {
            Value::Int(i) => Some(*i),
            _ => None,
        }
    }

    pub fn as_array(&self) -> Option<&[Value]> {
        match self {
            Value::Array(a) => Some(a),
            _ => None,
        }
    }

    pub fn as_table(&self) -> Option<&Table> {
        match self {
            Value::Table(t) => Some(t),
            _ => None,
        }
    }
}

pub fn parse(input: &str) -> Result<Table, String> {
    let mut parser = Parser::new(input);
    parser.parse_document()
}

/// Formats a TOML key, quoting it only if it contains non-bare characters.
pub fn format_key(key: &str) -> String {
    if !key.is_empty() && key.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-') {
        key.to_string()
    } else {
        format_str(key)
    }
}

/// Formats a TOML double-quoted string with proper escapes.
pub fn format_str(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

struct Parser<'a> {
    bytes: &'a [u8],
    pos: usize,
    line: usize,
}

impl<'a> Parser<'a> {
    fn new(input: &'a str) -> Self {
        Self { bytes: input.as_bytes(), pos: 0, line: 1 }
    }

    fn err(&self, msg: impl Into<String>) -> String {
        format!("line {}: {}", self.line, msg.into())
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn next(&mut self) -> Option<u8> {
        let b = self.bytes.get(self.pos).copied()?;
        self.pos += 1;
        if b == b'\n' {
            self.line += 1;
        }
        Some(b)
    }

    fn skip_ws(&mut self) {
        while let Some(b) = self.peek() {
            if b == b' ' || b == b'\t' {
                self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn skip_ws_and_comments(&mut self) {
        loop {
            while let Some(b) = self.peek() {
                match b {
                    b' ' | b'\t' | b'\r' | b'\n' => {
                        self.next();
                    }
                    _ => break,
                }
            }
            if self.peek() == Some(b'#') {
                while let Some(b) = self.next() {
                    if b == b'\n' {
                        break;
                    }
                }
            } else {
                break;
            }
        }
    }

    fn expect_eol_or_eof(&mut self) -> Result<(), String> {
        self.skip_ws();
        match self.peek() {
            None => Ok(()),
            Some(b'\n') => {
                self.next();
                Ok(())
            }
            Some(b'\r') => {
                self.next();
                if self.peek() == Some(b'\n') {
                    self.next();
                }
                Ok(())
            }
            Some(b'#') => {
                while let Some(b) = self.next() {
                    if b == b'\n' {
                        break;
                    }
                }
                Ok(())
            }
            Some(c) => Err(self.err(format!("unexpected character `{}`", c as char))),
        }
    }

    fn parse_document(&mut self) -> Result<Table, String> {
        let mut root = Table::new();
        let mut current: Option<Section> = None;

        loop {
            self.skip_ws_and_comments();
            let Some(b) = self.peek() else { break };
            if b == b'[' {
                self.next();
                let is_array = self.peek() == Some(b'[');
                if is_array {
                    self.next();
                }
                self.skip_ws();
                let name = self.parse_key()?;
                self.skip_ws();
                if self.next() != Some(b']') {
                    return Err(self.err("expected `]`"));
                }
                if is_array && self.next() != Some(b']') {
                    return Err(self.err("expected `]]`"));
                }
                self.expect_eol_or_eof()?;

                if is_array {
                    let entry = root.entry(name.clone()).or_insert_with(|| Value::Array(Vec::new()));
                    let Value::Array(arr) = entry else {
                        return Err(self.err(format!("`{name}` is already defined as a non-array")));
                    };
                    arr.push(Value::Table(Table::new()));
                    current = Some(Section::ArrayElem(name, arr.len() - 1));
                } else {
                    let entry = root.entry(name.clone()).or_insert_with(|| Value::Table(Table::new()));
                    if !matches!(entry, Value::Table(_)) {
                        return Err(self.err(format!("`{name}` is already defined as a non-table")));
                    }
                    current = Some(Section::Table(name));
                }
            } else {
                let key = self.parse_key()?;
                self.skip_ws();
                if self.next() != Some(b'=') {
                    return Err(self.err("expected `=`"));
                }
                self.skip_ws();
                let val = self.parse_value()?;
                self.expect_eol_or_eof()?;

                let target = match &current {
                    None => &mut root,
                    Some(Section::Table(name)) => match root.get_mut(name) {
                        Some(Value::Table(t)) => t,
                        _ => unreachable!(),
                    },
                    Some(Section::ArrayElem(name, idx)) => match root.get_mut(name) {
                        Some(Value::Array(arr)) => match arr.get_mut(*idx) {
                            Some(Value::Table(t)) => t,
                            _ => unreachable!(),
                        },
                        _ => unreachable!(),
                    },
                };
                if target.contains_key(&key) {
                    return Err(self.err(format!("duplicate key `{key}`")));
                }
                target.insert(key, val);
            }
        }
        Ok(root)
    }

    fn parse_key(&mut self) -> Result<String, String> {
        match self.peek() {
            Some(b'"') => self.parse_basic_string(),
            Some(b'\'') => self.parse_literal_string(),
            Some(_) => {
                let start = self.pos;
                while let Some(b) = self.peek() {
                    if b.is_ascii_alphanumeric() || b == b'_' || b == b'-' {
                        self.pos += 1;
                    } else {
                        break;
                    }
                }
                if self.pos == start {
                    return Err(self.err("expected key"));
                }
                Ok(String::from_utf8_lossy(&self.bytes[start..self.pos]).into_owned())
            }
            None => Err(self.err("unexpected end of file while expecting key")),
        }
    }

    fn parse_value(&mut self) -> Result<Value, String> {
        match self.peek() {
            Some(b'"') => Ok(Value::Str(self.parse_basic_string()?)),
            Some(b'\'') => Ok(Value::Str(self.parse_literal_string()?)),
            Some(b'[') => self.parse_array(),
            Some(b'{') => self.parse_inline_table(),
            Some(b't') if self.bytes[self.pos..].starts_with(b"true") => {
                self.pos += 4;
                Ok(Value::Bool(true))
            }
            Some(b'f') if self.bytes[self.pos..].starts_with(b"false") => {
                self.pos += 5;
                Ok(Value::Bool(false))
            }
            Some(b) if b.is_ascii_digit() || b == b'-' || b == b'+' => self.parse_int(),
            Some(c) => Err(self.err(format!("unexpected character `{}` in value", c as char))),
            None => Err(self.err("unexpected end of file in value")),
        }
    }

    fn parse_basic_string(&mut self) -> Result<String, String> {
        if self.next() != Some(b'"') {
            return Err(self.err("expected `\"`"));
        }
        let mut out = Vec::new();
        while let Some(b) = self.next() {
            match b {
                b'"' => {
                    return String::from_utf8(out)
                        .map_err(|_| self.err("string literal is not valid UTF-8"));
                }
                b'\\' => {
                    let esc = self.next().ok_or_else(|| self.err("unterminated escape"))?;
                    match esc {
                        b'"' => out.push(b'"'),
                        b'\\' => out.push(b'\\'),
                        b'n' => out.push(b'\n'),
                        b'r' => out.push(b'\r'),
                        b't' => out.push(b'\t'),
                        other => return Err(self.err(format!("unsupported escape `\\{}`", other as char))),
                    }
                }
                b'\n' => return Err(self.err("unterminated string literal")),
                other => out.push(other),
            }
        }
        Err(self.err("unterminated string literal"))
    }

    fn parse_literal_string(&mut self) -> Result<String, String> {
        if self.next() != Some(b'\'') {
            return Err(self.err("expected `'`"));
        }
        let start = self.pos;
        while let Some(b) = self.next() {
            if b == b'\'' {
                return Ok(String::from_utf8_lossy(&self.bytes[start..self.pos - 1]).into_owned());
            }
            if b == b'\n' {
                return Err(self.err("unterminated literal string"));
            }
        }
        Err(self.err("unterminated literal string"))
    }

    fn parse_int(&mut self) -> Result<Value, String> {
        let start = self.pos;
        if matches!(self.peek(), Some(b'-' | b'+')) {
            self.pos += 1;
        }
        while let Some(b) = self.peek() {
            if b.is_ascii_digit() || b == b'_' {
                self.pos += 1;
            } else {
                break;
            }
        }
        let raw = String::from_utf8_lossy(&self.bytes[start..self.pos]).replace('_', "");
        let v: i64 = raw.parse().map_err(|_| self.err(format!("invalid integer `{raw}`")))?;
        Ok(Value::Int(v))
    }

    fn parse_array(&mut self) -> Result<Value, String> {
        self.next(); // '['
        let mut items = Vec::new();
        loop {
            self.skip_ws_and_comments();
            if self.peek() == Some(b']') {
                self.next();
                return Ok(Value::Array(items));
            }
            items.push(self.parse_value()?);
            self.skip_ws_and_comments();
            match self.peek() {
                Some(b',') => {
                    self.next();
                }
                Some(b']') => {
                    self.next();
                    return Ok(Value::Array(items));
                }
                _ => return Err(self.err("expected `,` or `]` in array")),
            }
        }
    }

    fn parse_inline_table(&mut self) -> Result<Value, String> {
        self.next(); // '{'
        let mut tbl = Table::new();
        loop {
            self.skip_ws();
            if self.peek() == Some(b'}') {
                self.next();
                return Ok(Value::Table(tbl));
            }
            let k = self.parse_key()?;
            self.skip_ws();
            if self.next() != Some(b'=') {
                return Err(self.err("expected `=` in inline table"));
            }
            self.skip_ws();
            let v = self.parse_value()?;
            if tbl.contains_key(&k) {
                return Err(self.err(format!("duplicate key `{k}` in inline table")));
            }
            tbl.insert(k, v);
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.next();
                }
                Some(b'}') => {
                    self.next();
                    return Ok(Value::Table(tbl));
                }
                _ => return Err(self.err("expected `,` or `}` in inline table")),
            }
        }
    }
}

enum Section {
    Table(String),
    ArrayElem(String, usize),
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_manifest_and_lockfile() {
        let doc = parse(
            r#"
# vs.mod
[package]
name    = "@acme/web"
version = "0.4.0"
vertex  = "0.1"

[dependencies]
http        = "0.3"
"@acme/log" = { path = "../log" }
"@acme/tls" = { git = "https://github.com/acme/tls", rev = "a1b2c3" }

[link]
libs = ["ssl", "crypto"]
"#,
        )
        .unwrap();
        let pkg = doc["package"].as_table().unwrap();
        assert_eq!(pkg["name"].as_str(), Some("@acme/web"));
        assert_eq!(pkg["version"].as_str(), Some("0.4.0"));
        let deps = doc["dependencies"].as_table().unwrap();
        assert_eq!(deps["http"].as_str(), Some("0.3"));
        assert_eq!(deps["@acme/log"].as_table().unwrap()["path"].as_str(), Some("../log"));
        assert_eq!(deps["@acme/tls"].as_table().unwrap()["rev"].as_str(), Some("a1b2c3"));

        let sum = parse(
            r#"
version = 1

[[package]]
name = "a"
checksum = "sha256:123"

[[package]]
name = "b"
checksum = "sha256:456"
"#,
        )
        .unwrap();
        assert_eq!(sum["version"].as_int(), Some(1));
        assert_eq!(sum["package"].as_array().unwrap().len(), 2);
    }
}
