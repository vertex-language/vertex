//! Device modules built beside a host program (`proposed_vertex_gpu.md` §6.1).
//!
//! A program built for a CPU may contain `kernel func`s. The host module
//! leaves them out (`collect_crate_mono_items`); here the same MIR is
//! lowered a second time, from the kernels, into a module for each GPU the
//! host can reach, and the result is embedded in the executable as
//! read-only data, where std's `gpu` runtime finds it
//! (`gpu_kernel_module_metal`).
//!
//! The device module uses the host's types and layouts. The GPU targets
//! share them for everything a kernel may use (scalars, `float16`, SIMD
//! vectors, structs, slices: little-endian, 64-bit pointers, natural
//! alignment), and the device check rejects the rest (`float64` on Metal,
//! the heap) before codegen.

use std::cell::RefCell;
use std::rc::Rc;

use obsidian::ir;
use vsc_middle::middle::codegen_fn_attrs::Linkage;
use vsc_middle::mono::{MonoItem, MonoItemData, Visibility};
use vsc_middle::ty::TyCtxt;
use vsc_monomorphize::device_check;

use crate::context::CodegenCx;
use crate::mono_item::codegen_mono_item;

/// The device modules of the crate being compiled, for the host module.
#[derive(Default, Clone)]
pub struct DeviceModules {
    /// The `.metallib` holding every kernel, on an Apple host.
    pub metallib: Option<Rc<[u8]>>,
}

thread_local! {
    static DEVICE: RefCell<DeviceModules> = RefCell::new(DeviceModules::default());
}

/// The device modules built for the crate (empty until `build`).
pub fn modules() -> DeviceModules {
    DEVICE.with(|d| d.borrow().clone())
}

/// Builds the crate's device modules, when it is built for a CPU and has
/// kernels: a `.metallib` on macOS and iOS. Errors from the device check
/// stop the build here.
pub fn build(tcx: TyCtxt<'_>) {
    let mut out = DeviceModules::default();
    if device_check::is_host_target(tcx) {
        let kernels = device_check::crate_kernels(tcx);
        let os = tcx.target_spec.options.os.as_str();
        if !kernels.is_empty() && matches!(os, "macos" | "ios") {
            device_check::check_kernels_for(tcx, "air64");
            tcx.dcx().abort_if_errors();
            let target = if os == "ios" { ir::Target::air64_ios(16, 0) } else { ir::Target::air64_macos(14, 0) };
            let module = lower(tcx, &kernels, target);
            let bytes = obsidian::codegen_air::compile_metallib(&module, &Default::default())
                .unwrap_or_else(|e| tcx.dcx().fatal(format!("building the kernels for Metal failed: {e}")));
            out.metallib = Some(bytes.into());
        }
    }
    DEVICE.with(|d| *d.borrow_mut() = out);
}

/// `kernels` and what they reach, lowered into one optimized module for
/// `target`.
fn lower<'tcx>(tcx: TyCtxt<'tcx>, kernels: &[vsc_middle::ty::Instance<'tcx>], target: ir::Target) -> ir::Module {
    let items = vsc_monomorphize::collector::collect_device_mono_items(tcx, kernels);
    let mut sorted: Vec<(String, MonoItem<'tcx>)> =
        items.into_iter().map(|item| (item.symbol_name(tcx).name.to_string(), item)).collect();
    sorted.sort_by(|a, b| a.0.cmp(&b.0));

    let name = format!("{}.{}", tcx.crate_name, target.arch.as_str());
    let cx = CodegenCx::new_for_target(tcx, &name, target);
    let data = |item: &MonoItem<'tcx>| MonoItemData {
        inlined: false,
        // The kernels are the module's entry points; `declare` exports them.
        linkage: match item {
            MonoItem::Fn(i) if kernels.contains(i) => Linkage::External,
            _ => Linkage::Internal,
        },
        visibility: Visibility::Default,
        size_estimate: 0,
    };
    for (_, item) in sorted.iter().filter(|(_, i)| matches!(i, MonoItem::Static(_))) {
        codegen_mono_item(&cx, *item, &data(item));
    }
    for (_, item) in sorted.iter().filter(|(_, i)| !matches!(i, MonoItem::Static(_))) {
        codegen_mono_item(&cx, *item, &data(item));
    }
    let mut module = cx.into_module().module;
    // As for a GPU target: at least the basic passes, so parameter slots
    // become SSA values and pointer address spaces stay clean.
    let level = match tcx.options.cg.opt_level {
        vsc_session::config::OptLevel::No | vsc_session::config::OptLevel::Less => obsidian::opt::OptLevel::Basic,
        _ => obsidian::opt::OptLevel::Default,
    };
    obsidian::opt::optimize_module(&mut module, level);
    module
}

/// How the runtime passes one kernel parameter (`core/gpu`'s
/// `ParamKind`): the first of each triple `gpu_kernel_params` returns.
#[derive(Clone, Copy)]
#[repr(u64)]
enum ParamKind {
    /// Copied into the argument table (`setBytes`): a scalar or a struct.
    Bytes = 0,
    /// `&[T]`: a buffer, then its length as a 64-bit value.
    Slice = 1,
    /// `&mut [T]`: the same, copied back after the launch.
    MutSlice = 2,
    /// `&T`: a buffer holding one value.
    Ref = 3,
    /// `&mut T`: the same, copied back.
    MutRef = 4,
    /// A zero-sized value: no argument at all.
    Nothing = 5,
}

impl<'a, 'tcx> crate::builder::Builder<'a, 'tcx> {
    /// `core/gpu`'s kernel descriptions, for a `kernel func` item type `K`:
    ///
    /// - `gpu_kernel_name<K>() -> &string`: its entry point's name;
    /// - `gpu_kernel_params<K>() -> &[uint]`: `(kind, offset, size)` for
    ///   each parameter, `offset` within the argument tuple and `size` the
    ///   value's (a slice's element's) size in bytes;
    /// - `gpu_kernel_module_metal() -> &[uint8]`: the crate's `.metallib`,
    ///   empty if it has none.
    pub fn codegen_kernel_info_intrinsic(
        &mut self,
        name: &str,
        fn_args: vsc_middle::ty::GenericArgsRef<'tcx>,
        dest: vsc_codegen_ssa::mir::PlaceRef<'tcx, crate::value::ObsVal>,
    ) -> bool {
        use vsc_codegen_ssa::mir::OperandValue;
        use vsc_middle::ty::{GenericArg, Instance, TyKind};
        use vsc_target::callconv::PassMode;
        let cx = self.cx;
        let tcx = cx.tcx;
        let (ptr, len) = match name {
            "gpu_kernel_module_metal" => {
                let bytes = modules().metallib.unwrap_or_else(|| Rc::from(&[][..]));
                (cx.const_data_global(&bytes, 16), bytes.len() as u64)
            }
            "gpu_kernel_name" | "gpu_kernel_params" => {
                let Some(GenericArg::Type(k)) = fn_args.first() else { return false };
                let TyKind::FnDef(def, args) = *k.kind() else {
                    tcx.dcx().fatal(format!("`{}` is not a `kernel func`", tcx.ty_to_string(*k)));
                };
                let Some(inst) = Instance::try_resolve(tcx, def, args) else { return false };
                if name == "gpu_kernel_name" {
                    let (p, l) = cx.const_bytes_global(tcx.symbol_name(inst).name.as_bytes());
                    (p, l as u64)
                } else {
                    let fn_abi = cx.fn_abi_of_instance(inst);
                    let inputs: Vec<_> = fn_abi.args.iter().map(|a| a.layout.ty).collect();
                    let tuple = cx.layout_of(tcx.mk_tup(&inputs));
                    let mut words: Vec<u64> = Vec::new();
                    for (i, arg) in fn_abi.args.iter().enumerate() {
                        let offset = tuple.fields.offset(i).bytes();
                        let (kind, size) = match (&arg.mode, *arg.layout.ty.kind()) {
                            (PassMode::Ignore, _) => (ParamKind::Nothing, 0),
                            (PassMode::Pair(..), TyKind::Ref(_, inner, m)) => {
                                let elem = match *inner.kind() {
                                    TyKind::Slice(e) => cx.layout_of(e).size.bytes(),
                                    _ => 1,
                                };
                                (if m.is_mut() { ParamKind::MutSlice } else { ParamKind::Slice }, elem)
                            }
                            (PassMode::Direct(_), TyKind::Ref(_, inner, m)) => {
                                (if m.is_mut() { ParamKind::MutRef } else { ParamKind::Ref }, cx.layout_of(inner).size.bytes())
                            }
                            _ => (ParamKind::Bytes, arg.layout.size.bytes()),
                        };
                        words.extend([kind as u64, offset, size]);
                    }
                    let bytes: Vec<u8> = words.iter().flat_map(|w| w.to_le_bytes()).collect();
                    (cx.const_data_global(&bytes, 8), words.len() as u64)
                }
            }
            _ => return false,
        };
        let len = cx.const_u64(len);
        self.store_operand(OperandValue::Pair(ptr, len), dest);
        true
    }
}
