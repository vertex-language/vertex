//! Expansion (rustc's `rustc_expand`): from a root file to the crate's AST.
//!
//! 1. `module`: the root file's folder is the root package; its subfolders
//!    with Vertex files in them are child packages (exception 1).
//! 2. `config`: `@cfg` removes what doesn't apply to this compilation, and
//!    `@cfgAttr` adds attributes where it does.
//! 3. `vsc_builtin_macros`: built-in calls (`println`, `format`, `assert`, …)
//!    are checked and become `ExprKind::Builtin`, and `@derive(...)` expands
//!    into trait `implement` blocks. (`@test` waits for a test harness.)
//! 4. Every node gets its `NodeId`.

pub mod config;
pub mod expand;
mod mbe;
pub mod proc_macro;
pub mod module;
pub mod test_harness;

use std::path::{Path, PathBuf};

use vsc_ast::mut_visit::MutVisitor;
use vsc_ast::node_id::{CRATE_NODE_ID, NodeId};
use vsc_ast::{Crate, DUMMY_NODE_ID, LoadedMacro, MacroReexport, Package};
use vsc_session::ParseSess;
use vsc_session::config::Cfg;
use vsc_span::Symbol;

/// What expansion needs to know about the compilation.
pub struct ExpansionConfig<'a> {
    pub crate_name: Option<&'a str>,
    pub cfg: &'a Cfg,
    /// `--proc-macro NAME=PATH`: the programs of `type macro` modules.
    pub proc_macros: &'a [(String, std::path::PathBuf)],
}

/// Loads, configures and numbers the crate whose root file is `root`.
pub fn expand_crate(psess: &ParseSess, root: &Path, ecfg: &ExpansionConfig<'_>) -> std::io::Result<Crate> {
    expand_crate_with_externs(psess, root, ecfg, &[], &[])
}

/// Loads, configures and numbers the crate whose root file is `root`, along
/// with explicit source-level `--extern` crates and the auto-loaded standard
/// library crates (`std_libs`: name and root file, `core` first). As in
/// Rust, every crate gets `core` and `std` unless its root package is
/// marked `@noCore` (Rust's `#![no_core]`) or `@noStd` (`#![no_std]`, which
/// keeps `core`). A standard library crate doesn't load itself, and `core`
/// loads nothing.
pub fn expand_crate_with_externs(
    psess: &ParseSess,
    root: &Path,
    ecfg: &ExpansionConfig<'_>,
    externs: &[(String, PathBuf)],
    std_libs: &[(&str, &Path)],
) -> std::io::Result<Crate> {
    expand_crate_with_metadata(psess, root, ecfg, externs, std_libs, &[], &mut |_| (Vec::new(), Vec::new()))
}

/// As [`expand_crate_with_externs`], where the crates named in `metadata`
/// will be loaded from their `.vmeta` files rather than parsed. A standard
/// library crate in it is still only used if the root wants it; the ones
/// to load end up in `Crate::loaded_crates`, and `load` loads them, before
/// anything is expanded, and returns their macros.
pub fn expand_crate_with_metadata(
    psess: &ParseSess,
    root: &Path,
    ecfg: &ExpansionConfig<'_>,
    externs: &[(String, PathBuf)],
    std_libs: &[(&str, &Path)],
    metadata: &[&str],
    load: &mut dyn FnMut(&Crate) -> (Vec<LoadedMacro>, Vec<MacroReexport>),
) -> std::io::Result<Crate> {
    let mut krate = module::load_crate(psess, root, ecfg.crate_name)?;
    let root_name = krate.root.name.name.as_str().to_string();
    let mut loaded: Vec<String> = vec![root_name.clone()];
    for (name, path) in externs {
        if *name == root_name {
            continue;
        }
        loaded.push(name.clone());
        let ext = module::load_extern_crate(psess, name, path)?;
        krate.extern_crates.push(ext);
    }
    for &name in metadata {
        let is_std_lib = std_libs.iter().any(|&(n, _)| n == name) || matches!(name, "core" | "alloc" | "std");
        if !is_std_lib && name != root_name && !loaded.iter().any(|l| l == name) {
            loaded.push(name.to_string());
            krate.loaded_crates.push(Symbol::intern(name));
        }
    }
    let no_core = root_name == "core" || has_package_attr(&krate.root, "noCore");
    // A GPU has no heap or OS, so a package built for one gets only `core`,
    // as if it said `@noStd`.
    let gpu = ecfg.cfg.contains(Symbol::intern("target_family"), Some(Symbol::intern("gpu")));
    let no_alloc = no_core || root_name == "alloc" || gpu || has_package_attr(&krate.root, "noStd");
    let no_std = no_alloc || root_name == "std";
    for &(name, path) in std_libs {
        let wanted = match name {
            "core" => !no_core,
            "alloc" => !no_alloc,
            _ => !no_std,
        };
        if wanted && !loaded.iter().any(|l| l == name) {
            loaded.push(name.to_string());
            if metadata.contains(&name) {
                krate.loaded_crates.push(Symbol::intern(name));
            } else {
                let ext = module::load_extern_crate(psess, name, path)?;
                krate.extern_crates.push(ext);
            }
        }
    }
    config::StripUnconfigured { psess, cfg: ecfg.cfg }.visit_crate(&mut krate);
    let (macros, macro_reexports) = load(&krate);
    expand::expand_macros(psess, ecfg.cfg, &mut krate, macros, macro_reexports, ecfg.proc_macros);
    for ext in &mut krate.extern_crates {
        test_harness::strip_tests(ext);
    }
    let testing = ecfg.cfg.contains(Symbol::intern("test"), None);
    if ecfg.cfg.contains(Symbol::intern("proc_macro"), None) && !testing {
        proc_macro::inject_server(psess, &mut krate);
    }
    if testing {
        if !no_std {
            test_harness::inject(psess, &mut krate);
        }
    } else {
        test_harness::strip_tests(&mut krate.root);
    }
    vsc_builtin_macros::expand_builtins(psess, &mut krate, ecfg.cfg.contains(Symbol::intern("debug_assertions"), None));
    assign_node_ids(&mut krate);
    Ok(krate)
}

/// Whether any file's `package` declaration carries the attribute `name`
/// (attributes there apply to the whole package).
pub fn has_package_attr(pkg: &Package, name: &str) -> bool {
    pkg.files
        .iter()
        .filter_map(|f| f.package.as_ref())
        .any(|d| d.attrs.iter().any(|a| a.name().is_some_and(|n| n.as_str() == name)))
}

/// Numbers every node in the crate: the crate is 0, the rest count up in
/// tree order.
pub fn assign_node_ids(krate: &mut Crate) {
    struct Numberer {
        next: u32,
    }
    impl MutVisitor for Numberer {
        fn visit_id(&mut self, id: &mut NodeId) {
            if *id == DUMMY_NODE_ID {
                *id = NodeId::from_u32(self.next);
                self.next += 1;
            }
        }
    }
    krate.id = CRATE_NODE_ID;
    let mut numberer = Numberer { next: 1 };
    numberer.visit_package(&mut krate.root);
    for ext in &mut krate.extern_crates {
        numberer.visit_package(ext);
    }
}

#[cfg(test)]
mod tests;
