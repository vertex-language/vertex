//! `@cfg(...)` predicates in `vs.mod`, as in source: `target_os = "macos"`,
//! `unix`, `any(...)`, `all(...)`, `not(...)`.
//!
//! Only the target's own settings may be tested, so what a module fetches
//! and links depends on the platform alone, never on a build profile. They
//! are evaluated against `vsc --print cfg`, the same set source `@cfg` sees.

use std::fmt;
use std::process::Command;
use std::sync::OnceLock;

/// Keys a `vs.mod` predicate may test.
const KEYS: &[&str] = &[
    "target_os",
    "target_family",
    "target_arch",
    "target_env",
    "target_vendor",
    "target_pointer_width",
    "target_endian",
];

/// Names a `vs.mod` predicate may test bare.
const NAMES: &[&str] = &["unix", "windows"];

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Cfg {
    /// `unix`, `windows`.
    Name(String),
    /// `target_os = "macos"`.
    KeyValue(String, String),
    All(Vec<Cfg>),
    Any(Vec<Cfg>),
    Not(Box<Cfg>),
}

impl Cfg {
    /// Parses the text between `@cfg(` and its `)`.
    pub fn parse(text: &str) -> Result<Cfg, String> {
        let mut p = Parser { s: text.as_bytes(), at: 0 };
        let cfg = p.predicate()?;
        p.space();
        if p.at != p.s.len() {
            return Err(format!("unexpected `{}` in `@cfg({text})`", &text[p.at..]));
        }
        Ok(cfg)
    }

    pub fn eval(&self, target: &TargetCfg) -> bool {
        match self {
            Cfg::Name(n) => target.has(n, None),
            Cfg::KeyValue(k, v) => target.has(k, Some(v)),
            Cfg::All(cs) => cs.iter().all(|c| c.eval(target)),
            Cfg::Any(cs) => cs.iter().any(|c| c.eval(target)),
            Cfg::Not(c) => !c.eval(target),
        }
    }

    /// `a` and `b` both: `all(a, b)`, flattened.
    pub fn and(a: Cfg, b: Cfg) -> Cfg {
        let mut parts = Vec::new();
        for c in [a, b] {
            match c {
                Cfg::All(cs) => parts.extend(cs),
                c => parts.push(c),
            }
        }
        Cfg::All(parts)
    }
}

impl fmt::Display for Cfg {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let list = |f: &mut fmt::Formatter<'_>, head: &str, cs: &[Cfg]| -> fmt::Result {
            write!(f, "{head}(")?;
            for (i, c) in cs.iter().enumerate() {
                if i > 0 {
                    write!(f, ", ")?;
                }
                write!(f, "{c}")?;
            }
            write!(f, ")")
        };
        match self {
            Cfg::Name(n) => write!(f, "{n}"),
            Cfg::KeyValue(k, v) => write!(f, "{k} = \"{v}\""),
            Cfg::All(cs) => list(f, "all", cs),
            Cfg::Any(cs) => list(f, "any", cs),
            Cfg::Not(c) => write!(f, "not({c})"),
        }
    }
}

struct Parser<'a> {
    s: &'a [u8],
    at: usize,
}

impl Parser<'_> {
    fn space(&mut self) {
        while self.at < self.s.len() && self.s[self.at].is_ascii_whitespace() {
            self.at += 1;
        }
    }

    fn eat(&mut self, c: u8) -> bool {
        self.space();
        if self.s.get(self.at) == Some(&c) {
            self.at += 1;
            true
        } else {
            false
        }
    }

    fn ident(&mut self) -> Result<String, String> {
        self.space();
        let start = self.at;
        while self.at < self.s.len() && (self.s[self.at].is_ascii_alphanumeric() || self.s[self.at] == b'_') {
            self.at += 1;
        }
        if start == self.at {
            return Err("`@cfg` expects a name such as `target_os` or `unix`".to_string());
        }
        Ok(String::from_utf8_lossy(&self.s[start..self.at]).into_owned())
    }

    fn string(&mut self) -> Result<String, String> {
        if !self.eat(b'"') {
            return Err("`@cfg` expects a quoted value after `=`".to_string());
        }
        let start = self.at;
        while self.at < self.s.len() && self.s[self.at] != b'"' {
            self.at += 1;
        }
        if self.at == self.s.len() {
            return Err("a quoted `@cfg` value is never closed".to_string());
        }
        let v = String::from_utf8_lossy(&self.s[start..self.at]).into_owned();
        self.at += 1;
        Ok(v)
    }

    fn predicate(&mut self) -> Result<Cfg, String> {
        let name = self.ident()?;
        if matches!(name.as_str(), "all" | "any" | "not") && self.eat(b'(') {
            let mut parts = Vec::new();
            if !self.eat(b')') {
                loop {
                    parts.push(self.predicate()?);
                    if self.eat(b')') {
                        break;
                    }
                    if !self.eat(b',') {
                        return Err(format!("expected `,` or `)` in `{name}(...)`"));
                    }
                    // A trailing comma.
                    if self.eat(b')') {
                        break;
                    }
                }
            }
            return match name.as_str() {
                "all" => Ok(Cfg::All(parts)),
                "any" => Ok(Cfg::Any(parts)),
                _ => match <[Cfg; 1]>::try_from(parts) {
                    Ok([one]) => Ok(Cfg::Not(Box::new(one))),
                    Err(_) => Err("`not(...)` takes exactly one predicate".to_string()),
                },
            };
        }
        if self.eat(b'=') {
            if !KEYS.contains(&name.as_str()) {
                return Err(format!(
                    "`@cfg` in `vs.mod` can test the target only: `{name}` isn't one of {}",
                    KEYS.join(", ")
                ));
            }
            return Ok(Cfg::KeyValue(name, self.string()?));
        }
        if !NAMES.contains(&name.as_str()) {
            return Err(format!(
                "`@cfg` in `vs.mod` can test the target only: write `{}` or a key such as `target_os = \"...\"`",
                NAMES.join("` or `")
            ));
        }
        Ok(Cfg::Name(name))
    }
}

/// The target's cfg settings, as `vsc --print cfg` lists them.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct TargetCfg {
    entries: Vec<(String, Option<String>)>,
}

impl TargetCfg {
    /// Reads `vsc --print cfg` output: `key="value"` or `name` per line.
    pub fn parse(text: &str) -> TargetCfg {
        let mut entries = Vec::new();
        for line in text.lines().map(str::trim).filter(|l| !l.is_empty()) {
            match line.split_once('=') {
                Some((k, v)) => entries.push((k.trim().to_string(), Some(v.trim().trim_matches('"').to_string()))),
                None => entries.push((line.to_string(), None)),
            }
        }
        TargetCfg { entries }
    }

    /// The host target's settings, asked of `vsc` once per run.
    pub fn host() -> Result<&'static TargetCfg, String> {
        static HOST: OnceLock<Result<TargetCfg, String>> = OnceLock::new();
        HOST.get_or_init(|| {
            let vsc = crate::build::find_vsc();
            let out = Command::new(&vsc)
                .args(["--print", "cfg"])
                .output()
                .map_err(|e| format!("could not run `{}` to read the target's cfg: {e}", vsc.display()))?;
            if !out.status.success() {
                return Err(format!(
                    "`{} --print cfg` failed: {}",
                    vsc.display(),
                    String::from_utf8_lossy(&out.stderr).trim()
                ));
            }
            Ok(TargetCfg::parse(&String::from_utf8_lossy(&out.stdout)))
        })
        .as_ref()
        .map_err(Clone::clone)
    }

    fn has(&self, key: &str, value: Option<&str>) -> bool {
        self.entries.iter().any(|(k, v)| k == key && v.as_deref() == value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mac() -> TargetCfg {
        TargetCfg::parse("debug_assertions\ntarget_arch=\"aarch64\"\ntarget_family=\"unix\"\ntarget_os=\"macos\"\nunix\n")
    }

    fn win() -> TargetCfg {
        TargetCfg::parse("target_arch=\"x86_64\"\ntarget_family=\"windows\"\ntarget_os=\"windows\"\nwindows\n")
    }

    #[test]
    fn parses_and_evaluates() {
        let c = Cfg::parse("target_os = \"macos\"").unwrap();
        assert!(c.eval(&mac()) && !c.eval(&win()));
        let c = Cfg::parse("any(target_os = \"macos\", target_os = \"ios\",)").unwrap();
        assert!(c.eval(&mac()));
        assert_eq!(c.to_string(), "any(target_os = \"macos\", target_os = \"ios\")");
        let c = Cfg::parse(" not( unix ) ").unwrap();
        assert!(c.eval(&win()) && !c.eval(&mac()));
        let c = Cfg::parse("all(windows, target_arch = \"x86_64\")").unwrap();
        assert!(c.eval(&win()));
        assert!(Cfg::parse("all()").unwrap().eval(&win()));
        assert!(!Cfg::parse("any()").unwrap().eval(&win()));
    }

    #[test]
    fn only_target_settings() {
        assert!(Cfg::parse("debug_assertions").unwrap_err().contains("target only"));
        assert!(Cfg::parse("feature = \"x\"").unwrap_err().contains("target only"));
        assert!(Cfg::parse("not(unix, windows)").is_err());
        assert!(Cfg::parse("target_os = macos").is_err());
        assert!(Cfg::parse("unix windows").is_err());
    }
}
