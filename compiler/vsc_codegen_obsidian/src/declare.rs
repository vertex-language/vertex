//! Function and global declaration/definition helpers (`vsc_codegen_obsidian::declare`).

use obsidian::ir;
use vsc_ast::Mutability;
use vsc_middle::middle::codegen_fn_attrs::{CodegenFnAttrFlags, Linkage};
use vsc_middle::mono::Visibility;
use vsc_middle::ty::{Instance, Ty, TyKind};
use vsc_target::callconv::{FnAbi, PassMode};

use crate::abi::{fn_abi_obs_type, to_obs_callconv};
use crate::context::CodegenCx;
use crate::value::{ObsType, ObsVal};

/// Translates MIR [`Linkage`] into [`obsidian::ir::Linkage`].
pub const fn linkage_to_obs(linkage: Linkage) -> ir::Linkage {
    match linkage {
        Linkage::Internal => ir::Linkage::Local,
        Linkage::LinkOnceAny | Linkage::LinkOnceODR | Linkage::WeakAny | Linkage::WeakODR => {
            ir::Linkage::Weak
        }
        Linkage::AvailableExternally | Linkage::ExternalWeak => ir::Linkage::Extern,
        Linkage::External | Linkage::Common => ir::Linkage::Export,
    }
}

impl<'tcx> CodegenCx<'tcx> {
    /// Declares (or retrieves) a function with the given symbol name and `FnAbi`.
    pub fn declare_fn(&self, name: &str, fn_abi: &FnAbi<'tcx, Ty<'tcx>>) -> ObsVal {
        let fn_ty = fn_abi_obs_type(self, fn_abi);
        let cc = to_obs_callconv(fn_abi.conv);
        self.declare_raw_fn(name, cc, fn_ty)
    }

    /// Declares (or retrieves) a raw C/intrinsic function by name, calling convention, and [`ObsType::Func`].
    pub fn declare_raw_fn(&self, name: &str, cc: ir::CallConv, fn_ty: ObsType) -> ObsVal {
        let ObsType::Func(sig_id) = fn_ty else {
            panic!("declare_raw_fn requires ObsType::Func, got {fn_ty:?}");
        };
        let sig = self.get_fn_sig(sig_id);
        let sym = self.module.borrow_mut().declare_function(
            name,
            ir::Linkage::Extern,
            cc,
            &sig.params,
            &sig.returns,
        );
        self.sym_fn_sigs.borrow_mut().insert(sym, sig_id);
        ObsVal::sym_addr(sym, false)
    }

    /// Declares and configures linkage/attributes for a resolved monomorphized function `Instance`.
    pub fn get_fn(&self, instance: Instance<'tcx>) -> ObsVal {
        if let Some(&llfn) = self.instances.borrow().get(&instance) {
            return llfn;
        }
        let sym_name = self.tcx.symbol_name(instance).name;
        let fn_abi = self.fn_abi_of_instance(instance);
        let llfn = self.declare_fn(sym_name, fn_abi);
        let attrs = self.tcx.codegen_instance_attrs(instance.def);
        if let Some((func_sym, _, _)) = llfn.as_sym() {
            let gpu_stage = if attrs.flags.contains(CodegenFnAttrFlags::GPU_KERNEL) {
                Some(ir::ShaderStage::Compute)
            } else if attrs.flags.contains(CodegenFnAttrFlags::GPU_VERTEX) {
                Some(ir::ShaderStage::Vertex)
            } else if attrs.flags.contains(CodegenFnAttrFlags::GPU_FRAGMENT) {
                Some(ir::ShaderStage::Fragment)
            } else {
                None
            };
            let kernel_attrs = if let Some(stage) = gpu_stage
                && self.target.arch.is_gpu()
            {
                let mut k = self.build_kernel_attrs(stage, fn_abi);
                k.max_threads = attrs.group_size;
                Some(k)
            } else {
                None
            };
            self.with_func_mut(func_sym, |func| {
                if let Some(sec) = attrs.link_section {
                    func.attrs.section = Some(sec.as_str().to_string());
                }
                if let Some(ka) = kernel_attrs {
                    func.set_kernel(ka);
                    func.linkage = ir::Linkage::Export;
                }
            });
        }
        self.instances.borrow_mut().insert(instance, llfn);
        llfn
    }

    fn build_kernel_attrs(
        &self,
        stage: ir::ShaderStage,
        fn_abi: &FnAbi<'tcx, Ty<'tcx>>,
    ) -> ir::KernelAttrs {
        let mut params = Vec::new();
        for arg in &fn_abi.args {
            match &arg.mode {
                PassMode::Ignore => continue,
                PassMode::Pair(_, _) => {
                    // Slices `&[T]` / `&mut [T]` pass `(data_ptr, len)` as two parameters.
                    let (elem, access) = match *arg.layout.ty.kind() {
                        TyKind::Ref(_, inner, mutbl) | TyKind::RawPtr(inner, mutbl) => {
                            let elem_ty = match *inner.kind() {
                                TyKind::Slice(e) => self.kernel_elem_ty(e),
                                _ => ir::Type::I8,
                            };
                            let acc = if mutbl == Mutability::Mut {
                                ir::Access::ReadWrite
                            } else {
                                ir::Access::Read
                            };
                            (elem_ty, acc)
                        }
                        _ => (ir::Type::I8, ir::Access::ReadWrite),
                    };
                    params.push(ir::KernelParam::buffer(ir::MemSpace::Device, elem, access));
                    params.push(ir::KernelParam::scalar(ir::Type::I64));
                }
                PassMode::Direct(_) => match *arg.layout.ty.kind() {
                    TyKind::Ref(_, inner, mutbl) | TyKind::RawPtr(inner, mutbl) => {
                        let elem = self.kernel_elem_ty(inner);
                        let access = if mutbl == Mutability::Mut {
                            ir::Access::ReadWrite
                        } else {
                            ir::Access::Read
                        };
                        params.push(ir::KernelParam::buffer(ir::MemSpace::Device, elem, access));
                    }
                    _ => {
                        let ty = self.kernel_elem_ty(arg.layout.ty);
                        params.push(ir::KernelParam::scalar(ty));
                    }
                },
                PassMode::Indirect { .. } => {
                    let elem = self.kernel_elem_ty(arg.layout.ty);
                    params.push(ir::KernelParam::buffer(
                        ir::MemSpace::Const,
                        elem,
                        ir::Access::Read,
                    ));
                }
                PassMode::Cast { .. } => {
                    let ty = self.kernel_elem_ty(arg.layout.ty);
                    params.push(ir::KernelParam::scalar(ty));
                }
            }
        }
        if self.gpu_error_reporting {
            params.push(ir::KernelParam::buffer(
                ir::MemSpace::Device,
                ir::Type::I32,
                ir::Access::ReadWrite,
            ));
        }
        ir::KernelAttrs {
            stage,
            params,
            outputs: Vec::new(),
            max_threads: 0,
        }
    }

    fn kernel_elem_ty(&self, ty: Ty<'tcx>) -> ir::Type {
        match *ty.kind() {
            TyKind::Bool => ir::Type::I1,
            TyKind::Int(vsc_middle::ty::IntTy::I8) | TyKind::Uint(vsc_middle::ty::UintTy::U8) => ir::Type::I8,
            TyKind::Int(vsc_middle::ty::IntTy::I16) | TyKind::Uint(vsc_middle::ty::UintTy::U16) => ir::Type::I16,
            TyKind::Int(vsc_middle::ty::IntTy::I32) | TyKind::Uint(vsc_middle::ty::UintTy::U32) => ir::Type::I32,
            TyKind::Int(vsc_middle::ty::IntTy::I64 | vsc_middle::ty::IntTy::Isize)
            | TyKind::Uint(vsc_middle::ty::UintTy::U64 | vsc_middle::ty::UintTy::Usize) => ir::Type::I64,
            TyKind::Float(vsc_middle::ty::FloatTy::F16) => ir::Type::F16,
            TyKind::Float(vsc_middle::ty::FloatTy::Bf16) => ir::Type::Bf16,
            TyKind::Float(vsc_middle::ty::FloatTy::F32) => ir::Type::F32,
            TyKind::Float(vsc_middle::ty::FloatTy::F64) => ir::Type::F64,
            TyKind::RawPtr(_, _) | TyKind::Ref(_, _, _) => ir::Type::Ptr,
            _ => ir::Type::I8,
        }
    }

    /// Sets linkage on a declared global or function [`ObsVal`].
    pub fn set_linkage_and_visibility(&self, val: ObsVal, linkage: Linkage, _vis: Visibility) {
        let Some((sym, _, _)) = val.as_sym() else {
            return;
        };
        let obs_linkage = linkage_to_obs(linkage);
        let mut module = self.module.borrow_mut();
        match module.symbols[sym.index()].1 {
            ir::SymKind::Function(idx) => {
                module.functions[idx].linkage = obs_linkage;
            }
            ir::SymKind::Global(idx) => {
                module.globals[idx].linkage = obs_linkage;
            }
            ir::SymKind::Tls(idx) => {
                module.tls_vars[idx].linkage = obs_linkage;
            }
            _ => {}
        }
    }
}
