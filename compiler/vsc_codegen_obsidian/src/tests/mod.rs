//! Integration tests verifying `vsc_codegen_obsidian` lowers MIR into `.obs` IR, emits native object files, and links executables.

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
    let exe_path = dir.join(name);
    let ir_path = dir.join(format!("{name}.obs"));
    std::fs::write(&src_path, src).unwrap();

    let buf = SharedBuffer::new();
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
    };
    let lib_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(2)
        .unwrap()
        .join("library");
    let core_lib = lib_dir.join("core/src/lib.vs");
    let alloc_lib = lib_dir.join("alloc/src/lib.vs");
    let std_lib = lib_dir.join("std/src/lib.vs");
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
    let stdout = String::from_utf8_lossy(&run.stdout).into_owned();
    let stderr = String::from_utf8_lossy(&run.stderr).into_owned();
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
    // 1 + 5 + 10 + 300 + 1000, as an exit status.
    assert_eq!(code, 1316 % 256, "stderr: {stderr}");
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
    let src = r#"
package main

unsafe extern "C" {
    func snprintf(buf: *mut uint8, cap: uint, fmt: *const uint8, ...) -> int32
    func puts(s: *const uint8) -> int32
}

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
    let (code, stdout, stderr, _ir) = compile_and_run_binary(src, "variadic_snprintf");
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
        };
        let lib_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(2)
        .unwrap()
        .join("library");
    let core_lib = lib_dir.join("core/src/lib.vs");
    let alloc_lib = lib_dir.join("alloc/src/lib.vs");
    let std_lib = lib_dir.join("std/src/lib.vs");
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




