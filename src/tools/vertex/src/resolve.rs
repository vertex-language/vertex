//! Recursive dependency resolution (`path` and `git`) with §5 resolution rules,
//! root `patch`, `devDeps`, `vs.sum` v2 locking, `--locked`, and `--offline`.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Component, Path, PathBuf};

use crate::cfg::{Cfg, TargetCfg};
use crate::git;
use crate::lockfile::{self, LockedPackage, Lockfile};
use crate::manifest::{self, DepEntry, DepSpec, GitRefSpec, Link, Manifest};
use crate::sha256;
use crate::spec;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum UpdateMode {
    /// Reuse `vs.sum` locks whenever they still match `vs.mod`.
    Locked,
    /// Re-fetch all non-pinned (`*` and branch) git dependencies and refresh `vs.sum`.
    All,
    /// Re-fetch only the named git dependencies.
    Named(Vec<String>),
}

#[derive(Clone, Copy, Debug, Default)]
pub struct ResolveOptions {
    /// Take every dependency regardless of `target` (used by `add`, `rm`, `update`, `sync`, `tree`).
    pub every_target: bool,
    /// Include the root module's `devDeps` (used by `vertex test`).
    pub include_dev: bool,
    /// Fail if `vs.sum` is missing or would change (`--locked`).
    pub locked: bool,
    /// Never touch the network (`--offline`).
    pub offline: bool,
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
    pub is_macro: bool,
    pub manifest: Option<Manifest>,
    /// All direct dependency names declared by this package (across all targets/options).
    pub direct_deps: Vec<String>,
    /// Active features after [`activate`].
    pub features: Vec<String>,
    /// If fetched from Git, tracks the repo root and commit so relative `path`
    /// dependencies inside it resolve as subdirs of the same Git repo (§5 rule 5).
    git_origin: Option<GitOrigin>,
    /// The resolved effective `DepSpec` and who requested it (for §5 rule 1–3 checks).
    effective_spec: DepSpec,
    requester: String,
    from_root: bool,
}

#[derive(Clone, Debug)]
struct GitOrigin {
    url: String,
    rev: String,
    repo_root: PathBuf,
}

#[derive(Clone, Debug)]
pub struct ResolvedGraph {
    pub deps: Vec<ResolvedDep>,
    pub all_link_libs: Vec<String>,
}

/// Resolves `root_manifest`'s dependencies and updates (or validates under `--locked`) `vs.sum`.
pub fn resolve(
    root_dir: &Path,
    root_manifest: &Manifest,
    lock_path: &Path,
    mode: UpdateMode,
    opts: ResolveOptions,
) -> Result<ResolvedGraph, String> {
    let existing_lock = Lockfile::load(lock_path)?;
    let lock_for_fetch = match &mode {
        UpdateMode::All => None,
        UpdateMode::Locked | UpdateMode::Named(_) => existing_lock.as_ref(),
    };

    let root_name = root_manifest
        .module
        .as_ref()
        .map_or_else(|| "<root>".to_string(), |m| m.name.clone());

    let mut walk = Walk {
        root_patches: &root_manifest.patches,
        lock: lock_for_fetch,
        mode: &mode,
        opts,
        resolved: BTreeMap::new(),
        skipped: BTreeSet::new(),
        patched_to_path: BTreeSet::new(),
        stack: vec![root_name.clone()],
    };

    // Walk root's `deps` (and `devDeps` when testing).
    walk.walk_entries(root_dir, None, &root_name, true, &root_manifest.deps)?;
    if opts.include_dev {
        walk.walk_entries(root_dir, None, &root_name, true, &root_manifest.dev_deps)?;
    }

    let Walk {
        resolved,
        skipped,
        patched_to_path,
        ..
    } = walk;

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
        if !dep.source.starts_with("path+") {
            locked_pkgs.push(LockedPackage {
                name: dep.name.clone(),
                version: dep.version.clone(),
                source: dep.source.clone(),
                checksum: dep.checksum.clone(),
                deps: dep.direct_deps.clone(),
            });
        }
        deps.push(dep);
    }

    // Preserve lock entries for:
    // 1. Platform-skipped packages (so `vs.sum` stays identical across OSes), and
    // 2. Packages patched to a local path (§6: toggling a patch doesn't dirty `vs.sum`).
    if let Some(old) = &existing_lock {
        for p in &old.packages {
            let keep = (!skipped.is_empty() && !deps.iter().any(|d| d.name == p.name))
                || patched_to_path.contains(&p.name);
            if keep && !locked_pkgs.iter().any(|l| l.name == p.name) {
                locked_pkgs.push(p.clone());
            }
        }
    }

    let lockfile = Lockfile { packages: locked_pkgs };
    if opts.locked {
        let rendered_new = lockfile.render();
        match &existing_lock {
            None if !lockfile.packages.is_empty() => {
                return Err(format!(
                    "`{}` is missing, but `--locked` was passed; run `vertex update` to generate it",
                    lock_path.display()
                ));
            }
            Some(old) if old.render() != rendered_new => {
                return Err(format!(
                    "`{}` needs to be updated to match `vs.mod`, but `--locked` was passed",
                    lock_path.display()
                ));
            }
            _ => {}
        }
    } else if !lockfile.packages.is_empty() {
        lockfile.save(lock_path)?;
    } else if lock_path.is_file() {
        std::fs::remove_file(lock_path)
            .map_err(|e| format!("could not remove `{}`: {e}", lock_path.display()))?;
    }

    Ok(ResolvedGraph { deps, all_link_libs })
}

/// Downloads and verifies every package recorded in `vs.sum` without building (`vertex sync`).
pub fn sync_lockfile(lock_path: &Path, offline: bool) -> Result<usize, String> {
    let Some(lock) = Lockfile::load(lock_path)? else {
        return Ok(0);
    };
    let mut count = 0usize;
    for pkg in &lock.packages {
        let parsed = pkg.parse_source().ok_or_else(|| {
            format!("invalid `source` `{}` for `{}` in `vs.sum`", pkg.source, pkg.name)
        })?;
        let checkout = git::fetch_and_checkout(
            &parsed.repo_url,
            &GitRefSpec::Rev(parsed.rev.clone()),
            Some(&parsed.rev),
            parsed.tag.as_deref(),
            parsed.branch.as_deref(),
            false,
            offline,
        )?;
        let pkg_dir = match &parsed.dir {
            Some(sub) => checkout.dir.join(sub),
            None => checkout.dir.clone(),
        };
        if !pkg_dir.is_dir() {
            return Err(format!(
                "locked package `{}` folder `{}` does not exist at commit {}",
                pkg.name,
                pkg_dir.display(),
                checkout.rev
            ));
        }
        let checksum = sha256::hash_package_dir(&pkg_dir)?;
        if let Some(expected) = &pkg.checksum
            && expected != &checksum
        {
            return Err(format!(
                "checksum mismatch for `{}` ({}):\n  vs.sum:  {expected}\n  actual:  {checksum}",
                pkg.name, checkout.rev
            ));
        }
        count += 1;
    }
    Ok(count)
}

/// The features asked for on the command line (`--features`, `--all-features`, `--no-default`).
#[derive(Clone, Debug, Default)]
pub struct FeatureRequest {
    pub features: Vec<String>,
    pub all: bool,
    pub no_default: bool,
}

/// Unifies features across the graph and drops inactive optional dependencies.
pub fn activate(
    graph: &mut ResolvedGraph,
    root: &Manifest,
    request: &FeatureRequest,
    include_dev: bool,
) -> Result<Vec<String>, String> {
    const ROOT: &str = "";
    let manifests: BTreeMap<&str, &Manifest> = std::iter::once((ROOT, root))
        .chain(graph.deps.iter().filter_map(|d| d.manifest.as_ref().map(|m| (d.name.as_str(), m))))
        .collect();
    let in_graph = |name: &str| graph.deps.iter().any(|d| d.name == name);
    let display = |module: &str| {
        if module == ROOT {
            root.module
                .as_ref()
                .map_or("this module".to_string(), |m| format!("`{}`", m.name))
        } else {
            format!("`{module}`")
        }
    };

    let mut enabled: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    let mut active: BTreeSet<String> = BTreeSet::new();
    let mut optional_on: BTreeSet<(String, String)> = BTreeSet::new();
    let mut changed = true;

    let turn_on = |enabled: &mut BTreeMap<String, BTreeSet<String>>,
                   module: &str,
                   feature: &str,
                   changed: &mut bool|
     -> Result<(), String> {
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
        manifests.get(module).map_or(Vec::new(), |m| {
            m.features
                .iter()
                .filter(|(_, f)| f.default)
                .map(|(n, _)| n.clone())
                .collect()
        })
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
                            let built = !m.deps.get(dep).is_some_and(|e| e.options.optional)
                                || optional_on.contains(&(module.clone(), dep.to_string()));
                            if built {
                                turn_on(&mut enabled, dep, f, &mut changed)?;
                            }
                        }
                        None if m.features.contains_key(item) => {
                            turn_on(&mut enabled, &module, item, &mut changed)?;
                        }
                        None => {
                            if optional_on.insert((module.clone(), item.clone())) {
                                changed = true;
                            }
                        }
                    }
                }
            }

            let dep_maps: Vec<&BTreeMap<String, DepEntry>> = if module == ROOT && include_dev {
                vec![&m.deps, &m.dev_deps]
            } else {
                vec![&m.deps]
            };
            for dep_map in dep_maps {
                for (name, entry) in dep_map {
                    if !in_graph(name) {
                        continue;
                    }
                    let opts = &entry.options;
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
    }

    graph.deps.retain(|d| active.contains(&d.name));
    for dep in &mut graph.deps {
        dep.features = enabled.remove(&dep.name).unwrap_or_default().into_iter().collect();
    }
    let mut libs = Vec::new();
    for lib in active_links(&root.links)?
        .into_iter()
        .chain(graph.deps.iter().flat_map(|d| d.link_libs.clone()))
    {
        if !libs.contains(&lib) {
            libs.push(lib);
        }
    }
    graph.all_link_libs = libs;
    Ok(enabled.remove(ROOT).unwrap_or_default().into_iter().collect())
}

fn holds(cfg: Option<&Cfg>) -> Result<bool, String> {
    match cfg {
        None => Ok(true),
        Some(c) => Ok(c.eval(TargetCfg::host()?)),
    }
}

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
    root_patches: &'a BTreeMap<String, DepSpec>,
    lock: Option<&'a Lockfile>,
    mode: &'a UpdateMode,
    opts: ResolveOptions,
    resolved: BTreeMap<String, ResolvedDep>,
    skipped: BTreeSet<String>,
    patched_to_path: BTreeSet<String>,
    stack: Vec<String>,
}

impl Walk<'_> {
    fn walk_entries(
        &mut self,
        base_dir: &Path,
        parent_git: Option<&GitOrigin>,
        requester: &str,
        from_root: bool,
        entries: &BTreeMap<String, DepEntry>,
    ) -> Result<(), String> {
        for (name, entry) in entries {
            if !self.opts.every_target && !holds(entry.cfg.as_ref())? {
                self.skipped.insert(name.clone());
                continue;
            }
            if self.stack.contains(name) {
                let chain = self.stack.join(" -> ");
                return Err(format!("dependency cycle detected: {chain} -> {name}"));
            }

            // Apply root `patch` if present; otherwise normalize relative paths inside Git deps (§5 rule 5).
            let (effective_spec, effective_base, is_patched_path) = if let Some(patched) = self.root_patches.get(name) {
                let is_p = matches!(patched, DepSpec::Path { .. });
                (patched.clone(), base_dir.to_path_buf(), is_p)
            } else {
                let norm = normalize_dep_for_parent(name, &entry.spec, base_dir, parent_git)?;
                (norm, base_dir.to_path_buf(), false)
            };
            if is_patched_path {
                self.patched_to_path.insert(name.clone());
            }

            // Check §5 resolution rules if `name` was already resolved.
            if let Some(prev) = self.resolved.get(name).cloned() {
                match reconcile_specs(
                    name,
                    &prev.effective_spec,
                    &prev.requester,
                    prev.from_root,
                    &effective_spec,
                    requester,
                    from_root,
                )? {
                    Reconcile::KeepExisting => continue,
                    Reconcile::ReplaceWithNew => {
                        // Fall through and re-fetch with the more specific ref (e.g. `*` yielded to tag).
                    }
                }
            }

            let mut dep = fetch_one(
                name,
                &effective_spec,
                &effective_base,
                requester,
                from_root,
                self.lock,
                self.mode,
                self.opts.offline,
            )?;

            let sub_manifest_path = dep.dir.join("vs.mod");
            let sub_manifest = if sub_manifest_path.is_file() {
                let m = Manifest::load(&sub_manifest_path)?;
                // §3.1: For non-path dependencies, key must match target manifest's `name`.
                if !matches!(effective_spec, DepSpec::Path { .. })
                    && let Some(info) = &m.module
                    && info.name != *name
                {
                    return Err(format!(
                        "dependency `{name}` (requested by `{requester}`) declares `name = \"{}\"` in its `vs.mod`; dependency keys must match the package's own `name`",
                        info.name
                    ));
                }
                if let Some(info) = &m.module
                    && let Some(req_v) = &info.vertex
                {
                    manifest::check_vertex_requirement(req_v, env!("CARGO_PKG_VERSION"))?;
                }
                Some(m)
            } else {
                None
            };

            if let Some(sub) = &sub_manifest {
                if let Some(pkg) = &sub.module {
                    dep.version = pkg.version.clone();
                    dep.is_macro = pkg.is_macro;
                }
                dep.link_libs = active_links(&sub.links)?;
                dep.direct_deps = sub.deps.keys().cloned().collect();
            }
            dep.manifest = sub_manifest.clone();

            let dep_dir = dep.dir.clone();
            let dep_git = dep.git_origin.clone();
            self.resolved.insert(name.clone(), dep);

            if let Some(sub) = &sub_manifest {
                self.stack.push(name.clone());
                self.walk_entries(&dep_dir, dep_git.as_ref(), name, false, &sub.deps)?;
                self.stack.pop();
            }
        }
        Ok(())
    }
}

/// §5 Rule 5: A relative `path` dependency inside a Git dependency resolves as
/// a subfolder of that same Git repository at the same commit. Paths escaping
/// the repository root are rejected.
fn normalize_dep_for_parent(
    name: &str,
    spec: &DepSpec,
    base_dir: &Path,
    parent_git: Option<&GitOrigin>,
) -> Result<DepSpec, String> {
    let DepSpec::Path { path } = spec else {
        return Ok(spec.clone());
    };
    let Some(pg) = parent_git else {
        return Ok(spec.clone());
    };
    let joined = base_dir.join(path);
    let norm = lexical_normalize(&joined);
    let rel = norm.strip_prefix(&pg.repo_root).map_err(|_| {
        format!(
            "path dependency `{name}` (`{path}`) inside git repo `{}` leaves the repository root",
            pg.url
        )
    })?;
    let rel_str = rel
        .components()
        .map(|c| c.as_os_str().to_string_lossy().into_owned())
        .collect::<Vec<_>>()
        .join("/");
    let dir = if rel_str.is_empty() {
        None
    } else {
        Some(spec::validate_subdir(&rel_str)?)
    };
    Ok(DepSpec::Git {
        url: pg.url.clone(),
        git_ref: GitRefSpec::Rev(pg.rev.clone()),
        dir,
    })
}

fn lexical_normalize(path: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for comp in path.components() {
        match comp {
            Component::CurDir => {}
            Component::ParentDir => {
                out.pop();
            }
            other => out.push(other),
        }
    }
    out
}

enum Reconcile {
    KeepExisting,
    ReplaceWithNew,
}

/// §5 Rules 1–4: Reconcile two requests for the same package name.
fn reconcile_specs(
    name: &str,
    prev: &DepSpec,
    prev_req: &str,
    prev_from_root: bool,
    new: &DepSpec,
    new_req: &str,
    new_from_root: bool,
) -> Result<Reconcile, String> {
    match (prev, new) {
        (DepSpec::Path { path: a }, DepSpec::Path { path: b }) => {
            if a == b {
                Ok(Reconcile::KeepExisting)
            } else if prev_from_root {
                Ok(Reconcile::KeepExisting)
            } else if new_from_root {
                Ok(Reconcile::ReplaceWithNew)
            } else {
                Err(format!(
                    "conflicting path sources for `{name}`:\n  `{prev_req}` asks for `{a}`\n  `{new_req}` asks for `{b}`\nadd `{name}` to `patch` in the root `vs.mod` to choose one"
                ))
            }
        }
        (
            DepSpec::Git { url: u1, git_ref: r1, dir: d1 },
            DepSpec::Git { url: u2, git_ref: r2, dir: d2 },
        ) => {
            // Rule 3 & 4: canonical URL + subdir must match.
            if spec::canonical_git_url(u1) != spec::canonical_git_url(u2) || d1 != d2 {
                return Err(format!(
                    "conflicting repositories for `{name}`:\n  `{prev_req}` asks for `{u1}`{}\n  `{new_req}` asks for `{u2}`{}\nadd `{name}` to `patch` in the root `vs.mod` to override",
                    d1.as_deref().map_or(String::new(), |d| format!(" (dir `{d}`)")),
                    d2.as_deref().map_or(String::new(), |d| format!(" (dir `{d}`)")),
                ));
            }
            if r1 == r2 {
                return Ok(Reconcile::KeepExisting);
            }
            // Rule 1: `"*"` means no preference; any explicit ref wins.
            if r1.is_default() && !r2.is_default() {
                return Ok(Reconcile::ReplaceWithNew);
            }
            if !r1.is_default() && r2.is_default() {
                return Ok(Reconcile::KeepExisting);
            }
            // Rule 2: Root wins over transitive dependencies.
            if prev_from_root && !new_from_root {
                return Ok(Reconcile::KeepExisting);
            }
            if new_from_root && !prev_from_root {
                return Ok(Reconcile::ReplaceWithNew);
            }
            // Two transitive dependencies want different refs and root didn't pin one.
            Err(format!(
                "conflicting refs for `{name}`:\n  `{prev_req}` wants {}\n  `{new_req}` wants {}\nadd `{name}` to `deps` in the root `vs.mod` to pick one",
                r1.describe(),
                r2.describe(),
            ))
        }
        _ => Err(format!(
            "conflicting sources for `{name}` (`{prev_req}` vs `{new_req}`); add `{name}` to `patch` in the root `vs.mod` to override"
        )),
    }
}

#[allow(clippy::too_many_arguments)]
fn fetch_one(
    name: &str,
    dep_spec: &DepSpec,
    base_dir: &Path,
    requester: &str,
    from_root: bool,
    existing_lock: Option<&Lockfile>,
    mode: &UpdateMode,
    offline: bool,
) -> Result<ResolvedDep, String> {
    match dep_spec {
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
                direct_deps: Vec::new(),
                features: Vec::new(),
                git_origin: None,
                effective_spec: dep_spec.clone(),
                requester: requester.to_string(),
                from_root,
            })
        }
        DepSpec::Git { url, git_ref, dir: subdir } => {
            let force_update = match mode {
                UpdateMode::All => true,
                UpdateMode::Named(list) => list.iter().any(|t| t == name),
                UpdateMode::Locked => false,
            };

            let canon_url = spec::canonical_git_url(url);
            let locked = if force_update && !git_ref.is_pinned_tag_or_rev() {
                None
            } else {
                existing_lock
                    .and_then(|l| l.find_by_name(name))
                    .and_then(|pkg| {
                        let parsed = pkg.parse_source()?;
                        if parsed.repo_url != canon_url || parsed.dir != *subdir {
                            return None;
                        }
                        let ref_matches = match git_ref {
                            GitRefSpec::Default => parsed.tag.is_none() && parsed.branch.is_none(),
                            GitRefSpec::Tag(t) => parsed.tag.as_deref() == Some(t.as_str()),
                            GitRefSpec::Branch(b) => parsed.branch.as_deref() == Some(b.as_str()),
                            GitRefSpec::TagOrBranch(r) => {
                                parsed.tag.as_deref() == Some(r.as_str())
                                    || parsed.branch.as_deref() == Some(r.as_str())
                            }
                            GitRefSpec::Rev(r) => parsed.rev.starts_with(r.as_str()),
                        };
                        ref_matches.then_some((pkg, parsed))
                    })
            };

            let (locked_rev, locked_tag, locked_branch) = match &locked {
                Some((_, p)) => (Some(p.rev.as_str()), p.tag.as_deref(), p.branch.as_deref()),
                None => (None, None, None),
            };

            let checkout = git::fetch_and_checkout(
                &canon_url,
                git_ref,
                locked_rev,
                locked_tag,
                locked_branch,
                force_update,
                offline,
            )?;

            let pkg_dir = match subdir {
                Some(sub) => {
                    let sub_dir = checkout.dir.join(sub);
                    if !sub_dir.is_dir() {
                        return Err(format!(
                            "git dependency `{name}` subfolder `{sub}` does not exist at commit {}",
                            checkout.rev
                        ));
                    }
                    // §3.2: Subdirectories must contain a `vs.mod`.
                    if !sub_dir.join("vs.mod").is_file() {
                        let parent_name = checkout
                            .dir
                            .join("vs.mod")
                            .is_file()
                            .then(|| Manifest::load(&checkout.dir.join("vs.mod")).ok())
                            .flatten()
                            .and_then(|m| m.module.map(|i| i.name))
                            .unwrap_or_else(|| name.to_string());
                        return Err(format!(
                            "subfolder `{sub}` has no `vs.mod` (it is a package inside `{parent_name}`, not a module of its own); add `{parent_name}` and import \"{parent_name}/{sub}\""
                        ));
                    }
                    sub_dir
                }
                None => checkout.dir.clone(),
            };

            let lib_root = manifest::find_lib_root(&pkg_dir)?;
            let checksum = sha256::hash_package_dir(&pkg_dir)?;

            if let Some((lpkg, _)) = &locked
                && locked_rev == Some(checkout.rev.as_str())
                && let Some(expected) = &lpkg.checksum
                && expected != &checksum
            {
                return Err(format!(
                    "checksum mismatch for `{name}` ({}):\n  vs.sum:  {expected}\n  actual:  {checksum}\nrun `vertex update {name}` if you intentionally updated the dependency",
                    checkout.rev
                ));
            }

            let source = lockfile::format_source(
                &canon_url,
                checkout.resolved_tag.as_deref(),
                checkout.resolved_branch.as_deref(),
                subdir.as_deref(),
                &checkout.rev,
            );
            let git_origin = Some(GitOrigin {
                url: canon_url,
                rev: checkout.rev,
                repo_root: checkout.dir,
            });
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
                direct_deps: Vec::new(),
                features: Vec::new(),
                git_origin,
                effective_spec: dep_spec.clone(),
                requester: requester.to_string(),
                from_root,
            })
        }
    }
}
