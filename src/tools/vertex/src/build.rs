//! Invoking `vsc` and implementing `new`, `init`, `build`, `run`, `test`,
//! `add`, `remove`, `update`, `sync`, `tree`, and `clean`.

use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};
use std::sync::OnceLock;

use crate::cfg::Cfg;
use crate::git;
use crate::manifest::{self, DepOptions, DepSpec, GitRefSpec, Manifest, ModuleInfo, Program, Targets};
use crate::resolve::{self, FeatureRequest, ResolveOptions, ResolvedDep, ResolvedGraph, UpdateMode};
use crate::spec;

#[derive(Clone, Debug, Default)]
pub struct GlobalFlags {
    pub features: FeatureRequest,
    pub locked: bool,
    pub offline: bool,
}

static FLAGS: OnceLock<GlobalFlags> = OnceLock::new();

pub fn set_flags(flags: GlobalFlags) {
    let _ = FLAGS.set(flags);
}

fn flags() -> GlobalFlags {
    FLAGS.get().cloned().unwrap_or_default()
}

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

/// Finds the workspace root (an ancestor with `workspace { ... }`), if any.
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

pub fn cmd_new(name: &str, lib: bool, is_macro: bool) -> Result<(), String> {
    manifest::validate_module_name(name)?;
    let dir_name = manifest::binary_stem(name);
    let dir = PathBuf::from(dir_name);
    if dir.exists() {
        return Err(format!("destination `{}` already exists", dir.display()));
    }
    fs::create_dir_all(&dir)
        .map_err(|e| format!("could not create `{}`: {e}", dir.display()))?;
    scaffold_project(&dir, name, lib || is_macro, is_macro)?;
    let kind = if is_macro {
        "macro"
    } else if lib {
        "library"
    } else {
        "application"
    };
    println!("Created {kind} module `{name}` in `{}`", dir.display());
    Ok(())
}

pub fn cmd_init(lib: bool, is_macro: bool, explicit_name: Option<&str>) -> Result<(), String> {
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
    scaffold_project(&cwd, &name, lib || is_macro, is_macro)?;
    let kind = if is_macro {
        "macro"
    } else if lib {
        "library"
    } else {
        "application"
    };
    println!("Initialized {kind} module `{name}`");
    Ok(())
}

fn scaffold_project(dir: &Path, name: &str, lib: bool, is_macro: bool) -> Result<(), String> {
    let m = Manifest {
        module: Some(ModuleInfo {
            name: name.to_string(),
            version: "0.1.0".to_string(),
            // This toolchain's `X.Y`: older ones may not parse what is written with it.
            vertex: Some(concat!(env!("CARGO_PKG_VERSION_MAJOR"), ".", env!("CARGO_PKG_VERSION_MINOR")).to_string()),
            is_macro,
            license: None,
            description: None,
            repository: None,
        }),
        workspace: None,
        deps: Default::default(),
        dev_deps: Default::default(),
        patches: Default::default(),
        links: Vec::new(),
        features: Default::default(),
        origin_text: None,
    };
    m.save(&dir.join("vs.mod"))?;

    let pkg_ident = manifest::package_ident(name);
    if lib {
        let lib_file = dir.join(format!("{pkg_ident}.vs"));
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
        let main_file = dir.join("main.vs");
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

fn check_module_version(m: &Manifest) -> Result<(), String> {
    if let Some(info) = &m.module
        && let Some(req) = &info.vertex
    {
        manifest::check_vertex_requirement(req, env!("CARGO_PKG_VERSION"))?;
    }
    Ok(())
}

fn resolve_for_build(
    dir: &Path,
    m: &Manifest,
    lock_path: &Path,
    include_dev: bool,
) -> Result<(ResolvedGraph, Vec<String>), String> {
    check_module_version(m)?;
    let f = flags();
    let opts = ResolveOptions {
        every_target: false,
        include_dev,
        locked: f.locked,
        offline: f.offline,
    };
    let mut graph = resolve::resolve(dir, m, lock_path, UpdateMode::Locked, opts)?;
    let features = resolve::activate(&mut graph, m, &f.features, include_dev)?;
    Ok((graph, features))
}

fn feature_cfgs(features: &[String]) -> Vec<String> {
    features
        .iter()
        .flat_map(|f| ["--cfg".to_string(), format!("feature=\"{f}\"")])
        .collect()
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

#[derive(Clone, Copy)]
enum Build<'a> {
    All,
    Program(&'a Program),
}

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

fn build_module(
    dir: &Path,
    m: &Manifest,
    target_root: &Path,
    lock_path: &Path,
    release: bool,
    gpu_check: bool,
    which: Build<'_>,
) -> Result<Vec<(Program, PathBuf)>, String> {
    let module = m.module.as_ref().ok_or("`vs.mod` has no `name` property")?;
    let (graph, features) = resolve_for_build(dir, m, lock_path, false)?;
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
    let lib_meta = if let Some(lib_root) = &targets.lib {
        let out = if module.is_macro {
            profile_dir.join(format!("{}-macros{}", stem.replace('-', "_"), std::env::consts::EXE_SUFFIX))
        } else {
            profile_dir.join(format!("{}.vmeta", stem.replace('-', "_")))
        };
        run_vsc(&VscInvocation {
            input: lib_root,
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
            emit: if module.is_macro { None } else { Some("metadata") },
            features: &features,
        })?;
        Some(out)
    } else {
        None
    };

    let mut built = Vec::new();
    for prog in programs {
        let bin = profile_dir.join(if cfg!(windows) {
            format!("{}.exe", prog.name)
        } else {
            prog.name.clone()
        });
        let extra = if prog.top {
            None
        } else {
            lib_meta.as_deref().map(|p| (module.name.as_str(), p))
        };
        run_vsc(&VscInvocation {
            input: &prog.root,
            crate_name: &prog.name,
            crate_type: "bin",
            output: &bin,
            release,
            test: false,
            gpu_check,
            graph: &graph,
            deps_from: Some(&profile_dir),
            extra_extern: extra,
            extra_is_macro: module.is_macro,
            emit: None,
            features: &features,
        })?;
        built.push((prog.clone(), bin));
    }
    Ok(built)
}

pub fn cmd_run(
    file: Option<&str>,
    program_dir: Option<&str>,
    release: bool,
    gpu_check: bool,
    args: &[String],
) -> Result<ExitCode, String> {
    if let Some(f) = file {
        let path = PathBuf::from(f);
        if !path.is_file() {
            return Err(format!("file `{f}` does not exist"));
        }
        let stem = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("main")
            .replace('-', "_");
        // Each run gets its own directory: vsc names its object files after
        // the crate (`main.main.0.o`), so parallel runs sharing temp_dir would
        // overwrite each other's objects.
        let tmp_dir = std::env::temp_dir()
            .join("vertex-run")
            .join(std::process::id().to_string());
        fs::create_dir_all(&tmp_dir)
            .map_err(|e| format!("could not create `{}`: {e}", tmp_dir.display()))?;
        let tmp = tmp_dir.join(format!("{stem}{}", std::env::consts::EXE_SUFFIX));
        let empty = ResolvedGraph { deps: Vec::new(), all_link_libs: Vec::new() };
        let compile_res = run_vsc(&VscInvocation {
            input: &path,
            crate_name: &stem,
            crate_type: "bin",
            output: &tmp,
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
        let code = run_binary(&tmp, args, gpu_check);
        let _ = fs::remove_dir_all(&tmp_dir);
        return code;
    }

    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let at = match program_dir {
        Some(d) => cwd.join(d).canonicalize().map_err(|e| format!("folder `{d}` not found: {e}"))?,
        None => cwd.canonicalize().unwrap_or(cwd),
    };
    let (dir, m) = Manifest::find_from(&at)?;
    let module = m.module.as_ref().ok_or("`vs.mod` has no `name` property")?;
    let targets = targets_of(&dir, module)?;
    let chosen = pick_program(&dir, &targets, &at, program_dir.is_some())?;

    let (target_root, lock_path) = target_and_lock_roots(&dir);
    let built = build_module(&dir, &m, &target_root, &lock_path, release, gpu_check, Build::Program(&chosen))?;
    let (_, bin) = built.into_iter().next().unwrap();
    run_binary(&bin, args, gpu_check)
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
            .map(|p| {
                format!(
                    "  vertex run ./{}",
                    p.dir.strip_prefix(dir).unwrap_or(&p.dir).display().to_string().replace('\\', "/")
                )
            })
            .collect::<Vec<_>>()
            .join("\n")
    };
    if named && canon(at) != canon(dir) {
        return Err(format!(
            "`{}` isn't a program (`package main`) of this module; its programs are:\n{}",
            at.display(),
            listing()
        ));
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
    let module = m.module.as_ref().ok_or("`vs.mod` has no `name` property")?;
    let (graph, features) = resolve_for_build(dir, m, lock_path, true)?;
    let targets = targets_of(dir, module)?;
    let base_dir = target_root.join(profile_subdir(release, gpu_check));
    let profile_dir = base_dir.join("test");
    fs::create_dir_all(&profile_dir)
        .map_err(|e| format!("could not create `{}`: {e}", profile_dir.display()))?;
    build_dependencies(&graph, &base_dir, release)?;

    let stem = manifest::binary_stem(&module.name);
    let root_input = targets
        .lib
        .as_ref()
        .or_else(|| targets.programs.iter().find(|p| p.top).map(|p| &p.root))
        .or_else(|| targets.programs.first().map(|p| &p.root));
    if let Some(input) = root_input {
        let test_bin = profile_dir.join(if cfg!(windows) {
            format!("{stem}-test.exe")
        } else {
            format!("{stem}-test")
        });
        run_vsc(&VscInvocation {
            input,
            crate_name: &module.name,
            crate_type: "bin",
            output: &test_bin,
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
        let code = run_binary(&test_bin, filters, gpu_check)?;
        if code != ExitCode::SUCCESS {
            return Ok(code);
        }
    }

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
        let test_bin = profile_dir.join(if cfg!(windows) {
            format!("{stem}-it.exe")
        } else {
            format!("{stem}-it")
        });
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

pub struct AddArgs {
    pub specs: Vec<String>,
    pub dev: bool,
    pub target: Option<Cfg>,
    pub options: DepOptions,
    pub explicit_ref: Option<GitRefSpec>,
}

pub fn cmd_add(args: AddArgs) -> Result<(), String> {
    if args.specs.is_empty() {
        return Err("usage: vertex add SPEC... [OPTIONS]".to_string());
    }
    if args.specs.len() > 1
        && (!args.options.features.is_empty() || args.options.no_default || args.explicit_ref.is_some())
    {
        return Err(
            "`--features`, `--no-default`, `--tag`, `--branch`, and `--rev` can only be used when adding a single package"
                .to_string(),
        );
    }

    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, mut m) = Manifest::find_from(&cwd)?;
    let f = flags();

    let mut added_names = Vec::new();
    for raw_spec in &args.specs {
        let parsed = spec::parse_specifier(raw_spec)?;
        let dep_spec = apply_explicit_ref(parsed.dep, args.explicit_ref.clone())?;
        let name = resolve_package_name(&dir, parsed.inferred_name, &dep_spec, f.offline)?;
        manifest::validate_module_name(&name)?;
        m.upsert_dep_text(&name, &dep_spec, &args.options, args.dev, args.target.as_ref())?;
        added_names.push(name);
    }

    // Resolve the updated graph before writing `vs.mod` so broken specs never corrupt it.
    let (_, lock_path) = target_and_lock_roots(&dir);
    let resolve_opts = ResolveOptions {
        every_target: true,
        include_dev: args.dev,
        locked: f.locked,
        offline: f.offline,
    };
    let _graph = resolve::resolve(&dir, &m, &lock_path, UpdateMode::Named(added_names.clone()), resolve_opts)?;
    m.save(&dir.join("vs.mod"))?;
    for n in &added_names {
        println!("Added `{n}` to `vs.mod`");
    }
    Ok(())
}

fn apply_explicit_ref(dep: DepSpec, explicit: Option<GitRefSpec>) -> Result<DepSpec, String> {
    let Some(r) = explicit else { return Ok(dep) };
    match dep {
        DepSpec::Path { .. } => Err("`--tag`, `--branch`, and `--rev` cannot be used with a local path".to_string()),
        DepSpec::Git { url, git_ref, dir } => {
            if !git_ref.is_default() {
                return Err("cannot specify a ref both in the specifier (`@`/`#`) and via `--tag`/`--branch`/`--rev`".to_string());
            }
            Ok(DepSpec::Git { url, git_ref: r, dir })
        }
    }
}

/// Determines the dependency key name: reads the target `vs.mod` when the name
/// isn't statically implied (e.g. `../log`, `serial/derive`, `https://...`),
/// or verifies the inferred name matches the target `vs.mod`.
fn resolve_package_name(
    base_dir: &Path,
    inferred: Option<String>,
    dep: &DepSpec,
    offline: bool,
) -> Result<String, String> {
    match dep {
        DepSpec::Path { path } => {
            let full = base_dir.join(path).canonicalize().map_err(|e| {
                format!("local path `{path}` could not be found: {e}")
            })?;
            let mpath = full.join("vs.mod");
            if mpath.is_file() {
                let target_m = Manifest::load(&mpath)?;
                if let Some(info) = target_m.module {
                    return Ok(info.name);
                }
            }
            let fallback = full
                .file_name()
                .and_then(|s| s.to_str())
                .ok_or_else(|| format!("could not determine module name for `{path}`"))?
                .to_ascii_lowercase();
            manifest::validate_module_name(&fallback)?;
            Ok(fallback)
        }
        DepSpec::Git { url, git_ref, dir: subdir } => {
            if let Some(n) = inferred {
                return Ok(n);
            }
            let checkout = git::fetch_and_checkout(url, git_ref, None, None, None, false, offline)?;
            let pkg_dir = match subdir {
                Some(sub) => {
                    let sd = checkout.dir.join(sub);
                    if !sd.is_dir() {
                        return Err(format!("subfolder `{sub}` does not exist in `{url}`"));
                    }
                    if !sd.join("vs.mod").is_file() {
                        let parent_name = checkout
                            .dir
                            .join("vs.mod")
                            .is_file()
                            .then(|| Manifest::load(&checkout.dir.join("vs.mod")).ok())
                            .flatten()
                            .and_then(|m| m.module.map(|i| i.name))
                            .unwrap_or_else(|| url.rsplit('/').next().unwrap_or("module").to_string());
                        return Err(format!(
                            "subfolder `{sub}` has no `vs.mod` (it is a package inside `{parent_name}`, not a module of its own); add `{parent_name}` and import \"{parent_name}/{sub}\""
                        ));
                    }
                    sd
                }
                None => checkout.dir.clone(),
            };
            let mpath = pkg_dir.join("vs.mod");
            if !mpath.is_file() {
                return Err(format!("repository `{url}` has no `vs.mod`"));
            }
            let target_m = Manifest::load(&mpath)?;
            target_m
                .module
                .map(|i| i.name)
                .ok_or_else(|| format!("`{}` has no `name` property", mpath.display()))
        }
    }
}

pub fn cmd_remove(names: &[String]) -> Result<(), String> {
    if names.is_empty() {
        return Err("usage: vertex remove NAME...".to_string());
    }
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, mut m) = Manifest::find_from(&cwd)?;
    for name in names {
        if !m.remove_dep_text(name)? {
            return Err(format!("dependency `{name}` not found in `vs.mod`"));
        }
    }
    let (_, lock_path) = target_and_lock_roots(&dir);
    let f = flags();
    let resolve_opts = ResolveOptions {
        every_target: true,
        include_dev: true,
        locked: f.locked,
        offline: f.offline,
    };
    let _ = resolve::resolve(&dir, &m, &lock_path, UpdateMode::Locked, resolve_opts)?;
    m.save(&dir.join("vs.mod"))?;
    for name in names {
        println!("Removed `{name}` from `vs.mod`");
    }
    Ok(())
}

pub fn cmd_update(names: &[String]) -> Result<(), String> {
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, m) = Manifest::find_from(&cwd)?;
    let (_, lock_path) = target_and_lock_roots(&dir);
    let f = flags();
    let mode = if names.is_empty() {
        UpdateMode::All
    } else {
        UpdateMode::Named(names.to_vec())
    };
    let resolve_opts = ResolveOptions {
        every_target: true,
        include_dev: true,
        locked: false,
        offline: f.offline,
    };
    let graph = resolve::resolve(&dir, &m, &lock_path, mode, resolve_opts)?;
    println!("Updated {} dependencies in `vs.sum`", graph.deps.len());
    Ok(())
}

pub fn cmd_sync() -> Result<(), String> {
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, _) = Manifest::find_from(&cwd)?;
    let (_, lock_path) = target_and_lock_roots(&dir);
    let f = flags();
    let count = resolve::sync_lockfile(&lock_path, f.offline)?;
    println!("Synced {count} package(s) from `vs.sum`");
    Ok(())
}

pub fn cmd_tree() -> Result<(), String> {
    let cwd = std::env::current_dir().map_err(|e| format!("could not read current directory: {e}"))?;
    let (dir, m) = Manifest::find_from(&cwd)?;
    let (_, lock_path) = target_and_lock_roots(&dir);
    let f = flags();
    let resolve_opts = ResolveOptions {
        every_target: true,
        include_dev: true,
        locked: f.locked,
        offline: f.offline,
    };
    let graph = resolve::resolve(&dir, &m, &lock_path, UpdateMode::Locked, resolve_opts)?;

    let root_label = match &m.module {
        Some(info) => format!("{} v{}", info.name, info.version),
        None => "(workspace)".to_string(),
    };
    println!("{root_label}");

    let mut top_edges: Vec<(String, bool)> = m.deps.keys().map(|k| (k.clone(), false)).collect();
    for k in m.dev_deps.keys() {
        if !m.deps.contains_key(k) {
            top_edges.push((k.clone(), true));
        }
    }
    let mut visited = BTreeSet::new();
    for (idx, (dep_name, is_dev)) in top_edges.iter().enumerate() {
        let is_last = idx + 1 == top_edges.len();
        print_tree_node(dep_name, *is_dev, &graph, "", is_last, &mut visited);
    }
    Ok(())
}

fn print_tree_node(
    name: &str,
    is_dev: bool,
    graph: &ResolvedGraph,
    prefix: &str,
    is_last: bool,
    visited: &mut BTreeSet<String>,
) {
    let branch = if is_last { "└── " } else { "├── " };
    let child_prefix = format!("{prefix}{}", if is_last { "    " } else { "│   " });
    let dev_tag = if is_dev { " [dev]" } else { "" };

    let Some(dep) = graph.deps.iter().find(|d| d.name == name) else {
        println!("{prefix}{branch}{name}{dev_tag}");
        return;
    };
    let dup = !visited.insert(name.to_string());
    let dup_tag = if dup && !dep.direct_deps.is_empty() { " (*)" } else { "" };
    println!("{prefix}{branch}{} v{} ({}){dev_tag}{dup_tag}", dep.name, dep.version, dep.source);
    if dup {
        return;
    }
    for (i, child) in dep.direct_deps.iter().enumerate() {
        print_tree_node(child, false, graph, &child_prefix, i + 1 == dep.direct_deps.len(), visited);
    }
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

fn dep_metadata(profile_dir: &Path, dep: &ResolvedDep) -> PathBuf {
    let file_name = dep.name.replace('%', "%25").replace('@', "%40").replace('/', "%2F");
    if dep.is_macro {
        return profile_dir.join("deps").join(format!("{file_name}-macros{}", std::env::consts::EXE_SUFFIX));
    }
    profile_dir.join("deps").join(format!("{file_name}.vmeta"))
}

fn dep_flag(dep: &ResolvedDep, location: &Path) -> [String; 2] {
    let flag = if dep.is_macro { "--proc-macro" } else { "--extern" };
    [flag.to_string(), format!("{}={}", dep.name, location.display())]
}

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

fn dependency_closure<'g>(graph: &'g ResolvedGraph, dep: &ResolvedDep) -> Result<Vec<&'g ResolvedDep>, String> {
    let mut seen: Vec<&ResolvedDep> = Vec::new();
    let mut stack = vec![dep.dir.clone()];
    while let Some(dir) = stack.pop() {
        let manifest_path = dir.join("vs.mod");
        if !manifest_path.is_file() {
            continue;
        }
        for name in Manifest::load(&manifest_path)?.deps.keys() {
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
    deps_from: Option<&'a Path>,
    extra_extern: Option<(&'a str, &'a Path)>,
    extra_is_macro: bool,
    emit: Option<&'a str>,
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
