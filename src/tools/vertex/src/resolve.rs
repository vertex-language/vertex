//! Recursive dependency resolution (`path` and `git`) with `vs.sum`
//! locking and SHA-256 verification.
//!
//! A dependency required under `@cfg(...)` is taken only where its
//! condition holds for the target, so a build never fetches another
//! platform's packages. `vs.sum` stays the same on every platform: a build
//! keeps the locks of the dependencies it skipped, and `vertex add`,
//! `remove` and `update` resolve every dependency, whatever its condition.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use crate::cfg::{Cfg, TargetCfg};
use crate::git::{self, GitRef};
use crate::lockfile::{self, LockedPackage, Lockfile};
use crate::manifest::{self, DepSpec, Link, Manifest};
use crate::sha256;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum UpdateMode {
    /// Reuse `vs.sum` locks whenever they still match `vs.mod`.
    Locked,
    /// Re-fetch all git dependencies and refresh `vs.sum`.
    All,
    /// Re-fetch only the named git dependency.
    One(String),
}

#[derive(Clone, Debug)]
pub struct ResolvedDep {
    pub name: String,
    pub version: String,
    pub dir: PathBuf,
    pub lib_root: PathBuf,
    pub source: String,
    pub checksum: Option<String>,
    pub link_libs: Vec<String>,
    /// Built from a `type macro` module: procedural macros.
    pub is_macro: bool,
    /// Its `vs.mod`, if it has one.
    pub manifest: Option<Manifest>,
    /// Its features that are on (after [`activate`]).
    pub features: Vec<String>,
}

#[derive(Clone, Debug)]
pub struct ResolvedGraph {
    pub deps: Vec<ResolvedDep>,
    pub all_link_libs: Vec<String>,
}

/// Resolves `root_manifest`'s dependencies: those for the target being
/// built, or with `every_target` all of them, whatever their `@cfg`.
pub fn resolve(
    root_dir: &Path,
    root_manifest: &Manifest,
    lock_path: &Path,
    mode: UpdateMode,
    every_target: bool,
) -> Result<ResolvedGraph, String> {
    let existing_lock = match &mode {
        UpdateMode::All => None,
        UpdateMode::Locked | UpdateMode::One(_) => Lockfile::load(lock_path)?,
    };

    let mut walk = Walk {
        lock: existing_lock.as_ref(),
        mode: &mode,
        every_target,
        resolved: BTreeMap::new(),
        skipped: BTreeSet::new(),
        stack: Vec::new(),
    };
    if let Some(pkg) = &root_manifest.module {
        walk.stack.push(pkg.name.clone());
    }
    walk.deps(root_dir, root_manifest)?;
    let Walk { resolved, skipped, .. } = walk;

    let mut all_link_libs = Vec::new();
    let mut seen_libs = BTreeSet::new();
    for lib in active_links(&root_manifest.links)? {
        if seen_libs.insert(lib.clone()) {
            all_link_libs.push(lib);
        }
    }
    let mut deps = Vec::new();
    let mut locked_pkgs = Vec::new();
    for dep in resolved.into_values() {
        for lib in &dep.link_libs {
            if seen_libs.insert(lib.clone()) {
                all_link_libs.push(lib.clone());
            }
        }
        // A path dependency is whatever is on disk: there's nothing to lock,
        // and its path is only meaningful on this machine.
        if !dep.source.starts_with("path+") {
            locked_pkgs.push(LockedPackage {
                name: dep.name.clone(),
                version: dep.version.clone(),
                source: dep.source.clone(),
                checksum: dep.checksum.clone(),
            });
        }
        deps.push(dep);
    }

    // What this target skipped is still locked for the others. (Which of
    // those locks are stale can't be told without fetching them: `vertex
    // update` drops those.)
    if !skipped.is_empty()
        && let Some(old) = &existing_lock
    {
        for p in &old.packages {
            if !deps.iter().any(|d: &ResolvedDep| d.name == p.name) {
                locked_pkgs.push(p.clone());
            }
        }
    }
    let lockfile = Lockfile { packages: locked_pkgs };
    if !lockfile.packages.is_empty() {
        lockfile.save(lock_path)?;
    } else if lock_path.is_file() {
        std::fs::remove_file(lock_path).map_err(|e| format!("could not remove `{}`: {e}", lock_path.display()))?;
    }

    Ok(ResolvedGraph { deps, all_link_libs })
}

/// The features asked for on the command line (Cargo's `--features`,
/// `--all-features` and `--no-default-features`).
#[derive(Clone, Debug, Default)]
pub struct FeatureRequest {
    pub features: Vec<String>,
    pub all: bool,
    pub no_default: bool,
}

/// Turns features on across the graph, as Cargo unifies them: the root
/// module's (`request`, and its defaults), each dependency's defaults
/// unless its `require` says `nodefault`, what a `require` lists in
/// `features`, and what turned-on features turn on in turn. Optional
/// dependencies nothing turns on leave the graph. Gives the root's
/// features; each dependency's are in its `features`.
pub fn activate(graph: &mut ResolvedGraph, root: &Manifest, request: &FeatureRequest) -> Result<Vec<String>, String> {
    const ROOT: &str = "";
    let manifests: BTreeMap<&str, &Manifest> = std::iter::once((ROOT, root))
        .chain(graph.deps.iter().filter_map(|d| d.manifest.as_ref().map(|m| (d.name.as_str(), m))))
        .collect();
    let in_graph = |name: &str| graph.deps.iter().any(|d| d.name == name);
    let display = |module: &str| if module == ROOT { root.module.as_ref().map_or("this module".to_string(), |m| format!("`{}`", m.name)) } else { format!("`{module}`") };

    let mut enabled: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    let mut active: BTreeSet<String> = BTreeSet::new();
    // Optional dependencies a module's features turned on: (module, dep).
    let mut optional_on: BTreeSet<(String, String)> = BTreeSet::new();
    let mut changed = true;

    let turn_on = |enabled: &mut BTreeMap<String, BTreeSet<String>>, module: &str, feature: &str, changed: &mut bool| -> Result<(), String> {
        if let Some(m) = manifests.get(module)
            && !m.features.contains_key(feature)
        {
            return Err(format!("{} has no feature `{feature}`", display(module)));
        }
        if enabled.entry(module.to_string()).or_default().insert(feature.to_string()) {
            *changed = true;
        }
        Ok(())
    };
    let defaults = |module: &str| -> Vec<String> {
        manifests.get(module).map_or(Vec::new(), |m| m.features.iter().filter(|(_, f)| f.default).map(|(n, _)| n.clone()).collect())
    };

    enabled.insert(ROOT.to_string(), BTreeSet::new());
    let mut wanted: Vec<String> = Vec::new();
    if request.all {
        wanted.extend(root.features.keys().cloned());
    } else {
        wanted.extend(request.features.iter().cloned());
        if !request.no_default {
            wanted.extend(defaults(ROOT));
        }
    }
    for f in &wanted {
        turn_on(&mut enabled, ROOT, f, &mut changed)?;
    }

    while changed {
        changed = false;
        let modules: Vec<String> = std::iter::once(ROOT.to_string()).chain(active.iter().cloned()).collect();
        for module in modules {
            let Some(m) = manifests.get(module.as_str()) else { continue };
            // What its features turn on.
            for feature in enabled.get(&module).cloned().unwrap_or_default() {
                for item in &m.features[&feature].enables {
                    match item.split_once('/') {
                        Some((dep, f)) => {
                            let (dep, weak) = match dep.strip_suffix('?') {
                                Some(d) => (d, true),
                                None => (dep, false),
                            };
                            if !in_graph(dep) {
                                continue;
                            }
                            if !weak && optional_on.insert((module.clone(), dep.to_string())) {
                                changed = true;
                            }
                            let built = !m.options.get(dep).is_some_and(|o| o.optional)
                                || optional_on.contains(&(module.clone(), dep.to_string()));
                            if built {
                                turn_on(&mut enabled, dep, f, &mut changed)?;
                            }
                        }
                        None if m.features.contains_key(item) => turn_on(&mut enabled, &module, item, &mut changed)?,
                        None => {
                            if optional_on.insert((module.clone(), item.clone())) {
                                changed = true;
                            }
                        }
                    }
                }
            }
            // The dependencies it builds, with the features it asks of them.
            for name in m.dependencies.keys() {
                if !in_graph(name) {
                    continue;
                }
                let opts = m.options.get(name).cloned().unwrap_or_default();
                if opts.optional && !optional_on.contains(&(module.clone(), name.clone())) {
                    continue;
                }
                if active.insert(name.clone()) {
                    changed = true;
                }
                for f in &opts.features {
                    turn_on(&mut enabled, name, f, &mut changed)?;
                }
                if !opts.no_default {
                    for f in defaults(name) {
                        turn_on(&mut enabled, name, &f, &mut changed)?;
                    }
                }
            }
        }
    }

    graph.deps.retain(|d| active.contains(&d.name));
    for dep in &mut graph.deps {
        dep.features = enabled.remove(&dep.name).unwrap_or_default().into_iter().collect();
    }
    let mut libs = Vec::new();
    for lib in active_links(&root.links)?.into_iter().chain(graph.deps.iter().flat_map(|d| d.link_libs.clone())) {
        if !libs.contains(&lib) {
            libs.push(lib);
        }
    }
    graph.all_link_libs = libs;
    Ok(enabled.remove(ROOT).unwrap_or_default().into_iter().collect())
}

/// Whether `cfg` holds for the target being built: always, without one.
fn holds(cfg: Option<&Cfg>) -> Result<bool, String> {
    match cfg {
        None => Ok(true),
        Some(c) => Ok(c.eval(TargetCfg::host()?)),
    }
}

/// The libraries of `links` to link on this target.
fn active_links(links: &[Link]) -> Result<Vec<String>, String> {
    let mut out = Vec::new();
    for link in links {
        if holds(link.cfg.as_ref())? {
            out.push(link.name.clone());
        }
    }
    Ok(out)
}

struct Walk<'a> {
    lock: Option<&'a Lockfile>,
    mode: &'a UpdateMode,
    /// Take every dependency, whatever its `@cfg`: to lock them all.
    every_target: bool,
    resolved: BTreeMap<String, ResolvedDep>,
    /// Dependencies left out because their `@cfg` doesn't hold.
    skipped: BTreeSet<String>,
    stack: Vec<String>,
}

impl Walk<'_> {
    /// Resolves the dependencies `m` (in `base_dir`) requires, and theirs.
    fn deps(&mut self, base_dir: &Path, m: &Manifest) -> Result<(), String> {
        for (name, spec) in &m.dependencies {
            if !self.every_target && !holds(m.cfgs.get(name))? {
                self.skipped.insert(name.clone());
                continue;
            }
            if self.stack.contains(name) {
                let chain = self.stack.join(" -> ");
                return Err(format!("dependency cycle detected: {chain} -> {name}"));
            }

            let dep = fetch_one(name, spec, base_dir, self.lock, self.mode)?;
            if let Some(prev) = self.resolved.get(name) {
                if prev.source != dep.source {
                    return Err(format!(
                        "conflicting sources for dependency `{name}`:\n  {}\n  {}\n(phase 1 allows one version of each module per build)",
                        prev.source, dep.source
                    ));
                }
                continue;
            }

            let sub_manifest_path = dep.dir.join("vs.mod");
            let sub_manifest = if sub_manifest_path.is_file() {
                Some(Manifest::load(&sub_manifest_path)?)
            } else {
                None
            };

            let mut dep = dep;
            if let Some(sub) = &sub_manifest {
                if let Some(pkg) = &sub.module {
                    dep.version = pkg.version.clone();
                    dep.is_macro = pkg.is_macro;
                }
                dep.link_libs = active_links(&sub.links)?;
            }
            dep.manifest = sub_manifest.clone();
            let dep_dir = dep.dir.clone();
            self.resolved.insert(name.clone(), dep);

            if let Some(sub) = &sub_manifest {
                self.stack.push(name.clone());
                self.deps(&dep_dir, sub)?;
                self.stack.pop();
            }
        }
        Ok(())
    }
}

fn fetch_one(
    name: &str,
    spec: &DepSpec,
    base_dir: &Path,
    existing_lock: Option<&Lockfile>,
    mode: &UpdateMode,
) -> Result<ResolvedDep, String> {
    match spec {
        DepSpec::Path { path } => {
            let raw = base_dir.join(path);
            let dir = raw.canonicalize().map_err(|e| {
                format!("path dependency `{name}` at `{}` could not be found: {e}", raw.display())
            })?;
            let lib_root = manifest::find_lib_root(&dir)?;
            let source = format!("path+{}", dir.display());
            Ok(ResolvedDep {
                name: name.to_string(),
                version: "0.1.0".to_string(),
                dir,
                lib_root,
                source,
                checksum: None,
                link_libs: Vec::new(),
                is_macro: false,
                manifest: None,
                features: Vec::new(),
            })
        }
        DepSpec::Git { url, rev, tag, branch, dir: subdir } => {
            let force_update = match mode {
                UpdateMode::All => true,
                UpdateMode::One(target) => target == name,
                UpdateMode::Locked => false,
            };
            let source_base = lockfile::format_git_source_base(
                url,
                tag.as_deref(),
                branch.as_deref(),
                subdir.as_deref(),
            );
            let locked = if force_update {
                None
            } else {
                existing_lock.and_then(|l| l.find_git(name, &source_base))
            };
            let locked_rev = locked.and_then(|l| l.parse_git_source().map(|(_, r)| r));

            // If vs.mod explicitly pins a different `rev` than vs.sum, honor vs.mod.
            let use_locked_rev = match (rev.as_deref(), locked_rev) {
                (Some(pinned), Some(lrev)) if !lrev.starts_with(pinned) => None,
                (_, lrev) => lrev,
            };

            let checkout = git::fetch_and_checkout(
                url,
                GitRef {
                    rev: rev.as_deref(),
                    tag: tag.as_deref(),
                    branch: branch.as_deref(),
                },
                use_locked_rev,
                force_update,
            )?;

            let pkg_dir = match subdir {
                Some(sub) => checkout.dir.join(sub),
                None => checkout.dir.clone(),
            };
            if !pkg_dir.is_dir() {
                return Err(format!(
                    "git dependency `{name}` directory `{}` does not exist at commit {}",
                    pkg_dir.display(),
                    checkout.rev
                ));
            }
            let lib_root = manifest::find_lib_root(&pkg_dir)?;
            let checksum = sha256::hash_package_dir(&pkg_dir)?;

            if let Some(l) = locked
                && use_locked_rev == Some(checkout.rev.as_str())
                && let Some(expected) = &l.checksum
                && expected != &checksum
            {
                return Err(format!(
                    "checksum mismatch for `{name}` ({}):\n  vs.sum:  {expected}\n  actual:  {checksum}\nrun `vertex update {name}` if you intentionally updated the dependency",
                    checkout.rev
                ));
            }

            let source = lockfile::format_git_source(
                url,
                tag.as_deref(),
                branch.as_deref(),
                subdir.as_deref(),
                &checkout.rev,
            );
            Ok(ResolvedDep {
                name: name.to_string(),
                version: "0.1.0".to_string(),
                dir: pkg_dir,
                lib_root,
                source,
                checksum: Some(checksum),
                link_libs: Vec::new(),
                is_macro: false,
                manifest: None,
                features: Vec::new(),
            })
        }
        DepSpec::Registry { version } => Err(format!(
            "dependency `{name} = \"{version}\"` requires the module registry (phase 2); use a `git` or `path` dependency for now"
        )),
    }
}
