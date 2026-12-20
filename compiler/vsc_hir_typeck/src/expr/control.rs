//! Control flow (`if`, `match`, blocks, statements), `.await`, and closures.

use vsc_errors::ErrCode;
use vsc_hir::{self as hir, LangItem};
use vsc_middle::ty::*;
use vsc_trait_selection::{Obligation, ObligationKind};

use super::CoerceMany;
use crate::{Expectation, FnCtxt};

impl<'a, 'tcx> FnCtxt<'a, 'tcx> {
    pub(super) fn check_if(&self, cond: &hir::Expr, then: &hir::Expr, els: Option<&hir::Expr>, expected: Expectation<'tcx>) -> Ty<'tcx> {
        let tcx = self.tcx;
        self.check_expr_coercible_to_type(cond, tcx.types.bool);
        let cond_diverges = self.diverges.replace(false);
        match els {
            None => {
                // Exception 10: the block's value, if any, is discarded.
                self.check_expr_coercible_to_type(then, tcx.types.unit);
                self.diverges.set(cond_diverges);
                tcx.types.unit
            }
            Some(els) => {
                let mut many = CoerceMany { target: expected.only_has_type() };
                let tt = self.check_expr_with_expectation(then, expected);
                let then_diverges = self.diverges.replace(false);
                self.coerce_many(&mut many, then, tt, "`if` and `else` have incompatible types");
                let et = self.check_expr_with_expectation(els, expected);
                let else_diverges = self.diverges.get();
                self.coerce_many(&mut many, els, et, "`if` and `else` have incompatible types");
                self.diverges.set(cond_diverges || (then_diverges && else_diverges));
                many.target.unwrap_or(tcx.types.never)
            }
        }
    }

    pub(super) fn check_match(&self, scrutinee: &hir::Expr, arms: &[hir::Arm], source: hir::MatchSource, expected: Expectation<'tcx>) -> Ty<'tcx> {
        let tcx = self.tcx;
        let mut st = self.check_expr(scrutinee);
        if source == hir::MatchSource::TryExceptDesugar {
            st = self.check_question_in_try(scrutinee, st);
        }
        let scrutinee_diverges = self.diverges.replace(false);
        let mut many = CoerceMany { target: expected.only_has_type() };
        let mut all_diverge = true;
        for arm in arms {
            self.diverges.set(false);
            self.check_pat_top(&arm.pat, st);
            if let Some(g) = &arm.guard {
                self.check_expr_coercible_to_type(g, tcx.types.bool);
            }
            let t = self.check_expr_with_expectation(&arm.body, expected);
            all_diverge &= self.diverges.get();
            self.coerce_many(&mut many, &arm.body, t, "`match` arms have incompatible types");
        }
        self.diverges.set(scrutinee_diverges || all_diverge);
        many.target.unwrap_or(tcx.types.never)
    }

    // -----------------------------------------------------------------------
    // `raises`, `raise` and `try … except`
    // -----------------------------------------------------------------------

    /// `try { … } except err { … }`. Both blocks have the expression's type,
    /// as the branches of an `if … else` do.
    pub(super) fn check_try_except(&self, t: &hir::TryExcept, expected: Expectation<'tcx>) -> Ty<'tcx> {
        let tcx = self.tcx;
        let raises = t.raises.as_ref().map(|ty| self.lower_ty(ty));
        let Some(result) = tcx.require_lang_item(LangItem::Result, t.body.span) else { return tcx.types.error };
        let ok = expected.only_has_type().unwrap_or_else(|| self.infcx.next_ty_var());
        let err = match raises {
            Some(ty) => ty,
            None if !t.can_raise => tcx.types.never,
            None => self.infcx.next_ty_var(),
        };
        let result = tcx.mk_adt(tcx.adt_def(result), tcx.mk_args(&[GenericArg::Type(ok), GenericArg::Type(err)]));
        self.check_expr_coercible_to_type(&t.body, result);
        let body_diverges = self.diverges.replace(false);
        let mut many = CoerceMany { target: Some(ok) };
        for arm in &t.arms {
            self.diverges.set(false);
            self.check_pat_top(&arm.pat, result);
            let ty = self.check_expr_with_expectation(&arm.body, Expectation::HasType(ok));
            self.coerce_many(&mut many, &arm.body, ty, "`try` and `except` have incompatible types");
        }
        // The last arm is the `except`'s.
        let handler_diverges = !t.can_raise || self.diverges.get();
        self.diverges.set(body_diverges && handler_diverges);
        if body_diverges && handler_diverges { tcx.types.never } else { ok }
    }

    /// The operand of a `?` whose `try` handles it: only a `Result` has an
    /// error to hand to `except`.
    fn check_question_in_try(&self, x: &hir::Expr, ty: Ty<'tcx>) -> Ty<'tcx> {
        let tcx = self.tcx;
        let ty = self.structurally_resolve(ty, x.span);
        let is_option = match *ty.kind() {
            TyKind::Error => return ty,
            TyKind::Adt(adt, _) if tcx.is_lang_item(adt.did(), LangItem::Result) => return ty,
            TyKind::Adt(adt, _) => tcx.lang_items().get(LangItem::OptionSome).and_then(|some| tcx.opt_parent(some)) == Some(adt.did()),
            _ => false,
        };
        let what = if is_option { "an `Option`".to_string() } else { format!("a value of type `{}`", self.ty_str(ty)) };
        let mut err = self
            .err(x.span, format!("`?` can't be used on {what} in a `try`"))
            .with_code(ErrCode(277))
            .with_span_label(x.span, "only a `Result` has an error for `except`");
        if is_option {
            err = err.with_help("give the missing value an error: `.okOr(err)?`");
        }
        err.emit();
        tcx.types.error
    }

    /// The `Ok(value)` and `Err(err)` that `raises`, `raise` and `try` lower
    /// to. The `Result` they make is known from where it goes, so the value
    /// is checked against exactly its success or error type: a block whose
    /// success type is `()` discards its value, for one.
    pub(super) fn check_result_ctor(&self, e: &hir::Expr, callee: &hir::Expr, item: LangItem, arg: &hir::Expr, expected: Expectation<'tcx>) -> Ty<'tcx> {
        let tcx = self.tcx;
        let callee_ty = self.check_expr(callee);
        let TyKind::FnDef(def, args) = *callee_ty.kind() else {
            self.check_expr(arg);
            return tcx.types.error;
        };
        let sig = self.instantiate_sig(def, args, e.span);
        if let Some(exp) = expected.only_has_type() {
            let _ = self.infcx.commit_if_ok(|| self.infcx.unify(sig.output(), exp));
        }
        let wanted = sig.inputs()[0];
        let found = self.check_expr_with_expectation(arg, Expectation::HasType(wanted));
        if item == LangItem::ResultOk {
            if self.try_coerce(Some(arg.hir_id), found, wanted).is_err() {
                self.report_success_mismatch(arg, wanted, found);
            }
            return sig.output();
        }
        // Errors aren't converted here, not even by a coercion: a `try`
        // without a clause needs them all to have one type.
        let never = matches!(self.infcx.shallow_resolve(found).kind(), TyKind::Never);
        if never {
            self.demand_coerce(arg, found, wanted);
        } else if self.infcx.commit_if_ok(|| self.infcx.unify(wanted, found)).is_err() && !self.references_error(wanted) && !self.references_error(found) {
            let (wanted, found) = (self.ty_str(wanted), self.ty_str(found));
            self.err(arg.span, "the errors in a `try` have different types")
                .with_code(ErrCode(308))
                .with_span_label(arg.span, format!("this error is a `{found}`, and an earlier one is a `{wanted}`"))
                .with_help("name a type that both convert to with `From`: `try raises E { … }`")
                .emit();
        }
        sig.output()
    }

    /// A body with `raises` whose value isn't its success type.
    fn report_success_mismatch(&self, value: &hir::Expr, wanted: Ty<'tcx>, found: Ty<'tcx>) {
        let tcx = self.tcx;
        if self.references_error(wanted) || self.references_error(found) {
            return;
        }
        // What was written: the last expression of the body.
        let mut written = value;
        while let hir::ExprKind::Block(b, None) = &written.kind {
            match &b.expr {
                Some(tail) => written = tail,
                None => break,
            }
        }
        let found_ty = self.infcx.shallow_resolve(found);
        if !matches!(*found_ty.kind(), TyKind::Adt(adt, _) if tcx.is_lang_item(adt.did(), LangItem::Result)) {
            self.report_mismatch(written.span, wanted, found);
            return;
        }
        let (wanted, found) = (self.ty_str(wanted), self.ty_str(found));
        let help = match self.written_result_ctor(written) {
            Some(LangItem::ResultErr) => "use `raise err` instead of `Err(err)`",
            Some(_) => "`raises` already wraps the value: leave out the `Ok(…)`",
            None => "add `?` to take the value and pass the error up",
        };
        self.err(written.span, "mismatched types")
            .with_code(ErrCode(308))
            .with_span_label(written.span, format!("expected `{wanted}`, found `{found}`"))
            .with_note("with `raises`, a function's value is its success value")
            .with_help(help)
            .emit();
    }

    /// Whether `e` is written `Ok(…)` or `Err(…)`.
    fn written_result_ctor(&self, e: &hir::Expr) -> Option<LangItem> {
        crate::unused::result_ctor(self.tcx, e, |id| self.results.borrow().node_types.get(&id).copied())
    }

    pub(super) fn coerce_many(&self, many: &mut CoerceMany<'tcx>, e: &hir::Expr, ty: Ty<'tcx>, msg: &str) {
        let resolved = self.infcx.shallow_resolve(ty);
        match many.target {
            None if matches!(resolved.kind(), TyKind::Never) => {}
            None => many.target = Some(ty),
            Some(target) => {
                if self.try_coerce(Some(e.hir_id), ty, target).is_ok() {
                    return;
                }
                // The earlier branches may coerce to this one's type
                // (`never` first, say); otherwise they don't fit.
                if self.infcx.commit_if_ok(|| self.infcx.unify(target, ty)).is_err() {
                    if self.references_error(target) || self.references_error(ty) {
                        return;
                    }
                    self.err(e.span, msg)
                        .with_code(ErrCode(308))
                        .with_span_label(e.span, format!("expected `{}`, found `{}`", self.ty_str(target), self.ty_str(ty)))
                        .emit();
                }
            }
        }
    }

    pub fn check_block(&self, b: &hir::Block, expected: Expectation<'tcx>) -> Ty<'tcx> {
        let tcx = self.tcx;
        for s in &b.stmts {
            self.check_stmt(s);
        }
        let expects_unit = expected.only_has_type().is_some_and(|t| self.infcx.shallow_resolve(t) == tcx.types.unit);
        let ty = match &b.expr {
            // Exception 10: a block expected to be `()` discards its value. A
            // last `if`, `try`, `match` with blocks for arms or other block
            // is then a statement like those before it, so its branches
            // discard their values too and needn't agree on a type.
            Some(tail) if expects_unit && is_statement_like(tail) => {
                let t = self.check_expr_with_expectation(tail, Expectation::HasType(tcx.types.unit));
                self.demand_coerce(tail, t, tcx.types.unit);
                // By its type: a `loop` that `break`s leaves `diverges` set.
                if matches!(self.infcx.shallow_resolve(t).kind(), TyKind::Never) { tcx.types.never } else { tcx.types.unit }
            }
            Some(tail) if expects_unit => {
                let t = self.check_discarded(tail);
                if matches!(self.infcx.shallow_resolve(t).kind(), TyKind::Never) { tcx.types.never } else { tcx.types.unit }
            }
            Some(tail) => self.check_expr_with_expectation(tail, expected),
            None if self.diverges.get() => tcx.types.never,
            None => tcx.types.unit,
        };
        self.write_ty(b.hir_id, b.span, ty);
        ty
    }

    pub(super) fn check_stmt(&self, s: &hir::Stmt) {
        let tcx = self.tcx;
        match &s.kind {
            hir::StmtKind::Let(l) => {
                let declared = l.ty.as_ref().map(|t| self.lower_ty(t));
                let ty = match (&l.init, declared) {
                    (Some(init), Some(d)) => {
                        self.check_expr_coercible_to_type(init, d);
                        d
                    }
                    (Some(init), None) => self.check_expr(init),
                    (None, Some(d)) => d,
                    (None, None) => self.infcx.next_ty_var(),
                };
                self.write_ty(l.hir_id, l.span, ty);
                self.check_pat_top(&l.pat, ty);
                if let Some(els) = &l.els {
                    let before = self.diverges.replace(false);
                    let t = self.check_block(els, Expectation::None);
                    if !matches!(self.infcx.shallow_resolve(t).kind(), TyKind::Never) && !self.diverges.get() {
                        self.err(els.span, "`else` clause of `let...else` does not diverge")
                            .with_code(ErrCode(308))
                            .with_help("try adding a diverging expression, such as `return` or `panic()`")
                            .emit();
                    }
                    self.diverges.set(before);
                }
            }
            hir::StmtKind::Item(_) => {}
            hir::StmtKind::Semi(e) => {
                // A block-like statement (`if`, `match`, a block, a loop) is
                // `()`, as in Rust without a `;`. Exception 10 then lets
                // the blocks inside discard their values.
                // `x?` lowers to a `match` but isn't block-like: its value is
                // discarded, as rustc's `x?;`.
                if crate::unused::is_block_like(e) {
                    self.check_expr_coercible_to_type(e, tcx.types.unit);
                } else {
                    self.check_discarded(e);
                }
            }
        }
    }

    /// Checks an expression whose value is dropped. A dropped `Ok(…)` or
    /// `Err(…)` leaves its other type open, which would be reported as "type
    /// annotations needed" rather than as an unused `Result`: it's `never`.
    fn check_discarded(&self, e: &hir::Expr) -> Ty<'tcx> {
        let ty = self.check_expr(e);
        let results = &self.results;
        if crate::unused::result_ctor(self.tcx, e, |id| results.borrow().node_type(id)).is_some()
            && let TyKind::Adt(_, args) = *self.infcx.shallow_resolve(ty).kind()
        {
            for arg in args.iter() {
                let GenericArg::Type(arg) = *arg else { continue };
                let arg = self.infcx.shallow_resolve(arg);
                if matches!(arg.kind(), TyKind::Infer(InferTy::TyVar(_))) {
                    self.demand_eq(e.span, arg, self.tcx.types.never);
                }
            }
        }
        ty
    }

    // -----------------------------------------------------------------------
    // Function literals
    // -----------------------------------------------------------------------

    pub(super) fn check_await(&self, e: &hir::Expr, x: &hir::Expr) -> Ty<'tcx> {
        let tcx = self.tcx;
        let expr_ty = self.check_expr(x);
        if !self.in_async.get() {
            self.err(e.span, "`.await` is only allowed inside `async` functions and blocks")
                .with_code(ErrCode(728))
                .with_span_label(e.span, "only allowed inside `async` functions and blocks")
                .emit();
            return tcx.types.error;
        }
        let expr_ty = self.structurally_resolve(expr_ty, x.span);
        if expr_ty == tcx.types.error {
            return tcx.types.error;
        }
        let Some(future_trait) = tcx.require_lang_item(LangItem::Future, e.span) else {
            return tcx.types.error;
        };
        let Some(future_output) = tcx.require_lang_item(LangItem::FutureOutput, e.span) else {
            return tcx.types.error;
        };
        let Some(poll_def) = tcx.require_lang_item(LangItem::FuturePoll, e.span) else {
            return tcx.types.error;
        };

        // Check whether `expr_ty` directly implements `Future`; otherwise convert via `IntoFuture`.
        let direct_future = self.infcx.probe(|| {
            let tr = TraitRef { def_id: future_trait, args: tcx.mk_args(&[GenericArg::Type(expr_ty)]) };
            matches!(self.selcx().select(tr, e.span), vsc_trait_selection::Selection::Selected(..))
        });

        let (into_future_def, into_future_args, future_ty) = if direct_future {
            let tr = TraitRef { def_id: future_trait, args: tcx.mk_args(&[GenericArg::Type(expr_ty)]) };
            self.fulfill.register(Obligation { kind: ObligationKind::Trait(tr), span: e.span });
            (None, tcx.mk_args(&[]), expr_ty)
        } else if let (Some(into_trait), Some(into_method)) = (
            tcx.lang_items().get(LangItem::IntoFuture),
            tcx.lang_items().get(LangItem::IntoFutureIntoFuture),
        ) {
            let args = tcx.mk_args(&[GenericArg::Type(expr_ty)]);
            let tr = TraitRef { def_id: into_trait, args };
            self.fulfill.register(Obligation { kind: ObligationKind::Trait(tr), span: e.span });
            let into_assoc = tcx
                .associated_items(into_trait)
                .iter()
                .find(|i| i.kind == AssocKind::Type && i.name.as_str() == "IntoFuture")
                .map(|i| i.def_id);
            let fut_ty = match into_assoc {
                Some(assoc) => {
                    let alias = AliasTy { def_id: assoc, args };
                    self.normalize(tcx.mk_ty(TyKind::Alias(alias)), e.span)
                }
                None => expr_ty,
            };
            (Some(into_method), args, fut_ty)
        } else {
            let tr = TraitRef { def_id: future_trait, args: tcx.mk_args(&[GenericArg::Type(expr_ty)]) };
            self.fulfill.register(Obligation { kind: ObligationKind::Trait(tr), span: e.span });
            (None, tcx.mk_args(&[]), expr_ty)
        };

        let poll_args = tcx.mk_args(&[GenericArg::Type(future_ty)]);
        let output_alias = AliasTy { def_id: future_output, args: poll_args };
        let output_ty = self.normalize(tcx.mk_ty(TyKind::Alias(output_alias)), e.span);
        self.results.borrow_mut().await_info.insert(
            e.hir_id,
            AwaitInfo {
                into_future_def,
                into_future_args,
                future_ty,
                poll_def,
                poll_args,
                output_ty,
            },
        );
        output_ty
    }

    pub(super) fn check_closure(&self, _e: &hir::Expr, c: &hir::Closure, expected: Expectation<'tcx>) -> Ty<'tcx> {
        let tcx = self.tcx;
        if matches!(c.kind, hir::ClosureKind::AsyncBlock | hir::ClosureKind::AsyncFn) {
            // The coroutine an `async func(...)` literal returns: its output
            // is what the literal declares, or inferred.
            let in_literal = c.kind == hir::ClosureKind::AsyncFn
                && tcx.def_kind(tcx.parent(c.def_id.to_def_id())) == vsc_hir::def::DefKind::Closure;
            let out_ty = if in_literal {
                match &c.fn_decl.output {
                    hir::FnRetTy::Return(t) => self.lower_ty(t),
                    hir::FnRetTy::DefaultReturn(_) => self.infcx.next_ty_var(),
                }
            } else if c.kind == hir::ClosureKind::AsyncFn {
                // Constrain the inner coroutine's output type from the enclosing `async func`'s declared return type.
                let mut declared = None;
                if let Some(&(opaque_local, _, _)) = self.pending_opaques.borrow().last() {
                    if let Some(future_output) = tcx.lang_items().get(LangItem::FutureOutput) {
                        for &(clause, _) in tcx.item_bounds(opaque_local.to_def_id()).predicates {
                            if let Clause::Projection(alias, term) = tcx.erase_regions_clause(clause) {
                                if alias.def_id == future_output {
                                    declared = Some(term);
                                    break;
                                }
                            }
                        }
                    }
                }
                declared.unwrap_or_else(|| self.infcx.next_ty_var())
            } else {
                self.infcx.next_ty_var()
            };
            let sig = FnSig {
                inputs_and_output: tcx.mk_type_list(&[out_ty]),
                c_variadic: false,
                safety: Safety::Safe,
                abi: None,
            };
            self.results.borrow_mut().closure_sigs.insert(c.def_id, Binder::dummy(sig));
            let body = tcx.hir_crate.body(c.body);
            let saved_div = self.diverges.replace(false);
            let saved_async = self.in_async.replace(true);
            self.check_fn_body(body, &[], out_ty);
            self.in_async.set(saved_async);
            self.diverges.set(saved_div);
            let out_ty = self.infcx.resolve_vars_if_possible(out_ty);
            let sig = FnSig {
                inputs_and_output: tcx.mk_type_list(&[out_ty]),
                c_variadic: false,
                safety: Safety::Safe,
                abi: None,
            };
            self.results.borrow_mut().closure_sigs.insert(c.def_id, Binder::dummy(sig));
            // An `async` block borrows what it captures unless it escapes
            // (returned, or passed where a `static` value is wanted, as to
            // `task.spawn`) or moves the variable itself: the rule function
            // literals follow (exception 14). An `async func`'s body owns
            // its parameters.
            let by_value_all = c.kind == hir::ClosureKind::AsyncFn || self.literal_escapes(expected);
            let (_, mutated, moved) = self.closure_kind(body);
            if c.kind == hir::ClosureKind::AsyncBlock {
                if by_value_all {
                    self.results.borrow_mut().closure_capture_all_by_value.insert(c.def_id);
                } else {
                    self.closure_mutations.borrow_mut().insert(c.def_id, mutated.clone());
                    self.closure_decl_spans.borrow_mut().insert(c.def_id, c.fn_decl_span);
                }
                if !moved.is_empty() {
                    self.results.borrow_mut().closure_by_value.insert(c.def_id, moved.clone());
                }
            }
            let mutated: vsc_data_structures::FxHashSet<_> = mutated.iter().map(|m| m.0).collect();
            let upvars = self.coroutine_upvar_tys(body, by_value_all, &moved, &mutated);
            self.infcx.coroutine_upvars.borrow_mut().insert(c.def_id.to_def_id(), upvars);
            let parent_args = tcx.identity_args(tcx.parent(c.def_id.to_def_id()));
            let mut coro_args = parent_args.to_vec();
            coro_args.push(GenericArg::Type(out_ty));
            return tcx.mk_ty(TyKind::Coroutine(c.def_id.to_def_id(), tcx.mk_args(&coro_args)));
        }
        let mut io: Vec<Ty<'tcx>> = c.fn_decl.inputs.iter().map(|t| self.lower_ty(t)).collect();
        io.push(match &c.fn_decl.output {
            hir::FnRetTy::Return(t) => self.lower_ty(t),
            hir::FnRetTy::DefaultReturn(_) => self.infcx.next_ty_var(),
        });
        let sig = FnSig { inputs_and_output: tcx.mk_type_list(&io), c_variadic: false, safety: Safety::Safe, abi: None };
        // A literal that escapes owns what it captures (usage guide,
        // "Captures"): one returned as an `impl Fn`, or passed where a
        // `static` value is wanted (`thread.spawn`, `task.spawnBlocking`), as
        // Rust's `move` closures are. `thread.scope`'s `spawn` has no `static`
        // bound, so a literal passed there borrows.
        if self.literal_escapes(expected) {
            self.results.borrow_mut().closure_capture_all_by_value.insert(c.def_id);
        }
        // The expected type fills in what isn't written: `func(x) { … }`
        // passed where a `func(int64) -> int64` is wanted.
        if let Some(exp) = expected.only_has_type() {
            let exp = self.infcx.shallow_resolve(exp);
            let exp_sig = match *exp.kind() {
                TyKind::FnPtr(s) => Some(s.value),
                TyKind::Adt(d, a) if tcx.is_lang_item(d.did(), LangItem::Func) && a.len() == 1 => {
                    match *self.infcx.shallow_resolve(a[0].expect_ty()).kind() {
                        TyKind::FnPtr(s) => Some(s.value),
                        _ => None,
                    }
                }
                _ => None,
            };
            if let Some(s) = exp_sig {
                if s.inputs_and_output.len() == io.len() {
                    for (a, b) in io.iter().zip(s.inputs_and_output.iter()) {
                        let _ = self.infcx.commit_if_ok(|| self.infcx.unify(*a, *b));
                    }
                }
            } else if let Some((ins, out)) = self.fulfill.expected_fn_sig_for(tcx, self.infcx, exp) {
                if ins.len() + 1 == io.len() {
                    for (a, b) in io.iter().zip(ins.iter()) {
                        let _ = self.infcx.commit_if_ok(|| self.infcx.unify(*a, *b));
                    }
                    if let Some(ret) = out {
                        let _ = self.infcx.commit_if_ok(|| self.infcx.unify(*io.last().unwrap(), ret));
                    }
                }
            }
        }
        self.results.borrow_mut().closure_sigs.insert(c.def_id, Binder::dummy(sig));
        let body = tcx.hir_crate.body(c.body);
        let saved = self.diverges.replace(false);
        self.check_fn_body(body, sig.inputs(), sig.output());
        self.diverges.set(saved);
        let (kind, mutated, moved) = self.closure_kind(body);
        // What it captures, for its auto traits (a literal capturing an
        // `Rc` isn't `Send`), as an `async` block's are.
        let by_value_all = self.results.borrow().closure_capture_all_by_value.contains(&c.def_id);
        let mutated_ids: vsc_data_structures::FxHashSet<_> = mutated.iter().map(|m| m.0).collect();
        let upvars = self.coroutine_upvar_tys(body, by_value_all, &moved, &mutated_ids);
        self.infcx.coroutine_upvars.borrow_mut().insert(c.def_id.to_def_id(), upvars);
        self.closure_mutations.borrow_mut().insert(c.def_id, mutated);
        self.closure_decl_spans.borrow_mut().insert(c.def_id, c.fn_decl_span);
        self.infcx.closure_kinds.borrow_mut().insert(c.def_id.to_def_id(), kind);
        self.results.borrow_mut().closure_kinds.insert(c.def_id, kind);
        if !moved.is_empty() {
            self.results.borrow_mut().closure_by_value.insert(c.def_id, moved);
        }
        let sig_ty = tcx.mk_ty(TyKind::FnPtr(Binder::dummy(sig)));
        let parent_args = tcx.identity_args(tcx.parent(c.def_id.to_def_id()));
        let mut closure_args = parent_args.to_vec();
        closure_args.push(GenericArg::Type(sig_ty));
        tcx.mk_ty(TyKind::Closure(c.def_id.to_def_id(), tcx.mk_args(&closure_args)))
    }
}

impl<'a, 'tcx> FnCtxt<'a, 'tcx> {
    /// Whether a function literal or `async` block expected as `expected`
    /// escapes: it's returned as an `impl Trait`, or passed where a
    /// `static` value is wanted.
    fn literal_escapes(&self, expected: Expectation<'tcx>) -> bool {
        expected.only_has_type().is_some_and(|exp| {
            let exp = self.infcx.shallow_resolve(exp);
            let returned = self
                .pending_opaques
                .borrow()
                .iter()
                .any(|&(_, hidden, _)| self.infcx.shallow_resolve(hidden) == exp);
            returned
                || self
                    .static_bounds
                    .borrow()
                    .iter()
                    .any(|&t| self.infcx.shallow_resolve(t) == exp)
        })
    }
}

/// Whether `e`, as the discarded last expression of a block, is checked as a
/// statement: one built of blocks. A `match` whose arms are all bare
/// expressions (`A => f(x)`) keeps its value, for the block to discard.
fn is_statement_like(e: &hir::Expr) -> bool {
    match &e.kind {
        hir::ExprKind::Match(_, arms, hir::MatchSource::Normal) => {
            arms.iter().any(|arm| matches!(arm.body.kind, hir::ExprKind::Block(..)))
        }
        hir::ExprKind::If(_, _, els) => els.is_some(),
        _ => crate::unused::is_block_like(e),
    }
}
