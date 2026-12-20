//! Test harness generation for `--test` (`@test` functions).
//!
//! When `--test` is not set (or inside `--extern` crates), `@test` functions
//! are stripped so test-only code isn't compiled into normal builds.
//!
//! When `--test` is set, every top-level `@test` function in the root crate
//! and its child packages is collected, any user `main` in the root package is
//! renamed out of the way, and a synthetic test runner `main` is appended to
//! the root package.

use std::collections::BTreeMap;
use std::fmt::Write as _;

use vsc_ast::{Crate, FnRetTy, ItemKind, Package, TyKind, VisibilityKind};
use vsc_session::ParseSess;
use vsc_span::{FileName, Symbol};

struct TestFn {
    display_name: String,
    pkg_path: Vec<String>,
    fn_name: String,
    is_async: bool,
    is_bench: bool,
    returns_value: bool,
}

fn has_test_attr(attrs: &[vsc_ast::Attribute]) -> bool {
    attrs.iter().any(|a| a.name().is_some_and(|n| n.as_str() == "test"))
}

fn has_bench_attr(attrs: &[vsc_ast::Attribute]) -> bool {
    attrs.iter().any(|a| a.name().is_some_and(|n| n.as_str() == "bench"))
}

/// Removes `@test` and `@bench` functions from `pkg` and its children.
pub fn strip_tests(pkg: &mut Package) {
    for file in &mut pkg.files {
        file.items.retain(|item| !has_test_attr(&item.attrs) && !has_bench_attr(&item.attrs));
    }
    for child in &mut pkg.children {
        strip_tests(child);
    }
}

/// Collects `@test` functions from `krate.root`, renames any user `main`, and
/// appends a test runner `main` file to `krate.root`.
pub fn inject(psess: &ParseSess, krate: &mut Crate) {
    let mut tests = Vec::new();
    let mut path = Vec::new();
    collect_tests(&mut krate.root, &mut path, &mut tests);

    let pkg_decl = krate
        .root
        .files
        .iter()
        .find_map(|f| f.package.as_ref().map(|p| p.name.name.as_str().to_string()));

    let mut pkg_aliases: BTreeMap<Vec<String>, String> = BTreeMap::new();
    for t in &tests {
        if !t.pkg_path.is_empty() && !pkg_aliases.contains_key(&t.pkg_path) {
            let idx = pkg_aliases.len();
            pkg_aliases.insert(t.pkg_path.clone(), format!("__vsc_test_pkg_{idx}"));
        }
    }

    let any_async = tests.iter().any(|t| t.is_async);
    let any_bench = tests.iter().any(|t| t.is_bench);
    let any_result = tests.iter().any(|t| t.returns_value && !t.is_bench);

    let mut src = String::new();
    if let Some(pkg) = pkg_decl {
        let _ = writeln!(src, "package {pkg}");
    }
    src.push_str("import __vsc_test_env from \"env\"\n");
    if any_bench {
        src.push_str("import __vsc_test_time from \"time\"\n");
    }
    if any_result {
        src.push_str("import __vsc_test_process from \"process\"\n");
    }
    for (p, alias) in &pkg_aliases {
        let rel = p.join("/");
        let _ = writeln!(src, "import {alias} from \"./{rel}\"");
    }
    src.push('\n');
    if any_async {
        src.push_str("async func main() {\n");
    } else {
        src.push_str("func main() {\n");
    }
    src.push_str("    let __args = __vsc_test_env.args()\n");
    src.push_str("    var __filters: Vec<string> = Vec.new()\n");
    if any_bench {
        src.push_str("    var __benchMode = false\n");
    }
    src.push_str("    var __ai: uint = 1\n");
    src.push_str("    while __ai < __args.len() {\n");
    src.push_str("        let __a = __args[__ai].asStr()\n");
    if any_bench {
        src.push_str("        if __a == \"--bench\" {\n");
        src.push_str("            __benchMode = true\n");
        src.push_str("        } else if !__a.startsWith(\"-\") {\n");
        src.push_str("            __filters.push(__args[__ai].clone())\n");
        src.push_str("        }\n");
    } else {
        src.push_str("        if !__a.startsWith(\"-\") {\n");
        src.push_str("            __filters.push(__args[__ai].clone())\n");
        src.push_str("        }\n");
    }
    src.push_str("        __ai += 1\n");
    src.push_str("    }\n");
    src.push_str("    var __selected: uint = 0\n");
    src.push_str("    var __filtered: uint = 0\n");

    for t in &tests {
        let escaped = escape_str(&t.display_name);
        src.push_str("    {\n");
        if any_bench {
            if t.is_bench {
                src.push_str("        if __benchMode {\n");
            } else {
                src.push_str("        if !__benchMode {\n");
            }
        }
        let _ = writeln!(src, "        let __name = \"{escaped}\"");
        src.push_str("        var __ok = __filters.isEmpty()\n");
        src.push_str("        var __fi: uint = 0\n");
        src.push_str("        while !__ok && __fi < __filters.len() {\n");
        src.push_str("            if __name.contains(__filters[__fi].asStr()) { __ok = true }\n");
        src.push_str("            __fi += 1\n");
        src.push_str("        }\n");
        src.push_str("        if __ok { __selected += 1 } else { __filtered += 1 }\n");
        if any_bench {
            src.push_str("        }\n");
        }
        src.push_str("    }\n");
    }

    if any_bench {
        src.push_str("    if __benchMode {\n");
        src.push_str("        if __selected == 1 {\n");
        src.push_str("            println(\"running 1 benchmark\")\n");
        src.push_str("        } else {\n");
        src.push_str("            println(\"running {__selected} benchmarks\")\n");
        src.push_str("        }\n");
        src.push_str("    } else if __selected == 1 {\n");
        src.push_str("        println(\"running 1 test\")\n");
        src.push_str("    } else {\n");
        src.push_str("        println(\"running {__selected} tests\")\n");
        src.push_str("    }\n");
    } else {
        src.push_str("    if __selected == 1 {\n");
        src.push_str("        println(\"running 1 test\")\n");
        src.push_str("    } else {\n");
        src.push_str("        println(\"running {__selected} tests\")\n");
        src.push_str("    }\n");
    }
    src.push_str("    var __passed: uint = 0\n");
    src.push_str("    var __failed: uint = 0\n");

    for t in &tests {
        let escaped = escape_str(&t.display_name);
        let call = if t.pkg_path.is_empty() {
            format!("{}()", t.fn_name)
        } else {
            let alias = &pkg_aliases[&t.pkg_path];
            format!("{alias}.{}()", t.fn_name)
        };
        let expr = if t.is_async { format!("{call}.await") } else { call };
        src.push_str("    {\n");
        if any_bench {
            if t.is_bench {
                src.push_str("        if __benchMode {\n");
            } else {
                src.push_str("        if !__benchMode {\n");
            }
        }
        let _ = writeln!(src, "        let __name = \"{escaped}\"");
        src.push_str("        var __ok = __filters.isEmpty()\n");
        src.push_str("        var __fi: uint = 0\n");
        src.push_str("        while !__ok && __fi < __filters.len() {\n");
        src.push_str("            if __name.contains(__filters[__fi].asStr()) { __ok = true }\n");
        src.push_str("            __fi += 1\n");
        src.push_str("        }\n");
        src.push_str("        if __ok {\n");
        if t.is_bench {
            src.push_str("            print(\"bench {__name} ... \")\n");
            // Warmup
            src.push_str("            var __w: uint64 = 0\n");
            src.push_str("            while __w < 3 {\n");
            let _ = writeln!(src, "                let _ = {expr}");
            src.push_str("                __w += 1\n");
            src.push_str("            }\n");
            // Calibrate iterations until >= 100ms elapsed
            src.push_str("            var __iters: uint64 = 1\n");
            src.push_str("            var __elapsedNs: uint64 = 0\n");
            src.push_str("            loop {\n");
            src.push_str("                let __t0 = __vsc_test_time.Instant.now()\n");
            src.push_str("                var __k: uint64 = 0\n");
            src.push_str("                while __k < __iters {\n");
            let _ = writeln!(src, "                    let _ = {expr}");
            src.push_str("                    __k += 1\n");
            src.push_str("                }\n");
            src.push_str("                let __dur = __t0.elapsed()\n");
            src.push_str("                __elapsedNs = __dur.asSecs() * 1000000000 + __dur.subsecNanos() as uint64\n");
            src.push_str("                if __elapsedNs >= 100000000 || __iters >= 100000000 {\n");
            src.push_str("                    break\n");
            src.push_str("                }\n");
            src.push_str("                __iters *= 2\n");
            src.push_str("            }\n");
            src.push_str("            let __nsPerIter = __elapsedNs / __iters\n");
            src.push_str("            println(\"{__nsPerIter} ns/iter ({__iters} iters)\")\n");
            src.push_str("            __passed += 1\n");
        } else {
            src.push_str("            print(\"test {__name} ... \")\n");
            if t.returns_value {
                let _ = writeln!(src, "            match {expr} {{");
                src.push_str("                Ok(()) => {\n");
                src.push_str("                    println(\"ok\")\n");
                src.push_str("                    __passed += 1\n");
                src.push_str("                }\n");
                src.push_str("                Err(__e) => {\n");
                src.push_str("                    println(\"FAILED\")\n");
                src.push_str("                    eprintln(\"Error: {__e:?}\")\n");
                src.push_str("                    __failed += 1\n");
                src.push_str("                }\n");
                src.push_str("            }\n");
            } else {
                let _ = writeln!(src, "            {expr}");
                src.push_str("            println(\"ok\")\n");
                src.push_str("            __passed += 1\n");
            }
        }
        src.push_str("        }\n");
        if any_bench {
            src.push_str("        }\n");
        }
        src.push_str("    }\n");
    }

    src.push_str("    if __failed == 0 {\n");
    src.push_str("        println(\"\\ntest result: ok. {__passed} passed; 0 failed; {__filtered} filtered out\")\n");
    src.push_str("    } else {\n");
    src.push_str("        println(\"\\ntest result: FAILED. {__passed} passed; {__failed} failed; {__filtered} filtered out\")\n");
    if any_result {
        src.push_str("        __vsc_test_process.exit(1)\n");
    }
    src.push_str("    }\n");
    src.push_str("}\n");

    let file = vsc_parse::parse_source_str(psess, FileName::Custom("<test-harness>".to_string()), src);
    krate.root.files.push(file);
}

fn collect_tests(pkg: &mut Package, path: &mut Vec<String>, out: &mut Vec<TestFn>) {
    for file in &mut pkg.files {
        for item in &mut file.items {
            let is_test = has_test_attr(&item.attrs);
            let is_bench = has_bench_attr(&item.attrs);
            if let ItemKind::Fn(f) = &mut item.kind {
                if is_test || is_bench {
                    let fn_name = f.ident.name.as_str().to_string();
                    let display_name = if path.is_empty() {
                        fn_name.clone()
                    } else {
                        format!("{}.{fn_name}", path.join("."))
                    };
                    let returns_value = f.sig.decl.raises.is_some()
                        || match &f.sig.decl.output {
                            FnRetTy::Default(_) => false,
                            FnRetTy::Ty(ty) => !matches!(&ty.kind, TyKind::Tup(elems) if elems.is_empty()),
                        };
                    item.vis.kind = VisibilityKind::Public;
                    out.push(TestFn {
                        display_name,
                        pkg_path: path.clone(),
                        fn_name,
                        is_async: f.sig.header.asyncness.is_some(),
                        is_bench,
                        returns_value,
                    });
                } else if path.is_empty() && f.ident.name.as_str() == "main" {
                    f.ident.name = Symbol::intern("__vertex_original_main");
                }
            }
        }
    }
    for child in &mut pkg.children {
        path.push(child.name.name.as_str().to_string());
        collect_tests(child, path, out);
        path.pop();
    }
}

fn escape_str(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            _ => out.push(ch),
        }
    }
    out
}
