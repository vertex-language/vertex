//! Invoking `vsc` and implementing `new`, `init`, `build`, `run`, `test`,
//! `add`, `remove`, `update`, and `clean`.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};

use crate::manifest::{self, DepSpec, Manifest, PackageInfo};
use crate::resolve::{self, ResolvedDep, ResolvedGraph, UpdateMode};

pub fn find_vsc() -> PathBuf {
    if let Ok(v) = std::env::var("VSC")
        && !v.is_empty()
    {
        return PathBuf::from(v);
    }
    if let Ok(exe) = std::env::current_exe() {
        let name = if cfg!(windows) { "vsc.exe" } else { "vsc" };
        let sibling = exe.with_file_name(name);
        if sibling.is_file() {
            return sibling;
        }
    }
    PathBuf::from("vsc")
}

/// Finds the workspace root (an ancestor with `[workspace]`), if any.
fn find_workspace_root(pkg_dir: &Path) -> Option<PathBuf> {
    let mut cur = pkg_dir.parent()?.to_path_buf();
    loop {
        let candidate = cur.join("vs.mod");
        if candidate.is_file()
            && let Ok(m) = Manifest::load(&candidate)
            && m.workspace.is_some()
        {
            return Some(cur);
        }
        if !cur.pop() {
            return None;
        }
    }
}

fn target_and_lock_roots(pkg_dir: &Path) -> (PathBuf, PathBuf) {
    let shared = find_workspace_root(pkg_dir).unwrap_or_else(|| pkg_dir.to_path_buf());
    (shared.join("target"), shared.join("vs.sum"))
}

pub fn cmd_new(name: &str, lib: bool) -> Result<(), String> {
    manifest::validate_package_name(name)?;
    let dir_name = manifest::binary_stem(name);
    let dir = PathBuf::from(dir_name);
    if dir.exists() {
        return Err(format!("destination `{}` already exists", dir.display()));
    }
    fs::create_dir_all(&dir)
        .map_err(|e| format!("could not create `{}`: {e}", dir.display()))?;
    scaffold_project(&dir, name, lib)?;
    let kind = if lib { "library" } else { "application" };
    println!("Created {kind} module `{name}` in `{}`", dir.display());
    Ok(())
}

pub fn cmd_init(lib: bool, explicit_name: Option<&str>) -> Result<(), String> {
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    if cwd.join("vs.mod").exists() {
        return Err("`vs.mod` already exists in this directory".to_string());
    }
    let name = match explicit_name {
        Some(n) => {
            manifest::validate_package_name(n)?;
            n.to_string()
        }
        None => {
            let raw = cwd
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("app")
                .to_ascii_lowercase()
                .replace(' ', "-");
            manifest::validate_package_name(&raw)?;
            raw
        }
    };
    scaffold_project(&cwd, &name, lib)?;
    let kind = if lib { "library" } else { "application" };
    println!("Initialized {kind} module `{name}`");
    Ok(())
}

fn scaffold_project(dir: &Path, name: &str, lib: bool) -> Result<(), String> {
    let m = Manifest {
        package: Some(PackageInfo {
            name: name.to_string(),
            version: "0.1.0".to_string(),
            vertex: Some("0.1".to_string()),
        }),
        workspace: None,
        dependencies: Default::default(),
        link_libs: Vec::new(),
    };
    m.save(&dir.join("vs.mod"))?;

    let src_dir = dir.join("src");
    fs::create_dir_all(&src_dir)
        .map_err(|e| format!("could not create `{}`: {e}", src_dir.display()))?;

    let pkg_ident = manifest::package_ident(name);
    if lib {
        let lib_file = src_dir.join(format!("{pkg_ident}.vs"));
        if !lib_file.exists() {
            let content = format!(
                "package {pkg_ident}\n\n\
                 public func add(a: int64, b: int64) -> int64 {{\n\
                     a + b\n\
                 }}\n\n\
                 @test\n\
                 func addsNumbers() {{\n\
                     assertEq(add(2, 3), 5)\n\
                 }}\n"
            );
            fs::write(&lib_file, content)
                .map_err(|e| format!("could not write `{}`: {e}", lib_file.display()))?;
        }
    } else {
        let main_file = src_dir.join("main.vs");
        if !main_file.exists() {
            let content = "package main\n\nfunc main() {\n    println(\"hello, vertex\")\n}\n";
            fs::write(&main_file, content)
                .map_err(|e| format!("could not write `{}`: {e}", main_file.display()))?;
        }
    }

    let gitignore = dir.join(".gitignore");
    if !gitignore.exists() {
        fs::write(&gitignore, "/target\n")
            .map_err(|e| format!("could not write `{}`: {e}", gitignore.display()))?;
    }
    Ok(())
}

pub fn cmd_build(release: bool) -> Result<(), String> {
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, m) = Manifest::find_from(&cwd)?;
    if let Some(ws) = &m.workspace
        && m.package.is_none()
    {
        for member in &ws.members {
            let mdir = dir.join(member);
            let mm = Manifest::load(&mdir.join("vs.mod"))?;
            build_package(&mdir, &mm, &dir.join("target"), &dir.join("vs.sum"), release)?;
        }
        return Ok(());
    }
    let (target_root, lock_path) = target_and_lock_roots(&dir);
    build_package(&dir, &m, &target_root, &lock_path, release)?;
    Ok(())
}

fn build_package(
    dir: &Path,
    m: &Manifest,
    target_root: &Path,
    lock_path: &Path,
    release: bool,
) -> Result<Option<PathBuf>, String> {
    let pkg = m
        .package
        .as_ref()
        .ok_or("manifest has no `[module]` section")?;
    let graph = resolve::resolve(dir, m, lock_path, UpdateMode::Locked)?;
    let targets = manifest::discover_targets(dir);
    let profile_dir = target_root.join(if release { "release" } else { "debug" });
    fs::create_dir_all(&profile_dir)
        .map_err(|e| format!("could not create `{}`: {e}", profile_dir.display()))?;
    build_dependencies(&graph, &profile_dir, release)?;

    let stem = manifest::binary_stem(&pkg.name);
    if let Some(bin_src) = &targets.bin {
        let out_name = if cfg!(windows) { format!("{stem}.exe") } else { stem.to_string() };
        let out = profile_dir.join(out_name);
        run_vsc(
            &VscInvocation {
                input: bin_src,
                crate_name: &pkg.name,
                crate_type: "bin",
                output: &out,
                release,
                test: false,
                graph: &graph,
                deps_from: Some(&profile_dir),
                extra_extern: None,
            },
        )?;
        return Ok(Some(out));
    }

    if let Some(lib_src) = &targets.lib {
        let out = profile_dir.join(format!("lib{}.vlib", stem.replace('-', "_")));
        run_vsc(
            &VscInvocation {
                input: lib_src,
                crate_name: &pkg.name,
                crate_type: "lib",
                output: &out,
                release,
                test: false,
                graph: &graph,
                deps_from: Some(&profile_dir),
                extra_extern: None,
            },
        )?;
        return Ok(None);
    }

    Err(format!(
        "no `.vs` files in `src/` or next to `vs.mod` in `{}`",
        dir.display()
    ))
}

pub fn cmd_run(file: Option<&str>, release: bool, prog_args: &[String]) -> Result<ExitCode, String> {
    if let Some(path_str) = file {
        let path = PathBuf::from(path_str);
        if !path.is_file() {
            return Err(format!("file `{}` not found", path.display()));
        }
        let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or("main");
        let tmp_dir = std::env::temp_dir().join("vertex-run");
        fs::create_dir_all(&tmp_dir)
            .map_err(|e| format!("could not create `{}`: {e}", tmp_dir.display()))?;
        let out_name = format!("{stem}-{}", std::process::id());
        let out = tmp_dir.join(if cfg!(windows) { format!("{out_name}.exe") } else { out_name });
        let empty = ResolvedGraph {
            deps: Vec::new(),
            all_link_libs: Vec::new(),
        };
        let compile_res = run_vsc(&VscInvocation {
            input: &path,
            crate_name: stem,
            crate_type: "bin",
            output: &out,
            release,
            test: false,
            graph: &empty,
            deps_from: None,
            extra_extern: None,
        });
        if let Err(e) = compile_res {
            let _ = fs::remove_file(&out);
            return Err(e);
        }
        let code = run_binary(&out, prog_args);
        let _ = fs::remove_file(&out);
        return code;
    }

    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, m) = Manifest::find_from(&cwd)?;
    let (target_root, lock_path) = target_and_lock_roots(&dir);
    let bin = build_package(&dir, &m, &target_root, &lock_path, release)?
        .ok_or("cannot run a library: only a module whose root package is `package main` is a program")?;
    run_binary(&bin, prog_args)
}

pub fn cmd_test(filters: &[String], release: bool) -> Result<ExitCode, String> {
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, m) = Manifest::find_from(&cwd)?;
    if let Some(ws) = &m.workspace
        && m.package.is_none()
    {
        for member in &ws.members {
            let mdir = dir.join(member);
            let mm = Manifest::load(&mdir.join("vs.mod"))?;
            let code = test_package(&mdir, &mm, &dir.join("target"), &dir.join("vs.sum"), filters, release)?;
            if code != ExitCode::SUCCESS {
                return Ok(code);
            }
        }
        return Ok(ExitCode::SUCCESS);
    }
    let (target_root, lock_path) = target_and_lock_roots(&dir);
    test_package(&dir, &m, &target_root, &lock_path, filters, release)
}

fn test_package(
    dir: &Path,
    m: &Manifest,
    target_root: &Path,
    lock_path: &Path,
    filters: &[String],
    release: bool,
) -> Result<ExitCode, String> {
    let pkg = m
        .package
        .as_ref()
        .ok_or("manifest has no `[module]` section")?;
    let graph = resolve::resolve(dir, m, lock_path, UpdateMode::Locked)?;
    let targets = manifest::discover_targets(dir);
    let profile_dir = target_root.join(if release { "release" } else { "debug" }).join("deps");
    fs::create_dir_all(&profile_dir)
        .map_err(|e| format!("could not create `{}`: {e}", profile_dir.display()))?;
    let base_dir = profile_dir.parent().unwrap_or(&profile_dir).to_path_buf();
    build_dependencies(&graph, &base_dir, release)?;

    let stem = manifest::binary_stem(&pkg.name);
    let unit_root = targets
        .lib
        .as_ref()
        .or(targets.bin.as_ref())
        .ok_or_else(|| format!("no `.vs` files in `src/` or next to `vs.mod` in `{}`", dir.display()))?;

    let unit_bin = profile_dir.join(if cfg!(windows) {
        format!("{stem}-test.exe")
    } else {
        format!("{stem}-test")
    });
    run_vsc(&VscInvocation {
        input: unit_root,
        crate_name: &pkg.name,
        crate_type: "bin",
        output: &unit_bin,
        release,
        test: true,
        graph: &graph,
        deps_from: Some(&base_dir),
        extra_extern: None,
    })?;
    let code = run_binary(&unit_bin, filters)?;
    if code != ExitCode::SUCCESS {
        return Ok(code);
    }

    // `tests/` is one package, built once against the library.
    if let (Some(lib_root), Some(test_root)) = (&targets.lib, &targets.tests) {
        let tests_dir = test_root.parent().unwrap_or(dir);
        let tname = manifest::folder_package(tests_dir).unwrap_or_else(|| "tests".to_string());
        let test_bin = profile_dir.join(if cfg!(windows) { format!("{stem}-it.exe") } else { format!("{stem}-it") });
        run_vsc(&VscInvocation {
            input: test_root,
            crate_name: &tname,
            crate_type: "bin",
            output: &test_bin,
            release,
            test: true,
            graph: &graph,
            deps_from: Some(&base_dir),
            extra_extern: Some((&pkg.name, lib_root)),
        })?;
        let code = run_binary(&test_bin, filters)?;
        if code != ExitCode::SUCCESS {
            return Ok(code);
        }
    }

    Ok(ExitCode::SUCCESS)
}

pub fn cmd_add(name: &str, spec: DepSpec) -> Result<(), String> {
    manifest::validate_package_name(name)?;
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, mut m) = Manifest::find_from(&cwd)?;
    m.dependencies.insert(name.to_string(), spec);

    // Validate and resolve before writing vs.mod so broken specs don't corrupt it.
    let (_, lock_path) = target_and_lock_roots(&dir);
    let _graph = resolve::resolve(&dir, &m, &lock_path, UpdateMode::One(name.to_string()))?;
    m.save(&dir.join("vs.mod"))?;
    println!("Added `{name}` to `vs.mod`");
    Ok(())
}

pub fn cmd_remove(name: &str) -> Result<(), String> {
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, mut m) = Manifest::find_from(&cwd)?;
    if m.dependencies.remove(name).is_none() {
        return Err(format!("dependency `{name}` not found in `vs.mod`"));
    }
    m.save(&dir.join("vs.mod"))?;
    let (_, lock_path) = target_and_lock_roots(&dir);
    let _ = resolve::resolve(&dir, &m, &lock_path, UpdateMode::Locked)?;
    println!("Removed `{name}` from `vs.mod`");
    Ok(())
}

pub fn cmd_update(name: Option<&str>) -> Result<(), String> {
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, m) = Manifest::find_from(&cwd)?;
    let (_, lock_path) = target_and_lock_roots(&dir);
    let mode = match name {
        Some(n) => UpdateMode::One(n.to_string()),
        None => UpdateMode::All,
    };
    let graph = resolve::resolve(&dir, &m, &lock_path, mode)?;
    println!("Updated {} dependencies in `vs.sum`", graph.deps.len());
    Ok(())
}

pub fn cmd_clean() -> Result<(), String> {
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, _) = Manifest::find_from(&cwd)?;
    let (target_root, _) = target_and_lock_roots(&dir);
    if target_root.exists() {
        fs::remove_dir_all(&target_root)
            .map_err(|e| format!("could not remove `{}`: {e}", target_root.display()))?;
    }
    Ok(())
}

/// Where a dependency's metadata is written.
fn dep_metadata(profile_dir: &Path, dep: &ResolvedDep) -> PathBuf {
    // Scoped names (`@acme/web`) hold `/`: escape them into one file name.
    let file_name = dep.name.replace('%', "%25").replace('@', "%40").replace('/', "%2F");
    profile_dir.join("deps").join(format!("{file_name}.vmeta"))
}

/// Builds each dependency once, as its own crate, into metadata
/// (`deps/<name>.vmeta`), as cargo builds each dependency's `.rmeta`.
///
/// That build checks the dependency's bodies, and crates using it load its
/// metadata instead of parsing it again. Dependencies are built in order,
/// each against the metadata of those it depends on; a stamp records the
/// sources and compiler they were built with, so later builds skip them
/// until either changes.
fn build_dependencies(graph: &ResolvedGraph, profile_dir: &Path, release: bool) -> Result<(), String> {
    if graph.deps.is_empty() {
        return Ok(());
    }
    let vsc = find_vsc();
    let mut key = crate::sha256::Sha256::new();
    key.update(if release { b"release" } else { b"debug" });
    if let Ok(meta) = fs::metadata(&vsc) {
        let mtime = meta.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok());
        key.update(format!("{}:{}:{:?}", vsc.display(), meta.len(), mtime).as_bytes());
    }
    for dep in &graph.deps {
        key.update(dep.name.as_bytes());
        key.update(crate::sha256::hash_package_dir(&dep.dir)?.as_bytes());
    }
    let stamp = crate::sha256::hex(&key.finalize());

    let deps_dir = profile_dir.join("deps");
    fs::create_dir_all(&deps_dir).map_err(|e| format!("could not create `{}`: {e}", deps_dir.display()))?;
    let stamp_path = deps_dir.join("stamp");
    if fs::read_to_string(&stamp_path).is_ok_and(|s| s == stamp)
        && graph.deps.iter().all(|d| dep_metadata(profile_dir, d).is_file())
    {
        return Ok(());
    }
    let _ = fs::remove_file(&stamp_path);
    for dep in build_order(graph)? {
        let root = manifest::discover_targets(&dep.dir)
            .lib
            .ok_or_else(|| format!("dependency `{}` has no library in `{}`", dep.name, dep.dir.display()))?;
        let mut cmd = Command::new(&vsc);
        cmd.arg("--module-name").arg(&dep.name);
        cmd.arg("--module-type").arg("lib");
        cmd.arg("--emit=metadata");
        if release {
            cmd.arg("-O");
        }
        // Only what the dependency itself depends on, directly or not: any
        // other package could import this one, which isn't an extern here.
        for other in dependency_closure(graph, dep)? {
            cmd.arg("--extern").arg(format!("{}={}", other.name, dep_metadata(profile_dir, other).display()));
        }
        cmd.arg("-o").arg(dep_metadata(profile_dir, dep));
        cmd.arg(&root);
        let status = cmd.status().map_err(|e| format!("failed to run `{}`: {e}", vsc.display()))?;
        if !status.success() {
            return Err(format!("dependency `{}` failed to compile", dep.name));
        }
    }
    fs::write(&stamp_path, &stamp).map_err(|e| format!("could not write `{}`: {e}", stamp_path.display()))?;
    Ok(())
}

/// The dependencies, each after every dependency it has.
fn build_order(graph: &ResolvedGraph) -> Result<Vec<&ResolvedDep>, String> {
    let mut order: Vec<&ResolvedDep> = Vec::new();
    while order.len() < graph.deps.len() {
        let before = order.len();
        for dep in &graph.deps {
            if order.iter().any(|d| d.name == dep.name) {
                continue;
            }
            let needs = dependency_closure(graph, dep)?;
            if needs.iter().all(|n| order.iter().any(|d| d.name == n.name)) {
                order.push(dep);
            }
        }
        if order.len() == before {
            return Err("dependencies depend on each other in a cycle".to_string());
        }
    }
    Ok(order)
}

/// The packages in `graph` that `dep` depends on, directly or through
/// others, from their `vs.mod` files. A package without one has none.
fn dependency_closure<'g>(graph: &'g ResolvedGraph, dep: &ResolvedDep) -> Result<Vec<&'g ResolvedDep>, String> {
    let mut seen: Vec<&ResolvedDep> = Vec::new();
    let mut stack = vec![dep.dir.clone()];
    while let Some(dir) = stack.pop() {
        let manifest_path = dir.join("vs.mod");
        if !manifest_path.is_file() {
            continue;
        }
        for name in Manifest::load(&manifest_path)?.dependencies.keys() {
            let Some(found) = graph.deps.iter().find(|d| &d.name == name) else { continue };
            if found.name != dep.name && !seen.iter().any(|d| d.name == found.name) {
                seen.push(found);
                stack.push(found.dir.clone());
            }
        }
    }
    Ok(seen)
}

struct VscInvocation<'a> {
    input: &'a Path,
    crate_name: &'a str,
    crate_type: &'a str,
    output: &'a Path,
    release: bool,
    test: bool,
    graph: &'a ResolvedGraph,
    /// The profile folder holding the dependencies' metadata.
    deps_from: Option<&'a Path>,
    extra_extern: Option<(&'a str, &'a Path)>,
}

fn run_vsc(inv: &VscInvocation<'_>) -> Result<(), String> {
    let vsc = find_vsc();
    let mut cmd = Command::new(&vsc);
    cmd.arg("--module-name").arg(inv.crate_name);
    cmd.arg("--module-type").arg(inv.crate_type);
    if inv.release {
        cmd.arg("-O");
    }
    if inv.test {
        cmd.arg("--test");
    }
    for dep in &inv.graph.deps {
        let location = match inv.deps_from {
            Some(dir) => dep_metadata(dir, dep),
            None => dep.lib_root.clone(),
        };
        cmd.arg("--extern").arg(format!("{}={}", dep.name, location.display()));
    }
    if let Some((name, path)) = inv.extra_extern {
        cmd.arg("--extern").arg(format!("{name}={}", path.display()));
    }
    for lib in &inv.graph.all_link_libs {
        cmd.arg("-l").arg(lib);
    }
    cmd.arg("-o").arg(inv.output);
    cmd.arg(inv.input);

    let status = cmd
        .status()
        .map_err(|e| format!("failed to run `{}`: {e}", vsc.display()))?;
    if !status.success() {
        return Err(format!("compilation failed (vsc exited with {status})"));
    }
    Ok(())
}

fn run_binary(bin: &Path, args: &[String]) -> Result<ExitCode, String> {
    let status = Command::new(bin)
        .args(args)
        .status()
        .map_err(|e| format!("failed to run `{}`: {e}", bin.display()))?;
    match status.code() {
        Some(0) => Ok(ExitCode::SUCCESS),
        Some(c) => Ok(ExitCode::from((c & 0xff) as u8)),
        None => Ok(ExitCode::from(1)),
    }
}
