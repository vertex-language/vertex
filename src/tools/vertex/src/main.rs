//! The `vertex` command: build tool and package manager for Vertex (v2).

mod build;
mod cfg;
mod git;
mod lockfile;
mod manifest;
mod pkl;
mod resolve;
mod sha256;
mod spec;

use std::process::ExitCode;

use crate::manifest::GitRefSpec;

const VERSION: &str = env!("CARGO_PKG_VERSION");

const USAGE: &str = "\
Usage: vertex <COMMAND> [OPTIONS]

Packages:
    new NAME [--lib | --macro]      Create a module in folder NAME
    init [--lib | --macro] [--name NAME]
                                    Create a module in the current folder
    add SPEC... [OPTIONS]           Add dependencies to vs.mod
        --dev                         For tests only
        --target COND                 For some platforms only (macos, windows, ...)
        --optional                    Build only when a feature turns it on
        -F, --features A,B            Turn on these features of it
        --no-default                  Leave its default features off
        --tag T | --branch B | --rev R
                                      Say which kind of ref it is
    remove, rm NAME...              Remove dependencies from vs.mod
    update, up [NAME...]            Move to the newest commits vs.mod allows
    sync                            Download and check everything in vs.sum
    tree                            Print the dependency graph

Build:
    build, b                        Build the module and its dependencies
    run, r [DIR | FILE.vs] [-- ARGS]
                                    Build and run a program or one .vs file
    test, t [FILTER...] [--bench]   Build and run tests
    clean                           Remove target/

Options for build, run, and test:
    -r, --release                   Build with optimizations
    -F, --features A,B              Turn on these features of the module
    --all-features                  Turn on all of its features
    --no-default                    Leave its default features off
                                    (also --no-default-features)
    --gpu-check                     Check GPU kernels without generating code

Options for anything that resolves dependencies:
    --locked                        Fail if vs.sum is missing or would change
    --offline                       Use only what's already downloaded

Options:
    -h, --help                      Print help
    -V, --version                   Print the version
";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match dispatch(&args) {
        Ok(code) => code,
        Err(msg) => {
            eprintln!("error: {msg}");
            ExitCode::from(1)
        }
    }
}

/// Extracts shared resolution/feature flags before `--`.
fn take_shared_flags(args: &[String], take_features: bool) -> Result<(Vec<String>, build::GlobalFlags), String> {
    let mut flags = build::GlobalFlags::default();
    let mut others = Vec::new();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        if a == "--" {
            others.push(a.clone());
            others.extend(it.cloned());
            break;
        }
        match a.as_str() {
            "--locked" => {
                flags.locked = true;
                continue;
            }
            "--offline" => {
                flags.offline = true;
                continue;
            }
            _ => {}
        }
        if take_features {
            let list = match a.as_str() {
                "--features" | "-F" => {
                    Some(it.next().ok_or(format!("`{a}` needs a list of features: `{a} a,b`"))?.as_str())
                }
                _ => a.strip_prefix("--features="),
            };
            if let Some(list) = list {
                for f in list.split([',', ' ']).filter(|f| !f.is_empty()) {
                    manifest::validate_feature_name(f)?;
                    flags.features.features.push(f.to_string());
                }
                continue;
            }
            match a.as_str() {
                "--all-features" => {
                    flags.features.all = true;
                    continue;
                }
                "--no-default" | "--no-default-features" => {
                    flags.features.no_default = true;
                    continue;
                }
                _ => {}
            }
        }
        others.push(a.clone());
    }
    Ok((others, flags))
}

fn dispatch(args: &[String]) -> Result<ExitCode, String> {
    let Some(cmd) = args.first().map(String::as_str) else {
        print!("{USAGE}");
        return Ok(ExitCode::from(2));
    };
    let rest = &args[1..];
    let is_build_cmd = matches!(cmd, "build" | "b" | "run" | "r" | "test" | "t");
    let is_resolve_cmd = is_build_cmd || matches!(cmd, "add" | "remove" | "rm" | "update" | "up" | "sync" | "tree");

    let taken;
    let rest = if is_resolve_cmd {
        let (others, flags) = take_shared_flags(rest, is_build_cmd)?;
        build::set_flags(flags);
        taken = others;
        &taken[..]
    } else {
        rest
    };

    match cmd {
        "-h" | "--help" | "help" => {
            print!("{USAGE}");
            Ok(ExitCode::SUCCESS)
        }
        "-V" | "--version" | "version" => {
            println!("vertex {VERSION}");
            Ok(ExitCode::SUCCESS)
        }
        "new" => {
            let mut lib = false;
            let mut is_macro = false;
            let mut name: Option<&str> = None;
            for a in rest {
                match a.as_str() {
                    "--lib" => lib = true,
                    "--macro" => is_macro = true,
                    "-h" | "--help" => {
                        println!("Usage: vertex new NAME [--lib | --macro]");
                        return Ok(ExitCode::SUCCESS);
                    }
                    s if s.starts_with('-') => return Err(format!("unknown option `{s}` for `vertex new`")),
                    s => {
                        if name.is_some() {
                            return Err(format!("unexpected argument `{s}` for `vertex new`"));
                        }
                        name = Some(s);
                    }
                }
            }
            let name = name.ok_or("usage: vertex new NAME [--lib | --macro]")?;
            build::cmd_new(name, lib, is_macro)?;
            Ok(ExitCode::SUCCESS)
        }
        "init" => {
            let mut lib = false;
            let mut is_macro = false;
            let mut name: Option<String> = None;
            let mut it = rest.iter();
            while let Some(a) = it.next() {
                match a.as_str() {
                    "--lib" => lib = true,
                    "--macro" => is_macro = true,
                    "--name" => {
                        let v = it.next().ok_or("`--name` requires a value")?;
                        name = Some(v.clone());
                    }
                    "-h" | "--help" => {
                        println!("Usage: vertex init [--lib | --macro] [--name NAME]");
                        return Ok(ExitCode::SUCCESS);
                    }
                    s => return Err(format!("unknown argument `{s}` for `vertex init`")),
                }
            }
            build::cmd_init(lib, is_macro, name.as_deref())?;
            Ok(ExitCode::SUCCESS)
        }
        "build" | "b" => {
            let mut release = false;
            let mut gpu_check = false;
            for a in rest {
                match a.as_str() {
                    "--release" | "-r" => release = true,
                    "--gpu-check" => gpu_check = true,
                    "-h" | "--help" => {
                        println!("Usage: vertex build [--release] [--gpu-check] [--locked] [--offline]");
                        return Ok(ExitCode::SUCCESS);
                    }
                    s => return Err(format!("unknown argument `{s}` for `vertex build`")),
                }
            }
            build::cmd_build(release, gpu_check)?;
            Ok(ExitCode::SUCCESS)
        }
        "run" | "r" => {
            let mut release = false;
            let mut gpu_check = false;
            let mut file: Option<String> = None;
            let mut program_dir: Option<String> = None;
            let mut prog_args: Vec<String> = Vec::new();
            let mut after_sep = false;
            for a in rest {
                if after_sep {
                    prog_args.push(a.clone());
                    continue;
                }
                if a == "--" {
                    after_sep = true;
                    continue;
                }
                match a.as_str() {
                    "--release" | "-r" if file.is_none() => release = true,
                    "--gpu-check" if prog_args.is_empty() => gpu_check = true,
                    "-h" | "--help" if file.is_none() => {
                        println!("Usage: vertex run [DIR | FILE.vs] [--release] [--gpu-check] [-- ARGS]");
                        return Ok(ExitCode::SUCCESS);
                    }
                    s if file.is_none() && program_dir.is_none() && prog_args.is_empty() && s.ends_with(".vs") => {
                        file = Some(s.to_string());
                    }
                    s if file.is_none()
                        && program_dir.is_none()
                        && prog_args.is_empty()
                        && std::path::Path::new(s).is_dir() =>
                    {
                        program_dir = Some(s.to_string());
                    }
                    s if file.is_none() && s.starts_with('-') => {
                        return Err(format!(
                            "unknown option `{s}` for `vertex run` (use `--` before program args)"
                        ));
                    }
                    _ => prog_args.push(a.clone()),
                }
            }
            build::cmd_run(file.as_deref(), program_dir.as_deref(), release, gpu_check, &prog_args)
        }
        "test" | "t" => {
            let mut release = false;
            let mut gpu_check = false;
            let mut filters = Vec::new();
            for a in rest {
                match a.as_str() {
                    "--release" | "-r" => release = true,
                    "--gpu-check" => gpu_check = true,
                    "--bench" => filters.push("--bench".to_string()),
                    "-h" | "--help" => {
                        println!("Usage: vertex test [FILTER...] [--bench] [--release] [--gpu-check]");
                        return Ok(ExitCode::SUCCESS);
                    }
                    "--" => {}
                    s if s.starts_with('-') => return Err(format!("unknown option `{s}` for `vertex test`")),
                    s => filters.push(s.to_string()),
                }
            }
            build::cmd_test(&filters, release, gpu_check)
        }
        "add" => {
            let mut specs: Vec<String> = Vec::new();
            let mut dev = false;
            let mut target: Option<cfg::Cfg> = None;
            let mut options = manifest::DepOptions::default();
            let mut tag: Option<String> = None;
            let mut branch: Option<String> = None;
            let mut rev: Option<String> = None;
            let mut it = rest.iter();
            while let Some(a) = it.next() {
                match a.as_str() {
                    "--dev" => dev = true,
                    "--optional" => options.optional = true,
                    "--no-default" | "--no-default-features" => options.no_default = true,
                    "--target" => {
                        let text = it.next().ok_or("`--target` requires a condition, such as `macos` or `windows`")?;
                        target = Some(cfg::Cfg::parse(text)?);
                    }
                    "--features" | "-F" => {
                        let list = it.next().ok_or("`--features` requires a list, such as `preserveOrder`")?;
                        for f in list.split([',', ' ']).filter(|f| !f.is_empty()) {
                            manifest::validate_feature_name(f)?;
                            options.features.push(f.to_string());
                        }
                    }
                    "--tag" => tag = Some(it.next().ok_or("`--tag` requires a tag name")?.clone()),
                    "--branch" => branch = Some(it.next().ok_or("`--branch` requires a branch name")?.clone()),
                    "--rev" => rev = Some(it.next().ok_or("`--rev` requires a commit")?.clone()),
                    "-h" | "--help" => {
                        println!(
                            "Usage: vertex add SPEC... [--dev] [--target COND] [--optional] [-F A,B] [--no-default] [--tag T | --branch B | --rev R]"
                        );
                        return Ok(ExitCode::SUCCESS);
                    }
                    s if s.starts_with('-') => return Err(format!("unknown option `{s}` for `vertex add`")),
                    s => specs.push(s.to_string()),
                }
            }
            let ref_count = usize::from(tag.is_some()) + usize::from(branch.is_some()) + usize::from(rev.is_some());
            if ref_count > 1 {
                return Err("specify at most one of `--tag`, `--branch`, or `--rev`".to_string());
            }
            let explicit_ref = if let Some(t) = tag {
                Some(GitRefSpec::Tag(t))
            } else if let Some(b) = branch {
                Some(GitRefSpec::Branch(b))
            } else {
                rev.map(GitRefSpec::Rev)
            };
            build::cmd_add(build::AddArgs {
                specs,
                dev,
                target,
                options,
                explicit_ref,
            })?;
            Ok(ExitCode::SUCCESS)
        }
        "remove" | "rm" => {
            if rest.iter().any(|a| a == "-h" || a == "--help") {
                println!("Usage: vertex remove NAME...");
                return Ok(ExitCode::SUCCESS);
            }
            let names: Vec<String> = rest.to_vec();
            if names.is_empty() || names.iter().any(|n| n.starts_with('-')) {
                return Err("usage: vertex remove NAME...".to_string());
            }
            build::cmd_remove(&names)?;
            Ok(ExitCode::SUCCESS)
        }
        "update" | "up" => {
            if rest.iter().any(|a| a == "-h" || a == "--help") {
                println!("Usage: vertex update [NAME...]");
                return Ok(ExitCode::SUCCESS);
            }
            let names: Vec<String> = rest.to_vec();
            if names.iter().any(|n| n.starts_with('-')) {
                return Err("usage: vertex update [NAME...]".to_string());
            }
            build::cmd_update(&names)?;
            Ok(ExitCode::SUCCESS)
        }
        "sync" => {
            if rest.iter().any(|a| a == "-h" || a == "--help") {
                println!("Usage: vertex sync [--offline]");
                return Ok(ExitCode::SUCCESS);
            }
            if !rest.is_empty() {
                return Err(format!("unexpected argument `{}` for `vertex sync`", rest[0]));
            }
            build::cmd_sync()?;
            Ok(ExitCode::SUCCESS)
        }
        "tree" => {
            if rest.iter().any(|a| a == "-h" || a == "--help") {
                println!("Usage: vertex tree [--locked] [--offline]");
                return Ok(ExitCode::SUCCESS);
            }
            if !rest.is_empty() {
                return Err(format!("unexpected argument `{}` for `vertex tree`", rest[0]));
            }
            build::cmd_tree()?;
            Ok(ExitCode::SUCCESS)
        }
        "clean" => {
            if rest.iter().any(|a| a == "-h" || a == "--help") {
                println!("Usage: vertex clean");
                return Ok(ExitCode::SUCCESS);
            }
            build::cmd_clean()?;
            Ok(ExitCode::SUCCESS)
        }
        other => Err(format!("unknown command `{other}` (run `vertex --help`)")),
    }
}
