//! The GPU targets a host program's kernels are built for
//! (`proposed_vertex_gpu.md` §6.1, `proposed_vertex_amd.md` §4.2).
//!
//! A program built for a CPU carries its kernels once for each GPU its OS
//! can have, and once for the CPU fallback. A `@cfg(gpu = …)` statement in
//! one of them stays in the source as a test, `gpuTargetIn(mask)`, with a
//! bit for each target it's kept for; each module folds it to a constant.

/// One target: its number (a bit of a mask), and the values of the `gpu`
/// and `gpuArch` cfgs code built for it sees.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct GpuTarget {
    pub id: u32,
    pub gpu: &'static str,
    pub arch: Option<&'static str>,
}

pub const CPU: GpuTarget = GpuTarget { id: 0, gpu: "cpu", arch: None };
pub const METAL: GpuTarget = GpuTarget { id: 1, gpu: "metal", arch: Some("apple7") };
pub const CUDA: GpuTarget = GpuTarget { id: 2, gpu: "cuda", arch: Some("sm_75") };
/// AMD RDNA3 (`gfx11-generic`).
pub const HIP_GFX11: GpuTarget = GpuTarget { id: 3, gpu: "hip", arch: Some("gfx11") };
/// AMD RDNA4 (`gfx12-generic`).
pub const HIP_GFX12: GpuTarget = GpuTarget { id: 4, gpu: "hip", arch: Some("gfx12") };
/// AMD CDNA3, MI300 (`gfx9-4-generic`), 64 lanes per subgroup.
pub const HIP_GFX9_4: GpuTarget = GpuTarget { id: 5, gpu: "hip", arch: Some("gfx9-4") };

/// The AMD families, in the order of the HIP blob and of a kernel's mask of
/// families (bit 0: the first), with Obsidian's target for each.
pub const HIP_FAMILIES: [(GpuTarget, &str); 3] = [
    (HIP_GFX11, "amdgpu-gfx11-generic"),
    (HIP_GFX12, "amdgpu-gfx12-generic"),
    (HIP_GFX9_4, "amdgpu-gfx9-4-generic"),
];

/// The targets a program built for `os` carries kernels for: its GPUs, then
/// the CPU fallback.
pub fn host_targets(os: &str) -> &'static [GpuTarget] {
    match os {
        "macos" | "ios" => &[METAL, CPU],
        "linux" => &[CUDA, HIP_GFX11, HIP_GFX12, HIP_GFX9_4, CPU],
        _ => &[CPU],
    }
}

/// The bits of `targets`.
pub fn mask_of(targets: &[GpuTarget]) -> u64 {
    targets.iter().fold(0, |m, t| m | 1 << t.id)
}

/// Whether code under `gpuTargetIn(mask)` runs on `target`. Host code
/// (`None`) is not built for any one target and takes the GPU's side, as it
/// always has: any target but the CPU fallback.
pub fn is_live(mask: u64, target: Option<GpuTarget>) -> bool {
    match target {
        Some(t) => mask >> t.id & 1 != 0,
        None => mask & !(1 << CPU.id) != 0,
    }
}
