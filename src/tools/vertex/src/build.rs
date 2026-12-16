//! Invoking `vsc` and implementing `new`, `init`, `build`, `run`, `test`,
//! `add`, `remove`, `update`, and `clean`.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};

use crate::cfg::Cfg;
use crate::manifest::{self, DepSpec, Manifest, ModuleInfo, Program, Targets};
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
    manifest::validate_module_name(name)?;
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
            manifest::validate_module_name(n)?;
            n.to_string()
        }
        None => {
            let raw = cwd
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("app")
                .to_ascii_lowercase()
                .replace(' ', "-");
            manifest::validate_module_name(&raw)?;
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
        module: Some(ModuleInfo {
            name: name.to_string(),
            version: "0.1.0".to_string(),
            vertex: Some("0.1".to_string()),
            is_macro: false,
        }),
        workspace: None,
        options: Default::default(),
        features: Default::default(),
        dependencies: Default::default(),
        cfgs: Default::default(),
        links: Vec::new(),
        origin: None,
    };
    m.save(&dir.join("vs.mod"))?;

    // The root package's files sit next to `vs.mod`.
    let src_dir = dir;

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

fn profile_subdir(release: bool, gpu_check: bool) -> &'static str {
    match (release, gpu_check) {
        (true, true) => "release-gpu-check",
        (false, true) => "debug-gpu-check",
        (true, false) => "release",
        (false, false) => "debug",
    }
}

/// The features the command line asks for, set once by `main`.
static FEATURES: std::sync::OnceLock<resolve::FeatureRequest> = std::sync::OnceLock::new();

pub fn set_features(request: resolve::FeatureRequest) {
    let _ = FEATURES.set(request);
}

/// Resolves `m`'s dependencies for this build and turns features on: the
/// graph to build with, and the module's own features.
fn resolve_for_build(dir: &Path, m: &Manifest, lock_path: &Path) -> Result<(ResolvedGraph, Vec<String>), String> {
    let mut graph = resolve::resolve(dir, m, lock_path, UpdateMode::Locked, false)?;
    let features = resolve::activate(&mut graph, m, FEATURES.get().unwrap_or(&Default::default()))?;
    Ok((graph, features))
}

/// `--cfg feature="NAME"` for each feature.
fn feature_cfgs(features: &[String]) -> Vec<String> {
    features.iter().flat_map(|f| ["--cfg".to_string(), format!("feature=\"{f}\"")]).collect()
}

pub fn cmd_build(release: bool, gpu_check: bool) -> Result<(), String> {
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, m) = Manifest::find_from(&cwd)?;
    if let Some(ws) = &m.workspace
        && m.module.is_none()
    {
        for member in &ws.members {
            let mdir = dir.join(member);
            let mm = Manifest::load(&mdir.join("vs.mod"))?;
            build_module(&mdir, &mm, &dir.join("target"), &dir.join("vs.sum"), release, gpu_check, Build::All)?;
        }
        return Ok(());
    }
    let (target_root, lock_path) = target_and_lock_roots(&dir);
    build_module(&dir, &m, &target_root, &lock_path, release, gpu_check, Build::All)?;
    Ok(())
}

/// Which programs `build_module` builds.
#[derive(Clone, Copy)]
enum Build<'a> {
    All,
    /// Only the library and this program.
    Program(&'a Program),
}

/// The module's targets, warning when its code is in the older `src/`.
fn targets_of(dir: &Path, module: &ModuleInfo) -> Result<Targets, String> {
    let t = manifest::discover_targets(dir, &module.name);
    if t.in_src {
        eprintln!(
            "warning: `{}` keeps its code in `src/`; a module's root package is now the folder holding `vs.mod`: move the files in `src/` up next to it",
            dir.display()
        );
    }
    let mut names: Vec<&Program> = Vec::new();
    for p in &t.programs {
        if let Some(other) = names.iter().find(|o| o.name == p.name) {
            return Err(format!(
                "two programs would both be named `{}`: `{}` and `{}`; rename one of the folders",
                p.name,
                other.dir.display(),
                p.dir.display()
            ));
        }
        names.push(p);
    }
    if t.lib.is_none() && t.programs.is_empty() {
        return Err(format!("no `.vs` files next to `vs.mod` in `{}`", dir.display()));
    }
    Ok(t)
}

/// Builds the module's library and its programs (all of them, or one),
/// returning each program built with its binary.
fn build_module(
    dir: &Path,
    m: &Manifest,
    target_root: &Path,
    lock_path: &Path,
    release: bool,
    gpu_check: bool,
    which: Build<'_>,
) -> Result<Vec<(Program, PathBuf)>, String> {
    let module = m.module.as_ref().ok_or("`vs.mod` has no `module` line")?;
    let (graph, features) = resolve_for_build(dir, m, lock_path)?;
    let targets = targets_of(dir, module)?;
    let profile_dir = target_root.join(profile_subdir(release, gpu_check));
    fs::create_dir_all(&profile_dir)
        .map_err(|e| format!("could not create `{}`: {e}", profile_dir.display()))?;
    build_dependencies(&graph, &profile_dir, release)?;

    let programs: Vec<&Program> = match which {
        Build::All => targets.programs.iter().collect(),
        Build::Program(p) => vec![p],
    };
    let stem = manifest::binary_stem(&module.name);
    // The library: checked into metadata (`deps/<name>.vmeta`) when its
    // programs load it, as a dependency is; otherwise built in full.
    let mut lib_meta: Option<PathBuf> = None;
    if let Some(lib_src) = &targets.lib {
        // With a library, every program is a folder under it that imports it.
        let uses_lib = !programs.is_empty();
        let (out, emit) = if module.is_macro {
            (profile_dir.join(format!("{}-macros{}", stem.replace('-', "_"), std::env::consts::EXE_SUFFIX)), None)
        } else if uses_lib {
            (own_metadata(&profile_dir, &module.name), Some("metadata"))
        } else {
            (profile_dir.join(format!("lib{}.vlib", stem.replace('-', "_"))), None)
        };
        run_vsc(&VscInvocation {
            input: lib_src,
            crate_name: &module.name,
            crate_type: if module.is_macro { "proc-macro" } else { "lib" },
            output: &out,
            release,
            test: false,
            gpu_check,
            graph: &graph,
            deps_from: Some(&profile_dir),
            extra_extern: None,
            extra_is_macro: false,
            emit,
            features: &features,
        })?;
        if uses_lib {
            lib_meta = Some(out);
        }
    }

    let mut built = Vec::new();
    for p in programs {
        let out = profile_dir.join(if cfg!(windows) { format!("{}.exe", p.name) } else { p.name.clone() });
        let crate_name = if p.top { module.name.as_str() } else { p.name.as_str() };
        // A program is a crate named after its folder, so it can't share a
        // dependency's name (on a target that takes that dependency).
        if !p.top && graph.deps.iter().any(|d| d.name == p.name) {
            return Err(format!(
                "the program in `{}` is named `{}`, as a dependency is: rename its folder",
                p.dir.display(),
                p.name
            ));
        }
        run_vsc(&VscInvocation {
            input: &p.root,
            crate_name,
            crate_type: "bin",
            output: &out,
            release,
            test: false,
            gpu_check,
            graph: &graph,
            deps_from: Some(&profile_dir),
            extra_extern: lib_meta.as_deref().map(|meta| (module.name.as_str(), meta)),
            extra_is_macro: false,
            emit: None,
            features: &features,
        })?;
        built.push((p.clone(), out));
    }
    Ok(built)
}

/// Where a module's own library metadata goes, beside its dependencies'.
fn own_metadata(profile_dir: &Path, name: &str) -> PathBuf {
    let file_name = name.replace('%', "%25").replace('@', "%40").replace('/', "%2F");
    profile_dir.join("deps").join(format!("{file_name}.vmeta"))
}

/// `vertex run file.vs`, `vertex run [DIR]`: builds and runs one program.
pub fn cmd_run(file: Option<&str>, program_dir: Option<&str>, release: bool, gpu_check: bool, prog_args: &[String]) -> Result<ExitCode, String> {
    if let Some(path_str) = file {
        let path = PathBuf::from(path_str);
        if !path.is_file() {
            return Err(format!("file `{}` not found", path.display()));
        }
        let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or("main");
        // Each run gets its own directory: vsc names its object files after
        // the crate (`main.main.0.o`), so runs sharing one would overwrite each
        // other's objects and could link and run another program's code.
        let tmp_dir = std::env::temp_dir().join("vertex-run").join(std::process::id().to_string());
        fs::create_dir_all(&tmp_dir)
            .map_err(|e| format!("could not create `{}`: {e}", tmp_dir.display()))?;
        let out = tmp_dir.join(if cfg!(windows) { format!("{stem}.exe") } else { stem.to_string() });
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
            gpu_check,
            graph: &empty,
            deps_from: None,
            extra_extern: None,
            extra_is_macro: false,
            emit: None,
            features: &[],
        });
        if let Err(e) = compile_res {
            let _ = fs::remove_dir_all(&tmp_dir);
            return Err(e);
        }
        let code = run_binary(&out, prog_args, gpu_check);
        let _ = fs::remove_dir_all(&tmp_dir);
        return code;
    }

    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let at = match program_dir {
        Some(d) => cwd.join(d).canonicalize().map_err(|e| format!("folder `{d}` not found: {e}"))?,
        None => cwd.canonicalize().unwrap_or(cwd),
    };
    let (dir, m) = Manifest::find_from(&at)?;
    let module = m.module.as_ref().ok_or("`vs.mod` has no `module` line")?;
    let targets = targets_of(&dir, module)?;
    let program = pick_program(&dir, &targets, &at, program_dir.is_some())?;
    let (target_root, lock_path) = target_and_lock_roots(&dir);
    let built = build_module(&dir, &m, &target_root, &lock_path, release, gpu_check, Build::Program(&program))?;
    run_binary(&built[0].1, prog_args, gpu_check)
}

/// The program `vertex run` means: the one whose folder `at` is in, else
/// the root package if it's a program, else the only program.
fn pick_program(dir: &Path, targets: &Targets, at: &Path, named: bool) -> Result<Program, String> {
    let canon = |p: &Path| p.canonicalize().unwrap_or_else(|_| p.to_path_buf());
    let inside = targets
        .programs
        .iter()
        .filter(|p| at.starts_with(canon(&p.dir)))
        .max_by_key(|p| canon(&p.dir).components().count());
    if let Some(p) = inside {
        return Ok(p.clone());
    }
    let listing = || {
        targets
            .programs
            .iter()
            // `/` between folders on every system, as the `./` before them.
            .map(|p| format!("  vertex run ./{}", p.dir.strip_prefix(dir).unwrap_or(&p.dir).display().to_string().replace('\\', "/")))
            .collect::<Vec<_>>()
            .join("\n")
    };
    if named && canon(at) != canon(dir) {
        return Err(format!("`{}` isn't a program (`package main`) of this module; its programs are:\n{}", at.display(), listing()));
    }
    match targets.programs.as_slice() {
        [] => Err("this module has no program to run: it's a library (no folder says `package main`)".to_string()),
        [only] => Ok(only.clone()),
        [first, ..] if first.top => Ok(first.clone()),
        _ => Err(format!("this module has several programs; name one:\n{}", listing())),
    }
}

pub fn cmd_test(filters: &[String], release: bool, gpu_check: bool) -> Result<ExitCode, String> {
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, m) = Manifest::find_from(&cwd)?;
    if let Some(ws) = &m.workspace
        && m.module.is_none()
    {
        for member in &ws.members {
            let mdir = dir.join(member);
            let mm = Manifest::load(&mdir.join("vs.mod"))?;
            let code = test_module(&mdir, &mm, &dir.join("target"), &dir.join("vs.sum"), filters, release, gpu_check)?;
            if code != ExitCode::SUCCESS {
                return Ok(code);
            }
        }
        return Ok(ExitCode::SUCCESS);
    }
    let (target_root, lock_path) = target_and_lock_roots(&dir);
    test_module(&dir, &m, &target_root, &lock_path, filters, release, gpu_check)
}

fn test_module(
    dir: &Path,
    m: &Manifest,
    target_root: &Path,
    lock_path: &Path,
    filters: &[String],
    release: bool,
    gpu_check: bool,
) -> Result<ExitCode, String> {
    let module = m.module.as_ref().ok_or("`vs.mod` has no `module` line")?;
    let (graph, features) = resolve_for_build(dir, m, lock_path)?;
    let targets = targets_of(dir, module)?;
    let profile_dir = target_root.join(profile_subdir(release, gpu_check)).join("deps");
    fs::create_dir_all(&profile_dir)
        .map_err(|e| format!("could not create `{}`: {e}", profile_dir.display()))?;
    let base_dir = profile_dir.parent().unwrap_or(&profile_dir).to_path_buf();
    build_dependencies(&graph, &base_dir, release)?;

    let stem = manifest::binary_stem(&module.name);
    let unit_root = targets
        .lib
        .as_ref()
        .or(targets.programs.first().map(|p| &p.root))
        .ok_or_else(|| format!("no `.vs` files next to `vs.mod` in `{}`", dir.display()))?;

    let unit_bin = profile_dir.join(if cfg!(windows) {
        format!("{stem}-test.exe")
    } else {
        format!("{stem}-test")
    });
    run_vsc(&VscInvocation {
        input: unit_root,
        crate_name: &module.name,
        crate_type: "bin",
        output: &unit_bin,
        release,
        test: true,
        gpu_check,
        graph: &graph,
        deps_from: Some(&base_dir),
        extra_extern: None,
        extra_is_macro: false,
        emit: None,
        features: &features,
    })?;
    let code = run_binary(&unit_bin, filters, gpu_check)?;
    if code != ExitCode::SUCCESS {
        return Ok(code);
    }

    // `tests/` is one package, built once against the library. A macro
    // module's tests use its macros, as a Rust proc-macro crate's do: they
    // get the macro server, built first.
    if let (Some(lib_root), Some(test_root)) = (&targets.lib, &targets.tests) {
        let server = if module.is_macro {
            let out = base_dir.join(format!("{}-macros{}", stem.replace('-', "_"), std::env::consts::EXE_SUFFIX));
            run_vsc(&VscInvocation {
                input: lib_root,
                crate_name: &module.name,
                crate_type: "proc-macro",
                output: &out,
                release,
                test: false,
                gpu_check,
                graph: &graph,
                deps_from: Some(&base_dir),
                extra_extern: None,
                extra_is_macro: false,
                emit: None,
                features: &features,
            })?;
            Some(out)
        } else {
            None
        };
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
            gpu_check,
            graph: &graph,
            deps_from: Some(&base_dir),
            extra_extern: Some((&module.name, server.as_deref().unwrap_or(lib_root))),
            extra_is_macro: server.is_some(),
            emit: None,
            features: &features,
        })?;
        let code = run_binary(&test_bin, filters, gpu_check)?;
        if code != ExitCode::SUCCESS {
            return Ok(code);
        }
    }

    Ok(ExitCode::SUCCESS)
}

/// Requires `name` from `spec`, on every target or only where `cfg` holds.
pub fn cmd_add(name: &str, spec: DepSpec, cfg: Option<Cfg>, options: manifest::DepOptions) -> Result<(), String> {
    manifest::validate_module_name(name)?;
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, mut m) = Manifest::find_from(&cwd)?;
    m.dependencies.insert(name.to_string(), spec);
    if options.is_plain() {
        m.options.remove(name);
    } else {
        m.options.insert(name.to_string(), options);
    }
    match cfg {
        Some(c) => m.cfgs.insert(name.to_string(), c),
        None => m.cfgs.remove(name),
    };

    // Validate and resolve before writing vs.mod so broken specs don't corrupt it.
    let (_, lock_path) = target_and_lock_roots(&dir);
    let _graph = resolve::resolve(&dir, &m, &lock_path, UpdateMode::One(name.to_string()), true)?;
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
    m.cfgs.remove(name);
    m.options.remove(name);
    m.save(&dir.join("vs.mod"))?;
    let (_, lock_path) = target_and_lock_roots(&dir);
    let _ = resolve::resolve(&dir, &m, &lock_path, UpdateMode::Locked, true)?;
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
    let graph = resolve::resolve(&dir, &m, &lock_path, mode, true)?;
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
    // A `type macro` module is a program the compiler runs.
    if dep.is_macro {
        return profile_dir.join("deps").join(format!("{file_name}-macros{}", std::env::consts::EXE_SUFFIX));
    }
    profile_dir.join("deps").join(format!("{file_name}.vmeta"))
}

/// The flag that hands `dep` to the compiler: `--extern` for a library,
/// `--proc-macro` for a module of procedural macros.
fn dep_flag(dep: &ResolvedDep, location: &Path) -> [String; 2] {
    let flag = if dep.is_macro { "--proc-macro" } else { "--extern" };
    [flag.to_string(), format!("{}={}", dep.name, location.display())]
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
        key.update(dep.features.join(",").as_bytes());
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
        let root = &dep.lib_root;
        let mut cmd = Command::new(&vsc);
        cmd.arg("--module-name").arg(&dep.name);
        if dep.is_macro {
            cmd.arg("--module-type").arg("proc-macro");
        } else {
            cmd.arg("--module-type").arg("lib");
            cmd.arg("--emit=metadata");
        }
        if release {
            cmd.arg("-O");
        }
        cmd.args(feature_cfgs(&dep.features));
        // Only what the dependency itself depends on, directly or not: any
        // other package could import this one, which isn't an extern here.
        for other in dependency_closure(graph, dep)? {
            cmd.args(dep_flag(other, &dep_metadata(profile_dir, other)));
        }
        cmd.arg("-o").arg(dep_metadata(profile_dir, dep));
        cmd.arg(root);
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
    gpu_check: bool,
    graph: &'a ResolvedGraph,
    /// The profile folder holding the dependencies' metadata.
    deps_from: Option<&'a Path>,
    extra_extern: Option<(&'a str, &'a Path)>,
    /// Whether `extra_extern` is a macro server, passed as `--proc-macro`.
    extra_is_macro: bool,
    /// `--emit` kinds, when not the default.
    emit: Option<&'a str>,
    /// The module's features that are on.
    features: &'a [String],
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
    if inv.gpu_check {
        cmd.arg("-Z").arg("gpu-check");
    }
    if let Some(emit) = inv.emit {
        cmd.arg(format!("--emit={emit}"));
    }
    cmd.args(feature_cfgs(inv.features));
    for dep in &inv.graph.deps {
        let location = match inv.deps_from {
            Some(dir) => dep_metadata(dir, dep),
            None => dep.lib_root.clone(),
        };
        cmd.args(dep_flag(dep, &location));
    }
    if let Some((name, path)) = inv.extra_extern {
        let flag = if inv.extra_is_macro { "--proc-macro" } else { "--extern" };
        cmd.arg(flag).arg(format!("{name}={}", path.display()));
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

fn run_binary(bin: &Path, args: &[String], gpu_check: bool) -> Result<ExitCode, String> {
    let mut cmd = Command::new(bin);
    cmd.args(args);
    if gpu_check {
        cmd.env("VERTEX_GPU", "cpu").env("VERTEX_GPU_CHECK", "1");
    }
    let status = cmd
        .status()
        .map_err(|e| format!("failed to run `{}`: {e}", bin.display()))?;
    match status.code() {
        Some(0) => Ok(ExitCode::SUCCESS),
        Some(c) => Ok(ExitCode::from((c & 0xff) as u8)),
        None => Ok(ExitCode::from(1)),
    }
}
