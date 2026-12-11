//! Coercions (rustc's `coercion.rs`): the implicit conversions at a site
//! with a known expected type.
//!
//! - `never` to any type;
//! - `&mut T` to `&T`, and `&T` / `&mut T` to raw pointers;
//! - `&mut T` to `&mut T`, as a reborrow;
//! - `&[T; N]` to `&[T]`;
//! - `&&T` to `&T` (deref coercion through references);
//! - a function item to a function pointer;
//! - a function literal or function to a `func` value (exception 14).

use vsc_hir::{self as hir, HirId, LangItem};
use vsc_infer::TypeError;
use vsc_middle::ty::*;
use vsc_trait_selection::{FulfillCtxt, Obligation, ObligationKind};

use crate::FnCtxt;

impl<'a, 'tcx> FnCtxt<'a, 'tcx> {
    /// Checks whether a concrete/param type `src` can be unsized to `dyn preds`.
    /// On success returns any remaining obligations (e.g. for unresolved int/float vars).
    /// `dyn A + Send + Sync` to `dyn A`: the same trait object with auto
    /// traits dropped, which keeps its vtable.
    fn drops_only_auto_traits(&self, src: Ty<'tcx>, dst: Ty<'tcx>) -> bool {
        let (TyKind::Dynamic(sp, _), TyKind::Dynamic(dp, _)) = (*src.kind(), *dst.kind()) else { return false };
        vsc_middle::ty::principal_trait(self.tcx, sp) == vsc_middle::ty::principal_trait(self.tcx, dp)
            && dp.iter().all(|p| sp.contains(p))
    }

    fn check_unsize_to_dyn(
        &self,
        src: Ty<'tcx>,
        preds: &'tcx [ExistentialPredicate<'tcx>],
    ) -> Option<Vec<Obligation<'tcx>>> {
        let tcx = self.tcx;
        let src = self.infcx.shallow_resolve(src);
        if matches!(
            src.kind(),
            TyKind::Dynamic(..) | TyKind::Slice(_) | TyKind::Str | TyKind::Foreign(_) | TyKind::Error
        ) {
            return None;
        }
        let tmp = FulfillCtxt::default();
        for pred in preds {
            match *pred {
                ExistentialPredicate::Trait { def_id, args } => {
                    let mut full = Vec::with_capacity(1 + args.len());
                    full.push(GenericArg::Type(src));
                    full.extend_from_slice(args);
                    tmp.register(Obligation {
                        kind: ObligationKind::Trait(TraitRef { def_id, args: tcx.mk_args(&full) }),
                        span: vsc_span::DUMMY_SP,
                    });
                }
                ExistentialPredicate::Projection { def_id, args, term } => {
                    let mut full = Vec::with_capacity(1 + args.len());
                    full.push(GenericArg::Type(src));
                    full.extend_from_slice(args);
                    tmp.register(Obligation {
                        kind: ObligationKind::Projection(AliasTy { def_id, args: tcx.mk_args(&full) }, term),
                        span: vsc_span::DUMMY_SP,
                    });
                }
            }
        }
        let errs = tmp.select_where_possible(&self.selcx());
        if !errs.is_empty() {
            return None;
        }
        if tmp.is_empty() {
            return Some(Vec::new());
        }
        // Only leave pending obligations if `src` is an unresolved numeric literal var.
        if matches!(src.kind(), TyKind::Infer(InferTy::IntVar(_) | InferTy::FloatVar(_))) {
            let mut rem = Vec::new();
            for pred in preds {
                match *pred {
                    ExistentialPredicate::Trait { def_id, args } => {
                        let mut full = Vec::with_capacity(1 + args.len());
                        full.push(GenericArg::Type(src));
                        full.extend_from_slice(args);
                        rem.push(Obligation {
                            kind: ObligationKind::Trait(TraitRef { def_id, args: tcx.mk_args(&full) }),
                            span: vsc_span::DUMMY_SP,
                        });
                    }
                    ExistentialPredicate::Projection { def_id, args, term } => {
                        let mut full = Vec::with_capacity(1 + args.len());
                        full.push(GenericArg::Type(src));
                        full.extend_from_slice(args);
                        rem.push(Obligation {
                            kind: ObligationKind::Projection(AliasTy { def_id, args: tcx.mk_args(&full) }, term),
                            span: vsc_span::DUMMY_SP,
                        });
                    }
                }
            }
            return Some(rem);
        }
        None
    }

    /// Coerces `e`, whose type is `from`, to `to`; reports a mismatch.
    pub fn demand_coerce(&self, e: &hir::Expr, from: Ty<'tcx>, to: Ty<'tcx>) -> Ty<'tcx> {
        // A value whose type waits on an obligation (a `for` loop's item,
        // `<I as Iterator>.Item`) gets it first, so it's coerced rather than
        // unified with the target: `takes(s)` with `s: &String`.
        if matches!(self.infcx.shallow_resolve(from).kind(), TyKind::Infer(InferTy::TyVar(_))) {
            self.select_where_possible();
        }
        match self.try_coerce(Some(e.hir_id), from, to) {
            Ok(t) => t,
            Err(_) => {
                self.report_mismatch(e.span, to, from);
                to
            }
        }
    }

    pub fn try_coerce(&self, id: Option<HirId>, from: Ty<'tcx>, to: Ty<'tcx>) -> Result<Ty<'tcx>, TypeError> {
        let infcx = self.infcx;
        let r = infcx.commit_if_ok(|| self.coerce_inner(from, to));
        match r {
            Ok((ty, adj, pending)) => {
                if let Some(id) = id {
                    if let Some(u) = adj.iter().find(|a| matches!(a.kind, Adjust::Unsize)) {
                        let span = self.spans.borrow().get(&id).copied().unwrap_or(vsc_span::DUMMY_SP);
                        self.check_dyn_compatible(u.target, span);
                    }
                    self.write_adjustments(id, adj);
                    for o in pending {
                        self.fulfill.register(o);
                    }
                }
                Ok(ty)
            }
            Err(e) => Err(e),
        }
    }

    /// Like `try_coerce`, but returns whether the coercion produced an `Adjust::Unsize` step.
    pub fn try_coerce_unsize(&self, id: HirId, from: Ty<'tcx>, to: Ty<'tcx>) -> bool {
        let infcx = self.infcx;
        let r = infcx.commit_if_ok(|| {
            let (ty, adj, pending) = self.coerce_inner(from, to)?;
            if adj.iter().any(|a| matches!(a.kind, Adjust::Unsize)) {
                Ok((ty, adj, pending))
            } else {
                Err(TypeError)
            }
        });
        if let Ok((_, adj, pending)) = r {
            if let Some(u) = adj.iter().find(|a| matches!(a.kind, Adjust::Unsize)) {
                let span = self.spans.borrow().get(&id).copied().unwrap_or(vsc_span::DUMMY_SP);
                self.check_dyn_compatible(u.target, span);
            }
            self.write_adjustments(id, adj);
            for o in pending {
                self.fulfill.register(o);
            }
            true
        } else {
            false
        }
    }

    fn coerce_inner(
        &self,
        from: Ty<'tcx>,
        to: Ty<'tcx>,
    ) -> Result<(Ty<'tcx>, Vec<Adjustment<'tcx>>, Vec<Obligation<'tcx>>), TypeError> {
        let tcx = self.tcx;
        let infcx = self.infcx;
        let a = infcx.shallow_resolve(from);
        let b = infcx.shallow_resolve(to);
        if matches!(a.kind(), TyKind::Never) {
            if matches!(b.kind(), TyKind::Never) {
                return Ok((b, Vec::new(), Vec::new()));
            }
            return Ok((b, vec![Adjustment { kind: Adjust::NeverToAny, target: b }], Vec::new()));
        }
        if matches!(a.kind(), TyKind::Infer(InferTy::TyVar(_))) || matches!(b.kind(), TyKind::Infer(InferTy::TyVar(_))) {
            infcx.unify(a, b)?;
            return Ok((b, Vec::new(), Vec::new()));
        }
        match (*a.kind(), *b.kind()) {
            (TyKind::Ref(_, ta, ma), TyKind::Ref(_, tb, mb)) if ma.is_mut() || !mb.is_mut() => {
                // The same type, reborrowed: `&mut` to `&`, or `&mut` to
                // `&mut` (`&mut *x`, so `x` can be used again after the call,
                // as Rust's `coerce_borrowed_pointer` does).
                if infcx.probe(|| infcx.unify(ta, tb).is_ok()) {
                    infcx.unify(ta, tb)?;
                    let adj = if ma.is_mut() {
                        vec![Adjustment { kind: Adjust::Deref(None), target: ta }, Adjustment { kind: Adjust::Borrow(mb), target: b }]
                    } else {
                        Vec::new()
                    };
                    return Ok((b, adj, Vec::new()));
                }
                let ta_res = infcx.shallow_resolve(ta);
                let tb_res = infcx.shallow_resolve(tb);
                // `&[T; N]` to `&[T]`.
                if let (TyKind::Array(t, _), TyKind::Slice(u)) = (*ta_res.kind(), *tb_res.kind()) {
                    infcx.unify(t, u)?;
                    let mut adj = Vec::new();
                    if ma.is_mut() {
                        let ref_ta = tcx.mk_ref(tcx.regions.re_erased, ta, mb);
                        adj.push(Adjustment { kind: Adjust::Deref(None), target: ta });
                        adj.push(Adjustment { kind: Adjust::Borrow(mb), target: ref_ta });
                    }
                    adj.push(Adjustment { kind: Adjust::Unsize, target: b });
                    return Ok((b, adj, Vec::new()));
                }
                // `&(dyn A + Send)` to `&dyn A`.
                if self.drops_only_auto_traits(ta_res, tb_res) {
                    let mut adj = Vec::new();
                    if ma.is_mut() {
                        let ref_ta = tcx.mk_ref(tcx.regions.re_erased, ta, mb);
                        adj.push(Adjustment { kind: Adjust::Deref(None), target: ta });
                        adj.push(Adjustment { kind: Adjust::Borrow(mb), target: ref_ta });
                    }
                    adj.push(Adjustment { kind: Adjust::Unsize, target: b });
                    return Ok((b, adj, Vec::new()));
                }
                // `&T` / `&mut T` to `&dyn Trait` / `&mut dyn Trait`.
                if let TyKind::Dynamic(preds, _) = *tb_res.kind() {
                    if let Some(pending) = self.check_unsize_to_dyn(ta_res, preds) {
                        let mut adj = Vec::new();
                        if ma.is_mut() {
                            let ref_ta = tcx.mk_ref(tcx.regions.re_erased, ta, mb);
                            adj.push(Adjustment { kind: Adjust::Deref(None), target: ta });
                            adj.push(Adjustment { kind: Adjust::Borrow(mb), target: ref_ta });
                        }
                        adj.push(Adjustment { kind: Adjust::Unsize, target: b });
                        return Ok((b, adj, pending));
                    }
                }
                // Deref coercion: `&&T` to `&T`, `&String` to `&string`, `&Vec<T>` to `&[T]`,
                // `&Box<T>` to `&T`, `&Box<T>` to `&dyn Trait`, and `&mut` equivalents via `DerefMut`.
                let mut t = ta_res;
                let mut adj = vec![Adjustment { kind: Adjust::Deref(None), target: ta }];
                for _ in 0..16 {
                    let step = match *t.kind() {
                        TyKind::Ref(_, inner, m) if !mb.is_mut() || m.is_mut() => Some((inner, None)),
                        TyKind::Adt(d, args) if tcx.is_lang_item(d.did(), LangItem::Class) && args.len() == 1 => {
                            Some((args[0].expect_ty(), None))
                        }
                        _ => self
                            .try_overloaded_deref(t, mb, vsc_span::DUMMY_SP, false)
                            .map(|(next, od)| (next, Some(od))),
                    };
                    let Some((inner, od)) = step else { break };
                    adj.push(Adjustment { kind: Adjust::Deref(od), target: inner });
                    let inner_res = infcx.shallow_resolve(inner);
                    if infcx.probe(|| infcx.unify(inner_res, tb).is_ok()) {
                        infcx.unify(inner_res, tb)?;
                        adj.push(Adjustment { kind: Adjust::Borrow(mb), target: b });
                        return Ok((b, adj, Vec::new()));
                    }
                    if let (TyKind::Array(elem, _), TyKind::Slice(u)) = (*inner_res.kind(), *tb_res.kind()) {
                        if infcx.probe(|| infcx.unify(elem, u).is_ok()) {
                            infcx.unify(elem, u)?;
                            let arr_ref = tcx.mk_ref(tcx.regions.re_erased, inner_res, mb);
                            adj.push(Adjustment { kind: Adjust::Borrow(mb), target: arr_ref });
                            adj.push(Adjustment { kind: Adjust::Unsize, target: b });
                            return Ok((b, adj, Vec::new()));
                        }
                    }
                    if let TyKind::Dynamic(preds, _) = *tb_res.kind() {
                        if let Some(pending) = self.check_unsize_to_dyn(inner_res, preds) {
                            let inner_ref = tcx.mk_ref(tcx.regions.re_erased, inner_res, mb);
                            adj.push(Adjustment { kind: Adjust::Borrow(mb), target: inner_ref });
                            adj.push(Adjustment { kind: Adjust::Unsize, target: b });
                            return Ok((b, adj, pending));
                        }
                    }
                    t = inner_res;
                }
                Err(TypeError)
            }
            (TyKind::Ref(_, ta, ma), TyKind::RawPtr(tb, mb)) if ma.is_mut() || !mb.is_mut() => {
                let ta_res = infcx.shallow_resolve(ta);
                let tb_res = infcx.shallow_resolve(tb);
                if infcx.probe(|| infcx.unify(ta_res, tb_res).is_ok()) {
                    infcx.unify(ta_res, tb_res)?;
                    return Ok((b, vec![Adjustment { kind: Adjust::Deref(None), target: ta }, Adjustment { kind: Adjust::Borrow(mb), target: b }], Vec::new()));
                }
                if let TyKind::Dynamic(preds, _) = *tb_res.kind() {
                    if let Some(pending) = self.check_unsize_to_dyn(ta_res, preds) {
                        let raw_ta = tcx.mk_ty(TyKind::RawPtr(ta, mb));
                        return Ok((
                            b,
                            vec![
                                Adjustment { kind: Adjust::Deref(None), target: ta },
                                Adjustment { kind: Adjust::Borrow(mb), target: raw_ta },
                                Adjustment { kind: Adjust::Unsize, target: b },
                            ],
                            pending,
                        ));
                    }
                }
                Err(TypeError)
            }
            (TyKind::RawPtr(ta, ma), TyKind::RawPtr(tb, mb)) if ma.is_mut() || !mb.is_mut() => {
                let ta_res = infcx.shallow_resolve(ta);
                let tb_res = infcx.shallow_resolve(tb);
                if infcx.probe(|| infcx.unify(ta_res, tb_res).is_ok()) {
                    infcx.unify(ta_res, tb_res)?;
                    return Ok((b, Vec::new(), Vec::new()));
                }
                if let (TyKind::Array(t, _), TyKind::Slice(u)) = (*ta_res.kind(), *tb_res.kind()) {
                    infcx.unify(t, u)?;
                    return Ok((b, vec![Adjustment { kind: Adjust::Unsize, target: b }], Vec::new()));
                }
                if let TyKind::Dynamic(preds, _) = *tb_res.kind() {
                    if let Some(pending) = self.check_unsize_to_dyn(ta_res, preds) {
                        return Ok((b, vec![Adjustment { kind: Adjust::Unsize, target: b }], pending));
                    }
                }
                Err(TypeError)
            }
            // `Box<T>` -> `Box<dyn Trait>` and `Box<[T; N]>` -> `Box<[T]>`,
            // and the same for `Arc` and `Rc`.
            (TyKind::Adt(da, args_a), TyKind::Adt(db, args_b))
                if da == db
                    && tcx.is_unsizing_pointer(da.did())
                    && args_a.len() == 1
                    && args_b.len() == 1 =>
            {
                let ta = infcx.shallow_resolve(args_a[0].expect_ty());
                let tb = infcx.shallow_resolve(args_b[0].expect_ty());
                if infcx.probe(|| infcx.unify(ta, tb).is_ok()) {
                    infcx.unify(ta, tb)?;
                    return Ok((b, Vec::new(), Vec::new()));
                }
                if let (TyKind::Array(t, _), TyKind::Slice(u)) = (*ta.kind(), *tb.kind()) {
                    infcx.unify(t, u)?;
                    return Ok((b, vec![Adjustment { kind: Adjust::Unsize, target: b }], Vec::new()));
                }
                // `Box<dyn A + Send>` to `Box<dyn A>`.
                if self.drops_only_auto_traits(ta, tb) {
                    return Ok((b, vec![Adjustment { kind: Adjust::Unsize, target: b }], Vec::new()));
                }
                if let TyKind::Dynamic(preds, _) = *tb.kind() {
                    if let Some(pending) = self.check_unsize_to_dyn(ta, preds) {
                        return Ok((b, vec![Adjustment { kind: Adjust::Unsize, target: b }], pending));
                    }
                }
                Err(TypeError)
            }
            (TyKind::FnDef(def, args), TyKind::FnPtr(sig)) => {
                let fsig = self.raw_sig(def, args);
                infcx.unify_sigs(fsig, sig.value)?;
                Ok((b, vec![Adjustment { kind: Adjust::ReifyFnPointer, target: b }], Vec::new()))
            }
            (TyKind::Closure(_, cargs), TyKind::FnPtr(sig)) => {
                let csig = closure_sig(cargs);
                infcx.unify_sigs(csig, sig.value)?;
                Ok((b, vec![Adjustment { kind: Adjust::ReifyFnPointer, target: b }], Vec::new()))
            }
            // A `func` value from a function or function literal
            // (exception 14).
            (TyKind::FnDef(..) | TyKind::Closure(..) | TyKind::FnPtr(_), TyKind::Adt(d, bargs))
                if tcx.is_lang_item(d.did(), LangItem::Func) && bargs.len() == 1 =>
            {
                let TyKind::FnPtr(target) = *infcx.shallow_resolve(bargs[0].expect_ty()).kind() else {
                    infcx.unify(a, b)?;
                    return Ok((b, Vec::new(), Vec::new()));
                };
                let sig = match *a.kind() {
                    TyKind::FnDef(def, args) => self.raw_sig(def, args),
                    TyKind::Closure(_, cargs) => closure_sig(cargs),
                    TyKind::FnPtr(s) => s.value,
                    _ => unreachable!(),
                };
                // A `func` value is called with Rust's ABI and is safe.
                let sig = FnSig { safety: target.value.safety, abi: target.value.abi, ..sig };
                infcx.unify_sigs(sig, target.value)?;
                Ok((b, vec![Adjustment { kind: Adjust::ToFunc, target: b }], Vec::new()))
            }
            _ => {
                infcx.unify(a, b)?;
                Ok((b, Vec::new(), Vec::new()))
            }
        }
    }
}

/// A function literal's signature, kept as its type's argument.
pub fn closure_sig(cargs: GenericArgsRef<'_>) -> FnSig<'_> {
    match *cargs.last().expect("closure missing signature arg").expect_ty().kind() {
        TyKind::FnPtr(s) => s.value,
        _ => unreachable!("a function literal's argument is its signature"),
    }
}
