//! MIR terminator codegen (branches, switches, calls, drops, panics, returns).

use obsidian::ir;
use vsc_codegen_ssa::common::IntPredicate;
use vsc_codegen_ssa::mir::{OperandRef, OperandValue, PlaceRef};
use vsc_middle::mir::{Body, TerminatorKind};
use vsc_middle::ty::{Instance, Ty};

use super::Builder;
use crate::value::{ObsBlock, ObsVal};

impl<'a, 'tcx> Builder<'a, 'tcx> {
    /// Calls the runtime panic helper (or records a GPU panic and ends the thread).
    pub fn call_panic_abort(&mut self, msg: &str) {
        if self.cx.cpu_kernel_mode {
            self.call_cpu_panic(msg);
            return;
        }
        if self.cx.target.arch.is_gpu() {
            self.codegen_gpu_panic(msg);
            return;
        }
        let panic_fn = self.cx.panic_abort_fn();
        let ptr = self.cx.type_ptr();
        let fn_ty = self
            .cx
            .type_func(&[ptr, self.cx.type_i64()], self.cx.type_void(), false);
        let (msg_ptr, msg_len) = self.cx.const_bytes_global(msg.as_bytes());
        self.call_raw(
            fn_ty,
            panic_fn,
            &mut [msg_ptr, self.cx.const_u64(msg_len as u64)],
        );
        self.unreachable();
    }

    /// Calls the `@trackCaller` panic function `def` with `args` and this
    /// terminator's location; it doesn't return.
    fn call_lang_panic(&mut self, def: vsc_span::def_id::DefId, args: &[OperandRef<'tcx, ObsVal>]) {
        let tcx = self.cx.tcx;
        let inst = Instance::mono(tcx, def);
        let llfn = self.cx.get_fn(inst);
        let fn_abi = self.cx.fn_abi_of_instance(inst);
        let mut all = args.to_vec();
        all.extend(crate::callee::caller_location_arg(self, inst));
        let dest = self.alloca_layout(self.cx.layout_of(tcx.types.never), "panic_ret");
        crate::callee::emit_abi_call(self, fn_abi, llfn, &all, dest);
        self.unreachable();
    }

    /// Lowers a basic block's terminator given the pre-created `block_bbs` slice.
    pub fn codegen_terminator(
        &mut self,
        body: &Body<'tcx>,
        locals: &[PlaceRef<'tcx, ObsVal>],
        instance: Instance<'tcx>,
        fn_abi: &vsc_target::callconv::FnAbi<'tcx, Ty<'tcx>>,
        block_bbs: &[ObsBlock],
        term: &TerminatorKind<'tcx>,
    ) {
        match term {
            TerminatorKind::Goto { target } => {
                self.br(block_bbs[target.as_usize()]);
            }
            TerminatorKind::SwitchInt { discr, targets } => {
                let discr_op = self.codegen_operand(body, locals, instance, discr);
                let OperandValue::Immediate(val) = discr_op.val else {
                    self.br(block_bbs[targets.otherwise.as_usize()]);
                    return;
                };
                if targets.values.len() == 1
                    && (targets.values[0].0 == 0 || targets.values[0].0 == 1)
                    && self.cx.int_width(val.ty()) == 1
                {
                    let (v, bb) = targets.values[0];
                    if v == 1 {
                        self.cond_br(
                            val,
                            block_bbs[bb.as_usize()],
                            block_bbs[targets.otherwise.as_usize()],
                        );
                    } else {
                        self.cond_br(
                            val,
                            block_bbs[targets.otherwise.as_usize()],
                            block_bbs[bb.as_usize()],
                        );
                    }
                    return;
                }
                if matches!(val, ObsVal::Pair(..)) {
                    let otherwise_bb = block_bbs[targets.otherwise.as_usize()];
                    for (idx, &(v, bb)) in targets.values.iter().enumerate() {
                        let case_const = self.cx.const_uint_big(self.cx.type_i128(), v);
                        let is_eq = self.icmp(IntPredicate::IntEQ, val, case_const);
                        if idx + 1 == targets.values.len() {
                            self.cond_br(is_eq, block_bbs[bb.as_usize()], otherwise_bb);
                        } else {
                            let next_bb = Self::append_block(
                                self.cx,
                                self.llfn(),
                                &format!("sw128_next_{idx}"),
                            );
                            self.cond_br(is_eq, block_bbs[bb.as_usize()], next_bb);
                            self.position_at_end(next_bb);
                        }
                    }
                    if targets.values.is_empty() {
                        self.br(otherwise_bb);
                    }
                    return;
                }
                let val_64 = self.intcast(val, self.cx.type_i64(), false);
                let cases: Vec<(u64, ObsBlock)> = targets
                    .values
                    .iter()
                    .map(|&(v, bb)| (v as u64, block_bbs[bb.as_usize()]))
                    .collect();
                self.switch_int(val_64, block_bbs[targets.otherwise.as_usize()], &cases);
            }
            TerminatorKind::Return => {
                crate::callee::codegen_return(self, locals[0], fn_abi);
            }
            TerminatorKind::Unreachable => {
                self.unreachable();
            }
            TerminatorKind::Call {
                func,
                args,
                destination,
                target,
                ..
            } => {
                let func_op = self.codegen_operand(body, locals, instance, func);
                let arg_ops: Vec<_> = args
                    .iter()
                    .map(|a| self.codegen_operand(body, locals, instance, a))
                    .collect();
                if (self.cx.target.arch.is_gpu() || self.cx.cpu_kernel_mode)
                    && let vsc_middle::ty::TyKind::FnDef(def_id, _) = *func_op.layout.ty.kind()
                    && self.cx.tcx.is_panic_entry(def_id)
                {
                    let msg = extract_gpu_panic_message(self.cx, body, def_id, args, &arg_ops);
                    if self.cx.cpu_kernel_mode {
                        self.call_cpu_panic(&msg);
                    } else {
                        self.codegen_gpu_panic(&msg);
                    }
                    return;
                }
                let dst = self.codegen_place(body, locals, instance, destination);
                crate::callee::codegen_call(self, func_op, &arg_ops, dst);
                match target {
                    Some(t) => {
                        if !self.is_cur_block_terminated() {
                            self.br(block_bbs[t.as_usize()]);
                        }
                    }
                    None => {
                        if !self.is_cur_block_terminated() {
                            self.unreachable();
                        }
                    }
                }
            }
            TerminatorKind::Assert {
                cond,
                expected,
                msg,
                target,
            } => {
                let cond_op = self.codegen_operand(body, locals, instance, cond);
                let OperandValue::Immediate(mut cval) = cond_op.val else {
                    self.br(block_bbs[target.as_usize()]);
                    return;
                };
                if cval.as_scalar().ty() != ir::Type::I1 {
                    cval = self.trunc(cval, self.cx.type_i1());
                }
                let ok = if *expected { cval } else { self.not(cval) };
                let fail_bb = Self::append_block(self.cx, self.llfn(), "assert_fail");
                self.cond_br(ok, block_bbs[target.as_usize()], fail_bb);
                self.position_at_end(fail_bb);
                let text = match &**msg {
                    vsc_middle::mir::AssertKind::BoundsCheck { .. } => "index out of bounds",
                    // Rust's messages (`AssertKind::description`).
                    vsc_middle::mir::AssertKind::Overflow(op, ..) => match op {
                        vsc_middle::mir::BinOp::Add => "attempt to add with overflow",
                        vsc_middle::mir::BinOp::Sub => "attempt to subtract with overflow",
                        vsc_middle::mir::BinOp::Mul => "attempt to multiply with overflow",
                        vsc_middle::mir::BinOp::Div => "attempt to divide with overflow",
                        vsc_middle::mir::BinOp::Rem => "attempt to calculate the remainder with overflow",
                        vsc_middle::mir::BinOp::Shl => "attempt to shift left with overflow",
                        vsc_middle::mir::BinOp::Shr => "attempt to shift right with overflow",
                        _ => "attempt to compute with overflow",
                    },
                    vsc_middle::mir::AssertKind::DivisionByZero(..) => "attempt to divide by zero",
                    vsc_middle::mir::AssertKind::RemainderByZero(..) => {
                        "attempt to calculate the remainder with a zero divisor"
                    }
                };
                if self.cx.cpu_kernel_mode {
                    self.call_cpu_panic(text);
                    return;
                }
                if self.cx.target.arch.is_gpu() {
                    if self.cx.gpu_error_reporting {
                        self.codegen_gpu_panic(text);
                    } else {
                        let reason = match &**msg {
                            vsc_middle::mir::AssertKind::BoundsCheck { .. } => ir::TrapReason::BoundsCheck,
                            vsc_middle::mir::AssertKind::Overflow(..) => ir::TrapReason::IntOverflow,
                            vsc_middle::mir::AssertKind::DivisionByZero(..)
                            | vsc_middle::mir::AssertKind::RemainderByZero(..) => ir::TrapReason::DivByZero,
                        };
                        self.with_func(|func| {
                            func.trap(reason);
                        });
                    }
                    return;
                }
                // Through `core`'s panic functions to the panic handler, as
                // Rust's `panic_bounds_check` and `panic_const_*` do; without
                // a handler, the fixed message.
                let tcx = self.cx.tcx;
                let li = tcx.lang_items();
                let bounds = li.get(vsc_hir::LangItem::PanicBoundsCheck);
                let panic = li.get(vsc_hir::LangItem::Panic);
                match (&**msg, li.get(vsc_hir::LangItem::PanicImpl)) {
                    (vsc_middle::mir::AssertKind::BoundsCheck { len, index }, Some(_)) if bounds.is_some() => {
                        let index = self.codegen_operand(body, locals, instance, index);
                        let len = self.codegen_operand(body, locals, instance, len);
                        self.call_lang_panic(bounds.unwrap(), &[index, len]);
                    }
                    (_, Some(_)) if panic.is_some() => {
                        let (ptr, n) = self.cx.const_bytes_global(text.as_bytes());
                        let str_ref = tcx.mk_ref(tcx.regions.re_static, tcx.types.str_, vsc_ast::Mutability::Not);
                        let text_op = OperandRef {
                            val: OperandValue::Pair(ptr, self.cx.const_usize(n as u64)),
                            layout: self.cx.layout_of(str_ref),
                        };
                        self.call_lang_panic(panic.unwrap(), &[text_op]);
                    }
                    _ => self.call_panic_abort(text),
                }
            }
            TerminatorKind::Drop { place, target, .. } => {
                let p = self.codegen_place(body, locals, instance, place);
                if self.cx.tcx.needs_drop_raw(p.layout.ty) {
                    let drop_inst = Instance::resolve_drop_in_place(self.cx.tcx, p.layout.ty);
                    let drop_fn = self.cx.get_fn(drop_inst);
                    let drop_abi = self.cx.fn_abi_of_drop_glue(p.layout.ty);
                    let drop_ty = crate::abi::fn_abi_obs_type(self.cx, drop_abi);
                    if self.cx.gpu_error_reporting {
                        let err_ptr = self.gpu_err_ptr();
                        self.call_raw(drop_ty, drop_fn, &mut [p.val.llval, err_ptr]);
                    } else {
                        self.call_raw(drop_ty, drop_fn, &mut [p.val.llval]);
                    }
                }
                self.br(block_bbs[target.as_usize()]);
            }
            TerminatorKind::InlineAsm { operands, outputs, info, target } => {
                self.codegen_inline_asm(body, locals, instance, operands, outputs, info);
                if let Some(t) = target {
                    self.br(block_bbs[t.as_usize()]);
                } else {
                    self.unreachable();
                }
            }
            TerminatorKind::Yield { .. } => {
                panic!("untransformed TerminatorKind::Yield reached codegen");
            }
        }
    }
}

/// Best-effort extraction of a constant panic message from a GPU call to a
/// `core/panicking` entry point (`panic(...)`, `assert(...)`, `unwrap()`, etc.).
fn extract_gpu_panic_message<'tcx>(
    cx: &crate::context::CodegenCx<'tcx>,
    body: &Body<'tcx>,
    def_id: vsc_span::def_id::DefId,
    mir_args: &[vsc_middle::mir::Operand<'tcx>],
    arg_ops: &[OperandRef<'tcx, ObsVal>],
) -> String {
    use vsc_hir::LangItem;
    let li = cx.tcx.lang_items();
    if Some(def_id) == li.get(LangItem::PanicBoundsCheck) {
        return "index out of bounds".to_string();
    }
    if Some(def_id) == li.get(LangItem::AssertFailed) {
        return "assertion failed".to_string();
    }
    if Some(def_id) == li.get(LangItem::Panic) {
        if let Some(op) = arg_ops.first()
            && let OperandValue::Pair(ptr, len) = op.val
            && let Some(s) = cx.const_str_bytes(ptr, len)
        {
            return s;
        }
        if let Some(op) = mir_args.first()
            && let Some(s) = extract_str_from_mir_operand(body, op, 0)
        {
            return s;
        }
    }
    if Some(def_id) == li.get(LangItem::PanicFmt)
        && let Some(op) = mir_args.first()
        && let Some(s) = extract_format_args_text(body, op)
    {
        return s;
    }
    "panicked on the GPU".to_string()
}

fn extract_format_args_text<'tcx>(
    body: &Body<'tcx>,
    fmt_op: &vsc_middle::mir::Operand<'tcx>,
) -> Option<String> {
    use vsc_middle::mir::{Operand, TerminatorKind};
    let local = match fmt_op {
        Operand::Copy(p) | Operand::Move(p) if p.projection.is_empty() => p.local,
        _ => return None,
    };
    for bb in &body.basic_blocks {
        if let TerminatorKind::Call { args, destination, .. } = &bb.terminator().kind
            && destination.projection.is_empty()
            && destination.local == local
            && let Some(pieces) = args.first()
        {
            return extract_str_from_mir_operand(body, pieces, 0);
        }
    }
    None
}

fn extract_str_from_mir_operand<'tcx>(
    body: &Body<'tcx>,
    op: &vsc_middle::mir::Operand<'tcx>,
    depth: usize,
) -> Option<String> {
    use vsc_middle::mir::{ConstValue, Operand, Rvalue, StatementKind};
    if depth > 8 {
        return None;
    }
    match op {
        Operand::Constant(c) => match c.value {
            ConstValue::Str(sym) => Some(vsc_middle::thir::unescape_str(sym.as_str())),
            ConstValue::Promoted(p) => extract_str_from_mir_operand(p.0, &Operand::Copy(vsc_middle::mir::Place::from_local(vsc_middle::mir::RETURN_PLACE)), depth + 1),
            _ => None,
        },
        Operand::Copy(p) | Operand::Move(p) if p.projection.is_empty() => {
            let target = p.local;
            for bb in &body.basic_blocks {
                for stmt in &bb.statements {
                    let StatementKind::Assign(pair) = &stmt.kind else { continue };
                    if !pair.0.projection.is_empty() || pair.0.local != target {
                        continue;
                    }
                    match &pair.1 {
                        Rvalue::Use(inner) | Rvalue::Cast(_, inner, _) => {
                            if let Some(s) = extract_str_from_mir_operand(body, inner, depth + 1) {
                                return Some(s);
                            }
                        }
                        Rvalue::Ref(_, place) | Rvalue::RawPtr(_, place) if place.projection.is_empty() => {
                            let inner = Operand::Copy(place.clone());
                            if let Some(s) = extract_str_from_mir_operand(body, &inner, depth + 1) {
                                return Some(s);
                            }
                        }
                        Rvalue::Aggregate(_, ops) => {
                            let mut parts = Vec::new();
                            for item in ops {
                                if let Some(s) = extract_str_from_mir_operand(body, item, depth + 1) {
                                    parts.push(s);
                                }
                            }
                            if !parts.is_empty() {
                                return Some(parts.join("{}"));
                            }
                        }
                        _ => {}
                    }
                }
            }
            None
        }
        _ => None,
    }
}

impl<'a, 'tcx> Builder<'a, 'tcx> {
    /// Lowers `asm(…)` to an Obsidian `InlineAsm` instruction: inputs are
    /// passed as values, outputs come back as values and are stored into
    /// their places, and discarded explicit outputs (`out("v0") _`) become
    /// clobbers.
    fn codegen_inline_asm(
        &mut self,
        body: &Body<'tcx>,
        locals: &[PlaceRef<'tcx, ObsVal>],
        instance: Instance<'tcx>,
        operands: &[vsc_middle::mir::Operand<'tcx>],
        outputs: &[vsc_middle::mir::Place<'tcx>],
        info: &vsc_middle::mir::AsmInfo,
    ) {
        use vsc_middle::mir::AsmInfo;
        let in_ops: Vec<_> = operands.iter().map(|o| self.codegen_operand(body, locals, instance, o)).collect();
        let out_places: Vec<_> = outputs.iter().map(|p| self.codegen_place(body, locals, instance, p)).collect();
        let in_scalars: Vec<_> = in_ops
            .iter()
            .map(|op| match op.val {
                OperandValue::Immediate(v) => Some(v.as_scalar()),
                _ => None,
            })
            .collect();
        let out_tys: Vec<Option<ir::Type>> = out_places
            .iter()
            .map(|p| match self.cx.layout_obs_type(p.layout) {
                crate::value::ObsType::Prim(t) if t != ir::Type::Void => Some(t),
                _ => None,
            })
            .collect();

        let mut options = 0u16;
        for (from, to) in [
            (AsmInfo::PURE, ir::AsmOptions::PURE),
            (AsmInfo::NOMEM, ir::AsmOptions::NOMEM),
            (AsmInfo::READONLY, ir::AsmOptions::READONLY),
            (AsmInfo::PRESERVES_FLAGS, ir::AsmOptions::PRESERVES_FLAGS),
            (AsmInfo::NORETURN, ir::AsmOptions::NORETURN),
            (AsmInfo::NOSTACK, ir::AsmOptions::NOSTACK),
            (AsmInfo::ATT_SYNTAX, ir::AsmOptions::ATT_SYNTAX),
            (AsmInfo::RAW, ir::AsmOptions::RAW),
        ] {
            if info.options & from != 0 {
                options |= to;
            }
        }

        let tcx = self.cx.tcx;
        let mut ir_ops = Vec::new();
        let mut clobbers = Vec::new();
        // Where each IR output goes, in IR output order.
        let mut out_targets: Vec<Option<usize>> = Vec::new();
        let mut bad = None;
        self.with_func(|func| {
            for op in &info.operands {
                let reg_name = op.reg.as_str();
                let spec = if op.explicit {
                    ir::AsmRegSpec::Explicit(reg_name.to_string())
                } else if matches!(reg_name, "vreg" | "vreg_low16" | "xmm_reg" | "ymm_reg" | "zmm_reg" | "freg") {
                    ir::AsmRegSpec::VecReg
                } else {
                    ir::AsmRegSpec::Reg
                };
                let input = match op.input {
                    Some(i) => match in_scalars[i as usize] {
                        Some(s) => Some(crate::builder::materialize_scalar(func, s)),
                        None => {
                            bad = Some("an `asm` input must be a single scalar (an integer, float, pointer or vector)");
                            continue;
                        }
                    },
                    None => None,
                };
                let out_ty = match op.output {
                    Some(o) => match out_tys[o as usize] {
                        Some(t) => Some(t),
                        None => {
                            bad = Some("an `asm` output must be a single scalar (an integer, float, pointer or vector)");
                            continue;
                        }
                    },
                    None => None,
                };
                match (input, op.writes) {
                    (Some(val), false) => ir_ops.push(ir::AsmOperand::In { reg: spec, val }),
                    (Some(in_val), true) => {
                        let ty = out_ty.unwrap_or_else(|| func.value_type(in_val));
                        ir_ops.push(ir::AsmOperand::InOut { reg: spec, in_val, ty, late: op.late });
                        out_targets.push(op.output.map(|o| o as usize));
                    }
                    (None, true) if op.output.is_none() && op.explicit => clobbers.push(reg_name.to_string()),
                    (None, true) => {
                        let ty = out_ty.unwrap_or(ir::Type::I64);
                        ir_ops.push(ir::AsmOperand::Out { reg: spec, ty, late: op.late });
                        out_targets.push(op.output.map(|o| o as usize));
                    }
                    (None, false) => {}
                }
            }
        });
        if let Some(msg) = bad {
            tcx.dcx().struct_span_err(body.span, msg).emit();
            return;
        }
        let clobber_abi = info.clobber_abi.map(|_| ir::CallConv::C);
        let data = ir::InlineAsmData { template: info.template.clone(), operands: ir_ops, clobbers, clobber_abi, options };
        let results = self.with_func(|func| func.inline_asm(data));
        for (value, target) in results.into_iter().zip(out_targets) {
            let Some(o) = target else { continue };
            let place = out_places[o];
            let ty = out_tys[o].unwrap();
            self.store_operand(OperandValue::Immediate(ObsVal::ssa(value, ty)), place);
        }
    }
}
