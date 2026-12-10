//! `vs.mod` manifest model, validation, discovery, and serialization.

use std::collections::BTreeMap;
use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};

use crate::toml::{self, Value};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Manifest {
    pub package: Option<PackageInfo>,
    pub workspace: Option<WorkspaceInfo>,
    pub dependencies: BTreeMap<String, DepSpec>,
    pub link_libs: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PackageInfo {
    pub name: String,
    pub version: String,
    pub vertex: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WorkspaceInfo {
    pub members: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DepSpec {
    Path {
        path: String,
    },
    Git {
        url: String,
        rev: Option<String>,
        tag: Option<String>,
        branch: Option<String>,
        dir: Option<String>,
    },
    Registry {
        version: String,
    },
}

#[derive(Clone, Debug)]
pub struct PackageTargets {
    pub bin: Option<PathBuf>,
    pub lib: Option<PathBuf>,
    /// One `.vs` file of the `tests/` folder, which is one package.
    pub tests: Option<PathBuf>,
}

/// Validates a module name: a bare name (`http`, `my-app`) or a scoped name
/// (`@acme/web`).
pub fn validate_package_name(name: &str) -> Result<(), String> {
    if name.is_empty() {
        return Err("module name cannot be empty".to_string());
    }
    if let Some(rest) = name.strip_prefix('@') {
        let mut parts = rest.split('/');
        let (Some(scope), Some(pkg), None) = (parts.next(), parts.next(), parts.next()) else {
            return Err(format!(
                "invalid scoped module name `{name}`: expected `@scope/name`"
            ));
        };
        if !valid_segment(scope) || !valid_segment(pkg) {
            return Err(format!(
                "invalid scoped module name `{name}`: scope and name must start with a letter and use lowercase letters, digits, `-` or `_`"
            ));
        }
        return Ok(());
    }
    if !valid_segment(name) {
        return Err(format!(
            "invalid module name `{name}`: must start with a lowercase letter and use lowercase letters, digits, `-` or `_` (or `@scope/name`)"
        ));
    }
    Ok(())
}

fn valid_segment(s: &str) -> bool {
    let mut bytes = s.bytes();
    let Some(first) = bytes.next() else { return false };
    first.is_ascii_lowercase()
        && bytes.all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_')
}

/// The short binary / metadata-file stem derived from a module name:
/// `"@acme/web"` -> `"web"`, `"hello"` -> `"hello"`.
pub fn binary_stem(name: &str) -> &str {
    name.rsplit('/').next().unwrap_or(name)
}

/// The valid Vertex identifier for a package declaration (`package <ident>`).
pub fn package_ident(name: &str) -> String {
    binary_stem(name).replace('-', "_")
}

impl Manifest {
    pub fn load(path: &Path) -> Result<Self, String> {
        let text = fs::read_to_string(path)
            .map_err(|e| format!("could not read `{}`: {e}", path.display()))?;
        Self::parse(&text).map_err(|e| format!("in `{}`: {e}", path.display()))
    }

    pub fn parse(text: &str) -> Result<Self, String> {
        let doc = toml::parse(text)?;

        // `[module]` describes the module; `[package]` is its older name and
        // still reads the same.
        if doc.contains_key("module") && doc.contains_key("package") {
            return Err("use `[module]`; `[package]` is its older name, so a manifest can't have both".to_string());
        }
        let package = if let Some((key, val)) = doc.get_key_value("module").or_else(|| doc.get_key_value("package")) {
            let tbl = val.as_table().ok_or_else(|| format!("`[{key}]` must be a table"))?;
            let name = tbl
                .get("name")
                .and_then(Value::as_str)
                .ok_or_else(|| format!("`[{key}]` is missing `name`"))?
                .to_string();
            validate_package_name(&name)?;
            let version = tbl
                .get("version")
                .and_then(Value::as_str)
                .unwrap_or("0.1.0")
                .to_string();
            let vertex = tbl
                .get("vertex")
                .and_then(Value::as_str)
                .map(str::to_string);
            Some(PackageInfo { name, version, vertex })
        } else {
            None
        };

        let workspace = if let Some(val) = doc.get("workspace") {
            let tbl = val.as_table().ok_or("`[workspace]` must be a table")?;
            let mut members = Vec::new();
            if let Some(m) = tbl.get("members") {
                let arr = m.as_array().ok_or("`workspace.members` must be an array")?;
                for item in arr {
                    let s = item.as_str().ok_or("`workspace.members` entries must be strings")?;
                    members.push(s.to_string());
                }
            }
            Some(WorkspaceInfo { members })
        } else {
            None
        };

        if package.is_none() && workspace.is_none() {
            return Err("manifest must contain a `[module]` or `[workspace]` table".to_string());
        }

        let mut dependencies = BTreeMap::new();
        if let Some(val) = doc.get("dependencies") {
            let tbl = val.as_table().ok_or("`[dependencies]` must be a table")?;
            for (name, spec_val) in tbl {
                validate_package_name(name)?;
                dependencies.insert(name.clone(), parse_dep_spec(name, spec_val)?);
            }
        }

        let mut link_libs = Vec::new();
        if let Some(val) = doc.get("link") {
            let tbl = val.as_table().ok_or("`[link]` must be a table")?;
            if let Some(libs_val) = tbl.get("libs") {
                let arr = libs_val.as_array().ok_or("`link.libs` must be an array")?;
                for item in arr {
                    let s = item.as_str().ok_or("`link.libs` entries must be strings")?;
                    link_libs.push(s.to_string());
                }
            }
        }

        Ok(Manifest { package, workspace, dependencies, link_libs })
    }

    pub fn render(&self) -> String {
        let mut out = String::new();
        if let Some(pkg) = &self.package {
            out.push_str("[module]\n");
            let _ = writeln!(out, "name = {}", toml::format_str(&pkg.name));
            let _ = writeln!(out, "version = {}", toml::format_str(&pkg.version));
            if let Some(v) = &pkg.vertex {
                let _ = writeln!(out, "vertex = {}", toml::format_str(v));
            }
        }
        if let Some(ws) = &self.workspace {
            if !out.is_empty() {
                out.push('\n');
            }
            out.push_str("[workspace]\n");
            let items: Vec<String> = ws.members.iter().map(|m| toml::format_str(m)).collect();
            let _ = writeln!(out, "members = [{}]", items.join(", "));
        }
        if !self.dependencies.is_empty() {
            if !out.is_empty() {
                out.push('\n');
            }
            out.push_str("[dependencies]\n");
            for (name, spec) in &self.dependencies {
                let k = toml::format_key(name);
                let _ = writeln!(out, "{k} = {}", render_dep_spec(spec));
            }
        }
        if !self.link_libs.is_empty() {
            if !out.is_empty() {
                out.push('\n');
            }
            out.push_str("[link]\n");
            let items: Vec<String> = self.link_libs.iter().map(|l| toml::format_str(l)).collect();
            let _ = writeln!(out, "libs = [{}]", items.join(", "));
        }
        out
    }

    pub fn save(&self, path: &Path) -> Result<(), String> {
        fs::write(path, self.render())
            .map_err(|e| format!("could not write `{}`: {e}", path.display()))
    }

    /// Walks up from `start` to find the nearest `vs.mod`.
    pub fn find_from(start: &Path) -> Result<(PathBuf, Self), String> {
        let mut cur = start.to_path_buf();
        loop {
            let candidate = cur.join("vs.mod");
            if candidate.is_file() {
                let m = Self::load(&candidate)?;
                return Ok((cur, m));
            }
            if !cur.pop() {
                return Err("could not find `vs.mod` in this directory or any parent directory".to_string());
            }
        }
    }
}

fn parse_dep_spec(name: &str, val: &Value) -> Result<DepSpec, String> {
    match val {
        Value::Str(version) => Ok(DepSpec::Registry { version: version.clone() }),
        Value::Table(tbl) => {
            if let Some(path) = tbl.get("path").and_then(Value::as_str) {
                if tbl.contains_key("git") {
                    return Err(format!("dependency `{name}` cannot set both `path` and `git`"));
                }
                return Ok(DepSpec::Path { path: path.to_string() });
            }
            if let Some(url) = tbl.get("git").and_then(Value::as_str) {
                let rev = tbl.get("rev").and_then(Value::as_str).map(str::to_string);
                let tag = tbl.get("tag").and_then(Value::as_str).map(str::to_string);
                let branch = tbl.get("branch").and_then(Value::as_str).map(str::to_string);
                let dir = tbl.get("dir").and_then(Value::as_str).map(str::to_string);
                let ref_count = usize::from(rev.is_some())
                    + usize::from(tag.is_some())
                    + usize::from(branch.is_some());
                if ref_count > 1 {
                    return Err(format!(
                        "dependency `{name}` can specify at most one of `rev`, `tag`, or `branch`"
                    ));
                }
                return Ok(DepSpec::Git {
                    url: url.to_string(),
                    rev,
                    tag,
                    branch,
                    dir,
                });
            }
            if let Some(version) = tbl.get("version").and_then(Value::as_str) {
                return Ok(DepSpec::Registry { version: version.to_string() });
            }
            Err(format!("dependency `{name}` must specify `path`, `git`, or `version`"))
        }
        _ => Err(format!("dependency `{name}` must be a version string or table")),
    }
}

fn render_dep_spec(spec: &DepSpec) -> String {
    match spec {
        DepSpec::Registry { version } => toml::format_str(version),
        DepSpec::Path { path } => format!("{{ path = {} }}", toml::format_str(path)),
        DepSpec::Git { url, rev, tag, branch, dir } => {
            let mut parts = vec![format!("git = {}", toml::format_str(url))];
            if let Some(r) = rev {
                parts.push(format!("rev = {}", toml::format_str(r)));
            }
            if let Some(t) = tag {
                parts.push(format!("tag = {}", toml::format_str(t)));
            }
            if let Some(b) = branch {
                parts.push(format!("branch = {}", toml::format_str(b)));
            }
            if let Some(d) = dir {
                parts.push(format!("dir = {}", toml::format_str(d)));
            }
            format!("{{ {} }}", parts.join(", "))
        }
    }
}

/// Discovers the package's root file, whether it is a program or a library,
/// and its integration tests (`tests/`, one package like any folder).
///
/// A folder is one package (exception 1), so no file name is special: the
/// package's files are the `.vs` files in `src/` (or, without one, next to
/// `vs.mod`), and the root handed to `vsc` is any one of them, since `vsc`
/// reads the whole folder. Their `package` line decides what it builds, as in
/// Go: `package main` is a program, any other name a library.
pub fn discover_targets(dir: &Path) -> PackageTargets {
    let (mut bin, mut lib) = (None, None);
    if let Some(root) = package_root(dir) {
        let folder = root.parent().unwrap_or(dir);
        if is_program(folder) {
            bin = Some(root);
        } else {
            lib = Some(root);
        }
    }
    let tests = vs_files(&dir.join("tests")).into_iter().next();
    PackageTargets { bin, lib, tests }
}

/// Locates the root `.vs` file for a library dependency directory.
pub fn find_lib_root(dir: &Path) -> Result<PathBuf, String> {
    let root = package_root(dir).ok_or_else(|| {
        format!("dependency directory `{}` has no `.vs` files in `src/` or next to `vs.mod`", dir.display())
    })?;
    if is_program(root.parent().unwrap_or(dir)) {
        return Err(format!(
            "dependency directory `{}` is a program (`package main`), not a library",
            dir.display()
        ));
    }
    Ok(root)
}

/// One `.vs` file of the package in `dir`: from `src/` if it has any, else
/// from `dir` itself; `main.vs` if there is one, else the first by name.
pub fn package_root(dir: &Path) -> Option<PathBuf> {
    let src = dir.join("src");
    let files = match vs_files(&src) {
        files if !files.is_empty() => files,
        _ => vs_files(dir),
    };
    files.iter().find(|p| p.file_name().is_some_and(|n| n == "main.vs")).or(files.first()).cloned()
}

/// Whether the package in `folder` is a program: its files say
/// `package main`. With no `package` line in any file, a `main.vs` decides.
fn is_program(folder: &Path) -> bool {
    match folder_package(folder) {
        Some(name) => name == "main",
        None => vs_files(folder).iter().any(|p| p.file_name().is_some_and(|n| n == "main.vs")),
    }
}

/// The package name the `.vs` files in `folder` declare, if any does.
pub fn folder_package(folder: &Path) -> Option<String> {
    vs_files(folder).iter().find_map(|p| fs::read_to_string(p).ok().as_deref().and_then(declared_package))
}

/// The `.vs` files directly in `dir`, sorted by name.
fn vs_files(dir: &Path) -> Vec<PathBuf> {
    let mut files: Vec<PathBuf> = fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .filter(|p| p.is_file() && p.extension().is_some_and(|e| e == "vs"))
        .collect();
    files.sort();
    files
}

/// The name on a file's `package` line, which comes before any import or
/// item, after comments, doc comments and attributes.
pub fn declared_package(src: &str) -> Option<String> {
    let mut depth = 0usize; // `/* */` comments nest
    for line in src.lines() {
        let mut rest = line.trim_start();
        loop {
            if depth > 0 {
                match (rest.find("/*"), rest.find("*/")) {
                    (Some(o), c) if c.is_none_or(|c| o < c) => {
                        depth += 1;
                        rest = &rest[o + 2..];
                    }
                    (_, Some(c)) => {
                        depth -= 1;
                        rest = rest[c + 2..].trim_start();
                    }
                    _ => {
                        rest = "";
                        break;
                    }
                }
            } else if let Some(after) = rest.strip_prefix("/*") {
                depth = 1;
                rest = after;
            } else {
                break;
            }
        }
        if rest.is_empty() || rest.starts_with("//") || rest.starts_with('@') {
            continue;
        }
        let after = rest.strip_prefix("package")?;
        if !after.starts_with(char::is_whitespace) {
            return None;
        }
        let name = after.trim_start();
        let end = name.find(|c: char| !(c.is_alphanumeric() || c == '_')).unwrap_or(name.len());
        return (end > 0).then(|| name[..end].to_string());
    }
    None
}

#[cfg(test)]
mod tests {
    use super::declared_package;

    #[test]
    fn package_line_after_comments_and_attributes() {
        assert_eq!(declared_package("package main\n").as_deref(), Some("main"));
        assert_eq!(declared_package("/// Docs.\n/// More.\n@cfg(unix)\npackage http\n").as_deref(), Some("http"));
        assert_eq!(declared_package("// note\n\n/* a /* nested\n */ still\n*/ package crypto_tests\n").as_deref(), Some("crypto_tests"));
        assert_eq!(declared_package("/** Block\n docs. */\npackage geo\n").as_deref(), Some("geo"));
    }

    #[test]
    fn no_package_line() {
        assert_eq!(declared_package("func main() {}\n"), None);
        assert_eq!(declared_package("packagemain\n"), None);
        assert_eq!(declared_package("// package main\nimport \"io\"\n"), None);
        assert_eq!(declared_package(""), None);
    }
}
