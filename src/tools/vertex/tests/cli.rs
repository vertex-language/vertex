//! End-to-end tests for the `vertex` CLI: scaffolding, building, running,
//! `@test` harness (sync + async + integration), transitive path deps,
//! scoped self-imports, git lockfiles, checksum verification, and `update`.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicUsize, Ordering};

static COUNTER: AtomicUsize = AtomicUsize::new(0);

fn temp_dir(label: &str) -> PathBuf {
    let n = COUNTER.fetch_add(1, Ordering::Relaxed);
    let dir = std::env::temp_dir().join(format!("vertex_cli_{label}_{}_{n}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

fn vertex_bin() -> PathBuf {
    PathBuf::from(env!("CARGO_BIN_EXE_vertex"))
}

/// The compiler `vertex` runs: `VERTEX_TEST_VSC` (`./x test` sets it to
/// the vsc it just built), else the one next to this `vertex`.
fn vsc_bin() -> PathBuf {
    if let Some(v) = std::env::var_os("VERTEX_TEST_VSC") {
        return PathBuf::from(v);
    }
    let v = vertex_bin();
    let name = if cfg!(windows) { "vsc.exe" } else { "vsc" };
    v.with_file_name(name)
}

/// `name` as an executable's file name: `name.exe` on Windows.
fn exe(name: &str) -> String {
    format!("{name}{}", std::env::consts::EXE_SUFFIX)
}

/// A `file:` URL for `path`: `file:///C:/dir` on Windows.
fn file_url(path: &Path) -> String {
    let p = path.display().to_string().replace('\\', "/");
    if p.starts_with('/') { format!("file://{p}") } else { format!("file:///{p}") }
}

fn run_vertex(cwd: &Path, home: &Path, args: &[&str]) -> Output {
    Command::new(vertex_bin())
        .args(args)
        .current_dir(cwd)
        .env("VERTEX_HOME", home)
        .env("VSC", vsc_bin())
        .output()
        .expect("failed to launch vertex binary")
}

fn run_git(cwd: &Path, args: &[&str]) {
    let out = Command::new("git")
        .args(args)
        .current_dir(cwd)
        .env("GIT_AUTHOR_NAME", "vertex-test")
        .env("GIT_AUTHOR_EMAIL", "test@vertex.invalid")
        .env("GIT_COMMITTER_NAME", "vertex-test")
        .env("GIT_COMMITTER_EMAIL", "test@vertex.invalid")
        .output()
        .expect("failed to launch git");
    assert!(
        out.status.success(),
        "git {:?} failed:\nstdout: {}\nstderr: {}",
        args,
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr),
    );
}

#[test]
fn new_run_build_test_clean_and_standalone_file() {
    let root = temp_dir("basic");
    let home = root.join("home");

    // 1. `vertex new hello` + `vertex run` + `vertex build --release` + `vertex clean`
    let out = run_vertex(&root, &home, &["new", "hello"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let app = root.join("hello");
    assert!(app.join("vs.mod").is_file());
    assert!(app.join("main.vs").is_file());
    assert!(!app.join("src").exists());
    assert!(fs::read_to_string(app.join("vs.mod")).unwrap().starts_with("name = \"hello\"\n"));

    let out = run_vertex(&app, &home, &["run"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "hello, vertex\n");

    let out = run_vertex(&app, &home, &["build", "--release"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert!(app.join("target/release").join(exe("hello")).is_file());

    let out = run_vertex(&app, &home, &["clean"]);
    assert!(out.status.success());
    assert!(!app.join("target").exists());

    // 2. `vertex new mathlib --lib` + `vertex test` (with and without filter)
    let out = run_vertex(&root, &home, &["new", "mathlib", "--lib"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let lib = root.join("mathlib");
    assert!(lib.join("mathlib.vs").is_file());

    let out = run_vertex(&lib, &home, &["test"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(stdout.contains("running 1 test"), "stdout:\n{stdout}");
    assert!(stdout.contains("test addsNumbers ... ok"), "stdout:\n{stdout}");
    assert!(stdout.contains("1 passed; 0 failed; 0 filtered out"), "stdout:\n{stdout}");

    let out = run_vertex(&lib, &home, &["test", "nomatch"]);
    assert!(out.status.success());
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(stdout.contains("0 passed; 0 failed; 1 filtered out"), "stdout:\n{stdout}");

    // 3. Standalone `vertex run script.vs -- arg1 arg2` (no vs.mod)
    let script = root.join("script.vs");
    fs::write(
        &script,
        "package main\nimport \"env\"\nfunc main() {\n    let a = env.args()\n    println(\"{} {}\", a[1], a[2])\n}\n",
    )
    .unwrap();
    let out = run_vertex(&root, &home, &["run", "script.vs", "--", "alpha", "beta"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "alpha beta\n");

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn transitive_scoped_path_deps_async_tests_and_remove() {
    let root = temp_dir("transitive");
    let home = root.join("home");

    // `@acme/core` library, with its code still in `src/`, the older layout,
    // which vertex builds with a warning. No file name is special: its one
    // file is `prefix.vs`.
    let core_dir = root.join("core");
    fs::create_dir_all(core_dir.join("src")).unwrap();
    fs::write(core_dir.join("vs.mod"), "name = \"@acme/core\"\nversion = \"0.1.0\"\n").unwrap();
    fs::write(
        core_dir.join("src/prefix.vs"),
        "package core\npublic func prefix() -> &static string { \"core\" }\n",
    )
    .unwrap();

    // `@acme/web` depends on `@acme/core`, has a child package `router`,
    // imports itself by its scoped name, and has sync + async + integration tests.
    let web_dir = root.join("web");
    fs::create_dir_all(web_dir.join("router")).unwrap();
    fs::create_dir_all(web_dir.join("tests")).unwrap();
    fs::write(
        web_dir.join("vs.mod"),
        "name = \"@acme/web\"\nversion = \"0.2.0\"\n\ndeps {\n    [\"@acme/core\"] { path = \"../core\" }\n}\n",
    )
    .unwrap();
    fs::write(
        web_dir.join("router/router.vs"),
        "package router\npublic func route() -> &static string { \"/home\" }\n\n@test\nfunc routerUnit() { assertEq(route(), \"/home\") }\n",
    )
    .unwrap();
    fs::write(
        web_dir.join("web.vs"),
        "package web\n\
         import { prefix } from \"@acme/core\"\n\
         import { route } from \"@acme/web/router\"\n\
         import \"task\"\n\n\
         public func describe() -> string {\n\
             format(\"{}:{}\", prefix(), route())\n\
         }\n\n\
         @test\n\
         async func asyncDescribe() {\n\
             let s = task.spawn(async { describe() }).await\n\
             assertEq(s.asStr(), \"core:/home\")\n\
         }\n",
    )
    .unwrap();
    fs::write(
        web_dir.join("tests/it.vs"),
        "package it\n\
         import { describe } from \"@acme/web\"\n\n\
         @test\n\
         func integrationWorks() {\n\
             assertEq(describe().asStr(), \"core:/home\")\n\
         }\n",
    )
    .unwrap();

    // A second file in `tests/`: the folder is one package, built and run once.
    fs::write(
        web_dir.join("tests/more.vs"),
        "package it\n\
         import { describe } from \"@acme/web\"\n\n\
         @test\n\
         func describeIsNotEmpty() {\n\
             assert(!describe().isEmpty())\n\
         }\n",
    )
    .unwrap();

    // Run `@acme/web`'s unit + async + child-package + integration tests.
    let out = run_vertex(&web_dir, &home, &["test"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(stdout.contains("test asyncDescribe ... ok"), "stdout:\n{stdout}");
    assert!(stdout.contains("test router.routerUnit ... ok"), "stdout:\n{stdout}");
    assert_eq!(stdout.matches("test integrationWorks ... ok").count(), 1, "stdout:\n{stdout}");
    assert_eq!(stdout.matches("test describeIsNotEmpty ... ok").count(), 1, "stdout:\n{stdout}");

    // `app` adds `@acme/web` via `vertex add`, which pulls `@acme/core` transitively.
    let app_dir = root.join("app");
    fs::create_dir_all(&app_dir).unwrap();
    let out = run_vertex(&app_dir, &home, &["init", "--name", "app"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));

    let out = run_vertex(&app_dir, &home, &["add", "../web"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    // Path dependencies aren't locked: nothing to write to `vs.sum`.
    assert!(!app_dir.join("vs.sum").exists());

    fs::write(
        app_dir.join("main.vs"),
        "package main\nimport { describe } from \"@acme/web\"\nfunc main() { println(\"{}\", describe()) }\n",
    )
    .unwrap();
    let out = run_vertex(&app_dir, &home, &["run"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "core:/home\n");

    let out = run_vertex(&app_dir, &home, &["remove", "@acme/web"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let mod_text = fs::read_to_string(app_dir.join("vs.mod")).unwrap();
    assert!(!mod_text.contains("@acme/web"));

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn cfg_gated_requires() {
    let root = temp_dir("cfg");
    let home = root.join("home");
    let os = std::env::consts::OS;
    let lib = |name: &str, body: &str| {
        let dir = root.join(name);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("vs.mod"), format!("name = \"{name}\"\nversion = \"0.1.0\"\n")).unwrap();
        fs::write(dir.join(format!("{name}.vs")), format!("package {name}\n{body}\n")).unwrap();
        dir
    };
    lib("here", "public func hello() -> &static string { \"here\" }");
    // Another platform's package: it doesn't compile here, and is never built.
    lib("elsewhere", "public func hello() -> &static string { notDefinedHere() }");

    let app_dir = root.join("app");
    fs::create_dir_all(&app_dir).unwrap();
    fs::write(
        app_dir.join("vs.mod"),
        format!(
            "name = \"app\"\n\n// For the others.\ntarget {{\n    {os} {{\n        deps {{ here {{ path = \"../here\" }} }}\n    }}\n    [\"not({os})\"] {{\n        deps {{ elsewhere {{ path = \"../elsewhere\" }} }}\n    }}\n}}\n"
        ),
    )
    .unwrap();
    fs::write(
        app_dir.join("main.vs"),
        format!(
            "package main\n\
             @cfg(target_os = \"{os}\") import {{ hello }} from \"here\"\n\
             @cfg(not(target_os = \"{os}\")) import {{ hello }} from \"elsewhere\"\n\
             func main() {{ println(\"{{}}\", hello()) }}\n"
        ),
    )
    .unwrap();
    let out = run_vertex(&app_dir, &home, &["run"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "here\n");

    // A git dependency for no target here: `vertex add` locks it all the
    // same, so `vs.sum` is the same on every platform, and builds keep it.
    let repo = lib("faraway", "public func far() -> int { 1 }");
    run_git(&repo, &["init", "-q", "-b", "main"]);
    run_git(&repo, &["add", "."]);
    run_git(&repo, &["commit", "-q", "-m", "init"]);
    let url = file_url(&repo);
    let out = run_vertex(&app_dir, &home, &["add", &url, "--target", "target_os = \"nowhere\""]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let mod_text = fs::read_to_string(app_dir.join("vs.mod")).unwrap();
    assert!(mod_text.contains("faraway"), "{mod_text}");
    assert!(mod_text.contains("// For the others.\n"), "{mod_text}");
    let sum = fs::read_to_string(app_dir.join("vs.sum")).unwrap();
    assert!(sum.contains("version = 2") && sum.contains("[\"faraway\"]") && sum.contains("git+file://"), "{sum}");
    let out = run_vertex(&app_dir, &home, &["run"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(fs::read_to_string(app_dir.join("vs.sum")).unwrap(), sum);

    let out = run_vertex(&app_dir, &home, &["remove", "faraway"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert!(!app_dir.join("vs.sum").exists());
    assert!(!fs::read_to_string(app_dir.join("vs.mod")).unwrap().contains("faraway"));

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn procedural_macros_from_a_type_macro_module() {
    let root = temp_dir("macros");
    let home = root.join("home");
    let write = |dir: &str, file: &str, text: &str| {
        let dir = root.join(dir);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join(file), text).unwrap();
    };
    // A library the macros use, as a derive uses `syntax`.
    write("words", "vs.mod", "name = \"words\"\nversion = \"0.1.0\"\n");
    write("words", "words.vs", "package words\npublic func greeting(name: &string) -> string { format(\"hello from {name}\") }\n");
    write("shout", "vs.mod", "name = \"shout\"\nversion = \"0.1.0\"\nkind = \"macro\"\n\ndeps {\n    words { path = \"../words\" }\n}\n");
    write(
        "shout",
        "shout.vs",
        r#"package shout

import { TokenStream, TokenTree, Diagnostic } from "macros"
import { greeting } from "words"

/// `answer()` is 42; `answer(x)` is `x * 2`.
@macro
public func answer(input: TokenStream) -> TokenStream {
    if input.isEmpty() {
        return "40 + 2".parse().unwrap()
    }
    format("{input} * 2").parse().unwrap()
}

@deriveMacro(Hello, attributes(hello))
public func deriveHello(input: TokenStream) -> TokenStream {
    var next = false
    for t in input {
        if let TokenTree.Ident(i) = t {
            if next {
                let text = greeting(i.name())
                return format("implement {i} {{ public func hello(&self) -> string {{ {text:?}.toString() }} }}").parse().unwrap()
            }
            next = i == "struct" || i == "enum"
        }
    }
    TokenStream.new()
}

@attributeMacro
public func renamed(attr: TokenStream, item: TokenStream) -> TokenStream {
    var out = TokenStream.new()
    var next = false
    for t in item {
        if next {
            out.extend(attr.clone())
            next = false
            continue
        }
        if let TokenTree.Ident(i) = &t {
            next = i == "func"
        }
        out.push(t)
    }
    out
}

@macro
public func refuse(input: TokenStream) -> TokenStream {
    if input.isEmpty() {
        panic("refuse needs something to refuse")
    }
    Diagnostic.error(input.trees()[0].span(), "refused").help("give it nothing instead").emit()
    TokenStream.new()
}
"#,
    );
    write("app", "vs.mod", "name = \"app\"\nversion = \"0.1.0\"\n\ndeps {\n    shout { path = \"../shout\" }\n}\n");
    write(
        "app",
        "main.vs",
        r#"package main

import { answer, Hello, renamed } from "shout"

@derive(Hello, Debug)
struct Point {
    x: int32
    @hello(ignored)
    y: int32
}

@renamed(doubled)
func twice(n: int32) -> int32 { n * 2 }

func main() {
    let x = 5
    let p = Point { x: 1, y: 2 }
    println("{} {}", answer(), answer(x))
    println("{} {p:?}", p.hello())
    println("{}", doubled(4))
}
"#,
    );
    let app = root.join("app");
    let out = run_vertex(&app, &home, &["run"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "42 10\nhello from Point Point { x: 1, y: 2 }\n8\n");

    // A macro's panic and its own errors are compile errors at the call.
    write(
        "app",
        "main.vs",
        "package main\nimport { refuse } from \"shout\"\nfunc main() {\n    refuse()\n    refuse(this)\n}\n",
    );
    let out = run_vertex(&app, &home, &["build"]);
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(!out.status.success());
    assert!(err.contains("error: the procedural macro `refuse` panicked"), "{err}");
    assert!(err.contains("message: refuse needs something to refuse"), "{err}");
    assert!(err.contains("error: refused\n") && err.contains("main.vs:5:12"), "{err}");
    assert!(err.contains("help: give it nothing instead"), "{err}");

    // On its own it builds as the program the compiler runs.
    let out = run_vertex(&root.join("shout"), &home, &["build"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert!(root.join("shout/target/debug").join(exe("shout-macros")).is_file());

    // Its unit tests call the macro functions; its `tests/` use the macros.
    write(
        "shout",
        "unit.vs",
        "package shout\n@test\nfunc doubles() { assertEq(answer(\"7\".parse().unwrap()).toString(), \"7 * 2\") }\n",
    );
    write(
        "shout/tests",
        "use.vs",
        "package shout_tests\nimport { answer } from \"shout\"\n@test\nfunc answers() { assertEq(answer(), 42) }\n",
    );
    let out = run_vertex(&root.join("shout"), &home, &["test"]);
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert!(out.status.success(), "stdout: {stdout}\nstderr: {}", String::from_utf8_lossy(&out.stderr));
    assert!(stdout.contains("test doubles ... ok") && stdout.contains("test answers ... ok"), "{stdout}");

    // A library can re-export a procedural macro alongside a trait of the
    // same name (`public import { Hello } from "shout"`, like serde's
    // `pub use serde_derive::Serialize`), as well as regular items.
    write(
        "facade",
        "vs.mod",
        "name = \"facade\"\nversion = \"0.1.0\"\n\ndeps {\n    shout {\n        path = \"../shout\"\n        optional = true\n    }\n}\n\nfeatures {\n    derive { \"shout\" }\n}\n",
    );
    write(
        "facade/sub",
        "sub.vs",
        "package sub\npublic func helper() -> int32 { 99 }\n",
    );
    write(
        "facade",
        "facade.vs",
        "package facade\n\
         @cfg(feature = \"derive\")\n\
         public import { Hello, answer } from \"shout\"\n\
         public import { helper } from \"./sub\"\n\
         public trait Hello {\n\
             func greet(&self) -> string\n\
         }\n",
    );
    write(
        "consumer",
        "vs.mod",
        "name = \"consumer\"\nversion = \"0.1.0\"\n\ndeps {\n    facade {\n        path = \"../facade\"\n        features { \"derive\" }\n    }\n}\n",
    );
    write(
        "consumer",
        "main.vs",
        "package main\n\
         import { Hello, answer, helper } from \"facade\"\n\
         @derive(Hello)\n\
         struct Boxed {\n\
             v: int32\n\
         }\n\
         implement Hello for Boxed {\n\
             func greet(&self) -> string { self.hello() }\n\
         }\n\
         func main() {\n\
             let b = Boxed { v: 1 }\n\
             println(\"{} {} {}\", b.greet(), answer(), helper())\n\
         }\n",
    );
    let out = run_vertex(&root.join("consumer"), &home, &["run"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "hello from Boxed 42 99\n");

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn features_unify_across_the_graph() {
    let root = temp_dir("features");
    let home = root.join("home");
    let write = |dir: &str, file: &str, text: &str| {
        let dir = root.join(dir);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join(file), text).unwrap();
    };
    // `extra` doesn't compile: it's only built when a feature asks for it.
    write("extra", "vs.mod", "name = \"extra\"\n");
    write("extra", "extra.vs", "package extra\npublic func more() -> &static string { notDefined() }\n");
    write("fmt", "vs.mod", "name = \"fmt\"\ndefaultFeatures { \"color\" }\nfeatures {\n    color {}\n    fancy {}\n}\n");
    write(
        "fmt",
        "fmt.vs",
        "package fmt\n\
         public func describe() -> string {\n\
             var s = String.from(\"fmt\")\n\
             if cfg(feature = \"color\") { s.pushStr(\" color\") }\n\
             if cfg(feature = \"fancy\") { s.pushStr(\" fancy\") }\n\
             s\n\
         }\n",
    );
    write(
        "lib",
        "vs.mod",
        "name = \"lib\"\ndefaultFeatures { \"std\" }\nfeatures {\n    std {}\n    pretty { \"fmt/fancy\" }\n    more { \"extra\" }\n}\ndeps {\n    fmt {\n        path = \"../fmt\"\n        defaultFeatures = false\n    }\n    extra {\n        path = \"../extra\"\n        optional = true\n    }\n}\n",
    );
    write(
        "lib",
        "lib.vs",
        "package lib\nimport { describe } from \"fmt\"\n\
         public func report() -> string {\n\
             var s = describe()\n\
             if cfg(feature = \"std\") { s.pushStr(\" std\") }\n\
             s\n\
         }\n",
    );
    write("app", "vs.mod", "name = \"app\"\nfeatures {\n    loud {}\n}\ndeps {\n    lib { path = \"../lib\" }\n}\n");
    write(
        "app",
        "main.vs",
        "package main\nimport { report } from \"lib\"\n\
         func main() {\n\
             println(\"{}\", report())\n\
             if cfg(feature = \"loud\") { println(\"loud\") }\n\
         }\n",
    );
    let app = root.join("app");
    let run = |args: &[&str]| {
        let out = run_vertex(&app, &home, args);
        assert!(out.status.success(), "{args:?}: {}", String::from_utf8_lossy(&out.stderr));
        String::from_utf8_lossy(&out.stdout).into_owned()
    };
    // `lib`'s default `std`; `fmt` without its default `color`.
    assert_eq!(run(&["run"]), "fmt std\n");
    assert_eq!(run(&["run", "--features", "loud"]), "fmt std\nloud\n");

    // Another module asking for `fmt`'s defaults turns them on for all.
    write("app", "vs.mod", "name = \"app\"\nfeatures { loud {} }\ndeps {\n    lib {\n        path = \"../lib\"\n        features { \"pretty\" }\n    }\n    fmt { path = \"../fmt\" }\n}\n");
    assert_eq!(run(&["run"]), "fmt color fancy std\n");
    write("app", "vs.mod", "name = \"app\"\ndefaultFeatures { \"loud\" }\nfeatures { loud {} }\ndeps {\n    lib {\n        path = \"../lib\"\n        defaultFeatures = false\n    }\n}\n");
    assert_eq!(run(&["run"]), "fmt\nloud\n");
    assert_eq!(run(&["run", "--no-default"]), "fmt\n");

    // An optional dependency is built once a feature turns it on.
    write("app", "vs.mod", "name = \"app\"\ndeps {\n    lib {\n        path = \"../lib\"\n        features { \"more\" }\n    }\n}\n");
    let out = run_vertex(&app, &home, &["build"]);
    assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("dependency `extra` failed to compile"));

    write("app", "vs.mod", "name = \"app\"\ndeps {\n    lib {\n        path = \"../lib\"\n        features { \"nope\" }\n    }\n}\n");
    let out = run_vertex(&app, &home, &["build"]);
    assert!(String::from_utf8_lossy(&out.stderr).contains("`lib` has no feature `nope`"), "{}", String::from_utf8_lossy(&out.stderr));
    let out = run_vertex(&app, &home, &["build", "--features", "nope"]);
    assert!(String::from_utf8_lossy(&out.stderr).contains("`app` has no feature `nope`"), "{}", String::from_utf8_lossy(&out.stderr));

    // `vertex add` writes the options.
    let out = run_vertex(&app, &home, &["add", "../fmt", "-F", "fancy", "--no-default"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let text = fs::read_to_string(app.join("vs.mod")).unwrap();
    assert!(text.contains("features { \"fancy\" }") && text.contains("defaultFeatures = false"), "{text}");

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn git_dependency_tag_lock_checksum_and_update() {
    let root = temp_dir("gitdep");
    let home = root.join("home");

    // Create a local git repo `greeter` with two commits and a tag.
    let repo = root.join("greeter-repo");
    fs::create_dir_all(&repo).unwrap();
    run_git(&repo, &["init", "-b", "main"]);
    fs::write(repo.join("vs.mod"), "name = \"greeter\"\nversion = \"0.1.0\"\n").unwrap();
    fs::write(
        repo.join("greeter.vs"),
        "package greeter\npublic func greeting() -> &static string { \"hello v1\" }\n",
    )
    .unwrap();
    run_git(&repo, &["add", "."]);
    run_git(&repo, &["commit", "-m", "v1"]);
    run_git(&repo, &["tag", "v0.1.0"]);

    fs::write(
        repo.join("greeter.vs"),
        "package greeter\npublic func greeting() -> &static string { \"hello v2\" }\n",
    )
    .unwrap();
    run_git(&repo, &["add", "."]);
    run_git(&repo, &["commit", "-m", "v2"]);

    let repo_url = file_url(&repo);

    let app = root.join("consumer");
    fs::create_dir_all(&app).unwrap();
    let out = run_vertex(&app, &home, &["init", "--name", "consumer"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));

    // 1. Add pinned to tag v0.1.0 -> gets "hello v1"
    let out = run_vertex(
        &app,
        &home,
        &["add", &repo_url, "--tag", "v0.1.0"],
    );
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    fs::write(
        app.join("main.vs"),
        "package main\nimport { greeting } from \"greeter\"\nfunc main() { println(\"{}\", greeting()) }\n",
    )
    .unwrap();
    let out = run_vertex(&app, &home, &["run"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "hello v1\n");

    // 2. `vs.sum` locks the tag's commit in Pkl format; corrupting its
    // checksum is rejected on build.
    let sum_path = app.join("vs.sum");
    let orig_sum = fs::read_to_string(&sum_path).unwrap();
    assert!(orig_sum.contains("version = 2") && orig_sum.contains("[\"greeter\"]"), "{orig_sum}");
    assert!(orig_sum.contains("git+file://") && orig_sum.contains("?tag=v0.1.0#") && orig_sum.contains("sha256:"), "{orig_sum}");
    let bad_sum = orig_sum.replace("sha256:", "sha256:deadbeef");
    fs::write(&sum_path, bad_sum).unwrap();
    let out = run_vertex(&app, &home, &["build"]);
    assert!(!out.status.success());
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("checksum mismatch"),
        "stderr: {}",
        String::from_utf8_lossy(&out.stderr),
    );
    fs::write(&sum_path, orig_sum).unwrap();

    // 3. Switch to `--branch main`: locks at v2, stays at v2 after v3 is pushed,
    // then `vertex update greeter` moves the lock forward to v3.
    let out = run_vertex(
        &app,
        &home,
        &["add", &repo_url, "--branch", "main"],
    );
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let out = run_vertex(&app, &home, &["run"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "hello v2\n");

    fs::write(
        repo.join("greeter.vs"),
        "package greeter\npublic func greeting() -> &static string { \"hello v3\" }\n",
    )
    .unwrap();
    run_git(&repo, &["add", "."]);
    run_git(&repo, &["commit", "-m", "v3"]);

    // Still locked at v2 before update.
    let out = run_vertex(&app, &home, &["run"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "hello v2\n");

    // `vertex update greeter` fetches v3 and updates vs.sum.
    let out = run_vertex(&app, &home, &["update", "greeter"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let out = run_vertex(&app, &home, &["run"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "hello v3\n");

    let _ = fs::remove_dir_all(&root);
}

#[test]
fn programs_inside_a_module_and_edits_that_keep_comments() {
    let root = temp_dir("programs");
    let home = root.join("home");

    // `shapes` is a library with two programs under `examples/`, one of which
    // has a child package of its own. One `vs.mod` covers all of it.
    let m = root.join("shapes");
    fs::create_dir_all(m.join("examples/area")).unwrap();
    fs::create_dir_all(m.join("examples/twice/util")).unwrap();
    let manifest = "// Shapes and their areas.\nname = \"shapes\" // the library\nversion = \"0.1.0\"\n";
    fs::write(m.join("vs.mod"), manifest).unwrap();
    fs::write(m.join("shapes.vs"), "package shapes\npublic func area(w: int64, h: int64) -> int64 { w * h }\n").unwrap();
    fs::write(
        m.join("examples/area/main.vs"),
        "package main\nimport { area } from \"shapes\"\nfunc main() { println(\"{}\", area(3, 4)) }\n",
    )
    .unwrap();
    fs::write(
        m.join("examples/twice/main.vs"),
        "package main\nimport { area } from \"shapes\"\nimport { double } from \"./util\"\nfunc main() { println(\"{}\", double(area(1, 2))) }\n",
    )
    .unwrap();
    fs::write(m.join("examples/twice/util/util.vs"), "package util\npublic func double(x: int64) -> int64 { x * 2 }\n").unwrap();

    // `vertex build` builds the library and both programs.
    let out = run_vertex(&m, &home, &["build"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert!(m.join("target/debug").join(exe("area")).is_file());
    assert!(m.join("target/debug").join(exe("twice")).is_file());

    // `vertex run DIR`, `vertex run` inside a program's folder, and `vertex run .`.
    let out = run_vertex(&m, &home, &["run", "./examples/area"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "12\n");
    let out = run_vertex(&m.join("examples/twice"), &home, &["run"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "4\n");
    let out = run_vertex(&m.join("examples/twice/util"), &home, &["run", "."]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(String::from_utf8_lossy(&out.stdout), "4\n");

    // At the top, with two programs, `vertex run` asks which.
    let out = run_vertex(&m, &home, &["run"]);
    assert!(!out.status.success());
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(stderr.contains("several programs") && stderr.contains("vertex run ./examples/area"), "stderr: {stderr}");

    // `vertex add` and `vertex remove` touch only the `require` lines.
    let other = root.join("other");
    fs::create_dir_all(&other).unwrap();
    fs::write(other.join("vs.mod"), "name = \"other\"\n").unwrap();
    fs::write(other.join("other.vs"), "package other\npublic func one() -> int64 { 1 }\n").unwrap();
    let out = run_vertex(&m, &home, &["add", "../other"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let added_text = fs::read_to_string(m.join("vs.mod")).unwrap();
    assert!(added_text.contains("// Shapes and their areas.") && added_text.contains("// the library") && added_text.contains("other { path = \"../other\" }"), "{added_text}");
    let out = run_vertex(&m, &home, &["remove", "other"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let removed_text = fs::read_to_string(m.join("vs.mod")).unwrap();
    assert!(removed_text.contains("// Shapes and their areas.") && removed_text.contains("// the library") && !removed_text.contains("other"), "{removed_text}");

    let _ = fs::remove_dir_all(&root);
}

/// Every `tests/std/NAME.vs` is a program using the standard library: run
/// with `vertex run NAME.vs`, all at once (as `vertex run` must allow), it
/// must print `NAME.stdout`.
#[test]
fn std_programs_print_expected_output() {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../tests/std");
    let mut programs: Vec<PathBuf> = fs::read_dir(&dir)
        .unwrap()
        .map(|e| e.unwrap().path())
        .filter(|p| p.extension().is_some_and(|x| x == "vs"))
        .collect();
    programs.sort();
    assert!(!programs.is_empty(), "no programs in {}", dir.display());
    let root = temp_dir("std");
    let home = root.join("home");
    let failures: Vec<String> = std::thread::scope(|s| {
        let handles: Vec<_> = programs
            .iter()
            .map(|program| {
                let (root, home) = (&root, &home);
                s.spawn(move || {
                    let name = program.file_stem().unwrap().to_str().unwrap().to_string();
                    // Each in its own folder, so the files aren't one package.
                    let work = root.join(&name);
                    fs::create_dir_all(&work).unwrap();
                    fs::copy(program, work.join("main.vs")).unwrap();
                    let out = run_vertex(&work, home, &["run", "main.vs"]);
                    let expected = fs::read_to_string(program.with_extension("stdout")).unwrap_or_default();
                    let stdout = String::from_utf8_lossy(&out.stdout);
                    if out.status.success() && stdout == expected {
                        None
                    } else {
                        Some(format!(
                            "{name}: exit {:?}\n--- expected\n{expected}--- stdout\n{stdout}--- stderr\n{}",
                            out.status.code(),
                            String::from_utf8_lossy(&out.stderr)
                        ))
                    }
                })
            })
            .collect();
        handles.into_iter().filter_map(|h| h.join().unwrap()).collect()
    });
    let _ = fs::remove_dir_all(&root);
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

/// An optimized executable split into several codegen units links and runs:
/// each unit keeps what the others call, rather than treating itself as the
/// whole program and hiding everything but `main`.
#[test]
fn optimized_build_with_several_codegen_units() {
    let work = temp_dir("opt_cgus");
    fs::create_dir_all(&work).unwrap();
    fs::write(
        work.join("main.vs"),
        "package main\n\nfunc helper(x: int32) -> int32 {\n    x * 2\n}\n\nfunc main() {\n    println(\"{}\", helper(21))\n}\n",
    )
    .unwrap();
    for units in ["1", "2", "4"] {
        let _ = fs::remove_file(work.join(exe("main")));
        let build = Command::new(vsc_bin())
            .args(["-O", "-C", &format!("codegen-units={units}"), "main.vs", "-o", &exe("main")])
            .current_dir(&work)
            .output()
            .unwrap();
        assert!(build.status.success(), "{units} units: {}", String::from_utf8_lossy(&build.stderr));
        let run = Command::new(work.join(exe("main"))).output().unwrap();
        assert_eq!(String::from_utf8_lossy(&run.stdout), "42\n", "{units} units");
    }
    let _ = fs::remove_dir_all(&work);
}

#[test]
fn v2_dev_deps_patch_locked_offline_sync_tree_and_hyphens() {
    let root = temp_dir("v2_features");
    let home = root.join("home");

    // 1. Hyphenated scoped module `@my-org/my-lib` (tests §3.3 vsc hyphen support).
    let hlib = root.join("my-lib");
    fs::create_dir_all(&hlib).unwrap();
    fs::write(hlib.join("vs.mod"), "name = \"@my-org/my-lib\"\nversion = \"0.1.0\"\n").unwrap();
    fs::write(
        hlib.join("my_lib.vs"),
        "package my_lib\npublic func magic() -> int64 { 77 }\n",
    )
    .unwrap();

    // 2. Test-only helper for `devDeps`.
    let devlib = root.join("testutil");
    fs::create_dir_all(&devlib).unwrap();
    fs::write(devlib.join("vs.mod"), "name = \"testutil\"\nversion = \"0.1.0\"\n").unwrap();
    fs::write(
        devlib.join("testutil.vs"),
        "package testutil\npublic func expected() -> int64 { 77 }\n",
    )
    .unwrap();

    // 3. Git dependency `greet` + local patched fork `greet-local`.
    let repo = root.join("greet-repo");
    fs::create_dir_all(&repo).unwrap();
    run_git(&repo, &["init", "-b", "main"]);
    fs::write(repo.join("vs.mod"), "name = \"greet\"\nversion = \"0.1.0\"\n").unwrap();
    fs::write(repo.join("greet.vs"), "package greet\npublic func msg() -> &static string { \"from-git\" }\n").unwrap();
    run_git(&repo, &["add", "."]);
    run_git(&repo, &["commit", "-m", "init"]);
    let repo_url = file_url(&repo);

    let local_fork = root.join("greet-local");
    fs::create_dir_all(&local_fork).unwrap();
    fs::write(local_fork.join("vs.mod"), "name = \"greet\"\nversion = \"0.1.0\"\n").unwrap();
    fs::write(local_fork.join("greet.vs"), "package greet\npublic func msg() -> &static string { \"from-patch\" }\n").unwrap();

    // 4. App module using multi-add, devDeps, hyphenated import, sync, tree, --locked, --offline, patch.
    let app = root.join("app");
    fs::create_dir_all(app.join("tests")).unwrap();
    let out = run_vertex(&app, &home, &["init", "--lib", "--name", "app"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));

    // Multi-package add (`../my-lib` and git repo).
    let out = run_vertex(&app, &home, &["add", "../my-lib", &repo_url]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let out = run_vertex(&app, &home, &["add", "--dev", "../testutil"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));

    // Unaliased import of hyphenated module must fail with helpful alias suggestion.
    fs::write(
        app.join("app.vs"),
        "package app\nimport \"@my-org/my-lib\"\npublic func val() -> int64 { 0 }\n",
    )
    .unwrap();
    let out = run_vertex(&app, &home, &["build"]);
    assert!(!out.status.success());
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(err.contains("needs an alias") && err.contains("import my_lib from \"@my-org/my-lib\""), "{err}");

    // Aliased import + git dep compiles and runs tests using `devDeps`.
    fs::write(
        app.join("app.vs"),
        "package app\n\
         import mylib from \"@my-org/my-lib\"\n\
         import { msg } from \"greet\"\n\
         public func val() -> int64 { mylib.magic() }\n\
         public func who() -> &static string { msg() }\n",
    )
    .unwrap();
    fs::write(
        app.join("tests/it.vs"),
        "package app_tests\n\
         import { val, who } from \"app\"\n\
         import { expected } from \"testutil\"\n\
         @test\n\
         func checksDevDepAndHyphen() {\n\
             assertEq(val(), expected())\n\
             assertEq(who(), \"from-git\")\n\
         }\n",
    )
    .unwrap();

    // `vertex test --locked --offline` succeeds cleanly using cached lockfile.
    let out = run_vertex(&app, &home, &["test", "--locked", "--offline"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert!(String::from_utf8_lossy(&out.stdout).contains("checksDevDepAndHyphen ... ok"));

    // `vertex sync --offline` and `vertex tree --locked --offline` work.
    let out = run_vertex(&app, &home, &["sync", "--offline"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let out = run_vertex(&app, &home, &["tree", "--locked", "--offline"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let tree_out = String::from_utf8_lossy(&out.stdout);
    assert!(tree_out.contains("greet v0.1.0") && tree_out.contains("testutil v0.1.0") && tree_out.contains("[dev]"), "{tree_out}");

    // Removing `vs.sum` makes `--locked` fail cleanly.
    let sum_path = app.join("vs.sum");
    let orig_sum = fs::read_to_string(&sum_path).unwrap();
    fs::remove_file(&sum_path).unwrap();
    let out = run_vertex(&app, &home, &["build", "--locked"]);
    assert!(!out.status.success());
    assert!(String::from_utf8_lossy(&out.stderr).contains("`--locked`"));
    fs::write(&sum_path, &orig_sum).unwrap();

    // Root `patch` overrides `greet` with local `../greet-local` WITHOUT changing `vs.sum`!
    let mut mod_text = fs::read_to_string(app.join("vs.mod")).unwrap();
    mod_text.push_str("\npatch {\n    greet { path = \"../greet-local\" }\n}\n");
    fs::write(app.join("vs.mod"), &mod_text).unwrap();
    fs::write(
        app.join("tests/it.vs"),
        "package app_tests\n\
         import { who } from \"app\"\n\
         @test\n\
         func checksPatched() { assertEq(who(), \"from-patch\") }\n",
    )
    .unwrap();
    let out = run_vertex(&app, &home, &["test", "--locked"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    assert_eq!(fs::read_to_string(&sum_path).unwrap(), orig_sum);

    // Multi-remove (`vertex rm testutil @my-org/my-lib`).
    let out = run_vertex(&app, &home, &["rm", "testutil", "@my-org/my-lib"]);
    assert!(out.status.success(), "stderr: {}", String::from_utf8_lossy(&out.stderr));
    let after_rm = fs::read_to_string(app.join("vs.mod")).unwrap();
    assert!(!after_rm.contains("testutil") && !after_rm.contains("@my-org/my-lib"), "{after_rm}");

    let _ = fs::remove_dir_all(&root);
}

/// Builds each program in the `tests/` folders `dirs` with `vsc` and `args`
/// (in its own folder under `root`), runs it, and reports each that doesn't
/// build, fails, or prints other than its `.stdout` file.
#[cfg(any(unix, windows))]
fn program_failures(root: &Path, dirs: &[&str], args: &[&str]) -> Vec<String> {
    program_failures_with_env(root, dirs, args, &[])
}

#[cfg(any(unix, windows))]
fn program_failures_with_env(root: &Path, dirs: &[&str], args: &[&str], envs: &[(&str, &str)]) -> Vec<String> {
    let tests = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../tests");
    let mut programs: Vec<PathBuf> = dirs
        .iter()
        .flat_map(|d| fs::read_dir(tests.join(d)).unwrap())
        .map(|e| e.unwrap().path())
        .filter(|p| p.extension().is_some_and(|x| x == "vs"))
        .collect();
    programs.sort();
    std::thread::scope(|s| {
        let handles: Vec<_> = programs
            .iter()
            .map(|program| {
                let root = &root;
                s.spawn(move || {
                    let name = program.file_stem().unwrap().to_str().unwrap().to_string();
                    let work = root.join(&name);
                    fs::create_dir_all(&work).unwrap();
                    fs::copy(program, work.join("main.vs")).unwrap();
                    let build = Command::new(vsc_bin())
                        .args(args)
                        .args(["main.vs", "-o", &exe("main")])
                        .current_dir(&work)
                        .output()
                        .unwrap();
                    if !build.status.success() {
                        return Some(format!("{name}: build failed\n{}", String::from_utf8_lossy(&build.stderr)));
                    }
                    let mut run_cmd = Command::new(work.join(exe("main")));
                    for &(k, v) in envs {
                        run_cmd.env(k, v);
                    }
                    let run = run_cmd.output().unwrap();
                    let expected = fs::read_to_string(program.with_extension("stdout")).unwrap_or_default();
                    let stdout = String::from_utf8_lossy(&run.stdout);
                    if run.status.success() && stdout == expected {
                        None
                    } else {
                        Some(format!(
                            "{name}: exit {:?}\n--- expected\n{expected}--- stdout\n{stdout}--- stderr\n{}",
                            run.status.code(),
                            String::from_utf8_lossy(&run.stderr)
                        ))
                    }
                })
            })
            .collect();
        handles.into_iter().filter_map(|h| h.join().unwrap()).collect()
    })
}

/// The `tests/std` programs print what they should when linked by the
/// system linker (`cc`), the default outside macOS.
#[cfg(all(unix, not(target_os = "macos")))]
#[test]
fn std_programs_with_the_system_linker() {
    let root = temp_dir("system_linker");
    let failures = program_failures(&root, &["std"], &[]);
    assert!(failures.is_empty(), "{}", failures.join("\n"));
    let _ = fs::remove_dir_all(&root);
}

/// On Windows, where vsc always links itself against the system DLLs, the
/// `tests/std` programs print what they should.
#[cfg(windows)]
#[test]
fn std_programs_on_windows() {
    let root = temp_dir("windows");
    let failures = program_failures(&root, &["std"], &[]);
    assert!(failures.is_empty(), "{}", failures.join("\n"));
    let _ = fs::remove_dir_all(&root);
}

/// The `tests/gpu` programs print what they should on this machine's GPU:
/// Metal on macOS, an NVIDIA GPU through the CUDA driver or an AMD GPU
/// through HIP on Linux, or the CPU fallback automatically when no hardware
/// GPU is present. When `VERTEX_REQUIRE_GPU` is set (as on the T4 box),
/// forces the hardware backend so a missing driver fails rather than
/// silently falling back: `VERTEX_REQUIRE_GPU=hip` for an AMD GPU.
#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn gpu_programs() {
    let root = temp_dir("gpu_programs");
    let required = std::env::var("VERTEX_REQUIRE_GPU").ok();
    let envs: Vec<(&str, &str)> = match required.as_deref() {
        None => vec![],
        Some(_) if cfg!(target_os = "macos") => vec![("VERTEX_GPU", "metal")],
        Some("hip") => vec![("VERTEX_GPU", "hip")],
        Some(_) => vec![("VERTEX_GPU", "cuda")],
    };
    let failures = program_failures_with_env(&root, &["gpu"], &[], &envs);
    assert!(failures.is_empty(), "{}", failures.join("\n"));
    let _ = fs::remove_dir_all(&root);
}

/// Every `tests/gpu` program prints the exact same output on the CPU fallback
/// (`VERTEX_GPU=cpu`), with no GPU hardware required (`proposed_vertex_gpu.md` §6.5).
#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn gpu_programs_on_cpu_fallback() {
    let root = temp_dir("gpu_programs_cpu");
    let failures = program_failures_with_env(&root, &["gpu"], &[], &[("VERTEX_GPU", "cpu")]);
    assert!(failures.is_empty(), "{}", failures.join("\n"));
    let _ = fs::remove_dir_all(&root);
}

/// `--gpu-check` (`-Z gpu-check`) passes on every race-free `tests/gpu`
/// program, catches both device-buffer and `group var` data races in
/// `vertex run --gpu-check`, and runs GPU `@test`s in `vertex test` and
/// `vertex test --gpu-check` on the CPU fallback (`proposed_vertex_gpu.md` §6.5).
#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn gpu_check_cli_and_tests() {
    // 1. All `tests/gpu` programs pass with zero false positives under `-Z gpu-check`.
    let root = temp_dir("gpu_check_all");
    let failures = program_failures_with_env(
        &root,
        &["gpu"],
        &["-Z", "gpu-check"],
        &[("VERTEX_GPU", "cpu"), ("VERTEX_GPU_CHECK", "1")],
    );
    assert!(failures.is_empty(), "{}", failures.join("\n"));
    let _ = fs::remove_dir_all(&root);

    // 2. `vertex run --gpu-check` catches device-buffer and `group var` races
    //    while passing on a properly synchronized kernel.
    let race_dir = temp_dir("gpu_check_races");
    fs::create_dir_all(&race_dir).unwrap();
    let race_file = race_dir.join("races.vs");
    fs::write(
        &race_file,
        r#"package main

import "gpu"

kernel func deviceWriteRace(xs: &mut [uint32]) {
    xs[0] = gpu.index() as uint32
}

@groupSize(64)
kernel func groupRace(xs: &mut [uint32]) {
    group var tile: [uint32; 64]
    let l = gpu.localIndex()
    tile[l] = l as uint32
    xs[gpu.index()] = tile[63 - l]
}

@groupSize(64)
kernel func groupOk(xs: &mut [uint32]) {
    group var tile: [uint32; 64]
    let l = gpu.localIndex()
    tile[l] = l as uint32
    gpu.barrier()
    xs[gpu.index()] = tile[63 - l]
}

func show(tag: &string, r: gpu.Result<()>) {
    match r {
        Ok(()) => println("{}: ok", tag)
        Err(gpu.Error.Panic { kernel, message, .. }) => println("{}: {} => {}", tag, kernel, message)
        Err(e) => println("{}: {:?}", tag, e)
    }
}

func main() {
    var xs: Vec<uint32> = vec[0; 64]
    show("device", deviceWriteRace.launchBlocking(64, (&mut xs,)))
    show("group", groupRace.launchBlocking(64, (&mut xs,)))
    show("ok", groupOk.launchBlocking(64, (&mut xs,)))
}
"#,
    )
    .unwrap();
    let out = Command::new(vertex_bin())
        .args(["run", "--gpu-check", "races.vs"])
        .current_dir(&race_dir)
        .env("VSC", vsc_bin())
        .output()
        .unwrap();
    let stdout = String::from_utf8_lossy(&out.stdout);
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert!(out.status.success(), "vertex run --gpu-check failed:\nstdout:\n{stdout}\nstderr:\n{stderr}");
    assert!(stdout.contains("device: deviceWriteRace => data race detected"), "{stdout}");
    assert!(stdout.contains("group: groupRace => data race detected"), "{stdout}");
    assert!(stdout.contains("ok: ok"), "{stdout}");
    let _ = fs::remove_dir_all(&race_dir);

    // 3. `vertex test` with `VERTEX_GPU=cpu` and `vertex test --gpu-check` pass
    //    on a module whose `@test` functions launch GPU kernels.
    let mod_dir = temp_dir("gpu_unit_tests");
    fs::create_dir_all(&mod_dir).unwrap();
    fs::write(mod_dir.join("vs.mod"), "name = \"gputest\"\nversion = \"0.1.0\"\n").unwrap();
    fs::write(
        mod_dir.join("gputest.vs"),
        r#"package gputest

import "gpu"
import "gpu/subgroup"

@groupSize(64)
kernel func addOne(xs: &mut [float32]) {
    group var tile: [float32; 64]
    let l = gpu.localIndex()
    let i = gpu.index()
    tile[l] = if i < xs.len() { xs[i] + 1.0 } else { 0.0 }
    gpu.barrier()
    if i < xs.len() {
        xs[i] = tile[l]
    }
}

@test
func runsOnCpuFallback() {
    var xs: Vec<float32> = vec[1.0, 2.0, 3.0, 4.0]
    addOne.launchBlocking(xs.len(), (&mut xs,)).unwrap()
    assertEq(xs[0], 2.0)
    assertEq(xs[3], 5.0)
}
"#,
    )
    .unwrap();
    let t_cpu = Command::new(vertex_bin())
        .arg("test")
        .current_dir(&mod_dir)
        .env("VSC", vsc_bin())
        .env("VERTEX_GPU", "cpu")
        .output()
        .unwrap();
    assert!(
        t_cpu.status.success(),
        "vertex test (VERTEX_GPU=cpu) failed:\n{}\n{}",
        String::from_utf8_lossy(&t_cpu.stdout),
        String::from_utf8_lossy(&t_cpu.stderr),
    );
    let t_chk = Command::new(vertex_bin())
        .args(["test", "--gpu-check"])
        .current_dir(&mod_dir)
        .env("VSC", vsc_bin())
        .output()
        .unwrap();
    assert!(
        t_chk.status.success(),
        "vertex test --gpu-check failed:\n{}\n{}",
        String::from_utf8_lossy(&t_chk.stdout),
        String::from_utf8_lossy(&t_chk.stderr),
    );
    let _ = fs::remove_dir_all(&mod_dir);
}

/// A program's kernels are device code: host code launches them and can't
/// call them, and they must pass the device check for the host's GPU (on a
/// Mac, Metal, which has no `float64`) even when the program never
/// launches them (`proposed_vertex_gpu.md` §4.1, §4.2).
#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn kernels_in_host_programs_are_checked() {
    let root = temp_dir("kernels_in_host");
    let kernel = "package main\n\nimport \"gpu\"\nimport \"gpu/subgroup\"\n@cfg(gpu = \"cuda\")\nimport cuda from \"gpu/cuda\"\n@cfg(gpu = \"metal\")\nimport metal from \"gpu/metal\"\n\nkernel func saxpy(a: float32, x: &[float32], y: &mut [float32]) {\n    let i = gpu.index()\n    if i < y.len() {\n        y[i] = a * x[i] + y[i]\n    }\n}\n\n";
    let cases = [
        (
            "called",
            "func main() {\n    let x: Vec<float32> = vec[1.0; 4]\n    var y: Vec<float32> = vec[2.0; 4]\n    saxpy(2.0, &x, &mut y)\n}\n",
            vec!["`saxpy` is a `kernel func`, which runs on a GPU: it can't be called from host code", "launch it: `saxpy.launchBlocking(threads, (arguments))`"],
        ),
        (
            "float64",
            "kernel func wide(xs: &mut [float32]) {\n    let i = gpu.index()\n    if i < xs.len() {\n        xs[i] = ((xs[i] as float64) * 2.0) as float32\n    }\n}\n\nfunc main() {}\n",
            vec!["kernel `wide` uses `float64`, which Metal (air64) doesn't have"],
        ),
        (
            "generic-float64",
            "kernel func scale<T: gpu.Float>(k: T, xs: &mut [T]) {\n    let i = gpu.index()\n    if i < xs.len() {\n        xs[i] = xs[i] * k\n    }\n}\n\nfunc main() {\n    var xs: Vec<float64> = vec[1.0; 4]\n    let _ = scale.launchBlocking(4, (2.0f64, &mut xs))\n}\n",
            vec!["kernel `scale<float64>` uses `float64`, which Metal (air64) doesn't have"],
        ),
        (
            "group-size",
            "@groupSize(100)\nkernel func odd(xs: &mut [float32]) {\n    xs[0] = 1.0\n}\n\nfunc main() {}\n",
            vec!["`@groupSize` takes a power of two up to 1024: `@groupSize(256)`"],
        ),
        (
            "arguments",
            "func main() {\n    let x: Vec<float32> = vec[1.0; 4]\n    let _ = saxpy.launchBlocking(4, (2.0, &x))\n}\n",
            vec!["LaunchArgs<(float32, &[float32], &mut [float32])>"],
        ),
        (
            "barrier-in-thread-if",
            "kernel func bad(xs: &mut [float32]) {\n    if gpu.index() < xs.len() {\n        gpu.barrier()\n    }\n}\n\nfunc main() {}\n",
            vec!["kernel `bad`: `gpu.barrier()` cannot be called in non-uniform control flow"],
        ),
        (
            "barrier-after-early-return",
            "kernel func earlyRet(xs: &mut [float32]) {\n    if gpu.index() >= xs.len() {\n        return\n    }\n    gpu.barrier()\n}\n\nfunc main() {}\n",
            vec!["kernel `earlyRet`: `gpu.barrier()` cannot be called in non-uniform control flow"],
        ),
        (
            "barrier-on-memory",
            "kernel func memBranch(xs: &[float32]) {\n    if xs[0] > 0.0 {\n        gpu.barrier()\n    }\n}\n\nfunc main() {}\n",
            vec!["kernel `memBranch`: `gpu.barrier()` cannot be called in non-uniform control flow"],
        ),
        (
            "barrier-in-subgroup-if",
            "kernel func subBranch(xs: &mut [float32]) {\n    if gpu.subgroupId() == 0 {\n        gpu.barrier()\n    }\n}\n\nfunc main() {}\n",
            vec!["kernel `subBranch`: `gpu.barrier()` cannot be called in non-uniform control flow"],
        ),
        (
            "subgroup-in-lane-if",
            "kernel func subBad(xs: &mut [float32]) {\n    if gpu.localIndex() == 0 {\n        let s = subgroup.sum(1.0)\n        xs[0] = s\n    }\n}\n\nfunc main() {}\n",
            vec!["kernel `subBad`: `subgroup.sum` cannot be called in non-uniform control flow"],
        ),
        (
            "barrier-via-helper",
            "func doSync() { gpu.barrier() }\nkernel func viaHelper(xs: &mut [float32]) {\n    if gpu.index() == 0 {\n        doSync()\n    }\n}\n\nfunc main() {}\n",
            vec!["kernel `viaHelper`: `gpu.barrier()` cannot be called in non-uniform control flow"],
        ),
        (
            "barrier-via-tainted-local",
            "kernel func tainted(xs: &mut [float32]) {\n    var flag = false\n    if gpu.index() == 0 {\n        flag = true\n    }\n    if flag {\n        gpu.barrier()\n    }\n}\n\nfunc main() {}\n",
            vec!["kernel `tainted`: `gpu.barrier()` cannot be called in non-uniform control flow"],
        ),
        (
            "group-var-not-plain",
            "kernel func badGroup(xs: &mut [uint32]) {\n    group var flags: [bool; 64]\n    if gpu.localIndex() == 0 {\n        xs[0] = if flags[0] { 1 } else { 0 }\n    }\n}\n\nfunc main() {}\n",
            vec!["Plain"],
        ),
        (
            "mut-param-not-plain",
            "kernel func badMut(xs: &mut [bool]) {\n    let i = gpu.index()\n    if i < xs.len() { xs[i] = true }\n}\n\nfunc main() {}\n",
            vec!["kernel `badMut` has `&mut` parameter element type `bool`, which is not `gpu.Plain`"],
        ),
        (
            "mut-enum-not-plain",
            "enum Mode { A; B }\nimplement Copy for Mode {}\nkernel func badEnum(xs: &mut [Mode]) {\n    let i = gpu.index()\n    if i < xs.len() { xs[i] = Mode.A }\n}\n\nfunc main() {}\n",
            vec!["kernel `badEnum` has `&mut` parameter element type `Mode`, which is not `gpu.Plain`"],
        ),
        (
            "mut-assoc-not-plain",
            "trait Op { type Out }\nstruct Name {}\nimplement Op for Name { type Out = String }\nkernel func badAssoc<O: Op>(xs: &mut [O.Out]) {}\n\nfunc main() {\n    var v: Vec<String> = Vec.new()\n    let _ = badAssoc<Name>.launchBlocking(0, (&mut v,))\n}\n",
            vec!["kernel `badAssoc<Name>` has `&mut` parameter element type `<Name as Op>.Out` (`string`), which is not `gpu.Plain`"],
        ),
        (
            "libm-without-gpu-form",
            "kernel func badAsin(xs: &mut [float32]) {\n    let i = gpu.index()\n    if i < xs.len() { xs[i] = xs[i].asin() }\n}\n\nfunc main() {}\n",
            vec!["calls the C function `asinF32`, which can't run on a GPU"],
        ),
        (
            "backend-mma-nonuniform",
            "kernel func badMma(xs: &mut [float32]) {\n    if gpu.localIndex() == 0 {\n        @cfg(gpu = \"metal\")\n        {\n            let m = metal.zero8x8F32()\n            unsafe { metal.store8x8F32(m, xs.asMutPtr(), 8) }\n        }\n        @cfg(gpu = \"cuda\")\n        {\n            let d = cuda.mmaM16n8k8F32F16(uint32x2.splat(0), 0, float32x4.splat(0.0))\n            xs[0] = d[0]\n        }\n    }\n}\n\nfunc main() {}\n",
            vec!["cannot be called in non-uniform control flow"],
        ),
    ];
    for (name, main, wanted) in cases {
        if name.ends_with("float64") && !cfg!(target_os = "macos") {
            continue;
        }
        let work = root.join(name);
        fs::create_dir_all(&work).unwrap();
        fs::write(work.join("main.vs"), format!("{kernel}{main}")).unwrap();
        let build = Command::new(vsc_bin()).args(["main.vs", "-o", "main"]).current_dir(&work).output().unwrap();
        let stderr = String::from_utf8_lossy(&build.stderr);
        assert!(!build.status.success(), "{name}: built, but should have failed");
        for w in wanted {
            assert!(stderr.contains(w), "{name}: no `{w}` in\n{stderr}");
        }
    }
    let _ = fs::remove_dir_all(&root);
}

/// `-C link-self-contained` (obsidian-ld, in-process; macOS's default) on
/// macOS: the `tests/std` programs and `tests/link-macos` (frameworks, a data
/// import, thread-locals, a page of `.bss`) print what they should, and an
/// undefined symbol is a link error naming it. `-C link-arg` falls back to
/// the system linker with a note; `=no` uses it without one.
#[cfg(target_os = "macos")]
#[test]
fn self_contained_link_on_macos() {
    let root = temp_dir("self_contained");
    let failures = program_failures(&root, &["std", "link-macos"], &["-C", "link-self-contained"]);
    assert!(failures.is_empty(), "{}", failures.join("\n"));

    let work = root.join("undefined");
    fs::create_dir_all(&work).unwrap();
    fs::write(
        work.join("main.vs"),
        "package main\n\nunsafe extern \"C\" {\n    func noSuchFunctionAnywhere() -> int32\n}\n\nfunc main() {\n    println(\"{}\", unsafe { noSuchFunctionAnywhere() })\n}\n",
    )
    .unwrap();
    let build = Command::new(vsc_bin())
        .args(["-C", "link-self-contained", "main.vs", "-o", "main"])
        .current_dir(&work)
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&build.stderr);
    assert!(!build.status.success() && stderr.contains("undefined symbol `noSuchFunctionAnywhere`"), "{stderr}");

    let work = root.join("fallback");
    fs::create_dir_all(&work).unwrap();
    fs::write(work.join("main.vs"), "package main\n\nfunc main() {\n    println(\"hi\")\n}\n").unwrap();
    let note = "linking with the system linker instead of the built-in one";
    for (args, wants_note) in [
        (&[][..], false),
        (&["-C", "link-arg=-dead_strip"][..], true),
        (&["-C", "link-self-contained=no", "-C", "link-arg=-dead_strip"][..], false),
        (&["-C", "link-self-contained=no"][..], false),
    ] {
        let _ = fs::remove_file(work.join("main"));
        let build = Command::new(vsc_bin())
            .args(args)
            .args(["main.vs", "-o", "main"])
            .current_dir(&work)
            .output()
            .unwrap();
        let stderr = String::from_utf8_lossy(&build.stderr);
        assert!(build.status.success(), "{args:?}: {stderr}");
        assert_eq!(stderr.contains(note), wants_note, "{args:?}: {stderr}");
        let run = Command::new(work.join("main")).output().unwrap();
        assert_eq!(String::from_utf8_lossy(&run.stdout), "hi\n", "{args:?}");
    }
    let _ = fs::remove_dir_all(&root);
}
