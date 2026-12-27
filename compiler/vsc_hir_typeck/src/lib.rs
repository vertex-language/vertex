//! Type checking function bodies (rustc's `rustc_hir_typeck`).
//!
//! Each body (a function's, constant's or static's; function literals go
//! with their enclosing body) is checked by a `FnCtxt`: expressions are
//! checked against an expected type where one is known, unknown types
//! become inference variables, trait bounds are proven by
//! `vsc_trait_selection`, and at the end every type is resolved and written
//! to the body's `TypeckResults`.
//!
//! Where Vertex differs:
//!
//! - Exception 10: a block's last expression statement is its value, but
//!   when the block is expected to be `()`, the value is discarded. So
//!   `if ok { list.Pop() }` and a function returning `()` whose last line
//!   returns something are fine, as they would be in Rust with a `;`.
//! - Exception 3: a class value is `Class<C>`; its fields and methods are
//!   reached through it as if it were `C`.
//! - Exception 14: a `func` value is called like a function, and a function
//!   literal or function coerces to one.
//!
//! Not written yet: `async`, operator traits (operators work on primitive
//! types only), closures as `Fn` trait objects, and `unsafe` checking
//! (rustc does that on THIR).

mod coercion;
mod dyn_compat;
pub mod dump;
mod expr;
mod method;
mod op;
mod pat;
mod unused;
mod upvar;

#[cfg(test)]
mod tests;

use std::cell::{Cell, RefCell};

use vsc_data_structures::FxHashMap;
use vsc_errors::{Diag, ErrCode};
use vsc_hir::def::DefKind;
use vsc_hir::{self as hir, HirId};
use vsc_hir_analysis::hir_ty_lowering::{ElidedRegions, ItemCtxt};
use vsc_infer::InferCtxt;
use vsc_middle::hir::map::Node;
use vsc_middle::query::Providers;
use vsc_middle::ty::*;
use vsc_span::Span;
use vsc_span::def_id::{DefId, LocalDefId};
use vsc_trait_selection::{FulfillCtxt, FulfillmentError, Obligation, ObligationKind, ParamEnv, SelectionCtxt};

pub fn provide(providers: &mut Providers) {
    providers.typeck = typeck;
}

/// Type checks every body in the crate.
pub fn check_crate(tcx: TyCtxt<'_>) {
    for (local, info) in tcx.defs.iter_enumerated() {
        if body_of(tcx, local).is_some()
            && !matches!(info.kind, DefKind::Closure | DefKind::Coroutine | DefKind::InlineConst)
            && tcx.should_check_body(local)
        {
            tcx.typeck(local.to_def_id());
        }
    }
}

/// The body a definition owns, if it has one of its own.
pub fn body_of(tcx: TyCtxt<'_>, def: LocalDefId) -> Option<hir::BodyId> {
    tcx.body_owned_by(def)
}

/// A launch has nowhere to put a value per thread, so an `Err` a kernel
/// returned would vanish.
fn check_kernel_output<'tcx>(tcx: TyCtxt<'tcx>, def: LocalDefId, output: Ty<'tcx>) {
    let is_result = matches!(*output.kind(), TyKind::Adt(adt, _) if tcx.is_lang_item(adt.did(), hir::LangItem::Result));
    if !is_result || !vsc_trait_selection::is_kernel_fn(tcx, def.to_def_id()) {
        return;
    }
    let span = match tcx.hir_node(def) {
        Some(Node::Item(hir::Item { kind: hir::ItemKind::Fn { sig, .. }, .. })) => match &sig.decl.output {
            hir::FnRetTy::Return(t) => t.span,
            hir::FnRetTy::DefaultReturn(span) => *span,
        },
        _ => tcx.def_span(def.to_def_id()),
    };
    tcx.dcx()
        .struct_span_err(span, "a `kernel func` can't return a `Result`")
        .with_note("a launch has nowhere to put an error from each thread, so it would be lost")
        .with_help("handle errors in the kernel: `let (x, err) = f()`, then `if err != nil { … }`")
        .emit();
}

fn typeck<'tcx>(tcx: TyCtxt<'tcx>, def: DefId) -> TypeckResults<'tcx> {
    let local = def.expect_local();
    let Some(body_id) = body_of(tcx, local) else { return TypeckResults::new(local) };
    let body = tcx.hir_crate.body(body_id);
    let infcx = InferCtxt::new(tcx);
    let param_env = ParamEnv::for_item(tcx, def);
    let fcx = FnCtxt::new(tcx, &infcx, &param_env, def);

    match tcx.def_kind(def) {
        DefKind::Fn | DefKind::AssocFn => {
            let sig = fcx.liberated_fn_sig(def);
            check_kernel_output(tcx, local, sig.output());
            let ret_ty = if let TyKind::Opaque(opaque_def, _) = *sig.output().kind() {
                if let Some(opaque_local) = opaque_def.as_local() {
                    let hidden = fcx.infcx.next_ty_var();
                    fcx.pending_opaques.borrow_mut().push((opaque_local, hidden, body.value.span));
                    hidden
                } else {
                    sig.output()
                }
            } else {
                sig.output()
            };
            fcx.check_fn_body(body, sig.inputs(), ret_ty);
            fcx.check_pending_opaques();
        }
        DefKind::AnonConst => {
            // Array lengths are `uint`s; enum discriminants `int`s.
            let parent = tcx.parent(def);
            let ty = if tcx.def_kind(parent) == DefKind::Variant { tcx.types.isize } else { tcx.types.usize };
            fcx.check_fn_body(body, &[], ty);
        }
        _ => {
            let ty = fcx.normalize(tcx.erase_regions(tcx.type_of(def)), body.value.span);
            fcx.check_fn_body(body, &[], ty);
        }
    }
    let results = fcx.finish();
    if !results.tainted_by_errors {
        unused::check_body(tcx, def, body, &results);
    }
    results
}

/// What a breakable expression (`loop`, a labeled block) collects from its
/// `break`s.
struct Breakable<'tcx> {
    id: HirId,
    /// The type `break` values coerce to; `None` for `while` and `for`.
    target: Option<Ty<'tcx>>,
    may_break: bool,
}

pub struct FnCtxt<'a, 'tcx> {
    pub tcx: TyCtxt<'tcx>,
    pub infcx: &'a InferCtxt<'tcx>,
    param_env: &'a ParamEnv<'tcx>,
    fulfill: FulfillCtxt<'tcx>,
    pub body_owner: DefId,
    pub(crate) results: RefCell<TypeckResults<'tcx>>,
    /// Where each node is, to report unresolved types.
    spans: RefCell<FxHashMap<HirId, Span>>,
    locals: RefCell<FxHashMap<HirId, Ty<'tcx>>>,
    /// What `return` coerces to: the function's, then each enclosing
    /// function literal's.
    ret_tys: RefCell<Vec<Ty<'tcx>>>,
    breakables: RefCell<Vec<Breakable<'tcx>>>,
    /// Whether the code checked so far always diverges (rustc's `Diverges`).
    diverges: Cell<bool>,
    /// Casts, checked once types are known.
    deferred_casts: RefCell<Vec<(HirId, Span, Ty<'tcx>, Ty<'tcx>)>>,
    tainted: Cell<bool>,
    /// Integer literals, to check they fit their type once it's known
    /// (rustc's `overflowing_literals`, an error by default): span, value,
    /// negated, type.
    pub(crate) int_literals: RefCell<Vec<(Span, u128, bool, Ty<'tcx>)>>,
    /// The session's error count when checking started: any error since
    /// (a missing lang item, say) taints the body too.
    errors_at_start: usize,
    /// For each function literal checked: the captured variables it
    /// mutates, which make the literals around it `FnMut` too.
    pub(crate) closure_mutations: RefCell<FxHashMap<LocalDefId, Vec<(HirId, Span, vsc_span::Symbol)>>>,
    /// Each function literal's `func(…) -> T`, for diagnostics.
    pub(crate) closure_decl_spans: RefCell<FxHashMap<LocalDefId, Span>>,
    /// Types a callee's `T: static` bounds apply to: a function literal
    /// passed there outlives the caller, so it captures by value.
    pub(crate) static_bounds: RefCell<Vec<Ty<'tcx>>>,
    /// Traits already reported as not dyn compatible (E0038).
    pub(crate) reported_dyn: RefCell<vsc_data_structures::FxHashSet<DefId>>,
    /// Whether we are currently checking inside an `async` coroutine body.
    pub(crate) in_async: Cell<bool>,
    /// Opaque return types (`impl Trait` / `async func`) whose hidden type is being inferred.
    pub(crate) pending_opaques: RefCell<Vec<(LocalDefId, Ty<'tcx>, Span)>>,
}

/// What an expression is expected to be.
#[derive(Clone, Copy, Debug)]
pub enum Expectation<'tcx> {
    None,
    HasType(Ty<'tcx>),
    /// The operand of `as`: only a hint, which a number literal takes when
    /// it fits (`0xffffffff as uint32` is a `uint32`, as in rustc's
    /// `ExpectCastableToType`).
    CastableToType(Ty<'tcx>),
}

impl<'tcx> Expectation<'tcx> {
    pub fn only_has_type(self) -> Option<Ty<'tcx>> {
        match self {
            Expectation::HasType(t) => Some(t),
            Expectation::None | Expectation::CastableToType(_) => None,
        }
    }

    /// The type, whether required or only hinted.
    pub fn to_option(self) -> Option<Ty<'tcx>> {
        match self {
            Expectation::HasType(t) | Expectation::CastableToType(t) => Some(t),
            Expectation::None => None,
        }
    }
}

impl<'a, 'tcx> FnCtxt<'a, 'tcx> {
    fn new(tcx: TyCtxt<'tcx>, infcx: &'a InferCtxt<'tcx>, param_env: &'a ParamEnv<'tcx>, body_owner: DefId) -> Self {
        FnCtxt {
            tcx,
            infcx,
            param_env,
            fulfill: FulfillCtxt::default(),
            body_owner,
            results: RefCell::new(TypeckResults::new(body_owner.expect_local())),
            spans: RefCell::new(FxHashMap::default()),
            locals: RefCell::new(FxHashMap::default()),
            ret_tys: RefCell::new(Vec::new()),
            breakables: RefCell::new(Vec::new()),
            diverges: Cell::new(false),
            deferred_casts: RefCell::new(Vec::new()),
            tainted: Cell::new(false),
            int_literals: RefCell::new(Vec::new()),
            errors_at_start: tcx.dcx().err_count(),
            closure_mutations: RefCell::default(),
            closure_decl_spans: RefCell::default(),
            static_bounds: RefCell::default(),
            reported_dyn: RefCell::default(),
            in_async: Cell::new(false),
            pending_opaques: RefCell::default(),
        }
    }

    /// Checks that each inferred opaque return type satisfies its declared `item_bounds`
    /// and records it into `results.concrete_opaque_types`.
    fn check_pending_opaques(&self) {
        use vsc_middle::ty::fold::{TypeFolder, super_fold_ty};
        struct ReplaceOpaque<'tcx> {
            tcx: TyCtxt<'tcx>,
            target: DefId,
            replacement: Ty<'tcx>,
        }
        impl<'tcx> TypeFolder<'tcx> for ReplaceOpaque<'tcx> {
            fn tcx(&self) -> TyCtxt<'tcx> {
                self.tcx
            }
            fn fold_ty(&mut self, ty: Ty<'tcx>) -> Ty<'tcx> {
                if let TyKind::Opaque(d, _) = *ty.kind() {
                    if d == self.target {
                        return self.replacement;
                    }
                }
                super_fold_ty(self, ty)
            }
        }
        let pending = std::mem::take(&mut *self.pending_opaques.borrow_mut());
        for (opaque_local, hidden_ty, span) in pending {
            let opaque_def = opaque_local.to_def_id();
            let hidden = self.infcx.resolve_vars_if_possible(hidden_ty);
            self.results.borrow_mut().concrete_opaque_types.insert(opaque_local, hidden);
            let mut folder = ReplaceOpaque { tcx: self.tcx, target: opaque_def, replacement: hidden };
            for &(clause, bspan) in self.tcx.item_bounds(opaque_def).predicates {
                let use_span = if bspan.is_dummy() { span } else { bspan };
                match self.tcx.erase_regions_clause(clause) {
                    Clause::Trait(tr) => {
                        let args: Vec<_> = tr
                            .args
                            .iter()
                            .map(|a| match *a {
                                GenericArg::Type(t) => GenericArg::Type(folder.fold_ty(t)),
                                other => other,
                            })
                            .collect();
                        self.fulfill.register(Obligation {
                            kind: ObligationKind::Trait(TraitRef { def_id: tr.def_id, args: self.tcx.mk_args(&args) }),
                            span: use_span,
                        });
                    }
                    Clause::Projection(alias, term) => {
                        let args: Vec<_> = alias
                            .args
                            .iter()
                            .map(|a| match *a {
                                GenericArg::Type(t) => GenericArg::Type(folder.fold_ty(t)),
                                other => other,
                            })
                            .collect();
                        let term = folder.fold_ty(term);
                        self.fulfill.register(Obligation {
                            kind: ObligationKind::Projection(
                                AliasTy { def_id: alias.def_id, args: self.tcx.mk_args(&args) },
                                term,
                            ),
                            span: use_span,
                        });
                    }
                    _ => {}
                }
            }
        }
    }

    fn selcx(&self) -> SelectionCtxt<'_, 'tcx> {
        SelectionCtxt::new(self.infcx, self.param_env)
    }

    // -----------------------------------------------------------------------
    // Errors
    // -----------------------------------------------------------------------

    /// Has an error been reported while checking this body?
    pub fn is_tainted(&self) -> bool {
        self.tainted.get() || self.tcx.dcx().err_count() > self.errors_at_start
    }

    pub fn err(&self, span: Span, msg: impl Into<String>) -> Diag<'tcx> {
        self.tainted.set(true);
        self.tcx.dcx().struct_span_err(span, msg)
    }

    pub fn ty_str(&self, ty: Ty<'tcx>) -> String {
        self.tcx.ty_to_string(self.infcx.resolve_vars_if_possible(ty))
    }

    /// Has an error made `ty` meaningless (so further errors would only
    /// repeat it)?
    pub fn references_error(&self, ty: Ty<'tcx>) -> bool {
        let ty = self.infcx.resolve_vars_if_possible(ty);
        let mut e = false;
        vsc_infer::walk_tys(ty, &mut |t| e |= matches!(t.kind(), TyKind::Error));
        e
    }

    pub fn report_mismatch(&self, span: Span, expected: Ty<'tcx>, found: Ty<'tcx>) {
        if self.references_error(expected) || self.references_error(found) {
            return;
        }
        let (es, fs) = (self.ty_str(expected), self.ty_str(found));
        let mut err = self
            .err(span, "mismatched types")
            .with_code(ErrCode(308))
            .with_span_label(span, format!("expected `{es}`, found `{fs}`"));
        // `&string` is both a string slice and a reference to an owned
        // `string`: say which is which.
        if es == fs {
            let describe = |t: Ty<'tcx>| self.describe_same_named(t);
            if let (Some(e), Some(f)) = (describe(expected), describe(found)) {
                err = err.with_note(format!("expected {e}, found {f}"));
                if e.contains("owned") && f.contains("slice") {
                    err = err.with_help("a slice can't be borrowed as an owned `string`: make one with `String.from(...)`");
                }
            }
        }
        err.emit();
    }

    /// For two types that print alike: what a reference to a string is.
    fn describe_same_named(&self, t: Ty<'tcx>) -> Option<&'static str> {
        let t = self.infcx.resolve_vars_if_possible(t);
        let TyKind::Ref(_, inner, _) = *t.kind() else { return None };
        match *inner.kind() {
            TyKind::Str => Some("a string slice (`&string`)"),
            TyKind::Adt(d, _) if self.tcx.is_lang_item(d.did(), vsc_hir::LangItem::String) => {
                Some("a reference to an owned `string`")
            }
            _ => None,
        }
    }

    /// Makes `actual` equal `expected`, or reports a mismatch.
    pub fn demand_eq(&self, span: Span, expected: Ty<'tcx>, actual: Ty<'tcx>) {
        if self.infcx.commit_if_ok(|| self.infcx.unify(expected, actual)).is_err() {
            self.report_mismatch(span, expected, actual);
        }
    }

    // -----------------------------------------------------------------------
    // Recording
    // -----------------------------------------------------------------------

    pub fn write_ty(&self, id: HirId, span: Span, ty: Ty<'tcx>) {
        self.results.borrow_mut().node_types.insert(id, ty);
        self.spans.borrow_mut().insert(id, span);
    }

    pub fn write_args(&self, id: HirId, args: GenericArgsRef<'tcx>) {
        self.results.borrow_mut().node_args.insert(id, args);
    }

    pub fn write_resolution(&self, id: HirId, kind: DefKind, def: DefId) {
        self.results.borrow_mut().type_dependent_defs.insert(id, (kind, def));
    }

    pub fn write_adjustments(&self, id: HirId, adj: Vec<Adjustment<'tcx>>) {
        if !adj.is_empty() {
            self.results.borrow_mut().adjustments.entry(id).or_default().extend(adj);
        }
    }

    pub fn write_field_index(&self, id: HirId, index: usize) {
        self.results.borrow_mut().field_indices.insert(id, index);
    }

    pub fn local_ty(&self, id: HirId) -> Option<Ty<'tcx>> {
        self.locals.borrow().get(&id).copied()
    }

    pub fn declare_local(&self, id: HirId, ty: Ty<'tcx>) {
        self.locals.borrow_mut().insert(id, ty);
    }

    // -----------------------------------------------------------------------
    // Types from signatures and written types
    // -----------------------------------------------------------------------

    /// A type written in the body.
    pub fn lower_ty(&self, t: &hir::Ty) -> Ty<'tcx> {
        let ty = ItemCtxt::new(self.tcx, self.body_owner, ElidedRegions::Body).lower_ty(t);
        let ty = self.infcx.replace_fresh(self.tcx.erase_regions(ty));
        self.normalize(ty, t.span)
    }

    pub fn lower_qpath_ty(&self, q: &hir::QPath, span: Span) -> Ty<'tcx> {
        let ty = ItemCtxt::new(self.tcx, self.body_owner, ElidedRegions::Body).lower_qpath(q, span);
        let ty = self.infcx.replace_fresh(self.tcx.erase_regions(ty));
        self.normalize(ty, span)
    }

    pub fn lower_array_len(&self, c: &hir::AnonConst) -> Const<'tcx> {
        ItemCtxt::new(self.tcx, self.body_owner, ElidedRegions::Body).lower_array_len(c)
    }

    /// Explicit generic arguments for `def`'s own parameters, in a body.
    pub fn lower_own_args(&self, def: DefId, args: &hir::GenericArgs, span: Span) -> GenericArgsRef<'tcx> {
        let lowered = ItemCtxt::new(self.tcx, self.body_owner, ElidedRegions::Body).lower_generic_args(def, Some(args), None, span);
        let v: Vec<_> = lowered
            .iter()
            .map(|a| match *a {
                GenericArg::Type(t) => GenericArg::Type(self.infcx.replace_fresh(self.tcx.erase_regions(t))),
                GenericArg::Region(_) => GenericArg::Region(self.tcx.regions.re_erased),
                GenericArg::Const(c) => GenericArg::Const(self.infcx.replace_fresh_const(c)),
            })
            .collect();
        self.tcx.mk_args(&v)
    }

    pub fn normalize(&self, ty: Ty<'tcx>, span: Span) -> Ty<'tcx> {
        vsc_trait_selection::normalize(&self.selcx(), &self.fulfill, ty, span)
    }

    /// `def`'s type for these arguments, regions erased and normalized.
    pub fn instantiate_type_of(&self, def: DefId, args: GenericArgsRef<'tcx>, span: Span) -> Ty<'tcx> {
        let ty = self.tcx.erase_regions(self.tcx.instantiate(self.tcx.type_of(def), args));
        self.normalize(ty, span)
    }

    /// A function's signature for these arguments.
    pub fn instantiate_sig(&self, def: DefId, args: GenericArgsRef<'tcx>, span: Span) -> FnSig<'tcx> {
        let sig = self.tcx.fn_sig(def).skip_binder();
        let io: Vec<Ty<'tcx>> = sig
            .inputs_and_output
            .iter()
            .map(|t| {
                let t = self.tcx.erase_regions(self.tcx.instantiate(*t, args));
                self.normalize(t, span)
            })
            .collect();
        FnSig { inputs_and_output: self.tcx.mk_type_list(&io), ..sig }
    }

    /// The signature of the function being checked, in terms of its own
    /// parameters.
    fn liberated_fn_sig(&self, def: DefId) -> FnSig<'tcx> {
        let span = self.tcx.def_span(def);
        self.instantiate_sig(def, self.tcx.identity_args(def), span)
    }

    pub fn register_trait(&self, tr: TraitRef<'tcx>, span: Span) {
        self.fulfill.register(Obligation { kind: ObligationKind::Trait(tr), span });
    }

    /// Registers the item's where clauses for these arguments.
    pub fn register_predicates(&self, def: DefId, args: GenericArgsRef<'tcx>, span: Span) {
        let mut d = Some(def);
        while let Some(x) = d {
            let p = self.tcx.predicates_of(x);
            for (c, _) in p.predicates {
                let inst = self.tcx.instantiate_clause(*c, args);
                if let Clause::TypeOutlives(t, r) = inst
                    && matches!(r.kind(), vsc_middle::ty::RegionKind::ReStatic)
                {
                    self.static_bounds.borrow_mut().push(t);
                }
                match self.tcx.erase_regions_clause(inst) {
                    Clause::Trait(t) => {
                        // A trait's `Self: Trait` is the caller's obligation
                        // too, so it's kept. Normalize projections inside its
                        // arguments so bounds like `B: FromIterator<Self.Item>`
                        // and `S: Sum<Self.Item>` resolve cleanly.
                        let norm_args: Vec<GenericArg<'tcx>> = t
                            .args
                            .iter()
                            .map(|&a| match a {
                                GenericArg::Type(ty) => GenericArg::Type(self.normalize(ty, span)),
                                other => other,
                            })
                            .collect();
                        let t = TraitRef { def_id: t.def_id, args: self.tcx.mk_args(&norm_args) };
                        self.register_trait(t, span)
                    }
                    Clause::Projection(a, t) => {
                        let norm_t = self.normalize(t, span);
                        self.fulfill.register(Obligation { kind: ObligationKind::Projection(a, norm_t), span });
                    }
                    _ => {}
                }
            }
            d = p.parent;
        }
    }

    pub fn select_where_possible(&self) {
        let errors = self.fulfill.select_where_possible(&self.selcx());
        self.report_fulfillment_errors(errors);
    }

    /// The type, known well enough to look inside: pending bounds are
    /// proven first. A type still unknown is an error.
    pub fn structurally_resolve(&self, ty: Ty<'tcx>, span: Span) -> Ty<'tcx> {
        let mut t = self.infcx.shallow_resolve(ty);
        if matches!(t.kind(), TyKind::Infer(InferTy::TyVar(_))) {
            self.select_where_possible();
            t = self.infcx.shallow_resolve(ty);
        }
        if matches!(t.kind(), TyKind::Infer(InferTy::TyVar(_))) {
            if !self.is_tainted() {
                self.err(span, "type annotations needed")
                    .with_code(ErrCode(282))
                    .with_span_label(span, "type must be known at this point")
                    .emit();
            }
            self.tainted.set(true);
            let _ = self.infcx.unify(t, self.tcx.types.error);
            return self.tcx.types.error;
        }
        t
    }

    /// A function literal that mutates what it captures passed where `Fn`
    /// is required (rustc's E0525). Returns whether it reported one.
    fn report_closure_kind_error(&self, tr: TraitRef<'tcx>, self_ty: Ty<'tcx>, span: Span) -> bool {
        let Some(wanted) = vsc_trait_selection::fn_trait_kind(self.tcx, tr.def_id) else { return false };
        let TyKind::Closure(def, _) = *self_ty.kind() else { return false };
        let Some(found) = self.infcx.closure_kinds.borrow().get(&def).copied() else { return false };
        if found.extends(wanted) {
            return false;
        }
        let name = |k: ClosureKind| match k {
            ClosureKind::Fn => "Fn",
            ClosureKind::FnMut => "FnMut",
            ClosureKind::FnOnce => "FnOnce",
        };
        let closure_span = self.closure_decl_spans.borrow().get(&def.expect_local()).copied().unwrap_or_else(|| self.tcx.def_span(def));
        let mut diag = self
            .err(closure_span, format!(
                "expected a function literal that implements the `{}` trait, but this function literal only implements `{}`",
                name(wanted),
                name(found)
            ))
            .with_code(ErrCode(525))
            .with_span_label(closure_span, format!("this function literal implements `{}`, not `{}`", name(found), name(wanted)));
        if let Some(&(_, at, var_name)) = self.closure_mutations.borrow().get(&def.expect_local()).and_then(|m| m.first()) {
            diag = diag.with_span_label(at, format!("function literal is `{}` because it mutates the variable `{var_name}` here", name(found)));
        }
        diag.with_span_label(span, format!("the requirement to implement `{}` derives from here", name(wanted))).emit();
        true
    }

    fn report_fulfillment_errors(&self, errors: Vec<FulfillmentError<'tcx>>) {
        for e in errors {
            match e {
                FulfillmentError::Unsatisfied(o) => {
                    let ObligationKind::Trait(tr) = o.kind else { continue };
                    let self_ty = self.infcx.resolve_vars_if_possible(tr.self_ty());
                    if self.references_error(self_ty) {
                        continue;
                    }
                    let tr = TraitRef { def_id: tr.def_id, args: self.infcx.resolve_args(tr.args) };
                    if self.report_closure_kind_error(tr, self_ty, o.span) || self.report_propagation_error(tr, self_ty, o.span) {
                        continue;
                    }
                    let trait_str = self.tcx.trait_ref_to_string(tr);
                    let ty_str = self.ty_str(self_ty);
                    self.err(o.span, format!("the trait bound `{ty_str}: {trait_str}` is not satisfied"))
                        .with_code(ErrCode(277))
                        .with_span_label(o.span, format!("the trait `{trait_str}` is not implemented for `{ty_str}`"))
                        .emit();
                }
                FulfillmentError::ProjectionMismatch { obligation, normalized } => {
                    let ObligationKind::Projection(alias, ty) = obligation.kind else { continue };
                    if self.references_error(normalized) || self.references_error(ty) {
                        continue;
                    }
                    let alias_ty = self.tcx.mk_ty(TyKind::Alias(AliasTy { def_id: alias.def_id, args: self.infcx.resolve_args(alias.args) }));
                    self.err(obligation.span, format!("type mismatch resolving `{} == {}`", self.ty_str(alias_ty), self.ty_str(ty)))
                        .with_code(ErrCode(271))
                        .with_span_label(obligation.span, format!("expected `{}`, found `{}`", self.ty_str(ty), self.ty_str(normalized)))
                        .emit();
                }
                FulfillmentError::Ambiguous(o) => {
                    if self.is_tainted() {
                        continue;
                    }
                    let what = match o.kind {
                        ObligationKind::Trait(tr) => {
                            let tr = TraitRef { def_id: tr.def_id, args: self.infcx.resolve_args(tr.args) };
                            format!("{}: {}", self.ty_str(tr.self_ty()), self.tcx.trait_ref_to_string(tr))
                        }
                        ObligationKind::Projection(a, t) => {
                            let alias_ty = self.tcx.mk_ty(TyKind::Alias(a));
                            format!("{} == {}", self.ty_str(alias_ty), self.ty_str(t))
                        }
                    };
                    self.err(o.span, "type annotations needed")
                        .with_code(ErrCode(283))
                        .with_span_label(o.span, format!("cannot satisfy `{what}`"))
                        .emit();
                }
            }
        }
    }

    /// A `?` or failed `return` whose error can't leave the function around it:
    /// `output: FromResidual<residual>` doesn't hold.
    fn report_propagation_error(&self, tr: TraitRef<'tcx>, output: Ty<'tcx>, span: Span) -> bool {
        let tcx = self.tcx;
        let lang = |item| tcx.lang_items().get(item);
        if lang(hir::LangItem::TryTraitFromResidual).and_then(|m| tcx.opt_parent(m)) != Some(tr.def_id) {
            return false;
        }
        let [_, GenericArg::Type(residual)] = *tr.args else { return false };
        let option = lang(hir::LangItem::OptionSome).and_then(|v| tcx.opt_parent(v));
        // The error type of a `Result`, or none for an `Option`.
        let error_ty = |ty: Ty<'tcx>| match *ty.kind() {
            TyKind::Adt(adt, args) if tcx.is_lang_item(adt.did(), hir::LangItem::Result) => match args[1] {
                GenericArg::Type(e) => Some(Some(e)),
                _ => None,
            },
            TyKind::Adt(adt, _) if Some(adt.did()) == option => Some(None),
            _ => None,
        };
        let Some(found) = error_ty(residual) else { return false };
        let output_str = self.ty_str(output);
        let err = match (error_ty(output), found) {
            // `return f()?` or `return ()` in an `-> error`.
            (Some(Some(_)), Some(found)) if self.infcx.shallow_resolve(found) == tcx.types.unit => self
                .err(span, "`return` with a value fails here, and this has no error")
                .with_span_label(span, "a function that returns only an `error` succeeds with a bare `return`")
                .with_help("put the call on its own line, then `return`"),
            (Some(Some(wanted)), Some(found)) => {
                let (wanted, found) = (self.ty_str(wanted), self.ty_str(found));
                self.err(span, format!("this error, a `{found}`, can't be converted to `{wanted}`"))
                    .with_span_label(span, format!("`{wanted}` doesn't implement `From<{found}>`"))
                    .with_help("implement it, or convert the error first with `.mapErr(…)`")
            }
            (Some(Some(_)), None) => self
                .err(span, "`?` can't be used on an `Option` in a function that returns a `Result`")
                .with_span_label(span, "a `None` has no error to pass up")
                .with_help("name the error: `.okOr(err)?`"),
            (Some(None), Some(_)) => self
                .err(span, "an error can't be passed up from a function that returns an `Option`")
                .with_span_label(span, format!("this function returns `{output_str}`"))
                .with_help("to drop the error, write `.ok()?`"),
            (None, Some(_)) => self
                .err(span, format!("an error can't be passed up from a function that returns `{output_str}`"))
                .with_span_label(span, "there is nowhere for the error to go")
                .with_help("end what the function returns with `error`, or handle the error here: `let (x, err) = f()`, then `if err != nil { … }`"),
            _ => self
                .err(span, format!("`?` can't be used on an `Option` in a function that returns `{output_str}`"))
                .with_span_label(span, "there is nowhere for the `None` to go")
                .with_help("handle it with `let Some(x) = … else { … }`"),
        };
        err.with_code(ErrCode(277)).emit();
        true
    }

    // -----------------------------------------------------------------------
    // Bodies
    // -----------------------------------------------------------------------

    fn check_fn_body(&self, body: &hir::Body, inputs: &[Ty<'tcx>], output: Ty<'tcx>) {
        for (param, &ty) in body.params.iter().zip(inputs) {
            self.check_pat_top(&param.pat, ty);
        }
        self.ret_tys.borrow_mut().push(output);
        self.check_expr_coercible_to_type(&body.value, output);
        self.ret_tys.borrow_mut().pop();
    }

    /// Breakable scopes: `loop` and labeled blocks.
    fn with_breakable<R>(&self, id: HirId, target: Option<Ty<'tcx>>, f: impl FnOnce() -> R) -> (R, bool) {
        self.breakables.borrow_mut().push(Breakable { id, target, may_break: false });
        let r = f();
        let b = self.breakables.borrow_mut().pop().unwrap();
        (r, b.may_break)
    }

    /// Resolves everything and builds the results.
    fn finish(self) -> TypeckResults<'tcx> {
        let tcx = self.tcx;
        self.select_where_possible();
        // Unsuffixed literals that nothing constrained: `int32` and
        // `float64`, as in Rust.
        for v in self.infcx.unbound_numeric_vars() {
            let default = match v.kind() {
                TyKind::Infer(InferTy::IntVar(_)) => tcx.mk_ty(TyKind::Int(IntTy::I32)),
                _ => tcx.mk_ty(TyKind::Float(vsc_hir::def::FloatTy::F64)),
            };
            let _ = self.infcx.unify(v, default);
        }
        let errors = self.fulfill.select_all_or_error(&self.selcx());
        self.report_fulfillment_errors(errors);
        for (src_id, span, from, to) in std::mem::take(&mut *self.deferred_casts.borrow_mut()) {
            self.check_cast(src_id, span, from, to);
        }
        for (span, value, negated, ty) in std::mem::take(&mut *self.int_literals.borrow_mut()) {
            self.check_int_literal(span, value, negated, ty);
        }

        let mut reported = self.is_tainted();
        let mut results = self.results.into_inner();
        let spans = self.spans.into_inner();
        let infcx = self.infcx;
        let mut resolve = |ty: Ty<'tcx>, span: Option<Span>| -> Ty<'tcx> {
            let r = infcx.resolve_vars_if_possible(ty);
            if infcx.has_infer(r) {
                if !reported {
                    if let Some(span) = span {
                        tcx.dcx()
                            .struct_span_err(span, "type annotations needed")
                            .with_code(ErrCode(282))
                            .with_span_label(span, format!("cannot infer the type: `{}`", tcx.ty_to_string(r)))
                            .emit();
                        reported = true;
                    }
                }
                return replace_infer_with_error(tcx, r);
            }
            r
        };
        let mut ids: Vec<HirId> = results.node_types.keys().copied().collect();
        ids.sort_by_key(|id| spans.get(id).map(|s| (s.lo(), s.hi())));
        for id in ids {
            let ty = results.node_types[&id];
            let r = resolve(ty, spans.get(&id).copied());
            results.node_types.insert(id, r);
        }
        for args in results.node_args.values_mut() {
            *args = resolve_args_or_error(tcx, infcx, args);
        }
        for adj in results.adjustments.values_mut() {
            for a in adj.iter_mut() {
                a.target = replace_infer_with_error(tcx, infcx.resolve_vars_if_possible(a.target));
                if let Adjust::Deref(Some(od)) = &mut a.kind {
                    od.args = resolve_args_or_error(tcx, infcx, od.args);
                }
            }
        }
        for tys in results.pat_adjustments.values_mut() {
            for t in tys.iter_mut() {
                *t = replace_infer_with_error(tcx, infcx.resolve_vars_if_possible(*t));
            }
        }
        for sig in results.closure_sigs.values_mut() {
            let io: Vec<_> =
                sig.value.inputs_and_output.iter().map(|t| replace_infer_with_error(tcx, infcx.resolve_vars_if_possible(*t))).collect();
            sig.value.inputs_and_output = tcx.mk_type_list(&io);
        }
        for ty in results.concrete_opaque_types.values_mut() {
            *ty = replace_infer_with_error(tcx, infcx.resolve_vars_if_possible(*ty));
        }
        for info in results.await_info.values_mut() {
            info.into_future_args = resolve_args_or_error(tcx, infcx, info.into_future_args);
            info.future_ty = replace_infer_with_error(tcx, infcx.resolve_vars_if_possible(info.future_ty));
            info.poll_args = resolve_args_or_error(tcx, infcx, info.poll_args);
            info.output_ty = replace_infer_with_error(tcx, infcx.resolve_vars_if_possible(info.output_ty));
        }
        results.tainted_by_errors = reported;
        results
    }
}

fn resolve_args_or_error<'tcx>(tcx: TyCtxt<'tcx>, infcx: &InferCtxt<'tcx>, args: GenericArgsRef<'tcx>) -> GenericArgsRef<'tcx> {
    let v: Vec<_> = args
        .iter()
        .map(|a| match *a {
            GenericArg::Type(t) => GenericArg::Type(replace_infer_with_error(tcx, infcx.resolve_vars_if_possible(t))),
            GenericArg::Const(c) => GenericArg::Const(replace_const_infer_with_error(tcx, infcx.resolve_const(c))),
            other => other,
        })
        .collect();
    tcx.mk_args(&v)
}

fn replace_infer_with_error<'tcx>(tcx: TyCtxt<'tcx>, ty: Ty<'tcx>) -> Ty<'tcx> {
    InferToError(tcx).fold_ty(ty)
}

/// A constant still unknown after type checking becomes an error constant,
/// which unifies with any (as before const inference).
fn replace_const_infer_with_error<'tcx>(tcx: TyCtxt<'tcx>, c: Const<'tcx>) -> Const<'tcx> {
    InferToError(tcx).fold_const(c)
}

use vsc_middle::ty::fold::TypeFolder as _;

struct InferToError<'tcx>(TyCtxt<'tcx>);

impl<'tcx> vsc_middle::ty::fold::TypeFolder<'tcx> for InferToError<'tcx> {
    fn tcx(&self) -> TyCtxt<'tcx> {
        self.0
    }
    fn fold_ty(&mut self, t: Ty<'tcx>) -> Ty<'tcx> {
        match t.kind() {
            TyKind::Infer(_) => self.0.types.error,
            _ => vsc_middle::ty::fold::super_fold_ty(self, t),
        }
    }
    fn fold_const(&mut self, c: Const<'tcx>) -> Const<'tcx> {
        match c.kind() {
            ConstKind::Infer(_) => self.0.mk_const(ConstKind::Error),
            _ => vsc_middle::ty::fold::super_fold_const(self, c),
        }
    }
}
