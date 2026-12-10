//! The build system behind `./x` (rustc's `src/bootstrap`).
//!
//! There are two stages, because the compiler isn't self-hosted: stage0 is
//! the pinned Rust toolchain, and stage1 is `vsc` built by it. `library/`
//! will be built by cargo with stage1 `vsc` once there is a back end.
//!
//! The compiler and tools are built with cargo's release profile: a debug
//! `vsc` is about 14 times slower, which every `vertex` command pays. Add
//! `--debug` to any command to use the dev profile instead (`target/debug`),
//! for debugging the compiler itself.
//!
//! ```text
//! ./x build [--debug]       build the compiler and tools, then check the
//!                           bodies of core, alloc and std
//! ./x test                  tidy, unit tests, tests/ui and the pairs, then
//!                           the library tests
//! ./x test tests/ui [FILTER] [--bless]
//! ./x test library [FILTER] the library tests: `library/coretests`, built
//!                           by the back end and run natively
//! ./x test tests/ui pairs --bless   rerun tests/rust with rustc
//! ./x check                 cargo check
//! ./x fmt                   rustfmt the workspace
//! ```

use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let root = repo_root();
    let Some(cmd) = args.first() else {
        eprintln!("usage: ./x build | test [SUITE] [FILTER] [--bless] | check | fmt   (add --debug for a dev-profile compiler)");
        return ExitCode::from(2);
    };
    let debug = args.iter().any(|a| a == "--debug");
    let rest: Vec<String> = args[1..].iter().filter(|a| *a != "--debug").cloned().collect();
    let profile = Profile { debug };
    let ok = match cmd.as_str() {
        "build" | "b" => cargo(&root, &profile.with(&["build"])) && check_library(&root, profile),
        "check" | "c" => cargo(&root, &["check", "--workspace", "--all-targets"]),
        "fmt" => cargo(&root, &["fmt", "--all"]),
        "tidy" => tidy(&root),
        "test" | "t" => test(&root, &rest, profile),
        other => {
            eprintln!("unknown command: `{other}`");
            false
        }
    };
    if ok { ExitCode::SUCCESS } else { ExitCode::FAILURE }
}

/// Which cargo profile builds the compiler: release unless `--debug`.
#[derive(Clone, Copy)]
struct Profile {
    debug: bool,
}

impl Profile {
    /// `args` with `--release` added unless this is a debug build.
    fn with<'a>(self, args: &[&'a str]) -> Vec<&'a str> {
        let mut v = args.to_vec();
        if !self.debug {
            v.push("--release");
        }
        v
    }

    /// The folder cargo writes this profile's binaries to.
    fn target_dir(self, root: &Path) -> PathBuf {
        root.join(if self.debug { "target/debug" } else { "target/release" })
    }
}

fn repo_root() -> PathBuf {
    // src/bootstrap → the repository root.
    Path::new(env!("CARGO_MANIFEST_DIR")).ancestors().nth(2).unwrap().to_path_buf()
}

fn cargo(root: &Path, args: &[&str]) -> bool {
    println!("$ cargo {}", args.join(" "));
    Command::new(std::env::var("CARGO").unwrap_or_else(|_| "cargo".to_string()))
        .args(args)
        .current_dir(root)
        .status()
        .is_ok_and(|s| s.success())
}

fn tidy(root: &Path) -> bool {
    cargo(root, &["run", "-q", "-p", "tidy", "--", root.to_str().unwrap()])
}

fn test(root: &Path, args: &[String], profile: Profile) -> bool {
    let bless = args.iter().any(|a| a == "--bless");
    let rest: Vec<&String> = args.iter().filter(|a| *a != "--bless").collect();
    let only_ui = rest.first().is_some_and(|a| a.trim_end_matches('/') == "tests/ui");
    let only_library = rest.first().is_some_and(|a| a.trim_end_matches('/') == "library");
    let filters: Vec<String> = rest.iter().skip(usize::from(only_ui || only_library)).map(|s| s.to_string()).collect();

    if !cargo(root, &profile.with(&["build", "-q", "-p", "vsc", "-p", "compiletest", "-p", "vertex"])) {
        return false;
    }
    let target = profile.target_dir(root);
    if !check_library(root, profile) {
        return false;
    }
    if only_library {
        return library_tests(root, &target, &filters);
    }
    // `vertex`'s own tests run the vsc built above: `cargo test` builds
    // `vertex` but not the `vsc` beside it.
    let unit_tests = || {
        println!("$ cargo test -q --workspace");
        Command::new(std::env::var("CARGO").unwrap_or_else(|_| "cargo".to_string()))
            .args(["test", "-q", "--workspace"])
            .env("VERTEX_TEST_VSC", target.join("vsc"))
            .current_dir(root)
            .status()
            .is_ok_and(|s| s.success())
    };
    if !only_ui && !(tidy(root) && unit_tests()) {
        return false;
    }
    let mut cmd = Command::new(target.join("compiletest"));
    cmd.arg("--vsc").arg(target.join("vsc")).arg("--root").arg(root);
    if bless {
        cmd.arg("--bless");
    }
    cmd.args(&filters);
    println!("$ compiletest tests/ui");
    if !cmd.status().is_ok_and(|s| s.success()) {
        return false;
    }
    only_ui || library_tests(root, &target, &[])
}

/// Type checks and borrow checks every function body in `core`, `alloc` and
/// `std`, then builds their metadata.
///
/// Compiles load the standard library from its metadata (`.vmeta`) and, like
/// rustc, don't check its bodies: they're checked here, when the library or
/// the compiler changes. A one-line program with `-Z check-dependency-bodies`
/// parses all three from source and checks them exactly as they're used.
fn check_library(root: &Path, profile: Profile) -> bool {
    println!("$ vsc -Z check-dependency-bodies (core, alloc, std)");
    let dir = profile.target_dir(root).join("library-check");
    let probe = dir.join("main.vs");
    if std::fs::create_dir_all(&dir).is_err()
        || std::fs::write(&probe, "package main\n\nfunc main() {}\n").is_err()
    {
        eprintln!("could not write {}", probe.display());
        return false;
    }
    let vsc = profile.target_dir(root).join("vsc");
    let checked = Command::new(&vsc)
        .args(["-Z", "check-dependency-bodies", "--emit=metadata", "--crate-type", "bin", "-o"])
        .arg(dir.join("main.vmeta"))
        .arg(&probe)
        .status()
        .is_ok_and(|s| s.success());
    // Builds core, alloc and std's metadata (`.vmeta`) into vsc's cache, as
    // the first compile would: once here, rather than in every test that
    // starts at the same time.
    println!("$ vsc (core, alloc and std metadata)");
    checked
        && Command::new(&vsc)
            .args(["--emit=metadata", "--crate-type", "bin", "-o"])
            .arg(dir.join("main.vmeta"))
            .arg(&probe)
            .status()
            .is_ok_and(|s| s.success())
}

/// Runs `library/coretests` (Rust's `library/coretests`) with `vertex test`:
/// `core` compiled by the back end, where `tests/ui` runs in the MIR
/// interpreter.
fn library_tests(root: &Path, target: &Path, filters: &[String]) -> bool {
    println!("$ vertex test (library/coretests)");
    Command::new(target.join("vertex"))
        .arg("test")
        .args(filters)
        .current_dir(root.join("library/coretests"))
        .status()
        .is_ok_and(|s| s.success())
}
