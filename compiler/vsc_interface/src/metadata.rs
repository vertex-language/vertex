//! Finding, building and loading crate metadata (`.vmeta`) for a
//! compilation (rustc's `creader` and `locator`).
//!
//! `--extern name=path.vmeta` names a library's metadata. core, alloc and
//! std are found in a cache next to vsc (`PREFIX/lib/vsc/cache` once
//! installed; see `std_cache_root`), one folder per configuration that
//! changes their contents (target, `--cfg`, panic strategy, debug
//! assertions, overflow checks). A missing or stale one is built there, by
//! running vsc on core, then alloc, then std, each against the metadata of
//! the one before; when that isn't possible they are parsed from source as
//! before. When it is possible but one of them doesn't compile, the
//! compile stops with that crate's errors: parsed from source, a library
//! could build but not write its own metadata.

use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};
use std::process::Command;

use vsc_metadata::CrateMetadata;
use vsc_session::Session;
use vsc_session::config::Cfg;
use vsc_span::Symbol;

use crate::passes::find_library;

const STD_CRATES: [&str; 3] = ["core", "alloc", "std"];

/// Set in the vsc processes that build std's metadata, so they don't try
/// to build it themselves.
const BUILDING_STD: &str = "VSC_BUILDING_STD_METADATA";

/// The folder holding std's metadata for this configuration.
fn std_cache_dir(sess: &Session, cfg: &Cfg) -> Option<PathBuf> {
    let mut cfgs: Vec<String> = cfg
        .iter()
        // Set for the crate being built, not std: a `type macro` module's
        // dependencies were built without `proc_macro`, and each module
        // has its own features.
        .filter(|&(name, _)| !matches!(name.as_str(), "test" | "proc_macro" | "feature"))
        .map(|(name, value)| match value {
            Some(v) => format!("{name}={v}"),
            None => name.to_string(),
        })
        .collect();
    cfgs.sort();
    let mut h = std::collections::hash_map::DefaultHasher::new();
    cfgs.hash(&mut h);
    sess.target_info.triple.hash(&mut h);
    sess.opts.cg.overflow_checks().hash(&mut h);
    let exe = std::env::current_exe().ok()?;
    Some(std_cache_root(exe.parent()?).join(format!("std-{:016x}", h.finish())))
}

/// Where std's metadata folders go for a vsc in `bin_dir`. An installed
/// vsc (`./x install`: `PREFIX/bin/vsc` beside `PREFIX/lib/vsc/library`)
/// keeps them in `PREFIX/lib/vsc/cache`; a vsc in a build folder keeps them
/// beside itself, so debug and release builds each have their own.
fn std_cache_root(bin_dir: &Path) -> PathBuf {
    if bin_dir.file_name().is_some_and(|n| n == "bin")
        && let Some(prefix) = bin_dir.parent()
        && prefix.join("lib/vsc/library").is_dir()
    {
        return prefix.join("lib/vsc/cache");
    }
    bin_dir.join("lib").join("vertex")
}

/// Whether `path` holds metadata this vsc wrote from sources unchanged since.
fn open_fresh(path: &Path) -> Option<CrateMetadata> {
    let cdata = CrateMetadata::open(path).ok()?;
    (cdata.same_compiler && cdata.sources_unchanged()).then_some(cdata)
}

/// core, alloc and std's metadata for this compilation, built if missing
/// or stale. Empty when they should be parsed from source instead.
pub fn std_metadata(sess: &Session, cfg: &Cfg) -> Vec<CrateMetadata> {
    let opts = &sess.opts;
    if opts.unstable_opts.std_from_source || opts.unstable_opts.check_dependency_bodies {
        return Vec::new();
    }
    // Building std itself: the crates before it come from `-L`, as built
    // just before; nothing is built from here.
    let building = opts.crate_name.as_deref().and_then(|n| STD_CRATES.iter().position(|&s| s == n));
    if building.is_some() || std::env::var_os(BUILDING_STD).is_some() {
        let before = &STD_CRATES[..building.unwrap_or(STD_CRATES.len())];
        let mut crates = Vec::new();
        for name in before {
            let found = opts.search_paths.iter().find_map(|sp| open_fresh(&sp.dir.join(format!("{name}.vmeta"))));
            match found {
                Some(cdata) => crates.push(cdata),
                None => return Vec::new(),
            }
        }
        return crates;
    }
    let Some(dir) = std_cache_dir(sess, cfg) else { return Vec::new() };
    let mut crates = Vec::new();
    // Once one crate is rebuilt, the ones after it were built against the
    // old one and are rebuilt too, though their own sources are unchanged.
    let mut rebuilt = false;
    for name in STD_CRATES {
        let path = dir.join(format!("{name}.vmeta"));
        if !rebuilt && let Some(cdata) = open_fresh(&path) {
            crates.push(cdata);
            continue;
        }
        rebuilt = true;
        let Some(src) = find_library(sess, name) else { return Vec::new() };
        match build_std_crate(sess, name, &src, &dir, &path) {
            StdBuild::Built => {}
            StdBuild::Impossible => return Vec::new(),
            StdBuild::Failed(errors) => sess.dcx().fatal(format!(
                "the standard library's `{name}` doesn't compile, so its metadata couldn't be built in `{}`:\n{}",
                dir.display(),
                errors.trim_end()
            )),
        }
        match open_fresh(&path) {
            Some(cdata) => crates.push(cdata),
            None => return Vec::new(),
        }
    }
    crates
}

/// What came of building one of core, alloc and std's metadata.
enum StdBuild {
    Built,
    /// This process can't build it (it isn't vsc, or the cache can't be
    /// written): parse the crates from source instead.
    Impossible,
    /// vsc ran and failed, with these errors.
    Failed(String),
}

/// Runs vsc to write `name`'s metadata to `out`, with the options that
/// change std's contents.
fn build_std_crate(sess: &Session, name: &str, src: &Path, dir: &Path, out: &Path) -> StdBuild {
    let Ok(exe) = std::env::current_exe() else { return StdBuild::Impossible };
    // Only vsc itself can build them: in-process compiles (the compiler's
    // own tests) run in another program.
    if !exe.file_stem().is_some_and(|s| s.to_string_lossy().starts_with("vsc")) {
        return StdBuild::Impossible;
    }
    if std::fs::create_dir_all(dir).is_err() {
        return StdBuild::Impossible;
    }
    // Written aside and renamed, so a compile running at the same time
    // never reads half a file.
    let tmp = dir.join(format!("{name}.vmeta.{}.tmp", std::process::id()));
    let opts = &sess.opts;
    let mut cmd = Command::new(exe);
    cmd.env(BUILDING_STD, "1")
        .args(["--module-name", name, "--module-type", "lib", "--emit=metadata", "-o"])
        .arg(&tmp)
        .arg(src)
        .arg("-C")
        .arg(format!("debug-assertions={}", if opts.debug_assertions { "on" } else { "off" }))
        .arg("-C")
        .arg(format!("overflow-checks={}", if opts.cg.overflow_checks() { "on" } else { "off" }))
        .arg("-C")
        .arg(format!(
            "panic={}",
            match sess.panic_strategy() {
                vsc_session::config::PanicStrategy::Unwind => "unwind",
                vsc_session::config::PanicStrategy::Abort => "abort",
                vsc_session::config::PanicStrategy::ImmediateAbort => "immediate-abort",
            }
        ))
        .arg("-L")
        .arg(dir);
    if let Some(t) = &opts.target_triple {
        cmd.args(["--target", t]);
    }
    if let Some(s) = &opts.maybe_sysroot {
        cmd.arg("--sysroot").arg(s);
    }
    for c in &opts.cfgs {
        cmd.args(["--cfg", c]);
    }
    let result = cmd.stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).output();
    let built = match result {
        Err(_) => StdBuild::Impossible,
        Ok(o) if o.status.success() => {
            if std::fs::rename(&tmp, out).is_ok() { StdBuild::Built } else { StdBuild::Impossible }
        }
        Ok(o) => StdBuild::Failed(String::from_utf8_lossy(&o.stderr).into_owned()),
    };
    let _ = std::fs::remove_file(&tmp);
    built
}

/// A `--extern` that names metadata: `name=path.vmeta`.
pub fn extern_metadata(sess: &Session) -> Vec<(String, PathBuf)> {
    sess.opts
        .externs
        .0
        .iter()
        .filter_map(|(name, entry)| {
            let loc = entry.location.as_ref()?;
            loc.extension().is_some_and(|e| e == "vmeta").then(|| (name.clone(), loc.clone()))
        })
        .collect()
}

/// Opens the `--extern` metadata, failing the compile on a bad file.
pub fn open_externs(sess: &Session) -> Vec<CrateMetadata> {
    let mut out = Vec::new();
    for (name, path) in extern_metadata(sess) {
        match CrateMetadata::open(&path) {
            Ok(cdata) if !cdata.same_compiler => sess.dcx().fatal(format!(
                "`{}` was written by a different build of vsc; rebuild `{name}`",
                path.display()
            )),
            Ok(cdata) if cdata.name.as_str() != name => sess.dcx().fatal(format!(
                "`{}` is the metadata of `{}`, not `{name}`",
                path.display(),
                cdata.name
            )),
            Ok(cdata) => out.push(cdata),
            Err(msg) => sess.dcx().fatal(msg),
        }
    }
    out
}

/// Loads the crates the expanded crate uses from metadata, with everything
/// they depend on, and adds their source files to the source map.
pub fn load(sess: &Session, cfg: &Cfg, wanted: &[Symbol], parsed: &[Symbol], opened: Vec<CrateMetadata>) -> Vec<CrateMetadata> {
    if wanted.is_empty() {
        return Vec::new();
    }
    let search: Vec<PathBuf> =
        sess.opts.search_paths.iter().map(|sp| sp.dir.clone()).chain(std_cache_dir(sess, cfg)).collect();
    let find = |name: &str| search.iter().map(|d| d.join(format!("{name}.vmeta"))).find(|p| p.is_file());
    let crates = match vsc_metadata::load_crates(wanted, opened, &find, &sess.psess.source_map) {
        Ok(crates) => crates,
        Err(msg) => sess.dcx().fatal(msg),
    };
    for c in &crates {
        if parsed.contains(&c.name) {
            sess.dcx().fatal(format!(
                "`{}` is both parsed from source and loaded from metadata (`{}`); \
                 build its users against the same `{}`",
                c.name,
                c.path.display(),
                c.name
            ));
        }
    }
    crates
}
