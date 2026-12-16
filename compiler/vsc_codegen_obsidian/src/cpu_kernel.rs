//! Host CPU fallback compilation for `kernel func`s (`proposed_vertex_gpu.md` §6.5).
//!
//! Compiles every kernel instance in a host program into a host-target
//! obsidian module linked into the same executable:
//!
//! - Kernels without barriers or subgroup collectives run as a direct
//!   per-thread function (`cpuFrameSize == 0`), called in a tight loop over
//!   the workgroup's threads.
//! - Kernels with `gpu.barrier()` or `gpu/subgroup` operations place their
//!   MIR locals in a per-thread frame (`cpuFrameSize > 0`) and yield at each
//!   barrier/subgroup call, returning the next basic block index (`-1` on
//!   return). The CPU runtime loops over all threads in the workgroup between
//!   yields (POCL work-item loops with 32-lane subgroups).
//! - Under `-Z gpu-check`, non-stack loads and stores through references/slices
//!   and `group var`s are instrumented with shadow-memory race checks.

use obsidian::ir;
use vsc_abi::Align;
use vsc_codegen_ssa::ModuleCodegen;
use vsc_codegen_ssa::mir::{OperandRef, OperandValue, PlaceRef};
use vsc_hir::LangItem;
use vsc_middle::middle::codegen_fn_attrs::Linkage;
use vsc_middle::mir::{Body, Operand, Place, PlaceElem, Rvalue, StatementKind, TerminatorKind};
use vsc_middle::mono::{MonoItem, MonoItemData, Visibility};
use vsc_middle::ty::{FloatTy, Instance, IntTy, Ty, TyCtxt, TyKind, UintTy};
use vsc_target::callconv::PassMode;

use crate::builder::Builder;
use crate::common::obsidian_target_for_spec;
use crate::context::{CodegenCx, OwnedObsModule};
use crate::mono_item::codegen_mono_item;
use crate::value::ObsVal;

/// Exported C symbol name for the CPU fallback entry point of kernel `inst`.
pub fn cpu_entry_symbol<'tcx>(tcx: TyCtxt<'tcx>, inst: Instance<'tcx>) -> String {
    format!("__vertex_gpu_cpu_{}", tcx.symbol_name(inst).name)
}

/// Per-kernel metadata produced by CPU fallback lowering.
#[derive(Clone, Copy, Debug, Default)]
pub struct CpuKernelMeta {
    /// Aligned byte size of the per-thread MIR local frame (0 = fast path).
    pub frame_size: u64,
    /// Total byte size of `group var` slots for one workgroup.
    pub group_bytes: u64,
}

/// Lowers `kernels` and all helpers they reach into one host-target module.
/// Updates `panic_sites` in place so CPU and GPU share one panic site table.
pub fn build_cpu_module<'tcx>(
    tcx: TyCtxt<'tcx>,
    kernels: &[Instance<'tcx>],
    panic_sites: &mut Vec<(String, String)>,
) -> (ModuleCodegen<OwnedObsModule>, std::collections::HashMap<String, CpuKernelMeta>) {
    let items = vsc_monomorphize::collector::collect_device_mono_items_for_backend(tcx, kernels, vsc_session::gpu_target::CPU);
    let mut sorted: Vec<(String, MonoItem<'tcx>)> = items
        .into_iter()
        .map(|item| (item.symbol_name(tcx).name.to_string(), item))
        .collect();
    sorted.sort_by(|a, b| a.0.cmp(&b.0));

    let name = format!("{}.gpu_cpu", tcx.crate_name);
    let target = obsidian_target_for_spec(&tcx.target_spec);
    let mut cx = CodegenCx::new_for_target(tcx, &name, target);
    cx.cpu_kernel_mode = true;
    cx.gpu_target = Some(vsc_session::gpu_target::CPU);
    cx.cpu_check = tcx.options.unstable_opts.gpu_check;
    *cx.gpu_panic_sites.borrow_mut() = panic_sites.clone();

    let helper_data = MonoItemData {
        inlined: false,
        linkage: Linkage::Internal,
        visibility: Visibility::Default,
        size_estimate: 0,
    };

    // Emit statics and non-kernel helpers with internal linkage so they never
    // collide with identical symbols in host CGUs.
    for (_, item) in sorted.iter().filter(|(_, i)| matches!(i, MonoItem::Static(_))) {
        codegen_mono_item(&cx, *item, &helper_data);
    }
    for (_, item) in sorted.iter().filter(|(_, i)| !matches!(i, MonoItem::Static(_))) {
        if let MonoItem::Fn(inst) = item
            && (kernels.contains(inst)
                || tcx.is_lang_item(inst.def_id(), LangItem::GpuGroupZero)
                || classify_step_yield(tcx, inst.def_id()).is_some())
        {
            continue;
        }
        codegen_mono_item(&cx, *item, &helper_data);
    }

    let mut meta_map = std::collections::HashMap::new();
    for &kernel in kernels {
        let meta = codegen_cpu_kernel(&cx, kernel);
        let sym = tcx.symbol_name(kernel).name.to_string();
        meta_map.insert(sym, meta);
    }

    *panic_sites = cx.gpu_panic_sites.borrow().clone();
    let module = ModuleCodegen::new_regular(name, cx.into_module());
    (module, meta_map)
}

/// Subgroup / barrier operation classification for steppable CPU kernels.
#[derive(Clone, Copy, Debug)]
enum StepYield {
    Barrier,
    Subgroup { op: u32, has_lane: bool, is_void: bool },
}

fn classify_step_yield<'tcx>(tcx: TyCtxt<'tcx>, def_id: vsc_span::def_id::DefId) -> Option<StepYield> {
    if let Some(intr) = tcx.intrinsic_name(def_id) {
        return classify_intrinsic_yield(intr.as_str());
    }
    // Check `core/gpu` and `core/gpu/subgroup` public wrappers directly so we
    // don't depend on MIR inlining having run.
    let is_dep = def_id.as_local().is_some_and(|l| tcx.is_dependency_def(l));
    if !is_dep {
        return None;
    }
    let parent = tcx.opt_parent(def_id)?;
    let parent_name = tcx.item_name(parent).as_str();
    let item_name = tcx.item_name(def_id).as_str();
    if parent_name == "gpu" && item_name == "barrier" {
        return Some(StepYield::Barrier);
    }
    if parent_name == "subgroup" {
        return match item_name {
            "sum" => Some(StepYield::Subgroup { op: 1, has_lane: false, is_void: false }),
            "min" => Some(StepYield::Subgroup { op: 2, has_lane: false, is_void: false }),
            "max" => Some(StepYield::Subgroup { op: 3, has_lane: false, is_void: false }),
            "inclusiveSum" => Some(StepYield::Subgroup { op: 4, has_lane: false, is_void: false }),
            "exclusiveSum" => Some(StepYield::Subgroup { op: 5, has_lane: false, is_void: false }),
            "shuffle" => Some(StepYield::Subgroup { op: 6, has_lane: true, is_void: false }),
            "shuffleXor" => Some(StepYield::Subgroup { op: 7, has_lane: true, is_void: false }),
            "shuffleUp" => Some(StepYield::Subgroup { op: 8, has_lane: true, is_void: false }),
            "shuffleDown" => Some(StepYield::Subgroup { op: 9, has_lane: true, is_void: false }),
            "broadcast" => Some(StepYield::Subgroup { op: 10, has_lane: true, is_void: false }),
            "broadcastFirst" => Some(StepYield::Subgroup { op: 11, has_lane: false, is_void: false }),
            "ballot" => Some(StepYield::Subgroup { op: 12, has_lane: false, is_void: false }),
            "any" => Some(StepYield::Subgroup { op: 13, has_lane: false, is_void: false }),
            "all" => Some(StepYield::Subgroup { op: 14, has_lane: false, is_void: false }),
            "barrier" => Some(StepYield::Subgroup { op: 15, has_lane: false, is_void: true }),
            _ => None,
        };
    }
    None
}

fn classify_intrinsic_yield(name: &str) -> Option<StepYield> {
    match name {
        "gpu_barrier" => Some(StepYield::Barrier),
        "gpu_reduce_add" => Some(StepYield::Subgroup { op: 1, has_lane: false, is_void: false }),
        "gpu_reduce_min" => Some(StepYield::Subgroup { op: 2, has_lane: false, is_void: false }),
        "gpu_reduce_max" => Some(StepYield::Subgroup { op: 3, has_lane: false, is_void: false }),
        "gpu_scan_incl_add" => Some(StepYield::Subgroup { op: 4, has_lane: false, is_void: false }),
        "gpu_scan_excl_add" => Some(StepYield::Subgroup { op: 5, has_lane: false, is_void: false }),
        "gpu_shuffle" => Some(StepYield::Subgroup { op: 6, has_lane: true, is_void: false }),
        "gpu_shuffle_xor" => Some(StepYield::Subgroup { op: 7, has_lane: true, is_void: false }),
        "gpu_shuffle_up" => Some(StepYield::Subgroup { op: 8, has_lane: true, is_void: false }),
        "gpu_shuffle_down" => Some(StepYield::Subgroup { op: 9, has_lane: true, is_void: false }),
        "gpu_broadcast" => Some(StepYield::Subgroup { op: 10, has_lane: true, is_void: false }),
        "gpu_broadcast_first" => Some(StepYield::Subgroup { op: 11, has_lane: false, is_void: false }),
        "gpu_ballot" => Some(StepYield::Subgroup { op: 12, has_lane: false, is_void: false }),
        "gpu_any" => Some(StepYield::Subgroup { op: 13, has_lane: false, is_void: false }),
        "gpu_all" => Some(StepYield::Subgroup { op: 14, has_lane: false, is_void: false }),
        "gpu_subgroup_barrier" => Some(StepYield::Subgroup { op: 15, has_lane: false, is_void: true }),
        _ => None,
    }
}

fn subgroup_ty_tag(ty: Ty<'_>) -> u32 {
    match *ty.kind() {
        TyKind::Int(IntTy::I32) => 0,
        TyKind::Uint(UintTy::U32) => 1,
        TyKind::Float(FloatTy::F32) => 2,
        TyKind::Float(FloatTy::F16) => 3,
        TyKind::Float(FloatTy::Bf16) => 4,
        TyKind::Bool => 5,
        _ => 1,
    }
}

fn align_up(v: u64, align: u64) -> u64 {
    let a = align.max(1);
    (v + a - 1) & !(a - 1)
}

fn codegen_cpu_kernel<'tcx>(cx: &CodegenCx<'tcx>, instance: Instance<'tcx>) -> CpuKernelMeta {
    let tcx = cx.tcx;
    let def_id = instance.def_id();
    let body = tcx.optimized_mir(def_id);
    let fn_abi = cx.fn_abi_of_instance(instance);

    cx.cpu_group_bytes.set(0);
    cx.cpu_barrier_id.set(0);

    let reach = vsc_monomorphize::device_check::gpu_backend_reach(tcx, body, Some(vsc_session::gpu_target::CPU));
    // Find all yield points (`gpu.barrier()` / `subgroup.*`) and their resume blocks
    // among blocks reachable on the CPU fallback backend.
    let mut resume_targets: Vec<usize> = Vec::new();
    for (bb, bb_data) in body.basic_blocks.iter_enumerated() {
        if !reach.reachable[bb.as_usize()] {
            continue;
        }
        if let TerminatorKind::Call { func, target: Some(t), .. } = &bb_data.terminator().kind {
            let raw_ty = match func {
                Operand::Copy(p) | Operand::Move(p) => vsc_mir_dataflow::place_ty(tcx, body, p),
                Operand::Constant(c) => c.ty,
            };
            let inst_ty = instance.instantiate_ty(tcx, raw_ty);
            if let TyKind::FnDef(callee_def, _) = *inst_ty.kind()
                && classify_step_yield(tcx, callee_def).is_some()
            {
                let idx = t.as_usize();
                if !resume_targets.contains(&idx) {
                    resume_targets.push(idx);
                }
            }
        }
    }
    let needs_stepping = !resume_targets.is_empty();

    let sym_name = cpu_entry_symbol(tcx, instance);
    let ptr = cx.type_ptr();
    let i32_ty = cx.type_i32();
    let fn_ty = cx.type_func(&[ptr, ptr, i32_ty], i32_ty, false);
    let llfn = cx.declare_raw_fn(&sym_name, ir::CallConv::C, fn_ty);
    cx.set_linkage_and_visibility(llfn, Linkage::External, Visibility::Default);

    let entry_bb = Builder::append_block(cx, llfn, "start");
    let unpack_bb = Builder::append_block(cx, llfn, "unpack");
    let mut block_bbs = Vec::with_capacity(body.basic_blocks.len());
    for idx in 0..body.basic_blocks.len() {
        block_bbs.push(Builder::append_block(cx, llfn, &format!("bb{idx}")));
    }

    let mut bx = Builder::build(cx, llfn, entry_bb);
    let frame_ptr = cx.get_param(llfn, 0);
    let args_ptr = cx.get_param(llfn, 1);
    let resume_bb_val = cx.get_param(llfn, 2);

    // Allocate MIR locals either on the stack (fast path) or inside `frame_ptr`.
    let mut locals: Vec<PlaceRef<'tcx, ObsVal>> = Vec::with_capacity(body.local_decls.len());
    let mut frame_size: u64 = 0;
    if needs_stepping {
        let mut cur: u64 = 0;
        for decl in &body.local_decls {
            let mono_ty = instance.instantiate_ty(tcx, decl.ty);
            let layout = cx.layout_of(mono_ty);
            let off = align_up(cur, layout.align.bytes().max(1));
            let size = layout.size.bytes();
            cur = off + size;
            let p = bx.ptradd(frame_ptr, off);
            locals.push(PlaceRef::new_sized(p, layout));
        }
        frame_size = align_up(cur, 16).max(16);
    } else {
        for (i, decl) in body.local_decls.iter_enumerated() {
            let mono_ty = instance.instantiate_ty(tcx, decl.ty);
            let layout = cx.layout_of(mono_ty);
            let name = format!("_{}", i.as_usize());
            locals.push(bx.alloca_layout(layout, &name));
        }
    }

    // Dispatch on `resume_bb` (`0` = fresh entry; `k` = resume after yield).
    if needs_stepping {
        let done_bb = Builder::append_block(cx, llfn, "invalid_resume");
        let val_64 = bx.intcast(resume_bb_val, cx.type_i64(), false);
        let mut cases = Vec::with_capacity(resume_targets.len() + 1);
        cases.push((0u64, unpack_bb));
        for &t in &resume_targets {
            cases.push((t as u64, block_bbs[t]));
        }
        bx.switch_int(val_64, done_bb, &cases);
        bx.position_at_end(done_bb);
        bx.ret(cx.const_i32(-1));
    } else {
        bx.br(unpack_bb);
    }

    // Unpack `args_ptr: *const *const uint8` into `locals[1..=body.arg_count]`.
    bx.position_at_end(unpack_bb);
    let mut slot: u64 = 0;
    for (arg_abi, &dst) in fn_abi.args.iter().zip(locals[1..=body.arg_count].iter()) {
        match &arg_abi.mode {
            PassMode::Ignore => {}
            PassMode::Pair(_, _) => {
                let p_slot = bx.ptradd(args_ptr, slot * 8);
                let l_slot = bx.ptradd(args_ptr, (slot + 1) * 8);
                let data = bx.load(cx.type_ptr(), p_slot, Align::EIGHT);
                let len = bx.load(cx.type_i64(), l_slot, Align::EIGHT);
                slot += 2;
                bx.store_operand(OperandValue::Pair(data, len), dst);
            }
            PassMode::Direct(_) if matches!(*arg_abi.layout.ty.kind(), TyKind::Ref(..) | TyKind::RawPtr(..)) => {
                let p_slot = bx.ptradd(args_ptr, slot * 8);
                let p = bx.load(cx.type_ptr(), p_slot, Align::EIGHT);
                slot += 1;
                bx.store_operand(OperandValue::Immediate(p), dst);
            }
            _ => {
                let p_slot = bx.ptradd(args_ptr, slot * 8);
                let p = bx.load(cx.type_ptr(), p_slot, Align::EIGHT);
                slot += 1;
                if arg_abi.layout.size.bytes() > 0 {
                    bx.memcpy(dst.val.llval, dst.val.align, p, Align::ONE, arg_abi.layout.size.bytes());
                }
            }
        }
    }
    if !block_bbs.is_empty() {
        bx.br(block_bbs[0]);
    } else {
        bx.ret(cx.const_i32(-1));
    }

    // Lower every basic block of the kernel body.
    for (bb, bb_data) in body.basic_blocks.iter_enumerated() {
        bx.position_at_end(block_bbs[bb.as_usize()]);
        if !reach.reachable[bb.as_usize()] {
            bx.ret(cx.const_i32(-1));
            continue;
        }
        for stmt in &bb_data.statements {
            bx.span.set(stmt.span);
            if cx.cpu_check {
                instrument_statement_accesses(&mut bx, body, &locals, instance, &stmt.kind);
            }
            bx.codegen_statement(body, &locals, instance, &stmt.kind);
        }
        if let Some(live) = reach.folded_switch[bb.as_usize()] {
            bx.br(block_bbs[live.as_usize()]);
            continue;
        }
        let term = bb_data.terminator();
        bx.span.set(match &term.kind {
            TerminatorKind::Call { fn_span, .. } => *fn_span,
            _ => term.span,
        });
        match &term.kind {
            TerminatorKind::Return => {
                bx.ret(cx.const_i32(-1));
            }
            TerminatorKind::Call { func, args, destination, target, .. } => {
                let func_op = bx.codegen_operand(body, &locals, instance, func);
                if let TyKind::FnDef(callee_def, _) = *func_op.layout.ty.kind() {
                    // `group var` zero-fill: CPU runtime already zeroes group
                    // memory once per workgroup, so pass the pointer straight through.
                    if tcx.is_lang_item(callee_def, LangItem::GpuGroupZero) {
                        let arg0 = bx.codegen_operand(body, &locals, instance, &args[0]);
                        let dst = bx.codegen_place(body, &locals, instance, destination);
                        bx.store_operand(arg0.val, dst);
                        if let Some(t) = target {
                            bx.br(block_bbs[t.as_usize()]);
                        } else {
                            bx.ret(cx.const_i32(-1));
                        }
                        continue;
                    }
                    // Yield on `gpu.barrier()` or `gpu/subgroup` collective ops.
                    if let Some(yield_kind) = classify_step_yield(tcx, callee_def) {
                        let bid = cx.cpu_barrier_id.get() + 1;
                        cx.cpu_barrier_id.set(bid);
                        let site_id = cx.register_gpu_panic_site(bx.span.get(), "non-uniform barrier detected at runtime (--gpu-check)");
                        match yield_kind {
                            StepYield::Barrier => {
                                bx.call_cpu_yield_barrier(bid, site_id);
                            }
                            StepYield::Subgroup { op, has_lane, is_void } => {
                                let (ty_tag, val_bits) = if let Some(a0) = args.first() {
                                    let op0 = bx.codegen_operand(body, &locals, instance, a0);
                                    let tag = subgroup_ty_tag(op0.layout.ty);
                                    let bits = operand_to_u64_bits(&mut bx, op0);
                                    (tag, bits)
                                } else {
                                    (0, cx.const_u64(0))
                                };
                                let lane_val = if has_lane && args.len() >= 2 {
                                    let op1 = bx.codegen_operand(body, &locals, instance, &args[1]);
                                    match op1.val {
                                        OperandValue::Immediate(v) => bx.intcast(v, cx.type_i32(), false),
                                        _ => cx.const_u32(0),
                                    }
                                } else {
                                    cx.const_u32(0)
                                };
                                let dst_ptr = if is_void {
                                    cx.const_null(cx.type_ptr())
                                } else {
                                    bx.codegen_place(body, &locals, instance, destination).val.llval
                                };
                                bx.call_cpu_yield_subgroup(bid, site_id, op, ty_tag, val_bits, lane_val, dst_ptr);
                            }
                        }
                        let next_idx = target.map_or(-1i32, |t| t.as_usize() as i32);
                        bx.ret(cx.const_i32(next_idx));
                        continue;
                    }
                }
                if cx.cpu_check {
                    for a in args {
                        instrument_operand_read(&mut bx, body, &locals, instance, a);
                    }
                }
                bx.codegen_terminator(body, &locals, instance, fn_abi, &block_bbs, &term.kind);
            }
            _ => {
                if cx.cpu_check {
                    match &term.kind {
                        TerminatorKind::SwitchInt { discr, .. } => {
                            instrument_operand_read(&mut bx, body, &locals, instance, discr);
                        }
                        TerminatorKind::Assert { cond, .. } => {
                            instrument_operand_read(&mut bx, body, &locals, instance, cond);
                        }
                        _ => {}
                    }
                }
                bx.codegen_terminator(body, &locals, instance, fn_abi, &block_bbs, &term.kind);
            }
        }
    }

    CpuKernelMeta {
        frame_size,
        group_bytes: cx.cpu_group_bytes.get(),
    }
}

fn operand_to_u64_bits<'a, 'tcx>(bx: &mut Builder<'a, 'tcx>, op: OperandRef<'tcx, ObsVal>) -> ObsVal {
    let OperandValue::Immediate(v) = op.val else {
        return bx.cx.const_u64(0);
    };
    let ir_ty = v.as_scalar().ty();
    match ir_ty {
        ir::Type::F32 => {
            let bits32 = bx.bitcast(v, bx.cx.type_i32());
            bx.zext(bits32, bx.cx.type_i64())
        }
        ir::Type::F16 | ir::Type::Bf16 => {
            let bits16 = bx.bitcast(v, bx.cx.type_i16());
            bx.zext(bits16, bx.cx.type_i64())
        }
        ir::Type::I1 | ir::Type::I8 | ir::Type::I16 | ir::Type::I32 => bx.zext(v, bx.cx.type_i64()),
        ir::Type::I64 => v,
        _ => bx.cx.const_u64(0),
    }
}

fn place_has_deref(p: &Place<'_>) -> bool {
    p.projection.iter().any(|e| matches!(e, PlaceElem::Deref))
}

fn instrument_place_access<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    body: &Body<'tcx>,
    locals: &[PlaceRef<'tcx, ObsVal>],
    instance: Instance<'tcx>,
    place: &Place<'tcx>,
    is_write: bool,
) {
    if !place_has_deref(place) {
        return;
    }
    let pref = bx.codegen_place(body, locals, instance, place);
    let size = pref.layout.size.bytes();
    if size == 0 {
        return;
    }
    let msg = if is_write {
        "data race detected on GPU memory write (--gpu-check)"
    } else {
        "data race detected on GPU memory read (--gpu-check)"
    };
    let site_id = bx.cx.register_gpu_panic_site(bx.span.get(), msg);
    bx.call_cpu_race_check(pref.val.llval, size, site_id, is_write);
}

fn instrument_operand_read<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    body: &Body<'tcx>,
    locals: &[PlaceRef<'tcx, ObsVal>],
    instance: Instance<'tcx>,
    op: &Operand<'tcx>,
) {
    if let Operand::Copy(p) | Operand::Move(p) = op {
        instrument_place_access(bx, body, locals, instance, p, false);
    }
}

fn instrument_statement_accesses<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    body: &Body<'tcx>,
    locals: &[PlaceRef<'tcx, ObsVal>],
    instance: Instance<'tcx>,
    kind: &StatementKind<'tcx>,
) {
    let StatementKind::Assign(pair) = kind else { return };
    let (lhs, rhs) = &**pair;
    match rhs {
        Rvalue::Use(op) | Rvalue::Repeat(op, _) | Rvalue::UnaryOp(_, op) | Rvalue::ClassNew(op) | Rvalue::Cast(_, op, _) => {
            instrument_operand_read(bx, body, locals, instance, op);
        }
        Rvalue::BinaryOp(_, ops) | Rvalue::CheckedBinaryOp(_, ops) => {
            instrument_operand_read(bx, body, locals, instance, &ops.0);
            instrument_operand_read(bx, body, locals, instance, &ops.1);
        }
        Rvalue::Aggregate(_, ops) => {
            for op in ops {
                instrument_operand_read(bx, body, locals, instance, op);
            }
        }
        Rvalue::Discriminant(p) => {
            instrument_place_access(bx, body, locals, instance, p, false);
        }
        Rvalue::Ref(..) | Rvalue::RawPtr(..) | Rvalue::Len(_) => {}
    }
    instrument_place_access(bx, body, locals, instance, lhs, true);
}

/// Query IDs matching `library/std/src/rt/gpu/cpu.vs`.
pub fn cpu_query_id(name: &str) -> Option<u32> {
    Some(match name {
        "gpu_thread_id_x" => 0,
        "gpu_thread_id_y" => 1,
        "gpu_thread_id_z" => 2,
        "gpu_local_id_x" => 3,
        "gpu_local_id_y" => 4,
        "gpu_local_id_z" => 5,
        "gpu_group_id_x" => 6,
        "gpu_group_id_y" => 7,
        "gpu_group_id_z" => 8,
        "gpu_group_size_x" => 9,
        "gpu_group_size_y" => 10,
        "gpu_group_size_z" => 11,
        "gpu_grid_groups_x" => 12,
        "gpu_grid_groups_y" => 13,
        "gpu_grid_groups_z" => 14,
        "gpu_grid_size_x" => 15,
        "gpu_grid_size_y" => 16,
        "gpu_grid_size_z" => 17,
        "gpu_local_index" => 18,
        "gpu_lane_id" => 19,
        "gpu_subgroup_id" => 20,
        "gpu_subgroup_size" => 21,
        "gpu_subgroups" => 22,
        _ => return None,
    })
}

impl<'a, 'tcx> Builder<'a, 'tcx> {
    pub fn call_cpu_query(&mut self, query_id: u32) -> ObsVal {
        let i32_ty = self.cx.type_i32();
        let fn_ty = self.cx.type_func(&[i32_ty], i32_ty, false);
        let callee = self.cx.declare_raw_fn("__vertex_gpu_cpu_query", ir::CallConv::C, fn_ty);
        let mut args = [self.cx.const_u32(query_id)];
        self.call_raw(fn_ty, callee, &mut args)
    }

    pub fn call_cpu_group_mem(&mut self, offset: u64) -> ObsVal {
        let i64_ty = self.cx.type_i64();
        let ptr_ty = self.cx.type_ptr();
        let fn_ty = self.cx.type_func(&[i64_ty], ptr_ty, false);
        let callee = self.cx.declare_raw_fn("__vertex_gpu_cpu_group_mem", ir::CallConv::C, fn_ty);
        let mut args = [self.cx.const_u64(offset)];
        self.call_raw(fn_ty, callee, &mut args)
    }

    pub fn call_cpu_panic(&mut self, msg: &str) {
        let site_id = self.cx.register_gpu_panic_site(self.span.get(), msg);
        let i32_ty = self.cx.type_i32();
        let fn_ty = self.cx.type_func(&[i32_ty], self.cx.type_void(), false);
        let callee = self.cx.declare_raw_fn("__vertex_gpu_cpu_panic", ir::CallConv::C, fn_ty);
        let mut args = [self.cx.const_u32(site_id)];
        self.call_raw(fn_ty, callee, &mut args);
        self.unreachable();
    }

    pub fn call_cpu_yield_barrier(&mut self, barrier_id: u32, site_id: u32) {
        let i32_ty = self.cx.type_i32();
        let fn_ty = self.cx.type_func(&[i32_ty, i32_ty], self.cx.type_void(), false);
        let callee = self.cx.declare_raw_fn("__vertex_gpu_cpu_yield_barrier", ir::CallConv::C, fn_ty);
        let mut args = [self.cx.const_u32(barrier_id), self.cx.const_u32(site_id)];
        self.call_raw(fn_ty, callee, &mut args);
    }

    #[allow(clippy::too_many_arguments)]
    pub fn call_cpu_yield_subgroup(
        &mut self,
        barrier_id: u32,
        site_id: u32,
        op: u32,
        ty_tag: u32,
        val_bits: ObsVal,
        lane: ObsVal,
        dst_ptr: ObsVal,
    ) {
        let i32_ty = self.cx.type_i32();
        let i64_ty = self.cx.type_i64();
        let ptr_ty = self.cx.type_ptr();
        let fn_ty = self.cx.type_func(
            &[i32_ty, i32_ty, i32_ty, i32_ty, i64_ty, i32_ty, ptr_ty],
            self.cx.type_void(),
            false,
        );
        let callee = self.cx.declare_raw_fn("__vertex_gpu_cpu_yield_subgroup", ir::CallConv::C, fn_ty);
        let mut args = [
            self.cx.const_u32(barrier_id),
            self.cx.const_u32(site_id),
            self.cx.const_u32(op),
            self.cx.const_u32(ty_tag),
            val_bits,
            lane,
            dst_ptr,
        ];
        self.call_raw(fn_ty, callee, &mut args);
    }

    pub fn call_cpu_race_check(&mut self, addr: ObsVal, size: u64, site_id: u32, is_write: bool) {
        let ptr_ty = self.cx.type_ptr();
        let i64_ty = self.cx.type_i64();
        let i32_ty = self.cx.type_i32();
        let fn_ty = self.cx.type_func(&[ptr_ty, i64_ty, i32_ty], self.cx.type_void(), false);
        let sym = if is_write { "__vertex_gpu_check_write" } else { "__vertex_gpu_check_read" };
        let callee = self.cx.declare_raw_fn(sym, ir::CallConv::C, fn_ty);
        let mut args = [addr, self.cx.const_u64(size), self.cx.const_u32(site_id)];
        self.call_raw(fn_ty, callee, &mut args);
    }
}
