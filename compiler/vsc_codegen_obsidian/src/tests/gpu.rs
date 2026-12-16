//! `kernel func` and `core`'s `gpu` package, built for every GPU target
//! (`proposed_vertex_gpu.md`, phase 0): one source, a `.metallib` and PTX.

use std::cell::OnceCell;
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::process::Command;

use vsc_ast_lowering::lower_to_hir;
use vsc_codegen_ssa::CrateInfo;
use vsc_codegen_ssa::traits::CodegenBackend;
use vsc_errors::SharedBuffer;
use vsc_expand::{ExpansionConfig, expand_crate_with_externs};
use vsc_index::IndexVec;
use vsc_middle::arena::Arena;
use vsc_middle::ty::{CtxtInputs, DefInfo, TyCtxt};
use vsc_resolve::resolve_crate;
use vsc_session::config::{
    OptLevel, Options, OutFileName, OutputFilenames, OutputType, OutputTypes, default_configuration,
};
use vsc_session::{ParseSess, Session};
use vsc_span::kw;

use super::make_providers;
use crate::ObsidianCodegenBackend;

/// What building a package for one GPU target left behind.
struct GpuBuild {
    dir: PathBuf,
    /// The `.metallib` or `.ptx`.
    lib: PathBuf,
    /// The module as obsidian IR.
    ir: String,
    /// AIR as LLVM text, or the PTX.
    asm: String,
}

impl Drop for GpuBuild {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// Builds `src` (one file, with `core`) for `triple`, as `vertex build` does
/// for a device target.
fn build_for_gpu(name: &str, src: &str, triple: &str) -> GpuBuild {
    build(name, src, triple).unwrap_or_else(|errors| panic!("{triple} build failed:\n{errors}"))
}

/// The compiler's errors for `src` built for `triple`; panics if it builds.
fn gpu_errors(name: &str, src: &str, triple: &str) -> String {
    match build(name, src, triple) {
        Ok(_) => panic!("{name} built for {triple}, but errors were expected"),
        Err(errors) => errors,
    }
}

/// The build, or the diagnostics that stopped it.
fn build(name: &str, src: &str, triple: &str) -> Result<GpuBuild, String> {
    let ext = if triple.starts_with("air64") { "metallib" } else { "ptx" };
    let dir = std::env::temp_dir().join(format!("vsc_gpu_{name}_{ext}_{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(&dir).unwrap();
    let src_path = dir.join(format!("{name}.vs"));
    let lib = dir.join(format!("{name}.{ext}"));
    let ir_path = dir.join(format!("{name}.obs"));
    let asm_path = dir.join(format!("{name}.s"));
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
    let psess = ParseSess::with_buffer(buf.clone());
    let mut opts = Options::default();
    opts.crate_name = Some(name.to_string());
    opts.target_triple = Some(triple.to_string());
    opts.crate_types = vec![vsc_session::config::CrateType::Cdylib];
    opts.cg.opt_level = OptLevel::Default;
    opts.output_types = OutputTypes(BTreeMap::from([
        (OutputType::Exe, None),
        (OutputType::ObsIr, Some(OutFileName::Real(ir_path.clone()))),
        (OutputType::Assembly, Some(OutFileName::Real(asm_path.clone()))),
    ]));

    let sess = Session::new(opts, psess).unwrap_or_else(|e| panic!("{triple} session: {e:?}"));
    let cfg = default_configuration(&sess.target_info, true, false);
    let ecfg = ExpansionConfig { crate_name: Some(name), cfg: &cfg, proc_macros: &[] };
    let core_lib = Path::new(env!("CARGO_MANIFEST_DIR")).ancestors().nth(2).unwrap().join("library/core/src/core.vs");
    let krate = expand_crate_with_externs(&sess.psess, &src_path, &ecfg, &[], &[("core", &core_lib)])
        .expect("expand gpu crate");
    let outputs = resolve_crate(&sess.psess, &krate);
    let hir = lower_to_hir(&sess.psess, &krate, &outputs);
    assert!(sess.dcx().has_errors().is_none(), "frontend errors:\n{}", buf.contents());
    let defs = IndexVec::from_raw(
        outputs
            .defs
            .iter()
            .map(|d| DefInfo { kind: d.kind, parent: d.parent, name: d.name.unwrap_or(kw::Empty), span: d.span })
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
    // The device check stops the build (a fatal error) before codegen.
    let ongoing = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| backend.codegen_crate(tcx)));
    let Ok(ongoing) = ongoing else {
        let _ = std::fs::remove_dir_all(&dir);
        return Err(buf.contents());
    };
    let _dump = DumpOnDrop(buf.clone());
    let crate_info = CrateInfo::new(tcx);
    let out_files = OutputFilenames {
        out_directory: dir.clone(),
        filestem: name.to_string(),
        single_output_file: Some(OutFileName::Real(lib.clone())),
        temps_directory: Some(dir.clone()),
        outputs: sess.opts.output_types.clone(),
        extra: String::new(),
    };
    let compiled = backend.join_codegen(ongoing, &sess, &out_files, &crate_info);
    backend.link(&sess, compiled, crate_info, &out_files);
    assert!(sess.dcx().has_errors().is_none(), "codegen errors:\n{}", buf.contents());

    let ir = std::fs::read_to_string(&ir_path).expect("obsidian IR written");
    let asm = std::fs::read_to_string(&asm_path).expect("AIR or PTX text written");
    assert!(lib.exists(), "{} not written", lib.display());
    Ok(GpuBuild { dir, lib, ir, asm })
}

/// Runs `kernel` from a `.metallib` with obsidian's Metal runner. `None` when
/// there's no runner (no obsidian checkout beside this one, or no `swiftc`)
/// or no Metal device.
fn run_on_metal(build: &GpuBuild, kernel: &str, threads: u32, group: u32, args: &[&str]) -> Option<String> {
    let swift = Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(3)
        .unwrap()
        .join("obsidian/crates/codegen/air/tests_data/run_metal.swift");
    if !swift.exists() || Command::new("swiftc").arg("--version").output().is_err() {
        eprintln!("skipping the Metal run: no {} or no swiftc", swift.display());
        return None;
    }
    let runner = build.dir.join("run_metal");
    if !runner.exists() {
        let out = Command::new("swiftc").arg(&swift).arg("-o").arg(&runner).output().expect("run swiftc");
        assert!(out.status.success(), "swiftc failed: {}", String::from_utf8_lossy(&out.stderr));
    }
    let out = Command::new(&runner)
        .arg(&build.lib)
        .arg(kernel)
        .arg(threads.to_string())
        .arg(group.to_string())
        .args(args)
        .output()
        .expect("run the Metal runner");
    let stderr = String::from_utf8_lossy(&out.stderr);
    if stderr.contains("no Metal device") {
        return None;
    }
    assert!(out.status.success(), "{kernel} failed on Metal: {stderr}\nAIR:\n{}", build.asm);
    Some(String::from_utf8_lossy(&out.stdout).into_owned())
}

/// The floats the runner printed for buffer `index` (`argN: 1,2,3`).
fn floats(stdout: &str, index: usize) -> Vec<f32> {
    let prefix = format!("arg{index}: ");
    let line = stdout.lines().find_map(|l| l.strip_prefix(prefix.as_str())).unwrap_or_else(|| panic!("no {prefix} in:\n{stdout}"));
    line.split(',').map(|s| s.parse().unwrap()).collect()
}

const KERNELS: &str = r#"package gpu_demo

import "gpu"
import "gpu/subgroup"

// out[i] = a * x[i] + y[i]
kernel func saxpy(a: float32, x: &[float32], y: &[float32], out: &mut [float32]) {
    let i = gpu.index()
    if i < out.len() {
        out[i] = a * x[i] + y[i]
    }
}

// sums[s] = the sum of x over subgroup s. Launched with exactly x.len()
// threads, so every lane reaches subgroup.sum.
kernel func subgroupSums(x: &[float32], sums: &mut [float32]) {
    let i = gpu.index()
    let s = subgroup.sum(x[i])
    if subgroup.isFirst() {
        sums[i / gpu.subgroupSize()] = s
    }
}

// Each lane's exclusive prefix sum of its lane number, and the lane it reads
// from with a butterfly shuffle.
kernel func lanes(prefix: &mut [uint32], swapped: &mut [uint32]) {
    let i = gpu.index()
    let lane = gpu.laneId() as uint32
    let p = subgroup.exclusiveSum(lane)
    let w = subgroup.shuffleXor(lane, 1)
    if i < prefix.len() {
        prefix[i] = p
        swapped[i] = w
    }
}

// Backend-specific code beside a portable path: each build keeps its own.
@cfg(gpu = "metal")
func maker() -> uint32 { 1 }
@cfg(gpu = "cuda")
func maker() -> uint32 { 2 }

kernel func which(out: &mut [uint32]) {
    if gpu.index() < out.len() {
        out[gpu.index()] = maker()
    }
}
"#;

/// One `kernel func` source, using only `import "gpu"`, builds for Metal and
/// for NVIDIA. The Metal build also runs.
#[test]
fn kernel_func_builds_for_metal_and_nvidia() {
    // Metal.
    let air = build_for_gpu("kernels", KERNELS, "air64-apple-macos14");
    for k in ["saxpy", "subgroupSums", "lanes", "which"] {
        assert!(air.ir.contains(&format!("kernel fn @{k}")), "no kernel {k} in IR:\n{}", air.ir);
    }
    let lib = obsidian::metallib::read(&std::fs::read(&air.lib).unwrap()).expect("valid metallib");
    let mut names: Vec<_> = lib.functions.iter().map(|f| f.name.as_str()).collect();
    names.sort();
    assert_eq!(names, ["lanes", "saxpy", "subgroupSums", "which"]);

    // A slice is a buffer and its length (`val:i64`).
    if let Some(out) = run_on_metal(
        &air,
        "saxpy",
        8,
        8,
        &[
            "val:f32:2.0",
            "buf:f32:1,2,3,4,5,6,7,8",
            "val:i64:8",
            "buf:f32:10,20,30,40,50,60,70,80",
            "val:i64:8",
            "zero:f32:6",
            "val:i64:6",
        ],
    ) {
        // Threads 6 and 7 are past out.len().
        assert_eq!(floats(&out, 5), [12.0, 24.0, 36.0, 48.0, 60.0, 72.0]);
    }
    let xs: Vec<String> = (1..=64).map(|v| v.to_string()).collect();
    let xs = format!("buf:f32:{}", xs.join(","));
    if let Some(out) = run_on_metal(&air, "subgroupSums", 64, 64, &[&xs, "val:i64:64", "zero:f32:2", "val:i64:2"]) {
        // Apple GPUs have 32 lanes: 1+…+32 and 33+…+64.
        assert_eq!(floats(&out, 2), [528.0, 1552.0]);
    }
    if let Some(out) = run_on_metal(&air, "lanes", 32, 32, &["zero:i32:32", "val:i64:32", "zero:i32:32", "val:i64:32"]) {
        let prefix: Vec<f32> = (0..32u32).map(|i| (i * i.saturating_sub(1) / 2) as f32).collect();
        let swapped: Vec<f32> = (0..32u32).map(|i| (i ^ 1) as f32).collect();
        assert_eq!(floats(&out, 0), prefix);
        assert_eq!(floats(&out, 2), swapped);
    }
    if let Some(out) = run_on_metal(&air, "which", 1, 1, &["zero:i32:1", "val:i64:1"]) {
        assert_eq!(floats(&out, 0), [1.0], "@cfg(gpu = \"apple\") should be the one built for Metal");
    }

    // NVIDIA: the same source as PTX.
    let ptx = build_for_gpu("kernels", KERNELS, "nvptx64-nvidia-cuda");
    let text = std::fs::read_to_string(&ptx.lib).unwrap();
    assert_eq!(text, ptx.asm, "the .ptx file and --emit=asm should be the same PTX");
    assert!(text.contains(".target sm_75"), "default target should be sm_75:\n{text}");
    for k in ["saxpy", "subgroupSums", "lanes", "which"] {
        assert!(text.contains(&format!(".visible .entry {k}(")), "no entry {k}:\n{text}");
    }
    assert!(text.contains("shfl.sync"), "subgroup operations should be warp shuffles:\n{text}");
    let sm80 = build_for_gpu("kernels80", KERNELS, "nvptx64-nvidia-cuda-sm80");
    assert!(sm80.asm.contains(".target sm_80"), "{}", sm80.asm);
}

/// The integers in the runner's `argN:` line.
fn ints(stdout: &str, index: usize) -> Vec<i64> {
    let prefix = format!("arg{index}: ");
    let line = stdout.lines().find_map(|l| l.strip_prefix(prefix.as_str())).unwrap_or_else(|| panic!("no {prefix} in:\n{stdout}"));
    line.split(',').map(|s| s.parse().unwrap()).collect()
}

const HALVES: &str = r#"package halfdemo

import "gpu"
import "gpu/subgroup"

// h[i] = x[i] * 1.5 + 0.25 in float16; per-subgroup sums of x in float16,
// and of x % 4 in bfloat16. Launched with exactly x.len() threads.
kernel func halves(x: &[float32], h: &mut [float32], sums: &mut [float32], bsums: &mut [float32]) {
    let i = gpu.index()
    let a = x[i] as float16
    h[i] = (a * 1.5f16 + 0.25f16) as float32
    let s = subgroup.sum(a)
    let b = subgroup.sum(((i as uint32) % 4) as bfloat16)
    if subgroup.isFirst() {
        sums[i / gpu.subgroupSize()] = s as float32
        bsums[i / gpu.subgroupSize()] = b as float32
    }
}

// ints[i] = x[i] * -2.5 as int32, from float32 and from float16.
kernel func toInts(x: &[float32], ints: &mut [int32], fromHalf: &mut [int32]) {
    let i = gpu.index()
    if i < x.len() {
        ints[i] = (x[i] * -2.5) as int32
        fromHalf[i] = ((x[i] as float16) * -2.5f16) as int32
    }
}
"#;

/// `float16` and `bfloat16` math, subgroup sums of both, and float → int
/// casts, which saturate as Rust's `as` does and don't go through `float64`
/// (Metal has none).
#[test]
fn half_floats_and_casts_run_on_the_gpu() {
    let air = build_for_gpu("halfdemo", HALVES, "air64-apple-macos14");
    let xs: Vec<String> = (0..64).map(|v| v.to_string()).collect();
    let xs = format!("buf:f32:{}", xs.join(","));
    if let Some(out) = run_on_metal(
        &air,
        "halves",
        64,
        64,
        &[&xs, "val:i64:64", "zero:f32:64", "val:i64:64", "zero:f32:2", "val:i64:2", "zero:f32:2", "val:i64:2"],
    ) {
        let h: Vec<f32> = (0..64).map(|i| i as f32 * 1.5 + 0.25).collect();
        assert_eq!(floats(&out, 2), h);
        // 32 lanes: 0+…+31 and 32+…+63, then 8 × (0+1+2+3) each.
        assert_eq!(floats(&out, 4), [496.0, 1520.0]);
        assert_eq!(floats(&out, 6), [48.0, 48.0]);
    }
    let ys = "buf:f32:1.9,-1.9,1e10,-1e10,3e38,-0.4,1000.7,-70000";
    if let Some(out) =
        run_on_metal(&air, "toInts", 8, 8, &[ys, "val:i64:8", "zero:i32:8", "val:i64:8", "zero:i32:8", "val:i64:8"])
    {
        let (min, max) = (i32::MIN as i64, i32::MAX as i64);
        assert_eq!(ints(&out, 2), [-4, 4, min, max, min, 1, -2501, 175000]);
        // Through float16: 1000.7 is 1000.5, × -2.5 rounds to -2502; past
        // 65504 is infinity, which saturates.
        assert_eq!(ints(&out, 4), [-4, 4, min, max, min, 1, -2502, max]);
    }
    // (As a word: a symbol's hash can hold the letters.)
    let uses_f64 = air.ir.split(|c: char| !c.is_ascii_alphanumeric() && c != '_').any(|w| w == "f64");
    assert!(!uses_f64, "nothing here should use f64 on Metal:\n{}", air.ir);

    let ptx = build_for_gpu("halfdemo", HALVES, "nvptx64-nvidia-cuda");
    assert!(ptx.asm.contains(".f16"), "float16 should be native in PTX:\n{}", ptx.asm);
    assert!(!ptx.asm.contains(".f64"), "the casts shouldn't need f64:\n{}", ptx.asm);
    // sm_75 has no bfloat16 conversions (they're integer code there); sm_80 does.
    let sm80 = build_for_gpu("halfdemo", HALVES, "nvptx64-nvidia-cuda-sm80");
    assert!(sm80.asm.contains("cvt.rn.bf16.f32"), "sm_80 should convert to bfloat16 natively:\n{}", sm80.asm);
}

const SIMDS: &str = r#"package vecdemo

import "gpu"

// v[i] = v[i] * s + (1, 2, 3, 4); sums[i] = the lanes' sum.
kernel func axpy4(v: &mut [float32x4], s: float32, sums: &mut [float32]) {
    let i = gpu.index()
    if i < v.len() {
        let r = v[i] * float32x4.splat(s) + float32x4.fromArray([1.0, 2.0, 3.0, 4.0])
        v[i] = r
        sums[i] = r.reduceSum()
    }
}

// Half lanes, integer lanes, and a 3-lane vector (16 bytes apart in memory).
kernel func mixed(h: &mut [float16x8], u: &mut [uint32x4], t: &mut [float32x3], m: &mut [float32]) {
    let i = gpu.index()
    if i < h.len() {
        h[i] = h[i] * float16x8.splat(2.0f16) - float16x8.splat(0.5f16)
        u[i] = (u[i] ^ uint32x4.splat(1)).max(uint32x4.splat(3))
        t[i] = -t[i] * t[i]
        m[i] = t[i].reduceMin()
    }
}
"#;

/// `core/simd` vectors in kernels: the operators, reductions and layout
/// (`float32x3` is 16 bytes) on Metal, and `float32x4` arithmetic as vector
/// operations in PTX.
#[test]
fn simd_vectors_run_on_the_gpu() {
    let air = build_for_gpu("vecdemo", SIMDS, "air64-apple-macos14");
    if let Some(out) =
        run_on_metal(&air, "axpy4", 2, 2, &["buf:f32:1,1,1,1,10,20,30,40", "val:i64:2", "val:f32:2.0", "zero:f32:2", "val:i64:2"])
    {
        assert_eq!(floats(&out, 0), [3.0, 4.0, 5.0, 6.0, 21.0, 42.0, 63.0, 84.0]);
        assert_eq!(floats(&out, 3), [18.0, 210.0]);
    }
    let args = [
        "buf:f16:1,2,3,4,5,6,7,8,0.25,0.5,1,2,4,8,16,32",
        "val:i64:2",
        "buf:i32:0,1,2,3,4,5,6,7",
        "val:i64:2",
        "buf:f32:1,2,3,0,-4,5,0.5,0",
        "val:i64:2",
        "zero:f32:2",
        "val:i64:2",
    ];
    if let Some(out) = run_on_metal(&air, "mixed", 2, 2, &args) {
        let h = [1.5, 3.5, 5.5, 7.5, 9.5, 11.5, 13.5, 15.5, 0.0, 0.5, 1.5, 3.5, 7.5, 15.5, 31.5, 63.5];
        assert_eq!(floats(&out, 0), h);
        assert_eq!(ints(&out, 2), [3, 3, 3, 3, 5, 4, 7, 6]);
        let t = floats(&out, 4);
        assert_eq!([&t[0..3], &t[4..7]].concat(), [-1.0, -4.0, -9.0, -16.0, -25.0, -0.25]);
        assert_eq!(floats(&out, 6), [-9.0, -25.0]);
    }
    let ptx = build_for_gpu("vecdemo", SIMDS, "nvptx64-nvidia-cuda");
    assert!(ptx.ir.contains("v128.mul") && ptx.ir.contains("v128.add"), "float32x4 should use v128 operations:\n{}", ptx.ir);
    assert!(ptx.asm.contains("ld.global.v4.b32"), "a float32x4 should load as one vector:\n{}", ptx.asm);
}

/// `kernel` is a keyword only right before `func`.
#[test]
fn kernel_is_a_keyword_only_before_func() {
    let src = r#"package names

import "gpu"

func kernel(kernel: uint32) -> uint32 { kernel + 1 }

kernel func k(out: &mut [uint32]) {
    let i = gpu.index()
    if i < out.len() {
        out[i] = kernel(i as uint32)
    }
}
"#;
    let build = build_for_gpu("names", src, "nvptx64-nvidia-cuda");
    assert!(build.asm.contains(".visible .entry k("), "{}", build.asm);
}

/// What a kernel reaches must run on its GPU (`proposed_vertex_gpu.md` §4.2),
/// and the error says how the kernel got there.
#[test]
fn device_check_names_the_path_from_the_kernel() {
    // float64 on Metal, two calls down.
    let src = r#"package f64demo

import "gpu"

func half(x: float64) -> float64 { x / 2.0 }

func scaled(v: float32) -> float32 { half(v as float64) as float32 }

kernel func k(out: &mut [float32]) {
    let i = gpu.index()
    if i < out.len() {
        out[i] = scaled(out[i])
    }
}
"#;
    let errors = gpu_errors("f64demo", src, "air64-apple-macos14");
    assert!(errors.contains("`half`, reached from kernel `k`, uses `float64`, which Metal (air64) doesn't have"), "{errors}");
    assert!(errors.contains("the path: `k` → `scaled` → `half`"), "{errors}");
    // NVIDIA has float64.
    let ptx = build_for_gpu("f64demo", src, "nvptx64-nvidia-cuda");
    assert!(ptx.asm.contains(".f64"), "{}", ptx.asm);

    // Recursion on Metal.
    let src = r#"package recdemo

import "gpu"

func fact(n: uint32) -> uint32 {
    if n == 0 { 1 } else { n * fact(n - 1) }
}

kernel func k(out: &mut [uint32]) {
    let i = gpu.index()
    if i < out.len() {
        out[i] = fact(i as uint32)
    }
}
"#;
    let errors = gpu_errors("recdemo", src, "air64-apple-macos14");
    assert!(errors.contains("`fact`, reached from kernel `k`, calls `fact` again while it's running (recursion)"), "{errors}");
    assert!(errors.contains("help: write it as a loop"), "{errors}");
    build_for_gpu("recdemo", src, "nvptx64-nvidia-cuda");

    // A `dyn` method on Metal.
    let src = r#"package dyndemo

import "gpu"

trait Op {
    func run(&self, x: uint32) -> uint32
}

struct Twice {}

implement Op for Twice {
    func run(&self, x: uint32) -> uint32 { x * 2 }
}

func apply(op: &dyn Op, x: uint32) -> uint32 { op.run(x) }

kernel func k(out: &mut [uint32]) {
    let i = gpu.index()
    if i < out.len() {
        out[i] = apply(&Twice {}, i as uint32)
    }
}
"#;
    let errors = gpu_errors("dyndemo", src, "air64-apple-macos14");
    assert!(errors.contains("`apply`, reached from kernel `k`, calls a `dyn` method, an indirect call"), "{errors}");

    // A C function, on every GPU.
    let src = r#"package cdemo

import "gpu"

unsafe extern "C" {
    func abs(x: int32) -> int32
}

kernel func k(out: &mut [int32]) {
    let i = gpu.index()
    if i < out.len() {
        out[i] = unsafe { abs(out[i]) }
    }
}
"#;
    for triple in ["air64-apple-macos14", "nvptx64-nvidia-cuda"] {
        let errors = gpu_errors("cdemo", src, triple);
        assert!(errors.contains("`abs`, reached from kernel `k`, calls the C function `abs`, which can't run on a GPU"), "{triple}: {errors}");
    }
}

/// std's float methods call the C math library; built for a GPU, those
/// calls become the GPU's own math (`gpu_libm`): no calls left in the PTX,
/// and Metal's `air.*` functions in the AIR.
#[test]
fn libm_calls_become_gpu_math() {
    const SRC: &str = r#"package libm_demo

import "gpu"

unsafe extern "C" {
    @linkName("expf") func expF32(x: float32) -> float32
    @linkName("tanhf") func tanhF32(x: float32) -> float32
    @linkName("powf") func powfF32(x: float32, y: float32) -> float32
    @linkName("hypotf") func hypotF32(x: float32, y: float32) -> float32
    @linkName("tanh") func tanhF64(x: float64) -> float64
    @linkName("log1p") func ln1pF64(x: float64) -> float64
}

kernel func math(xs: &mut [float32], ds: &mut [float64]) {
    let i = gpu.index()
    if i < xs.len() {
        let x = xs[i]
        xs[i] = unsafe { expF32(x) + tanhF32(x) + powfF32(x, 1.5) + hypotF32(x, 2.0) }
    }
    if i < ds.len() {
        ds[i] = unsafe { tanhF64(ds[i]) + ln1pF64(ds[i]) }
    }
}
"#;
    let ptx = build_for_gpu("libm", SRC, "nvptx64-nvidia-cuda");
    // Obsidian's precise math is functions of its own (`__obs_math_*`),
    // in the PTX: nothing else is called.
    let other_calls = ptx.asm.lines().filter(|l| l.trim_start().starts_with("call") && !l.contains("__obs_math_")).count();
    assert_eq!(other_calls, 0, "the math should be in the PTX:\n{}", ptx.asm);
    assert!(!ptx.asm.contains("expf") && !ptx.asm.contains("tanh"), "{}", ptx.asm);

    // Apple GPUs have no `float64`.
    let src32 = SRC
        .replace(", ds: &mut [float64]", "")
        .replace("    if i < ds.len() {\n        ds[i] = unsafe { tanhF64(ds[i]) + ln1pF64(ds[i]) }\n    }\n", "");
    let air = build_for_gpu("libm32", &src32, "air64-apple-macos14");
    for f in ["air.exp.f32", "air.pow.f32", "air.log.f32"] {
        assert!(air.asm.contains(f), "no {f} in the AIR:\n{}", air.asm);
    }
    assert!(!air.asm.contains("@expf") && !air.asm.contains("@tanhf"), "{}", air.asm);
}
