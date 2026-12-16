//! Call lowering, function-trait dispatch, `Func` trampolines, and ABI returns (`vsc_codegen_obsidian::callee`).

use obsidian::ir;
use vsc_abi::Align;
use vsc_codegen_ssa::mir::{OperandRef, OperandValue, PlaceRef, PlaceValue, align_for_offset};
use vsc_hir::LangItem;
use vsc_middle::middle::codegen_fn_attrs::Linkage;
use vsc_middle::mono::Visibility;
use vsc_middle::ty::{
    Binder, FnSig, GenericArgsRef, Instance, PolyFnSig, Ty, TyKind,
};
use vsc_span::def_id::DefId;
use vsc_target::callconv::{FnAbi, PassMode};
use vsc_trait_selection::fn_trait_kind;

use crate::abi::{cast_target_obs_type, fn_abi_obs_type};
use crate::builder::Builder;
use crate::context::CodegenCx;
use crate::type_of::scalar_pair_element_obs_type;
use crate::value::ObsVal;

/// Lowers `TerminatorKind::Return` according to `fn_abi.ret`.
pub fn codegen_return<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    ret_place: PlaceRef<'tcx, ObsVal>,
    fn_abi: &FnAbi<'tcx, Ty<'tcx>>,
) {
    match &fn_abi.ret.mode {
        PassMode::Ignore => bx.ret_void(),
        PassMode::Indirect { .. } => {
            let sret_ptr = bx.cx.get_param(bx.llfn(), 0);
            if ret_place.val.llval != sret_ptr && ret_place.layout.size.bytes() > 0 {
                bx.memcpy(
                    sret_ptr,
                    ret_place.layout.align,
                    ret_place.val.llval,
                    ret_place.val.align,
                    ret_place.layout.size.bytes(),
                );
            }
            bx.ret_void();
        }
        PassMode::Direct(_) => {
            let op = bx.load_operand(ret_place);
            match op.val {
                OperandValue::Immediate(v) => bx.ret(v),
                _ => bx.ret(
                    bx.cx
                        .const_undef(bx.cx.immediate_obs_type(fn_abi.ret.layout)),
                ),
            }
        }
        PassMode::Pair(_, _) => {
            let op = bx.load_operand(ret_place);
            let ret_ty = bx.cx.type_struct(
                &[
                    scalar_pair_element_obs_type(bx.cx, fn_abi.ret.layout, 0, true),
                    scalar_pair_element_obs_type(bx.cx, fn_abi.ret.layout, 1, true),
                ],
                false,
            );
            let OperandValue::Pair(a, b) = op.val else {
                bx.ret(bx.cx.const_undef(ret_ty));
                return;
            };
            let v0 = bx.insert_value(bx.cx.const_undef(ret_ty), a, 0);
            let v1 = bx.insert_value(v0, b, 1);
            bx.ret(v1);
        }
        PassMode::Cast { cast, .. } => {
            let cast_ty = cast_target_obs_type(bx.cx, cast);
            let align = ret_place.layout.align.max(Align::EIGHT);
            let tmp = bx.alloca(cast_ty, align, "cast_ret_tmp");
            if ret_place.layout.size.bytes() > 0 {
                bx.memcpy(
                    tmp,
                    align,
                    ret_place.val.llval,
                    ret_place.val.align,
                    ret_place.layout.size.bytes(),
                );
            }
            let val = bx.load(cast_ty, tmp, align);
            bx.ret(val);
        }
    }
}

/// Lowers any `TerminatorKind::Call` (`FnDef`, `FnPtr`, `Func<F>`).
pub fn codegen_call<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    func_op: OperandRef<'tcx, ObsVal>,
    arg_ops: &[OperandRef<'tcx, ObsVal>],
    dest: PlaceRef<'tcx, ObsVal>,
) {
    let tcx = bx.cx.tcx;
    match *func_op.layout.ty.kind() {
        TyKind::FnDef(def_id, fn_args) => {
            let instance = Instance::try_resolve(tcx, def_id, fn_args)
                .unwrap_or_else(|| Instance::new_raw(def_id, fn_args));

            if matches!(instance.def, vsc_middle::ty::InstanceKind::DropGlue(_, None)) {
                return;
            }

            if let vsc_middle::ty::InstanceKind::Virtual(trait_item_id, vtable_idx) = instance.def {
                let Some(&recv_op) = arg_ops.first() else {
                    panic!("virtual call missing receiver");
                };
                let (data_ptr, vtable_ptr) = match recv_op.val {
                    OperandValue::Pair(d, v) => (d, v),
                    OperandValue::Ref(p) => {
                        let loaded = bx.load_operand(PlaceRef { val: p, layout: recv_op.layout });
                        let OperandValue::Pair(d, v) = loaded.val else {
                            panic!("virtual call receiver is not a fat pointer: {:?}", loaded.val);
                        };
                        (d, v)
                    }
                    other => panic!("virtual call receiver is not a fat pointer: {other:?}"),
                };
                let ptr_size = tcx.data_layout.pointer_size().bytes();
                let ptr_align = Align::from_bytes(ptr_size).unwrap();
                let slot_ptr = bx.ptradd(vtable_ptr, (3 + vtable_idx as u64) * ptr_size);
                let fn_ptr = bx.load(bx.cx.type_ptr(), slot_ptr, ptr_align);

                let poly = tcx.fn_sig(trait_item_id);
                let thin_ptr_ty = tcx.mk_ty(TyKind::RawPtr(tcx.types.u8, vsc_ast::Mutability::Mut));
                let mut io: Vec<Ty<'tcx>> = poly
                    .value
                    .inputs_and_output
                    .iter()
                    .map(|&t| tcx.reveal_opaque(instance.instantiate_ty(tcx, t)))
                    .collect();
                if !io.is_empty() {
                    io[0] = thin_ptr_ty;
                }
                let virtual_sig = FnSig {
                    inputs_and_output: tcx.mk_type_list(&io),
                    c_variadic: poly.value.c_variadic,
                    safety: poly.value.safety,
                    abi: poly.value.abi,
                };
                let fn_abi = bx.cx.fn_abi_of_fn_ptr(Binder::dummy(virtual_sig));
                let mut call_args = Vec::with_capacity(arg_ops.len());
                call_args.push(OperandRef {
                    val: OperandValue::Immediate(data_ptr),
                    layout: bx.cx.layout_of(thin_ptr_ty),
                });
                call_args.extend_from_slice(&arg_ops[1..]);
                emit_abi_call(bx, fn_abi, fn_ptr, &call_args, dest);
                return;
            }

            if let vsc_middle::ty::InstanceKind::Intrinsic(intr_def) = instance.def
                && crate::intrinsic::try_codegen_intrinsic(
                    bx,
                    intr_def,
                    instance.args,
                    arg_ops,
                    dest,
                )
            {
                return;
            }
            if crate::intrinsic::intrinsic_name(bx.cx, instance.def_id()).is_some()
                && crate::intrinsic::try_codegen_intrinsic(
                    bx,
                    instance.def_id(),
                    instance.args,
                    arg_ops,
                    dest,
                )
            {
                return;
            }

            // On a GPU, the C math functions std's float methods call
            // (`expf`, `tanh`, ...) become obsidian's `FMath` (`gpu_libm`).
            if bx.cx.target.arch.is_gpu()
                && let Some(op) = crate::gpu_libm::lookup(bx.cx, instance.def_id())
                && crate::gpu_libm::codegen(bx, op, arg_ops, dest)
            {
                return;
            }

            // On a GPU a panic ends the thread: device code built beside a
            // host program has std's panic handler in the crate, but never
            // calls it.
            if (bx.cx.target.arch.is_gpu() || bx.cx.cpu_kernel_mode) && tcx.is_panic_entry(instance.def_id()) {
                if bx.cx.cpu_kernel_mode {
                    bx.call_cpu_panic("panicked on the GPU");
                } else {
                    bx.codegen_gpu_panic("panicked on the GPU");
                }
                return;
            }

            // Without a panic handler (a `@noCore` program's own panic
            // functions, say), a panic prints a fixed message and exits.
            let li = tcx.lang_items();
            if li.get(LangItem::PanicImpl).is_none()
                && (Some(instance.def_id()) == li.get(LangItem::Panic)
                    || Some(instance.def_id()) == li.get(LangItem::PanicFmt)
                    || Some(instance.def_id()) == li.get(LangItem::AssertFailed))
            {
                bx.call_panic_abort("panicked at runtime");
                return;
            }

            let is_fn_trait = tcx
                .opt_parent(def_id)
                .is_some_and(|p| fn_trait_kind(tcx, p).is_some())
                && arg_ops.len() == 2;
            let effective_args;
            let call_args: &[OperandRef<'tcx, ObsVal>] = if is_fn_trait {
                let mut unpacked = vec![arg_ops[0]];
                unpacked.extend(unpack_tuple_operand(bx, arg_ops[1]));
                effective_args = unpacked;
                &effective_args
            } else {
                arg_ops
            };

            let llfn = bx.cx.get_fn(instance);
            let fn_abi = bx.cx.fn_abi_of_instance(instance);
            let with_loc;
            let call_args = match caller_location_arg(bx, instance) {
                Some(loc) => {
                    with_loc = call_args.iter().copied().chain([loc]).collect::<Vec<_>>();
                    &with_loc[..]
                }
                None => call_args,
            };
            emit_abi_call(bx, fn_abi, llfn, call_args, dest);
        }
        TyKind::FnPtr(sig) => {
            let OperandValue::Immediate(fn_ptr) = func_op.val else {
                panic!("FnPtr callee is not immediate: {:?}", func_op.val);
            };
            let fn_abi = bx.cx.fn_abi_of_fn_ptr(sig);
            emit_abi_call(bx, fn_abi, fn_ptr, arg_ops, dest);
        }
        TyKind::Adt(adt, args) if tcx.is_lang_item(adt.did(), LangItem::Func) => {
            codegen_func_value_call(bx, func_op, args[0].expect_ty(), arg_ops, dest);
        }
        // A closure called directly (`f(x)`): MIR keeps the closure as the
        // callee rather than going through `Fn::call`.
        TyKind::Closure(cdef, cargs) => {
            codegen_closure_call(bx, func_op, cdef, cargs, arg_ops, dest);
        }
        // `f(x)` with `f: &func(T) -> U` (or `&&…`): called through the
        // reference, as Rust calls `&F` where `F: Fn`.
        TyKind::Ref(_, inner, _) => {
            let OperandValue::Immediate(ptr) = func_op.val else {
                panic!("reference callee is not immediate: {:?}", func_op.val);
            };
            let inner_op = bx.load_operand(PlaceRef::new_sized(ptr, bx.cx.layout_of(inner)));
            codegen_call(bx, inner_op, arg_ops, dest);
        }
        other => panic!("unsupported callee type {other:?}"),
    }
}

/// Lowers `Fn::call` / `FnMut::call_mut` / `FnOnce::call_once` when receiver is `Func`, `FnPtr`, `FnDef`, or closure.
pub fn codegen_fn_trait_call<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    mut recv: OperandRef<'tcx, ObsVal>,
    tuple_arg: OperandRef<'tcx, ObsVal>,
    dest: PlaceRef<'tcx, ObsVal>,
) {
    let tcx = bx.cx.tcx;
    let untupled = unpack_tuple_operand(bx, tuple_arg);

    loop {
        match *recv.layout.ty.kind() {
            TyKind::Ref(_, inner, _) => {
                let OperandValue::Immediate(ptr) = recv.val else {
                    break;
                };
                let inner_layout = bx.cx.layout_of(inner);
                recv = bx.load_operand(PlaceRef::new_sized(ptr, inner_layout));
            }
            _ => break,
        }
    }

    match *recv.layout.ty.kind() {
        TyKind::Adt(adt, args) if tcx.is_lang_item(adt.did(), LangItem::Func) => {
            codegen_func_value_call(bx, recv, args[0].expect_ty(), &untupled, dest);
        }
        TyKind::FnPtr(sig) => {
            let OperandValue::Immediate(fn_ptr) = recv.val else {
                panic!("FnPtr receiver missing pointer");
            };
            let fn_abi = bx.cx.fn_abi_of_fn_ptr(sig);
            emit_abi_call(bx, fn_abi, fn_ptr, &untupled, dest);
        }
        TyKind::FnDef(def_id, fn_args) => {
            let inst = Instance::try_resolve(tcx, def_id, fn_args)
                .unwrap_or_else(|| Instance::new_raw(def_id, fn_args));
            let llfn = bx.cx.get_fn(inst);
            let fn_abi = bx.cx.fn_abi_of_instance(inst);
            let mut args = untupled.clone();
            args.extend(caller_location_arg(bx, inst));
            emit_abi_call(bx, fn_abi, llfn, &args, dest);
        }
        TyKind::Closure(cdef, cargs) => {
            codegen_closure_call(bx, recv, cdef, cargs, &untupled, dest);
        }
        other => panic!("Fn trait call on unsupported receiver type {other:?}"),
    }
}

/// The location argument for a call to `instance` if it is `@trackCaller`:
/// in a `@trackCaller` function its own caller's, else the call's own
/// (Rust's `get_caller_location`).
pub fn caller_location_arg<'a, 'tcx>(
    bx: &Builder<'a, 'tcx>,
    instance: Instance<'tcx>,
) -> Option<OperandRef<'tcx, ObsVal>> {
    if !instance.def.requires_caller_location(bx.cx.tcx) {
        return None;
    }
    current_caller_location(bx)
}

/// The location that `Location.caller()` gives at this point.
pub fn current_caller_location<'a, 'tcx>(bx: &Builder<'a, 'tcx>) -> Option<OperandRef<'tcx, ObsVal>> {
    let loc_ty = bx.cx.tcx.caller_location_ty()?;
    let val = match bx.caller_location.get() {
        Some(v) => v,
        None => bx.cx.const_caller_location(bx.span.get())?,
    };
    Some(OperandRef { val: OperandValue::Immediate(val), layout: bx.cx.layout_of(loc_ty) })
}

/// Calls the body of the closure `recv` (of type `Closure(cdef, cargs)`)
/// with `args`. The body takes its environment by reference, or by value
/// when it is an `FnOnce` body, so the closure is passed accordingly.
fn codegen_closure_call<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    recv: OperandRef<'tcx, ObsVal>,
    cdef: DefId,
    cargs: GenericArgsRef<'tcx>,
    args: &[OperandRef<'tcx, ObsVal>],
    dest: PlaceRef<'tcx, ObsVal>,
) {
    let tcx = bx.cx.tcx;
    // The body itself, whatever its kind: the caller holds the closure.
    let inst = Instance::new_raw(cdef, tcx.erase_regions_args(cargs));
    let llfn = bx.cx.get_fn(inst);
    let fn_abi = bx.cx.fn_abi_of_instance(inst);
    let env_by_ref = fn_abi
        .args
        .first()
        .is_some_and(|a| matches!(a.layout.ty.kind(), TyKind::Ref(..)));
    let env_op = if env_by_ref {
        let tmp = bx.alloca_layout(recv.layout, "closure_env");
        bx.store_operand(recv.val, tmp);
        let ref_ty = tcx.mk_ref(tcx.regions.re_erased, recv.layout.ty, vsc_ast::Mutability::Not);
        OperandRef { val: OperandValue::Immediate(tmp.val.llval), layout: bx.cx.layout_of(ref_ty) }
    } else {
        recv
    };
    let mut full_args = vec![env_op];
    full_args.extend_from_slice(args);
    emit_abi_call(bx, fn_abi, llfn, &full_args, dest);
}

fn codegen_func_value_call<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    func_op: OperandRef<'tcx, ObsVal>,
    inner_fn_ty: Ty<'tcx>,
    args: &[OperandRef<'tcx, ObsVal>],
    dest: PlaceRef<'tcx, ObsVal>,
) {
    let tcx = bx.cx.tcx;
    let OperandValue::Pair(fn_ptr, env_ptr) = func_op.val else {
        panic!("Func value is not ScalarPair: {:?}", func_op.val);
    };
    let TyKind::FnPtr(sig) = *inner_fn_ty.kind() else {
        panic!("Func inner type is not FnPtr: {inner_fn_ty:?}");
    };
    let env_sig = prepend_env_ptr_to_sig(tcx, sig);
    let fn_abi = bx.cx.fn_abi_of_fn_ptr(env_sig);
    let env_ty = env_sig.value.inputs()[0];
    let env_op = OperandRef {
        val: OperandValue::Immediate(env_ptr),
        layout: bx.cx.layout_of(env_ty),
    };
    let mut all_args = Vec::with_capacity(args.len() + 1);
    all_args.push(env_op);
    all_args.extend_from_slice(args);
    emit_abi_call(bx, fn_abi, fn_ptr, &all_args, dest);
}

/// Emits a call instruction conforming to `fn_abi` and writes its result into `dest`.
pub fn emit_abi_call<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    fn_abi: &FnAbi<'tcx, Ty<'tcx>>,
    llcallee: ObsVal,
    args: &[OperandRef<'tcx, ObsVal>],
    dest: PlaceRef<'tcx, ObsVal>,
) {
    let mut llargs = Vec::with_capacity(args.len() + 2);
    let mut sret_tmp: Option<PlaceRef<'tcx, ObsVal>> = None;

    if let PassMode::Indirect { .. } = fn_abi.ret.mode {
        let tmp = bx.alloca_layout(dest.layout, "sret_tmp");
        llargs.push(tmp.val.llval);
        sret_tmp = Some(tmp);
    }

    for (arg_abi, arg_op) in fn_abi.args.iter().zip(args.iter()) {
        match &arg_abi.mode {
            PassMode::Ignore => {}
            PassMode::Direct(_) => {
                let val = operand_to_immediate(bx, *arg_op);
                llargs.push(val);
            }
            PassMode::Pair(_, _) => match arg_op.val {
                OperandValue::Pair(a, b) => {
                    llargs.push(a);
                    llargs.push(b);
                }
                OperandValue::Ref(p) => {
                    let loaded = bx.load_operand(PlaceRef {
                        val: p,
                        layout: arg_op.layout,
                    });
                    let OperandValue::Pair(a, b) = loaded.val else {
                        unreachable!();
                    };
                    llargs.push(a);
                    llargs.push(b);
                }
                _ => panic!("expected Pair for PassMode::Pair"),
            },
            PassMode::Cast {
                pad_i32_count,
                cast,
            } => {
                for _ in 0..*pad_i32_count {
                    llargs.push(bx.cx.const_undef(bx.cx.type_i32()));
                }
                let cast_ty = cast_target_obs_type(bx.cx, cast);
                let align = arg_op.layout.align.max(Align::EIGHT);
                let tmp = bx.alloca(cast_ty, align, "cast_arg_tmp");
                bx.store_operand(arg_op.val, PlaceRef::new_sized(tmp, arg_op.layout));
                let loaded = bx.load(cast_ty, tmp, align);
                match loaded {
                    ObsVal::Pair(a, b) => {
                        llargs.push(ObsVal::Scalar(a));
                        llargs.push(ObsVal::Scalar(b));
                    }
                    ObsVal::Multi(vals, count) => {
                        for s in &vals[..(count as usize)] {
                            llargs.push(ObsVal::Scalar(*s));
                        }
                    }
                    other => llargs.push(other),
                }
            }
            PassMode::Indirect { .. } => {
                let ptr = match arg_op.val {
                    OperandValue::Ref(p) => p.llval,
                    _ => {
                        let tmp = bx.alloca_layout(arg_op.layout, "ind_arg_tmp");
                        bx.store_operand(arg_op.val, tmp);
                        tmp.val.llval
                    }
                };
                llargs.push(ptr);
            }
        }
    }

    if fn_abi.c_variadic && args.len() > fn_abi.args.len() {
        for arg_op in &args[fn_abi.args.len()..] {
            match arg_op.val {
                OperandValue::ZeroSized => {}
                OperandValue::Immediate(v) => {
                    // C default argument promotions for variadic arguments:
                    // `f32` -> `f64`; integers narrower than `i32` -> `i32`.
                    let promoted = if v.ty() == crate::value::ObsType::Prim(ir::Type::F32) {
                        bx.float_promote(v)
                    } else if matches!(
                        v.ty(),
                        crate::value::ObsType::Prim(ir::Type::I1 | ir::Type::I8 | ir::Type::I16)
                    ) {
                        bx.intcast(
                            v,
                            bx.cx.type_i32(),
                            crate::builder::ty_is_signed(arg_op.layout.ty),
                        )
                    } else {
                        v
                    };
                    llargs.push(promoted);
                }
                OperandValue::Pair(a, b) => {
                    llargs.push(a);
                    llargs.push(b);
                }
                OperandValue::Ref(p) => {
                    llargs.push(p.llval);
                }
            }
        }
    }

    if bx.cx.gpu_error_reporting {
        llargs.push(bx.gpu_err_ptr());
    }

    let fn_ty = fn_abi_obs_type(bx.cx, fn_abi);
    let call_val = bx.call_raw(fn_ty, llcallee, &mut llargs);

    match &fn_abi.ret.mode {
        PassMode::Ignore => {}
        PassMode::Indirect { .. } => {
            if let Some(tmp) = sret_tmp
                && dest.layout.size.bytes() > 0
            {
                bx.memcpy(
                    dest.val.llval,
                    dest.val.align,
                    tmp.val.llval,
                    tmp.val.align,
                    dest.layout.size.bytes(),
                );
            }
        }
        PassMode::Direct(_) => {
            bx.store_operand(OperandValue::Immediate(call_val), dest);
        }
        PassMode::Pair(_, _) => {
            let a = bx.extract_value(call_val, 0);
            let b = bx.extract_value(call_val, 1);
            bx.store_operand(OperandValue::Pair(a, b), dest);
        }
        PassMode::Cast { cast, .. } => {
            let cast_ty = cast_target_obs_type(bx.cx, cast);
            let align = dest.layout.align.max(Align::EIGHT);
            let tmp = bx.alloca(cast_ty, align, "cast_ret_store");
            bx.store(call_val, tmp, align);
            if dest.layout.size.bytes() > 0 {
                bx.memcpy(
                    dest.val.llval,
                    dest.val.align,
                    tmp,
                    align,
                    dest.layout.size.bytes(),
                );
            }
        }
    }
}

/// Loads each argument of `fn_abi` into a slice of operand places starting at `llfn` param 0/1.
pub fn unpack_abi_args_into_places<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    fn_abi: &FnAbi<'tcx, Ty<'tcx>>,
    dst_places: &[PlaceRef<'tcx, ObsVal>],
) {
    let llfn = bx.llfn();
    let mut ll_idx: u32 = match fn_abi.ret.mode {
        PassMode::Indirect { .. } => 1,
        _ => 0,
    };

    for (arg_abi, &dst) in fn_abi.args.iter().zip(dst_places.iter()) {
        match &arg_abi.mode {
            PassMode::Ignore => {}
            PassMode::Direct(_) => {
                let imm_ty = bx.cx.immediate_obs_type(arg_abi.layout);
                let param = match imm_ty {
                    crate::value::ObsType::Pair(_, _) => {
                        let p0 = bx.cx.get_param(llfn, ll_idx);
                        let p1 = bx.cx.get_param(llfn, ll_idx + 1);
                        ll_idx += 2;
                        ObsVal::Pair(p0.as_scalar(), p1.as_scalar())
                    }
                    _ => {
                        let p = bx.cx.get_param(llfn, ll_idx);
                        ll_idx += 1;
                        p
                    }
                };
                bx.store_operand(OperandValue::Immediate(param), dst);
            }
            PassMode::Pair(_, _) => {
                let t0 = scalar_pair_element_obs_type(bx.cx, arg_abi.layout, 0, true);
                let t1 = scalar_pair_element_obs_type(bx.cx, arg_abi.layout, 1, true);
                let p0 = match t0 {
                    crate::value::ObsType::Pair(_, _) => {
                        let a = bx.cx.get_param(llfn, ll_idx);
                        let b = bx.cx.get_param(llfn, ll_idx + 1);
                        ll_idx += 2;
                        ObsVal::Pair(a.as_scalar(), b.as_scalar())
                    }
                    _ => {
                        let a = bx.cx.get_param(llfn, ll_idx);
                        ll_idx += 1;
                        a
                    }
                };
                let p1 = match t1 {
                    crate::value::ObsType::Pair(_, _) => {
                        let a = bx.cx.get_param(llfn, ll_idx);
                        let b = bx.cx.get_param(llfn, ll_idx + 1);
                        ll_idx += 2;
                        ObsVal::Pair(a.as_scalar(), b.as_scalar())
                    }
                    _ => {
                        let a = bx.cx.get_param(llfn, ll_idx);
                        ll_idx += 1;
                        a
                    }
                };
                bx.store_operand(OperandValue::Pair(p0, p1), dst);
            }
            PassMode::Cast {
                pad_i32_count,
                cast,
            } => {
                ll_idx += u32::from(*pad_i32_count);
                let cast_ty = cast_target_obs_type(bx.cx, cast);
                let align = dst.layout.align.max(Align::EIGHT);
                let tmp = bx.alloca(cast_ty, align, "cast_param_tmp");
                match cast_ty {
                    crate::value::ObsType::Pair(_, _) => {
                        let p0 = bx.cx.get_param(llfn, ll_idx);
                        let p1 = bx.cx.get_param(llfn, ll_idx + 1);
                        ll_idx += 2;
                        bx.store(ObsVal::Pair(p0.as_scalar(), p1.as_scalar()), tmp, align);
                    }
                    crate::value::ObsType::Array { elem, count } if (2..=4).contains(&count) => {
                        let mut vals = [crate::value::ObsScalar::Undef(elem); 4];
                        for i in 0..(count as usize) {
                            vals[i] = bx.cx.get_param(llfn, ll_idx + i as u32).as_scalar();
                        }
                        ll_idx += count as u32;
                        if count == 2 {
                            bx.store(ObsVal::Pair(vals[0], vals[1]), tmp, align);
                        } else {
                            bx.store(ObsVal::Multi(vals, count as u8), tmp, align);
                        }
                    }
                    _ => {
                        let param = bx.cx.get_param(llfn, ll_idx);
                        ll_idx += 1;
                        bx.store(param, tmp, align);
                    }
                }
                if dst.layout.size.bytes() > 0 {
                    bx.memcpy(
                        dst.val.llval,
                        dst.val.align,
                        tmp,
                        align,
                        dst.layout.size.bytes(),
                    );
                }
            }
            PassMode::Indirect { .. } => {
                let param = bx.cx.get_param(llfn, ll_idx);
                ll_idx += 1;
                if dst.layout.size.bytes() > 0 {
                    bx.memcpy(
                        dst.val.llval,
                        dst.val.align,
                        param,
                        dst.layout.align,
                        dst.layout.size.bytes(),
                    );
                }
            }
        }
    }
}

/// Emits or returns an `internal` trampoline `(ptr %_env, Args...) -> Ret` calling a `FnDef`.
pub fn get_or_emit_fn_def_trampoline<'tcx>(
    cx: &CodegenCx<'tcx>,
    def_id: DefId,
    fn_args: GenericArgsRef<'tcx>,
) -> ObsVal {
    if let Some(&tramp) = cx.fn_def_trampolines.borrow().get(&(def_id, fn_args)) {
        return tramp;
    }

    let tcx = cx.tcx;
    let target_inst = Instance::try_resolve(tcx, def_id, fn_args)
        .unwrap_or_else(|| Instance::new_raw(def_id, fn_args));
    let target_fn = cx.get_fn(target_inst);
    let target_abi = cx.fn_abi_of_instance(target_inst);

    let poly_sig = tcx.fn_sig(def_id);
    let inst_io: Vec<_> = poly_sig
        .value
        .inputs_and_output
        .iter()
        .map(|&t| target_inst.instantiate_ty(tcx, t))
        .collect();
    let concrete_sig = Binder::dummy(FnSig {
        inputs_and_output: tcx.mk_type_list(&inst_io),
        c_variadic: poly_sig.value.c_variadic,
        safety: poly_sig.value.safety,
        abi: poly_sig.value.abi,
    });
    let env_sig = prepend_env_ptr_to_sig(tcx, concrete_sig);
    let env_abi = cx.fn_abi_of_fn_ptr(env_sig);

    let name = cx.fresh_const_name("__vsc_fndef_tramp");
    let tramp = cx.declare_fn(&name, env_abi);
    cx.set_linkage_and_visibility(tramp, Linkage::Internal, Visibility::Default);
    cx.fn_def_trampolines
        .borrow_mut()
        .insert((def_id, fn_args), tramp);

    emit_trampoline_body(cx, tramp, env_abi, target_abi, target_fn, false, Some(target_inst));
    tramp
}

/// Emits or returns an `internal` trampoline `(ptr %fn_ptr, Args...) -> Ret` calling a `FnPtr`.
pub fn get_or_emit_fn_ptr_trampoline<'tcx>(
    cx: &CodegenCx<'tcx>,
    fn_ptr_ty: Ty<'tcx>,
    sig: PolyFnSig<'tcx>,
) -> ObsVal {
    if let Some(&tramp) = cx.fn_ptr_trampolines.borrow().get(&fn_ptr_ty) {
        return tramp;
    }

    let tcx = cx.tcx;
    let target_abi = cx.fn_abi_of_fn_ptr(sig);
    let env_sig = prepend_env_ptr_to_sig(tcx, sig);
    let env_abi = cx.fn_abi_of_fn_ptr(env_sig);

    let name = cx.fresh_const_name("__vsc_fnptr_tramp");
    let tramp = cx.declare_fn(&name, env_abi);
    cx.set_linkage_and_visibility(tramp, Linkage::Internal, Visibility::Default);
    cx.fn_ptr_trampolines.borrow_mut().insert(fn_ptr_ty, tramp);

    emit_trampoline_body(
        cx,
        tramp,
        env_abi,
        target_abi,
        ObsVal::undef(ir::Type::Ptr),
        true,
        None,
    );
    tramp
}

fn emit_trampoline_body<'tcx>(
    cx: &CodegenCx<'tcx>,
    tramp: ObsVal,
    env_abi: &FnAbi<'tcx, Ty<'tcx>>,
    target_abi: &FnAbi<'tcx, Ty<'tcx>>,
    static_target: ObsVal,
    target_is_env: bool,
    target_inst: Option<Instance<'tcx>>,
) {
    let bb = Builder::append_block(cx, tramp, "entry");
    let mut bx = Builder::build(cx, tramp, bb);
    let mut arg_places = Vec::with_capacity(env_abi.args.len());
    for (i, a) in env_abi.args.iter().enumerate() {
        arg_places.push(bx.alloca_layout(a.layout, &format!("targ_{i}")));
    }
    unpack_abi_args_into_places(&mut bx, env_abi, &arg_places);

    let callee_val = if target_is_env {
        let OperandValue::Immediate(p) = bx.load_operand(arg_places[0]).val else {
            panic!("FnPtr env ptr missing");
        };
        p
    } else {
        static_target
    };
    let mut forward_ops: Vec<_> = arg_places[1..]
        .iter()
        .map(|&p| bx.load_operand(p))
        .collect();
    // A `@trackCaller` target called through a `func` value reports its
    // own definition as the location, as through a function pointer.
    if let Some(inst) = target_inst {
        bx.span.set(cx.tcx.fn_def_span(inst.def_id()));
        forward_ops.extend(caller_location_arg(&bx, inst));
    }
    let ret_place = bx.alloca_layout(env_abi.ret.layout, "tramp_ret");
    emit_abi_call(&mut bx, target_abi, callee_val, &forward_ops, ret_place);
    codegen_return(&mut bx, ret_place, env_abi);
}

pub fn prepend_env_ptr_to_sig<'tcx>(
    tcx: vsc_middle::ty::TyCtxt<'tcx>,
    sig: PolyFnSig<'tcx>,
) -> PolyFnSig<'tcx> {
    let env_ptr = tcx.mk_ty(TyKind::RawPtr(tcx.types.u8, vsc_ast::Mutability::Not));
    let mut io = Vec::with_capacity(sig.value.inputs_and_output.len() + 1);
    io.push(env_ptr);
    io.extend_from_slice(sig.value.inputs_and_output);
    Binder::dummy(FnSig {
        inputs_and_output: tcx.mk_type_list(&io),
        c_variadic: sig.value.c_variadic,
        safety: sig.value.safety,
        abi: sig.value.abi,
    })
}

pub fn unpack_tuple_operand<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    tuple: OperandRef<'tcx, ObsVal>,
) -> Vec<OperandRef<'tcx, ObsVal>> {
    let count = tuple.layout.fields.count();
    if count == 0 || tuple.layout.is_zst() {
        return (0..count)
            .map(|i| OperandRef {
                val: OperandValue::ZeroSized,
                layout: tuple.layout.field(&bx.cx.layout_cx, i),
            })
            .collect();
    }
    let tmp = match tuple.val {
        OperandValue::Ref(p) => PlaceRef {
            val: p,
            layout: tuple.layout,
        },
        _ => {
            let alloc = bx.alloca_layout(tuple.layout, "tuple_unpack");
            bx.store_operand(tuple.val, alloc);
            alloc
        }
    };
    (0..count)
        .map(|i| {
            let off = tuple.layout.fields.offset(i);
            let flayout = tuple.layout.field(&bx.cx.layout_cx, i);
            let ptr = bx.ptradd(tmp.val.llval, off.bytes());
            bx.load_operand(PlaceRef {
                val: PlaceValue::new_sized(ptr, align_for_offset(tmp.val.align, off)),
                layout: flayout,
            })
        })
        .collect()
}

fn operand_to_immediate<'a, 'tcx>(
    bx: &Builder<'a, 'tcx>,
    op: OperandRef<'tcx, ObsVal>,
) -> ObsVal {
    match op.val {
        OperandValue::Immediate(v) => v,
        OperandValue::Ref(p) => {
            let loaded = bx.load_operand(PlaceRef {
                val: p,
                layout: op.layout,
            });
            match loaded.val {
                OperandValue::Immediate(v) => v,
                _ => bx.cx.const_undef(bx.cx.immediate_obs_type(op.layout)),
            }
        }
        OperandValue::ZeroSized => bx.cx.const_undef(bx.cx.immediate_obs_type(op.layout)),
        OperandValue::Pair(a, b) => {
            let _ = (a, b);
            panic!(
                "unexpected Pair for PassMode::Direct argument `{}`",
                op.layout.ty
            );
        }
    }
}
