//! Loading packages from folders (rustc's `expand/module.rs`, which loads
//! `mod` files).
//!
//! Exception 1: a folder is a package, and every `.vs` file in it belongs to
//! it. Its subfolders that hold Vertex files, at any depth, are its child
//! packages, named after the folder.
//!
//! Some subfolders belong to something else, and are skipped: a folder with
//! its own `vs.mod` (another module), a folder whose files say
//! `package main` (a program of the module, which `vertex` builds on its
//! own), `target/` and hidden folders, and at the root `tests/` (the
//! module's test package) and `bin/`.

use std::path::{Path, PathBuf};

use vsc_ast::{Crate, DUMMY_NODE_ID, Package, SourceFile};
use vsc_session::ParseSess;
use vsc_span::{DUMMY_SP, Ident, Span, Symbol};

pub fn load_crate(psess: &ParseSess, root: &Path, crate_name: Option<&str>) -> std::io::Result<Crate> {
    std::fs::metadata(root)?;
    let dir = root.parent().filter(|p| !p.as_os_str().is_empty()).unwrap_or(Path::new(".")).to_path_buf();
    let mut files = vec![root.to_path_buf()];
    files.extend(vs_files(&dir)?.into_iter().filter(|p| !same_file(p, root)));

    let parsed: Vec<SourceFile> = files.iter().filter_map(|p| parse(psess, p)).collect();
    let declared = check_package_decls(psess, &parsed, None);
    let name = crate_name
        .map(Symbol::intern)
        .or(declared)
        .unwrap_or_else(|| Symbol::intern(&default_crate_name(root)));
    let span = parsed.first().map(|f| f.span.shrink_to_lo()).unwrap_or(DUMMY_SP);
    let children = load_children(psess, &dir, true)?;
    let root_pkg = Package {
        name: Ident::new(name, span),
        id: DUMMY_NODE_ID,
        files: parsed,
        children,
        dir,
        span,
    };
    Ok(Crate { root: root_pkg, extern_crates: Vec::new(), loaded_crates: Vec::new(), macro_reexports: Vec::new(), id: DUMMY_NODE_ID, span })
}

/// Loads an external source crate from one of its `.vs` files, or from its
/// directory: the files next to its `vs.mod`, or without any, the files in
/// the older `src/` layout. No file name is special (exception 1), so any of
/// them is the root.
pub fn load_extern_crate(psess: &ParseSess, name: &str, path: &Path) -> std::io::Result<Package> {
    let root = if path.is_dir() {
        let files = vs_files(path)?;
        let src = path.join("src");
        let files = if files.is_empty() && src.is_dir() { vs_files(&src)? } else { files };
        files.into_iter().next().ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::NotFound, format!("no `.vs` files in `{}`", path.display()))
        })?
    } else {
        path.to_path_buf()
    };
    Ok(load_crate(psess, &root, Some(name))?.root)
}

/// The crate name when no file declares one: the root file's name, or its
/// folder's for `main.vs`.
fn default_crate_name(root: &Path) -> String {
    let stem = root.file_stem().and_then(|s| s.to_str()).unwrap_or("main");
    if stem == "main" {
        let parent = root.canonicalize().ok().and_then(|p| p.parent().map(Path::to_path_buf));
        let dir = parent.as_deref().and_then(|p| p.file_name()).and_then(|n| n.to_str());
        // `src/main.vs` belongs to the folder above `src`.
        let dir = match dir {
            Some("src") => parent.as_deref().and_then(|p| p.parent()).and_then(|p| p.file_name()).and_then(|n| n.to_str()),
            other => other,
        };
        if let Some(d) = dir.filter(|d| vsc_lexer::is_ident(d)) {
            return d.to_string();
        }
    }
    stem.replace('-', "_")
}

fn load_children(psess: &ParseSess, dir: &Path, at_crate_root: bool) -> std::io::Result<Vec<Package>> {
    let mut children = Vec::new();
    for sub in subdirs(dir)? {
        let name = sub.file_name().unwrap().to_string_lossy().into_owned();
        if name.starts_with('.')
            || name == "target"
            || (at_crate_root && (name == "bin" || name == "tests"))
            || sub.join("vs.mod").is_file()
            || is_program(&sub)
        {
            continue;
        }
        if !contains_vertex(&sub) {
            continue;
        }
        // A folder that only holds programs (`examples/`) isn't a package.
        if let Some(pkg) = load_package(psess, &sub, &name)?
            && !(pkg.files.is_empty() && pkg.children.is_empty())
        {
            children.push(pkg);
        }
    }
    Ok(children)
}

fn load_package(psess: &ParseSess, dir: &Path, folder_name: &str) -> std::io::Result<Option<Package>> {
    let parsed: Vec<SourceFile> = vs_files(dir)?.iter().filter_map(|p| parse(psess, p)).collect();
    let span = parsed.first().map(|f| f.span.shrink_to_lo()).unwrap_or(DUMMY_SP);
    if !vsc_lexer::is_ident(folder_name) || Symbol::intern(folder_name).is_used_or_reserved_keyword() {
        psess
            .dcx
            .struct_span_err(span, format!("folder `{}` can't be a package: `{folder_name}` isn't a name", dir.display()))
            .with_note("a package is named after its folder, so the folder's name must be an identifier")
            .emit();
        return Ok(None);
    }
    let name = Symbol::intern(folder_name);
    check_package_decls(psess, &parsed, Some(name));
    let children = load_children(psess, dir, false)?;
    Ok(Some(Package { name: Ident::new(name, span), id: DUMMY_NODE_ID, files: parsed, children, dir: dir.to_path_buf(), span }))
}

/// The `package` declarations of one folder's files must agree, and in a
/// child package they must name the folder. Returns the declared name.
fn check_package_decls(psess: &ParseSess, files: &[SourceFile], folder: Option<Symbol>) -> Option<Symbol> {
    let mut first: Option<(Symbol, Span)> = None;
    for file in files {
        let Some(decl) = &file.package else { continue };
        match first {
            None => first = Some((decl.name.name, decl.name.span)),
            Some((name, span)) if name != decl.name.name => {
                psess
                    .dcx
                    .struct_span_err(decl.name.span, format!("found package `{}`, but this folder is package `{name}`", decl.name))
                    .with_span_note(span, format!("package `{name}` is declared here"))
                    .with_note("every file in a folder belongs to the same package")
                    .emit();
            }
            Some(_) => {}
        }
        if let Some(folder) = folder {
            if decl.name.name != folder {
                psess
                    .dcx
                    .struct_span_err(decl.name.span, format!("package `{}` is in folder `{folder}`", decl.name))
                    .with_note("a package is named after its folder")
                    .with_span_suggestion(
                        decl.name.span,
                        "use the folder's name",
                        folder.as_str(),
                        vsc_errors::Applicability::MachineApplicable,
                    )
                    .emit();
            }
        }
    }
    first.map(|(n, _)| n)
}

fn parse(psess: &ParseSess, path: &Path) -> Option<SourceFile> {
    match vsc_parse::parse_file(psess, path) {
        Ok(f) => Some(f),
        Err(err) => {
            psess.dcx.err(format!("couldn't read `{}`: {err}", path.display()));
            None
        }
    }
}

fn vs_files(dir: &Path) -> std::io::Result<Vec<PathBuf>> {
    let mut files: Vec<PathBuf> = std::fs::read_dir(dir)?
        .filter_map(|e| e.ok().map(|e| e.path()))
        .filter(|p| p.extension().is_some_and(|e| e == "vs") && p.is_file())
        .collect();
    files.sort();
    Ok(files)
}

fn subdirs(dir: &Path) -> std::io::Result<Vec<PathBuf>> {
    let mut dirs: Vec<PathBuf> =
        std::fs::read_dir(dir)?.filter_map(|e| e.ok().map(|e| e.path())).filter(|p| p.is_dir()).collect();
    dirs.sort();
    Ok(dirs)
}

/// Does the folder, or any folder under it, hold a `.vs` file?
fn contains_vertex(dir: &Path) -> bool {
    let Ok(entries) = std::fs::read_dir(dir) else { return false };
    entries.flatten().any(|e| {
        let p = e.path();
        if p.is_dir() {
            !p.file_name().is_some_and(|n| {
                let s = n.to_string_lossy();
                s.starts_with('.') || s == "target"
            }) && !p.join("vs.mod").is_file()
                && contains_vertex(&p)
        } else {
            p.extension().is_some_and(|e| e == "vs")
        }
    })
}

/// Whether the folder is a program: one of its files says `package main`.
fn is_program(dir: &Path) -> bool {
    vs_files(dir).unwrap_or_default().iter().any(|p| {
        std::fs::read_to_string(p).ok().as_deref().and_then(declared_package).is_some_and(|n| n == "main")
    })
}

/// The name on a file's `package` line, read without parsing the file: it
/// comes before any import or item, after comments and attributes. (The same
/// scan as `vertex`'s, in `src/tools/vertex/src/manifest.rs`.)
fn declared_package(src: &str) -> Option<&str> {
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
        return (end > 0).then(|| &name[..end]);
    }
    None
}

fn same_file(a: &Path, b: &Path) -> bool {
    match (a.canonicalize(), b.canonicalize()) {
        (Ok(a), Ok(b)) => a == b,
        _ => a == b,
    }
}
