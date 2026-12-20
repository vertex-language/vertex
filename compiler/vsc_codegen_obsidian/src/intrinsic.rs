//! Intrinsic, built-in primitive operator, and lang-item call lowering (`vsc_codegen_obsidian::intrinsic`).

use vsc_codegen_ssa::mir::{OperandRef, OperandValue, PlaceRef};
use vsc_hir::LangItem;
use vsc_middle::mir::{BinOp, UnOp};
use vsc_middle::ty::{AdtDef, GenericArgsRef, Ty, TyKind};
use vsc_span::Symbol;
use vsc_span::def_id::DefId;
use vsc_trait_selection::{OpTrait, fn_trait_kind, op_trait};

use crate::builder::Builder;
use crate::callee::codegen_fn_trait_call;
use crate::common::discriminant_value;
use crate::value::ObsVal;

/// Extracts the `@intrinsic("...")` name on `def_id`, if present.
pub fn intrinsic_name<'tcx>(
    cx: &crate::context::CodegenCx<'tcx>,
    def_id: DefId,
) -> Option<Symbol> {
    cx.tcx.intrinsic_name(def_id)
}

/// Attempts to lower an `InstanceKind::Intrinsic(def_id)` or intercepted lang-item call directly.
pub fn try_codegen_intrinsic<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    def_id: DefId,
    fn_args: GenericArgsRef<'tcx>,
    args: &[OperandRef<'tcx, ObsVal>],
    dest: PlaceRef<'tcx, ObsVal>,
) -> bool {
    let tcx = bx.cx.tcx;

    if tcx
        .opt_parent(def_id)
        .is_some_and(|p| fn_trait_kind(tcx, p).is_some())
        && args.len() == 2
    {
        codegen_fn_trait_call(bx, args[0], args[1], dest);
        return true;
    }

    if let Some(parent) = tcx.opt_parent(def_id)
        && op_trait(tcx, parent).is_some()
    {
        return codegen_primitive_op_trait(bx, def_id, fn_args, args, dest);
    }

    if let Some(name) = intrinsic_name(bx.cx, def_id) {
        return codegen_named_intrinsic(bx, name.as_str(), fn_args, args, dest);
    }

    let li = tcx.lang_items();
    if li.get(LangItem::PanicImpl).is_none()
        && (Some(def_id) == li.get(LangItem::Panic)
            || Some(def_id) == li.get(LangItem::PanicFmt)
            || Some(def_id) == li.get(LangItem::AssertFailed))
    {
        bx.call_panic_abort("panicked at runtime");
        return true;
    }

    false
}

fn codegen_named_intrinsic<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    name: &str,
    fn_args: GenericArgsRef<'tcx>,
    args: &[OperandRef<'tcx, ObsVal>],
    dest: PlaceRef<'tcx, ObsVal>,
) -> bool {
    match name {
        // `core/simd`'s lane operations; unhandled ones run the Vertex body.
        n if n.starts_with("simd_") => bx.codegen_simd_intrinsic(n, args, dest),
        // `core/gpu`'s kernel descriptions, for launching from the host.
        "gpu_kernel_name"
        | "gpu_kernel_params"
        | "gpu_kernel_group_size"
        | "gpu_kernel_module_metal"
        | "gpu_kernel_module_cuda"
        | "gpu_kernel_module_hip"
        | "gpu_kernel_hip_families"
        | "gpu_kernel_panics"
        | "gpu_kernel_cpu_entry"
        | "gpu_kernel_cpu_frame_size"
        | "gpu_kernel_cpu_group_bytes" => {
            bx.codegen_kernel_info_intrinsic(name, fn_args, dest)
        }
        // `core/ptr`'s pointer arithmetic: one `ptr.add`.
        "ptr_add_bytes" => {
            let (OperandValue::Immediate(p), OperandValue::Immediate(n)) = (args[0].val, args[1].val) else { return false };
            let moved = bx.ptradd_dyn(p, n);
            bx.store_operand(OperandValue::Immediate(moved), dest);
            true
        }
        // `group var`'s memory (`core/gpu/group.vs`).
        "gpu_group_alloc" => bx.codegen_group_alloc(fn_args, dest),
        // GPU builtins (`gpu.*` queries and barriers).
        "gpu_thread_id_x"
        | "gpu_thread_id_y"
        | "gpu_thread_id_z"
        | "gpu_group_id_x"
        | "gpu_group_id_y"
        | "gpu_group_id_z"
        | "gpu_local_id_x"
        | "gpu_local_id_y"
        | "gpu_local_id_z"
        | "gpu_group_size_x"
        | "gpu_group_size_y"
        | "gpu_group_size_z"
        | "gpu_grid_groups_x"
        | "gpu_grid_groups_y"
        | "gpu_grid_groups_z"
        | "gpu_grid_size_x"
        | "gpu_grid_size_y"
        | "gpu_grid_size_z"
        | "gpu_local_index"
        | "gpu_lane_id"
        | "gpu_subgroup_id"
        | "gpu_subgroup_size"
        | "gpu_subgroups"
        | "gpu_quad_lane_id"
        | "gpu_vertex_id"
        | "gpu_instance_id" => {
            if bx.cx.cpu_kernel_mode {
                let qid = crate::cpu_kernel::cpu_query_id(name).unwrap_or(0);
                let val = bx.call_cpu_query(qid);
                let dest_ty = bx.cx.immediate_obs_type(dest.layout);
                let casted = if dest_ty == crate::value::ObsType::Prim(obsidian::ir::Type::I64) {
                    bx.intcast(val, dest_ty, false)
                } else {
                    val
                };
                bx.store_operand(OperandValue::Immediate(casted), dest);
                return true;
            }
            use obsidian::ir::GpuOp as G;
            let op = match name {
                "gpu_thread_id_x" => G::ThreadIdX,
                "gpu_thread_id_y" => G::ThreadIdY,
                "gpu_thread_id_z" => G::ThreadIdZ,
                "gpu_group_id_x" => G::GroupIdX,
                "gpu_group_id_y" => G::GroupIdY,
                "gpu_group_id_z" => G::GroupIdZ,
                "gpu_local_id_x" => G::LocalIdX,
                "gpu_local_id_y" => G::LocalIdY,
                "gpu_local_id_z" => G::LocalIdZ,
                "gpu_group_size_x" => G::GroupSizeX,
                "gpu_group_size_y" => G::GroupSizeY,
                "gpu_group_size_z" => G::GroupSizeZ,
                "gpu_grid_groups_x" => G::GridGroupsX,
                "gpu_grid_groups_y" => G::GridGroupsY,
                "gpu_grid_groups_z" => G::GridGroupsZ,
                "gpu_grid_size_x" => G::GridSizeX,
                "gpu_grid_size_y" => G::GridSizeY,
                "gpu_grid_size_z" => G::GridSizeZ,
                "gpu_local_index" => G::LocalIndex,
                "gpu_lane_id" => G::LaneId,
                "gpu_subgroup_id" => G::SubgroupId,
                "gpu_subgroup_size" => G::SubgroupSize,
                "gpu_subgroups" => G::Subgroups,
                "gpu_quad_lane_id" => G::QuadLaneId,
                "gpu_vertex_id" => G::VertexId,
                _ => G::InstanceId,
            };
            let v = bx.with_func(|func| func.gpu_query(op));
            let val = ObsVal::ssa(v, obsidian::ir::Type::I32);
            let dest_ty = bx.cx.immediate_obs_type(dest.layout);
            let casted = if dest_ty == crate::value::ObsType::Prim(obsidian::ir::Type::I64) {
                bx.intcast(val, dest_ty, false)
            } else {
                val
            };
            bx.store_operand(OperandValue::Immediate(casted), dest);
            true
        }
        "gpu_target_in" => {
            // The mask is a literal (`vsc_expand`'s `GPU_CFG_MARKER`).
            let mask = match args.first().map(|a| a.val) {
                Some(OperandValue::Immediate(crate::value::ObsVal::Scalar(crate::value::ObsScalar::ConstBits(_, m)))) => m,
                _ => u64::MAX,
            };
            let val = bx.cx.const_bool(vsc_session::gpu_target::is_live(mask, bx.cx.gpu_target));
            bx.store_operand(OperandValue::Immediate(val), dest);
            true
        }
        "gpu_barrier" => {
            if bx.cx.cpu_kernel_mode {
                return true;
            }
            bx.with_func(|func| {
                func.gpu_barrier(obsidian::ir::GpuOp::MEM_DEVICE | obsidian::ir::GpuOp::MEM_GROUP);
            });
            true
        }
        // Subgroup operations. `core`'s `gpu/subgroup` only instantiates
        // these for `int32`, `uint32` and `float32` (its sealed `Lane` trait),
        // the types every GPU backend has.
        "gpu_reduce_add" | "gpu_reduce_min" | "gpu_reduce_max" | "gpu_scan_incl_add"
        | "gpu_scan_excl_add" | "gpu_broadcast_first" => {
            use obsidian::ir::GpuOp as G;
            let Some(arg) = args.first() else { return false };
            let OperandValue::Immediate(v) = arg.val else { return false };
            if bx.cx.cpu_kernel_mode {
                // Subgroup collectives are intercepted at the kernel yield point
                // in `cpu_kernel.rs`; helper wrappers (e.g. `Lane` impls) are dead
                // in the CPU module and must not emit GPU IR operations.
                bx.store_operand(OperandValue::Immediate(v), dest);
                return true;
            }
            let elem = arg.layout.ty;
            let signed = matches!(elem.kind(), TyKind::Int(_));
            let float = matches!(elem.kind(), TyKind::Float(_));
            let op = match (name, float, signed) {
                ("gpu_reduce_add", ..) => G::ReduceAdd,
                ("gpu_reduce_min", true, _) => G::ReduceMin,
                ("gpu_reduce_min", false, true) => G::ReduceMinS,
                ("gpu_reduce_min", false, false) => G::ReduceMinU,
                ("gpu_reduce_max", true, _) => G::ReduceMax,
                ("gpu_reduce_max", false, true) => G::ReduceMaxS,
                ("gpu_reduce_max", false, false) => G::ReduceMaxU,
                ("gpu_scan_incl_add", ..) => G::ScanInclAdd,
                ("gpu_scan_excl_add", ..) => G::ScanExclAdd,
                _ => G::BroadcastFirst,
            };
            let res = bx.gpu_subgroup(op, v, None);
            bx.store_operand(OperandValue::Immediate(res), dest);
            true
        }
        "gpu_shuffle" | "gpu_shuffle_xor" | "gpu_shuffle_up" | "gpu_shuffle_down" | "gpu_broadcast" => {
            use obsidian::ir::GpuOp as G;
            let [a, lane] = args else { return false };
            let (OperandValue::Immediate(v), OperandValue::Immediate(l)) = (a.val, lane.val) else {
                return false;
            };
            if bx.cx.cpu_kernel_mode {
                bx.store_operand(OperandValue::Immediate(v), dest);
                return true;
            }
            let op = match name {
                "gpu_shuffle" => G::Shuffle,
                "gpu_shuffle_xor" => G::ShuffleXor,
                "gpu_shuffle_up" => G::ShuffleUp,
                "gpu_shuffle_down" => G::ShuffleDown,
                _ => G::Broadcast,
            };
            let res = bx.gpu_subgroup(op, v, Some(l));
            bx.store_operand(OperandValue::Immediate(res), dest);
            true
        }
        "gpu_ballot" | "gpu_any" | "gpu_all" => {
            use obsidian::ir::GpuOp as G;
            let Some(OperandValue::Immediate(c)) = args.first().map(|a| a.val) else {
                return false;
            };
            if bx.cx.cpu_kernel_mode {
                let zero = if name == "gpu_ballot" {
                    bx.cx.const_u64(0)
                } else {
                    bx.cx.const_bool(false)
                };
                bx.store_operand(OperandValue::Immediate(zero), dest);
                return true;
            }
            let op = match name {
                "gpu_ballot" => G::Ballot,
                "gpu_any" => G::Any,
                _ => G::All,
            };
            let res = bx.gpu_vote(op, c);
            bx.store_operand(OperandValue::Immediate(res), dest);
            true
        }
        "gpu_is_first" => {
            if bx.cx.cpu_kernel_mode {
                let lane = bx.call_cpu_query(19); // LaneId
                let is_zero = bx.icmp(vsc_codegen_ssa::common::IntPredicate::IntEQ, lane, bx.cx.const_u32(0));
                bx.store_operand(OperandValue::Immediate(is_zero), dest);
                return true;
            }
            let res = bx.gpu_is_first();
            bx.store_operand(OperandValue::Immediate(res), dest);
            true
        }
        "gpu_subgroup_barrier" => {
            if bx.cx.cpu_kernel_mode {
                return true;
            }
            bx.with_func(|func| {
                func.gpu_subgroup_barrier(
                    obsidian::ir::GpuOp::MEM_DEVICE | obsidian::ir::GpuOp::MEM_GROUP,
                );
            });
            true
        }
        // CUDA / PTX backend intrinsics (`core/gpu/cuda`).
        n if n.starts_with("gpu_cuda_") => codegen_gpu_cuda_intrinsic(bx, n, args, dest),
        // Apple Metal backend intrinsics (`core/gpu/metal`).
        n if n.starts_with("gpu_metal_matrix8x8_") => codegen_gpu_metal_intrinsic(bx, n, args, dest),
        // `Location.caller()`: the location a `@trackCaller` function was
        // called from, or this call's own.
        "caller_location" => match crate::callee::current_caller_location(bx) {
            Some(loc) => {
                bx.store_operand(loc.val, dest);
                true
            }
            None => false,
        },
        "slice_len" => {
            if let Some(slice_op) = args.first()
                && let OperandValue::Pair(_, len) = slice_op.val
            {
                bx.store_operand(OperandValue::Immediate(len), dest);
                return true;
            }
            false
        }
        "slice_from_raw_parts" => {
            if let [data, len] = args
                && let (OperandValue::Immediate(p), OperandValue::Immediate(n)) = (data.val, len.val)
            {
                bx.store_operand(OperandValue::Pair(p, n), dest);
                return true;
            }
            false
        }
        "transmute" => {
            if let Some(src) = args.first() {
                bx.codegen_transmute(*src, dest);
                return true;
            }
            false
        }
        "size_of" => {
            let ty = fn_args.iter().find_map(|a| match a {
                vsc_middle::ty::GenericArg::Type(t) => Some(*t),
                _ => None,
            });
            if let Some(ty) = ty {
                let bytes = bx.cx.layout_of(ty).size.bytes();
                bx.store_operand(OperandValue::Immediate(bx.cx.const_usize(bytes)), dest);
                return true;
            }
            false
        }
        "align_of" => {
            let ty = fn_args.iter().find_map(|a| match a {
                vsc_middle::ty::GenericArg::Type(t) => Some(*t),
                _ => None,
            });
            if let Some(ty) = ty {
                let bytes = bx.cx.layout_of(ty).align.bytes();
                bx.store_operand(OperandValue::Immediate(bx.cx.const_usize(bytes)), dest);
                return true;
            }
            false
        }
        "size_of_val" => {
            let Some(&ref_op) = args.first() else {
                return false;
            };
            let pointee = match *ref_op.layout.ty.kind() {
                TyKind::Ref(_, inner, _) | TyKind::RawPtr(inner, _) => inner,
                _ => return false,
            };
            let tail = bx.cx.tcx.struct_tail_for_codegen(pointee);
            let head_layout = bx.cx.layout_of(pointee);
            let head_size = head_layout.size.bytes();
            let head_align = head_layout.align.bytes();
            let tail_size = match *tail.kind() {
                TyKind::Dynamic(..) => {
                    let OperandValue::Pair(_, vtable_ptr) = ref_op.val else {
                        return false;
                    };
                    let ptr_size = bx.cx.tcx.data_layout.pointer_size().bytes();
                    let ptr_align = vsc_abi::Align::from_bytes(ptr_size).unwrap();
                    let slot = bx.ptradd(vtable_ptr, ptr_size);
                    bx.load(bx.cx.type_isize(), slot, ptr_align)
                }
                TyKind::Slice(elem) => {
                    let OperandValue::Pair(_, len) = ref_op.val else {
                        return false;
                    };
                    let el = bx.cx.layout_of(elem);
                    let stride = el.size.align_to(el.align).bytes();
                    bx.mul(len, bx.cx.const_usize(stride))
                }
                TyKind::Str => {
                    let OperandValue::Pair(_, len) = ref_op.val else {
                        return false;
                    };
                    len
                }
                _ => bx.cx.const_usize(head_size),
            };
            let size_val = if head_size == 0
                || tail == pointee
                || !matches!(tail.kind(), TyKind::Dynamic(..) | TyKind::Slice(_) | TyKind::Str)
            {
                tail_size
            } else {
                // Unsized struct: round (head_size + tail_size) up to align.
                let unaligned = bx.add(bx.cx.const_usize(head_size), tail_size);
                let align_m1 = bx.cx.const_usize(head_align.saturating_sub(1));
                let added = bx.add(unaligned, align_m1);
                let mask = bx.cx.const_usize(!(head_align.saturating_sub(1)));
                bx.and(added, mask)
            };
            bx.store_operand(OperandValue::Immediate(size_val), dest);
            true
        }
        "align_of_val" => {
            let Some(&ref_op) = args.first() else {
                return false;
            };
            let pointee = match *ref_op.layout.ty.kind() {
                TyKind::Ref(_, inner, _) | TyKind::RawPtr(inner, _) => inner,
                _ => return false,
            };
            let tail = bx.cx.tcx.struct_tail_for_codegen(pointee);
            let head_align = bx.cx.layout_of(pointee).align.bytes();
            let align_val = match *tail.kind() {
                TyKind::Dynamic(..) => {
                    let OperandValue::Pair(_, vtable_ptr) = ref_op.val else {
                        return false;
                    };
                    let ptr_size = bx.cx.tcx.data_layout.pointer_size().bytes();
                    let ptr_align = vsc_abi::Align::from_bytes(ptr_size).unwrap();
                    let slot = bx.ptradd(vtable_ptr, 2 * ptr_size);
                    bx.load(bx.cx.type_isize(), slot, ptr_align)
                }
                TyKind::Slice(elem) => bx.cx.const_usize(head_align.max(bx.cx.layout_of(elem).align.bytes())),
                TyKind::Str => bx.cx.const_usize(head_align.max(1)),
                _ => bx.cx.const_usize(head_align),
            };
            bx.store_operand(OperandValue::Immediate(align_val), dest);
            true
        }
        "is_copy" => {
            let ty = fn_args.iter().find_map(|a| match a {
                vsc_middle::ty::GenericArg::Type(t) => Some(*t),
                _ => None,
            });
            if let Some(ty) = ty {
                let env = vsc_trait_selection::ParamEnv::default();
                let copy = vsc_mir_dataflow::move_paths::type_is_copy(bx.cx.tcx, &env, ty);
                bx.store_operand(OperandValue::Immediate(bx.cx.const_bool(copy)), dest);
                return true;
            }
            false
        }
        "needs_drop" => {
            let ty = fn_args.iter().find_map(|a| match a {
                vsc_middle::ty::GenericArg::Type(t) => Some(*t),
                _ => None,
            });
            if let Some(ty) = ty {
                let needs = bx.cx.tcx.needs_drop_raw(ty);
                bx.store_operand(OperandValue::Immediate(bx.cx.const_bool(needs)), dest);
                return true;
            }
            false
        }
        "wrapping_add" | "wrapping_sub" | "wrapping_mul" => {
            if let [lhs, rhs] = args {
                let op = match name {
                    "wrapping_add" => BinOp::Add,
                    "wrapping_sub" => BinOp::Sub,
                    _ => BinOp::Mul,
                };
                let val = bx.codegen_binary_op(op, *lhs, *rhs, dest.layout.ty);
                bx.store_operand(val, dest);
                return true;
            }
            false
        }
        "add_with_overflow" | "sub_with_overflow" | "mul_with_overflow" => {
            if let [lhs, rhs] = args {
                let op = match name {
                    "add_with_overflow" => BinOp::Add,
                    "sub_with_overflow" => BinOp::Sub,
                    _ => BinOp::Mul,
                };
                let val = bx.codegen_checked_binary_op(op, *lhs, *rhs);
                let ordered = match val {
                    OperandValue::Pair(a, b)
                        if dest.layout.fields.count() >= 2
                            && dest.layout.fields.offset(0) > dest.layout.fields.offset(1) =>
                    {
                        OperandValue::Pair(b, a)
                    }
                    other => other,
                };
                bx.store_operand(ordered, dest);
                return true;
            }
            false
        }
        "black_box" => {
            if let Some(src) = args.first() {
                bx.store_operand(src.val, dest);
                return true;
            }
            false
        }
        "unreachable" => {
            bx.unreachable();
            true
        }
        "sqrtf32" | "sqrtf64" => {
            if let Some(arg) = args.first()
                && let OperandValue::Immediate(v) = arg.val
            {
                let res = bx.fsqrt(v);
                bx.store_operand(OperandValue::Immediate(res), dest);
                return true;
            }
            false
        }
        "fabsf32" | "fabsf64" => {
            if let Some(arg) = args.first()
                && let OperandValue::Immediate(v) = arg.val
            {
                let res = bx.fabs(v);
                bx.store_operand(OperandValue::Immediate(res), dest);
                return true;
            }
            false
        }
        "floorf32" | "floorf64" => {
            if let Some(arg) = args.first()
                && let OperandValue::Immediate(v) = arg.val
            {
                let res = bx.ffloor(v);
                bx.store_operand(OperandValue::Immediate(res), dest);
                return true;
            }
            false
        }
        "ceilf32" | "ceilf64" => {
            if let Some(arg) = args.first()
                && let OperandValue::Immediate(v) = arg.val
            {
                let res = bx.fceil(v);
                bx.store_operand(OperandValue::Immediate(res), dest);
                return true;
            }
            false
        }
        "truncf32" | "truncf64" => {
            if let Some(arg) = args.first()
                && let OperandValue::Immediate(v) = arg.val
            {
                let res = bx.ftrunc(v);
                bx.store_operand(OperandValue::Immediate(res), dest);
                return true;
            }
            false
        }
        "roundevenf32" | "roundevenf64" => {
            if let Some(arg) = args.first()
                && let OperandValue::Immediate(v) = arg.val
            {
                let res = bx.fnearest(v);
                bx.store_operand(OperandValue::Immediate(res), dest);
                return true;
            }
            false
        }
        "ctlz" | "ctlz_nonzero" => {
            if let Some(arg) = args.first()
                && let OperandValue::Immediate(v) = arg.val
            {
                let res = bx.clz(v);
                let out = bx.intcast(res, bx.cx.immediate_obs_type(dest.layout), false);
                bx.store_operand(OperandValue::Immediate(out), dest);
                return true;
            }
            false
        }
        "cttz" | "cttz_nonzero" => {
            if let Some(arg) = args.first()
                && let OperandValue::Immediate(v) = arg.val
            {
                let res = bx.ctz(v);
                let out = bx.intcast(res, bx.cx.immediate_obs_type(dest.layout), false);
                bx.store_operand(OperandValue::Immediate(out), dest);
                return true;
            }
            false
        }
        "ctpop" => {
            if let Some(arg) = args.first()
                && let OperandValue::Immediate(v) = arg.val
            {
                let res = bx.popcnt(v);
                let out = bx.intcast(res, bx.cx.immediate_obs_type(dest.layout), false);
                bx.store_operand(OperandValue::Immediate(out), dest);
                return true;
            }
            false
        }
        "bswap" => {
            if let Some(arg) = args.first()
                && let OperandValue::Immediate(v) = arg.val
            {
                let res = bx.byte_swap(v);
                bx.store_operand(OperandValue::Immediate(res), dest);
                return true;
            }
            false
        }
        "bitreverse" => {
            if let Some(arg) = args.first()
                && let OperandValue::Immediate(v) = arg.val
            {
                let res = bx.bit_reverse(v);
                bx.store_operand(OperandValue::Immediate(res), dest);
                return true;
            }
            false
        }
        "rotate_left" => {
            if args.len() == 2
                && let (OperandValue::Immediate(v), OperandValue::Immediate(amt)) =
                    (args[0].val, args[1].val)
            {
                let res = bx.rotl(v, amt);
                bx.store_operand(OperandValue::Immediate(res), dest);
                return true;
            }
            false
        }
        "rotate_right" => {
            if args.len() == 2
                && let (OperandValue::Immediate(v), OperandValue::Immediate(amt)) =
                    (args[0].val, args[1].val)
            {
                let res = bx.rotr(v, amt);
                bx.store_operand(OperandValue::Immediate(res), dest);
                return true;
            }
            false
        }
        "copy_nonoverlapping" | "copy" => {
            if args.len() == 3
                && let (
                    OperandValue::Immediate(src),
                    OperandValue::Immediate(dst),
                    OperandValue::Immediate(count),
                ) = (args[0].val, args[1].val, args[2].val)
            {
                let elem_bytes = pointee_size_bytes(bx, args[0].layout.ty);
                let count_u = bx.intcast(count, bx.cx.type_isize(), false);
                let byte_len = if elem_bytes == 1 {
                    count_u
                } else {
                    bx.mul(count_u, bx.cx.const_usize(elem_bytes))
                };
                bx.memcpy_dyn(dst, src, byte_len, name == "copy");
                return true;
            }
            false
        }
        "write_bytes" => {
            if args.len() == 3
                && let (
                    OperandValue::Immediate(dst),
                    OperandValue::Immediate(byte_val),
                    OperandValue::Immediate(count),
                ) = (args[0].val, args[1].val, args[2].val)
            {
                let elem_bytes = pointee_size_bytes(bx, args[0].layout.ty);
                let count_u = bx.intcast(count, bx.cx.type_isize(), false);
                let byte_len = if elem_bytes == 1 {
                    count_u
                } else {
                    bx.mul(count_u, bx.cx.const_usize(elem_bytes))
                };
                bx.memset_dyn(dst, byte_val, byte_len);
                return true;
            }
            false
        }
        "volatile_load" | "read_via_copy" => {
            if let Some(arg) = args.first()
                && let OperandValue::Immediate(ptr) = arg.val
            {
                let src = PlaceRef::new_sized(ptr, dest.layout);
                let val = bx.load_operand(src);
                bx.store_operand(val.val, dest);
                return true;
            }
            false
        }
        "volatile_store" | "write_via_move" => {
            if args.len() == 2
                && let OperandValue::Immediate(ptr) = args[0].val
            {
                let place = PlaceRef::new_sized(ptr, args[1].layout);
                bx.store_operand(args[1].val, place);
                return true;
            }
            false
        }
        "spin_loop" | "spin_hint" => {
            bx.spin_hint();
            true
        }
        "abort" => {
            bx.call_panic_abort("explicit abort");
            true
        }
        "type_id" => {
            let ty = fn_args.iter().find_map(|a| match a {
                vsc_middle::ty::GenericArg::Type(t) => Some(*t),
                _ => None,
            });
            if let Some(ty) = ty {
                let id = bx.cx.tcx.type_id_hash(ty);
                let v = bx.cx.const_uint_big(bx.cx.type_i128(), id);
                bx.store_operand(OperandValue::Immediate(v), dest);
                return true;
            }
            false
        }
        "discriminant_value" => {
            let ty = fn_args.iter().find_map(|a| match a {
                vsc_middle::ty::GenericArg::Type(t) => Some(*t),
                _ => None,
            });
            if let (Some(ty), Some(arg)) = (ty, args.first())
                && let OperandValue::Immediate(ptr) = arg.val
            {
                let layout = bx.cx.layout_of(ty);
                let place = PlaceRef::new_sized(ptr, layout);
                let val = bx.codegen_discriminant(place, dest.layout);
                bx.store_operand(val, dest);
                return true;
            }
            false
        }
        "type_name" => {
            let ty = fn_args.iter().find_map(|a| match a {
                vsc_middle::ty::GenericArg::Type(t) => Some(*t),
                _ => None,
            });
            if let Some(ty) = ty {
                let s = format_vertex_type_name(bx.cx.tcx, ty);
                let (ptr, len) = bx.cx.const_bytes_global(s.as_bytes());
                bx.store_operand(OperandValue::Pair(ptr, bx.cx.const_usize(len as u64)), dest);
                return true;
            }
            false
        }
        "class_strong_count"
        | "class_weak_count"
        | "class_ptr_eq"
        | "class_address"
        | "class_downgrade"
        | "class_weak_upgrade"
        | "class_weak_clone"
        | "class_weak_drop"
        | "class_weak_strong_count"
        | "class_weak_weak_count" => codegen_class_intrinsic(bx, name, fn_args, args, dest),
        other if other.starts_with("atomic_") => codegen_atomic_intrinsic(bx, other, args, dest),
        _ => false,
    }
}

fn format_vertex_type_name<'tcx>(tcx: vsc_middle::ty::TyCtxt<'tcx>, ty: Ty<'tcx>) -> String {
    if let TyKind::Adt(adt, args) = *ty.kind()
        && tcx.is_lang_item(adt.did(), LangItem::Class)
        && args.len() == 1
    {
        let inner = args[0].expect_ty();
        let name = short_ty_name(tcx, inner);
        let kind = if vsc_trait_selection::class_is_atomic(tcx, inner) {
            "Arc"
        } else {
            "Rc"
        };
        return format!("{name} (class → {kind}<{name}>)");
    }
    short_ty_name(tcx, ty)
}

fn short_ty_name<'tcx>(tcx: vsc_middle::ty::TyCtxt<'tcx>, ty: Ty<'tcx>) -> String {
    match *ty.kind() {
        TyKind::Adt(adt, args) => {
            if tcx.is_lang_item(adt.did(), LangItem::String) {
                return "string".to_string();
            }
            if tcx.is_lang_item(adt.did(), LangItem::Class) && args.len() == 1 {
                return short_ty_name(tcx, args[0].expect_ty());
            }
            let base = tcx.item_name(adt.did()).as_str().to_string();
            let ty_args: Vec<String> = args
                .iter()
                .filter_map(|a| match a {
                    vsc_middle::ty::GenericArg::Type(t) => Some(short_ty_name(tcx, *t)),
                    _ => None,
                })
                .collect();
            if ty_args.is_empty() {
                base
            } else {
                format!("{base}<{}>", ty_args.join(", "))
            }
        }
        TyKind::Ref(_, inner, m) => {
            if matches!(inner.kind(), TyKind::Str) && !m.is_mut() {
                "&string".to_string()
            } else if m.is_mut() {
                format!("&mut {}", short_ty_name(tcx, inner))
            } else {
                format!("&{}", short_ty_name(tcx, inner))
            }
        }
        TyKind::Slice(elem) => format!("[{}]", short_ty_name(tcx, elem)),
        TyKind::Tuple(tys) => {
            let parts: Vec<String> = tys.iter().map(|t| short_ty_name(tcx, *t)).collect();
            format!("({})", parts.join(", "))
        }
        _ => tcx.ty_to_string(ty),
    }
}

fn unwrap_class_inner<'tcx>(tcx: vsc_middle::ty::TyCtxt<'tcx>, ty: Ty<'tcx>) -> Ty<'tcx> {
    match *ty.kind() {
        TyKind::Adt(adt, args) if tcx.is_lang_item(adt.did(), LangItem::Class) && args.len() == 1 => {
            args[0].expect_ty()
        }
        _ => ty,
    }
}

fn codegen_class_intrinsic<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    name: &str,
    fn_args: GenericArgsRef<'tcx>,
    args: &[OperandRef<'tcx, ObsVal>],
    dest: PlaceRef<'tcx, ObsVal>,
) -> bool {
    let tcx = bx.cx.tcx;
    let ptr_size = (tcx.target.pointer_width / 8) as u64;
    let ptr_align = vsc_abi::Align::from_bytes(ptr_size).unwrap();
    let ty_param = fn_args.iter().find_map(|a| match a {
        vsc_middle::ty::GenericArg::Type(t) => Some(*t),
        _ => None,
    });
    let inner_ty = ty_param.map(|t| unwrap_class_inner(tcx, t)).unwrap_or(tcx.types.unit);

    // Helper: load the header pointer from `&Class<T>` (which points to a slot holding `header_ptr`).
    let load_header_from_class_ref = |bx: &Builder<'a, 'tcx>, arg: OperandRef<'tcx, ObsVal>| -> Option<ObsVal> {
        if let OperandValue::Immediate(ref_ptr) = arg.val {
            Some(bx.load(bx.cx.type_ptr(), ref_ptr, ptr_align))
        } else {
            None
        }
    };

    match name {
        "class_strong_count" => {
            let Some(hdr) = args.first().and_then(|a| load_header_from_class_ref(bx, *a)) else {
                return false;
            };
            let cnt = if vsc_trait_selection::class_is_atomic(tcx, inner_ty) {
                bx.atomic_load(bx.cx.type_isize(), obsidian::ir::MemOrder::Acquire, hdr)
            } else {
                bx.load(bx.cx.type_isize(), hdr, ptr_align)
            };
            bx.store_operand(OperandValue::Immediate(cnt), dest);
            true
        }
        "class_weak_count" => {
            let Some(hdr) = args.first().and_then(|a| load_header_from_class_ref(bx, *a)) else {
                return false;
            };
            let weak_ptr = bx.ptradd(hdr, ptr_size);
            let raw = if vsc_trait_selection::class_is_atomic(tcx, inner_ty) {
                bx.atomic_load(bx.cx.type_isize(), obsidian::ir::MemOrder::Acquire, weak_ptr)
            } else {
                bx.load(bx.cx.type_isize(), weak_ptr, ptr_align)
            };
            let cnt = bx.sub(raw, bx.cx.const_usize(1));
            bx.store_operand(OperandValue::Immediate(cnt), dest);
            true
        }
        "class_ptr_eq" => {
            if args.len() != 2 {
                return false;
            }
            let (Some(a), Some(b)) = (
                load_header_from_class_ref(bx, args[0]),
                load_header_from_class_ref(bx, args[1]),
            ) else {
                return false;
            };
            let ai = bx.ptrtoint(a, bx.cx.type_isize());
            let bi = bx.ptrtoint(b, bx.cx.type_isize());
            let eq = bx.icmp(vsc_codegen_ssa::common::IntPredicate::IntEQ, ai, bi);
            bx.store_operand(OperandValue::Immediate(eq), dest);
            true
        }
        "class_address" => {
            let Some(hdr) = args.first().and_then(|a| load_header_from_class_ref(bx, *a)) else {
                return false;
            };
            let addr = bx.ptrtoint(hdr, bx.cx.type_isize());
            bx.store_operand(OperandValue::Immediate(addr), dest);
            true
        }
        "class_downgrade" => {
            let Some(hdr) = args.first().and_then(|a| load_header_from_class_ref(bx, *a)) else {
                return false;
            };
            bx.emit_class_retain_weak(hdr, inner_ty);
            bx.store_operand(OperandValue::Immediate(hdr), dest);
            true
        }
        "class_weak_clone" => {
            let Some(OperandValue::Immediate(hdr)) = args.first().map(|a| a.val) else {
                return false;
            };
            let is_non_null = bx.icmp(
                vsc_codegen_ssa::common::IntPredicate::IntNE,
                bx.ptrtoint(hdr, bx.cx.type_isize()),
                bx.cx.const_usize(0),
            );
            let inc_bb = bx.append_block_here("weak_clone_inc");
            let done_bb = bx.append_block_here("weak_clone_done");
            bx.cond_br(is_non_null, inc_bb, done_bb);
            bx.position_at_end(inc_bb);
            bx.emit_class_retain_weak(hdr, inner_ty);
            bx.br(done_bb);
            bx.position_at_end(done_bb);
            bx.store_operand(OperandValue::Immediate(hdr), dest);
            true
        }
        "class_weak_drop" => {
            let Some(OperandValue::Immediate(hdr)) = args.first().map(|a| a.val) else {
                return false;
            };
            let is_non_null = bx.icmp(
                vsc_codegen_ssa::common::IntPredicate::IntNE,
                bx.ptrtoint(hdr, bx.cx.type_isize()),
                bx.cx.const_usize(0),
            );
            let rel_bb = bx.append_block_here("weak_drop_rel");
            let done_bb = bx.append_block_here("weak_drop_done");
            bx.cond_br(is_non_null, rel_bb, done_bb);
            bx.position_at_end(rel_bb);
            bx.emit_class_release_weak(hdr, inner_ty);
            bx.br(done_bb);
            bx.position_at_end(done_bb);
            true
        }
        "class_weak_strong_count" => {
            let Some(OperandValue::Immediate(hdr)) = args.first().map(|a| a.val) else {
                return false;
            };
            let out_slot = bx.alloca(bx.cx.type_isize(), ptr_align, "w_sc_out");
            bx.store(bx.cx.const_usize(0), out_slot, ptr_align);
            let is_non_null = bx.icmp(
                vsc_codegen_ssa::common::IntPredicate::IntNE,
                bx.ptrtoint(hdr, bx.cx.type_isize()),
                bx.cx.const_usize(0),
            );
            let load_bb = bx.append_block_here("weak_sc_load");
            let done_bb = bx.append_block_here("weak_sc_done");
            bx.cond_br(is_non_null, load_bb, done_bb);
            bx.position_at_end(load_bb);
            let cnt = if vsc_trait_selection::class_is_atomic(tcx, inner_ty) {
                bx.atomic_load(bx.cx.type_isize(), obsidian::ir::MemOrder::Acquire, hdr)
            } else {
                bx.load(bx.cx.type_isize(), hdr, ptr_align)
            };
            bx.store(cnt, out_slot, ptr_align);
            bx.br(done_bb);
            bx.position_at_end(done_bb);
            let res = bx.load(bx.cx.type_isize(), out_slot, ptr_align);
            bx.store_operand(OperandValue::Immediate(res), dest);
            true
        }
        "class_weak_weak_count" => {
            let Some(OperandValue::Immediate(hdr)) = args.first().map(|a| a.val) else {
                return false;
            };
            let out_slot = bx.alloca(bx.cx.type_isize(), ptr_align, "w_wc_out");
            bx.store(bx.cx.const_usize(0), out_slot, ptr_align);
            let is_non_null = bx.icmp(
                vsc_codegen_ssa::common::IntPredicate::IntNE,
                bx.ptrtoint(hdr, bx.cx.type_isize()),
                bx.cx.const_usize(0),
            );
            let load_bb = bx.append_block_here("weak_wc_load");
            let done_bb = bx.append_block_here("weak_wc_done");
            bx.cond_br(is_non_null, load_bb, done_bb);
            bx.position_at_end(load_bb);
            let atomic = vsc_trait_selection::class_is_atomic(tcx, inner_ty);
            let strong = if atomic {
                bx.atomic_load(bx.cx.type_isize(), obsidian::ir::MemOrder::Acquire, hdr)
            } else {
                bx.load(bx.cx.type_isize(), hdr, ptr_align)
            };
            let alive = bx.icmp(
                vsc_codegen_ssa::common::IntPredicate::IntNE,
                strong,
                bx.cx.const_usize(0),
            );
            let alive_bb = bx.append_block_here("weak_wc_alive");
            bx.cond_br(alive, alive_bb, done_bb);
            bx.position_at_end(alive_bb);
            let weak_ptr = bx.ptradd(hdr, ptr_size);
            let raw = if atomic {
                bx.atomic_load(bx.cx.type_isize(), obsidian::ir::MemOrder::Acquire, weak_ptr)
            } else {
                bx.load(bx.cx.type_isize(), weak_ptr, ptr_align)
            };
            let cnt = bx.sub(raw, bx.cx.const_usize(1));
            bx.store(cnt, out_slot, ptr_align);
            bx.br(done_bb);
            bx.position_at_end(done_bb);
            let res = bx.load(bx.cx.type_isize(), out_slot, ptr_align);
            bx.store_operand(OperandValue::Immediate(res), dest);
            true
        }
        "class_weak_upgrade" => {
            // Returns `*mut uint8`: `hdr` (with strong count incremented) if alive, or null if dead.
            let Some(OperandValue::Immediate(hdr)) = args.first().map(|a| a.val) else {
                return false;
            };
            let out_slot = bx.alloca(bx.cx.type_ptr(), ptr_align, "w_up_out");
            bx.store(bx.cx.const_null(bx.cx.type_ptr()), out_slot, ptr_align);
            let is_non_null = bx.icmp(
                vsc_codegen_ssa::common::IntPredicate::IntNE,
                bx.ptrtoint(hdr, bx.cx.type_isize()),
                bx.cx.const_usize(0),
            );
            let try_bb = bx.append_block_here("weak_up_try");
            let done_bb = bx.append_block_here("weak_up_done");
            bx.cond_br(is_non_null, try_bb, done_bb);
            bx.position_at_end(try_bb);
            let atomic = vsc_trait_selection::class_is_atomic(tcx, inner_ty);
            if atomic {
                let loop_bb = bx.append_block_here("weak_up_loop");
                let cas_bb = bx.append_block_here("weak_up_cas");
                let ok_bb = bx.append_block_here("weak_up_ok");
                let cur_slot = bx.alloca(bx.cx.type_isize(), ptr_align, "w_up_cur");
                let init_cur = bx.atomic_load(bx.cx.type_isize(), obsidian::ir::MemOrder::Relaxed, hdr);
                bx.store(init_cur, cur_slot, ptr_align);
                bx.br(loop_bb);

                bx.position_at_end(loop_bb);
                let cur = bx.load(bx.cx.type_isize(), cur_slot, ptr_align);
                let is_zero = bx.icmp(
                    vsc_codegen_ssa::common::IntPredicate::IntEQ,
                    cur,
                    bx.cx.const_usize(0),
                );
                bx.cond_br(is_zero, done_bb, cas_bb);

                bx.position_at_end(cas_bb);
                let next = bx.add(cur, bx.cx.const_usize(1));
                let (prev, ok) = bx.atomic_cas(obsidian::ir::MemOrder::AcqRel, hdr, cur, next);
                bx.store(prev, cur_slot, ptr_align);
                bx.cond_br(ok, ok_bb, loop_bb);

                bx.position_at_end(ok_bb);
                bx.store(hdr, out_slot, ptr_align);
                bx.br(done_bb);
            } else {
                let cur = bx.load(bx.cx.type_isize(), hdr, ptr_align);
                let alive = bx.icmp(
                    vsc_codegen_ssa::common::IntPredicate::IntNE,
                    cur,
                    bx.cx.const_usize(0),
                );
                let ok_bb = bx.append_block_here("weak_up_ok");
                bx.cond_br(alive, ok_bb, done_bb);
                bx.position_at_end(ok_bb);
                let next = bx.add(cur, bx.cx.const_usize(1));
                bx.store(next, hdr, ptr_align);
                bx.store(hdr, out_slot, ptr_align);
                bx.br(done_bb);
            }
            bx.position_at_end(done_bb);
            let res = bx.load(bx.cx.type_ptr(), out_slot, ptr_align);
            bx.store_operand(OperandValue::Immediate(res), dest);
            true
        }
        _ => false,
    }
}

fn pointee_size_bytes<'a, 'tcx>(bx: &Builder<'a, 'tcx>, ptr_ty: Ty<'tcx>) -> u64 {
    match *ptr_ty.kind() {
        TyKind::RawPtr(inner, _) | TyKind::Ref(_, inner, _) => {
            bx.cx.layout_of(inner).size.bytes()
        }
        _ => 1,
    }
}

fn parse_mem_order(s: &str) -> obsidian::ir::MemOrder {
    match s {
        "relaxed" => obsidian::ir::MemOrder::Relaxed,
        "acquire" => obsidian::ir::MemOrder::Acquire,
        "release" => obsidian::ir::MemOrder::Release,
        "acqrel" => obsidian::ir::MemOrder::AcqRel,
        _ => obsidian::ir::MemOrder::SeqCst,
    }
}

fn codegen_atomic_intrinsic<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    name: &str,
    args: &[OperandRef<'tcx, ObsVal>],
    dest: PlaceRef<'tcx, ObsVal>,
) -> bool {
    let rest = &name["atomic_".len()..];
    if let Some(ord_str) = rest
        .strip_prefix("fence_")
        .or_else(|| rest.strip_prefix("singlethreadfence_"))
    {
        bx.mem_fence(parse_mem_order(ord_str));
        return true;
    }
    if let Some(ord_str) = rest.strip_prefix("load_") {
        if let Some(arg) = args.first()
            && let OperandValue::Immediate(ptr) = arg.val
        {
            let ty = bx.cx.layout_obs_type(dest.layout);
            let raw = bx.atomic_load(ty, parse_mem_order(ord_str), ptr);
            let imm = bx.from_immediate(raw, dest.layout);
            bx.store_operand(OperandValue::Immediate(imm), dest);
            return true;
        }
        return false;
    }
    if let Some(ord_str) = rest.strip_prefix("store_") {
        if args.len() == 2
            && let (OperandValue::Immediate(ptr), OperandValue::Immediate(val)) =
                (args[0].val, args[1].val)
        {
            let mem_val = bx.to_immediate(val, args[1].layout);
            bx.atomic_store(parse_mem_order(ord_str), ptr, mem_val);
            return true;
        }
        return false;
    }
    if let Some(ord_part) = rest
        .strip_prefix("cxchg_")
        .or_else(|| rest.strip_prefix("cxchgweak_"))
    {
        if args.len() == 3
            && let (
                OperandValue::Immediate(ptr),
                OperandValue::Immediate(exp),
                OperandValue::Immediate(des),
            ) = (args[0].val, args[1].val, args[2].val)
        {
            let succ_ord = ord_part.split('_').next().unwrap_or("seqcst");
            let (old, ok) = bx.atomic_cas(parse_mem_order(succ_ord), ptr, exp, des);
            let pair = if dest.layout.fields.count() >= 2
                && dest.layout.fields.offset(0) > dest.layout.fields.offset(1)
            {
                OperandValue::Pair(ok, old)
            } else {
                OperandValue::Pair(old, ok)
            };
            bx.store_operand(pair, dest);
            return true;
        }
        return false;
    }

    let rmw_table: &[(&str, obsidian::ir::AtomicRmwOp)] = &[
        ("xadd_", obsidian::ir::AtomicRmwOp::Add),
        ("xsub_", obsidian::ir::AtomicRmwOp::Sub),
        ("and_", obsidian::ir::AtomicRmwOp::And),
        ("or_", obsidian::ir::AtomicRmwOp::Or),
        ("xor_", obsidian::ir::AtomicRmwOp::Xor),
        ("nand_", obsidian::ir::AtomicRmwOp::Nand),
        ("xchg_", obsidian::ir::AtomicRmwOp::Xchg),
        ("max_", obsidian::ir::AtomicRmwOp::MaxS),
        ("min_", obsidian::ir::AtomicRmwOp::MinS),
        ("umax_", obsidian::ir::AtomicRmwOp::MaxU),
        ("umin_", obsidian::ir::AtomicRmwOp::MinU),
    ];
    for &(prefix, rmw_op) in rmw_table {
        if let Some(ord_str) = rest.strip_prefix(prefix) {
            if args.len() == 2
                && let (OperandValue::Immediate(ptr), OperandValue::Immediate(val)) =
                    (args[0].val, args[1].val)
            {
                let old = bx.atomic_rmw(rmw_op, parse_mem_order(ord_str), ptr, val);
                bx.store_operand(OperandValue::Immediate(old), dest);
                return true;
            }
            return false;
        }
    }
    false
}

fn codegen_primitive_op_trait<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    def_id: DefId,
    _fn_args: GenericArgsRef<'tcx>,
    args: &[OperandRef<'tcx, ObsVal>],
    dest: PlaceRef<'tcx, ObsVal>,
) -> bool {
    let tcx = bx.cx.tcx;
    let method = tcx.item_name(def_id);
    let name = method.as_str();
    let assign_binop = match name {
        "addAssign" | "add_assign" => Some(BinOp::Add),
        "subAssign" | "sub_assign" => Some(BinOp::Sub),
        "mulAssign" | "mul_assign" => Some(BinOp::Mul),
        "divAssign" | "div_assign" => Some(BinOp::Div),
        "remAssign" | "rem_assign" => Some(BinOp::Rem),
        "bitAndAssign" | "bitand_assign" => Some(BinOp::BitAnd),
        "bitOrAssign" | "bitor_assign" => Some(BinOp::BitOr),
        "bitXorAssign" | "bitxor_assign" => Some(BinOp::BitXor),
        "shlAssign" | "shl_assign" => Some(BinOp::Shl),
        "shrAssign" | "shr_assign" => Some(BinOp::Shr),
        _ => None,
    };

    if let Some(op) = assign_binop
        && args.len() == 2
        && let OperandValue::Immediate(ptr) = args[0].val
        && let TyKind::Ref(_, inner_ty, _) = *args[0].layout.ty.kind()
    {
        let place = PlaceRef::new_sized(ptr, bx.cx.layout_of(inner_ty));
        let cur = bx.load_operand(place);
        let res = bx.codegen_binary_op(op, cur, args[1], place.layout.ty);
        bx.store_operand(res, place);
        return true;
    }

    let Some(parent) = tcx.opt_parent(def_id) else {
        return false;
    };
    let Some(kind) = op_trait(tcx, parent) else {
        return false;
    };

    match kind {
        OpTrait::Arith | OpTrait::Bit | OpTrait::Shift if args.len() == 2 => {
            let op = match name {
                "add" => BinOp::Add,
                "sub" => BinOp::Sub,
                "mul" => BinOp::Mul,
                "div" => BinOp::Div,
                "rem" => BinOp::Rem,
                "bitAnd" | "bitand" => BinOp::BitAnd,
                "bitOr" | "bitor" => BinOp::BitOr,
                "bitXor" | "bitxor" => BinOp::BitXor,
                "shl" => BinOp::Shl,
                "shr" => BinOp::Shr,
                _ => return false,
            };
            let res = bx.codegen_binary_op(op, args[0], args[1], dest.layout.ty);
            bx.store_operand(res, dest);
            true
        }
        OpTrait::Neg | OpTrait::Not if args.len() == 1 => {
            let op = if kind == OpTrait::Neg {
                UnOp::Neg
            } else {
                UnOp::Not
            };
            let res = bx.codegen_unary_op(op, args[0], dest.layout.ty);
            bx.store_operand(res, dest);
            true
        }
        OpTrait::Cmp if args.len() == 2 => {
            let lhs = deref_scalar_arg(bx, args[0]);
            let rhs = deref_scalar_arg(bx, args[1]);
            match name {
                "eq" | "ne" | "lt" | "le" | "gt" | "ge" => {
                    let op = match name {
                        "eq" => BinOp::Eq,
                        "ne" => BinOp::Ne,
                        "lt" => BinOp::Lt,
                        "le" => BinOp::Le,
                        "gt" => BinOp::Gt,
                        _ => BinOp::Ge,
                    };
                    let res = bx.codegen_binary_op(op, lhs, rhs, dest.layout.ty);
                    bx.store_operand(res, dest);
                    true
                }
                "partialCmp" | "partial_cmp" | "cmp" => {
                    codegen_partial_cmp(bx, lhs, rhs, dest);
                    true
                }
                _ => false,
            }
        }
        _ => false,
    }
}

fn deref_scalar_arg<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    arg: OperandRef<'tcx, ObsVal>,
) -> OperandRef<'tcx, ObsVal> {
    if let TyKind::Ref(_, inner, _) = *arg.layout.ty.kind() {
        let inner_layout = bx.cx.layout_of(inner);
        if let OperandValue::Immediate(ptr) = arg.val
            && !inner_layout.is_unsized()
        {
            return bx.load_operand(PlaceRef::new_sized(ptr, inner_layout));
        }
    }
    arg
}

fn codegen_partial_cmp<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    lhs: OperandRef<'tcx, ObsVal>,
    rhs: OperandRef<'tcx, ObsVal>,
    dest: PlaceRef<'tcx, ObsVal>,
) {
    let tcx = bx.cx.tcx;
    let Some(ordering_def) = tcx.lang_items().get(LangItem::Ordering) else {
        bx.call_panic_abort("missing Ordering lang item");
        return;
    };
    let ord_adt: AdtDef<'tcx> = tcx.adt_def(ordering_def);
    let variant_discr = |vname: &str| -> u128 {
        let v = ord_adt
            .variants()
            .iter()
            .position(|v| v.name.as_str() == vname)
            .unwrap_or(0);
        discriminant_value(tcx, ord_adt, v) as u128
    };

    let lt_op = bx.codegen_binary_op(BinOp::Lt, lhs, rhs, tcx.types.bool);
    let gt_op = bx.codegen_binary_op(BinOp::Gt, lhs, rhs, tcx.types.bool);
    let eq_op = bx.codegen_binary_op(BinOp::Eq, lhs, rhs, tcx.types.bool);

    let (
        OperandValue::Immediate(is_lt),
        OperandValue::Immediate(is_gt),
        OperandValue::Immediate(is_eq),
    ) = (lt_op, gt_op, eq_op)
    else {
        return;
    };

    let dest_ty: Ty<'tcx> = dest.layout.ty;
    if let TyKind::Adt(adt, _) = *dest_ty.kind()
        && adt.did() == ordering_def
    {
        let lt_v = bx.cx.const_i8(variant_discr("Less") as i8);
        let eq_v = bx.cx.const_i8(variant_discr("Equal") as i8);
        let gt_v = bx.cx.const_i8(variant_discr("Greater") as i8);
        let sel = bx.select(is_lt, lt_v, bx.select(is_gt, gt_v, eq_v));
        bx.store(sel, dest.val.llval, dest.val.align);
        return;
    }

    let lt_val = variant_discr("Less");
    let eq_val = variant_discr("Equal");
    let gt_val = variant_discr("Greater");
    let ord_sel = bx.select(
        is_lt,
        bx.cx.const_u8(lt_val as u8),
        bx.select(
            is_gt,
            bx.cx.const_u8(gt_val as u8),
            bx.cx.const_u8(eq_val as u8),
        ),
    );
    let some_idx = tcx
        .lang_items()
        .get(LangItem::OptionSome)
        .and_then(|d| {
            if let TyKind::Adt(opt_adt, _) = *dest_ty.kind() {
                opt_adt.variants().iter().position(|v| v.def_id == d)
            } else {
                None
            }
        })
        .unwrap_or(1);
    let none_idx = 1usize.saturating_sub(some_idx);

    let valid = bx.or(is_lt, bx.or(is_gt, is_eq));
    let var_layout = dest
        .layout
        .for_variant(&bx.cx.layout_cx, vsc_abi::VariantIdx::from_usize(some_idx));
    if var_layout.fields.count() > 0 {
        let foff = var_layout.fields.offset(0).bytes();
        let fptr = bx.ptradd(dest.val.llval, foff);
        let falign =
            vsc_codegen_ssa::mir::align_for_offset(dest.val.align, var_layout.fields.offset(0));
        bx.store(ord_sel, fptr, falign);
    }

    // Store selected discriminant (`Some` when `valid`, `None` when unordered NaN) without splitting basic blocks:
    let tmp_some = bx.alloca_layout(dest.layout, "cmp_some_tmp");
    if var_layout.fields.count() > 0 {
        let foff = var_layout.fields.offset(0).bytes();
        let fptr = bx.ptradd(tmp_some.val.llval, foff);
        let falign =
            vsc_codegen_ssa::mir::align_for_offset(tmp_some.val.align, var_layout.fields.offset(0));
        bx.store(ord_sel, fptr, falign);
    }
    bx.codegen_set_discriminant(tmp_some, some_idx);

    let tmp_none = bx.alloca_layout(dest.layout, "cmp_none_tmp");
    bx.codegen_set_discriminant(tmp_none, none_idx);

    let src_ptr = bx.select(valid, tmp_some.val.llval, tmp_none.val.llval);
    bx.memcpy(
        dest.val.llval,
        dest.val.align,
        src_ptr,
        dest.val.align,
        dest.layout.size.bytes(),
    );
}

fn load_obs_vec_arg<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    arg: &OperandRef<'tcx, ObsVal>,
    ty: obsidian::ir::Type,
) -> Option<obsidian::ir::Value> {
    match arg.val {
        OperandValue::Ref(pv) => Some(bx.with_func(|func| {
            let p = crate::builder::materialize_scalar(func, pv.llval.as_scalar());
            func.load(ty, p, 0)
        })),
        OperandValue::Immediate(v) => Some(bx.with_func(|func| {
            crate::builder::materialize_scalar(func, v.as_scalar())
        })),
        _ => None,
    }
}

fn load_obs_scalar_arg<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    arg: &OperandRef<'tcx, ObsVal>,
) -> Option<obsidian::ir::Value> {
    let OperandValue::Immediate(v) = arg.val else {
        return None;
    };
    Some(bx.with_func(|func| crate::builder::materialize_scalar(func, v.as_scalar())))
}

fn store_obs_vec_dest<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    dest: PlaceRef<'tcx, ObsVal>,
    val: obsidian::ir::Value,
    ty: obsidian::ir::Type,
) {
    bx.with_func(|func| {
        let p = crate::builder::materialize_scalar(func, dest.val.llval.as_scalar());
        func.store(ty, p, val, 0);
    });
}

fn codegen_gpu_cuda_intrinsic<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    name: &str,
    args: &[OperandRef<'tcx, ObsVal>],
    dest: PlaceRef<'tcx, ObsVal>,
) -> bool {
    use obsidian::ir::Type as T;
    use obsidian::ir::intrinsics::nvptx::NvptxIntrinsic as N;
    if bx.cx.target.arch != obsidian::ir::Arch::NvPtx64 {
        return false;
    }
    match name {
        "gpu_cuda_zero_f32x4" => {
            let res = bx.with_func(|f| {
                let z = f.iconst(T::I32, 0);
                f.v128_splat(obsidian::ir::SimdLane::I32x4, z)
            });
            store_obs_vec_dest(bx, dest, res, T::V128);
            true
        }
        "gpu_cuda_f32x4_lane0"
        | "gpu_cuda_f32x4_lane1"
        | "gpu_cuda_f32x4_lane2"
        | "gpu_cuda_f32x4_lane3" => {
            let [v] = args else { return false };
            let Some(vv) = load_obs_vec_arg(bx, v, T::V128) else { return false };
            let lane: u8 = match name {
                "gpu_cuda_f32x4_lane0" => 0,
                "gpu_cuda_f32x4_lane1" => 1,
                "gpu_cuda_f32x4_lane2" => 2,
                _ => 3,
            };
            let res = bx.with_func(|f| f.v128_extract_lane(obsidian::ir::SimdLane::F32x4, vv, lane));
            bx.store_operand(OperandValue::Immediate(ObsVal::ssa(res, T::F32)), dest);
            true
        }
        "gpu_cuda_mma_m16n8k8_f32_f16" => {
            let [a, b, c] = args else { return false };
            let (Some(av), Some(bv), Some(cv)) = (
                load_obs_vec_arg(bx, a, T::V64),
                load_obs_scalar_arg(bx, b),
                load_obs_vec_arg(bx, c, T::V128),
            ) else {
                return false;
            };
            let res = bx.with_func(|f| f.target_intrinsic(N::MmaM16n8k8F32F16.id(), &[av, bv, cv]));
            store_obs_vec_dest(bx, dest, res, T::V128);
            true
        }
        "gpu_cuda_mma_m16n8k8_f16_f16" => {
            let [a, b, c] = args else { return false };
            let (Some(av), Some(bv), Some(cv)) = (
                load_obs_vec_arg(bx, a, T::V64),
                load_obs_scalar_arg(bx, b),
                load_obs_vec_arg(bx, c, T::V64),
            ) else {
                return false;
            };
            let res = bx.with_func(|f| f.target_intrinsic(N::MmaM16n8k8F16F16.id(), &[av, bv, cv]));
            store_obs_vec_dest(bx, dest, res, T::V64);
            true
        }
        "gpu_cuda_mma_m16n8k16_f32_f16" | "gpu_cuda_mma_m16n8k16_f32_bf16" => {
            let [a, b, c] = args else { return false };
            let (Some(av), Some(bv), Some(cv)) = (
                load_obs_vec_arg(bx, a, T::V128),
                load_obs_vec_arg(bx, b, T::V64),
                load_obs_vec_arg(bx, c, T::V128),
            ) else {
                return false;
            };
            let id = if name == "gpu_cuda_mma_m16n8k16_f32_bf16" {
                N::MmaM16n8k16F32Bf16.id()
            } else {
                N::MmaM16n8k16F32F16.id()
            };
            let res = bx.with_func(|f| f.target_intrinsic(id, &[av, bv, cv]));
            store_obs_vec_dest(bx, dest, res, T::V128);
            true
        }
        "gpu_cuda_ldmatrix_x1" | "gpu_cuda_ldmatrix_x1_trans" => {
            let [p] = args else { return false };
            let Some(pv) = load_obs_scalar_arg(bx, p) else { return false };
            let id = if name == "gpu_cuda_ldmatrix_x1_trans" {
                N::LdMatrixX1Trans.id()
            } else {
                N::LdMatrixX1.id()
            };
            let res = bx.with_func(|f| f.target_intrinsic(id, &[pv]));
            bx.store_operand(OperandValue::Immediate(ObsVal::ssa(res, T::I32)), dest);
            true
        }
        "gpu_cuda_ldmatrix_x2" | "gpu_cuda_ldmatrix_x2_trans" => {
            let [p] = args else { return false };
            let Some(pv) = load_obs_scalar_arg(bx, p) else { return false };
            let id = if name == "gpu_cuda_ldmatrix_x2_trans" {
                N::LdMatrixX2Trans.id()
            } else {
                N::LdMatrixX2.id()
            };
            let res = bx.with_func(|f| f.target_intrinsic(id, &[pv]));
            store_obs_vec_dest(bx, dest, res, T::V64);
            true
        }
        "gpu_cuda_ldmatrix_x4" | "gpu_cuda_ldmatrix_x4_trans" => {
            let [p] = args else { return false };
            let Some(pv) = load_obs_scalar_arg(bx, p) else { return false };
            let id = if name == "gpu_cuda_ldmatrix_x4_trans" {
                N::LdMatrixX4Trans.id()
            } else {
                N::LdMatrixX4.id()
            };
            let res = bx.with_func(|f| f.target_intrinsic(id, &[pv]));
            store_obs_vec_dest(bx, dest, res, T::V128);
            true
        }
        "gpu_cuda_cp_async_ca_16" | "gpu_cuda_cp_async_cg_16" => {
            let [dst, src] = args else { return false };
            let (Some(dv), Some(sv)) = (load_obs_scalar_arg(bx, dst), load_obs_scalar_arg(bx, src)) else {
                return false;
            };
            let id = if name == "gpu_cuda_cp_async_cg_16" {
                N::CpAsyncCg16.id()
            } else {
                N::CpAsyncCa16.id()
            };
            bx.with_func(|f| {
                f.target_intrinsic(id, &[dv, sv]);
            });
            true
        }
        "gpu_cuda_cp_async_commit"
        | "gpu_cuda_cp_async_wait_all"
        | "gpu_cuda_cp_async_wait_0"
        | "gpu_cuda_cp_async_wait_1" => {
            let id = match name {
                "gpu_cuda_cp_async_commit" => N::CpAsyncCommit.id(),
                "gpu_cuda_cp_async_wait_all" => N::CpAsyncWaitAll.id(),
                "gpu_cuda_cp_async_wait_0" => N::CpAsyncWait0.id(),
                _ => N::CpAsyncWait1.id(),
            };
            bx.with_func(|f| {
                f.target_intrinsic(id, &[]);
            });
            true
        }
        _ => false,
    }
}

fn codegen_gpu_metal_intrinsic<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    name: &str,
    args: &[OperandRef<'tcx, ObsVal>],
    dest: PlaceRef<'tcx, ObsVal>,
) -> bool {
    use obsidian::ir::Type as T;
    use obsidian::ir::intrinsics::air::AirIntrinsic as A;
    if bx.cx.target.arch != obsidian::ir::Arch::Air64 {
        return false;
    }
    match name {
        "gpu_metal_matrix8x8_zero_f32" | "gpu_metal_matrix8x8_zero_f16" => {
            let id = if name.ends_with("f16") {
                A::SimdgroupMatrix8x8ZeroF16.id()
            } else {
                A::SimdgroupMatrix8x8ZeroF32.id()
            };
            let res = bx.with_func(|f| f.target_intrinsic(id, &[]));
            bx.store_operand(OperandValue::Immediate(ObsVal::ssa(res, T::Handle)), dest);
            true
        }
        "gpu_metal_matrix8x8_load_f32" | "gpu_metal_matrix8x8_load_f16" => {
            let [ptr, stride] = args else { return false };
            let (Some(pv), Some(sv)) = (load_obs_scalar_arg(bx, ptr), load_obs_scalar_arg(bx, stride)) else {
                return false;
            };
            let id = if name.ends_with("f16") {
                A::SimdgroupMatrix8x8LoadF16.id()
            } else {
                A::SimdgroupMatrix8x8LoadF32.id()
            };
            let res = bx.with_func(|f| f.target_intrinsic(id, &[pv, sv]));
            bx.store_operand(OperandValue::Immediate(ObsVal::ssa(res, T::Handle)), dest);
            true
        }
        "gpu_metal_matrix8x8_mma_f32"
        | "gpu_metal_matrix8x8_mma_f16"
        | "gpu_metal_matrix8x8_mma_f16_f32" => {
            let [a, b, c] = args else { return false };
            let (Some(av), Some(bv), Some(cv)) = (
                load_obs_scalar_arg(bx, a),
                load_obs_scalar_arg(bx, b),
                load_obs_scalar_arg(bx, c),
            ) else {
                return false;
            };
            let id = match name {
                "gpu_metal_matrix8x8_mma_f16" => A::SimdgroupMatrix8x8MmaF16.id(),
                "gpu_metal_matrix8x8_mma_f16_f32" => A::SimdgroupMatrix8x8MmaF16F32.id(),
                _ => A::SimdgroupMatrix8x8MmaF32.id(),
            };
            let res = bx.with_func(|f| f.target_intrinsic(id, &[av, bv, cv]));
            bx.store_operand(OperandValue::Immediate(ObsVal::ssa(res, T::Handle)), dest);
            true
        }
        "gpu_metal_matrix8x8_store_f32" | "gpu_metal_matrix8x8_store_f16" => {
            let [mat, ptr, stride] = args else { return false };
            let (Some(mv), Some(pv), Some(sv)) = (
                load_obs_scalar_arg(bx, mat),
                load_obs_scalar_arg(bx, ptr),
                load_obs_scalar_arg(bx, stride),
            ) else {
                return false;
            };
            let id = if name.ends_with("f16") {
                A::SimdgroupMatrix8x8StoreF16.id()
            } else {
                A::SimdgroupMatrix8x8StoreF32.id()
            };
            bx.with_func(|f| {
                f.target_intrinsic(id, &[mv, pv, sv]);
            });
            true
        }
        _ => false,
    }
}
