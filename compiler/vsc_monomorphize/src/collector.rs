//! Reachability-based monomorphization collector (`rustc_monomorphize::collector`).

use std::collections::VecDeque;

use vsc_data_structures::FxHashSet;
use vsc_hir::LangItem;
use vsc_hir::def::DefKind;
use vsc_middle::middle::codegen_fn_attrs::CodegenFnAttrFlags;
use vsc_middle::mir::*;
use vsc_middle::mono::MonoItem;
use vsc_middle::ty::{AdtKind, Instance, InstanceKind, Ty, TyCtxt, TyKind};
use vsc_mir_dataflow::place_ty;
use vsc_session::gpu_target::GpuTarget;
use vsc_session::config::CrateType;

thread_local! {
    /// Collecting a device module: panics trap there, so the collection
    /// stops at `core`'s panic entry points (`TyCtxt::is_panic_entry`).
    static DEVICE: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    /// When collecting a device module, the target it is built for, which
    /// `gpuTargetIn` branches fold against. `None` during host collection.
    static DEVICE_TARGET: std::cell::Cell<Option<GpuTarget>> = const { std::cell::Cell::new(None) };
}

/// Whether `def` is a GPU entry point: a `kernel func`, or a vertex or
/// fragment stage.
pub fn is_gpu_entry(tcx: TyCtxt<'_>, def_id: vsc_span::def_id::DefId) -> bool {
    let flags = tcx.codegen_fn_attrs(def_id).flags;
    flags.contains(CodegenFnAttrFlags::GPU_KERNEL)
        || flags.contains(CodegenFnAttrFlags::GPU_VERTEX)
        || flags.contains(CodegenFnAttrFlags::GPU_FRAGMENT)
}

/// Everything a device module for `target` (a GPU's, or the CPU
/// fallback's) needs: `kernels` and what they reach there.
pub fn collect_device_mono_items_for_backend<'tcx>(
    tcx: TyCtxt<'tcx>,
    kernels: &[Instance<'tcx>],
    target: GpuTarget,
) -> FxHashSet<MonoItem<'tcx>> {
    DEVICE.with(|d| d.set(true));
    DEVICE_TARGET.with(|c| c.set(Some(target)));
    let mut visited = FxHashSet::default();
    let mut worklist = VecDeque::new();
    for &k in kernels {
        enqueue(tcx, MonoItem::Fn(k), &mut visited, &mut worklist);
    }
    drain(tcx, &mut visited, &mut worklist);
    DEVICE_TARGET.with(|c| c.set(None));
    DEVICE.with(|d| d.set(false));
    visited
}

/// Collects every reachable [`MonoItem`] starting from the crate entry point,
/// exported / `@used` symbols, and (when building libraries) public items.
///
/// Building for a CPU, a `kernel func` isn't a root: it runs on a GPU, and
/// goes into the device modules instead (`collect_device_mono_items`).
pub fn collect_crate_mono_items<'tcx>(tcx: TyCtxt<'tcx>) -> FxHashSet<MonoItem<'tcx>> {
    let mut visited = FxHashSet::default();
    let mut worklist = VecDeque::new();
    let host = crate::device_check::is_host_target(tcx);
    // Building for a GPU, the whole crate is device code.
    DEVICE.with(|d| d.set(!host));

    if let Some((entry_def, _)) = tcx.entry_fn(()) {
        enqueue(tcx, MonoItem::Fn(Instance::mono(tcx, entry_def)), &mut visited, &mut worklist);
        if let Some(start) = tcx.entry_start_instance() {
            enqueue(tcx, MonoItem::Fn(start), &mut visited, &mut worklist);
        } else if let Some(local) = entry_def.as_local()
            && matches!(
                tcx.hir_node(local),
                Some(vsc_middle::hir::map::Node::Item(vsc_hir::Item {
                    kind: vsc_hir::ItemKind::Fn { sig, .. },
                    ..
                })) if sig.header.is_async
            )
            && let Some(block_on_def) = tcx.lang_items().get(LangItem::BlockOn)
        {
            let ret_ty = tcx.fn_sig(entry_def).skip_binder().output();
            let fut_ty = tcx.reveal_opaque(tcx.erase_regions(ret_ty));
            let args = tcx.mk_args(&[vsc_middle::ty::GenericArg::Type(fut_ty)]);
            let inst = Instance::try_resolve(tcx, block_on_def, args)
                .unwrap_or_else(|| Instance::new_raw(block_on_def, args));
            enqueue(tcx, MonoItem::Fn(inst), &mut visited, &mut worklist);
        }
    }

    let is_library = tcx.options.crate_types.iter().any(|ct| {
        matches!(ct, CrateType::Lib | CrateType::Dylib | CrateType::Cdylib | CrateType::Staticlib)
    });

    for (local, info) in tcx.defs.iter_enumerated() {
        let def_id = local.to_def_id();
        let attrs = tcx.codegen_fn_attrs(def_id);
        if attrs.flags.contains(CodegenFnAttrFlags::FOREIGN_ITEM) {
            continue;
        }
        let is_exported = attrs.contains_extern_indicator() || attrs.used();
        if host && matches!(info.kind, DefKind::Fn) && is_gpu_entry(tcx, def_id) {
            continue;
        }
        // A library's own functions are roots; its dependencies' are code
        // generated only where the library uses them.
        let is_pub_non_generic =
            is_library && matches!(info.kind, DefKind::Fn | DefKind::AssocFn) && !tcx.is_dependency_def(local);

        if is_exported || is_pub_non_generic {
            match info.kind {
                DefKind::Fn | DefKind::AssocFn => {
                    if !InstanceKind::Item(def_id).requires_monomorphization(tcx) {
                        enqueue(
                            tcx,
                            MonoItem::Fn(Instance::mono(tcx, def_id)),
                            &mut visited,
                            &mut worklist,
                        );
                    }
                }
                DefKind::Static { .. } => {
                    if is_exported {
                        enqueue(tcx, MonoItem::Static(def_id), &mut visited, &mut worklist);
                    }
                }
                _ => {}
            }
        }
    }

    drain(tcx, &mut visited, &mut worklist);
    DEVICE.with(|d| d.set(false));
    visited
}

/// Collects what each item on the worklist reaches.
fn drain<'tcx>(tcx: TyCtxt<'tcx>, visited: &mut FxHashSet<MonoItem<'tcx>>, worklist: &mut VecDeque<MonoItem<'tcx>>) {
    while let Some(item) = worklist.pop_front() {
        match item {
            MonoItem::Fn(instance) => {
                collect_instance(tcx, instance, visited, worklist);
            }
            MonoItem::Static(def_id) => {
                if tcx.has_body(def_id) {
                    collect_body(
                        tcx,
                        Instance::mono(tcx, def_id),
                        tcx.optimized_mir(def_id),
                        visited,
                        worklist,
                    );
                }
            }
            MonoItem::GlobalAsm(..) => {}
        }
    }
}

fn should_skip_fn(tcx: TyCtxt<'_>, inst: Instance<'_>) -> bool {
    match inst.def {
        InstanceKind::Intrinsic(_) | InstanceKind::Virtual(..) => true,
        InstanceKind::DropGlue(_, None) => true,
        InstanceKind::Item(def_id) => tcx
            .codegen_fn_attrs(def_id)
            .flags
            .contains(CodegenFnAttrFlags::FOREIGN_ITEM),
        _ => false,
    }
}

fn enqueue<'tcx>(
    tcx: TyCtxt<'tcx>,
    item: MonoItem<'tcx>,
    visited: &mut FxHashSet<MonoItem<'tcx>>,
    worklist: &mut VecDeque<MonoItem<'tcx>>,
) {
    if let MonoItem::Fn(inst) = item {
        let device = DEVICE.with(|d| d.get());
        if should_skip_fn(tcx, inst)
            || (device && tcx.is_panic_entry(inst.def_id()))
            // A kernel named in host code (`saxpy.launchBlocking(...)`) is
            // device code: the host module never calls it.
            || (!device
                && matches!(inst.def, InstanceKind::Item(_) | InstanceKind::ReifyShim(_))
                && is_gpu_entry(tcx, inst.def_id())
                && crate::device_check::is_host_target(tcx))
        {
            return;
        }
    }
    if let MonoItem::Static(def_id) = item
        && tcx.codegen_fn_attrs(def_id).flags.contains(CodegenFnAttrFlags::FOREIGN_ITEM)
    {
        return;
    }
    if visited.insert(item) {
        worklist.push_back(item);
    }
}

fn collect_instance<'tcx>(
    tcx: TyCtxt<'tcx>,
    instance: Instance<'tcx>,
    visited: &mut FxHashSet<MonoItem<'tcx>>,
    worklist: &mut VecDeque<MonoItem<'tcx>>,
) {
    match instance.def {
        InstanceKind::DropGlue(_, Some(ty)) => {
            collect_drop_glue(tcx, ty, visited, worklist);
        }
        InstanceKind::ClosureOnceShim { closure, .. } => {
            let closure_inst = Instance::new_raw(closure, instance.args);
            enqueue(tcx, MonoItem::Fn(closure_inst), visited, worklist);
            // The shim drops the environment after the call.
            let closure_ty = tcx.mk_ty(TyKind::Closure(closure, instance.args));
            if tcx.needs_drop_raw(closure_ty) {
                enqueue(
                    tcx,
                    MonoItem::Fn(Instance::resolve_drop_in_place(tcx, closure_ty)),
                    visited,
                    worklist,
                );
            }
        }
        InstanceKind::AsyncBoxShim(method) => {
            // The method itself, and `boxFuture` for its future.
            if let Some(target) = Instance::try_resolve(tcx, method, instance.args) {
                enqueue(tcx, MonoItem::Fn(target), visited, worklist);
            }
            if let Some(box_future) = tcx.lang_items().get(LangItem::BoxFuture) {
                let fut = instance.async_shim_future(tcx);
                let inst = Instance::new_raw(box_future, tcx.mk_args(&[vsc_middle::ty::GenericArg::Type(fut)]));
                enqueue(tcx, MonoItem::Fn(inst), visited, worklist);
            }
        }
        InstanceKind::Item(def_id)
        | InstanceKind::FnPtrShim(def_id, _)
        | InstanceKind::ReifyShim(def_id)
        | InstanceKind::VTableShim(def_id) => {
            if tcx.has_body(def_id)
                || def_id.as_local().is_some_and(|l| matches!(tcx.defs[l].kind, DefKind::Closure | DefKind::Coroutine))
            {
                let body = tcx.optimized_mir(def_id);
                collect_body(tcx, instance, body, visited, worklist);
            }
        }
        InstanceKind::DropGlue(_, None)
        | InstanceKind::Intrinsic(_)
        | InstanceKind::Virtual(..) => {}
    }
}

fn normalize_drop_ty<'tcx>(tcx: TyCtxt<'tcx>, ty: Ty<'tcx>) -> Ty<'tcx> {
    let ty = tcx.reveal_opaque(tcx.erase_regions(ty));
    tcx.layout_of(ty).map(|l| l.ty).unwrap_or(ty)
}

fn collect_drop_glue<'tcx>(
    tcx: TyCtxt<'tcx>,
    ty: Ty<'tcx>,
    visited: &mut FxHashSet<MonoItem<'tcx>>,
    worklist: &mut VecDeque<MonoItem<'tcx>>,
) {
    let ty = normalize_drop_ty(tcx, ty);
    match *ty.kind() {
        TyKind::Adt(adt, args) => {
            if tcx.is_lang_item(adt.did(), LangItem::Class) && args.len() == 1 {
                let inner_ty = args[0].expect_ty();
                if let TyKind::Adt(inner_adt, inner_args) = *inner_ty.kind() {
                    if let Some(dtor) = inner_adt.destructor(tcx) {
                        let dtor_inst = Instance::try_resolve(tcx, dtor, inner_args)
                            .unwrap_or_else(|| Instance::new_raw(dtor, inner_args));
                        enqueue(tcx, MonoItem::Fn(dtor_inst), visited, worklist);
                    }
                    for field in &inner_adt.non_enum_variant().fields {
                        let fty = normalize_drop_ty(tcx, field.ty(tcx, inner_args));
                        if tcx.needs_drop_raw(fty) {
                            enqueue(
                                tcx,
                                MonoItem::Fn(Instance::resolve_drop_in_place(tcx, fty)),
                                visited,
                                worklist,
                            );
                        }
                    }
                }
                return;
            }
            if tcx.is_lang_item(adt.did(), LangItem::ManuallyDrop)
                || tcx.is_lang_item(adt.did(), LangItem::PhantomData)
                || adt.kind() == AdtKind::Union
            {
                return;
            }
            if let Some(dtor) = adt.destructor(tcx) {
                let dtor_inst = Instance::try_resolve(tcx, dtor, args)
                    .unwrap_or_else(|| Instance::new_raw(dtor, args));
                enqueue(tcx, MonoItem::Fn(dtor_inst), visited, worklist);
            }
            for variant in adt.variants() {
                for field in &variant.fields {
                    let fty = normalize_drop_ty(tcx, field.ty(tcx, args));
                    if tcx.needs_drop_raw(fty) {
                        enqueue(
                            tcx,
                            MonoItem::Fn(Instance::resolve_drop_in_place(tcx, fty)),
                            visited,
                            worklist,
                        );
                    }
                }
            }
        }
        TyKind::Tuple(elems) => {
            for &e in elems {
                let e = normalize_drop_ty(tcx, e);
                if tcx.needs_drop_raw(e) {
                    enqueue(
                        tcx,
                        MonoItem::Fn(Instance::resolve_drop_in_place(tcx, e)),
                        visited,
                        worklist,
                    );
                }
            }
        }
        TyKind::Array(elem, _) | TyKind::Slice(elem) => {
            let elem = normalize_drop_ty(tcx, elem);
            if tcx.needs_drop_raw(elem) {
                enqueue(
                    tcx,
                    MonoItem::Fn(Instance::resolve_drop_in_place(tcx, elem)),
                    visited,
                    worklist,
                );
            }
        }
        TyKind::Closure(def_id, args) => {
            for &upvar in tcx.closure_upvars(def_id) {
                let uty = normalize_drop_ty(tcx, tcx.instantiate(upvar, args));
                if tcx.needs_drop_raw(uty) {
                    enqueue(
                        tcx,
                        MonoItem::Fn(Instance::resolve_drop_in_place(tcx, uty)),
                        visited,
                        worklist,
                    );
                }
            }
        }
        TyKind::Coroutine(def_id, args) => {
            let parent_args = if args.len() > 1 { &args[..args.len() - 1] } else { &[] };
            let coro = tcx.coroutine_layout(def_id);
            for vfields in &coro.variant_fields {
                for &raw_ty in vfields {
                    let fty = normalize_drop_ty(tcx, tcx.instantiate(raw_ty, parent_args));
                    if tcx.needs_drop_raw(fty) {
                        enqueue(
                            tcx,
                            MonoItem::Fn(Instance::resolve_drop_in_place(tcx, fty)),
                            visited,
                            worklist,
                        );
                    }
                }
            }
        }
        TyKind::Opaque(..) => {
            let revealed = tcx.reveal_opaque(ty);
            if revealed != ty {
                collect_drop_glue(tcx, revealed, visited, worklist);
            }
        }
        _ => {}
    }
}

fn collect_body<'tcx>(
    tcx: TyCtxt<'tcx>,
    instance: Instance<'tcx>,
    body: &Body<'tcx>,
    visited: &mut FxHashSet<MonoItem<'tcx>>,
    worklist: &mut VecDeque<MonoItem<'tcx>>,
) {
    let reach = DEVICE_TARGET
        .with(|c| c.get())
        .map(|target| crate::device_check::gpu_backend_reach(tcx, body, Some(target)));
    for (bb, data) in body.basic_blocks.iter_enumerated() {
        if let Some(ref r) = reach
            && !r.reachable[bb.as_usize()]
        {
            continue;
        }
        for stmt in &data.statements {
            if let StatementKind::Assign(box_pair) = &stmt.kind {
                let (_, rv) = &**box_pair;
                visit_rvalue(tcx, instance, body, rv, visited, worklist);
            }
        }
        let term = data.terminator();
        match &term.kind {
            TerminatorKind::Call { func, args, .. } => {
                visit_operand(tcx, instance, func, visited, worklist);
                let raw_func_ty = match func {
                    Operand::Copy(p) | Operand::Move(p) => place_ty(tcx, body, p),
                    Operand::Constant(c) => c.ty,
                };
                let mono_func_ty = instance.instantiate_ty(tcx, raw_func_ty);
                if let TyKind::FnDef(callee_def, callee_args) = *mono_func_ty.kind() {
                    // Host code launches a kernel; it can't call one.
                    if !DEVICE.with(|d| d.get()) && is_gpu_entry(tcx, callee_def) {
                        let name = tcx.item_name(callee_def);
                        tcx.dcx()
                            .struct_span_err(term.span, format!("`{name}` is a `kernel func`, which runs on a GPU: it can't be called from host code"))
                            .with_help(format!("launch it: `{name}.launchBlocking(threads, (arguments))`"))
                            .emit();
                    }
                    if let Some(callee_inst) = Instance::try_resolve(tcx, callee_def, callee_args) {
                        enqueue(tcx, MonoItem::Fn(callee_inst), visited, worklist);
                    }
                } else if let TyKind::Closure(c_def, c_args) = *mono_func_ty.kind() {
                    enqueue(
                        tcx,
                        MonoItem::Fn(Instance::new_raw(c_def, c_args)),
                        visited,
                        worklist,
                    );
                }
                for a in args {
                    visit_operand(tcx, instance, a, visited, worklist);
                }
            }
            TerminatorKind::Drop { place, .. } => {
                let raw_ty = place_ty(tcx, body, place);
                let mono_ty = normalize_drop_ty(tcx, instance.instantiate_ty(tcx, raw_ty));
                if tcx.needs_drop_raw(mono_ty) {
                    let glue = Instance::resolve_drop_in_place(tcx, mono_ty);
                    enqueue(tcx, MonoItem::Fn(glue), visited, worklist);
                }
            }
            TerminatorKind::SwitchInt { discr, .. } => {
                visit_operand(tcx, instance, discr, visited, worklist);
            }
            TerminatorKind::Assert { cond, msg, .. } => {
                visit_operand(tcx, instance, cond, visited, worklist);
                // A failed check calls one of `core`'s panic functions (as
                // Rust's `panic_bounds_check` and `panic_const_*`), when
                // there is a panic handler to reach.
                let li = tcx.lang_items();
                if li.get(LangItem::PanicImpl).is_some() {
                    let item = match &**msg {
                        vsc_middle::mir::AssertKind::BoundsCheck { .. } => LangItem::PanicBoundsCheck,
                        _ => LangItem::Panic,
                    };
                    if let Some(def) = li.get(item) {
                        enqueue(tcx, MonoItem::Fn(Instance::mono(tcx, def)), visited, worklist);
                    }
                }
            }
            TerminatorKind::InlineAsm { operands, .. } => {
                for op in operands {
                    visit_operand(tcx, instance, op, visited, worklist);
                }
            }
            TerminatorKind::Yield { value, .. } => {
                visit_operand(tcx, instance, value, visited, worklist);
            }
            TerminatorKind::Goto { .. }
            | TerminatorKind::Return
            | TerminatorKind::Unreachable => {}
        }
    }
}

fn visit_rvalue<'tcx>(
    tcx: TyCtxt<'tcx>,
    instance: Instance<'tcx>,
    body: &Body<'tcx>,
    rv: &Rvalue<'tcx>,
    visited: &mut FxHashSet<MonoItem<'tcx>>,
    worklist: &mut VecDeque<MonoItem<'tcx>>,
) {
    match rv {
        Rvalue::Use(op)
        | Rvalue::Repeat(op, _)
        | Rvalue::UnaryOp(_, op)
        | Rvalue::ClassNew(op) => visit_operand(tcx, instance, op, visited, worklist),
        Rvalue::Cast(kind, op, dst_ty) => {
            visit_operand(tcx, instance, op, visited, worklist);
            // A function pointer to a `@trackCaller` function points at a
            // shim that supplies the location (Rust's `ReifyShim`).
            if matches!(kind, CastKind::PointerCoercion(vsc_middle::thir::PointerCoercion::ReifyFnPointer))
                && let Operand::Constant(c) = op
                && let TyKind::FnDef(def_id, args) = *instance.instantiate_ty(tcx, c.ty).kind()
                && let Some(resolved) = Instance::try_resolve(tcx, def_id, args)
                && resolved.def.requires_caller_location(tcx)
            {
                let shim = Instance { def: InstanceKind::ReifyShim(resolved.def_id()), args: resolved.args };
                enqueue(tcx, MonoItem::Fn(shim), visited, worklist);
            }
            // Unsizing a concrete type to `dyn Trait` requires the concrete
            // drop glue and every object-safe vtable method to be monomorphized.
            if matches!(kind, CastKind::PointerCoercion(vsc_middle::thir::PointerCoercion::Unsize)) {
                let raw_src_ty = match op {
                    Operand::Copy(p) | Operand::Move(p) => place_ty(tcx, body, p),
                    Operand::Constant(c) => c.ty,
                };
                let mono_src_ty = instance.instantiate_ty(tcx, raw_src_ty);
                let mono_dst_ty = instance.instantiate_ty(tcx, *dst_ty);
                if let Some((concrete_ty, unsized_ty)) =
                    vsc_middle::ty::unwrap_unsizing_types(tcx, mono_src_ty, mono_dst_ty)
                    && let TyKind::Dynamic(preds, _) = *unsized_ty.kind()
                    // Dropping auto traits from a trait object keeps its vtable.
                    && !matches!(concrete_ty.kind(), TyKind::Dynamic(..))
                {
                    if tcx.needs_drop_raw(concrete_ty) {
                        let glue = Instance::resolve_drop_in_place(tcx, concrete_ty);
                        enqueue(tcx, MonoItem::Fn(glue), visited, worklist);
                    }
                    if let Some((principal_def, principal_args)) =
                        vsc_middle::ty::principal_trait(tcx, preds)
                    {
                        for (method_def, method_trait_args) in vsc_middle::ty::vtable_methods(
                            tcx,
                            principal_def,
                            principal_args,
                            concrete_ty,
                        ) {
                            let entry = Instance::vtable_entry(tcx, method_def, method_trait_args);
                            if !matches!(entry.def, InstanceKind::Item(_)) {
                                enqueue(tcx, MonoItem::Fn(entry), visited, worklist);
                            }
                            if let Some(resolved) =
                                Instance::try_resolve(tcx, method_def, method_trait_args)
                            {
                                enqueue(tcx, MonoItem::Fn(resolved), visited, worklist);
                            }
                        }
                    }
                }
            }
        }
        Rvalue::BinaryOp(_, ops) | Rvalue::CheckedBinaryOp(_, ops) => {
            visit_operand(tcx, instance, &ops.0, visited, worklist);
            visit_operand(tcx, instance, &ops.1, visited, worklist);
        }
        Rvalue::Aggregate(kind, ops) => {
            if let AggregateKind::Closure(c_def, c_args) = &**kind {
                let mono_args = instance.instantiate_args(tcx, c_args);
                enqueue(tcx, MonoItem::Fn(Instance::new_raw(*c_def, mono_args)), visited, worklist);
            } else if let AggregateKind::Coroutine(c_def, c_args) = &**kind {
                let mono_args = instance.instantiate_args(tcx, c_args);
                let parent_args = if mono_args.len() > 1 { &mono_args[..mono_args.len() - 1] } else { &[] };
                enqueue(tcx, MonoItem::Fn(Instance::new_raw(*c_def, tcx.mk_args(parent_args))), visited, worklist);
            }
            for op in ops {
                visit_operand(tcx, instance, op, visited, worklist);
            }
        }
        Rvalue::Ref(..) | Rvalue::RawPtr(..) | Rvalue::Len(_) | Rvalue::Discriminant(_) => {}
    }
}

fn visit_operand<'tcx>(
    tcx: TyCtxt<'tcx>,
    instance: Instance<'tcx>,
    op: &Operand<'tcx>,
    visited: &mut FxHashSet<MonoItem<'tcx>>,
    worklist: &mut VecDeque<MonoItem<'tcx>>,
) {
    let Operand::Constant(c) = op else {
        return;
    };
    let mono_ty = instance.instantiate_ty(tcx, c.ty);
    if let TyKind::FnDef(def_id, args) = *mono_ty.kind()
        && let Some(resolved) = Instance::try_resolve(tcx, def_id, args)
    {
        enqueue(tcx, MonoItem::Fn(resolved), visited, worklist);
    }
    if let ConstValue::StaticRef(static_def) = c.value {
        enqueue(tcx, MonoItem::Static(static_def), visited, worklist);
    }
    if let ConstValue::Promoted(p) = c.value {
        for s in p.0.basic_blocks.iter().flat_map(|b| &b.statements) {
            if let StatementKind::Assign(a) = &s.kind {
                visit_rvalue(tcx, instance, p.0, &a.1, visited, worklist);
            }
        }
    }
}
