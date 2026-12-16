use crate::ParseSess;
use crate::config::{
    CrateType, OptLevel, Options, OutFileName, OutputType, TargetInfo, default_configuration_with_panic,
};
use crate::session::Session;
use vsc_span::Symbol;
use vsc_target::spec::PanicStrategy;

#[test]
fn target_info_converts_to_target() {
    let info = TargetInfo::from_triple("aarch64-apple-darwin").unwrap();
    let target = info.to_target().unwrap();
    assert_eq!(target.target_triple, "arm64-apple-macosx");
    assert_eq!(target.pointer_width, 64);
}

#[test]
fn panic_cfg_tracks_strategy() {
    let info = TargetInfo::from_triple("x86_64-unknown-linux-gnu").unwrap();
    let cfg = default_configuration_with_panic(&info, false, false, PanicStrategy::Abort);
    assert!(cfg.contains(Symbol::intern("panic"), Some(Symbol::intern("abort"))));
}

#[test]
fn session_builds_output_filenames() {
    let mut opts = Options::default();
    opts.crate_types.push(CrateType::Executable);
    opts.cg.opt_level = OptLevel::parse("2").unwrap();
    opts.out_file = Some(OutFileName::Real("target/out/hello".into()));
    let sess = Session::new(opts, ParseSess::with_stderr(vsc_errors::ColorConfig::Auto)).unwrap();
    let out = sess.output_filenames("hello", None);
    assert_eq!(out.exe_path(&sess.target), std::path::Path::new("target/out/hello"));
    assert_eq!(
        out.path(OutputType::Object),
        OutFileName::Real("target/out/hello".into())
    );
}

#[test]
fn gpu_target_masks() {
    use crate::gpu_target::{self, CPU, CUDA, HIP_GFX9_4, HIP_GFX11, METAL};
    let linux = gpu_target::host_targets("linux");
    assert_eq!(gpu_target::mask_of(linux), 0b111101);
    assert_eq!(gpu_target::mask_of(gpu_target::host_targets("macos")), 0b11);
    // `@cfg(gpu = "hip")`: the three AMD families.
    let hip = gpu_target::mask_of(&linux.iter().copied().filter(|t| t.gpu == "hip").collect::<Vec<_>>());
    assert!(gpu_target::is_live(hip, Some(HIP_GFX11)) && gpu_target::is_live(hip, Some(HIP_GFX9_4)));
    assert!(!gpu_target::is_live(hip, Some(CUDA)) && !gpu_target::is_live(hip, Some(CPU)));
    // Host code takes the GPU's side: any target but the CPU fallback.
    assert!(gpu_target::is_live(hip, None));
    assert!(!gpu_target::is_live(1 << CPU.id, None));
    assert!(gpu_target::is_live(1 << METAL.id, None));
    // The AMD blob's family numbers are the order of `HIP_FAMILIES`.
    let arches: Vec<_> = gpu_target::HIP_FAMILIES.iter().map(|(t, _)| t.arch.unwrap()).collect();
    assert_eq!(arches, ["gfx11", "gfx12", "gfx9-4"]);
}
