//! Pure Obsidian native codegen backend (`vsc_codegen_obsidian`).
//!
//! Lowers monomorphized Vertex MIR (`CodegenUnit`s) directly into `obsidian::ir::Module`
//! (`.obs` Bedrock SSA IR) and emits native relocatable object files (ELF `.o`, Mach-O `.o`,
//! COFF `.obj`) across `{Linux, macOS, Windows} x {x86_64, arm64}` with zero external dependencies.

pub mod abi;
pub mod back;
pub mod base;
pub mod builder;
pub mod callee;
pub mod common;
pub mod consts;
pub mod context;
pub mod cpu_kernel;
pub mod declare;
pub mod device;
pub mod gpu_libm;
pub mod intrinsic;
pub mod simd;
pub mod mono_item;
pub mod type_;
pub mod type_of;
pub mod value;

#[cfg(test)]
mod tests;

use std::any::Any;

use vsc_codegen_ssa::traits::CodegenBackend;
use vsc_codegen_ssa::{CompiledModules, CrateInfo, ModuleCodegen};
use vsc_middle::ty::TyCtxt;
use vsc_session::Session;
use vsc_session::config::OutputFilenames;

use crate::context::OwnedObsModule;

/// Pure Obsidian codegen backend implementing [`CodegenBackend`].
#[derive(Default)]
pub struct ObsidianCodegenBackend {
    /// When linking in-process: the compiled modules, which then aren't
    /// written to object files.
    artifacts: std::sync::Mutex<Vec<obsidian::obj::Artifact>>,
}

impl ObsidianCodegenBackend {
    pub fn new() -> Self {
        Self::default()
    }
}

/// Active per-crate codegen state returned from [`ObsidianCodegenBackend::codegen_crate`].
pub struct OngoingCodegen {
    pub modules: Vec<ModuleCodegen<OwnedObsModule>>,
}

use vsc_session::time_pass;

impl CodegenBackend for ObsidianCodegenBackend {
    fn name(&self) -> &'static str {
        "obsidian"
    }

    fn codegen_crate<'tcx>(&self, tcx: TyCtxt<'tcx>) -> Box<dyn Any> {
        let time = tcx.options.unstable_opts.time_passes;
        let cgus = time_pass(time, "monomorphize and partition", || tcx.collect_and_partition_mono_items(()));
        // The kernels, for the GPUs the host can reach, before the host
        // module that embeds them.
        time_pass(time, "build device modules", || device::build(tcx, cgus));
        let mut modules: Vec<ModuleCodegen<OwnedObsModule>> = time_pass(time, "lower MIR to Obsidian IR", || {
            cgus.iter().map(|cgu| base::compile_codegen_unit(tcx, cgu)).collect()
        });
        if let Some(cpu_mod) = device::take_cpu_module() {
            modules.push(cpu_mod);
        }

        Box::new(OngoingCodegen { modules })
    }

    fn link(
        &self,
        sess: &Session,
        compiled_modules: CompiledModules,
        crate_info: CrateInfo,
        outputs: &OutputFilenames,
    ) {
        if back::link::wanted(sess, &crate_info) {
            let artifacts = std::mem::take(&mut *self.artifacts.lock().unwrap());
            back::link::link(sess, compiled_modules, artifacts, crate_info, outputs);
        } else {
            back::link::note_fallback(sess, &crate_info);
            vsc_codegen_ssa::back::link::link_binary(sess, compiled_modules, crate_info, outputs);
        }
    }

    fn join_codegen(
        &self,
        ongoing_codegen: Box<dyn Any>,
        sess: &Session,
        outputs: &OutputFilenames,
        crate_info: &CrateInfo,
    ) -> CompiledModules {
        let in_memory = back::link::wanted(sess, crate_info).then_some(&self.artifacts);
        let ongoing = ongoing_codegen
            .downcast::<OngoingCodegen>()
            .expect("expected OngoingCodegen from ObsidianCodegenBackend::codegen_crate");

        let multiple_modules = ongoing.modules.len() > 1;
        let mut compiled_modules = Vec::with_capacity(ongoing.modules.len());
        sess.time("Obsidian: optimize, select instructions, write objects", || {
            for module in ongoing.modules {
                let compiled = back::write::codegen_and_write_module(sess, outputs, module, in_memory, multiple_modules);
                compiled_modules.push(compiled);
            }
        });

        CompiledModules {
            modules: compiled_modules,
            allocator_module: None,
        }
    }
}
