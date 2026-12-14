//! Serializes `.obs` IR and compiles [`OwnedObsModule`] into native object files (`vsc_codegen_obsidian::back::write`).

use std::fs;
use std::path::Path;

use vsc_codegen_ssa::{CompiledModule, ModuleCodegen};
use vsc_session::Session;
use vsc_session::config::{CrateType, OptLevel, OutFileName, OutputFilenames, OutputType};

use crate::context::OwnedObsModule;

fn map_opt_level(level: OptLevel) -> obsidian::opt::OptLevel {
    match level {
        OptLevel::No => obsidian::opt::OptLevel::None,
        OptLevel::Less => obsidian::opt::OptLevel::Basic,
        OptLevel::Default | OptLevel::Size | OptLevel::SizeMin => obsidian::opt::OptLevel::Default,
        OptLevel::Aggressive => obsidian::opt::OptLevel::Aggressive,
    }
}

/// Emits `.obs` IR/assembly/bitcode/object files for a single [`ModuleCodegen<OwnedObsModule>`].
pub fn codegen_and_write_module(
    sess: &Session,
    outputs: &OutputFilenames,
    mut module: ModuleCodegen<OwnedObsModule>,
    in_memory: Option<&std::sync::Mutex<Vec<obsidian::obj::Artifact>>>,
    multiple_modules: bool,
) -> CompiledModule {
    let needs_link = sess.opts.effective_crate_types().iter().any(|ct| {
        matches!(
            ct,
            CrateType::Executable
                | CrateType::Staticlib
                | CrateType::Dylib
                | CrateType::Cdylib
                | CrateType::Lib
        )
    });

    let emit_ir = outputs.outputs.contains_key(OutputType::ObsIr);
    let emit_bc = outputs.outputs.contains_key(OutputType::Bitcode);
    let emit_asm = outputs.outputs.contains_key(OutputType::Assembly);
    let emit_obj = needs_link || outputs.outputs.contains_key(OutputType::Object);

    let obs_opt_level = map_opt_level(sess.opts.cg.opt_level);
    let is_gpu = module.module_backend.module.target.arch.is_gpu();
    if is_gpu {
        // Always promote stack-allocated local parameter slots into SSA so GPU pointer
        // address spaces stay clean even at -O0.
        let lvl = if obs_opt_level == obsidian::opt::OptLevel::None {
            obsidian::opt::OptLevel::Basic
        } else {
            obs_opt_level
        };
        obsidian::opt::optimize_module(&mut module.module_backend.module, lvl);
    } else if obs_opt_level != obsidian::opt::OptLevel::None {
        let crate_types = sess.opts.effective_crate_types();
        let is_exe_only = crate_types.len() == 1 && crate_types[0] == CrateType::Executable;
        if is_exe_only || sess.opts.cg.lto {
            // Only a module that is the whole program can hide everything but
            // `main` (and on Windows the image's entry point, which calls
            // `main`): with several codegen units, the others call into this one.
            let whole_program = is_exe_only && !multiple_modules && sess.codegen_units() == 1;
            let mut roots = Vec::new();
            if whole_program {
                roots.push("main".to_string());
                if sess.target.binary_format == vsc_target::spec::BinaryFormat::Coff {
                    roots.push(super::link::WINDOWS_ENTRY.to_string());
                }
            }
            let lto_cfg = obsidian::opt::LtoConfig {
                opt_level: obs_opt_level,
                exported_roots: roots,
                internalize: whole_program,
            };
            obsidian::opt::optimize_lto(&mut module.module_backend.module, &lto_cfg);
        } else {
            obsidian::opt::optimize_module(&mut module.module_backend.module, obs_opt_level);
        }
    }

    let obs_mod = &module.module_backend.module;

    if emit_ir {
        let ir_path = outputs.temp_path(OutputType::ObsIr, Some(&module.name));
        write_obs_ir(sess, obs_mod, &ir_path);
        if let Some(Some(OutFileName::Real(explicit))) =
            outputs.outputs.0.get(&OutputType::ObsIr)
            && *explicit != ir_path
        {
            let _ = fs::copy(&ir_path, explicit);
        }
    }

    if emit_bc {
        let bc_path = outputs.temp_path(OutputType::Bitcode, Some(&module.name));
        write_obs_ir(sess, obs_mod, &bc_path);
        if let Some(Some(OutFileName::Real(explicit))) =
            outputs.outputs.0.get(&OutputType::Bitcode)
            && *explicit != bc_path
        {
            let _ = fs::copy(&bc_path, explicit);
        }
    }

    if emit_asm {
        let asm_path = outputs.temp_path(OutputType::Assembly, Some(&module.name));
        if obs_mod.target.arch == obsidian::ir::Arch::Air64 {
            let text = obsidian::codegen_air::emit_text(obs_mod, &Default::default())
                .unwrap_or_else(|e| sess.dcx().fatal(format!("AIR lowering failed: {e}")));
            if let Some(parent) = asm_path.parent() {
                let _ = fs::create_dir_all(parent);
            }
            if let Err(err) = fs::write(&asm_path, text) {
                sess.dcx().fatal(format!("failed to write AIR text `{}`: {err}", asm_path.display()));
            }
        } else if obs_mod.target.arch == obsidian::ir::Arch::NvPtx64 {
            let text = compile_ptx(sess, obs_mod);
            if let Some(parent) = asm_path.parent() {
                let _ = fs::create_dir_all(parent);
            }
            if let Err(err) = fs::write(&asm_path, text) {
                sess.dcx().fatal(format!("failed to write PTX `{}`: {err}", asm_path.display()));
            }
        } else {
            write_obs_ir(sess, obs_mod, &asm_path);
        }
        if let Some(Some(OutFileName::Real(explicit))) =
            outputs.outputs.0.get(&OutputType::Assembly)
            && *explicit != asm_path
        {
            let _ = fs::copy(&asm_path, explicit);
        }
    }

    // Linking in-process: the object stays in memory, unless it's wanted
    // as a file too.
    let keep_file = outputs.outputs.contains_key(OutputType::Object)
        || sess.opts.cg.save_temps
        || sess.opts.unstable_opts.save_temps;
    let emit_obj = if let Some(artifacts) = in_memory
        && emit_obj
        && !keep_file
        && !obs_mod.target.arch.is_gpu()
    {
        artifacts.lock().unwrap().push(obsidian::compile_module_to_artifact(obs_mod));
        false
    } else {
        emit_obj
    };

    if emit_obj {
        let obj_path = outputs.temp_path(OutputType::Object, Some(&module.name));
        write_native_object(sess, obs_mod, &obj_path);
        if let Some(Some(OutFileName::Real(explicit))) =
            outputs.outputs.0.get(&OutputType::Object)
            && *explicit != obj_path
        {
            let _ = fs::copy(&obj_path, explicit);
        }
    }

    module.into_compiled_module(emit_obj, emit_bc, emit_asm, emit_ir, outputs)
}

fn write_obs_ir(sess: &Session, module: &obsidian::ir::Module, path: &Path) {
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let text = format!("{module}");
    if let Err(err) = fs::write(path, text) {
        sess.dcx().fatal(format!(
            "failed to write Obsidian IR `{}`: {err}",
            path.display()
        ));
    }
}

fn write_native_object(sess: &Session, module: &obsidian::ir::Module, path: &Path) {
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let bytes = if module.target.arch == obsidian::ir::Arch::Air64 {
        obsidian::codegen_air::compile_metallib(module, &Default::default())
            .unwrap_or_else(|e| sess.dcx().fatal(format!("AIR metallib compilation failed: {e}")))
    } else if module.target.arch == obsidian::ir::Arch::NvPtx64 {
        compile_ptx(sess, module).into_bytes()
    } else {
        obsidian::compile_module_to_object(module)
    };
    if let Err(err) = fs::write(path, bytes) {
        sess.dcx().fatal(format!(
            "failed to write native object file `{}`: {err}",
            path.display()
        ));
    }
}

/// PTX text for an `nvptx64` module, with IEEE math (no `--use_fast_math`).
fn compile_ptx(sess: &Session, module: &obsidian::ir::Module) -> String {
    obsidian::codegen_nvptx::compile_ptx(module, &Default::default())
        .unwrap_or_else(|e| sess.dcx().fatal(format!("PTX compilation failed: {e}")))
}
