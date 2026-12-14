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
    let _dump = DumpOnDrop(buf.clone());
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
    let ecfg = ExpansionConfig { crate_name: Some(name), cfg: &cfg };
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
    let ongoing = backend.codegen_crate(tcx);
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
    GpuBuild { dir, lib, ir, asm }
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

// Vendor code beside a portable path: each build keeps its own.
@cfg(gpu = "apple")
func maker() -> uint32 { 1 }
@cfg(gpu = "nvidia")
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
