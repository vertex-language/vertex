//! The device check (`proposed_vertex_gpu.md` §4.2): what a `kernel func`
//! reaches must run on the GPU it's built for.
//!
//! Walks the monomorphized call graph from each kernel, as the collector
//! does, keeping who called what, so an error names the path from the kernel:
//! "kernel `k` → `helper` → `f`: …". Two kinds of rule:
//!
//! - Every GPU target: no C (`extern`) functions, no thread-locals.
//! - Per target, from obsidian's capability table (§6.4): `air64` has no
//!   recursion, no indirect calls (`func` values, `dyn`), no inline `asm` and
//!   no `float64`. `nvptx64` has all four. AMD (`amdgpu-…`) has `float64`
//!   and none of the other three.
//!
//! A kernel that fails for AMD in a program built for a CPU is left out of
//! the AMD modules, with a warning (`proposed_vertex_amd.md` §4.3):
//! [`kernel_problems`] returns what would have been errors.
//!
//! The heap needs no rule: a GPU target builds against `core` only, so
//! `Vec`, `Box` and `string` don't resolve in the first place.

use std::collections::VecDeque;

use vsc_data_structures::{FxHashMap, FxHashSet};
use vsc_hir::def::DefKind;
use vsc_middle::middle::codegen_fn_attrs::CodegenFnAttrFlags;
use vsc_middle::mir::*;
use vsc_middle::ty::{FloatTy, Instance, InstanceKind, Ty, TyCtxt, TyKind};
use vsc_mir_dataflow::place_ty;
use vsc_session::gpu_target::{self, GpuTarget};
use vsc_span::Span;

/// What a GPU target can do beyond the portable core.
struct Caps {
    /// For messages: "Metal (air64)".
    name: &'static str,
    /// The target, for folding `gpuTargetIn`.
    target: GpuTarget,
    float64: bool,
    recursion: bool,
    indirect_calls: bool,
    inline_asm: bool,
}

fn caps(arch: &str) -> Option<Caps> {
    match arch {
        "air64" => Some(Caps {
            name: "Metal (air64)",
            target: gpu_target::METAL,
            float64: false,
            recursion: false,
            indirect_calls: false,
            inline_asm: false,
        }),
        "nvptx64" => Some(Caps {
            name: "NVIDIA (nvptx64)",
            target: gpu_target::CUDA,
            float64: true,
            recursion: true,
            indirect_calls: true,
            inline_asm: true,
        }),
        _ => {
            let (target, _) = gpu_target::HIP_FAMILIES.iter().find(|(_, triple)| *triple == arch)?;
            Some(Caps {
                name: "AMD (amdgpu)",
                target: *target,
                float64: true,
                recursion: false,
                indirect_calls: false,
                inline_asm: false,
            })
        }
    }
}

/// One function reached from a kernel: who reached it, and where.
#[derive(Clone, Copy)]
struct Edge<'tcx> {
    caller: Instance<'tcx>,
    span: Span,
}

struct Walk<'tcx> {
    tcx: TyCtxt<'tcx>,
    caps: Caps,
    kernel: Instance<'tcx>,
    /// The first caller of each function reached, for the path in messages.
    parent: FxHashMap<Instance<'tcx>, Edge<'tcx>>,
    /// Callees of each function with a body, for the recursion check.
    edges: FxHashMap<Instance<'tcx>, Vec<(Instance<'tcx>, Span)>>,
    /// (function, rule) pairs already reported.
    reported: FxHashSet<(Instance<'tcx>, &'static str)>,
    /// Where problems go instead of errors, for [`kernel_problems`].
    collected: Option<Vec<String>>,
}

/// `k`, or `k<float16>` for an instance of a generic kernel.
pub fn instance_name<'tcx>(tcx: TyCtxt<'tcx>, inst: Instance<'tcx>) -> String {
    let name = tcx.item_name(inst.def_id()).to_string();
    let tys: Vec<String> = inst
        .args
        .iter()
        .filter_map(|a| match a {
            vsc_middle::ty::GenericArg::Type(t) => Some(tcx.ty_to_string(*t)),
            _ => None,
        })
        .collect();
    if tys.is_empty() { name } else { format!("{name}<{}>", tys.join(", ")) }
}

/// Whether the crate is being built for a CPU (so its kernels go into
/// device modules built beside it).
pub fn is_host_target(tcx: TyCtxt<'_>) -> bool {
    caps(tcx.target.arch).is_none()
}

/// Result of folding compile-time `gpuTargetIn(mask)` branches in a MIR body
/// for one target.
pub struct GpuBackendReach {
    /// Whether each basic block is reachable on this backend.
    pub reachable: Vec<bool>,
    /// For any `SwitchInt` block whose discriminant evaluates to a compile-time
    /// `gpuTargetIn` boolean, the single live target basic block.
    pub folded_switch: Vec<Option<BasicBlock>>,
}

/// Computes which MIR basic blocks of `body` are reachable when it is built
/// for `target` (`None`: for no one target, as host code is), folding the
/// `if gpuTargetIn(mask)` branches `@cfg(gpu = ...)` leaves in single-source
/// builds.
pub fn gpu_backend_reach<'tcx>(tcx: TyCtxt<'tcx>, body: &Body<'tcx>, target: Option<GpuTarget>) -> GpuBackendReach {
    let n = body.basic_blocks.len();
    let mut reachable = vec![false; n];
    let mut folded_switch = vec![None; n];
    if n == 0 {
        return GpuBackendReach { reachable, folded_switch };
    }
    let gpu_is_cpu_def = tcx.lang_items().get(vsc_hir::LangItem::GpuTargetIn);
    // Quick check: if the body never calls `gpuTargetIn`, every block is reachable.
    let uses_flag = gpu_is_cpu_def.is_some_and(|flag_def| {
        body.basic_blocks.iter().any(|bb| {
            if let TerminatorKind::Call { func, .. } = &bb.terminator().kind {
                let ty = match func {
                    Operand::Copy(p) | Operand::Move(p) => place_ty(tcx, body, p),
                    Operand::Constant(c) => c.ty,
                };
                matches!(*ty.kind(), TyKind::FnDef(d, _) if d == flag_def)
            } else {
                false
            }
        })
    });
    if !uses_flag {
        reachable.fill(true);
        return GpuBackendReach { reachable, folded_switch };
    }

    let flag_def = gpu_is_cpu_def.unwrap();
    // Forward dataflow per block for locals holding a known `gpuTargetIn` bool.
    // These temps are SSA-like (written once before the SwitchInt).
    let mut known: Vec<Option<bool>> = vec![None; body.local_decls.len()];
    let mut queue = VecDeque::new();
    reachable[0] = true;
    queue.push_back(BasicBlock::from_usize(0));

    while let Some(bb) = queue.pop_front() {
        let data = &body.basic_blocks[bb];
        for stmt in &data.statements {
            if let StatementKind::Assign(pair) = &stmt.kind {
                let (dst, rv) = &**pair;
                if dst.projection.is_empty() {
                    let val = match rv {
                        Rvalue::Use(Operand::Copy(p) | Operand::Move(p)) if p.projection.is_empty() => {
                            known[p.local.as_usize()]
                        }
                        Rvalue::UnaryOp(UnOp::Not, Operand::Copy(p) | Operand::Move(p)) if p.projection.is_empty() => {
                            known[p.local.as_usize()].map(|b| !b)
                        }
                        _ => None,
                    };
                    known[dst.local.as_usize()] = val;
                }
            }
        }
        let term = data.terminator();
        match &term.kind {
            TerminatorKind::Call { func, args, destination, target: next, .. } => {
                let ty = match func {
                    Operand::Copy(p) | Operand::Move(p) => place_ty(tcx, body, p),
                    Operand::Constant(c) => c.ty,
                };
                if matches!(*ty.kind(), TyKind::FnDef(d, _) if d == flag_def) && destination.projection.is_empty() {
                    // The mask is a literal (`vsc_expand`'s `GPU_CFG_MARKER`).
                    let mask = match args.first() {
                        Some(Operand::Constant(c)) => match c.value {
                            ConstValue::Scalar(m) => Some(m as u64),
                            _ => None,
                        },
                        _ => None,
                    };
                    known[destination.local.as_usize()] = mask.map(|m| gpu_target::is_live(m, target));
                }
                if let Some(t) = *next {
                    let ti = t.as_usize();
                    if !reachable[ti] {
                        reachable[ti] = true;
                        queue.push_back(t);
                    }
                }
            }
            TerminatorKind::SwitchInt { discr, targets } => {
                let known_val = match discr {
                    Operand::Copy(p) | Operand::Move(p) if p.projection.is_empty() => known[p.local.as_usize()],
                    _ => None,
                };
                if let Some(b) = known_val {
                    let want = u128::from(b);
                    let live = targets
                        .values
                        .iter()
                        .find(|&&(v, _)| v == want)
                        .map(|&(_, t)| t)
                        .unwrap_or(targets.otherwise);
                    folded_switch[bb.as_usize()] = Some(live);
                    let ti = live.as_usize();
                    if !reachable[ti] {
                        reachable[ti] = true;
                        queue.push_back(live);
                    }
                } else {
                    for t in targets.all_targets() {
                        let ti = t.as_usize();
                        if !reachable[ti] {
                            reachable[ti] = true;
                            queue.push_back(t);
                        }
                    }
                }
            }
            _ => {
                for t in term.kind.successors() {
                    let ti = t.as_usize();
                    if !reachable[ti] {
                        reachable[ti] = true;
                        queue.push_back(t);
                    }
                }
            }
        }
    }
    GpuBackendReach { reachable, folded_switch }
}

/// Checks every `kernel func` in the crate, when building for a GPU.
pub fn check_kernels(tcx: TyCtxt<'_>) {
    let Some(_) = caps(tcx.target.arch) else { return };
    check_kernels_for(tcx, tcx.target.arch);
}

/// The crate's kernels with no generic parameters: what a device module
/// for the crate holds. (Generic kernels come later, from launch sites.)
pub fn crate_kernels<'tcx>(tcx: TyCtxt<'tcx>) -> Vec<Instance<'tcx>> {
    let mut out = Vec::new();
    for (local, info) in tcx.defs.iter_enumerated() {
        let def_id = local.to_def_id();
        if !matches!(info.kind, DefKind::Fn) || tcx.is_dependency_def(local) {
            continue;
        }
        if !tcx.codegen_fn_attrs(def_id).flags.contains(CodegenFnAttrFlags::GPU_KERNEL) {
            continue;
        }
        if InstanceKind::Item(def_id).requires_monomorphization(tcx) {
            continue;
        }
        out.push(Instance::mono(tcx, def_id));
    }
    out
}

/// Checks every `kernel func` in the crate against the GPU `arch`
/// (`"air64"`, `"nvptx64"`): for a device module built beside a host
/// program, or for a GPU target.
pub fn check_kernels_for(tcx: TyCtxt<'_>, arch: &str) {
    // A generic kernel is checked once it has an instance, from a launch
    // site in a host program (`check_kernel_instances`).
    check_kernel_instances(tcx, arch, &crate_kernels(tcx));
}

/// Checks `kernels`, instances of `kernel func`s, against the GPU `arch`.
pub fn check_kernel_instances<'tcx>(tcx: TyCtxt<'tcx>, arch: &str, kernels: &[Instance<'tcx>]) {
    let Some(_) = caps(arch) else { return };
    for &kernel in kernels {
        let mut walk = Walk {
            tcx,
            caps: caps(arch).unwrap(),
            kernel,
            parent: FxHashMap::default(),
            edges: FxHashMap::default(),
            reported: FxHashSet::default(),
            collected: None,
        };
        walk.run();
        crate::uniformity::check_kernel(tcx, kernel);
    }
}

/// What keeps `kernel` from running on the GPU `arch`, as the messages
/// [`check_kernel_instances`] would report, without reporting them. (The
/// uniformity check doesn't depend on the GPU: the first GPU's check does
/// it.)
pub fn kernel_problems<'tcx>(tcx: TyCtxt<'tcx>, arch: &str, kernel: Instance<'tcx>) -> Vec<String> {
    let Some(caps) = caps(arch) else { return Vec::new() };
    let mut walk = Walk {
        tcx,
        caps,
        kernel,
        parent: FxHashMap::default(),
        edges: FxHashMap::default(),
        reported: FxHashSet::default(),
        collected: Some(Vec::new()),
    };
    walk.run();
    walk.collected.unwrap_or_default()
}

impl<'tcx> Walk<'tcx> {
    fn run(&mut self) {
        let mut seen = FxHashSet::default();
        let mut queue = VecDeque::new();
        seen.insert(self.kernel);
        queue.push_back(self.kernel);
        while let Some(inst) = queue.pop_front() {
            for (callee, span) in self.visit(inst) {
                self.edges.entry(inst).or_default().push((callee, span));
                if seen.insert(callee) {
                    self.parent.insert(callee, Edge { caller: inst, span });
                    queue.push_back(callee);
                }
            }
        }
        if !self.caps.recursion {
            self.check_recursion();
        }
    }

    /// Checks one function's body and returns what it calls.
    fn visit(&mut self, inst: Instance<'tcx>) -> Vec<(Instance<'tcx>, Span)> {
        let tcx = self.tcx;
        let def_id = match inst.def {
            InstanceKind::Item(d) | InstanceKind::ReifyShim(d) | InstanceKind::FnPtrShim(d, _) => d,
            _ => return Vec::new(),
        };
        let attrs = tcx.codegen_fn_attrs(def_id);
        if attrs.flags.contains(CodegenFnAttrFlags::FOREIGN_ITEM) {
            let name = tcx.item_name(def_id);
            // std's float methods call the C math library; a GPU computes
            // most of those itself (`gpu_libm`), so they're allowed.
            let link = attrs.symbol_name.unwrap_or(name);
            if let Some((op, f32)) = gpu_libm(link.as_str()) {
                let sig = tcx.fn_sig(def_id).skip_binder();
                let float = if f32 { tcx.types.f32 } else { tcx.types.f64 };
                let io = sig.inputs_and_output;
                if io.len() == op.arity() + 1 && io.iter().all(|t| *t == float) {
                    return Vec::new();
                }
            }
            self.report(inst, "extern", self.call_span(inst), &format!("calls the C function `{name}`, which can't run on a GPU"), None);
            return Vec::new();
        }
        let has_body = tcx.has_body(def_id)
            || def_id.as_local().is_some_and(|l| matches!(tcx.defs[l].kind, DefKind::Closure | DefKind::Coroutine));
        if !has_body {
            return Vec::new();
        }
        let body = tcx.optimized_mir(def_id);

        if inst == self.kernel {
            for i in 1..=body.arg_count {
                let decl = &body.local_decls[Local::from_usize(i)];
                let ty = inst.instantiate_ty(tcx, decl.ty);
                if let TyKind::Ref(_, inner, vsc_middle::ty::Mutability::Mut) = *ty.kind() {
                    let elem = match *inner.kind() {
                        TyKind::Slice(e) => e,
                        _ => inner,
                    };
                    if !is_plain_ty(tcx, elem, 0) {
                        // Name what a projection stands for: `String`, not
                        // `<LessOp as BinaryOp<float32>>.Out`.
                        let shown = match *elem.kind() {
                            TyKind::Alias(_) => match tcx.layout_of(elem) {
                                Ok(l) if l.ty != elem => format!(
                                    "`{}` (`{}`)",
                                    tcx.ty_to_string(elem),
                                    tcx.ty_to_string(l.ty)
                                ),
                                _ => format!("`{}`", tcx.ty_to_string(elem)),
                            },
                            _ => format!("`{}`", tcx.ty_to_string(elem)),
                        };
                        let msg = format!(
                            "has `&mut` parameter element type {shown}, which is not `gpu.Plain`"
                        );
                        self.report(
                            inst,
                            "plain-param",
                            decl.span,
                            &msg,
                            Some("writable GPU buffers require `gpu.Plain` types (every bit pattern valid: integers, floats, SIMD vectors, arrays, tuples, and `Copy` structs of them)"),
                        );
                    }
                }
            }
        }

        let reach = gpu_backend_reach(tcx, body, Some(self.caps.target));
        let mut used_locals = vec![false; body.local_decls.len()];
        for i in 0..=body.arg_count {
            if i < used_locals.len() {
                used_locals[i] = true;
            }
        }
        for (bb, data) in body.basic_blocks.iter_enumerated() {
            if !reach.reachable[bb.as_usize()] {
                continue;
            }
            for stmt in &data.statements {
                if let StatementKind::Assign(pair) = &stmt.kind {
                    used_locals[pair.0.local.as_usize()] = true;
                    mark_rvalue_locals(&pair.1, &mut used_locals);
                }
            }
            mark_term_locals(&data.terminator().kind, &mut used_locals);
        }

        if !self.caps.float64
            && let Some((_, decl)) = body
                .local_decls
                .iter_enumerated()
                .find(|(l, d)| used_locals[l.as_usize()] && contains_f64(tcx, inst.instantiate_ty(tcx, d.ty), 0))
        {
            let msg = format!("uses `float64`, which {} doesn't have", self.caps.name);
            self.report(inst, "float64", decl.span, &msg, Some("use `float32`, or build this kernel for a GPU with `float64` (nvptx64)"));
        }

        let mut callees = Vec::new();
        for (bb, data) in body.basic_blocks.iter_enumerated() {
            if !reach.reachable[bb.as_usize()] {
                continue;
            }
            for stmt in &data.statements {
                if let StatementKind::Assign(pair) = &stmt.kind {
                    self.visit_rvalue(inst, &pair.1, stmt.span, &mut callees);
                }
            }
            let term = data.terminator();
            match &term.kind {
                TerminatorKind::Call { func, args, .. } => {
                    let raw = match func {
                        Operand::Copy(p) | Operand::Move(p) => place_ty(tcx, body, p),
                        Operand::Constant(c) => c.ty,
                    };
                    match *inst.instantiate_ty(tcx, raw).kind() {
                        TyKind::FnDef(callee, callee_args) => match Instance::try_resolve(tcx, callee, callee_args) {
                            Some(Instance { def: InstanceKind::Virtual(..), .. }) => {
                                self.indirect(inst, term.span, "calls a `dyn` method");
                            }
                            Some(i) if matches!(i.def, InstanceKind::Intrinsic(_)) => {}
                            // A panic on a GPU is a trap: nothing of the
                            // panic machinery runs there.
                            Some(i) if tcx.is_panic_entry(i.def_id()) => {}
                            Some(i) => callees.push((i, term.span)),
                            None => {}
                        },
                        TyKind::Closure(c, c_args) => callees.push((Instance::new_raw(c, c_args), term.span)),
                        _ => self.indirect(inst, term.span, "calls a `func` value"),
                    }
                    for a in args {
                        self.visit_operand(inst, a, term.span, &mut callees);
                    }
                }
                TerminatorKind::InlineAsm { .. } if !self.caps.inline_asm => {
                    let msg = format!("uses inline `asm`, which {} doesn't support", self.caps.name);
                    self.report(inst, "asm", term.span, &msg, Some("put the assembly under `@cfg(gpu = \"nvidia\")`, with a portable path beside it"));
                }
                TerminatorKind::Drop { place, .. } => {
                    let ty = inst.instantiate_ty(tcx, place_ty(tcx, body, place));
                    if tcx.needs_drop_raw(ty) {
                        callees.push((Instance::resolve_drop_in_place(tcx, ty), term.span));
                    }
                }
                _ => {}
            }
        }
        callees
    }

    fn visit_rvalue(&mut self, inst: Instance<'tcx>, rv: &Rvalue<'tcx>, span: Span, callees: &mut Vec<(Instance<'tcx>, Span)>) {
        match rv {
            Rvalue::Use(op) | Rvalue::Repeat(op, _) | Rvalue::UnaryOp(_, op) | Rvalue::ClassNew(op) | Rvalue::Cast(_, op, _) => {
                self.visit_operand(inst, op, span, callees)
            }
            Rvalue::BinaryOp(_, ops) | Rvalue::CheckedBinaryOp(_, ops) => {
                self.visit_operand(inst, &ops.0, span, callees);
                self.visit_operand(inst, &ops.1, span, callees);
            }
            Rvalue::Aggregate(_, ops) => {
                for op in ops {
                    self.visit_operand(inst, op, span, callees);
                }
            }
            _ => {}
        }
    }

    /// A function named as a value (`f` passed somewhere) is reached too,
    /// and a thread-local named at all is an error.
    fn visit_operand(&mut self, inst: Instance<'tcx>, op: &Operand<'tcx>, span: Span, callees: &mut Vec<(Instance<'tcx>, Span)>) {
        let Operand::Constant(c) = op else { return };
        if let TyKind::FnDef(def, args) = *inst.instantiate_ty(self.tcx, c.ty).kind()
            && let Some(i) = Instance::try_resolve(self.tcx, def, args)
            && !matches!(i.def, InstanceKind::Intrinsic(_) | InstanceKind::Virtual(..))
        {
            callees.push((i, span));
        }
        if let ConstValue::StaticRef(def) = c.value
            && self.tcx.codegen_fn_attrs(def).flags.contains(CodegenFnAttrFlags::THREAD_LOCAL)
        {
            let name = self.tcx.item_name(def);
            self.report(inst, "tls", span, &format!("uses the thread-local `{name}`; GPU threads have none"), None);
        }
    }

    fn indirect(&mut self, inst: Instance<'tcx>, span: Span, what: &str) {
        if !self.caps.indirect_calls {
            let msg = format!("{what}, an indirect call, which {} doesn't support", self.caps.name);
            self.report(inst, "indirect", span, &msg, Some("call the function directly, or use a generic parameter instead of `dyn`"));
        }
    }

    /// A cycle reachable from the kernel. Reports the first function found
    /// calling back into the current path.
    fn check_recursion(&mut self) {
        let mut on_path = FxHashSet::default();
        let mut done = FxHashSet::default();
        let mut found = None;
        self.dfs(self.kernel, &mut on_path, &mut done, &mut found);
        if let Some((caller, callee, span)) = found {
            let callee_name = self.tcx.item_name(callee.def_id());
            let msg = format!("calls `{callee_name}` again while it's running (recursion), which {} doesn't support", self.caps.name);
            self.report(caller, "recursion", span, &msg, Some("write it as a loop"));
        }
    }

    fn dfs(
        &self,
        inst: Instance<'tcx>,
        on_path: &mut FxHashSet<Instance<'tcx>>,
        done: &mut FxHashSet<Instance<'tcx>>,
        found: &mut Option<(Instance<'tcx>, Instance<'tcx>, Span)>,
    ) {
        if found.is_some() || done.contains(&inst) {
            return;
        }
        on_path.insert(inst);
        if let Some(callees) = self.edges.get(&inst) {
            for &(callee, span) in callees {
                if on_path.contains(&callee) {
                    *found = Some((inst, callee, span));
                    return;
                }
                self.dfs(callee, on_path, done, found);
                if found.is_some() {
                    return;
                }
            }
        }
        on_path.remove(&inst);
        done.insert(inst);
    }

    /// Where `inst` was called from, or the kernel's own span.
    fn call_span(&self, inst: Instance<'tcx>) -> Span {
        self.parent.get(&inst).map(|e| e.span).unwrap_or_else(|| self.tcx.def_span(self.kernel.def_id()))
    }

    /// `k` → `a` → `b`, from the kernel to `inst`.
    fn path(&self, inst: Instance<'tcx>) -> String {
        let mut names = vec![inst];
        let mut cur = inst;
        while let Some(e) = self.parent.get(&cur) {
            names.push(e.caller);
            cur = e.caller;
            if names.len() > 32 {
                break;
            }
        }
        names.reverse();
        names.iter().map(|i| format!("`{}`", self.tcx.item_name(i.def_id()))).collect::<Vec<_>>().join(" → ")
    }

    fn report(&mut self, inst: Instance<'tcx>, rule: &'static str, span: Span, what: &str, help: Option<&str>) {
        if !self.reported.insert((inst, rule)) {
            return;
        }
        let tcx = self.tcx;
        let kernel = instance_name(tcx, self.kernel);
        let msg = if inst == self.kernel {
            format!("kernel `{kernel}` {what}")
        } else {
            format!("`{}`, reached from kernel `{kernel}`, {what}", tcx.item_name(inst.def_id()))
        };
        if let Some(out) = &mut self.collected {
            let at = tcx.sess.source_map.span_to_location(span);
            out.push(format!("{at}: {msg}"));
            return;
        }
        let mut diag = tcx.dcx().struct_span_err(span, msg);
        if inst != self.kernel {
            diag.note(format!("the path: {}", self.path(inst)));
        }
        if let Some(h) = help {
            diag.help(h.to_string());
        }
        diag.emit();
    }
}

/// Whether a value of `ty` holds a `float64`, directly or in a field.
fn contains_f64<'tcx>(tcx: TyCtxt<'tcx>, ty: Ty<'tcx>, depth: u32) -> bool {
    if depth > 6 {
        return false;
    }
    match *ty.kind() {
        TyKind::Float(FloatTy::F64) => true,
        TyKind::Array(e, _) | TyKind::Slice(e) => contains_f64(tcx, e, depth + 1),
        TyKind::Tuple(es) => es.iter().any(|&e| contains_f64(tcx, e, depth + 1)),
        TyKind::Adt(adt, args) => adt
            .variants()
            .iter()
            .any(|v| v.fields.iter().any(|f| contains_f64(tcx, f.ty(tcx, args), depth + 1))),
        _ => false,
    }
}

/// A C math function that std's float methods call (`expf`, `tanh`, ...),
/// as a GPU computes it: one of obsidian's `FMath` operations, or a short
/// sequence of them (`vsc_codegen_obsidian::gpu_libm`).
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum GpuLibm {
    // One `FMath` operation each.
    Exp,
    Exp2,
    Log,
    Log2,
    Sin,
    Cos,
    Tan,
    Pow,
    // Built from the ones above.
    Log10,
    Expm1,
    Log1p,
    Tanh,
    Sinh,
    Cosh,
    Asinh,
    Acosh,
    Atanh,
    Cbrt,
    Hypot,
}

/// What a GPU does for the C math function with link name `name` (`expf`
/// for `float32`, `exp` for `float64`), and whether it's the `float32` form;
/// `None` for the ones a GPU can't run (`fma`, `asin`, `acos`, `atan`,
/// `atan2`): obsidian has no scalar fused multiply-add or inverse
/// trigonometry yet.
pub fn gpu_libm(name: &str) -> Option<(GpuLibm, bool)> {
    let (base, f32) = match name.strip_suffix('f') {
        Some(b) => (b, true),
        None => (name, false),
    };
    let op = match base {
        "exp" => GpuLibm::Exp,
        "exp2" => GpuLibm::Exp2,
        "log" => GpuLibm::Log,
        "log2" => GpuLibm::Log2,
        "sin" => GpuLibm::Sin,
        "cos" => GpuLibm::Cos,
        "tan" => GpuLibm::Tan,
        "pow" => GpuLibm::Pow,
        "log10" => GpuLibm::Log10,
        "expm1" => GpuLibm::Expm1,
        "log1p" => GpuLibm::Log1p,
        "tanh" => GpuLibm::Tanh,
        "sinh" => GpuLibm::Sinh,
        "cosh" => GpuLibm::Cosh,
        "asinh" => GpuLibm::Asinh,
        "acosh" => GpuLibm::Acosh,
        "atanh" => GpuLibm::Atanh,
        "cbrt" => GpuLibm::Cbrt,
        "hypot" => GpuLibm::Hypot,
        _ => return None,
    };
    Some((op, f32))
}

impl GpuLibm {
    /// How many arguments the C function takes.
    pub const fn arity(self) -> usize {
        match self {
            GpuLibm::Pow | GpuLibm::Hypot => 2,
            _ => 1,
        }
    }
}

/// Whether `ty` is a `gpu.Plain` type (every bit pattern valid).
fn is_plain_ty<'tcx>(tcx: TyCtxt<'tcx>, ty: Ty<'tcx>, depth: u32) -> bool {
    if depth > 8 {
        return false;
    }
    match *ty.kind() {
        TyKind::Int(_) | TyKind::Uint(_) | TyKind::Float(_) => true,
        // A projection such as `<AddOp as BinaryOp<float32>>.Out`: decide on
        // what it normalizes to (layout normalizes, as the collector's
        // `normalize_drop_ty` relies on).
        TyKind::Alias(_) => match tcx.layout_of(ty) {
            Ok(l) if l.ty != ty => is_plain_ty(tcx, l.ty, depth + 1),
            _ => false,
        },
        TyKind::Tuple(es) => es.iter().all(|&e| is_plain_ty(tcx, e, depth + 1)),
        TyKind::Array(e, _) => is_plain_ty(tcx, e, depth + 1),
        TyKind::Adt(adt, args) => {
            if !adt.is_struct()
                || tcx.is_lang_item(adt.did(), vsc_hir::LangItem::Class)
                || tcx.is_lang_item(adt.did(), vsc_hir::LangItem::UnsafeCell)
                || (adt.did().as_local().is_some_and(|l| tcx.is_dependency_def(l))
                    && tcx.item_name(adt.did()).as_str().starts_with("NonZero"))
                || tcx.needs_drop_raw(ty)
            {
                return false;
            }
            adt.non_enum_variant()
                .fields
                .iter()
                .all(|f| is_plain_ty(tcx, f.ty(tcx, args), depth + 1))
        }
        _ => false,
    }
}

fn mark_op_local(op: &Operand<'_>, used: &mut [bool]) {
    if let Operand::Copy(p) | Operand::Move(p) = op {
        used[p.local.as_usize()] = true;
    }
}

fn mark_rvalue_locals(rv: &Rvalue<'_>, used: &mut [bool]) {
    match rv {
        Rvalue::Use(op) | Rvalue::Repeat(op, _) | Rvalue::Cast(_, op, _) | Rvalue::UnaryOp(_, op) | Rvalue::ClassNew(op) => {
            mark_op_local(op, used);
        }
        Rvalue::Ref(_, p) | Rvalue::RawPtr(_, p) | Rvalue::Len(p) | Rvalue::Discriminant(p) => {
            used[p.local.as_usize()] = true;
        }
        Rvalue::BinaryOp(_, pair) | Rvalue::CheckedBinaryOp(_, pair) => {
            mark_op_local(&pair.0, used);
            mark_op_local(&pair.1, used);
        }
        Rvalue::Aggregate(_, ops) => {
            for op in ops {
                mark_op_local(op, used);
            }
        }
    }
}

fn mark_term_locals(kind: &TerminatorKind<'_>, used: &mut [bool]) {
    match kind {
        TerminatorKind::SwitchInt { discr, .. } => mark_op_local(discr, used),
        TerminatorKind::Call { func, args, destination, .. } => {
            mark_op_local(func, used);
            for a in args {
                mark_op_local(a, used);
            }
            used[destination.local.as_usize()] = true;
        }
        TerminatorKind::Assert { cond, .. } => mark_op_local(cond, used),
        TerminatorKind::Drop { place, .. } => used[place.local.as_usize()] = true,
        TerminatorKind::Yield { value, resume_arg, .. } => {
            mark_op_local(value, used);
            used[resume_arg.local.as_usize()] = true;
        }
        TerminatorKind::InlineAsm { operands, outputs, .. } => {
            for op in operands {
                mark_op_local(op, used);
            }
            for out in outputs {
                used[out.local.as_usize()] = true;
            }
        }
        _ => {}
    }
}
