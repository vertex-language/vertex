//! The `vertex` command: build tool and package manager for Vertex.

mod build;
mod cfg;
mod git;
mod lockfile;
mod manifest;
mod modfile;
mod resolve;
mod sha256;

use std::process::ExitCode;

use crate::manifest::DepSpec;

const VERSION: &str = env!("CARGO_PKG_VERSION");

const USAGE: &str = "\
Usage: vertex <COMMAND> [OPTIONS]

Commands:
    new NAME [--lib]                Create a new module in folder NAME
    init [--lib] [--name NAME]      Initialize a module in the current folder
    build [--release] [--gpu-check] Compile the current module (library and programs)
                                    and its dependencies
    run [DIR | FILE.vs] [--release] [--gpu-check] [-- ARGS]
                                    Build and run a program of the module (the one
                                    in DIR or the current folder), or one .vs file
    test [FILTER...] [--release] [--gpu-check]
                                    Build and run tests
    add NAME (--path DIR | --git URL [--rev R | --tag T | --branch B] [--dir SUBDIR]) [--cfg COND]
        [--features A,B] [--optional] [--no-default-features]
                                    Add a dependency to vs.mod
    remove NAME                     Remove a dependency from vs.mod
    update [NAME]                   Update git dependencies in vs.sum
    clean                           Remove target/

Feature options (build, run, test):
    -F, --features A,B              Turn on these features of the module
    --all-features                  Turn on all of its features
    --no-default-features           Leave its default features off

Options:
    -h, --help                      Print this help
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

/// Takes the feature flags out of `args` (up to a `--`).
fn take_feature_flags(args: &[String]) -> Result<(Vec<String>, resolve::FeatureRequest), String> {
    let mut request = resolve::FeatureRequest::default();
    let mut others = Vec::new();
    let mut it = args.iter();
    while let Some(a) = it.next() {
        if a == "--" {
            others.push(a.clone());
            others.extend(it.cloned());
            break;
        }
        let list = match a.as_str() {
            "--features" | "-F" => Some(it.next().ok_or(format!("`{a}` needs a list of features: `{a} a,b`"))?.as_str()),
            _ => a.strip_prefix("--features="),
        };
        if let Some(list) = list {
            for f in list.split([',', ' ']).filter(|f| !f.is_empty()) {
                modfile::validate_feature_name(f)?;
                request.features.push(f.to_string());
            }
            continue;
        }
        match a.as_str() {
            "--all-features" => request.all = true,
            "--no-default-features" => request.no_default = true,
            _ => others.push(a.clone()),
        }
    }
    Ok((others, request))
}

fn dispatch(args: &[String]) -> Result<ExitCode, String> {
    let Some(cmd) = args.first().map(String::as_str) else {
        print!("{USAGE}");
        return Ok(ExitCode::from(2));
    };
    let rest = &args[1..];
    // `--features`, `--all-features` and `--no-default-features`, before
    // any `--`, for the commands that build.
    let taken;
    let rest = if matches!(cmd, "build" | "b" | "run" | "r" | "test" | "t") {
        let (others, request) = take_feature_flags(rest)?;
        build::set_features(request);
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
            let mut name: Option<&str> = None;
            for a in rest {
                match a.as_str() {
                    "--lib" => lib = true,
                    "-h" | "--help" => {
                        println!("Usage: vertex new NAME [--lib]");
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
            let name = name.ok_or("usage: vertex new NAME [--lib]")?;
            build::cmd_new(name, lib)?;
            Ok(ExitCode::SUCCESS)
        }
        "init" => {
            let mut lib = false;
            let mut name: Option<String> = None;
            let mut it = rest.iter();
            while let Some(a) = it.next() {
                match a.as_str() {
                    "--lib" => lib = true,
                    "--name" => {
                        let v = it.next().ok_or("`--name` requires a value")?;
                        name = Some(v.clone());
                    }
                    "-h" | "--help" => {
                        println!("Usage: vertex init [--lib] [--name NAME]");
                        return Ok(ExitCode::SUCCESS);
                    }
                    s => return Err(format!("unknown argument `{s}` for `vertex init`")),
                }
            }
            build::cmd_init(lib, name.as_deref())?;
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
                        println!("Usage: vertex build [--release] [--gpu-check]");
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
                    s if file.is_none() && program_dir.is_none() && prog_args.is_empty() && std::path::Path::new(s).is_dir() => {
                        program_dir = Some(s.to_string());
                    }
                    s if file.is_none() && s.starts_with('-') => {
                        return Err(format!("unknown option `{s}` for `vertex run` (use `--` before program args)"));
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
            let mut name: Option<String> = None;
            let mut path: Option<String> = None;
            let mut git: Option<String> = None;
            let mut rev: Option<String> = None;
            let mut tag: Option<String> = None;
            let mut branch: Option<String> = None;
            let mut dir: Option<String> = None;
            let mut cfg: Option<cfg::Cfg> = None;
            let mut options = manifest::DepOptions::default();
            let mut it = rest.iter();
            while let Some(a) = it.next() {
                match a.as_str() {
                    "--path" => path = Some(it.next().ok_or("`--path` requires a directory")?.clone()),
                    "--git" => git = Some(it.next().ok_or("`--git` requires a URL")?.clone()),
                    "--rev" => rev = Some(it.next().ok_or("`--rev` requires a commit")?.clone()),
                    "--tag" => tag = Some(it.next().ok_or("`--tag` requires a tag name")?.clone()),
                    "--branch" => branch = Some(it.next().ok_or("`--branch` requires a branch name")?.clone()),
                    "--dir" => dir = Some(it.next().ok_or("`--dir` requires a subdirectory")?.clone()),
                    "--features" | "-F" => {
                        let list = it.next().ok_or("`--features` requires a list, such as `derive,rc`")?;
                        for f in list.split([',', ' ']).filter(|f| !f.is_empty()) {
                            modfile::validate_feature_name(f)?;
                            options.features.push(f.to_string());
                        }
                    }
                    "--optional" => options.optional = true,
                    "--no-default-features" => options.no_default = true,
                    "--cfg" => {
                        let text = it.next().ok_or("`--cfg` requires a condition, such as 'target_os = \"windows\"'")?;
                        cfg = Some(cfg::Cfg::parse(text)?);
                    }
                    "-h" | "--help" => {
                        println!("Usage: vertex add NAME (--path DIR | --git URL [--rev R | --tag T | --branch B] [--dir SUBDIR]) [--cfg COND] [--features A,B] [--optional] [--no-default-features]");
                        return Ok(ExitCode::SUCCESS);
                    }
                    s if s.starts_with('-') => return Err(format!("unknown option `{s}` for `vertex add`")),
                    s => {
                        if name.is_some() {
                            return Err(format!("unexpected argument `{s}` for `vertex add`"));
                        }
                        name = Some(s.to_string());
                    }
                }
            }
            let name = name.ok_or("usage: vertex add NAME (--path DIR | --git URL ...)")?;
            let spec = match (path, git) {
                (Some(_), Some(_)) => return Err("cannot specify both `--path` and `--git`".to_string()),
                (Some(p), None) => {
                    if rev.is_some() || tag.is_some() || branch.is_some() || dir.is_some() {
                        return Err("`--rev`, `--tag`, `--branch`, and `--dir` are only valid with `--git`".to_string());
                    }
                    DepSpec::Path { path: p }
                }
                (None, Some(url)) => {
                    let count = usize::from(rev.is_some())
                        + usize::from(tag.is_some())
                        + usize::from(branch.is_some());
                    if count > 1 {
                        return Err("specify at most one of `--rev`, `--tag`, or `--branch`".to_string());
                    }
                    DepSpec::Git { url, rev, tag, branch, dir }
                }
                (None, None) => {
                    return Err(format!(
                        "adding `{name}` from the registry isn't available yet (phase 2); pass `--path DIR` or `--git URL`"
                    ));
                }
            };
            build::cmd_add(&name, spec, cfg, options)?;
            Ok(ExitCode::SUCCESS)
        }
        "remove" | "rm" => {
            let name = rest.first().ok_or("usage: vertex remove NAME")?;
            if name == "-h" || name == "--help" {
                println!("Usage: vertex remove NAME");
                return Ok(ExitCode::SUCCESS);
            }
            build::cmd_remove(name)?;
            Ok(ExitCode::SUCCESS)
        }
        "update" => {
            let mut target: Option<&str> = None;
            for a in rest {
                match a.as_str() {
                    "-h" | "--help" => {
                        println!("Usage: vertex update [NAME]");
                        return Ok(ExitCode::SUCCESS);
                    }
                    s if s.starts_with('-') => return Err(format!("unknown option `{s}` for `vertex update`")),
                    s => {
                        if target.is_some() {
                            return Err(format!("unexpected argument `{s}` for `vertex update`"));
                        }
                        target = Some(s);
                    }
                }
            }
            build::cmd_update(target)?;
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
