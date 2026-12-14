//! Barrier and subgroup uniformity analysis (`proposed_vertex_gpu.md` §4.4).
//!
//! `gpu.barrier()` requires every thread in the group to reach the call
//! (workgroup-uniform control flow), and `gpu/subgroup` operations require
//! every lane in the subgroup to reach them (subgroup-uniform control flow).
//!
//! For each kernel instance, we compute post-dominators on the MIR CFG and run
//! a forward fixpoint over a 3-point uniformity lattice:
//!
//!   `GroupUniform < SubgroupUniform < NonUniform`
//!
//! A branch on a value with uniformity `u` taints the control flow of every
//! block strictly between the branch and its immediate post-dominator with `u`.
//! Any value written in a tainted block inherits that taint, and device/group
//! memory loads are `NonUniform`, while thread-local stack references (such as
//! `&mut iter` in `for k in 0..n`) preserve the uniformity of their target
//! local.

use std::collections::VecDeque;

use vsc_data_structures::{FxHashMap, FxHashSet};
use vsc_hir::def::DefKind;
use vsc_middle::mir::*;
use vsc_middle::ty::{Instance, InstanceKind, TyCtxt, TyKind};
use vsc_mir_dataflow::place_ty;
use vsc_span::Span;

use crate::device_check::instance_name;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
enum Uniformity {
    /// Same value / control-flow state for every thread in the workgroup.
    GroupUniform = 0,
    /// Same across every lane of a subgroup, but may differ between subgroups.
    SubgroupUniform = 1,
    /// May differ between threads/lanes in the same subgroup.
    NonUniform = 2,
}

impl Uniformity {
    fn join(self, other: Self) -> Self {
        if self >= other { self } else { other }
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
struct CallKey<'tcx> {
    inst: Instance<'tcx>,
    entry_cf: Uniformity,
    arg_vals: Vec<Uniformity>,
    arg_mems: Vec<Uniformity>,
}

#[derive(Clone, Debug)]
struct FnSummary {
    ret_val: Uniformity,
    ret_mem: Uniformity,
    /// Uniformity written through each parameter (for `&mut` locals).
    param_writes: Vec<Uniformity>,
}

struct Frame<'tcx> {
    inst: Instance<'tcx>,
    call_span: Span,
}

struct Checker<'tcx> {
    tcx: TyCtxt<'tcx>,
    kernel: Instance<'tcx>,
    /// Active call stack (for recursion breaking and diagnostic spans/paths).
    stack: Vec<Frame<'tcx>>,
    /// Memoized summaries for already-analyzed `(inst, entry_cf, args)`.
    cache: FxHashMap<CallKey<'tcx>, FnSummary>,
    /// Errors already emitted for this kernel, keyed by `(span, op_name)`.
    reported: FxHashSet<(Span, &'static str)>,
}

/// Checks barrier and subgroup uniformity for `kernel` and everything it calls.
pub fn check_kernel<'tcx>(tcx: TyCtxt<'tcx>, kernel: Instance<'tcx>) {
    let def_id = kernel.def_id();
    if !tcx.has_body(def_id) {
        return;
    }
    let body = tcx.optimized_mir(def_id);
    // Kernel parameters: values/lengths are uniform across the group, while
    // memory behind references/slices is shared device memory (NonUniform).
    let mut arg_vals = Vec::with_capacity(body.arg_count);
    let mut arg_mems = Vec::with_capacity(body.arg_count);
    for i in 1..=body.arg_count {
        let ty = kernel.instantiate_ty(tcx, body.local_decls[Local::from_usize(i)].ty);
        arg_vals.push(Uniformity::GroupUniform);
        let mem = match *ty.kind() {
            TyKind::Ref(..) | TyKind::RawPtr(..) => Uniformity::NonUniform,
            _ => Uniformity::GroupUniform,
        };
        arg_mems.push(mem);
    }

    let mut checker = Checker {
        tcx,
        kernel,
        stack: Vec::new(),
        cache: FxHashMap::default(),
        reported: FxHashSet::default(),
    };
    let key = CallKey {
        inst: kernel,
        entry_cf: Uniformity::GroupUniform,
        arg_vals,
        arg_mems,
    };
    checker.analyze(&key, tcx.def_span(def_id));
}

impl<'tcx> Checker<'tcx> {
    fn analyze(&mut self, key: &CallKey<'tcx>, call_span: Span) -> FnSummary {
        if let Some(s) = self.cache.get(key) {
            return s.clone();
        }
        // Break recursive cycles (possible on nvptx64) conservatively.
        if self.stack.iter().any(|f| f.inst == key.inst) {
            return FnSummary {
                ret_val: Uniformity::NonUniform,
                ret_mem: Uniformity::NonUniform,
                param_writes: vec![Uniformity::NonUniform; key.arg_vals.len()],
            };
        }

        let def_id = match key.inst.def {
            InstanceKind::Item(d) | InstanceKind::ReifyShim(d) | InstanceKind::FnPtrShim(d, _) => d,
            _ => {
                return FnSummary {
                    ret_val: key.entry_cf,
                    ret_mem: Uniformity::NonUniform,
                    param_writes: vec![Uniformity::GroupUniform; key.arg_vals.len()],
                };
            }
        };
        let has_body = self.tcx.has_body(def_id)
            || def_id
                .as_local()
                .is_some_and(|l| matches!(self.tcx.defs[l].kind, DefKind::Closure | DefKind::Coroutine));
        if !has_body {
            let joined = key
                .arg_vals
                .iter()
                .copied()
                .fold(key.entry_cf, Uniformity::join);
            return FnSummary {
                ret_val: joined,
                ret_mem: Uniformity::NonUniform,
                param_writes: vec![joined; key.arg_vals.len()],
            };
        }

        self.stack.push(Frame { inst: key.inst, call_span });
        let body = self.tcx.optimized_mir(def_id);
        let n_blocks = body.basic_blocks.len();
        let n_locals = body.local_decls.len();

        let ipdom = compute_ipdom(body);
        let branch_regions = compute_branch_regions(body, &ipdom);

        let mut val = vec![Uniformity::GroupUniform; n_locals];
        let mut mem = vec![Uniformity::GroupUniform; n_locals];
        for (i, (&v, &m)) in key.arg_vals.iter().zip(key.arg_mems.iter()).enumerate() {
            let local_idx = i + 1;
            if local_idx < n_locals {
                val[local_idx] = v;
                mem[local_idx] = m;
            }
        }

        // Track when a local holds a reference directly to another local (e.g. `&mut iter`),
        // so writes through it taint the underlying local.
        let mut ref_origin: Vec<Option<usize>> = vec![None; n_locals];
        let mut cf = vec![key.entry_cf; n_blocks];
        let mut cf_branch_span: Vec<Option<Span>> = vec![None; n_blocks];
        let mut param_writes = vec![Uniformity::GroupUniform; key.arg_vals.len()];

        // Phase 1: monotone fixpoint (no diagnostics yet).
        for _iter in 0..64 {
            let mut changed = false;

            for (bb_idx, bb_data) in body.basic_blocks.iter().enumerate() {
                let bb_cf = cf[bb_idx];
                for stmt in &bb_data.statements {
                    if let StatementKind::Assign(pair) = &stmt.kind {
                        let (lhs, rhs) = &**pair;
                        let (rv, rm, origin) = eval_rvalue(rhs, &val, &mem, &ref_origin);
                        let lhs_idx = lhs.local.as_usize();
                        if lhs.projection.iter().any(|p| matches!(p, PlaceElem::Deref)) {
                            let w = rv.join(bb_cf);
                            if let Some(orig) = ref_origin[lhs_idx] {
                                let nv = val[orig].join(w);
                                if nv != val[orig] {
                                    val[orig] = nv;
                                    changed = true;
                                }
                            }
                            let nm = mem[lhs_idx].join(w);
                            if nm != mem[lhs_idx] {
                                mem[lhs_idx] = nm;
                                changed = true;
                            }
                            if lhs_idx >= 1 && lhs_idx <= param_writes.len() {
                                let pw = param_writes[lhs_idx - 1].join(w);
                                if pw != param_writes[lhs_idx - 1] {
                                    param_writes[lhs_idx - 1] = pw;
                                    changed = true;
                                }
                            }
                        } else {
                            let idx_u = place_index_uniformity(lhs, &val);
                            let nv = val[lhs_idx].join(rv).join(bb_cf).join(idx_u);
                            if nv != val[lhs_idx] {
                                val[lhs_idx] = nv;
                                changed = true;
                            }
                            let nm = mem[lhs_idx].join(rm);
                            if nm != mem[lhs_idx] {
                                mem[lhs_idx] = nm;
                                changed = true;
                            }
                            if lhs.projection.is_empty() && ref_origin[lhs_idx].is_none() && origin.is_some() {
                                ref_origin[lhs_idx] = origin;
                                changed = true;
                            }
                        }
                    }
                }

                let term = bb_data.terminator();
                match &term.kind {
                    TerminatorKind::SwitchInt { discr, .. } => {
                        let du = eval_operand(discr, &val, &mem).0.join(bb_cf);
                        if du > Uniformity::GroupUniform {
                            for &dep_bb in &branch_regions[bb_idx] {
                                let nc = cf[dep_bb].join(du);
                                if nc != cf[dep_bb] {
                                    cf[dep_bb] = nc;
                                    if cf_branch_span[dep_bb].is_none() {
                                        cf_branch_span[dep_bb] = Some(term.span);
                                    }
                                    changed = true;
                                }
                            }
                        }
                    }
                    TerminatorKind::Call { func, args, destination, .. } => {
                        let (ret_v, ret_m, writes) =
                            self.eval_call(key.inst, body, func, args, bb_cf, term.span, &val, &mem, false, cf_branch_span[bb_idx]);
                        let dst_idx = destination.local.as_usize();
                        let nv = val[dst_idx].join(ret_v).join(bb_cf);
                        if nv != val[dst_idx] {
                            val[dst_idx] = nv;
                            changed = true;
                        }
                        let nm = mem[dst_idx].join(ret_m);
                        if nm != mem[dst_idx] {
                            mem[dst_idx] = nm;
                            changed = true;
                        }
                        for (arg, w) in args.iter().zip(writes.iter()) {
                            if *w > Uniformity::GroupUniform
                                && let Some(arg_local) = operand_local(arg)
                            {
                                let nm = mem[arg_local].join(*w);
                                if nm != mem[arg_local] {
                                    mem[arg_local] = nm;
                                    changed = true;
                                }
                                if let Some(orig) = ref_origin[arg_local] {
                                    let nv = val[orig].join(*w);
                                    if nv != val[orig] {
                                        val[orig] = nv;
                                        changed = true;
                                    }
                                }
                                if arg_local >= 1 && arg_local <= param_writes.len() {
                                    let pw = param_writes[arg_local - 1].join(*w);
                                    if pw != param_writes[arg_local - 1] {
                                        param_writes[arg_local - 1] = pw;
                                        changed = true;
                                    }
                                }
                            }
                        }
                    }
                    _ => {}
                }
            }

            if !changed {
                break;
            }
        }

        // Phase 2: check all barrier / subgroup calls with final converged CF uniformities.
        for (bb_idx, bb_data) in body.basic_blocks.iter().enumerate() {
            let term = bb_data.terminator();
            if let TerminatorKind::Call { func, args, .. } = &term.kind {
                let _ = self.eval_call(
                    key.inst,
                    body,
                    func,
                    args,
                    cf[bb_idx],
                    term.span,
                    &val,
                    &mem,
                    true,
                    cf_branch_span[bb_idx],
                );
            }
        }

        self.stack.pop();

        let summary = FnSummary {
            ret_val: if n_locals > 0 { val[0] } else { Uniformity::GroupUniform },
            ret_mem: if n_locals > 0 { mem[0] } else { Uniformity::GroupUniform },
            param_writes,
        };
        self.cache.insert(key.clone(), summary.clone());
        summary
    }

    #[allow(clippy::too_many_arguments)]
    fn eval_call(
        &mut self,
        caller: Instance<'tcx>,
        body: &Body<'tcx>,
        func: &Operand<'tcx>,
        args: &[Operand<'tcx>],
        bb_cf: Uniformity,
        call_span: Span,
        val: &[Uniformity],
        mem: &[Uniformity],
        emit_errors: bool,
        branch_span: Option<Span>,
    ) -> (Uniformity, Uniformity, Vec<Uniformity>) {
        let tcx = self.tcx;
        let raw_ty = match func {
            Operand::Copy(p) | Operand::Move(p) => place_ty(tcx, body, p),
            Operand::Constant(c) => c.ty,
        };
        let fn_ty = caller.instantiate_ty(tcx, raw_ty);

        let mut arg_vals = Vec::with_capacity(args.len());
        let mut arg_mems = Vec::with_capacity(args.len());
        for a in args {
            let (av, am) = eval_operand(a, val, mem);
            arg_vals.push(av);
            arg_mems.push(am);
        }

        let callee = match *fn_ty.kind() {
            TyKind::FnDef(def, c_args) => match Instance::try_resolve(tcx, def, c_args) {
                Some(i) => i,
                None => return (Uniformity::GroupUniform, Uniformity::GroupUniform, vec![Uniformity::GroupUniform; args.len()]),
            },
            TyKind::Closure(c, c_args) => Instance::new_raw(c, c_args),
            _ => {
                // Indirect call (only possible on nvptx64): conservatively non-uniform.
                return (Uniformity::NonUniform, Uniformity::NonUniform, vec![Uniformity::NonUniform; args.len()]);
            }
        };

        if matches!(callee.def, InstanceKind::DropGlue(_, None)) || tcx.is_panic_entry(callee.def_id()) {
            return (Uniformity::GroupUniform, Uniformity::GroupUniform, vec![Uniformity::GroupUniform; args.len()]);
        }

        if let Some(intr_sym) = tcx.intrinsic_name(callee.def_id()) {
            let name = intr_sym.as_str();
            if emit_errors {
                self.check_intrinsic_uniformity(name, bb_cf, call_span, branch_span);
            }
            return eval_intrinsic_uniformity(name, &arg_vals, &arg_mems, bb_cf);
        }

        let sub_key = CallKey {
            inst: callee,
            entry_cf: bb_cf,
            arg_vals,
            arg_mems,
        };
        let s = self.analyze(&sub_key, call_span);
        (s.ret_val, s.ret_mem, s.param_writes)
    }

    fn check_intrinsic_uniformity(
        &mut self,
        intr: &str,
        bb_cf: Uniformity,
        call_span: Span,
        branch_span: Option<Span>,
    ) {
        let Some((required, display_name)) = required_cf_uniformity(intr) else {
            return;
        };
        if bb_cf <= required {
            return;
        }
        // Attribute the error to the innermost user call site rather than
        // inside `core/gpu`'s wrapper functions.
        let report_span = self.user_call_span(call_span);
        if !self.reported.insert((report_span, display_name)) {
            return;
        }
        let kname = instance_name(self.tcx, self.kernel);
        let scope = match required {
            Uniformity::GroupUniform => "every thread in the group",
            Uniformity::SubgroupUniform => "every lane in the subgroup",
            Uniformity::NonUniform => return,
        };
        let msg = format!(
            "kernel `{kname}`: `{display_name}` cannot be called in non-uniform control flow"
        );
        let mut err = self.tcx.dcx().struct_span_err(report_span, msg);
        err.note(format!(
            "`{display_name}` requires {scope} to reach it, but control flow here depends on a thread's ID or on memory"
        ));
        if let Some(bs) = branch_span
            && bs != report_span
            && !bs.is_dummy()
        {
            err.span_note(bs, "control flow diverges here");
        }
        err.emit();
    }

    fn user_call_span(&self, inner_span: Span) -> Span {
        // Walk from innermost frame outward until we leave dependency (`core`) code.
        for frame in self.stack.iter().rev() {
            let is_dep = frame
                .inst
                .def_id()
                .as_local()
                .is_some_and(|l| self.tcx.is_dependency_def(l));
            if !is_dep {
                // If the innermost frame itself is user code, use `inner_span`;
                // otherwise use the call span that entered dependency code.
                return if frame.inst == self.stack.last().unwrap().inst {
                    inner_span
                } else {
                    self.stack
                        .windows(2)
                        .find(|w| w[0].inst == frame.inst)
                        .map_or(inner_span, |w| w[1].call_span)
                };
            }
        }
        inner_span
    }
}

/// Minimum control-flow uniformity required to call a GPU intrinsic.
fn required_cf_uniformity(intr: &str) -> Option<(Uniformity, &'static str)> {
    match intr {
        "gpu_barrier" => Some((Uniformity::GroupUniform, "gpu.barrier()")),
        "gpu_subgroup_barrier" => Some((Uniformity::SubgroupUniform, "subgroup.barrier()")),
        "gpu_reduce_add" => Some((Uniformity::SubgroupUniform, "subgroup.sum")),
        "gpu_reduce_min" => Some((Uniformity::SubgroupUniform, "subgroup.min")),
        "gpu_reduce_max" => Some((Uniformity::SubgroupUniform, "subgroup.max")),
        "gpu_scan_incl_add" => Some((Uniformity::SubgroupUniform, "subgroup.inclusiveSum")),
        "gpu_scan_excl_add" => Some((Uniformity::SubgroupUniform, "subgroup.exclusiveSum")),
        "gpu_shuffle" => Some((Uniformity::SubgroupUniform, "subgroup.shuffle")),
        "gpu_shuffle_xor" => Some((Uniformity::SubgroupUniform, "subgroup.shuffleXor")),
        "gpu_shuffle_up" => Some((Uniformity::SubgroupUniform, "subgroup.shuffleUp")),
        "gpu_shuffle_down" => Some((Uniformity::SubgroupUniform, "subgroup.shuffleDown")),
        "gpu_broadcast" => Some((Uniformity::SubgroupUniform, "subgroup.broadcast")),
        "gpu_broadcast_first" => Some((Uniformity::SubgroupUniform, "subgroup.broadcastFirst")),
        "gpu_ballot" => Some((Uniformity::SubgroupUniform, "subgroup.ballot")),
        "gpu_any" => Some((Uniformity::SubgroupUniform, "subgroup.any")),
        "gpu_all" => Some((Uniformity::SubgroupUniform, "subgroup.all")),
        "gpu_is_first" => Some((Uniformity::SubgroupUniform, "subgroup.isFirst()")),
        "gpu_cuda_mma_m16n8k8_f32_f16"
        | "gpu_cuda_mma_m16n8k8_f16_f16"
        | "gpu_cuda_mma_m16n8k16_f32_f16" => Some((Uniformity::SubgroupUniform, "cuda.mma")),
        "gpu_cuda_ldmatrix_x1"
        | "gpu_cuda_ldmatrix_x1_trans"
        | "gpu_cuda_ldmatrix_x2"
        | "gpu_cuda_ldmatrix_x2_trans"
        | "gpu_cuda_ldmatrix_x4"
        | "gpu_cuda_ldmatrix_x4_trans" => Some((Uniformity::SubgroupUniform, "cuda.ldmatrix")),
        "gpu_metal_matrix8x8_load_f32"
        | "gpu_metal_matrix8x8_load_f16"
        | "gpu_metal_matrix8x8_mma_f32"
        | "gpu_metal_matrix8x8_mma_f16"
        | "gpu_metal_matrix8x8_mma_f16_f32"
        | "gpu_metal_matrix8x8_store_f32"
        | "gpu_metal_matrix8x8_store_f16" => Some((Uniformity::SubgroupUniform, "metal.simdgroupMatrix")),
        _ => None,
    }
}

/// Output `(ret_val, ret_mem, param_writes)` uniformity for a compiler intrinsic.
fn eval_intrinsic_uniformity(
    intr: &str,
    arg_vals: &[Uniformity],
    arg_mems: &[Uniformity],
    bb_cf: Uniformity,
) -> (Uniformity, Uniformity, Vec<Uniformity>) {
    let no_writes = vec![Uniformity::GroupUniform; arg_vals.len()];
    match intr {
        // Workgroup-uniform GPU queries:
        "gpu_group_id_x"
        | "gpu_group_id_y"
        | "gpu_group_id_z"
        | "gpu_group_size_x"
        | "gpu_group_size_y"
        | "gpu_group_size_z"
        | "gpu_grid_groups_x"
        | "gpu_grid_groups_y"
        | "gpu_grid_groups_z"
        | "gpu_grid_size_x"
        | "gpu_grid_size_y"
        | "gpu_grid_size_z"
        | "gpu_subgroup_size"
        | "gpu_subgroups"
        | "gpu_is_cpu_backend" => (Uniformity::GroupUniform, Uniformity::GroupUniform, no_writes),

        // `group var` allocation: same pointer for the group, shared group memory behind it.
        "gpu_group_alloc" => (Uniformity::GroupUniform, Uniformity::NonUniform, no_writes),

        // Subgroup-uniform GPU queries / reductions / broadcasts / votes:
        "gpu_subgroup_id"
        | "gpu_reduce_add"
        | "gpu_reduce_min"
        | "gpu_reduce_max"
        | "gpu_broadcast"
        | "gpu_broadcast_first"
        | "gpu_ballot"
        | "gpu_any"
        | "gpu_all" => (Uniformity::SubgroupUniform, Uniformity::SubgroupUniform, no_writes),

        // Thread/lane-varying GPU queries and scans/shuffles:
        "gpu_thread_id_x"
        | "gpu_thread_id_y"
        | "gpu_thread_id_z"
        | "gpu_local_id_x"
        | "gpu_local_id_y"
        | "gpu_local_id_z"
        | "gpu_local_index"
        | "gpu_lane_id"
        | "gpu_is_first"
        | "gpu_scan_incl_add"
        | "gpu_scan_excl_add"
        | "gpu_shuffle"
        | "gpu_shuffle_xor"
        | "gpu_shuffle_up"
        | "gpu_shuffle_down"
        | "gpu_quad_lane_id"
        | "gpu_vertex_id"
        | "gpu_instance_id" => (Uniformity::NonUniform, Uniformity::NonUniform, no_writes),

        // Pointer offset preserves the pointer's memory-space uniformity.
        "ptr_add_bytes" => {
            let v = arg_vals.iter().copied().fold(bb_cf, Uniformity::join);
            let m = arg_mems.first().copied().unwrap_or(Uniformity::NonUniform);
            (v, m, no_writes)
        }

        // Atomics access shared memory.
        n if n.starts_with("atomic_") => {
            (Uniformity::NonUniform, Uniformity::NonUniform, vec![Uniformity::NonUniform; arg_vals.len()])
        }

        // Pure intrinsics (math, SIMD, bit ops, transmute, size_of, etc.):
        _ => {
            let v = arg_vals.iter().copied().fold(bb_cf, Uniformity::join);
            let m = arg_mems.iter().copied().fold(v, Uniformity::join);
            (v, m, no_writes)
        }
    }
}

fn operand_local(op: &Operand<'_>) -> Option<usize> {
    match op {
        Operand::Copy(p) | Operand::Move(p) if p.projection.is_empty() => Some(p.local.as_usize()),
        _ => None,
    }
}

fn place_index_uniformity(place: &Place<'_>, val: &[Uniformity]) -> Uniformity {
    let mut u = Uniformity::GroupUniform;
    for elem in &place.projection {
        if let PlaceElem::Index(idx) = elem {
            u = u.join(val[idx.as_usize()]);
        }
    }
    u
}

fn eval_place(place: &Place<'_>, val: &[Uniformity], mem: &[Uniformity]) -> (Uniformity, Uniformity) {
    let base = place.local.as_usize();
    let idx_u = place_index_uniformity(place, val);
    if place.projection.iter().any(|p| matches!(p, PlaceElem::Deref)) {
        // Dereferencing a pointer/reference reads from its pointee memory.
        let v = val[base].join(mem[base]).join(idx_u);
        (v, mem[base].join(idx_u))
    } else {
        (val[base].join(idx_u), mem[base])
    }
}

fn eval_operand(op: &Operand<'_>, val: &[Uniformity], mem: &[Uniformity]) -> (Uniformity, Uniformity) {
    match op {
        Operand::Constant(_) => (Uniformity::GroupUniform, Uniformity::GroupUniform),
        Operand::Copy(p) | Operand::Move(p) => eval_place(p, val, mem),
    }
}

fn eval_rvalue(
    rv: &Rvalue<'_>,
    val: &[Uniformity],
    mem: &[Uniformity],
    ref_origin: &[Option<usize>],
) -> (Uniformity, Uniformity, Option<usize>) {
    match rv {
        Rvalue::Use(op) | Rvalue::Cast(_, op, _) => {
            let (v, m) = eval_operand(op, val, mem);
            let origin = operand_local(op).and_then(|l| ref_origin[l]);
            (v, m, origin)
        }
        Rvalue::Repeat(op, _) | Rvalue::UnaryOp(_, op) | Rvalue::ClassNew(op) => {
            let (v, m) = eval_operand(op, val, mem);
            (v, m, None)
        }
        Rvalue::BinaryOp(_, ops) | Rvalue::CheckedBinaryOp(_, ops) => {
            let (v0, m0) = eval_operand(&ops.0, val, mem);
            let (v1, m1) = eval_operand(&ops.1, val, mem);
            (v0.join(v1), m0.join(m1), None)
        }
        Rvalue::Ref(_, place) | Rvalue::RawPtr(_, place) => {
            let base = place.local.as_usize();
            let idx_u = place_index_uniformity(place, val);
            if place.projection.iter().any(|p| matches!(p, PlaceElem::Deref)) {
                (val[base].join(idx_u), mem[base].join(idx_u), ref_origin[base])
            } else {
                // Address of a local variable: reading through this reference reads that local.
                (val[base].join(idx_u), val[base].join(idx_u), Some(base))
            }
        }
        Rvalue::Len(place) => {
            // Slice length comes from the fat-pointer metadata, not from device memory.
            (val[place.local.as_usize()], Uniformity::GroupUniform, None)
        }
        Rvalue::Discriminant(place) => {
            let (v, _) = eval_place(place, val, mem);
            (v, Uniformity::GroupUniform, None)
        }
        Rvalue::Aggregate(_, ops) => {
            let mut v = Uniformity::GroupUniform;
            let mut m = Uniformity::GroupUniform;
            for op in ops {
                let (ov, om) = eval_operand(op, val, mem);
                v = v.join(ov);
                m = m.join(om);
            }
            (v, m, None)
        }
    }
}

fn block_succs(term: &TerminatorKind<'_>) -> Vec<usize> {
    match term {
        TerminatorKind::Goto { target }
        | TerminatorKind::Assert { target, .. }
        | TerminatorKind::Drop { target, .. } => vec![target.as_usize()],
        TerminatorKind::SwitchInt { targets, .. } => {
            let mut s: Vec<usize> = targets.values.iter().map(|&(_, bb)| bb.as_usize()).collect();
            s.push(targets.otherwise.as_usize());
            s.sort_unstable();
            s.dedup();
            s
        }
        TerminatorKind::Call { target: Some(t), .. }
        | TerminatorKind::InlineAsm { target: Some(t), .. } => vec![t.as_usize()],
        TerminatorKind::Return
        | TerminatorKind::Unreachable
        | TerminatorKind::Call { target: None, .. }
        | TerminatorKind::InlineAsm { target: None, .. }
        | TerminatorKind::Yield { .. } => Vec::new(),
    }
}

/// Immediate post-dominator of each basic block, using `n_blocks` as the
/// synthetic `EXIT` node. Blocks that cannot reach `EXIT` map to `n_blocks`.
fn compute_ipdom(body: &Body<'_>) -> Vec<usize> {
    let n = body.basic_blocks.len();
    let exit = n;
    let mut succs: Vec<Vec<usize>> = Vec::with_capacity(n + 1);
    let mut preds: Vec<Vec<usize>> = vec![Vec::new(); n + 1];
    for (i, bb) in body.basic_blocks.iter().enumerate() {
        let mut s = block_succs(&bb.terminator().kind);
        if s.is_empty() {
            s.push(exit);
        }
        for &t in &s {
            preds[t].push(i);
        }
        succs.push(s);
    }
    succs.push(Vec::new()); // EXIT

    // Find blocks that can reach EXIT.
    let mut can_exit = vec![false; n + 1];
    let mut q = VecDeque::new();
    can_exit[exit] = true;
    q.push_back(exit);
    while let Some(u) = q.pop_front() {
        for &p in &preds[u] {
            if !can_exit[p] {
                can_exit[p] = true;
                q.push_back(p);
            }
        }
    }

    // Standard iterative post-dominator bitsets (stored as sorted Vec<usize> for small MIR CFGs).
    let all_exitable: Vec<usize> = (0..=n).filter(|&b| can_exit[b]).collect();
    let mut pdom: Vec<Vec<usize>> = vec![Vec::new(); n + 1];
    pdom[exit] = vec![exit];
    for b in 0..n {
        if can_exit[b] {
            pdom[b] = all_exitable.clone();
        }
    }

    loop {
        let mut changed = false;
        for b in (0..n).rev() {
            if !can_exit[b] {
                continue;
            }
            let mut inter: Option<Vec<usize>> = None;
            for &s in &succs[b] {
                if !can_exit[s] {
                    continue;
                }
                inter = Some(match inter {
                    None => pdom[s].clone(),
                    Some(cur) => intersect_sorted(&cur, &pdom[s]),
                });
            }
            let mut next = inter.unwrap_or_else(|| vec![exit]);
            if let Err(pos) = next.binary_search(&b) {
                next.insert(pos, b);
            }
            if next != pdom[b] {
                pdom[b] = next;
                changed = true;
            }
        }
        if !changed {
            break;
        }
    }

    let mut ipdom = vec![exit; n];
    for b in 0..n {
        if !can_exit[b] {
            continue;
        }
        let mut best = exit;
        let mut best_len = 0usize;
        for &d in &pdom[b] {
            if d != b && pdom[d].len() > best_len {
                best_len = pdom[d].len();
                best = d;
            }
        }
        ipdom[b] = best;
    }
    ipdom
}

fn intersect_sorted(a: &[usize], b: &[usize]) -> Vec<usize> {
    let mut out = Vec::new();
    let (mut i, mut j) = (0, 0);
    while i < a.len() && j < b.len() {
        match a[i].cmp(&b[j]) {
            std::cmp::Ordering::Equal => {
                out.push(a[i]);
                i += 1;
                j += 1;
            }
            std::cmp::Ordering::Less => i += 1,
            std::cmp::Ordering::Greater => j += 1,
        }
    }
    out
}

/// For each branching block `b`, the set of blocks reachable from `succ(b)`
/// before reconverging at `ipdom[b]`.
fn compute_branch_regions(body: &Body<'_>, ipdom: &[usize]) -> Vec<Vec<usize>> {
    let n = body.basic_blocks.len();
    let mut regions = vec![Vec::new(); n];
    for (b, bb) in body.basic_blocks.iter().enumerate() {
        let succs = block_succs(&bb.terminator().kind);
        if succs.len() < 2 {
            continue;
        }
        let stop = ipdom[b];
        let mut visited = vec![false; n];
        let mut q = VecDeque::new();
        for s in succs {
            if s < n && s != stop && !visited[s] {
                visited[s] = true;
                q.push_back(s);
            }
        }
        let mut region = Vec::new();
        while let Some(u) = q.pop_front() {
            region.push(u);
            for s in block_succs(&body.basic_blocks[BasicBlock::from_usize(u)].terminator().kind) {
                if s < n && s != stop && !visited[s] {
                    visited[s] = true;
                    q.push_back(s);
                }
            }
        }
        regions[b] = region;
    }
    regions
}
