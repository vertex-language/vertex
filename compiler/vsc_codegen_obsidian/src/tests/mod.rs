//! Integration tests verifying `vsc_codegen_obsidian` lowers MIR into `.obs` IR, emits native object files, and links executables.

mod gpu;
mod runtime_and_async;

use std::cell::OnceCell;
use std::collections::BTreeMap;
use std::process::Command;

use vsc_ast_lowering::lower_to_hir;
use vsc_codegen_ssa::traits::CodegenBackend;
use vsc_codegen_ssa::{CompiledModules, CrateInfo};
use vsc_errors::SharedBuffer;
use vsc_expand::{ExpansionConfig, expand_crate_with_externs};
use vsc_index::IndexVec;
use vsc_middle::arena::Arena;
use vsc_middle::query::Providers;
use vsc_middle::ty::{CtxtInputs, DefInfo, TyCtxt};
use vsc_resolve::resolve_crate;
use vsc_session::config::{
    OptLevel, Options, OutFileName, OutputFilenames, OutputType, OutputTypes, default_configuration,
};
use vsc_session::{ParseSess, Session};
use vsc_span::kw;

use crate::ObsidianCodegenBackend;

fn make_providers() -> Providers {
    let mut p = Providers::default();
    vsc_passes::provide(&mut p);
    vsc_hir_analysis::provide(&mut p);
    vsc_hir_typeck::provide(&mut p);
    vsc_mir_build::provide(&mut p);
    vsc_mir_transform::provide(&mut p);
    vsc_ty_utils::provide(&mut p);
    vsc_borrowck::provide(&mut p);
    vsc_symbol_mangling::provide(&mut p);
    vsc_monomorphize::provide(&mut p);
    p
}

fn compile_and_run_binary(src: &str, name: &str) -> (i32, String, String, String) {
    compile_and_run_binary_with_opt(src, name, OptLevel::Default)
}

/// `/tmp/` in a test program or its expected output, spelled as this
/// host's temp folder: Windows has no `/tmp` (with `/` separators, which
/// Windows takes too).
fn host_tmp(s: &str) -> String {
    if !cfg!(windows) {
        return s.to_string();
    }
    let mut t = std::env::temp_dir().to_string_lossy().replace('\\', "/");
    if !t.ends_with('/') {
        t.push('/');
    }
    s.replace("/tmp/", &t)
}

fn compile_and_run_binary_with_opt(
    src: &str,
    name: &str,
    opt_level: OptLevel,
) -> (i32, String, String, String) {
    let dir =
        std::env::temp_dir().join(format!("vsc_obsidian_test_{}_{}", name, std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let src_path = dir.join(format!("{name}.vs"));
    let exe_path = dir.join(format!("{name}{}", std::env::consts::EXE_SUFFIX));
    let ir_path = dir.join(format!("{name}.obs"));
    std::fs::write(&src_path, src).unwrap();

    let buf = SharedBuffer::new();
    struct DumpOnDrop(SharedBuffer);
    impl Drop for DumpOnDrop {
        fn drop(&mut self) {
            if std::thread::panicking() {
                eprintln!("=== VSC DIAGNOSTICS ===\n{}", self.0.contents());
            }
        }
    }
    let _dump = DumpOnDrop(buf.clone());
    let psess = ParseSess::with_buffer(buf.clone());

    let mut opts = Options::default();
    opts.crate_name = Some(name.to_string());
    opts.cg.opt_level = opt_level;
    opts.output_types = OutputTypes(BTreeMap::from([
        (OutputType::Exe, None),
        (OutputType::ObsIr, Some(OutFileName::Real(ir_path.clone()))),
    ]));

    let sess = Session::new(opts, psess).expect("initialize Session");
    let cfg = default_configuration(&sess.target_info, true, false);
    let ecfg = ExpansionConfig {
        crate_name: Some(name),
        cfg: &cfg,
        proc_macros: &[],
    };
    let lib_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(2)
        .unwrap()
        .join("library");
    let core_lib = lib_dir.join("core/src/core.vs");
    let alloc_lib = lib_dir.join("alloc/src/alloc.vs");
    let std_lib = lib_dir.join("std/src/std.vs");
    let krate = expand_crate_with_externs(
        &sess.psess,
        &src_path,
        &ecfg,
        &[],
        &[("core", &core_lib), ("alloc", &alloc_lib), ("std", &std_lib)],
    )
        .expect("expand crate");
    let outputs = resolve_crate(&sess.psess, &krate);
    let hir = lower_to_hir(&sess.psess, &krate, &outputs);
    assert!(
        sess.dcx().has_errors().is_none(),
        "frontend errors in {name}:\n{}",
        buf.contents()
    );

    let defs = IndexVec::from_raw(
        outputs
            .defs
            .iter()
            .map(|d| DefInfo {
                kind: d.kind,
                parent: d.parent,
                name: d.name.unwrap_or(kw::Empty),
                span: d.span,
            })
            .collect(),
    );

    let arena = Arena::default();
    let gcx = OnceCell::new();
    let tcx = TyCtxt::create_with_options(
        &arena,
        &gcx,
        CtxtInputs {
            sess: &sess.psess,
            target: &sess.target_info,
            hir: &hir,
            defs,
            crate_name: outputs.crate_name,
            providers: make_providers(),
        },
        sess.opts.clone(),
    );

    vsc_hir_analysis::check_crate(tcx);
    assert!(
        tcx.dcx().has_errors().is_none(),
        "typecheck errors in {name}:\n{}",
        buf.contents()
    );
    vsc_borrowck::check_crate(tcx);
    assert!(
        tcx.dcx().has_errors().is_none(),
        "borrowck errors in {name}:\n{}",
        buf.contents()
    );
    vsc_passes::entry::check_entry_fn(tcx);
    assert!(
        tcx.dcx().has_errors().is_none(),
        "entry check errors in {name}:\n{}",
        buf.contents()
    );

    let backend = ObsidianCodegenBackend::new();
    let ongoing = backend.codegen_crate(tcx);
    let crate_info = CrateInfo::new(tcx);

    let out_files = OutputFilenames {
        out_directory: dir.clone(),
        filestem: name.to_string(),
        single_output_file: Some(OutFileName::Real(exe_path.clone())),
        temps_directory: Some(dir.clone()),
        outputs: sess.opts.output_types.clone(),
        extra: String::new(),
    };
    let compiled: CompiledModules = backend.join_codegen(ongoing, &sess, &out_files, &crate_info);
    backend.link(&sess, compiled, crate_info, &out_files);

    let ir = std::fs::read_to_string(&ir_path).expect("Obsidian IR emitted");
    assert!(
        ir.contains("fn @"),
        "expected Obsidian function definitions in IR:\n{ir}"
    );

    let run = Command::new(&exe_path)
        .output()
        .expect("execute compiled binary");
    let code = run.status.code().unwrap_or(-1);
    let mut stdout = String::from_utf8_lossy(&run.stdout).into_owned();
    let mut stderr = String::from_utf8_lossy(&run.stderr).into_owned();
    if cfg!(windows) {
        // The C runtime writes text-mode `\r\n` for `puts` and `write`.
        stdout = stdout.replace("\r\n", "\n");
        stderr = stderr.replace("\r\n", "\n");
    }
    let _ = std::fs::remove_dir_all(&dir);
    (code, stdout, stderr, ir)
}

#[test]
fn compiles_standalone_structs_enums_loops_and_c_ffi() {
    let src = r#"
package main

unsafe extern "C" {
    safe func write(fd: int32, buf: *const uint8, count: uint) -> int
}

struct Point { x: int64; y: int64 }
enum MaybeInt { None; Some(int64) }

static Magic: int64 = 5

func main() -> int32 {
    let p = Point { x: 10, y: 19 }
    var sum = p.x + p.y

    let m = MaybeInt.Some(8)
    let extra = match m {
        MaybeInt.Some(v) => v
        MaybeInt.None => 0
    }
    sum = sum + extra + Magic

    let msg: [uint8; 4] = [111, 107, 33, 10]
    write(1, &msg[0] as *const uint8, 4)

    if sum == 42 { 42 } else { 1 }
}
"#;
    let (code, stdout, stderr, _ir) = compile_and_run_binary(src, "standalone");
    assert_eq!(stdout, "ok!\n", "unexpected stdout, stderr: {stderr}");
    assert_eq!(code, 42, "stderr: {stderr}");
}

#[test]
fn methods_on_builtin_types() {
    let src = r#"
package main

unsafe extern "C" {
    func write(fd: int32, buf: *const uint8, n: uint) -> int
}

func main() -> int32 {
    let s = "hello, vertex\n"
    unsafe { write(1, s.asPtr(), s.len()) }
    var nums = [3, 1, 2]
    nums.swap(0, 2)
    var score: int32 = 0
    if s.startsWith("hello") && s.endsWith("vertex\n") && s.contains("vert") { score += 1 }
    if let Some(i) = s.find(",") { score += i as int32 }
    if nums == [2, 1, 3] && nums.contains(&3) { score += 10 }
    let p = nums.asPtr()
    unsafe { score += p.add(2).read() * 100 }
    if int32.MAX == 2147483647 && 0b1011u32.countOnes() == 3 && 3i8.absDiff(-4) == 7 { score += 1000 }
    score
}
"#;
    let (code, stdout, stderr, _ir) = compile_and_run_binary(src, "builtin_methods");
    assert_eq!(stdout, "hello, vertex\n", "stderr: {stderr}");
    // 1 + 5 + 10 + 300 + 1000, as an exit status: Unix keeps its low 8
    // bits, Windows all 32.
    let want = if cfg!(windows) { 1316 } else { 1316 % 256 };
    assert_eq!(code, want, "stderr: {stderr}");
}

#[test]
fn const_generic_impls_infer_the_length() {
    // `N` in `implement<const N: uint> … for [int32; N]` comes from the
    // receiver's type, in type checking and when picking the instance.
    let src = r#"
package main

trait Total { func total(&self) -> int32 }

implement<const N: uint> Total for [int32; N] {
    func total(&self) -> int32 {
        var s = 0
        for x in self { s += *x }
        s
    }
}

func first<T: Copy, const N: uint>(a: [T; N]) -> T { a[0] }

func main() -> int32 {
    let a = [1, 2, 3]
    let b = [10, 20, 30, 40]
    a.total() + b.total() + first([100, 0])
}
"#;
    let (code, _stdout, stderr, _ir) = compile_and_run_binary(src, "const_generics");
    assert_eq!(code, 6 + 100 + 100, "stderr: {stderr}");
}

#[test]
fn prelude_names_need_no_import() {
    let src = r#"
package main

func half(n: int32) -> Option<int32> {
    if n % 2 == 0 { Some(n / 2) } else { None }
}

func check(n: int32) -> Result<int32, bool> {
    match half(n) {
        Some(h) => Ok(h)
        None => Err(false)
    }
}

func main() -> int32 {
    var total = 0
    if let Ok(x) = check(40) { total += x }
    if let Err(_) = check(3) { total += 1 }
    if let Option.Some(y) = half(4) { total += y }
    total
}
"#;
    let (code, _stdout, stderr, _ir) = compile_and_run_binary(src, "prelude");
    assert_eq!(code, 23, "stderr: {stderr}");
}

#[test]
fn println_formats_like_rust() {
    // `println` through core's `fmt` and std's `io`, natively. Every line
    // is what Rust prints for the same format string.
    let src = r#"
package main

func main() {
    let name = "vertex"
    println("hello, {name}!")
    println("[{:>6}] [{:<6}] [{:^7}] [{:*^9}]", 42, -7, "mid", "x")
    println("{:+} {:05} {:#x} {:#b} {:o} {:X}", 5, -42, 255, 5u8, 8, 48879)
    println("{:.2} {:.0} {:.0} {:.1} {} {} {:?} {:e}", 3.14159, 2.5, 3.5, 0.25, 0.1 + 0.2, 1e21, 1.0, 1234.5)
    println("{:?} {:?} {:?} {}", "tab\there", 'q', '\n', true)
    let some: Option<int32> = Some(3)
    let none: Option<int32> = None
    println("{:?} {:?} {:?} {:?}", some, none, (1, "two", 3.0), [1, 2, 3])
    println("{:#?}", (1, [2, 3]))
    let width = 8
    println("[{:>width$}] [{:>1$}] [{:.*}]", "r", 5, 2, 1.23456)
    var sum = 0
    for i in (1..=4).rev() {
        sum = sum * 10 + i
    }
    let add = func(a: int32, b: int32) -> int32 { a + b }
    var total = 0
    var accumulate = func(n: int32) { total += n }
    accumulate(30)
    accumulate(12)
    println("{sum} {} {} {} {total}", add(2, 3), 300.0_f32 as uint8, -1.5 as uint32)
    eprintln("to stderr")
}
"#;
    let (code, stdout, stderr, _ir) = compile_and_run_binary(src, "println");
    assert_eq!(code, 0, "stderr: {stderr}");
    let want = "\
hello, vertex!
[    42] [-7    ] [  mid  ] [****x****]
+5 -0042 0xff 0b101 10 BEEF
3.14 2 4 0.2 0.30000000000000004 1000000000000000000000 1.0 1.2345e3
\"tab\\there\" 'q' '\\n' true
Some(3) None (1, \"two\", 3.0) [1, 2, 3]
(
    1,
    [
        2,
        3,
    ],
)
[       r] [    5] [1.23]
4321 5 255 0 42
";
    assert_eq!(stdout, want, "stderr: {stderr}");
    assert_eq!(stderr, "to stderr\n");
}

#[test]
fn arithmetic_overflow_panics_natively() {
    // Unoptimized builds check overflow at every width, as Rust's debug
    // builds do, and the panic exits with 101.
    let src = r#"
package main

func factorial(n: uint8) -> uint8 {
    if n == 0 { 1 } else { n * factorial(n - 1) }
}

func main() {
    for i in 0..10 {
        println("{i}! = {}", factorial(i))
    }
}
"#;
    let (code, stdout, stderr, _ir) = compile_and_run_binary_with_opt(src, "overflow", OptLevel::No);
    assert_eq!(stdout, "0! = 1\n1! = 1\n2! = 2\n3! = 6\n4! = 24\n5! = 120\n");
    assert_eq!(code, 101, "stderr: {stderr}");
    assert!(stderr.contains("attempt to multiply with overflow"), "stderr: {stderr}");
}

/// Builds and runs `body` as `main`, which must panic: returns stdout and
/// the panic report on stderr, after checking the exit status is 101.
fn run_panicking(name: &str, items: &str, body: &str) -> (String, String) {
    let src = format!("package main\n\n{items}\nfunc main() {{\n{body}\n}}\n");
    let (code, stdout, stderr, _ir) = compile_and_run_binary(&src, name);
    assert_eq!(code, 101, "stdout: {stdout}\nstderr: {stderr}");
    (stdout, stderr)
}

#[test]
fn panics_report_the_callers_location() {
    // std's panic handler prints Rust's report and exits with 101. Through
    // `@trackCaller` functions (`unwrap` among them), the location is the
    // user's call, from a method's name on.
    let items = r#"import { Location } from "panic"

@trackCaller
func here() -> &static Location {
    Location.caller()
}
"#;
    let body = r#"    let a = here()
    let b = Location.caller()
    println("{a} {}:{}", b.line(), b.column())
    let v: Option<int32> = None
    v.unwrap()"#;
    let (stdout, stderr) = run_panicking("track_caller", items, body);
    assert!(stdout.ends_with("track_caller.vs:11:13 12:13\n"), "{stdout}");
    assert!(stderr.starts_with("thread 'main' panicked at "), "{stderr}");
    assert!(stderr.ends_with("track_caller.vs:15:7:\ncalled `Option.unwrap()` on a `None` value\n"), "{stderr}");

    let (_, stderr) = run_panicking("bounds", "", "    let a = [1, 2, 3]\n    var i: uint = 5\n    println(\"{}\", a[i])");
    assert!(stderr.ends_with("bounds.vs:7:19:\nindex out of bounds: the len is 3 but the index is 5\n"), "{stderr}");

    let body = "    let r: Result<int32, &string> = Err(\"nope\")\n    r.expect(\"loading\")";
    let (_, stderr) = run_panicking("result_expect", "", body);
    assert!(stderr.ends_with("result_expect.vs:6:7:\nloading: \"nope\"\n"), "{stderr}");

    let (_, stderr) = run_panicking("assert_ne", "", "    assertNe(2 * 2, 4, \"{} twice\", 2)");
    assert!(
        stderr.ends_with("assert_ne.vs:5:5:\nassertion `left != right` failed: 2 twice\n  left: 4\n right: 4\n"),
        "{stderr}"
    );
}

#[test]
fn compiles_closures_classes_and_func_values() {
    let src = r#"
@noCore
package main

@lang("Class")
public struct Class<T> { inner: T }

@lang("Func")
public struct Func<F> { f: F }

@lang("fnOnce")
public trait FnOnce<Args> {
    type Output
    func callOnce(self, args: Args) -> Self.Output
}

@lang("fnMut")
public trait FnMut<Args>: FnOnce<Args> {
    func callMut(&mut self, args: Args) -> <Self as FnOnce<Args>>.Output
}

@lang("fn")
public trait Fn<Args>: FnMut<Args> {
    func call(&self, args: Args) -> <Self as FnOnce<Args>>.Output
}

unsafe extern "C" {
    safe func write(fd: int32, buf: *const uint8, count: uint) -> int
}

// Without std, a Windows program brings its own entry point, as a C
// program linked without the C runtime does; elsewhere libc calls `main`.
@cfg(target_os = "windows")
unsafe extern "C" {
    func ExitProcess(code: uint32)
}

@cfg(target_os = "windows")
@unsafe(exportName = "mainCRTStartup")
extern "C" func windowsStart() {
    let code = main()
    unsafe { ExitProcess(code as uint32) }
}

struct Point { x: int64; y: int64 }
enum MaybeInt { None; Some(int64) }
class Counter { var value: int64 }

func apply_fn(f: func(int64) -> int64, v: int64) -> int64 {
    f(v)
}

func add5_fn(x: int64) -> int64 {
    x + 5
}

func make_adder() -> func(int64) -> int64 {
    func(x: int64) -> int64 { add5_fn(x) }
}

func main() -> int32 {
    let p = Point { x: 10, y: 32 }
    var sum = p.x + p.y

    let m = MaybeInt.Some(8)
    let extra = match m {
        MaybeInt.Some(v) => v
        MaybeInt.None => 0
    }
    sum = sum + extra

    let k: int64 = 1
    let add5 = make_adder()
    let total = apply_fn(add5, sum) + apply_fn(func(x: int64) -> int64 { x + k }, 0) - 1

    var c = Counter { value: total }
    c.value = c.value + 1

    let msg: [uint8; 4] = [111, 107, 33, 10]
    write(1, &msg[0] as *const uint8, 4)

    if c.value == 56 { 42 } else { 1 }
}
"#;
    let (code, stdout, stderr, _ir) = compile_and_run_binary(src, "closures_classes");
    assert_eq!(stdout, "ok!\n", "unexpected stdout, stderr: {stderr}");
    assert_eq!(code, 42, "stderr: {stderr}");
}

#[test]
fn compiles_byte_and_raw_string_literals() {
    let src = r#"
package main

unsafe extern "C" {
    func write(fd: int32, buf: *const uint8, len: uint) -> int64
}

func main() -> int32 {
    let msg: &[uint8; 10] = b"native-ok\n"
    let raw_bytes: &[uint8; 4] = br"a\nb"
    let raw_str: &string = r"x\ny"
    let hi: &[uint8; 1] = b"\xFF"
    let raw_str_ok = match raw_str {
        r"x\ny" => true
        _ => false
    }
    let raw_str_ne_esc = match raw_str {
        "x\ny" => false
        _ => true
    }
    unsafe {
        write(1, &msg[0] as *const uint8, 10)
        if raw_bytes[0] == 97 && raw_bytes[1] == 92 && raw_bytes[2] == 110 && raw_bytes[3] == 98 && raw_str_ok && raw_str_ne_esc && hi[0] == 255 {
            return 7
        }
    }
    1
}
"#;
    let (code, stdout, stderr, _ir) = compile_and_run_binary(src, "byte_and_raw_strings");
    assert_eq!(stdout, "native-ok\n", "unexpected stdout, stderr: {stderr}");
    assert_eq!(code, 7, "stderr: {stderr}");
}

#[test]
fn compiles_floats_divrem_shifts_and_switches() {
    let src = r#"
package main

func classify(x: int64) -> int64 {
    match x {
        1 => 10
        2 => 20
        3 => 30
        _ => 99
    }
}

func compute_fp(a: float64, b: float64) -> float64 {
    (a * b) + (a / 2.0) - 1.5
}

func main() -> int32 {
    let sw = classify(2) + classify(3)
    let sh = (1 << 4) + (64 >> 3)
    let dv = (100 / 7) + (100 % 7)
    let fp = compute_fp(6.0, 2.5)
    let fp_ok = if fp > 16.4 && fp < 16.6 { 1 } else { 0 }
    let fp_int = fp as int64
    let total = sw + sh + dv + fp_int + fp_ok
    if total == 107 { 42 } else { 1 }
}
"#;
    let (code, _stdout, stderr, _ir) = compile_and_run_binary(src, "floats_divrem_switches");
    assert_eq!(code, 42, "stderr: {stderr}");
}

#[test]
fn compiles_int128_and_uint128_arithmetic_shifts_divrem_and_calls() {
    let src = r#"
package main

func add128(a: uint128, b: uint128) -> uint128 {
    a + b
}

func signed_divrem(a: int128, b: int128) -> int128 {
    (a / b) + (a % b)
}

func main() -> int32 {
    let one: uint128 = 1
    let big: uint128 = one << 80
    let big2: uint128 = add128(big, 1000)
    let diff: uint128 = big2 - big
    let shifted_back: uint128 = big >> 80

    // 128-bit multiplication crossing the 64-bit boundary:
    let a64: uint128 = 1000000000000
    let b64: uint128 = 1000000000000
    let prod: uint128 = a64 * b64
    let quot: uint128 = prod / 1000000000000
    let rem: uint128 = (prod + 77) % 1000000000000

    // Signed 128-bit division/remainder & negation:
    let zero_i: int128 = 0
    let neg_big: int128 = -((1 as int128) << 70) - 9
    let pos_big: int128 = -neg_big
    let d: int128 = 10
    let sdr: int128 = signed_divrem(-100 as int128, 7 as int128) // -14 + (-2) = -16
    let neg_rem: int128 = neg_big % d
    let neg_ok = (neg_big < zero_i) && (pos_big > zero_i) && (neg_rem < zero_i)

    if diff == 1000
        && shifted_back == 1
        && quot == 1000000000000
        && rem == 77
        && sdr == (-16 as int128)
        && neg_ok
    {
        42
    } else {
        1
    }
}
"#;
    let (code, _stdout, stderr, _ir) = compile_and_run_binary(src, "int128_full");
    assert_eq!(code, 42, "stderr: {stderr}");
}

#[test]
fn compiles_variadic_c_ffi_snprintf() {
    // `ucrtbase` has no `snprintf` (MSVC's is inline in `stdio.h`), so on
    // Windows the same call goes to `msvcrt`'s `_snprintf`.
    let externs = if cfg!(windows) {
        r#"
@link(name = "msvcrt")
unsafe extern "C" {
    @linkName("_snprintf")
    func snprintf(buf: *mut uint8, cap: uint, fmt: *const uint8, ...) -> int32
    func puts(s: *const uint8) -> int32
}
"#
    } else {
        r#"
unsafe extern "C" {
    func snprintf(buf: *mut uint8, cap: uint, fmt: *const uint8, ...) -> int32
    func puts(s: *const uint8) -> int32
}
"#
    };
    let body = r#"
func main() -> int32 {
    var buf: [uint8; 64] = [0; 64]
    let fmt: &[uint8; 17] = b"v=%d f=%.1f s=%s\0"
    let tag: &[uint8; 4] = b"vsc\0"
    let f: float64 = 2.5
    unsafe {
        let n = snprintf(
            &mut buf[0] as *mut uint8,
            64,
            &fmt[0] as *const uint8,
            42 as int32,
            f,
            &tag[0] as *const uint8,
        )
        puts(&buf[0] as *const uint8)
        n
    }
}
"#;
    let src = format!("package main\n{externs}{body}");
    let (code, stdout, stderr, _ir) = compile_and_run_binary(&src, "variadic_snprintf");
    assert_eq!(stdout, "v=42 f=2.5 s=vsc\n", "unexpected stdout, stderr: {stderr}");
    assert_eq!(code, 16, "stderr: {stderr}");
}

#[test]
fn compiles_object_files_for_all_six_host_targets() {
    let src = r#"
package main

unsafe extern "C" {
    func snprintf(buf: *mut uint8, cap: uint, fmt: *const uint8, ...) -> int32
}

func wide_calc(a: uint128, b: float64) -> int64 {
    let c = (a * 3 + 7) / 2
    (c as int64) + (b as int64)
}

func main() -> int32 {
    var buf: [uint8; 32] = [0; 32]
    let fmt: &[uint8; 4] = b"%d\0\0"
    let w = wide_calc(100, 5.5)
    unsafe {
        snprintf(&mut buf[0] as *mut uint8, 32, &fmt[0] as *const uint8, w as int32)
    }
}
"#;
    let targets = [
        ("aarch64-apple-darwin", &b"\xCF\xFA\xED\xFE"[..]),
        ("x86_64-apple-darwin", &b"\xCF\xFA\xED\xFE"[..]),
        ("x86_64-unknown-linux-gnu", &b"\x7FELF"[..]),
        ("aarch64-unknown-linux-gnu", &b"\x7FELF"[..]),
        ("x86_64-pc-windows-msvc", &[0x64, 0x86][..]),
        ("aarch64-pc-windows-msvc", &[0x64, 0xAA][..]),
    ];

    for (triple, expected_magic) in targets {
        let dir = std::env::temp_dir().join(format!(
            "vsc_obsidian_target_{}_{}",
            triple.replace('-', "_"),
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let src_path = dir.join("cross.vs");
        let obj_path = dir.join("cross.o");
        std::fs::write(&src_path, src).unwrap();

        let buf = SharedBuffer::new();
        let psess = ParseSess::with_buffer(buf.clone());
        let mut opts = Options::default();
        opts.crate_name = Some("cross".to_string());
        opts.target_triple = Some(triple.to_string());
        opts.cg.opt_level = OptLevel::Default;
        opts.output_types =
            OutputTypes(BTreeMap::from([(OutputType::Object, Some(OutFileName::Real(obj_path.clone())))]));

        let sess = Session::new(opts, psess).expect("initialize Session");
        let cfg = default_configuration(&sess.target_info, true, false);
        let ecfg = ExpansionConfig {
            crate_name: Some("cross"),
            cfg: &cfg,
            proc_macros: &[],
        };
        let lib_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(2)
        .unwrap()
        .join("library");
    let core_lib = lib_dir.join("core/src/core.vs");
    let alloc_lib = lib_dir.join("alloc/src/alloc.vs");
    let std_lib = lib_dir.join("std/src/std.vs");
    let krate = expand_crate_with_externs(
        &sess.psess,
        &src_path,
        &ecfg,
        &[],
        &[("core", &core_lib), ("alloc", &alloc_lib), ("std", &std_lib)],
    )
        .expect("expand crate");
        let outputs = resolve_crate(&sess.psess, &krate);
        let hir = lower_to_hir(&sess.psess, &krate, &outputs);
        assert!(sess.dcx().has_errors().is_none(), "frontend errors for {triple}:\n{}", buf.contents());

        let defs = IndexVec::from_raw(
            outputs
                .defs
                .iter()
                .map(|d| DefInfo {
                    kind: d.kind,
                    parent: d.parent,
                    name: d.name.unwrap_or(kw::Empty),
                    span: d.span,
                })
                .collect(),
        );
        let arena = Arena::default();
        let gcx = OnceCell::new();
        let tcx = TyCtxt::create_with_options(
            &arena,
            &gcx,
            CtxtInputs {
                sess: &sess.psess,
                target: &sess.target_info,
                hir: &hir,
                defs,
                crate_name: outputs.crate_name,
                providers: make_providers(),
            },
            sess.opts.clone(),
        );
        vsc_hir_analysis::check_crate(tcx);
        assert!(tcx.dcx().has_errors().is_none(), "typecheck errors for {triple}:\n{}", buf.contents());
        vsc_borrowck::check_crate(tcx);
        vsc_passes::entry::check_entry_fn(tcx);

        let backend = ObsidianCodegenBackend::new();
        let ongoing = backend.codegen_crate(tcx);
        let crate_info = CrateInfo::new(tcx);
        let out_files = OutputFilenames {
            out_directory: dir.clone(),
            filestem: "cross".to_string(),
            single_output_file: None,
            temps_directory: Some(dir.clone()),
            outputs: sess.opts.output_types.clone(),
            extra: String::new(),
        };
        let compiled = backend.join_codegen(ongoing, &sess, &out_files, &crate_info);
        let first_obj = compiled.modules[0].object.as_ref().expect("object emitted");
        let bytes = std::fs::read(first_obj).expect("read emitted object file");
        assert!(
            bytes.starts_with(expected_magic),
            "target {triple}: unexpected object magic {:02X?}",
            &bytes[..expected_magic.len().min(bytes.len())]
        );
        let _ = std::fs::remove_dir_all(&dir);
    }
}

#[test]
fn alloc_box_vec_string_and_format() {
    let src = r#"
package main

static var DROPS: int32 = 0

struct Tracked {
    id: int32
}

implement Drop for Tracked {
    func drop(&mut self) {
        unsafe { DROPS += self.id }
    }
}

struct Point {
    x: int32
    y: int32
}

func sumSlice(xs: &[int32]) -> int32 {
    var total = 0
    for x in xs {
        total += *x
    }
    total
}

func greetLen(s: &string) -> uint {
    s.len()
}

func main() {
    // Box<T>: new, deref, derefMut, field access, clone, drop
    var b = Box.new(Point { x: 10, y: 20 })
    b.x += 5
    println("box: {} {}", b.x, b.y)
    var num = Box.new(41)
    *num += 1
    let num2 = num.clone()
    println("num: {} {} eq={}", *num, num2, num == num2)
    {
        let _t = Box.new(Tracked { id: 7 })
    }
    println("drops after box: {}", unsafe { DROPS })

    // Vec<T>: literals, push/pop, index/indexMut, deref to slice, iter/iterMut/intoIter, drop
    var v = vec[1, 2, 3]
    v.push(4)
    v.insert(1, 99)
    let rem = v.remove(1)
    println("vec: {:?} rem={} sum={} contains3={}", v, rem, sumSlice(&v), v.contains(&3))
    for x in v.iterMut() {
        *x *= 2
    }
    println("doubled: {:?}", v)
    var sumInto = 0
    for x in v.clone() {
        sumInto += x
    }
    println("intoIter sum={} eq={}", sumInto, v == vec[2, 4, 6, 8])
    {
        var tv = vec[Tracked { id: 10 }, Tracked { id: 20 }]
        tv.push(Tracked { id: 30 })
        tv.truncate(1)
        println("drops after truncate: {}", unsafe { DROPS })
    }
    println("drops after vec: {}", unsafe { DROPS })

    // String, Deref to &string, +=, format, toString
    var s = String.from("hello")
    s.push(' ')
    s += "vertex"
    s.push('!')
    println("str: {} debug={:?} len={} starts={} contains={}", s, s, greetLen(&s), s.startsWith("hello"), s.contains("vertex"))
    let popped = s.pop()
    println("popped={:?} now={}", popped, s)
    let f = format("answer={} list={:?}", 42, vec[1, 2])
    println("fmt: {}", f)
    let ts = 12345.toString()
    println("toString: {} eq={}", ts, ts == "12345")
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "alloc_box_vec_string");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "\
box: 15 20
num: 42 42 eq=true
drops after box: 7
vec: [1, 2, 3, 4] rem=99 sum=10 contains3=true
doubled: [2, 4, 6, 8]
intoIter sum=20 eq=true
drops after truncate: 57
drops after vec: 67
str: hello vertex! debug=\"hello vertex!\" len=13 starts=true contains=true
popped=Some('!') now=hello vertex
fmt: answer=42 list=[1, 2]
toString: 12345 eq=true
"
    );
}

#[test]
fn class_refcounting_weak_and_type_format() {
    let src = r#"
package main

static var NODE_DROPS: int32 = 0

class Point {
    let x: float64
    let y: float64
}

class Counter {
    var value: int64
}

class Node {
    let id: int32
    weak var parent: Node
    var children: Vec<Node>
}

implement Drop for Node {
    func drop(&mut self) {
        unsafe { NODE_DROPS += self.id }
    }
}

func assertSendSync<T: Send + Sync>(_x: &T) {}

func bump(c: Counter) -> int64 {
    c.value += 5
    Class.strongCount(&c) as int64
}

func main() {
    // Atomic class (`Arc`): immutable fields, Send + Sync
    let p = Point { x: 1.5, y: 2.5 }
    assertSendSync(&p)
    let p2 = p
    println("p: {p:T} refs={} same={} addr_nz={}", Class.strongCount(&p), Class.ptrEq(&p, &p2), Class.address(&p) != 0)

    // Plain class (`Rc`): `var` field, shared mutation, counts balanced across calls & scopes
    let c = Counter { value: 10 }
    println("c: {c:T} refs={}", Class.strongCount(&c))
    {
        let c2 = c
        c2.value += 1
        let inside = bump(c2)
        println("inner refs={} bump_refs={} val={}", Class.strongCount(&c), inside, c.value)
    }
    println("after scope refs={} val={}", Class.strongCount(&c), c.value)

    // Cycles broken with `weak var`: both parent and child drop cleanly
    var dangling: Weak<Node> = Weak.new()
    {
        let root = Node { id: 100, parent: Weak.new(), children: vec[] }
        let child = Node { id: 23, parent: Class.downgrade(&root), children: vec[] }
        root.children.push(child)
        dangling = Class.downgrade(&root)
        let upId = {
            match root.children[0].parent.upgrade() {
                Some(n) => n.id
                None => -1
            }
        }
        println("cycle: root_strong={} root_weak={} up_id={}", Class.strongCount(&root), Class.weakCount(&root), upId)
    }
    println("after cycle: drops={} dangling_alive={} dangling_sc={}", unsafe { NODE_DROPS }, dangling.upgrade().isSome(), dangling.strongCount())

    // Type formatting for non-class types
    let xs = vec[1, 2, 3]
    let s: &string = "hi"
    println("types: {xs:T} | {s:T}")
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "class_rc_weak");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "\
p: Point (class → Arc<Point>) refs=2 same=true addr_nz=true
c: Counter (class → Rc<Counter>) refs=1
inner refs=2 bump_refs=3 val=16
after scope refs=1 val=16
cycle: root_strong=1 root_weak=2 up_id=100
after cycle: drops=123 dangling_alive=false dangling_sc=0
types: Vec<int32> | &string
"
    );
}

#[test]
fn derive_all_standard_traits() {
    let src = r#"
package main

import { Hash, Hasher } from "hash"

struct FnvHasher {
    state: uint64
}

implement Hasher for FnvHasher {
    func finish(&self) -> uint64 { self.state }
    func write(&mut self, bytes: &[uint8]) {
        var i: uint = 0
        while i < bytes.len() {
            self.state = (self.state << 5) ^ (self.state >> 2) ^ (bytes[i] as uint64)
            i += 1
        }
    }
}

func hashOf<T: Hash>(x: &T) -> uint64 {
    var h = FnvHasher { state: 14695981039346656037 }
    x.hash(&mut h)
    h.finish()
}

@derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default)
struct Point {
    x: int32
    y: int32
}

@derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Hash)
enum Shape {
    Empty
    Circle(int32)
    Rect { w: int32; h: int32 }
}

@derive(Debug, Clone, PartialEq, Default)
struct Wrapper<T> {
    value: T
}

@derive(Debug, PartialEq, Default)
enum Mode {
    @default
    Auto
    Manual
}

@derive(Debug)
struct ParseErr {
    code: int32
}

func okRes() -> Result<int32, ParseErr> {
    Ok(99)
}

func main() {
    let d: Point = Default.default()
    let a = Point { x: 1, y: 2 }
    let b = a
    let c = Point { x: 1, y: 5 }
    println("pts: {:?} {:?} eq={} lt={} hash_eq={}", d, b, a == b, a < c, hashOf(&a) == hashOf(&b))

    let s1 = Shape.Empty
    let s2 = Shape.Circle(10)
    let s3 = Shape.Rect { w: 3, h: 4 }
    println("shapes: {:?} {:?} {:?} ord={} {}", s1, s2, s3, s1 < s2, s2 < s3)
    println("shape_eq: {} {} hash_ne={}", s2 == s2.clone(), s2 == s3, hashOf(&s2) != hashOf(&s3))

    let w1: Wrapper<int32> = Default.default()
    let w2 = Wrapper { value: 42 }
    let m: Mode = Default.default()
    println("wrap: {:?} {:?} mode={:?} unwrap={}", w1, w2.clone(), m, okRes().unwrap())
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "derive_standard_traits");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "\
pts: Point { x: 0, y: 0 } Point { x: 1, y: 2 } eq=true lt=true hash_eq=true
shapes: Empty Circle(10) Rect { w: 3, h: 4 } ord=true true
shape_eq: true false hash_ne=true
wrap: Wrapper { value: 0 } Wrapper { value: 42 } mode=Auto unwrap=99
"
    );
}

#[test]
fn dyn_trait_objects_and_vtables() {
    let src = r#"
package main

static var DROPS: int32 = 0

trait Named {
    func name(&self) -> &string
}

trait Greeter: Named {
    func score(&self) -> int32
    func summary(&self) -> int32 {
        self.score() * 2
    }
}

trait Counter {
    func inc(&mut self, by: int32)
    func get(&self) -> int32
}

struct Alpha {
    v: int32
}

implement Named for Alpha {
    func name(&self) -> &string { "alpha" }
}

implement Greeter for Alpha {
    func score(&self) -> int32 { self.v }
}

implement Drop for Alpha {
    func drop(&mut self) {
        unsafe { DROPS += self.v }
    }
}

struct Beta {
    a: int32
    b: int32
}

implement Named for Beta {
    func name(&self) -> &string { "beta" }
}

implement Greeter for Beta {
    func score(&self) -> int32 { self.a + self.b }
    func summary(&self) -> int32 { self.a * 10 + self.b }
}

implement Drop for Beta {
    func drop(&mut self) {
        unsafe { DROPS += self.a * 100 + self.b }
    }
}

struct Accum {
    total: int32
}

implement Counter for Accum {
    func inc(&mut self, by: int32) { self.total += by }
    func get(&self) -> int32 { self.total }
}

func describe(g: &dyn Greeter) {
    println("{}: score={} sum={}", g.name(), g.score(), g.summary())
}

func pump(c: &mut dyn Counter) {
    c.inc(5)
    c.inc(7)
    println("counter={}", c.get())
}

@derive(Debug)
struct Pair {
    x: int32
    y: int32
}

func main() {
    let a = Alpha { v: 7 }
    let b = Beta { a: 3, b: 4 }
    describe(&a)
    describe(&b)

    let items: [&dyn Greeter; 2] = [&a as &dyn Greeter, &b as &dyn Greeter]
    var total: int32 = 0
    for it in &items {
        total += it.score()
    }
    println("slice_sum={}", total)

    var acc = Accum { total: 10 }
    pump(&mut acc)
    println("after_pump={}", acc.total)

    {
        var boxed: Vec<Box<dyn Greeter>> = vec[]
        let b1: Box<dyn Greeter> = Box.new(Alpha { v: 11 })
        let b2: Box<dyn Greeter> = Box.new(Beta { a: 2, b: 9 }) as Box<dyn Greeter>
        boxed.push(b1)
        boxed.push(b2)
        for bx in &boxed {
            println("box {}: {}", bx.name(), bx.summary())
        }
    }
    println("box_drops={}", unsafe { DROPS })

    let p = Pair { x: 1, y: 2 }
    println("pretty:\n{:#?}", p)
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "dyn_trait_objects");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "\
alpha: score=7 sum=14
beta: score=7 sum=34
slice_sum=14
counter=22
after_pump=22
box alpha: 22
box beta: 29
box_drops=220
pretty:
Pair {
    x: 1,
    y: 2,
}
"
    );
}

#[test]
fn int_arithmetic_and_iterator_methods() {
    let src = r#"
package main

func main() {
    // Wrapping, checked, saturating, overflowing arithmetic
    let a: uint8 = 250
    let b: uint8 = 10
    println("u8: wrap={} sat={} chk={} ovf={:?}", a.wrappingAdd(b), a.saturatingAdd(b), a.checkedAdd(b).isNone(), a.overflowingAdd(b))
    println("u8sub: wrap={} sat={} chk={}", (3 as uint8).wrappingSub(5), (3 as uint8).saturatingSub(5), (3 as uint8).checkedSub(5).isNone())

    let s: int8 = -128
    println("i8: wneg={} cneg={} sneg={} sabs={} cdiv={} sdiv={}",
        s.wrappingNeg(), s.checkedNeg().isNone(), s.saturatingNeg(), s.saturatingAbs(),
        s.checkedDiv(-1).isNone(), s.saturatingDiv(-1))
    println("i32: wmul={} smul={} cpow={} spow={}",
        (1000000 as int32).wrappingMul(1000000),
        (1000000 as int32).saturatingMul(1000000),
        (2 as int32).checkedPow(31).isNone(),
        (-2 as int32).saturatingPow(31))

    // Iterators: sum, product, collect, max, min, reduce, peekable, filterMap, copied, rev on adapters
    let total: int32 = (1..=10).sum()
    let fact: int32 = (1..=5).product()
    let evens: Vec<int32> = (1 as int32..=6).filter(func(x) { *x % 2 == 0 }).map(func(x) { x * 10 }).collect()
    let revMapped: Vec<int32> = (1 as int32..=4).map(func(x) { x * x }).rev().collect()
    let chainedRev: Vec<int32> = (1 as int32..=2).chain(10 as int32..=11).rev().collect()
    let fm: Vec<int32> = (1 as int32..=5).filterMap(func(x) { if x % 2 == 1 { Some(x + 100) } else { None } }).collect()
    let flat: Vec<int32> = (1 as int32..=3).flatMap(func(n) { 0..n }).collect()

    let xs = vec[4, 1, 9, 2, 7]
    let sumRef: int32 = xs.iter().sum()
    let copiedVec: Vec<int32> = xs.iter().copied().collect()
    let mx = xs.iter().copied().max().unwrap()
    let mn = xs.iter().copied().min().unwrap()
    let red = (1..=4).reduce(func(acc, x) { acc * 10 + x }).unwrap()

    var pk = (10..=12).peekable()
    let p1 = *pk.peek().unwrap()
    let p2 = pk.next().unwrap()
    let p3 = pk.nextIf(func(x) { *x == 99 }).isNone()
    let p4 = pk.nextIf(func(x) { *x == 11 }).unwrap()

    let chars = ['h', 'i', '!']
    let word: string = chars.iter().copied().collect()

    println("iter1: total={} fact={} sumRef={} mx={} mn={} red={}", total, fact, sumRef, mx, mn, red)
    println("iter2: evens={:?} rev={:?} chainRev={:?}", evens, revMapped, chainedRev)
    println("iter3: fm={:?} flat={:?} copied={:?}", fm, flat, copiedVec)
    println("iter4: peek={} {} {} {} word={}", p1, p2, p3, p4, word)
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "int_arith_and_iters");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "\
u8: wrap=4 sat=255 chk=true ovf=(4, true)
u8sub: wrap=254 sat=0 chk=true
i8: wneg=-128 cneg=true sneg=127 sabs=127 cdiv=true sdiv=127
i32: wmul=-727379968 smul=2147483647 cpow=true spow=-2147483648
iter1: total=55 fact=120 sumRef=23 mx=9 mn=1 red=1234
iter2: evens=[20, 40, 60] rev=[16, 9, 4, 1] chainRev=[11, 10, 2, 1]
iter3: fm=[101, 103, 105] flat=[0, 0, 1, 0, 1, 2] copied=[4, 1, 9, 2, 7]
iter4: peek=10 10 true 11 word=hi!
"
    );
}

#[test]
fn std_collections_and_str_helpers() {
    let src = r#"
package main

import { Ordering } from "cmp"
import {
    HashMap, HashSet, Deque, VecDeque,
    SortedMap, BTreeMap, SortedSet, BTreeSet,
    PriorityQueue, BinaryHeap,
} from "collections"

func main() {
    // 1. Str helpers: trim, stripPrefix/Suffix, lines, splitWhitespace, split, rfind
    let raw = "  hello,world,vertex  "
    let trimmed = raw.trim()
    let parts: Vec<&string> = trimmed.split(",").collect()
    let stripped = "prefix_core_suffix".stripPrefix("prefix_").unwrap().stripSuffix("_suffix").unwrap()
    let linesVec: Vec<&string> = "a\nb\r\nc\n".lines().collect()
    let rf = "a/b/c".rfind("/")
    println("str: trimmed={} parts={:?} stripped={} lines={:?} rfind={:?}", trimmed, parts, stripped, linesVec, rf)

    // 2. Slice helpers: sort, binarySearch, reverse
    var nums = vec[5, 1, 4, 2, 8, 3, 7, 6]
    nums.asMutSlice().sort()
    let found = nums.asSlice().binarySearch(&4)
    let missing = nums.asSlice().binarySearch(&9)
    nums.asMutSlice().reverse()
    println("slice: sorted_rev={:?} found={:?} missing={:?}", nums, found, missing)

    // 3. HashMap: insert, get, getMut, remove, entry().orInsert(), rehash >20 keys, word count
    var counts: HashMap<&string, uint> = HashMap.new()
    let text = "the quick brown fox jumps over the lazy dog the fox"
    for word in text.splitWhitespace() {
        *counts.entry(word).orInsert(0) += 1
    }
    var ranked: Vec<(&string, uint)> = counts.iter().map(func(kv) { (*kv.0, *kv.1) }).collect()
    ranked.asMutSlice().sortBy(func(a, b) {
        let ord = b.1.cmp(&a.1)
        if ord == Ordering.Equal { a.0.cmp(&b.0) } else { ord }
    })
    println("words: len={} top0={}({}) top1={}({})",
        counts.len(), ranked[0].0, ranked[0].1, ranked[1].0, ranked[1].1)

    // Rehash stress test (>24 entries) + remove
    var big: HashMap<int32, int32> = HashMap.new()
    var i: int32 = 0
    while i < 30 {
        big.insert(i, i * 10)
        i += 1
    }
    let old5 = big.insert(5, 555)
    let rem10 = big.remove(&10)
    println("map_big: len={} old5={:?} rem10={:?} get5={:?} has10={}",
        big.len(), old5, rem10, big.get(&5), big.containsKey(&10))

    // 4. HashSet
    var s1: HashSet<int32> = HashSet.new()
    s1.insert(1)
    s1.insert(2)
    s1.insert(3)
    var s2: HashSet<int32> = HashSet.new()
    s2.insert(2)
    s2.insert(3)
    var s3: HashSet<int32> = HashSet.new()
    s3.insert(9)
    println("set: len={} has2={} sub={} sup={} disj={}",
        s1.len(), s1.contains(&2), s2.isSubset(&s1), s1.isSuperset(&s2), s1.isDisjoint(&s3))

    // 5. Deque / VecDeque wrap-around & growth
    var dq: VecDeque<int32> = Deque.new()
    dq.pushBack(10)
    dq.pushBack(20)
    dq.pushFront(5)
    dq.pushFront(1)
    let pf = dq.popFront()
    let pb = dq.popBack()
    var k: int32 = 100
    while k < 110 {
        dq.pushBack(k)
        k += 1
    }
    let dqVec: Vec<int32> = dq.iter().copied().collect()
    println("deque: pf={:?} pb={:?} len={} front={:?} back={:?} items={:?}",
        pf, pb, dq.len(), dq.front(), dq.back(), dqVec)

    // 6. SortedMap / BTreeMap & SortedSet / BTreeSet
    var sm: BTreeMap<int32, &string> = SortedMap.new()
    sm.insert(30, "thirty")
    sm.insert(10, "ten")
    sm.insert(20, "twenty")
    let smKeys: Vec<int32> = sm.keys().copied().collect()
    let smRev: Vec<int32> = sm.iter().rev().map(func(kv) { *kv.0 }).collect()
    let first = sm.firstKeyValue().unwrap()
    let last = sm.lastKeyValue().unwrap()
    sm.remove(&20)
    println("smap: keys={:?} rev={:?} first={} last={} after_rem={}",
        smKeys, smRev, first.1, last.1, sm.len())

    var ss: BTreeSet<int32> = SortedSet.new()
    ss.insert(4)
    ss.insert(1)
    ss.insert(3)
    ss.insert(1)
    let ssItems: Vec<int32> = ss.iter().copied().collect()
    println("sset: items={:?}", ssItems)

    // 7. PriorityQueue / BinaryHeap
    var pq: BinaryHeap<int32> = PriorityQueue.new()
    pq.push(3)
    pq.push(10)
    pq.push(1)
    pq.push(7)
    pq.push(10)
    let top = *pq.peek().unwrap()
    var popped: Vec<int32> = vec[]
    while let Some(v) = pq.pop() {
        popped.push(v)
    }
    println("pq: top={} popped={:?}", top, popped)
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_collections_and_str");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "\
str: trimmed=hello,world,vertex parts=[\"hello\", \"world\", \"vertex\"] stripped=core lines=[\"a\", \"b\", \"c\"] rfind=Some(3)
slice: sorted_rev=[8, 7, 6, 5, 4, 3, 2, 1] found=Ok(3) missing=Err(8)
words: len=8 top0=the(3) top1=fox(2)
map_big: len=29 old5=Some(50) rem10=Some(100) get5=Some(555) has10=false
set: len=3 has2=true sub=true sup=true disj=true
deque: pf=Some(1) pb=Some(20) len=12 front=Some(5) back=Some(109) items=[5, 10, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109]
smap: keys=[10, 20, 30] rev=[30, 20, 10] first=ten last=thirty after_rem=2
sset: items=[1, 3, 4]
pq: top=10 popped=[10, 10, 7, 3, 1]
"
    );
}

#[test]
fn std_path_io_and_fs() {
    let src = r#"
package main

import "fs"
import { Path } from "path"
import { BufReader, BufWriter, BlockingWriter, ErrorKind } from "io"

func main() {
    // 1. Path manipulation
    let p = Path.from("/tmp/vertex_fs_test_dir").join("nested/hello.txt")
    println("path: str={} abs={} parent={:?} name={:?} stem={:?} ext={:?} md={}",
        p.asStr(), p.isAbsolute(), p.parent(), p.fileName(), p.fileStem(), p.extension(),
        p.withExtension("md").asStr())

    // 2. Filesystem operations in a temp directory
    let root = Path.from("/tmp/vsc_std_fs_test_run")
    if fs.existsBlocking(root.asStr()) {
        fs.removeDirAllBlocking(root.asStr()).unwrap()
    }
    let sub = root.join("a/b")
    fs.createDirAllBlocking(sub.asStr()).unwrap()

    let f1 = sub.join("note.txt")
    fs.writeTextBlocking(f1.asStr(), "line1\nline2\nline3\n").unwrap()
    let readBack = fs.readTextBlocking(f1.asStr()).unwrap()
    let meta = fs.metadataBlocking(f1.asStr()).unwrap()
    println("fs1: exists={} isFile={} isDir={} len={} same={}",
        fs.existsBlocking(f1.asStr()), meta.isFile(), fs.isDirBlocking(sub.asStr()),
        meta.len(), readBack.asStr() == "line1\nline2\nline3\n")

    // 3. BufWriter + BufReader lines
    let f2 = sub.join("buf.txt")
    {
        let raw = fs.File.createBlocking(f2.asStr()).unwrap()
        var bw = BufWriter.new(raw)
        bw.writeAllBlocking("alpha\nbeta\r\ngamma\n".asBytes()).unwrap()
        bw.flushBlocking().unwrap()
    }
    let rf = fs.File.openBlocking(f2.asStr()).unwrap()
    let br = BufReader.new(rf)
    var lines: Vec<string> = vec[]
    for lr in br.linesBlocking() {
        lines.push(lr.unwrap())
    }
    println("buf: lines={:?}", lines)

    // 4. copyBlocking + renameBlocking + readDirBlocking
    let f3 = sub.join("copied.txt")
    let copiedBytes = fs.copyBlocking(f1.asStr(), f3.asStr()).unwrap()
    let f4 = sub.join("renamed.txt")
    fs.renameBlocking(f3.asStr(), f4.asStr()).unwrap()
    let entries = fs.readDirBlocking(sub.asStr()).unwrap()
    var names: Vec<string> = vec[]
    for e in &entries {
        names.push(String.from(e.fileName()))
    }
    names.asMutSlice().sort()
    println("dir: copied={} names={:?}", copiedBytes, names)

    // 5. Missing file returns ErrorKind.NotFound
    let missingErr = fs.readTextBlocking("/tmp/vsc_std_fs_test_run/does_not_exist.txt").unwrapErr()
    println("err: kind={:?}", missingErr.kind() == ErrorKind.NotFound)

    // Clean up
    fs.removeDirAllBlocking(root.asStr()).unwrap()
    println("cleanup: exists={}", fs.existsBlocking(root.asStr()))
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(&host_tmp(src), "std_path_io_and_fs");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    // Windows joins with `\\`, and leaves the `/` already in the path.
    let path_line = if cfg!(windows) {
        "path: str=/tmp/vertex_fs_test_dir\\nested/hello.txt abs=true parent=Some(\"/tmp/vertex_fs_test_dir\\\\nested\") name=Some(\"hello.txt\") stem=Some(\"hello\") ext=Some(\"txt\") md=/tmp/vertex_fs_test_dir\\nested/hello.md"
    } else {
        "path: str=/tmp/vertex_fs_test_dir/nested/hello.txt abs=true parent=Some(\"/tmp/vertex_fs_test_dir/nested\") name=Some(\"hello.txt\") stem=Some(\"hello\") ext=Some(\"txt\") md=/tmp/vertex_fs_test_dir/nested/hello.md"
    };
    assert_eq!(
        stdout,
        host_tmp(&format!(
            "\
{path_line}
fs1: exists=true isFile=true isDir=true len=18 same=true
buf: lines=[\"alpha\", \"beta\", \"gamma\"]
dir: copied=18 names=[\"buf.txt\", \"note.txt\", \"renamed.txt\"]
err: kind=true
cleanup: exists=false
"
        ))
    );
}

#[test]
fn std_env_process_and_time() {
    let src = r#"
package main

import "env"
import "process"
import { Duration, Instant, Timestamp, sleepBlocking } from "time"
import { fromUtf8 } from "str"

func main() {
    // 1. env: args, get/set/remove, currentDir, tempDir, os, arch
    let argv = env.args()
    env.set("VERTEX_TEST_ENV_KEY", "hello_vertex")
    let got = env.get("VERTEX_TEST_ENV_KEY").unwrap()
    env.remove("VERTEX_TEST_ENV_KEY")
    let gone = env.get("VERTEX_TEST_ENV_KEY").isNone()
    let cwd = env.currentDir().unwrap()
    println("env: argc_ok={} got={} gone={} cwd_abs={} os={} arch={}",
        argv.len() >= 1, got, gone, cwd.isAbsolute(), env.os(), env.arch())

    // 2. process: id, Command.outputBlocking with args and env
    let pid = process.id()
    var cmd = process.Command.new(SHELL)
    cmd.arg(SHELL_FLAG).arg(PRINT_SCRIPT)
    cmd.env("VSC_CHILD_VAR", "42")
    let out = cmd.outputBlocking().unwrap()
    let outStr = fromUtf8(out.stdout.asSlice()).unwrap()
    let errStr = fromUtf8(out.stderr.asSlice()).unwrap()
    println("proc: pid_ok={} ok={} code={:?} out={} err={}",
        pid > 0, out.status.success(), out.status.code(), outStr, errStr)

    var failCmd = process.Command.new(SHELL)
    failCmd.arg(SHELL_FLAG).arg("exit 7")
    let st = failCmd.statusBlocking().unwrap()
    println("proc_fail: ok={} code={:?}", st.success(), st.code())

    // 3. time: Instant, sleepBlocking, Timestamp
    let t0 = Instant.now()
    sleepBlocking(Duration.fromMillis(15))
    let dt = t0.elapsed()
    let wall = Timestamp.now()
    println("time: slept_ok={} wall_ok={}", dt.asMillis() >= 10, wall.asSecs() > 1700000000)
}
"#;
    // `set /p` prints without a newline (and fails, reading nothing); its
    // text runs up to the `<`, so nothing else may sit in between.
    let shell = if cfg!(windows) {
        r#"const SHELL: &string = "cmd"
const SHELL_FLAG: &string = "/c"
const PRINT_SCRIPT: &string = "set /p =out=%VSC_CHILD_VAR%<nul& 1>&2 set /p =err=ok<nul& exit 0"
"#
    } else {
        r#"const SHELL: &string = "/bin/sh"
const SHELL_FLAG: &string = "-c"
const PRINT_SCRIPT: &string = "printf 'out=%s' \"$VSC_CHILD_VAR\"; printf 'err=ok' >&2"
"#
    };
    let src = format!("{src}\n{shell}");
    let (code, stdout, stderr, _) = compile_and_run_binary(&src, "std_env_process_and_time");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    let (os, arch) = (std::env::consts::OS, std::env::consts::ARCH);
    assert_eq!(
        stdout,
        format!(
            "\
env: argc_ok=true got=hello_vertex gone=true cwd_abs=true os={os} arch={arch}
proc: pid_ok=true ok=true code=Some(0) out=out=42 err=err=ok
proc_fail: ok=false code=Some(7)
time: slept_ok=true wall_ok=true
"
        )
    );
}

#[test]
fn std_threads_sync_and_channel() {
    let src = r#"
package main

import { Mutex, RwLock, Once } from "sync"
import { Rc } from "rc"
import "thread"
import "channel"

func main() {
    // 1. README 4-thread Arc<Mutex<int64>> counter example
    let counter = Arc.new(Mutex.new(0 as int64))
    var handles: Vec<thread.JoinHandle<int64>> = vec[]
    var t: int64 = 0
    while t < 4 {
        let c = counter.clone()
        let tid = t
        handles.push(thread.spawn(func() -> int64 {
            var i: int64 = 0
            while i < 1000 {
                *c.lock() += 1
                i += 1
            }
            tid * 10
        }))
        t += 1
    }
    var tidSum: int64 = 0
    for h in handles {
        tidSum += h.join().unwrap()
    }
    println("mutex: count={} tidSum={} strong={}", *counter.lock(), tidSum, Arc.strongCount(&counter))

    // 2. RwLock + Once
    let rw = Arc.new(RwLock.new(10 as int32))
    let r1 = *rw.read()
    *rw.write() = 99
    let r2 = *rw.read()

    let once = Arc.new(Once.new())
    let hits = Arc.new(Mutex.new(0 as int32))
    var oh: Vec<thread.JoinHandle<()>> = vec[]
    var k: int32 = 0
    while k < 4 {
        let o = once.clone()
        let h = hits.clone()
        oh.push(thread.spawn(func() {
            o.callOnce(func() {
                *h.lock() += 1
            })
        }))
        k += 1
    }
    for j in oh {
        j.join().unwrap()
    }
    println("rw_once: r1={} r2={} hits={} done={}", r1, r2, *hits.lock(), once.isCompleted())

    // 3. MPMC channel (bounded + multi-producer)
    let (tx, rx) = channel.bounded<int32>(4)
    let tx2 = tx.clone()
    let p1 = thread.spawn(func() {
        var i: int32 = 1
        while i <= 5 {
            tx.sendBlocking(i).unwrap()
            i += 1
        }
    })
    let p2 = thread.spawn(func() {
        var i: int32 = 10
        while i <= 50 {
            tx2.sendBlocking(i).unwrap()
            i += 10
        }
    })
    var chSum: int32 = 0
    var chCount: int32 = 0
    for v in rx {
        chSum += v
        chCount += 1
    }
    p1.join().unwrap()
    p2.join().unwrap()
    println("channel: count={} sum={}", chCount, chSum)

    // 4. Rc + availableParallelism
    let r = Rc.new(77 as int32)
    let rClone = r.clone()
    let rcCount = Rc.strongCount(&r)
    drop(rClone)
    println("rc_par: val={} c2={} c1={} cores_ok={}", *r, rcCount, Rc.strongCount(&r), thread.availableParallelism() >= 1)
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_threads_sync_and_channel");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "\
mutex: count=4000 tidSum=60 strong=1
rw_once: r1=10 r2=99 hits=1 done=true
channel: count=10 sum=165
rc_par: val=77 c2=2 c1=1 cores_ok=true
"
    );
}

#[test]
fn std_async_task_runtime() {
    let src = r#"
package main

import "task"
import "time"
import "fs"
import { Duration, Instant } from "time"

async func computeSquare(n: int64) -> int64 {
    task.yieldNow().await
    time.sleep(Duration.fromMillis(10)).await
    n * n
}

async func main() {
    // 1. Zero-boilerplate async main using std/task @lang("blockOn")
    let t0 = Instant.now()
    let h1 = task.spawn(computeSquare(6))
    let h2 = task.spawn(computeSquare(7))
    let (a, b) = task.join(h1, h2).await
    let elapsed = t0.elapsed()

    // 2. spawnBlocking
    let blk = task.spawnBlocking(func() -> int64 { 100 + 23 }).await

    // 3. Async fs.writeText & fs.readText
    let p = "/tmp/vsc_std_async_fs_test.txt"
    fs.writeText(p, "hello async vertex").await.unwrap()
    let content = fs.readText(p).await.unwrap()
    fs.removeFileBlocking(p).unwrap()

    println("async: a={} b={} sum={} blk={} slept_ok={} content={}",
        a, b, a + b, blk, elapsed.asMillis() >= 8, content)
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(&host_tmp(src), "std_async_task_runtime");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "async: a=36 b=49 sum=85 blk=123 slept_ok=true content=hello async vertex\n"
    );
}

#[test]
fn std_runtime_threads_attr() {
    let src = r#"
package main

import "task"

@runtime(threads = 1)
async func main() {
    let h = task.spawn(async { 40 + 2 })
    println("workers={} val={}", task.workerCount(), h.await)
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_runtime_threads_attr");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "workers=1 val=42\n");
}

#[test]
fn std_task_executor_timer_and_async_channel() {
    let src = r#"
package main

import "task"
import "time"
import "channel"
import { Duration, Instant } from "time"
import { AtomicUint, Ordering } from "sync/atomic"

static DONE: AtomicUint = AtomicUint.new(0)

async func nap(ms: uint64) -> uint64 {
    time.sleep(Duration.fromMillis(ms)).await
    let _ = DONE.fetchAdd(1, Ordering.Relaxed)
    ms
}

async func producer(tx: channel.Sender<int32>) {
    var i: int32 = 1
    while i <= 20 {
        tx.send(i).await.unwrap()
        i += 1
    }
}

async func main() {
    // 1. Thousands of sleeping tasks share the worker pool and one timer
    //    thread, so they all finish in about one sleep.
    let start = Instant.now()
    var hs: Vec<task.TaskHandle<uint64>> = vec[]
    var i = 0
    while i < 2000 {
        hs.push(task.spawn(nap(50)))
        i += 1
    }
    var total: uint64 = 0
    for h in hs {
        total += h.await
    }
    println("spawn: done={} total={} together={}",
        DONE.load(Ordering.Relaxed), total, start.elapsed().asMillis() < 1000)

    // 2. Async bounded channel: a producer task waits while it's full.
    let (tx, rx) = channel.bounded<int32>(2)
    let p = task.spawn(producer(tx))
    var sum: int32 = 0
    loop {
        match rx.recv().await {
            Ok(v) => sum += v
            Err(_) => break
        }
    }
    p.await
    println("channel: sum={}", sum)

    // 3. Timeouts; a timed-out future is dropped and never finishes.
    let fast = task.timeout(Duration.fromMillis(500), nap(1)).await
    let slow = task.timeout(Duration.fromMillis(5), nap(10000)).await
    time.sleep(Duration.fromMillis(20)).await
    println("timeout: fast={:?} slow={} done={}", fast, slow.isErr(), DONE.load(Ordering.Relaxed))
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_task_executor_timer_and_async_channel");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "spawn: done=2000 total=100000 together=true\nchannel: sum=210\ntimeout: fast=Ok(1) slow=true done=2001\n"
    );
}

#[test]
fn std_block_on_inside_the_runtime_panics() {
    let src = r#"
package main

import "task"

async func inner() -> int32 { 1 }

async func nested() {
    let _ = task.blockOn(inner())
}

async func main() {
    task.spawn(nested()).await
}
"#;
    let (code, _stdout, stderr, _) = compile_and_run_binary(src, "std_block_on_inside_the_runtime_panics");
    assert_eq!(code, 101, "stderr:\n{stderr}");
    assert!(
        stderr.contains("`task.blockOn` can't run inside the task runtime; use `.await` instead"),
        "stderr:\n{stderr}"
    );
}

#[test]
fn std_thread_handles_scope_barrier_and_lazy() {
    let src = r#"
package main

import { Barrier, Lazy, Mutex } from "sync"
import { AtomicBool, AtomicUint, Ordering } from "sync/atomic"
import "thread"

static CALLS: AtomicUint = AtomicUint.new(0)

func buildTable() -> Vec<uint32> {
    let _ = CALLS.fetchAdd(1, Ordering.Relaxed)
    vec[1, 2, 3]
}

static TABLE: Lazy<Vec<uint32>, func() -> Vec<uint32>> = Lazy.new(buildTable)

func depth(n: uint64) -> uint64 {
    if n == 0 { 0 } else { 1 + depth(n - 1) }
}

func main() {
    // 1. Names and IDs.
    let me = thread.current()
    println("main: {:?} {:?}", me.name(), me.id())
    let named = thread.Builder.new().name("worker-1".toString()).spawn(func() -> String {
        let t = thread.current()
        format("{}:{:?}", t.name().unwrapOr("?"), t.id())
    }).unwrap()
    println("named: {}", named.join().unwrap())
    let unnamed = thread.spawn(func() -> bool { thread.current().name().isNone() })
    let other = unnamed.thread().id() != me.id()
    println("unnamed: {} {}", unnamed.join().unwrap(), other)

    // 2. Scoped threads borrow locals.
    let words = ["a", "bb", "ccc"]
    var total = 0
    var longest = 0
    thread.scope(func(s) {
        s.spawn(func() { total = words.iter().map(func(w) { w.len() }).sum() })
        s.spawn(func() { longest = words[2].len() })
    })
    let r = thread.scope(func(s) {
        let a = s.spawn(func() -> uint { words.len() * 10 })
        let b = s.spawn(func() -> uint { words[0].len() })
        a.join().unwrap() + b.join().unwrap()
    })
    println("scope: {} {} {}", total, longest, r)

    // 3. park / unpark.
    let flag = Arc.new(AtomicBool.new(false))
    let f2 = flag.clone()
    let main = thread.current()
    let p = thread.spawn(func() {
        f2.store(true, Ordering.Release)
        main.unpark()
    })
    while !flag.load(Ordering.Acquire) {
        thread.park()
    }
    p.join().unwrap()
    println("park: {}", flag.load(Ordering.Acquire))

    // 4. A bigger stack.
    let big = thread.Builder.new().stackSize(32 * 1024 * 1024).spawn(func() -> uint64 { depth(100000) }).unwrap()
    println("stack: {}", big.join().unwrap())

    // 5. Barrier: one leader, everyone arrived first.
    let barrier = Arc.new(Barrier.new(4))
    let order = Arc.new(Mutex.new(Vec.new()))
    var hs: Vec<thread.JoinHandle<bool>> = vec[]
    var i = 0
    while i < 4 {
        let b = barrier.clone()
        let o = order.clone()
        let id = i
        hs.push(thread.spawn(func() -> bool {
            o.lock().push(id)
            let r = b.wait()
            let seen = o.lock().len()
            r.isLeader() && seen == 4
        }))
        i += 1
    }
    var leaders = 0
    for h in hs {
        if h.join().unwrap() { leaders += 1 }
    }
    println("barrier: {} {}", leaders, order.lock().len())

    // 6. Lazy in a static, forced from many threads, built once.
    var ts: Vec<thread.JoinHandle<uint>> = vec[]
    var k = 0
    while k < 8 {
        ts.push(thread.spawn(func() -> uint { TABLE.len() }))
        k += 1
    }
    var sum: uint = 0
    for t in ts { sum += t.join().unwrap() }
    println("lazy: {} {} {:?}", sum, CALLS.load(Ordering.Relaxed), *TABLE)
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_thread_handles_scope_barrier_and_lazy");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "main: Some(\"main\") ThreadId(1)\n\
         named: worker-1:ThreadId(2)\n\
         unnamed: true true\n\
         scope: 6 3 31\n\
         park: true\n\
         stack: 100000\n\
         barrier: 1 4\n\
         lazy: 24 1 [1, 2, 3]\n"
    );
}

#[test]
fn std_panic_names_the_thread() {
    let src = r#"
package main

import "thread"

func main() {
    let h = thread.Builder.new().name("loader".toString()).spawn(func() {
        let v: Option<int32> = None
        let _ = v.unwrap()
    }).unwrap()
    let _ = h.join()
}
"#;
    let (code, _stdout, stderr, _) = compile_and_run_binary(src, "std_panic_names_the_thread");
    assert_eq!(code, 101, "stderr:\n{stderr}");
    assert!(stderr.starts_with("thread 'loader' panicked at "), "stderr:\n{stderr}");
    assert!(stderr.contains("called `Option.unwrap()` on a `None` value"), "stderr:\n{stderr}");
}

#[test]
fn std_task_scope_spawn_local_and_blocking_pool() {
    let src = r#"
package main

import "task"
import "thread"
import "time"
import { Duration, Instant } from "time"
import { Rc } from "rc"
import { Cell } from "cell"

struct Noisy { name: &static string }
implement Drop for Noisy {
    func drop(&mut self) { println("dropped {}", self.name) }
}

async func fetch(words: &[&static string], i: uint, ms: uint64) -> Result<uint, String> {
    time.sleep(Duration.fromMillis(ms)).await
    Ok(words[i].len())
}

async func failAfter(ms: uint64) -> Result<uint, String> {
    time.sleep(Duration.fromMillis(ms)).await
    Err("boom".toString())
}

async func slow(ms: uint64) -> Result<uint, String> {
    let _n = Noisy { name: "slow child" }
    time.sleep(Duration.fromMillis(ms)).await
    println("slow child finished")
    Ok(0)
}

async func main() {
    let start = Instant.now()

    // 1. task.scope: borrowing children, results in the returned shape.
    let words = ["alpha", "be", "gamma"]
    let pair = task.scope(func(s) {
        let x = s.spawn(fetch(&words, 0, 30))
        let y = s.spawn(fetch(&words, 1, 10))
        (x, y)
    }).await
    println("pair: {:?}", pair)
    let all = task.scope(func(s) {
        var hs = Vec.new()
        var i: uint = 0
        while i < 3 {
            hs.push(s.spawn(fetch(&words, i, 5)))
            i += 1
        }
        hs
    }).await
    println("vec: {:?}", all)

    // 2. The first failure cancels the rest.
    let failed = task.scope(func(s) {
        s.spawn(slow(5000))
        s.spawn(failAfter(10))
    }).await
    println("failed: {:?}", failed)

    // 3. spawnLocal takes futures that aren't Send.
    let shared = Rc.new(Cell.new(0))
    let a = shared.clone()
    let h1 = task.spawnLocal(async {
        time.sleep(Duration.fromMillis(10)).await
        a.set(a.get() + 1)
        10
    })
    let b = shared.clone()
    let h2 = task.spawnLocal(async {
        b.set(b.get() + 2)
        task.yieldNow().await
        b.set(b.get() + 4)
        20
    })
    println("local: {}", h1.await + h2.await + shared.get())

    // 4. spawnBlocking runs on a pool of named threads, in parallel.
    var hs: Vec<task.TaskHandle<uint64>> = vec[]
    var i: uint64 = 0
    while i < 20 {
        let n = i
        hs.push(task.spawnBlocking(func() -> uint64 {
            thread.sleep(Duration.fromMillis(20))
            n * 2
        }))
        i += 1
    }
    var sum: uint64 = 0
    for h in hs {
        sum += h.await
    }
    let name = task.spawnBlocking(func() -> String {
        thread.current().name().unwrapOr("?").toString()
    }).await
    println("blocking: {} {}", sum, name)
    println("fast: {}", start.elapsed().asMillis() < 2000)
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_task_scope_spawn_local_and_blocking_pool");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "pair: Ok((5, 2))\n\
         vec: Ok([5, 2, 5])\n\
         dropped slow child\n\
         failed: Err(\"boom\")\n\
         local: 37\n\
         blocking: 380 task-blocking\n\
         fast: true\n"
    );
}

/// A `break` or `continue` drops the locals of the scopes it leaves, at the
/// jump, in reverse order, as in Rust; a moved-out local isn't dropped again.
#[test]
fn drops_locals_on_break_and_continue() {
    let src = r#"
package main

struct G { n: int32 }

implement Drop for G {
    func drop(&mut self) { println("drop G{}", self.n) }
}

func consume(g: G) { println("consume G{}", g.n) }

func main() {
    var i = 0
    while i < 3 {
        let g = G { n: i }
        i += 1
        if i == 2 {
            continue
        }
        println("body {}", i)
    }
    println("--")
    var j = 0
    outer: loop {
        let a = G { n: 10 + j }
        loop {
            let b = G { n: 20 + j }
            j += 1
            if j == 2 {
                break outer
            }
            break
        }
        println("outer tail {}", j)
    }
    println("--")
    loop {
        let c = G { n: 30 }
        consume(c)
        break
    }
    println("--")
    var k = 0
    loop {
        let v = {
            let g = G { n: 50 + k }
            if k >= 1 {
                break
            }
            k
        }
        println("v={}", v)
        k += 1
    }
    println("--")
    let r = loop {
        let d = G { n: 40 }
        break d.n + 1
    }
    println("r={}", r)
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "drops_locals_on_break_and_continue");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "body 1\ndrop G0\ndrop G1\nbody 3\ndrop G2\n--\n\
         drop G20\nouter tail 1\ndrop G10\ndrop G21\ndrop G11\n--\n\
         consume G30\ndrop G30\n--\n\
         drop G50\nv=0\ndrop G51\n--\n\
         drop G40\nr=41\n"
    );
}

#[test]
fn std_range_slicing_and_copy_from_slice() {
    let src = r#"package main

func fill(buf: &mut [uint8]) {
    var i: uint = 0
    while i < buf.len() { buf[i] = i as uint8; i += 1 }
}

func main() {
    var buf: [uint8; 6] = [1, 2, 3, 4, 5, 6]
    let n = 3
    println("{:?} {:?} {:?} {:?} {:?} {:?}", &buf[0..n], &buf[2..], &buf[..2], &buf[..], &buf[1..=2], &buf[..=0])
    fill(&mut buf[2..5])
    println("{:?}", buf)
    let v = vec[10, 20, 30, 40]
    let s: &[int32] = &v
    println("{:?} {:?}", &s[1..3], &v[2..])
    let text = "héllo, world"
    println("[{}] [{}] [{}]", &text[0..1], &text[1..3], &text[7..])
    var w: Vec<uint8> = vec[0; 4]
    w[1..3].copyFromSlice(&[7, 8])
    println("{:?}", w)
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_range_slicing_and_copy_from_slice");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "[1, 2, 3] [3, 4, 5, 6] [1, 2] [1, 2, 3, 4, 5, 6] [2, 3] [1]\n[1, 2, 0, 1, 2, 6]\n[20, 30] [30, 40]\n[h] [é] [ world]\n[0, 7, 8, 0]\n");
}

#[test]
fn std_parse_ints_and_bools() {
    let src = r#"package main

import { ParseIntError, IntErrorKind } from "num"

func port(s: &string) -> Result<uint16, ParseIntError> {
    let p: uint16 = s.parse()?
    Ok(p)
}

func main() {
    println("{:?} {:?} {:?}", port("8080"), port("+80"), port("70000"))
    println("{:?} {:?}", "-128".parse<int8>(), "-129".parse<int8>())
    println("{:?} {:?} {:?}", "".parse<int32>(), "-".parse<int32>(), "-1".parse<uint32>())
    println("{:?} {:?}", uint32.fromStrRadix("ff", 16), uint16.fromStrRadix("FFFF", 16))
    println("{:?} {:?}", "true".parse<bool>(), "yes".parse<bool>())
    match "12a".parse<int64>() {
        Err(e) => println("{e} / {:?}", e.kind() == &IntErrorKind.InvalidDigit)
        Ok(_) => {}
    }
    println("{}", "70000".parse<uint16>().unwrapErr())
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_parse_ints_and_bools");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "Ok(8080) Ok(80) Err(ParseIntError { kind: PosOverflow })\nOk(-128) Err(ParseIntError { kind: NegOverflow })\nErr(ParseIntError { kind: Empty }) Err(ParseIntError { kind: InvalidDigit }) Err(ParseIntError { kind: InvalidDigit })\nOk(255) Ok(65535)\nOk(true) Err(ParseBoolError)\ninvalid digit found in string / true\nnumber too large to fit in target type\n");
}

#[test]
fn std_array_traits_and_try_from_slice() {
    let src = r#"package main
import { HashSet } from "collections"

@derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Debug)
struct V4 {
    octets: [uint8; 4]
}

func main() {
    let a = V4 { octets: [10, 0, 0, 1] }
    let b = a.clone()
    var set = HashSet.new()
    set.insert(a)
    println("{} {} {:?}", set.contains(&b), V4 { octets: [1, 0, 0, 0] } < a, a)
    let names: [String; 2] = ["x".toString(), "y".toString()]
    println("{:?}", names.clone())
    let bytes: &[uint8] = &[192, 168, 1, 1, 9]
    let ip: Result<[uint8; 4], _> = bytes[0..4].tryInto()
    let bad: Result<[uint8; 4], _> = bytes.tryInto()
    println("{:?} {:?}", ip, bad)
    let s: &[int32] = &[1, 2, 3]
    println("{:?}", s.cmp(&[1, 2]))
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_array_traits_and_try_from_slice");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "true true V4 { octets: [10, 0, 0, 1] }\n[\"x\", \"y\"]\nOk([192, 168, 1, 1]) Err(TryFromSliceError(()))\nGreater\n");
}

#[test]
fn std_where_self_sized_and_dyn() {
    let src = r#"package main

trait Source {
    func pollIt(&mut self) -> uint
    func twice(&mut self) -> uint where Self: Sized { self.pollIt() * 2 }
    func make() -> Self where Self: Sized
}
struct S
implement Source for S {
    func pollIt(&mut self) -> uint { 21 }
    func make() -> S { S }
}

func total(srcs: &mut [Box<dyn Source>]) -> uint {
    var t: uint = 0
    for s in srcs.iterMut() { t += s.pollIt() }
    t
}

func main() {
    var s = S
    println("generic: {}", s.twice())
    let d: &mut dyn Source = &mut s
    println("dyn: {}", d.pollIt())
    var v: Vec<Box<dyn Source>> = Vec.new()
    v.push(Box.new(S.make()))
    v.push(Box.new(S))
    println("boxed: {}", total(&mut v))
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_where_self_sized_and_dyn");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "generic: 42\ndyn: 21\nboxed: 42\n");
}

#[test]
fn std_main_returning_result_and_exit_codes() {
    let src = r#"package main

func main() -> Result<(), String> {
    println("before")
    Err("boom".toString())
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_main_returning_err");
    assert_eq!(code, 1, "stderr:\n{stderr}");
    assert_eq!(stdout, "before\n");
    assert_eq!(stderr, "Error: \"boom\"\n");

    let src = r#"package main

import { ExitCode } from "process"

func main() -> ExitCode {
    ExitCode.from(42)
}
"#;
    let (code, _, stderr, _) = compile_and_run_binary(src, "std_main_returning_exit_code");
    assert_eq!(code, 42, "stderr:\n{stderr}");
}

#[test]
fn std_io_error_rust_formats() {
    let src = r#"package main

import { Error, ErrorKind } from "io"
import { File } from "fs"

func main() {
    let e = File.openBlocking("/no/such/file").unwrapErr()
    println("{e}")
    println("{e:?}")
    println("{:?} {:?}", e.kind(), e.rawOsError())
    let p = Error.fromRawOsError(DENIED)
    println("{p} | {:?}", p.kind())
    let k = Error.fromKind(ErrorKind.ConnectionRefused)
    println("{k} | {k:?}")
    let c = Error.new(ErrorKind.Other, "boom")
    println("{c} | {c:?}")
    let s = Error.fromStatic(ErrorKind.InvalidData, "bad bytes")
    println("{s} | {s:?} | {}", s.clone())
    let f: Error = ErrorKind.TimedOut.into()
    println("{f} [{:>12}] {}", ErrorKind.AddressInUse, ErrorKind.WouldBlock == ErrorKind.WouldBlock)
}
"#;
    // The OS's codes and messages: `ERROR_PATH_NOT_FOUND` and
    // `ERROR_ACCESS_DENIED` on Windows, `ENOENT` and `EACCES` elsewhere.
    let (denied, os_lines) = if cfg!(windows) {
        (5, "The system cannot find the path specified. (os error 3)\nOs { code: 3, kind: NotFound, message: \"The system cannot find the path specified.\" }\nNotFound Some(3)\nAccess is denied. (os error 5) | PermissionDenied\n")
    } else {
        (13, "No such file or directory (os error 2)\nOs { code: 2, kind: NotFound, message: \"No such file or directory\" }\nNotFound Some(2)\nPermission denied (os error 13) | PermissionDenied\n")
    };
    let src = format!("{src}\nconst DENIED: int32 = {denied}\n");
    let (code, stdout, stderr, _) = compile_and_run_binary(&src, "std_io_error_rust_formats");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, os_lines.to_string() + "connection refused | Kind(ConnectionRefused)\nboom | Custom { kind: Other, error: \"boom\" }\nbad bytes | Error { kind: InvalidData, message: \"bad bytes\" } | bad bytes\ntimed out [address in use] true\n");
}

#[test]
fn std_net_addresses_and_parsing() {
    let src = r#"package main

import { IpAddress, Ipv4Address, Ipv6Address, SocketAddress, SocketAddressV6 } from "net"
import { HashSet } from "collections"

func show(s: &string) {
    match s.parse<IpAddress>() {
        Ok(ip) => println("{s} -> {ip} v4={} loop={} priv={} global={}", ip.isV4(), ip.isLoopback(), ip.isPrivate(), ip.isGlobal())
        Err(e) => println("{s} -> error: {e} / {e:?}")
    }
}

func sock(s: &string) {
    match s.parse<SocketAddress>() {
        Ok(a) => println("{s} -> {a} ip={} port={}", a.ip(), a.port())
        Err(e) => println("{s} -> error: {e}")
    }
}

func main() {
    for s in ["127.0.0.1", "10.1.2.3", "8.8.8.8", "256.1.1.1", "01.2.3.4", "1.2.3", "::", "::1", "2001:db8::1",
              "2001:0db8:0000:0000:0000:ff00:0042:8329", "::ffff:192.0.2.128", "1:0:0:1:0:0:0:1", "1:0:1:0:1:0:1:0",
              "fe80::1", "::1.2.3.4", "1::2::3", "12345::", "2606:4700:4700::1111", "1.2.3.4.5", ""].iter() {
        show(*s)
    }
    for s in ["127.0.0.1:8080", "[::1]:443", "[fe80::1%2]:80", "1.2.3.4:65536", "1.2.3.4", "[::1]", "[::1]:00080"].iter() {
        sock(*s)
    }
    let a = Ipv4Address.new(192, 168, 0, 1)
    println("[{:>16}] [{:<16}] {:?} {}", a, a, a, a.toBits())
    println("{} {}", Ipv4Address.LOCALHOST, Ipv6Address.LOCALHOST)
    let v6 = Ipv6Address.new(0, 0, 0, 0, 0, 0xffff, 0xc000, 0x0280)
    println("{v6} {:?} {:?}", v6.toIpv4Mapped(), IpAddress.V6(v6).toCanonical())
    println("{:?}", v6.segments())
    var set = HashSet.new()
    set.insert("1.2.3.4:5".parse<SocketAddress>().unwrap())
    println("{} {}", set.contains(&SocketAddress.new(IpAddress.V4(Ipv4Address.new(1, 2, 3, 4)), 5)), IpAddress.V4(a) < IpAddress.V6(v6))
    let mut_a = SocketAddress.new(IpAddress.V4(a), 1).withPort(9)
    println("{mut_a} {}", SocketAddressV6.new(Ipv6Address.LOCALHOST, 1, 0, 3))
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_net_addresses_and_parsing");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "127.0.0.1 -> 127.0.0.1 v4=true loop=true priv=false global=false\n10.1.2.3 -> 10.1.2.3 v4=true loop=false priv=true global=false\n8.8.8.8 -> 8.8.8.8 v4=true loop=false priv=false global=true\n256.1.1.1 -> error: invalid IP address syntax / AddressParseError(Ip)\n01.2.3.4 -> error: invalid IP address syntax / AddressParseError(Ip)\n1.2.3 -> error: invalid IP address syntax / AddressParseError(Ip)\n:: -> :: v4=false loop=false priv=false global=false\n::1 -> ::1 v4=false loop=true priv=false global=false\n2001:db8::1 -> 2001:db8::1 v4=false loop=false priv=false global=false\n2001:0db8:0000:0000:0000:ff00:0042:8329 -> 2001:db8::ff00:42:8329 v4=false loop=false priv=false global=false\n::ffff:192.0.2.128 -> ::ffff:192.0.2.128 v4=false loop=false priv=false global=false\n1:0:0:1:0:0:0:1 -> 1:0:0:1::1 v4=false loop=false priv=false global=true\n1:0:1:0:1:0:1:0 -> 1:0:1:0:1:0:1:0 v4=false loop=false priv=false global=true\nfe80::1 -> fe80::1 v4=false loop=false priv=false global=false\n::1.2.3.4 -> ::102:304 v4=false loop=false priv=false global=true\n1::2::3 -> error: invalid IP address syntax / AddressParseError(Ip)\n12345:: -> error: invalid IP address syntax / AddressParseError(Ip)\n2606:4700:4700::1111 -> 2606:4700:4700::1111 v4=false loop=false priv=false global=true\n1.2.3.4.5 -> error: invalid IP address syntax / AddressParseError(Ip)\n -> error: invalid IP address syntax / AddressParseError(Ip)\n127.0.0.1:8080 -> 127.0.0.1:8080 ip=127.0.0.1 port=8080\n[::1]:443 -> [::1]:443 ip=::1 port=443\n[fe80::1%2]:80 -> [fe80::1%2]:80 ip=fe80::1 port=80\n1.2.3.4:65536 -> error: invalid socket address syntax\n1.2.3.4 -> error: invalid socket address syntax\n[::1] -> error: invalid socket address syntax\n[::1]:00080 -> [::1]:80 ip=::1 port=80\n[     192.168.0.1] [192.168.0.1     ] 192.168.0.1 3232235521\n127.0.0.1 ::1\n::ffff:192.0.2.128 Some(192.0.2.128) 192.0.2.128\n[0, 0, 0, 0, 0, 65535, 49152, 640]\ntrue true\n192.168.0.1:9 [::1%3]:1\n");
}

#[test]
fn std_net_tcp_udp_and_lookup_on_loopback() {
    let src = r#"package main

import { TcpListener, TcpStream, UdpSocket, Shutdown, KeepAlive, IpAddress, lookupBlocking, resolveBlocking } from "net"
import { BlockingReader, BlockingWriter, ErrorKind, Error as IoError } from "io"
import { fromUtf8Unchecked } from "str"
import { Duration } from "time"
import { spawn } from "thread"

func main() -> Result<(), IoError> {
    // Every interface, dual-stack, then a connect by name.
    let listener = TcpListener.bindBlocking(":0")?
    let port = listener.localAddress()?.port()
    let server = spawn(func() {
        for stream in listener.incomingBlocking() {
            var s = stream.unwrap()
            var buf: [uint8; 64] = [0; 64]
            let n = s.readBlocking(&mut buf).unwrap()
            s.writeAllBlocking(&buf[..n]).unwrap()
            break
        }
    })
    var client = TcpStream.connectBlocking(format("localhost:{port}"))?
    client.setNoDelay(true)?
    println("nodelay={} loopback={}", client.noDelay()?, client.remoteAddress()?.ip().isLoopback())
    client.writeAllBlocking("hello net".asBytes())?
    var buf: [uint8; 64] = [0; 64]
    var got: uint = 0
    loop {
        let n = client.readBlocking(&mut buf[got..])?
        if n == 0 { break }
        got += n
    }
    println("echo: {}", unsafe { fromUtf8Unchecked(&buf[..got]) })
    server.join().unwrap()
    client.setReadTimeout(Some(Duration.fromMillis(250)))?
    println("readTimeout={:?} zero: {}", client.readTimeout()?, client.setReadTimeout(Some(Duration.zero())).unwrapErr())
    client.setKeepAlive(Some(KeepAlive.new().withIdle(Duration.fromSecs(30)).withCount(4)))?
    println("keepAlive={}", client.keepAlive()?)

    let dead = TcpListener.bindBlocking("127.0.0.1:0")?
    let deadAddr = dead.localAddress()?
    drop(dead)
    println("refused: {:?}", TcpStream.connectBlocking(deadAddr).unwrapErr().kind())
    // Windows retries a refused connect for about two seconds.
    println("refused with timeout: {:?}", TcpStream.connectTimeoutBlocking(&deadAddr, Duration.fromSecs(5)).unwrapErr().kind())

    let a = UdpSocket.bindBlocking("127.0.0.1:0")?
    let b = UdpSocket.bindBlocking("127.0.0.1:0")?
    a.sendToBlocking("ping".asBytes(), b.localAddress()?)?
    var ub: [uint8; 16] = [0; 16]
    let (n, from) = b.peekFromBlocking(&mut ub)?
    let (m, _) = b.recvFromBlocking(&mut ub)?
    println("udp: peek {n} recv {m} from a={}", from == a.localAddress()?)
    b.setReadTimeout(Some(Duration.fromMillis(50)))?
    println("udp empty: {:?}", b.recvBlocking(&mut ub).unwrapErr().kind())
    a.connectBlocking(b.localAddress()?)?
    a.sendBlocking("pong".asBytes())?
    println("udp connected: {}", b.recvBlocking(&mut ub)?)

    println("localhost loopback: {}", lookupBlocking("localhost")?.iter().any(func(ip: &IpAddress) -> bool { ip.isLoopback() }))
    println("literal: {:?} any: {:?}", lookupBlocking("10.0.0.1")?, resolveBlocking(":80")?)
    println("bad: {:?}", resolveBlocking("nonsense").unwrapErr())
    Ok(())
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_net_tcp_udp_and_lookup_on_loopback");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "nodelay=true loopback=true\necho: hello net\nreadTimeout=Some(250ms) zero: cannot set a 0 duration timeout\nkeepAlive=true\nrefused: ConnectionRefused\nrefused with timeout: ConnectionRefused\nudp: peek 4 recv 4 from a=true\nudp empty: WouldBlock\nudp connected: 4\nlocalhost loopback: true\nliteral: [10.0.0.1] any: [[::]:80, 0.0.0.0:80]\nbad: Error { kind: InvalidInput, message: \"invalid socket address\" }\n");
}

#[test]
fn std_net_async_sockets_on_the_reactor() {
    let src = r#"package main

import { TcpListener, TcpStream, UdpSocket, SocketAddress, Shutdown } from "net"
import { ErrorKind, BlockingReader, Error as IoError } from "io"
import { fromUtf8Unchecked } from "str"
import { Duration } from "time"
import { Arc } from "sync"
import "task"
import "time"

async func echo(s: TcpStream) -> Result<uint, IoError> {
    var buf: [uint8; 64] = [0; 64]
    var total: uint = 0
    loop {
        let n = s.read(&mut buf).await?
        if n == 0 { return Ok(total) }
        s.writeAll(&buf[..n]).await?
        total += n
    }
}

async func main() -> Result<(), IoError> {
    let listener = TcpListener.bind("127.0.0.1:0").await?
    let addr = listener.localAddress()?
    let server = task.spawn(async {
        let (s, _) = listener.accept().await.unwrap()
        echo(s).await.unwrap()
    })
    let client = TcpStream.connect(addr).await?
    client.writeAll("hello reactor".asBytes()).await?
    var buf: [uint8; 13] = [0; 13]
    client.readExact(&mut buf).await?
    println("echo: {}", unsafe { fromUtf8Unchecked(&buf) })
    client.shutdown(Shutdown.Write)?
    println("server saw {} bytes", server.await)

    let dead = TcpListener.bind("127.0.0.1:0").await?
    let deadAddr = dead.localAddress()?
    drop(dead)
    println("refused: {:?}", TcpStream.connect(deadAddr).await.unwrapErr().kind())

    // A connect race: a dead address first, then a live one.
    let live = TcpListener.bind("127.0.0.1:0").await?
    let liveAddr = live.localAddress()?
    let both = [deadAddr, liveAddr]
    let c = TcpStream.connect(&both[..]).await?
    println("raced to the live one: {}", c.remoteAddress()? == liveAddr)
    let (s, _) = live.accept().await?

    // A read that never finishes, under a timeout.
    var one: [uint8; 1] = [0; 1]
    println("timeout: {}", task.timeout(Duration.fromMillis(50), s.read(&mut one)).await.isErr())

    // Two waiters on one socket, borrowed by joined futures, both wake.
    var x: [uint8; 4] = [0; 4]
    var y: [uint8; 4] = [0; 4]
    let writer = async {
        time.sleep(Duration.fromMillis(20)).await
        c.writeAll("abcd".asBytes()).await
    }
    let (p1, (p2, w)) = task.join(s.peek(&mut x), task.join(s.peek(&mut y), writer)).await
    println("peeks: {} {} {}", p1?, p2?, w.isOk())

    // Spawned tasks share the stream through an Arc.
    let shared = Arc.new(s)
    let s1 = shared.clone()
    let s2 = shared.clone()
    let t1 = task.spawn(async { var b: [uint8; 2] = [0; 2]; s1.readExact(&mut b).await.unwrap(); b[0] })
    let t2 = task.spawn(async { var b: [uint8; 2] = [0; 2]; s2.readExact(&mut b).await.unwrap(); b[0] })
    let (r1, r2) = (t1.await, t2.await)
    println("split: {}", r1 + r2 == 97 + 99)

    // The blocking forms still block, and setNonBlocking makes them fail fast.
    var blocking = TcpStream.connect(liveAddr).await?
    blocking.setNonBlocking(true)?
    println("nonblocking: {:?}", blocking.readBlocking(&mut one).unwrapErr().kind())

    let a = UdpSocket.bind("127.0.0.1:0").await?
    let b = UdpSocket.bind("127.0.0.1:0").await?
    let bAddr = b.localAddress()?
    let pong = task.spawn(async {
        var ub: [uint8; 16] = [0; 16]
        let (n, from) = b.recvFrom(&mut ub).await.unwrap()
        b.sendTo(&ub[..n], from).await.unwrap()
    })
    a.sendTo("ping".asBytes(), bAddr).await?
    var ub: [uint8; 16] = [0; 16]
    let (n, from) = a.recvFrom(&mut ub).await?
    pong.await
    a.connect(bAddr).await?
    println("udp: {n} from b={}", from == bAddr)
    Ok(())
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_net_async_sockets_on_the_reactor");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "echo: hello reactor\nserver saw 13 bytes\nrefused: ConnectionRefused\nraced to the live one: true\ntimeout: true\npeeks: 4 4 true\nsplit: true\nnonblocking: WouldBlock\nudp: 4 from b=true\n");
}

#[test]
fn std_io_reader_and_writer_traits() {
    let src = r#"package main

import { TcpListener, TcpStream } from "net"
import { Reader, Writer, Slice, ErrorKind, Error as IoError } from "io"
import "io"
import "task"

// Generic over the traits, so it takes a slice, a socket or stdin alike.
async func pipe<R: Reader, W: Writer>(r: &mut R, w: &mut W) -> Result<uint64, IoError> {
    let n = io.copy(r, w).await?
    w.close().await?
    Ok(n)
}

async func main() -> Result<(), IoError> {
    // In memory: a byte slice reads, a Vec writes.
    var src: &[uint8] = "hello world".asBytes()
    var out: Vec<uint8> = Vec.new()
    println("copied {}", pipe(&mut src, &mut out).await?)
    println("left in src: {}", src.len())

    var r = "abcdef".asBytes().take(4).chain("XY".asBytes())
    var text = String.new()
    println("read {} {text:?}", r.readText(&mut text).await?)
    var short: &[uint8] = "ab".asBytes()
    var three: [uint8; 3] = [0; 3]
    println("readExact: {:?}", short.readExact(&mut three).await.unwrapErr().kind())
    let invalid: [uint8; 2] = [0xff, 0xfe]
    var bad: &[uint8] = &invalid
    println("readText: {:?}", bad.readText(&mut text).await.unwrapErr().kind())

    var w: Vec<uint8> = Vec.new()
    let parts = [Slice.new("ab".asBytes()), Slice.new("".asBytes()), Slice.new("cd".asBytes())]
    println("vectored {}", w.writeVectored(&parts).await?)
    w.writeText("!").await?
    println("{:?}", w)

    // Over TCP: writeVectored is one writev, and close sends FIN.
    let listener = TcpListener.bind("127.0.0.1:0").await?
    let addr = listener.localAddress()?
    let server = task.spawn(async {
        var (s, _) = listener.accept().await.unwrap()
        var got = String.new()
        s.readText(&mut got).await.unwrap()
        let reply = [Slice.new("got: ".asBytes()), Slice.new(got.asBytes())]
        s.writeVectored(&reply).await.unwrap()
        s.close().await.unwrap()
    })
    var client = TcpStream.connect(addr).await?
    var msg: &[uint8] = "over tcp".asBytes()
    println("sent {}", pipe(&mut msg, &mut client).await?)
    // `&TcpStream` is a Reader too.
    var shared = &client
    var reply = String.new()
    shared.readText(&mut reply).await?
    println("{reply}")
    server.await

    var stdout = io.stdout()
    stdout.writeAll("to stdout\n".asBytes()).await?
    Ok(())
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_io_reader_and_writer_traits");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "copied 11\nleft in src: 0\nread 6 \"abcdXY\"\nreadExact: UnexpectedEof\nreadText: InvalidData\nvectored 4\n[97, 98, 99, 100, 33]\nsent 8\ngot: over tcp\nto stdout\n");
}

#[test]
fn std_io_dyn_reader_and_writer() {
    let src = r#"package main

import { TcpListener, TcpStream } from "net"
import { Reader, Writer, Error as IoError } from "io"
import { fromUtf8 } from "str"
import "io"
import "task"

// Through `dyn`, an async method's future is boxed for the caller.
async func pump(r: &mut dyn Reader, w: &mut dyn Writer) -> Result<uint64, IoError> {
    let n = io.copy(r, w).await?
    w.flush().await?
    Ok(n)
}

async func main() -> Result<(), IoError> {
    var readers: Vec<Box<dyn Reader>> = Vec.new()
    readers.push(Box.new("abc".asBytes()))
    readers.push(Box.new("hello".asBytes().take(2)))
    var out: Vec<uint8> = Vec.new()
    for r in readers.iterMut() {
        println("pumped {}", pump(&mut **r, &mut out).await?)
    }
    println("{}", fromUtf8(out.asSlice()).unwrap())

    // Provided methods run their default bodies behind the vtable.
    var boxed: Box<dyn Reader> = Box.new("0123456789".asBytes())
    var four: [uint8; 4] = [0; 4]
    boxed.readExact(&mut four).await?
    println("{:?}", four)
    var rest = String.new()
    boxed.readText(&mut rest).await?
    println("{rest}")

    // `Box<dyn Reader>` is a Reader, so the adapters take it.
    var limited = Box.new("abcdef".asBytes()).take(3)
    var dynLimited: Box<dyn Reader> = Box.new(limited)
    var chained = dynLimited.chain("!".asBytes())
    var t = String.new()
    chained.readText(&mut t).await?
    println("{t}")

    // `dyn Writer + Send` crosses into a spawned task.
    let listener = TcpListener.bind("127.0.0.1:0").await?
    let addr = listener.localAddress()?
    let client = TcpStream.connect(addr).await?
    var (server, _) = listener.accept().await?
    var w: Box<dyn Writer + Send> = Box.new(client)
    let sender = task.spawn(async {
        w.writeAll("over dyn".asBytes()).await.unwrap()
        w.close().await.unwrap()
    })
    var got = String.new()
    server.readText(&mut got).await?
    sender.await
    println("{got}")
    Ok(())
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_io_dyn_reader_and_writer");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "pumped 3\npumped 2\nabche\n[48, 49, 50, 51]\n456789\nabc!\nover dyn\n");
}

#[test]
fn std_bytes_slices_and_read_buf() {
    let src = r#"package main

import { Bytes, ByteBuffer } from "bytes"
import { Reader, Writer, Error as IoError } from "io"
import { TcpListener, TcpStream } from "net"
import "task"

async func main() -> Result<(), IoError> {
    let msg = Bytes.from("GET /index.html HTTP/1.1\r\n")
    let method = msg.slice(..3)
    let path = msg.slice(4..15)
    println("{method:?} {path:?} {}", msg.len())
    var rest = msg.clone()
    let head = rest.splitTo(4)
    let tail = rest.splitOff(11)
    println("{head:?} {rest:?} {tail:?}")
    println("{}", method == "GET")
    let bin = Bytes.copyFromSlice(&[0u8, 0x7f, 0xff, 0x22, 0x5c])
    println("{bin:?}")

    var buf = ByteBuffer.withCapacity(8)
    buf.extendFromSlice("hello ".asBytes())
    buf.extendFromSlice("world".asBytes())
    buf.push(0x21)
    println("{buf:?} len {} cap>={}", buf.len(), buf.capacity() >= 12)
    let hello = buf.splitTo(5).freeze()
    buf.advance(1)
    println("{hello:?} {buf:?}")
    let frozen = buf.split().freeze()
    println("{frozen:?} left {} spare {}", buf.len(), buf.spareCapacity())
    var back = frozen.intoBuffer()
    back.extendFromSlice("??".asBytes())
    println("{back:?}")

    // `readBuf` from a socket and from a slice; `ByteBuffer` as a Writer.
    let listener = TcpListener.bind("127.0.0.1:0").await?
    let addr = listener.localAddress()?
    let server = task.spawn(async {
        var (s, _) = listener.accept().await.unwrap()
        s.writeAll("line one\nline two\n".asBytes()).await.unwrap()
        s.close().await.unwrap()
    })
    var client = TcpStream.connect(addr).await?
    var inbox = ByteBuffer.new()
    while client.readBuf(&mut inbox).await? > 0 {}
    server.await
    var lines: Vec<Bytes> = Vec.new()
    var frozenIn = inbox.freeze()
    loop {
        var i: uint = 0
        while i < frozenIn.len() && frozenIn[i] != 0x0a { i += 1 }
        if i == frozenIn.len() { break }
        lines.push(frozenIn.splitTo(i))
        frozenIn.advance(1)
    }
    println("{lines:?}")

    var src: &[uint8] = "from a slice".asBytes()
    var small = ByteBuffer.new()
    let n = src.readBuf(&mut small).await?
    println("{n} {small:?}")
    var w = ByteBuffer.new()
    w.writeAll("written".asBytes()).await?
    var b = Bytes.from("readable")
    var out: [uint8; 4] = [0; 4]
    b.readExact(&mut out).await?
    println("{w:?} {b:?} {:?}", out)
    Ok(())
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_bytes_slices_and_read_buf");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "b\"GET\" b\"/index.html\" 26\nb\"GET \" b\"/index.html\" b\" HTTP/1.1\\r\\n\"\ntrue\nb\"\\x00\\x7f\\xff\\\"\\\\\"\nb\"hello world!\" len 12 cap>=true\nb\"hello\" b\"world!\"\nb\"world!\" left 0 spare 52\nb\"world!??\"\n[b\"line one\", b\"line two\"]\n12 b\"from a slice\"\nb\"written\" b\"able\" [114, 101, 97, 100]\n");
}

#[test]
fn std_byte_buffer_sharing_and_growth() {
    let src = r#"package main

import { Bytes, ByteBuffer } from "bytes"
import "task"

func main() {
    // The only handle: the buffer takes the allocation over.
    var v: Vec<uint8> = Vec.withCapacity(100)
    v.extendFromSlice("abc".asBytes())
    var b = Bytes.from(v)
    b.advance(1)
    let owned = b.intoBuffer()
    println("{owned:?} cap {}", owned.capacity())
    // Shared: a copy.
    let x = Bytes.from("static")
    let y = x.clone()
    let copied = x.intoBuffer()
    println("{copied:?} cap {} {y:?}", copied.capacity())

    // Reclaiming the front once it's consumed.
    var buf = ByteBuffer.withCapacity(64)
    buf.extendFromSlice(&[1u8; 40])
    buf.advance(38)
    let before = buf.capacity()
    buf.reserve(50)
    println("cap {before} -> {} len {} {buf:?}", buf.capacity(), buf.len())

    // splitOff hands over spare capacity.
    var whole = ByteBuffer.withCapacity(16)
    whole.extendFromSlice("0123456789".asBytes())
    var tail = whole.splitOff(4)
    tail.extendFromSlice("ab".asBytes())
    println("{whole:?} {} | {tail:?} {}", whole.capacity(), tail.capacity())
    whole.extendFromSlice("XYZ".asBytes())
    println("{whole:?} {tail:?}")

    var e = ByteBuffer.new()
    println("{e:?} {} {:?}", e.isEmpty(), e.split().freeze())
    e.resize(3, 0x41)
    let s = Bytes.new()
    println("{e:?} {s:?} {}", s.slice(..).len())

    // Across threads: clones share and drop concurrently.
    let shared = Bytes.from("shared across tasks")
    var hs = Vec.new()
    var i: uint = 0
    while i < 8 {
        let c = shared.slice(i..)
        hs.push(task.spawn(async { c.len() }))
        i += 1
    }
    var total: uint = 0
    for h in hs { total += task.blockOn(h) }
    println("{total}")
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_byte_buffer_sharing_and_growth");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "b\"bc\" cap 99\nb\"static\" cap 6 b\"static\"\ncap 26 -> 64 len 2 b\"\\x01\\x01\"\nb\"0123\" 4 | b\"456789ab\" 12\nb\"0123XYZ\" b\"456789ab\"\nb\"\" true b\"\"\nb\"AAA\" b\"\" 0\n124\n");
}

#[test]
fn std_bytes_buf_and_buf_mut() {
    let src = r#"package main

import { Bytes, ByteBuffer, Buf, BufMut } from "bytes"

func encodeHeader<B: BufMut>(dst: &mut B, kind: uint8, length: uint16, streamId: uint32) {
    dst.putUint8(kind)
    dst.putUint16Be(length)
    dst.putUint32Be(streamId)
}

func decodeHeader<B: Buf>(src: &mut B) -> (uint8, uint16, uint32) {
    (src.getUint8(), src.getUint16(), src.getUint32())
}

func main() {
    // Inherent methods on ByteBuffer and Bytes (big-endian default, Be, Le, signed, floats).
    var buf = ByteBuffer.new()
    buf.putUint8(0x01)
    buf.putInt8(-7)
    buf.putUint16(0x1234)
    buf.putUint16Le(0x1234)
    buf.putInt16(-300)
    buf.putUint32Be(0x01020304)
    buf.putUint32Le(0x01020304)
    buf.putInt32(-123456)
    buf.putUint64(0x0102030405060708)
    buf.putUint64Le(0x0102030405060708)
    buf.putInt64(-9000000000)
    buf.putFloat32(1.5)
    buf.putFloat32Le(-2.25)
    buf.putFloat64(3.5)
    buf.putFloat64Le(-0.125)
    buf.putBytes(0xAA, 3)
    buf.put("hi".asBytes())

    var b: Bytes = buf.freeze()
    println("u8={} i8={} u16={:x} u16le={:x} i16={}",
        b.getUint8(), b.getInt8(), b.getUint16(), b.getUint16Le(), b.getInt16())
    println("u32={:x} u32le={:x} i32={}",
        b.getUint32Be(), b.getUint32Le(), b.getInt32())
    println("u64={:x} u64le={:x} i64={}",
        b.getUint64(), b.getUint64Le(), b.getInt64())
    println("f32={} {} f64={} {}",
        b.getFloat32(), b.getFloat32Le(), b.getFloat64(), b.getFloat64Le())
    var pad: [uint8; 3] = [0; 3]
    b.copyToSlice(&mut pad)
    let tail = b.copyToBytes(2)
    println("pad={:?} tail={tail:?} rem={}", pad, b.remaining())

    // Generic Buf / BufMut over Vec<uint8>, &[uint8], &mut [uint8], and dyn.
    var vecOut: Vec<uint8> = Vec.new()
    encodeHeader(&mut vecOut, 4, 258, 99)
    var sliceIn: &[uint8] = vecOut.asSlice()
    println("vec header={:?} rem={}", decodeHeader(&mut sliceIn), sliceIn.remaining())

    var raw: [uint8; 7] = [0; 7]
    var cursor: &mut [uint8] = &mut raw
    encodeHeader(&mut cursor, 9, 513, 7)
    println("fixed rem={} bytes={:?}", cursor.remainingMut(), raw)

    var dynBuf = ByteBuffer.new()
    let w: &mut dyn BufMut = &mut dynBuf
    w.putUint16Be(0xCAFE)
    w.putSlice("ok".asBytes())
    let r: &mut dyn Buf = &mut dynBuf
    println("dyn {:x} {:?}", r.getUint16(), r.copyToBytes(2))
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_bytes_buf_and_buf_mut");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "u8=1 i8=-7 u16=1234 u16le=1234 i16=-300\n\
         u32=1020304 u32le=1020304 i32=-123456\n\
         u64=102030405060708 u64le=102030405060708 i64=-9000000000\n\
         f32=1.5 -2.25 f64=3.5 -0.125\n\
         pad=[170, 170, 170] tail=b\"hi\" rem=0\n\
         vec header=(4, 258, 99) rem=0\n\
         fixed rem=0 bytes=[9, 2, 1, 0, 0, 0, 7]\n\
         dyn cafe b\"ok\"\n"
    );
}

#[test]
fn std_io_pipe_duplex_and_copy_bidirectional() {
    let src = r#"package main

import { Reader, Writer, ErrorKind, Error as IoError } from "io"
import { TcpListener, TcpStream } from "net"
import "io"
import "task"

async func main() -> Result<(), IoError> {
    // A small pipe: the writer waits for the reader.
    var (r, w) = io.pipe(4)
    let writer = task.spawn(async {
        w.writeAll("hello through a pipe".asBytes()).await.unwrap()
        w.close().await.unwrap()
    })
    var got = String.new()
    r.readText(&mut got).await?
    writer.await
    println("{got}")

    // Reader dropped: writes fail.
    let (r2, w2) = io.pipe(8)
    drop(r2)
    var w2 = w2
    println("{:?}", w2.write("x".asBytes()).await.unwrapErr().kind())

    // Duplex: each end reads what the other writes.
    var (client, server) = io.duplex(16)
    let srv = task.spawn(async {
        var buf: [uint8; 5] = [0; 5]
        server.readExact(&mut buf).await.unwrap()
        server.writeAll("pong:".asBytes()).await.unwrap()
        server.writeAll(&buf).await.unwrap()
    })
    client.writeAll("ping!".asBytes()).await?
    var reply = String.new()
    client.readText(&mut reply).await?   // ends when the server's end drops
    srv.await
    println("{reply}")

    // copyBidirectional: a proxy between a duplex end and a TCP connection.
    let listener = TcpListener.bind("127.0.0.1:0").await?
    let addr = listener.localAddress()?
    let echo = task.spawn(async {
        var (s, _) = listener.accept().await.unwrap()
        var buf: Vec<uint8> = Vec.new()
        s.readToEnd(&mut buf).await.unwrap()
        buf.reverse()
        s.writeAll(&buf).await.unwrap()
        s.close().await.unwrap()
    })
    let upstream = TcpStream.connect(addr).await?
    var (user, proxySide) = io.duplex(8)
    let proxy = task.spawn(async {
        io.copyBidirectional(&proxySide, &upstream).await.unwrap()
    })
    user.writeAll("abcdefghijklmnopqrstuvwxyz".asBytes()).await?
    user.close().await?
    var back = String.new()
    user.readText(&mut back).await?
    let (up, down) = proxy.await
    echo.await
    println("{back} {up} {down}")
    Ok(())
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_io_pipe_duplex_and_copy_bidirectional");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "hello through a pipe\nBrokenPipe\npong:ping!\nzyxwvutsrqponmlkjihgfedcba 26 26\n");
}

#[test]
fn std_fs_async_file_and_seek() {
    let src = r#"package main

import { File, OpenOptions } from "fs"
import { Reader, Writer, Seek, SeekFrom, BlockingReader, BlockingSeek, Error as IoError } from "io"
import { ByteBuffer } from "bytes"
import { Either, ready } from "future"
import { fromUtf8 } from "str"
import "fs"
import "io"
import "task"

async func main() -> Result<(), IoError> {
    let dir = "/tmp/vertex_std_fs_async_file_test"
    let _ = fs.removeDirAll(dir).await
    fs.createDirAll(dir).await?
    let path = "/tmp/vertex_std_fs_async_file_test/a.txt"

    var f = File.create(path).await?
    f.writeAll("hello, async file\n".asBytes()).await?
    f.writeText("second line\n").await?
    f.flush().await?
    f.syncAll().await?
    println("len {}", f.metadata().await?.len())
    f.close().await?

    var r = File.open(path).await?
    var head: [uint8; 5] = [0; 5]
    r.readExact(&mut head).await?
    println("{:?}", fromUtf8(&head).unwrap())
    println("pos {}", r.streamPosition().await?)
    r.seek(SeekFrom.End(-5)).await?
    var tail = String.new()
    r.readText(&mut tail).await?
    println("tail {tail:?}")
    r.rewind().await?
    var buf = ByteBuffer.new()
    while r.readBuf(&mut buf).await? > 0 {}
    print("{}", fromUtf8(&buf).unwrap())

    // Cancelled reads are safe: their bytes come back from the next read,
    // and writing after a partial drain rewinds over unread bytes.
    var opts = OpenOptions.new()
    var rw = opts.read(true).write(true).open(path).await?
    var cancelBuf: [uint8; 7] = [0; 7]
    let afterCancel = match task.select(rw.read(&mut cancelBuf), ready(())).await {
        Either.Left(res) => {
            let n = res?
            String.from(fromUtf8(&cancelBuf[..n]).unwrap())
        }
        Either.Right(()) => {
            var nextBuf: [uint8; 7] = [0; 7]
            let n = rw.read(&mut nextBuf).await?
            String.from(fromUtf8(&nextBuf[..n]).unwrap())
        }
    }
    println("after drop: {afterCancel:?}")

    // Partial drain of read-ahead, then write at the logical position.
    rw.rewind().await?
    var ten: [uint8; 10] = [0; 10]
    match task.select(rw.read(&mut ten), ready(())).await {
        Either.Left(res) => {
            let _ = res?
            rw.seek(SeekFrom.Start(7)).await?
        }
        Either.Right(()) => {
            var seven: [uint8; 7] = [0; 7]
            rw.readExact(&mut seven).await?
        }
    }
    rw.writeAll("XX".asBytes()).await?
    println("pos {}", rw.streamPosition().await?)
    rw.setLen(12).await?
    drop(rw)
    println("{:?}", fs.readText(path).await?)

    // Dropping a File with an in-flight cancelled read keeps the fd alive
    // until the blocking-pool job finishes; File is also Send.
    var f2 = File.open(path).await?
    var discard: [uint8; 12] = [0; 12]
    let _ = task.select(f2.read(&mut discard), ready(())).await
    drop(f2)

    let pathOwned = String.from(path)
    let copied = task.spawn(async {
        var srcFile = File.open(pathOwned.asStr()).await.unwrap()
        var dstFile = File.create("/tmp/vertex_std_fs_async_file_test/copy.txt").await.unwrap()
        var dynSrc: Box<dyn Reader> = Box.new(srcFile)
        io.copy(&mut dynSrc, &mut dstFile).await.unwrap()
    }).await
    println("copied {copied}")

    // `Seek` works through `dyn Seek` too.
    let seekFile: File = File.open(path).await?
    var seeker: Box<dyn Seek> = Box.new(seekFile)
    println("dyn seek {}", seeker.seek(SeekFrom.End(-2)).await?)

    // Blocking reads and seeks on the same File type.
    var b = File.openBlocking(path)?
    var bb: [uint8; 3] = [0; 3]
    b.readExactBlocking(&mut bb)?
    println("{:?} {}", bb, b.streamPositionBlocking()?)

    // Async free functions.
    println("{} {} {}", fs.exists(path).await, fs.isFile(path).await, fs.isDir(dir).await)
    fs.removeFile("/tmp/vertex_std_fs_async_file_test/copy.txt").await?
    fs.copy(path, "/tmp/vertex_std_fs_async_file_test/b.txt").await?
    fs.rename("/tmp/vertex_std_fs_async_file_test/b.txt", "/tmp/vertex_std_fs_async_file_test/c.txt").await?
    var names: Vec<String> = Vec.new()
    for e in fs.readDir(dir).await? { names.push(String.from(e.fileName())) }
    names.sort()
    println("{:?}", names)
    println("{:?}", File.open("/tmp/vertex_std_fs_async_file_test/missing").await.unwrapErr().kind())
    fs.removeDirAll(dir).await?
    println("gone {}", !fs.exists(dir).await)
    Ok(())
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(&host_tmp(src), "std_fs_async_file_and_seek");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "len 30\n\
         \"hello\"\n\
         pos 5\n\
         tail \"line\\n\"\n\
         hello, async file\n\
         second line\n\
         after drop: \"hello, \"\n\
         pos 9\n\
         \"hello, XXync\"\n\
         copied 12\n\
         dyn seek 10\n\
         [104, 101, 108] 3\n\
         true true true\n\
         [\"a.txt\", \"c.txt\"]\n\
         NotFound\n\
         gone true\n"
    );
}

#[test]
fn std_net_split_listener_incoming_and_connect_timeout() {
    let src = r#"package main

import { TcpListener, TcpStream, Listener } from "net"
import { Reader, Writer, ErrorKind, Error as IoError } from "io"
import { ByteBuffer } from "bytes"
import { AsyncIterator } from "async_iter"
import { pollFn } from "future"
import { Pin } from "pin"
import { Context, Poll } from "task"
import { Duration } from "time"
import { fromUtf8 } from "str"
import "task"

// Generic over `net.Listener`: works for TcpListener, &L, Box<L>, Arc<L>.
async func acceptAndReply<L: Listener>(listener: &L, reply: &string) -> Result<bool, IoError> {
    let _local = format("{}", listener.localAddress()?)
    var (stream, peer) = listener.accept().await?
    let peerText = format("{peer}")
    var buf = ByteBuffer.new()
    let n = stream.readBuf(&mut buf).await?
    stream.writeAll(reply.asBytes()).await?
    stream.writeAll(&buf[..n]).await?
    stream.close().await?
    Ok(!peerText.isEmpty())
}

async func nextViaAsyncIter<I: AsyncIterator + Unpin>(iter: &mut I) -> Option<I.Item> {
    pollFn(func(cx: &mut Context) -> Poll<Option<I.Item>> {
        I.pollNext(Pin.new(&mut *iter), cx)
    }).await
}

async func main() -> Result<(), IoError> {
    // 1. Generic Listener trait through `&TcpListener` and `Arc<TcpListener>`.
    let listener = Arc.new(TcpListener.bind("127.0.0.1:0").await?)
    let addr = listener.localAddress()?
    let l1 = listener.clone()
    let srv1 = task.spawn(async { acceptAndReply(&l1, "echo:").await.unwrap() })

    // 2. Borrowed `split()`: concurrent read and write in the same task,
    // and dropping WriteHalf does not shut down the stream.
    var c1 = TcpStream.connectTimeout(addr, Duration.fromSecs(2)).await?
    {
        var (r, w) = c1.split()
        let (sent, got) = task.join(
            async {
                w.writeAll("hi-split".asBytes()).await.unwrap()
                w.close().await.unwrap()
            },
            async {
                var out = String.new()
                r.readText(&mut out).await.unwrap()
                out
            },
        ).await
        let _ = sent
        println("split: {got} peer={}", srv1.await)
    }

    // Borrowed WriteHalf drop didn't close write on a fresh connection.
    let l2 = listener.clone()
    let srv2 = task.spawn(async {
        var (s, _) = l2.accept().await.unwrap()
        var out = String.new()
        s.readText(&mut out).await.unwrap()
        out
    })
    var c2 = TcpStream.connect(addr).await?
    {
        var (_r, w) = c2.split()
        w.writeAll("part1+".asBytes()).await?
    }
    c2.writeAll("part2".asBytes()).await?
    c2.close().await?
    println("after borrowed drop: {}", srv2.await)

    // 3. Owned `intoSplit()`: halves move to separate tasks, and dropping
    // OwnedWriteHalf shuts down writing so the peer sees EOF.
    let l3 = listener.clone()
    let srv3 = task.spawn(async {
        var (s, _) = l3.accept().await.unwrap()
        var msg = String.new()
        s.readText(&mut msg).await.unwrap()
        s.writeAll("got:".asBytes()).await.unwrap()
        s.writeAll(msg.asBytes()).await.unwrap()
        s.close().await.unwrap()
    })
    let c3 = TcpStream.connect(addr).await?
    var (r3, w3) = c3.intoSplit()
    let writerTask = task.spawn(async {
        w3.writeAll("owned".asBytes()).await.unwrap()
        // drop w3 -> shuts down write half automatically
    })
    let readerTask = task.spawn(async {
        var buf = ByteBuffer.new()
        while r3.readBuf(&mut buf).await.unwrap() > 0 {}
        String.from(fromUtf8(&buf).unwrap())
    })
    writerTask.await
    println("intoSplit: {}", readerTask.await)
    srv3.await

    // 4. `reunite` on matching and mismatched halves.
    let l4 = listener.clone()
    let srv4 = task.spawn(async {
        var (s1, _) = l4.accept().await.unwrap()
        var (s2, _) = l4.accept().await.unwrap()
        var m1 = String.new()
        var m2 = String.new()
        s1.readText(&mut m1).await.unwrap()
        s2.readText(&mut m2).await.unwrap()
        (m1, m2)
    })
    let a = TcpStream.connect(addr).await?
    let b = TcpStream.connect(addr).await?
    let (ra, wa) = a.intoSplit()
    let (rb, wb) = b.intoSplit()
    let err = ra.reunite(wb).unwrapErr()
    println("mismatch: {err}")
    var aBack = err.read.reunite(wa).unwrap()
    var bBack = err.write.reunite(rb).unwrap()
    aBack.writeAll("A".asBytes()).await?
    aBack.close().await?
    bBack.writeAll("B".asBytes()).await?
    bBack.close().await?
    let (m1, m2) = srv4.await
    println("reunited: {m1} {m2}")

    // 5. Async `incoming()` via both `.next().await` and `AsyncIterator`.
    let l5 = TcpListener.bind("127.0.0.1:0").await?
    let addr2 = l5.localAddress()?
    let clients = task.spawn(async {
        for tag in ["one", "two", "three"].iter() {
            var s = TcpStream.connect(addr2).await.unwrap()
            s.writeAll(tag.asBytes()).await.unwrap()
            s.close().await.unwrap()
        }
    })
    var inc = l5.incoming()
    var seen: Vec<String> = Vec.new()
    var i: uint = 0
    while i < 2 {
        var s = inc.next().await.unwrap()?
        var t = String.new()
        s.readText(&mut t).await?
        seen.push(t)
        i += 1
    }
    var s3 = nextViaAsyncIter(&mut inc).await.unwrap()?
    var t3 = String.new()
    s3.readText(&mut t3).await?
    seen.push(t3)
    clients.await
    println("incoming: {:?}", seen)

    // 6. `connectTimeout` edge cases: zero duration and refused.
    println("zero: {:?}", TcpStream.connectTimeout(addr, Duration.zero()).await.unwrapErr().kind())
    let dead = TcpListener.bind("127.0.0.1:0").await?
    let deadAddr = dead.localAddress()?
    drop(dead)
    // Windows retries a refused connect for about two seconds.
    println("refused: {:?}", TcpStream.connectTimeout(deadAddr, Duration.fromSecs(5)).await.unwrapErr().kind())

    // 7. `Arc.tryUnwrap`.
    let x = Arc.new(42 as int32)
    let y = x.clone()
    let x = Arc.tryUnwrap(x).unwrapErr()
    drop(y)
    println("unwrap: {}", Arc.tryUnwrap(x).unwrap())
    Ok(())
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "std_net_split_listener_incoming_and_connect_timeout");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(
        stdout,
        "split: echo:hi-split peer=true\n\
         after borrowed drop: part1+part2\n\
         intoSplit: got:owned\n\
         mismatch: tried to reunite halves that are not from the same socket\n\
         reunited: A B\n\
         incoming: [\"one\", \"two\", \"three\"]\n\
         zero: InvalidInput\n\
         refused: ConnectionRefused\n\
         unwrap: 42\n"
    );
}

#[test]
fn closures_through_fnmut_variant_methods_and_duration_debug() {
    let src = r#"package main

import { Ordering } from "cmp"
import { Duration } from "time"
import { ParseIntError } from "num"

struct Holder {
    fd: int32
}

func callMut<F: FnMut() -> int32>(var f: F) -> int32 { f() }
func each<T, F: for<a> FnMut(&a int32) -> T>(var f: F) -> T {
    let x: int32 = 5
    f(&x)
}

implement Holder {
    func viaSelf(&self) -> int32 { each(func(k: &int32) -> int32 { self.fd + *k }) }
}

func parsed(s: &string) -> Result<int32, ParseIntError> {
    s.parse<int32>()?;
    Ok(1)
}

func main() {
    let x: int32 = 3
    println("fnmut={} self={}", callMut(func() -> int32 { x }), Holder { fd: 3 }.viaSelf())
    println("variant method: {:?}", Ordering.Less.reverse())
    println("try stmt: {:?} {:?}", parsed("12"), parsed("x").isErr())
    let s = String.from("owned")
    let r = &s
    let c: String = r.clone()
    println("clone through ref: {c}")
    println("{:?} {:?} {:?} {:?} {:?}", Duration.fromMillis(1500), Duration.fromMillis(30), Duration.fromMicros(2), Duration.fromNanos(7), Duration.zero())
    println("{:?} [{:>8?}] {:.1?} {:?}", Duration.new(1, 999999999), Duration.fromMillis(5), Duration.fromMillis(1550), Duration.fromSecs(90))
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "closures_through_fnmut_variant_methods_and_duration_debug");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "fnmut=3 self=8\nvariant method: Greater\ntry stmt: Ok(1) true\nclone through ref: owned\n1.5s 30ms 2µs 7ns 0ns\n1.999999999s [     5ms] 1.6s 90s\n");
}

#[test]
fn trait_associated_consts_through_generic_params() {
    let src = r#"package main

trait Sized2 {
    const SIZE: uint
    const NAME: &static string
    func size() -> uint { Self.SIZE * 2 }
}

struct Small
struct Large

implement Sized2 for Small {
    const SIZE: uint = 32
    const NAME: &static string = "small"
}

implement Sized2 for Large {
    const SIZE: uint = 64
    const NAME: &static string = "large"
}

struct Holder<T: Sized2> {
    n: uint
}

implement<T: Sized2> Holder<T> {
    func limit(&self) -> uint { self.n + T.SIZE }
}

func describe<T: Sized2>() -> string { format("{}={}", T.NAME, T.SIZE) }

func main() {
    println("{} {}", describe<Small>(), describe<Large>())
    println("{} {}", Small.size(), Large.size())
    let h: Holder<Large> = Holder { n: 1 }
    println("{}", h.limit())
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "trait_associated_consts_through_generic_params");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "small=32 large=64\n64 128\n65\n");
}

#[test]
fn compiles_and_runs_air64_gpu_kernel_on_metal() {
    let src = r#"package gpu_demo

@intrinsic("gpu_thread_id_x")
func gpu_thread_id_x() -> uint32 { 0 }

@kernel
func saxpy_div(a: *const float32, b: *const float32, out: *mut float32, scale: float32, denom: int32, n: uint32) {
    let i = gpu_thread_id_x()
    if i >= n {
        return
    }
    let idx = i as uint
    let q = (i as int32) / denom
    unsafe {
        let av = a.add(idx).read()
        let bv = b.add(idx).read()
        out.add(idx).write(av * scale + bv + (q as float32))
    }
}
"#;
    let name = "air64_gpu_kernel";
    let dir = std::env::temp_dir().join(format!("vsc_obsidian_gpu_{}_{}", name, std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let src_path = dir.join(format!("{name}.vs"));
    let lib_path = dir.join(format!("{name}.metallib"));
    let ir_path = dir.join(format!("{name}.obs"));
    let air_path = dir.join(format!("{name}.ll"));
    std::fs::write(&src_path, src).unwrap();

    let buf = SharedBuffer::new();
    struct DumpOnDrop(SharedBuffer);
    impl Drop for DumpOnDrop {
        fn drop(&mut self) {
            if std::thread::panicking() {
                eprintln!("=== VSC DIAGNOSTICS ===\n{}", self.0.contents());
            }
        }
    }
    let _dump = DumpOnDrop(buf.clone());
    let psess = ParseSess::with_buffer(buf.clone());
    let mut opts = Options::default();
    opts.crate_name = Some(name.to_string());
    opts.target_triple = Some("air64-apple-macos14".to_string());
    opts.crate_types = vec![vsc_session::config::CrateType::Cdylib];
    opts.cg.opt_level = OptLevel::Default;
    opts.output_types = OutputTypes(BTreeMap::from([
        (OutputType::Exe, None),
        (OutputType::ObsIr, Some(OutFileName::Real(ir_path.clone()))),
        (OutputType::Assembly, Some(OutFileName::Real(air_path.clone()))),
    ]));

    let sess = Session::new(opts, psess).expect("initialize air64 Session");
    let cfg = default_configuration(&sess.target_info, true, false);
    let ecfg = ExpansionConfig {
        crate_name: Some(name),
        cfg: &cfg,
        proc_macros: &[],
    };
    let lib_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(2)
        .unwrap()
        .join("library");
    let core_lib = lib_dir.join("core/src/core.vs");
    let krate = expand_crate_with_externs(
        &sess.psess,
        &src_path,
        &ecfg,
        &[],
        &[("core", &core_lib)],
    )
    .expect("expand gpu crate");
    let outputs = resolve_crate(&sess.psess, &krate);
    let hir = lower_to_hir(&sess.psess, &krate, &outputs);
    assert!(
        sess.dcx().has_errors().is_none(),
        "frontend errors:\n{}",
        buf.contents()
    );
    let defs = IndexVec::from_raw(
        outputs
            .defs
            .iter()
            .map(|d| DefInfo {
                kind: d.kind,
                parent: d.parent,
                name: d.name.unwrap_or(kw::Empty),
                span: d.span,
            })
            .collect(),
    );
    let arena = Arena::default();
    let gcx = OnceCell::new();
    let tcx = TyCtxt::create_with_options(
        &arena,
        &gcx,
        CtxtInputs {
            sess: &sess.psess,
            target: &sess.target_info,
            hir: &hir,
            defs,
            crate_name: outputs.crate_name,
            providers: make_providers(),
        },
        sess.opts.clone(),
    );
    vsc_hir_analysis::check_crate(tcx);
    assert!(tcx.dcx().has_errors().is_none(), "typeck errors:\n{}", buf.contents());
    vsc_borrowck::check_crate(tcx);
    assert!(tcx.dcx().has_errors().is_none(), "borrowck errors:\n{}", buf.contents());

    let backend = ObsidianCodegenBackend::new();
    let ongoing = backend.codegen_crate(tcx);
    let crate_info = CrateInfo::new(tcx);
    let out_files = OutputFilenames {
        out_directory: dir.clone(),
        filestem: name.to_string(),
        single_output_file: Some(OutFileName::Real(lib_path.clone())),
        temps_directory: Some(dir.clone()),
        outputs: sess.opts.output_types.clone(),
        extra: String::new(),
    };
    let compiled = backend.join_codegen(ongoing, &sess, &out_files, &crate_info);
    backend.link(&sess, compiled, crate_info, &out_files);

    let ir = std::fs::read_to_string(&ir_path).expect("obs IR emitted");
    assert!(ir.contains("kernel fn @saxpy_div"), "expected kernel in IR:\n{ir}");
    let air_ll = std::fs::read_to_string(&air_path).expect("AIR .ll emitted");
    assert!(air_ll.contains("!air.kernel"), "expected !air.kernel in AIR:\n{air_ll}");
    let metallib_bytes = std::fs::read(&lib_path).expect("metallib emitted");
    let parsed_lib = obsidian::metallib::read(&metallib_bytes).expect("valid metallib");
    assert_eq!(parsed_lib.functions.len(), 1);
    assert_eq!(parsed_lib.functions[0].name, "saxpy_div");

    // Execute the Vertex-compiled .metallib on the real Metal GPU!
    let swift_src = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap()
        .join("obsidian/crates/codegen/air/tests_data/run_metal.swift");
    if swift_src.exists() && Command::new("swiftc").arg("--version").output().is_ok() {
        let runner = dir.join("run_metal");
        let build = Command::new("swiftc")
            .args([swift_src.to_str().unwrap(), "-o", runner.to_str().unwrap()])
            .output()
            .expect("compile swift metal runner");
        assert!(build.status.success(), "swiftc failed: {}", String::from_utf8_lossy(&build.stderr));

        // 1) Normal run with denom=2: out[i] = a[i]*2 + b[i] + (i / 2) for i < 6
        let run1 = Command::new(&runner)
            .args([
                lib_path.to_str().unwrap(),
                "saxpy_div",
                "8",
                "8",
                "buf:f32:1,2,3,4,5,6,7,8",
                "buf:f32:10,20,30,40,50,60,70,80",
                "zero:f32:8",
                "val:f32:2.0",
                "val:i32:2",
                "val:i32:6",
            ])
            .output()
            .expect("run metal kernel");
        let stderr1 = String::from_utf8_lossy(&run1.stderr);
        if !stderr1.contains("no Metal device") {
            assert!(run1.status.success(), "GPU run failed: {stderr1}\nAIR:\n{air_ll}");
            let out1 = String::from_utf8_lossy(&run1.stdout);
            let line2 = out1.lines().find(|l| l.starts_with("arg2: ")).expect("arg2 output");
            let vals: Vec<f32> = line2
                .strip_prefix("arg2: ")
                .unwrap()
                .split(',')
                .map(|s| s.parse::<f32>().unwrap())
                .collect();
            // i=0..5: [1*2+10+0=12, 2*2+20+0=24, 3*2+30+1=37, 4*2+40+1=49, 5*2+50+2=62, 6*2+60+2=74], i=6,7 untouched (0)
            assert_eq!(vals, vec![12.0, 24.0, 37.0, 49.0, 62.0, 74.0, 0.0, 0.0]);

            // 2) Safe GPU div-by-zero test (denom=0): kernel exits safely (via assert trap -> ret) or produces 0, no GPU fault!
            let run2 = Command::new(&runner)
                .args([
                    lib_path.to_str().unwrap(),
                    "saxpy_div",
                    "4",
                    "4",
                    "buf:f32:1,2,3,4",
                    "buf:f32:10,20,30,40",
                    "zero:f32:4",
                    "val:f32:2.0",
                    "val:i32:0",
                    "val:i32:4",
                ])
                .output()
                .expect("run metal kernel with denom=0");
            assert!(
                run2.status.success(),
                "GPU div-by-zero run failed: {}",
                String::from_utf8_lossy(&run2.stderr)
            );
        }
    }
    let _ = std::fs::remove_dir_all(&dir);
}

/// Assigning through a reference drops the value it replaces, as assigning to
/// a local does. (std's child pipes reset `self.ready = Option.None` on close:
/// without the drop, the reactor kept polling a closed pipe, and with
/// io_uring that kept it open, so the child never saw end of file.)
#[test]
fn assignment_through_a_reference_drops_the_old_value() {
    let src = r#"
package main

struct Noisy {
    id: int32
}

implement Drop for Noisy {
    func drop(&mut self) {
        println("drop {}", self.id)
    }
}

struct Holder {
    ready: Option<Noisy>
}

implement Holder {
    func reset(&mut self) {
        self.ready = Option.None
        println("reset")
    }
}

func replace(slot: &mut Noisy, id: int32) {
    *slot = Noisy { id }
    println("replaced")
}

func main() {
    var h = Holder { ready: Option.Some(Noisy { id: 1 }) }
    h.reset()
    var n = Noisy { id: 2 }
    replace(&mut n, 3)
    println("end")
}
"#;
    let (code, stdout, stderr, _) = compile_and_run_binary(src, "assign_through_ref_drops");
    assert_eq!(code, 0, "stderr:\n{stderr}");
    assert_eq!(stdout, "drop 1\nreset\ndrop 2\nreplaced\nend\ndrop 3\n");
}
