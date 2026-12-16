//! `vs.mod` manifest model, validation, and finding a module's library,
//! programs and tests. The file format itself is in `modfile.rs`.

use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

use crate::cfg::Cfg;
use crate::modfile;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Manifest {
    pub module: Option<ModuleInfo>,
    pub workspace: Option<WorkspaceInfo>,
    pub dependencies: BTreeMap<String, DepSpec>,
    /// The condition of each dependency required only on some targets: its
    /// own `@cfg`s and its block's, all of which must hold.
    pub cfgs: BTreeMap<String, Cfg>,
    pub links: Vec<Link>,
    /// How each dependency is taken, when not plainly: `optional`, its
    /// `features`, `nodefault` (Cargo's `optional`, `features` and
    /// `default-features = false`).
    pub options: BTreeMap<String, DepOptions>,
    /// The module's features (Cargo's `[features]`).
    pub features: BTreeMap<String, Feature>,
    /// The text this was read from, so `save` changes only the `require`
    /// lines and keeps the rest. `None` for a manifest made in memory.
    pub origin: Option<Origin>,
}

/// A native library to link, on every target or only where `cfg` holds.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Link {
    pub name: String,
    pub cfg: Option<Cfg>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Origin {
    text: String,
    layout: modfile::Layout,
    dependencies: BTreeMap<String, DepSpec>,
    cfgs: BTreeMap<String, Cfg>,
    options: BTreeMap<String, DepOptions>,
}

/// `require NAME … optional features a,b nodefault`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DepOptions {
    /// Built only when a feature enables it.
    pub optional: bool,
    /// Its features to turn on.
    pub features: Vec<String>,
    /// Without its default features.
    pub no_default: bool,
}

impl DepOptions {
    pub fn is_plain(&self) -> bool {
        *self == DepOptions::default()
    }
}

/// `feature NAME [default] [= ITEM …]`. Each item is another feature of the
/// module, an optional dependency to build, `dep/feature` (turning that on
/// and building it) or `dep?/feature` (only if something else builds it).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Feature {
    pub default: bool,
    pub enables: Vec<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ModuleInfo {
    pub name: String,
    pub version: String,
    pub vertex: Option<String>,
    /// `type macro`: its library is procedural macros, which the compiler
    /// runs on the modules that require it (Cargo's `proc-macro = true`).
    pub is_macro: bool,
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

/// What a module builds: a library, programs, or both, and its tests.
#[derive(Clone, Debug, Default)]
pub struct Targets {
    /// One `.vs` file of the root package, when it's a library.
    pub lib: Option<PathBuf>,
    /// The root package when it's `package main` (named after the module),
    /// then every folder under the module whose files say `package main`
    /// (named after its folder).
    pub programs: Vec<Program>,
    /// One `.vs` file of the `tests/` folder, which is one package.
    pub tests: Option<PathBuf>,
    /// The root package is in `src/`, the older layout.
    pub in_src: bool,
}

#[derive(Clone, Debug)]
pub struct Program {
    pub name: String,
    pub dir: PathBuf,
    /// One `.vs` file of the program's folder.
    pub root: PathBuf,
    /// The module's root package, rather than a folder under it.
    pub top: bool,
}

/// Validates a module name: a bare name (`http`, `my-app`) or a scoped name
/// (`@acme/web`).
pub fn validate_module_name(name: &str) -> Result<(), String> {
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
        let (mut m, layout) = modfile::parse(text)?;
        m.origin = Some(Origin {
            text: text.to_string(),
            layout,
            dependencies: m.dependencies.clone(),
            cfgs: m.cfgs.clone(),
            options: m.options.clone(),
        });
        Ok(m)
    }

    /// The text `save` writes: the file it was read from with only the
    /// changed `require` lines touched, or a new file.
    pub fn render(&self) -> String {
        match &self.origin {
            Some(o) => modfile::patch(
                &o.text,
                &o.layout,
                modfile::Requires { deps: &o.dependencies, cfgs: &o.cfgs, options: &o.options },
                modfile::Requires { deps: &self.dependencies, cfgs: &self.cfgs, options: &self.options },
            ),
            None => modfile::render(self),
        }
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

/// Finds what the module in `dir` builds.
///
/// The root package is the folder holding `vs.mod`; with no `.vs` files there,
/// it's `src/`, the older layout. Its `package` line decides what it is, as
/// in Go: `package main` is a program, any other name the library. Below it,
/// every folder whose files say `package main` is a program of its own, with
/// the folders under it. Folders with their own `vs.mod` are other modules,
/// and `target/`, hidden folders and the top-level `tests/` are skipped.
pub fn discover_targets(dir: &Path, module_name: &str) -> Targets {
    let mut t = Targets { tests: vs_files(&dir.join("tests")).into_iter().next(), ..Targets::default() };
    let mut root_folder = dir.to_path_buf();
    if let Some(root) = package_root(dir) {
        root_folder = root.parent().unwrap_or(dir).to_path_buf();
        t.in_src = root_folder != dir;
        if is_program(&root_folder) {
            t.programs.push(Program { name: binary_stem(module_name).to_string(), dir: root_folder.clone(), root, top: true });
        } else {
            t.lib = Some(root);
        }
    }
    find_programs(dir, &root_folder, true, &mut t.programs);
    t
}

fn find_programs(dir: &Path, root_folder: &Path, top: bool, out: &mut Vec<Program>) {
    let mut subdirs: Vec<PathBuf> = fs::read_dir(dir).into_iter().flatten().flatten().map(|e| e.path()).filter(|p| p.is_dir()).collect();
    subdirs.sort();
    for sub in subdirs {
        let name = sub.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        if name.starts_with('.') || name == "target" || (top && name == "tests") || sub.join("vs.mod").is_file() {
            continue;
        }
        if sub != root_folder
            && is_program(&sub)
            && let Some(root) = folder_root(&sub)
        {
            out.push(Program { name, dir: sub, root, top: false });
        } else {
            find_programs(&sub, root_folder, false, out);
        }
    }
}

/// Locates the root `.vs` file for a library dependency directory.
pub fn find_lib_root(dir: &Path) -> Result<PathBuf, String> {
    let root = package_root(dir).ok_or_else(|| {
        format!("dependency directory `{}` has no `.vs` files next to its `vs.mod`", dir.display())
    })?;
    if is_program(root.parent().unwrap_or(dir)) {
        return Err(format!(
            "dependency directory `{}` is a program (`package main`), not a library",
            dir.display()
        ));
    }
    Ok(root)
}

/// One `.vs` file of the module's root package: next to `vs.mod`, or with
/// none there, in the older `src/`.
pub fn package_root(dir: &Path) -> Option<PathBuf> {
    folder_root(dir).or_else(|| folder_root(&dir.join("src")))
}

/// One `.vs` file of the folder: `main.vs` if there is one, else the first
/// by name. `vsc` reads the whole folder from it.
fn folder_root(dir: &Path) -> Option<PathBuf> {
    let files = vs_files(dir);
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
