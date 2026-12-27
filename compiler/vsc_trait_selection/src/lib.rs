//! Proving trait bounds (rustc's `rustc_trait_selection`), in its simplest
//! form: a goal `T: Trait` is met by a where clause of the item being
//! checked, or by an impl whose header unifies with it and whose own where
//! clauses can be met. `<T as Trait>.Assoc` normalizes to the selected
//! impl's type for `Assoc`, or the where clause's `Assoc == U`, or stays as
//! it is when `T` is a parameter (a rigid projection).
//!
//! Goals whose types aren't known yet wait in a `FulfillCtxt` and are
//! retried as inference makes progress.

pub mod coherence;

use std::cell::RefCell;

use vsc_hir::def::DefKind;
use vsc_infer::InferCtxt;
use vsc_middle::ty::fold::{self, TypeFolder};
use vsc_middle::ty::*;
use vsc_span::Span;
use vsc_span::def_id::DefId;

/// The where clauses in scope in a body.
#[derive(Clone, Debug, Default)]
pub struct ParamEnv<'tcx> {
    pub clauses: Vec<Clause<'tcx>>,
    /// Which types are `Copy` under these clauses, as `type_is_copy` found
    /// (rustc's `is_copy_raw` query). Borrow checking asks for every operand.
    pub copy_cache: std::cell::RefCell<vsc_data_structures::FxHashMap<Ty<'tcx>, bool>>,
}

impl<'tcx> ParamEnv<'tcx> {
    /// The predicates of `def` and its parents, regions erased.
    pub fn for_item(tcx: TyCtxt<'tcx>, def: DefId) -> Self {
        let mut clauses = Vec::new();
        let mut d = Some(def);
        while let Some(x) = d {
            if matches!(tcx.def_kind(x), DefKind::Closure | DefKind::InlineConst | DefKind::AnonConst) {
                d = tcx.opt_parent(x);
                continue;
            }
            let p = tcx.predicates_of(x);
            clauses.extend(p.predicates.iter().map(|(c, _)| tcx.erase_regions_clause(*c)));
            d = p.parent;
        }
        elaborate(tcx, &mut clauses);
        ParamEnv { clauses, copy_cache: Default::default() }
    }
}

/// Adds what each `T: Trait` implies through the trait's supertraits and
/// associated type bounds: `F: Fn(A)` gives `F: FnMut(A)` and `F: FnOnce(A)`,
/// and `L: Listener` gives `<L as Listener>.Stream: Reader + Writer + Send`
/// (rustc's `elaborate`).
pub fn elaborate<'tcx>(tcx: TyCtxt<'tcx>, clauses: &mut Vec<Clause<'tcx>>) {
    let mut i = 0;
    while i < clauses.len() && clauses.len() < 512 {
        if let Clause::Trait(t) = clauses[i] {
            if tcx.def_kind(t.def_id) == DefKind::Trait {
                // The first predicate of a trait is `Self: Trait` itself.
                for (c, _) in tcx.predicates_of(t.def_id).predicates.iter().skip(1) {
                    let c = tcx.erase_regions_clause(tcx.instantiate_clause(*c, t.args));
                    if !clauses.contains(&c) {
                        clauses.push(c);
                    }
                }
                for item in tcx.associated_items(t.def_id) {
                    if item.kind == AssocKind::Type && tcx.generics_of(item.def_id).own_params.is_empty() {
                        for (c, _) in tcx.predicates_of(item.def_id).predicates {
                            let c = tcx.erase_regions_clause(tcx.instantiate_clause(*c, t.args));
                            if !clauses.contains(&c) {
                                clauses.push(c);
                            }
                        }
                    }
                }
            }
        }
        i += 1;
    }
}

/// Which function trait `def` is, if it's one.
/// Whether `def` is a `kernel func` (`@kernel`).
pub fn is_kernel_fn(tcx: TyCtxt<'_>, def: DefId) -> bool {
    tcx.codegen_fn_attrs(def).flags.contains(vsc_middle::middle::codegen_fn_attrs::CodegenFnAttrFlags::GPU_KERNEL)
}

pub fn fn_trait_kind(tcx: TyCtxt<'_>, def: DefId) -> Option<ClosureKind> {
    let li = tcx.lang_items();
    if li.get(vsc_hir::LangItem::Fn) == Some(def) {
        Some(ClosureKind::Fn)
    } else if li.get(vsc_hir::LangItem::FnMut) == Some(def) {
        Some(ClosureKind::FnMut)
    } else if li.get(vsc_hir::LangItem::FnOnce) == Some(def) {
        Some(ClosureKind::FnOnce)
    } else {
        None
    }
}

/// The operator traits, grouped by what the primitive types implement.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum OpTrait {
    /// `Add`…`Rem` and their `*Assign` forms: numbers, with the same type
    /// on both sides.
    Arith,
    /// `BitAnd`, `BitOr`, `BitXor` and their `*Assign` forms: integers and
    /// `bool`.
    Bit,
    /// `Shl`, `Shr` and their `*Assign` forms: integers, any integer on the
    /// right.
    Shift,
    Neg,
    Not,
    /// `PartialEq` and `PartialOrd`: the scalars.
    Cmp,
}

/// Built-in structural auto traits (`Send`, `Sync`, `Unpin`).
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum AutoTraitKind {
    Send,
    Sync,
    Unpin,
}

pub fn auto_trait_kind(tcx: TyCtxt<'_>, def: DefId) -> Option<AutoTraitKind> {
    use vsc_hir::LangItem as L;
    match tcx.lang_items().from_def_id(def)? {
        L::Send => Some(AutoTraitKind::Send),
        L::Sync => Some(AutoTraitKind::Sync),
        L::Unpin => Some(AutoTraitKind::Unpin),
        _ => None,
    }
}

/// Which operator trait `def` is, if it's one.
pub fn op_trait(tcx: TyCtxt<'_>, def: DefId) -> Option<OpTrait> {
    use vsc_hir::LangItem as L;
    let item = tcx.lang_items().from_def_id(def)?;
    Some(match item {
        L::Add | L::Sub | L::Mul | L::Div | L::Rem | L::AddAssign | L::SubAssign | L::MulAssign | L::DivAssign | L::RemAssign => OpTrait::Arith,
        L::BitAnd | L::BitOr | L::BitXor | L::BitAndAssign | L::BitOrAssign | L::BitXorAssign => OpTrait::Bit,
        L::Shl | L::Shr | L::ShlAssign | L::ShrAssign => OpTrait::Shift,
        L::Neg => OpTrait::Neg,
        L::Not => OpTrait::Not,
        L::PartialEq | L::PartialOrd => OpTrait::Cmp,
        _ => return None,
    })
}

#[derive(Clone, Copy, Debug)]
pub enum ObligationKind<'tcx> {
    Trait(TraitRef<'tcx>),
    /// The projection normalizes to the type.
    Projection(AliasTy<'tcx>, Ty<'tcx>),
}

#[derive(Clone, Copy, Debug)]
pub struct Obligation<'tcx> {
    pub kind: ObligationKind<'tcx>,
    pub span: Span,
}

#[derive(Clone, Copy, Debug)]
pub enum Candidate<'tcx> {
    Impl(DefId, GenericArgsRef<'tcx>),
    /// A where clause in scope.
    Param(TraitRef<'tcx>),
    /// Implemented by the compiler: the function traits for function
    /// items, pointers, `func` values and literals.
    Builtin,
}

#[derive(Debug)]
pub enum Selection<'tcx> {
    /// One candidate applies; its unification is done, and its where
    /// clauses are new obligations.
    Selected(Candidate<'tcx>, Vec<Obligation<'tcx>>),
    /// The types aren't known well enough to choose.
    Ambiguous,
    NoSolution,
}

/// A goal that failed.
#[derive(Clone, Copy, Debug)]
pub enum FulfillmentError<'tcx> {
    Unsatisfied(Obligation<'tcx>),
    /// The projection normalized to a type that doesn't match.
    ProjectionMismatch { obligation: Obligation<'tcx>, normalized: Ty<'tcx> },
    Ambiguous(Obligation<'tcx>),
}

const DEPTH_LIMIT: u32 = 16;

pub struct SelectionCtxt<'a, 'tcx> {
    pub infcx: &'a InferCtxt<'tcx>,
    pub param_env: &'a ParamEnv<'tcx>,
    /// Set while checking whether implementations overlap, where an answer
    /// has to stay true whatever other modules add.
    pub intercrate: Option<coherence::Intercrate<'tcx>>,
}

impl<'a, 'tcx> SelectionCtxt<'a, 'tcx> {
    pub fn new(infcx: &'a InferCtxt<'tcx>, param_env: &'a ParamEnv<'tcx>) -> Self {
        SelectionCtxt { infcx, param_env, intercrate: None }
    }

    fn tcx(&self) -> TyCtxt<'tcx> {
        self.infcx.tcx
    }

    /// The positive impls of a trait in this crate that might apply to
    /// `self_ty`, from the crate's impl index.
    pub fn trait_impls(&self, trait_def: DefId, self_ty: Ty<'tcx>) -> Vec<DefId> {
        let tcx = self.tcx();
        match tcx.impl_index() {
            Some(index) => index.trait_impls(trait_def).for_self_ty(self.infcx.shallow_resolve(self_ty)),
            None => self.scan_trait_impls(trait_def, false),
        }
    }

    /// The negative impls (`implement !Trait for T`) of a trait in this
    /// crate that might apply to `self_ty`.
    fn negative_trait_impls(&self, trait_def: DefId, self_ty: Ty<'tcx>) -> Vec<DefId> {
        let tcx = self.tcx();
        match tcx.impl_index() {
            Some(index) => index.negative_trait_impls(trait_def).for_self_ty(self.infcx.shallow_resolve(self_ty)),
            None => self.scan_trait_impls(trait_def, true),
        }
    }

    /// Walks every definition for a trait's impls: only while the impl
    /// index is itself being built.
    fn scan_trait_impls(&self, trait_def: DefId, negative: bool) -> Vec<DefId> {
        let tcx = self.tcx();
        tcx.defs
            .iter_enumerated()
            .filter(|(_, d)| d.kind == DefKind::Impl { of_trait: true })
            .map(|(id, _)| id.to_def_id())
            .filter(|&i| tcx.is_negative_impl(i) == negative && tcx.impl_trait_ref(i).is_some_and(|t| t.def_id == trait_def))
            .collect()
    }

    /// An impl's trait reference with new variables for its parameters.
    fn fresh_impl(&self, imp: DefId) -> (GenericArgsRef<'tcx>, TraitRef<'tcx>) {
        let tcx = self.tcx();
        let args = self.infcx.fresh_args_for_item(imp);
        let tr = tcx.impl_trait_ref(imp).unwrap();
        let tr = match tcx.instantiate_clause(Clause::Trait(tr), args) {
            Clause::Trait(t) => t,
            _ => unreachable!(),
        };
        let tr = match tcx.erase_regions_clause(Clause::Trait(tr)) {
            Clause::Trait(t) => t,
            _ => unreachable!(),
        };
        (args, tr)
    }

    /// The where clauses of an impl, for its arguments.
    fn impl_obligations(&self, imp: DefId, args: GenericArgsRef<'tcx>, span: Span) -> Vec<Obligation<'tcx>> {
        let tcx = self.tcx();
        tcx.predicates_of(imp)
            .predicates
            .iter()
            .filter_map(|(c, _)| match tcx.erase_regions_clause(tcx.instantiate_clause(*c, args)) {
                Clause::Trait(t) => Some(Obligation { kind: ObligationKind::Trait(t), span }),
                Clause::Projection(a, t) => Some(Obligation { kind: ObligationKind::Projection(a, t), span }),
                _ => None,
            })
            .collect()
    }

    pub fn select(&self, tr: TraitRef<'tcx>, span: Span) -> Selection<'tcx> {
        self.select_at_depth(tr, span, 0)
    }

    fn select_at_depth(&self, tr: TraitRef<'tcx>, span: Span, depth: u32) -> Selection<'tcx> {
        if let Some(inter) = &self.intercrate
            && let Some(conflict) = self.unknowable(tr, inter)
        {
            // Worth a note only if it's what keeps the goal from failing.
            if self.infcx.probe(|| matches!(self.select_known(tr, span, depth), Selection::NoSolution)) {
                inter.record(conflict);
            }
            return Selection::Ambiguous;
        }
        self.select_known(tr, span, depth)
    }

    /// Selection among the implementations there are now.
    fn select_known(&self, tr: TraitRef<'tcx>, span: Span, depth: u32) -> Selection<'tcx> {
        let infcx = self.infcx;
        let self_ty = infcx.shallow_resolve(tr.self_ty());
        if matches!(self_ty.kind(), TyKind::Infer(InferTy::TyVar(_))) {
            return Selection::Ambiguous;
        }
        if self_ty == self.tcx().types.error || depth > DEPTH_LIMIT {
            return Selection::Ambiguous;
        }
        // Normalize projections in `tr.args` (both `Self` and trait type args
        // such as `FromIterator<<I as Iterator>.Item>` or `FnMut<(<I as Iterator>.Item,)>`).
        if let Some((norm_tr, mut nested)) = self.try_normalize_trait_ref_at_depth(tr, span, depth + 1) {
            return match self.select_at_depth(norm_tr, span, depth + 1) {
                Selection::Selected(c, more) => {
                    nested.extend(more);
                    Selection::Selected(c, nested)
                }
                other => other,
            };
        }
        if self.has_ambiguous_alias_in_args(tr.args, span, depth + 1) {
            return Selection::Ambiguous;
        }

        // Where clauses first, as in rustc.
        let params: Vec<TraitRef<'tcx>> = self
            .param_env
            .clauses
            .iter()
            .filter_map(|c| match c {
                Clause::Trait(c) if c.def_id == tr.def_id => Some(*c),
                _ => None,
            })
            .filter(|c| infcx.probe(|| infcx.unify_args(c.args, tr.args).is_ok()))
            .collect();
        if let Some(&first) = params.first() {
            let all_same = params.iter().all(|c| infcx.resolve_args(c.args) == infcx.resolve_args(first.args));
            if params.len() > 1 && !all_same {
                return Selection::Ambiguous;
            }
            infcx.unify_args(first.args, tr.args).ok();
            return Selection::Selected(Candidate::Param(first), Vec::new());
        }

        // Item bounds of an opaque `impl Trait` / `async func` return type.
        if let TyKind::Opaque(opaque_def, oargs) = *self_ty.kind() {
            let bounds = self.tcx().item_bounds(opaque_def);
            let mut clauses: Vec<Clause<'tcx>> = bounds
                .predicates
                .iter()
                .map(|(c, _)| self.tcx().erase_regions_clause(self.tcx().instantiate_clause(*c, oargs)))
                .collect();
            elaborate(self.tcx(), &mut clauses);
            for c in clauses {
                if let Clause::Trait(bound) = c {
                    if bound.def_id == tr.def_id && infcx.probe(|| infcx.unify_args(bound.args, tr.args).is_ok()) {
                        infcx.unify_args(bound.args, tr.args).ok();
                        return Selection::Selected(Candidate::Param(bound), Vec::new());
                    }
                }
            }
        }

        // Built-in trait object impl: `dyn Trait` implements its principal trait,
        // supertraits, and any listed auto traits.
        if let TyKind::Dynamic(preds, _) = *self_ty.kind() {
            let tcx = self.tcx();
            let mut clauses = Vec::new();
            for pred in preds {
                match *pred {
                    ExistentialPredicate::Trait { def_id, args } => {
                        let mut full = Vec::with_capacity(1 + args.len());
                        full.push(GenericArg::Type(self_ty));
                        full.extend_from_slice(args);
                        clauses.push(Clause::Trait(TraitRef { def_id, args: tcx.mk_args(&full) }));
                    }
                    ExistentialPredicate::Projection { def_id, args, term } => {
                        let mut full = Vec::with_capacity(1 + args.len());
                        full.push(GenericArg::Type(self_ty));
                        full.extend_from_slice(args);
                        clauses.push(Clause::Projection(AliasTy { def_id, args: tcx.mk_args(&full) }, term));
                    }
                }
            }
            elaborate(tcx, &mut clauses);
            for c in clauses {
                if let Clause::Trait(bound) = c {
                    if bound.def_id == tr.def_id && infcx.probe(|| infcx.unify_args(bound.args, tr.args).is_ok()) {
                        infcx.unify_args(bound.args, tr.args).ok();
                        return Selection::Selected(Candidate::Builtin, Vec::new());
                    }
                }
            }
        }

        // Built-in `Future` impl for compiler-synthesized coroutines (`async func` / `async { ... }`).
        if let TyKind::Coroutine(..) = *self_ty.kind() {
            if self.tcx().is_lang_item(tr.def_id, vsc_hir::LangItem::Future) {
                return Selection::Selected(Candidate::Builtin, Vec::new());
            }
        }

        if let Some(kind) = fn_trait_kind(self.tcx(), tr.def_id) {
            if let Some((sig, self_kind)) = self.callable_sig(self_ty) {
                if !self_kind.extends(kind) || tr.args.len() < 2 {
                    return Selection::NoSolution;
                }
                let tuple = self.tcx().mk_tup(sig.inputs());
                if infcx.commit_if_ok(|| infcx.unify(tr.args[1].expect_ty(), tuple)).is_err() {
                    return Selection::NoSolution;
                }
                return Selection::Selected(Candidate::Builtin, Vec::new());
            }
        }

        // Built-in `gpu.Kernel`: a `kernel func`, named as a value.
        if self.tcx().is_lang_item(tr.def_id, vsc_hir::LangItem::GpuKernel) {
            return match *self.infcx.shallow_resolve(self_ty).kind() {
                TyKind::FnDef(def, _) if is_kernel_fn(self.tcx(), def) => Selection::Selected(Candidate::Builtin, Vec::new()),
                TyKind::Infer(InferTy::TyVar(_)) => Selection::Ambiguous,
                _ => Selection::NoSolution,
            };
        }

        // Built-in `gpu.Plain`: any bit pattern valid (integers, floats,
        // tuples, arrays, and `Copy` structs of `Plain` fields).
        if self.tcx().is_lang_item(tr.def_id, vsc_hir::LangItem::GpuPlain) {
            if let Some(sel) = self.builtin_gpu_plain(tr, self_ty, span) {
                return sel;
            }
        }

        // Built-in `Sized`: every type but `string`, slices and `dyn Trait`.
        // A type parameter is sized unless the where clauses say otherwise
        // (vsc has no `?Sized` on parameters of functions yet).
        if self.tcx().is_lang_item(tr.def_id, vsc_hir::LangItem::Sized) {
            return match self_ty.kind() {
                TyKind::Str | TyKind::Slice(_) | TyKind::Dynamic(..) => Selection::NoSolution,
                _ => Selection::Selected(Candidate::Builtin, Vec::new()),
            };
        }

        if let Some(op) = op_trait(self.tcx(), tr.def_id) {
            if let Some(sel) = self.builtin_op(op, tr, self_ty) {
                return sel;
            }
        }
        if self.tcx().is_lang_item(tr.def_id, vsc_hir::LangItem::Copy) {
            if let Some(sel) = self.builtin_copy(tr, self_ty, span) {
                return sel;
            }
        }
        if let Some(auto_kind) = auto_trait_kind(self.tcx(), tr.def_id) {
            // Check explicit negative impls first (`implement !Unpin for PhantomPinned`).
            for imp in self.negative_trait_impls(tr.def_id, self_ty) {
                let goal = infcx.resolve_args(tr.args);
                let mut covers = true;
                let matches_neg = infcx.probe(|| {
                    let (args, impl_tr) = self.fresh_impl(imp);
                    if infcx.unify_args(impl_tr.args, tr.args).is_err() {
                        return false;
                    }
                    covers = infcx.resolve_args(goal) == goal && self.tcx().predicates_of(imp).predicates.is_empty();
                    self.impl_obligations(imp, args, span).iter().all(|o| match o.kind {
                        ObligationKind::Trait(t) => !matches!(self.select_at_depth(t, span, depth + 1), Selection::NoSolution),
                        ObligationKind::Projection(..) => true,
                    })
                });
                if matches_neg {
                    // `!Sync for Wrap<int32>` says nothing about every `Wrap<_>`.
                    if self.intercrate.is_some() && !covers {
                        return Selection::Ambiguous;
                    }
                    return Selection::NoSolution;
                }
            }
            // Check explicit positive impls before structural fallback.
            let mut pos_applicable = Vec::new();
            let mut header_matches = Vec::new();
            for imp in self.trait_impls(tr.def_id, self_ty) {
                let may_apply = infcx.probe(|| {
                    let (args, impl_tr) = self.fresh_impl(imp);
                    if infcx.unify_args(impl_tr.args, tr.args).is_err() {
                        return false;
                    }
                    header_matches.push(imp);
                    self.impl_obligations(imp, args, span).iter().all(|o| match o.kind {
                        ObligationKind::Trait(t) => !matches!(self.select_at_depth(t, span, depth + 1), Selection::NoSolution),
                        ObligationKind::Projection(..) => true,
                    })
                });
                if may_apply {
                    pos_applicable.push(imp);
                }
            }
            // An explicit impl replaces the fields' auto traits, as in Rust:
            // `Arc<dyn Shape>` isn't `Send` because `dyn Shape` isn't, which
            // is what its impl's bound says (not that its pointer isn't).
            if pos_applicable.is_empty() && let [imp] = header_matches[..] {
                pos_applicable.push(imp);
            }
            if let [imp] = pos_applicable[..] {
                let (args, impl_tr) = self.fresh_impl(imp);
                infcx.unify_args(impl_tr.args, tr.args).ok();
                let nested = self.impl_obligations(imp, args, span);
                return Selection::Selected(Candidate::Impl(imp, args), nested);
            }
            if let Some(sel) = self.builtin_auto_trait(auto_kind, tr, self_ty, span) {
                return sel;
            }
            return Selection::NoSolution;
        }

        let mut applicable = Vec::new();
        for imp in self.trait_impls(tr.def_id, self_ty) {
            let may_apply = infcx.probe(|| {
                let (args, impl_tr) = self.fresh_impl(imp);
                if infcx.unify_args(impl_tr.args, tr.args).is_err() {
                    return false;
                }
                self.impl_obligations(imp, args, span).iter().all(|o| match o.kind {
                    ObligationKind::Trait(t) => !matches!(self.select_at_depth(t, span, depth + 1), Selection::NoSolution),
                    ObligationKind::Projection(..) => true,
                })
            });
            if may_apply {
                applicable.push(imp);
            }
        }
        match applicable[..] {
            [imp] => {
                let (args, impl_tr) = self.fresh_impl(imp);
                infcx.unify_args(impl_tr.args, tr.args).ok();
                let nested = self.impl_obligations(imp, args, span);
                Selection::Selected(Candidate::Impl(imp, args), nested)
            }
            [] => Selection::NoSolution,
            _ => Selection::Ambiguous,
        }
    }

    /// The operator traits the compiler provides for the primitive types
    /// (rustc's library implements them in `core`).
    fn builtin_op(&self, op: OpTrait, tr: TraitRef<'tcx>, self_ty: Ty<'tcx>) -> Option<Selection<'tcx>> {
        let infcx = self.infcx;
        let is_int = |t: Ty<'tcx>| matches!(t.kind(), TyKind::Int(_) | TyKind::Uint(_) | TyKind::Infer(InferTy::IntVar(_)));
        let is_float = |t: Ty<'tcx>| matches!(t.kind(), TyKind::Float(_) | TyKind::Infer(InferTy::FloatVar(_)));
        let applies = match op {
            OpTrait::Arith => is_int(self_ty) || is_float(self_ty),
            OpTrait::Bit => is_int(self_ty) || matches!(self_ty.kind(), TyKind::Bool),
            OpTrait::Shift => is_int(self_ty),
            OpTrait::Neg => matches!(self_ty.kind(), TyKind::Int(_) | TyKind::Infer(InferTy::IntVar(_))) || is_float(self_ty),
            OpTrait::Not => is_int(self_ty) || matches!(self_ty.kind(), TyKind::Bool),
            OpTrait::Cmp => is_int(self_ty) || is_float(self_ty) || matches!(self_ty.kind(), TyKind::Bool | TyKind::Char),
        };
        if !applies {
            return None;
        }
        // The right-hand side, if the trait has one.
        if let Some(rhs) = tr.args.get(1).map(|a| a.expect_ty()) {
            if op == OpTrait::Shift {
                let rhs = infcx.shallow_resolve(rhs);
                if matches!(rhs.kind(), TyKind::Infer(InferTy::TyVar(_))) {
                    return Some(Selection::Ambiguous);
                }
                if !is_int(rhs) {
                    // Not the built-in shift; a library's impl may still
                    // apply (`implement Shl<Amount> for uint32`).
                    return None;
                }
            } else if infcx.commit_if_ok(|| infcx.unify(rhs, self_ty)).is_err() {
                // Not the built-in operator: a library's impl may still
                // apply (`implement Mul<&Tensor<float32>> for float32`).
                return None;
            }
        }
        Some(Selection::Selected(Candidate::Builtin, Vec::new()))
    }

    /// `Copy` for the types Rust makes it built in for: scalars, shared
    /// references, raw pointers, function items and pointers, `never`, and
    /// tuples and arrays of `Copy` values (as nested goals). `None` leaves
    /// it to the impls (structs and enums opt in).
    fn builtin_copy(&self, tr: TraitRef<'tcx>, self_ty: Ty<'tcx>, span: Span) -> Option<Selection<'tcx>> {
        let tcx = self.tcx();
        let goal = |t: Ty<'tcx>| Obligation { kind: ObligationKind::Trait(TraitRef { def_id: tr.def_id, args: tcx.mk_args(&[GenericArg::Type(t)]) }), span };
        let nested = match *self_ty.kind() {
            TyKind::Bool
            | TyKind::Char
            | TyKind::Int(_)
            | TyKind::Uint(_)
            | TyKind::Float(_)
            | TyKind::Never
            | TyKind::RawPtr(..)
            | TyKind::FnDef(..)
            | TyKind::FnPtr(_)
            | TyKind::Infer(InferTy::IntVar(_) | InferTy::FloatVar(_)) => Vec::new(),
            TyKind::Ref(_, _, Mutability::Not) => Vec::new(),
            TyKind::Ref(_, _, Mutability::Mut) => return Some(Selection::NoSolution),
            TyKind::Tuple(tys) => tys.iter().map(|&t| goal(t)).collect(),
            TyKind::Array(elem, _) => vec![goal(elem)],
            _ => return None,
        };
        Some(Selection::Selected(Candidate::Builtin, nested))
    }

    /// Structural built-in selection for `gpu.Plain` (`proposed_vertex_gpu.md` §4.3).
    fn builtin_gpu_plain(&self, tr: TraitRef<'tcx>, self_ty: Ty<'tcx>, span: Span) -> Option<Selection<'tcx>> {
        let tcx = self.tcx();
        let resolved = self.infcx.shallow_resolve(self_ty);
        let goal_for = |trait_def: DefId, t: Ty<'tcx>| Obligation {
            kind: ObligationKind::Trait(TraitRef { def_id: trait_def, args: tcx.mk_args(&[GenericArg::Type(t)]) }),
            span,
        };
        let goal = |t: Ty<'tcx>| goal_for(tr.def_id, t);
        let nested = match *resolved.kind() {
            TyKind::Int(_)
            | TyKind::Uint(_)
            | TyKind::Float(_)
            | TyKind::Infer(InferTy::IntVar(_) | InferTy::FloatVar(_)) => Vec::new(),
            TyKind::Infer(InferTy::TyVar(_)) => return Some(Selection::Ambiguous),
            TyKind::Param(_) | TyKind::Alias(..) => return None,
            TyKind::Tuple(tys) => tys.iter().map(|&t| goal(t)).collect(),
            TyKind::Array(elem, _) => vec![goal(elem)],
            TyKind::Adt(adt, args) => {
                if !adt.is_struct()
                    || tcx.is_lang_item(adt.did(), vsc_hir::LangItem::Class)
                    || tcx.is_lang_item(adt.did(), vsc_hir::LangItem::UnsafeCell)
                    || is_nonzero_struct(tcx, adt.did())
                {
                    return Some(Selection::NoSolution);
                }
                let mut goals = Vec::new();
                if let Some(copy_def) = tcx.lang_items().get(vsc_hir::LangItem::Copy) {
                    goals.push(goal_for(copy_def, resolved));
                }
                for f in &adt.non_enum_variant().fields {
                    let fty = tcx.erase_regions(tcx.instantiate(tcx.type_of(f.did), args));
                    if fty != resolved {
                        goals.push(goal(fty));
                    }
                }
                goals
            }
            _ => return Some(Selection::NoSolution),
        };
        Some(Selection::Selected(Candidate::Builtin, nested))
    }

    /// Structural auto-trait selection (`Send`, `Sync`, `Unpin`).
    fn builtin_auto_trait(
        &self,
        kind: AutoTraitKind,
        tr: TraitRef<'tcx>,
        self_ty: Ty<'tcx>,
        span: Span,
    ) -> Option<Selection<'tcx>> {
        let tcx = self.tcx();
        let goal_for = |trait_def: DefId, t: Ty<'tcx>| Obligation {
            kind: ObligationKind::Trait(TraitRef { def_id: trait_def, args: tcx.mk_args(&[GenericArg::Type(t)]) }),
            span,
        };
        let goal = |t: Ty<'tcx>| goal_for(tr.def_id, t);
        let nested = match *self_ty.kind() {
            TyKind::Bool
            | TyKind::Char
            | TyKind::Int(_)
            | TyKind::Uint(_)
            | TyKind::Float(_)
            | TyKind::Str
            | TyKind::Never
            | TyKind::FnDef(..)
            | TyKind::FnPtr(_)
            | TyKind::Infer(InferTy::IntVar(_) | InferTy::FloatVar(_)) => Vec::new(),
            TyKind::RawPtr(..) => match kind {
                AutoTraitKind::Unpin => Vec::new(),
                AutoTraitKind::Send | AutoTraitKind::Sync => return Some(Selection::NoSolution),
            },
            TyKind::Ref(_, inner, mutbl) => match kind {
                AutoTraitKind::Unpin => Vec::new(),
                AutoTraitKind::Send => match mutbl {
                    Mutability::Not => {
                        let Some(sync_def) = tcx.lang_items().get(vsc_hir::LangItem::Sync) else {
                            return Some(Selection::NoSolution);
                        };
                        vec![goal_for(sync_def, inner)]
                    }
                    Mutability::Mut => vec![goal(inner)],
                },
                AutoTraitKind::Sync => vec![goal(inner)],
            },
            TyKind::Tuple(tys) => tys.iter().map(|&t| goal(t)).collect(),
            TyKind::Array(elem, _) | TyKind::Slice(elem) => vec![goal(elem)],
            TyKind::Adt(adt, args) => {
                // `Class<T>` follows proposed_classes.md rules:
                // - always `Unpin`;
                // - `Send` + `Sync` iff it has no `var` fields and every field is `Send` + `Sync`
                //   (giving it an atomic `Arc` refcount); otherwise plain `Rc` (`!Send`, `!Sync`).
                if tcx.is_lang_item(adt.did(), vsc_hir::LangItem::Class) && args.len() == 1 {
                    if kind == AutoTraitKind::Unpin {
                        return Some(Selection::Selected(Candidate::Builtin, Vec::new()));
                    }
                    let inner = self.infcx.shallow_resolve(args[0].expect_ty());
                    let TyKind::Adt(inner_adt, inner_args) = *inner.kind() else {
                        return Some(Selection::NoSolution);
                    };
                    let (Some(send_def), Some(sync_def)) = (
                        tcx.lang_items().get(vsc_hir::LangItem::Send),
                        tcx.lang_items().get(vsc_hir::LangItem::Sync),
                    ) else {
                        return Some(Selection::NoSolution);
                    };
                    let mut goals = Vec::new();
                    for f in &inner_adt.non_enum_variant().fields {
                        if f.is_var {
                            return Some(Selection::NoSolution);
                        }
                        let fty = tcx.erase_regions(tcx.instantiate(tcx.type_of(f.did), inner_args));
                        goals.push(goal_for(send_def, fty));
                        goals.push(goal_for(sync_def, fty));
                    }
                    return Some(Selection::Selected(Candidate::Builtin, goals));
                }
                // `UnsafeCell<T>` is `!Sync`, `Send` iff `T: Send`, `Unpin` iff `T: Unpin`.
                if tcx.is_lang_item(adt.did(), vsc_hir::LangItem::UnsafeCell) {
                    if kind == AutoTraitKind::Sync {
                        return Some(Selection::NoSolution);
                    }
                    return Some(Selection::Selected(
                        Candidate::Builtin,
                        args.iter().filter_map(|a| match a { GenericArg::Type(t) => Some(goal(*t)), _ => None }).collect(),
                    ));
                }
                // `PhantomData<T>` carries `T`'s auto traits.
                if tcx.is_lang_item(adt.did(), vsc_hir::LangItem::PhantomData) {
                    return Some(Selection::Selected(
                        Candidate::Builtin,
                        args.iter().filter_map(|a| match a { GenericArg::Type(t) => Some(goal(*t)), _ => None }).collect(),
                    ));
                }
                let mut field_goals = Vec::new();
                for v in adt.variants() {
                    for f in &v.fields {
                        let fty = tcx.erase_regions(tcx.instantiate(tcx.type_of(f.did), args));
                        if fty != self_ty {
                            field_goals.push(goal(fty));
                        }
                    }
                }
                field_goals
            }
            // A function literal is `Send` or `Sync` if what it captures is.
            TyKind::Closure(def_id, _) => match kind {
                AutoTraitKind::Unpin => Vec::new(),
                AutoTraitKind::Send | AutoTraitKind::Sync => {
                    if let Some(upvars) = self.infcx.coroutine_upvars.borrow().get(&def_id).cloned() {
                        upvars.into_iter().map(|t| goal(t)).collect()
                    } else {
                        tcx.closure_upvars(def_id).iter().map(|&t| goal(t)).collect()
                    }
                }
            },
            TyKind::Coroutine(def_id, _) => match kind {
                // Coroutines are `!Unpin` by default (may contain self-borrows across `.await`).
                AutoTraitKind::Unpin => return Some(Selection::NoSolution),
                AutoTraitKind::Send | AutoTraitKind::Sync => {
                    if let Some(upvars) = self.infcx.coroutine_upvars.borrow().get(&def_id).cloned() {
                        upvars.into_iter().map(|t| goal(t)).collect()
                    } else {
                        tcx.closure_upvars(def_id).iter().map(|&t| goal(t)).collect()
                    }
                }
            },
            TyKind::Opaque(opaque_def, oargs) => {
                // An `async func` called through `dyn`: its future is boxed
                // as `dyn Future`, `+ Send` (and so `Send`) if the object is.
                if let Some(GenericArg::Type(recv)) = oargs.first()
                    && let TyKind::Dynamic(preds, _) = *self.infcx.shallow_resolve(*recv).kind()
                    && tcx.async_trait_future(opaque_def).is_some()
                {
                    return Some(match kind {
                        AutoTraitKind::Unpin => Selection::Selected(Candidate::Builtin, Vec::new()),
                        _ if preds.iter().any(|p| matches!(p, ExistentialPredicate::Trait { def_id, .. } if *def_id == tr.def_id)) => {
                            Selection::Selected(Candidate::Builtin, Vec::new())
                        }
                        _ => Selection::NoSolution,
                    });
                }
                // Auto-trait leakage for `impl Trait` / `async func`: check the concrete hidden type.
                if let Some(hidden) = tcx.opaque_hidden_ty(opaque_def) {
                    let concrete = tcx.erase_regions(tcx.instantiate(hidden, oargs));
                    if concrete != self_ty {
                        return Some(Selection::Selected(Candidate::Builtin, vec![goal(concrete)]));
                    }
                }
                return Some(Selection::NoSolution);
            }
            TyKind::Dynamic(preds, _) => {
                if preds.iter().any(|p| matches!(p, ExistentialPredicate::Trait { def_id, .. } if *def_id == tr.def_id)) {
                    return Some(Selection::Selected(Candidate::Builtin, Vec::new()));
                }
                return Some(Selection::NoSolution);
            }
            TyKind::Param(_) | TyKind::Alias(_) | TyKind::Foreign(_) => {
                return Some(Selection::NoSolution);
            }
            TyKind::Infer(_) | TyKind::Error => return Some(Selection::Ambiguous),
        };
        Some(Selection::Selected(Candidate::Builtin, nested))
    }

    /// The signature of a value the function traits are built in for, and
    /// the most specific of them it implements.
    pub fn callable_sig(&self, ty: Ty<'tcx>) -> Option<(FnSig<'tcx>, ClosureKind)> {
        let tcx = self.tcx();
        match *self.infcx.shallow_resolve(ty).kind() {
            TyKind::Closure(def, args) => {
                let Some(last) = args.last() else { return None };
                let TyKind::FnPtr(sig) = *last.expect_ty().kind() else { return None };
                let known = self.infcx.closure_kinds.borrow().get(&def).copied();
                let kind = known.unwrap_or_else(|| tcx.closure_kind(def));
                Some((sig.value, kind))
            }
            TyKind::FnDef(def, args) => {
                let sig = tcx.fn_sig(def).skip_binder();
                if sig.safety == Safety::Unsafe {
                    return None;
                }
                let io: Vec<Ty<'tcx>> = sig.inputs_and_output.iter().map(|t| tcx.erase_regions(tcx.instantiate(*t, args))).collect();
                Some((FnSig { inputs_and_output: tcx.mk_type_list(&io), ..sig }, ClosureKind::Fn))
            }
            TyKind::FnPtr(sig) if sig.value.safety == Safety::Safe => Some((sig.value, ClosureKind::Fn)),
            TyKind::Adt(d, a) if tcx.is_lang_item(d.did(), vsc_hir::LangItem::Func) && a.len() == 1 => {
                match *self.infcx.shallow_resolve(a[0].expect_ty()).kind() {
                    TyKind::FnPtr(sig) => Some((sig.value, ClosureKind::Fn)),
                    _ => None,
                }
            }
            _ => None,
        }
    }

    /// Normalizes a projection. `None` if it can't be decided yet.
    pub fn normalize_projection(&self, alias: AliasTy<'tcx>, span: Span) -> Option<(Ty<'tcx>, Vec<Obligation<'tcx>>)> {
        self.normalize_projection_at_depth(alias, span, 0)
    }

    fn normalize_projection_at_depth(
        &self,
        alias: AliasTy<'tcx>,
        span: Span,
        depth: u32,
    ) -> Option<(Ty<'tcx>, Vec<Obligation<'tcx>>)> {
        if depth > DEPTH_LIMIT {
            return None;
        }
        let tcx = self.tcx();
        let infcx = self.infcx;
        // A projection on a projection (`<<P as Deref>.Target as Future>.Output`):
        // normalize the inner one first, so selection sees a real type.
        let mut alias = alias;
        if let TyKind::Alias(inner) = *infcx.shallow_resolve(alias.self_ty()).kind()
            && inner != alias
            && let Some((self_ty, _)) = self.normalize_projection_at_depth(inner, span, depth + 1)
            && !matches!(self_ty.kind(), TyKind::Alias(a) if *a == inner)
            && self_ty != tcx.types.error
        {
            let mut args = alias.args.to_vec();
            args[0] = GenericArg::Type(self_ty);
            alias = AliasTy { def_id: alias.def_id, args: tcx.mk_args(&args) };
        }
        let trait_def = tcx.parent(alias.def_id);
        let n = tcx.generics_of(trait_def).count();
        let tr = TraitRef { def_id: trait_def, args: tcx.mk_args(&alias.args[..n.min(alias.args.len())]) };
        match self.select_at_depth(tr, span, depth + 1) {
            Selection::Selected(Candidate::Impl(imp, args), nested) => {
                let name = tcx.item_name(alias.def_id);
                let item = tcx.associated_items(imp).iter().find(|i| i.kind == AssocKind::Type && i.name == name).copied();
                let ty = match item {
                    Some(item) => tcx.erase_regions(tcx.instantiate(tcx.type_of(item.def_id), args)),
                    None => tcx.types.error,
                };
                // The impl's type may itself be a projection: `&F`'s
                // `Output` is `F`'s.
                if let TyKind::Alias(inner) = *self.infcx.resolve_vars_if_possible(ty).kind() {
                    if inner != alias {
                        if let Some((ty, more)) = self.normalize_projection_at_depth(inner, span, depth + 1) {
                            let mut nested = nested;
                            nested.extend(more);
                            return Some((ty, nested));
                        }
                    }
                }
                Some((ty, nested))
            }
            Selection::Selected(Candidate::Param(_), _) => {
                // Check opaque item bounds first (`<impl Future<Output = T> as Future>.Output`).
                let self_ty = infcx.shallow_resolve(alias.self_ty());
                if let TyKind::Opaque(opaque_def, oargs) = *self_ty.kind() {
                    let bounds = tcx.item_bounds(opaque_def);
                    for (c, _) in bounds.predicates {
                        if let Clause::Projection(a, term) = tcx.erase_regions_clause(tcx.instantiate_clause(*c, oargs)) {
                            if a.def_id == alias.def_id && infcx.probe(|| infcx.unify_args(a.args, alias.args).is_ok()) {
                                infcx.unify_args(a.args, alias.args).ok();
                                return Some((term, Vec::new()));
                            }
                        }
                    }
                }
                // A where clause `<T as Trait>.Assoc == U` decides it;
                // otherwise the projection is rigid.
                for c in &self.param_env.clauses {
                    if let Clause::Projection(a, term) = c {
                        if a.def_id == alias.def_id && infcx.probe(|| infcx.unify_args(a.args, alias.args).is_ok()) {
                            infcx.unify_args(a.args, alias.args).ok();
                            return Some((*term, Vec::new()));
                        }
                    }
                }
                let resolved = AliasTy { def_id: alias.def_id, args: infcx.resolve_args(alias.args) };
                Some((tcx.mk_ty(TyKind::Alias(resolved)), Vec::new()))
            }
            Selection::Selected(Candidate::Builtin, nested) => {
                // `<dyn Trait<Assoc = T> as Trait>.Assoc` normalizes from the object's existential predicates.
                let self_ty = infcx.shallow_resolve(tr.self_ty());
                if let TyKind::Dynamic(preds, _) = *self_ty.kind() {
                    let mut clauses = Vec::new();
                    for pred in preds {
                        match *pred {
                            ExistentialPredicate::Trait { def_id, args } => {
                                let mut full = Vec::with_capacity(1 + args.len());
                                full.push(GenericArg::Type(self_ty));
                                full.extend_from_slice(args);
                                clauses.push(Clause::Trait(TraitRef { def_id, args: tcx.mk_args(&full) }));
                            }
                            ExistentialPredicate::Projection { def_id, args, term } => {
                                let mut full = Vec::with_capacity(1 + args.len());
                                full.push(GenericArg::Type(self_ty));
                                full.extend_from_slice(args);
                                clauses.push(Clause::Projection(AliasTy { def_id, args: tcx.mk_args(&full) }, term));
                            }
                        }
                    }
                    elaborate(tcx, &mut clauses);
                    for c in clauses {
                        if let Clause::Projection(a, term) = c {
                            if a.def_id == alias.def_id && infcx.probe(|| infcx.unify_args(a.args, alias.args).is_ok()) {
                                infcx.unify_args(a.args, alias.args).ok();
                                return Some((term, nested));
                            }
                        }
                    }
                    let resolved = AliasTy { def_id: alias.def_id, args: infcx.resolve_args(alias.args) };
                    return Some((tcx.mk_ty(TyKind::Alias(resolved)), nested));
                }
                // `<int32 as Add<int32>>.Output` is `int32`; `<F as
                // FnOnce<A>>.Output` is the signature's output;
                // `<Coroutine as Future>.Output` is its return type.
                let output = if tcx.is_lang_item(trait_def, vsc_hir::LangItem::GpuKernel) {
                    // `Args`: the kernel's parameters as a tuple.
                    match self.callable_sig(tr.self_ty()) {
                        Some((sig, _)) => tcx.mk_tup(sig.inputs()),
                        None => tcx.types.error,
                    }
                } else if tcx.is_lang_item(trait_def, vsc_hir::LangItem::Future) {
                    if let TyKind::Coroutine(_, args) = *self_ty.kind() {
                        args.last().map(|a| a.expect_ty()).unwrap_or(tcx.types.error)
                    } else {
                        tcx.types.error
                    }
                } else if op_trait(tcx, trait_def).is_some() {
                    self_ty
                } else {
                    self.callable_sig(tr.self_ty()).map(|(sig, _)| sig.output()).unwrap_or(tcx.types.error)
                };
                Some((output, nested))
            }
            Selection::Ambiguous => None,
            Selection::NoSolution => Some((tcx.types.error, Vec::new())),
        }
    }

    fn try_normalize_trait_ref_at_depth(
        &self,
        tr: TraitRef<'tcx>,
        span: Span,
        depth: u32,
    ) -> Option<(TraitRef<'tcx>, Vec<Obligation<'tcx>>)> {
        struct NormFolder<'a, 'b, 'tcx> {
            selcx: &'a SelectionCtxt<'b, 'tcx>,
            span: Span,
            depth: u32,
            changed: bool,
            nested: Vec<Obligation<'tcx>>,
        }
        impl<'tcx> TypeFolder<'tcx> for NormFolder<'_, '_, 'tcx> {
            fn tcx(&self) -> TyCtxt<'tcx> {
                self.selcx.tcx()
            }
            fn fold_ty(&mut self, t: Ty<'tcx>) -> Ty<'tcx> {
                let t = self.selcx.infcx.shallow_resolve(t);
                let t = fold::super_fold_ty(self, t);
                if let TyKind::Alias(alias) = *t.kind() {
                    if let Some((norm, more)) =
                        self.selcx.normalize_projection_at_depth(alias, self.span, self.depth)
                        && norm != t
                        && !matches!(norm.kind(), TyKind::Alias(a) if a.def_id == alias.def_id && a.args == alias.args)
                    {
                        self.changed = true;
                        self.nested.extend(more);
                        return norm;
                    }
                }
                t
            }
        }
        let mut f = NormFolder { selcx: self, span, depth, changed: false, nested: Vec::new() };
        let new_args: Vec<GenericArg<'tcx>> = tr
            .args
            .iter()
            .map(|&a| match a {
                GenericArg::Type(t) => GenericArg::Type(f.fold_ty(t)),
                other => other,
            })
            .collect();
        if f.changed {
            Some((TraitRef { def_id: tr.def_id, args: self.tcx().mk_args(&new_args) }, f.nested))
        } else {
            None
        }
    }

    fn has_ambiguous_alias_in_args(
        &self,
        args: GenericArgsRef<'tcx>,
        span: Span,
        depth: u32,
    ) -> bool {
        struct AmbCheck<'a, 'b, 'tcx> {
            selcx: &'a SelectionCtxt<'b, 'tcx>,
            span: Span,
            depth: u32,
            found: bool,
        }
        impl<'tcx> TypeFolder<'tcx> for AmbCheck<'_, '_, 'tcx> {
            fn tcx(&self) -> TyCtxt<'tcx> {
                self.selcx.tcx()
            }
            fn fold_ty(&mut self, t: Ty<'tcx>) -> Ty<'tcx> {
                if self.found {
                    return t;
                }
                let t = self.selcx.infcx.shallow_resolve(t);
                if let TyKind::Alias(alias) = *t.kind() {
                    if self.selcx.normalize_projection_at_depth(alias, self.span, self.depth).is_none() {
                        self.found = true;
                        return t;
                    }
                }
                fold::super_fold_ty(self, t)
            }
        }
        let mut c = AmbCheck { selcx: self, span, depth, found: false };
        for &a in args {
            if let GenericArg::Type(t) = a {
                c.fold_ty(t);
                if c.found {
                    return true;
                }
            }
        }
        false
    }
}

/// Goals waiting to be proven.
#[derive(Default)]
pub struct FulfillCtxt<'tcx> {
    pending: RefCell<Vec<Obligation<'tcx>>>,
}

impl<'tcx> FulfillCtxt<'tcx> {
    pub fn register(&self, o: Obligation<'tcx>) {
        self.pending.borrow_mut().push(o);
    }

    pub fn is_empty(&self) -> bool {
        self.pending.borrow().is_empty()
    }

    /// If pending obligations constrain `target` with a `Fn`/`FnMut`/`FnOnce` bound
    /// (and optional `Output` projection), returns its expected input types and return type.
    pub fn expected_fn_sig_for(
        &self,
        tcx: TyCtxt<'tcx>,
        infcx: &InferCtxt<'tcx>,
        target: Ty<'tcx>,
    ) -> Option<(Vec<Ty<'tcx>>, Option<Ty<'tcx>>)> {
        let target = infcx.shallow_resolve(target);
        let pending = self.pending.borrow();
        let mut inputs: Option<Vec<Ty<'tcx>>> = None;
        let mut output: Option<Ty<'tcx>> = None;
        for o in pending.iter() {
            match o.kind {
                ObligationKind::Trait(tr)
                    if fn_trait_kind(tcx, tr.def_id).is_some()
                        && tr.args.len() >= 2
                        && infcx.shallow_resolve(tr.self_ty()) == target =>
                {
                    let args_ty = infcx.shallow_resolve(tr.args[1].expect_ty());
                    if let TyKind::Tuple(tys) = *args_ty.kind() {
                        inputs = Some(tys.to_vec());
                    }
                }
                ObligationKind::Projection(alias, ret)
                    if tcx.opt_parent(alias.def_id).is_some_and(|p| fn_trait_kind(tcx, p).is_some())
                        && infcx.shallow_resolve(alias.self_ty()) == target =>
                {
                    output = Some(infcx.shallow_resolve(ret));
                }
                _ => {}
            }
        }
        inputs.map(|ins| (ins, output))
    }

    /// Proves what can be proven now. Returns the goals that failed.
    pub fn select_where_possible(&self, selcx: &SelectionCtxt<'_, 'tcx>) -> Vec<FulfillmentError<'tcx>> {
        let mut errors = Vec::new();
        loop {
            let pending = std::mem::take(&mut *self.pending.borrow_mut());
            let before = pending.len();
            let mut kept = Vec::new();
            let mut progress = false;
            for o in pending {
                match o.kind {
                    ObligationKind::Trait(tr) => match selcx.select(tr, o.span) {
                        Selection::Selected(_, nested) => {
                            progress = true;
                            kept.extend(nested);
                        }
                        Selection::Ambiguous => kept.push(o),
                        Selection::NoSolution => {
                            progress = true;
                            errors.push(FulfillmentError::Unsatisfied(o));
                        }
                    },
                    ObligationKind::Projection(alias, ty) => match selcx.normalize_projection(alias, o.span) {
                        Some((normalized, nested)) => {
                            progress = true;
                            kept.extend(nested);
                            let normalized = normalize(selcx, self, normalized, o.span);
                            let ty = normalize(selcx, self, ty, o.span);
                            if selcx.infcx.commit_if_ok(|| selcx.infcx.unify(normalized, ty)).is_err() {
                                errors.push(FulfillmentError::ProjectionMismatch { obligation: o, normalized });
                            }
                        }
                        None => kept.push(o),
                    },
                }
            }
            let done = !progress || kept.is_empty();
            let n = kept.len();
            self.pending.borrow_mut().extend(kept);
            if done || (n == before && !progress) {
                break;
            }
        }
        errors
    }

    /// Proves everything, or reports what's left as ambiguous.
    pub fn select_all_or_error(&self, selcx: &SelectionCtxt<'_, 'tcx>) -> Vec<FulfillmentError<'tcx>> {
        let mut errors = self.select_where_possible(selcx);
        errors.extend(self.pending.borrow_mut().drain(..).map(FulfillmentError::Ambiguous));
        errors
    }
}

/// Replaces each projection in `ty` with a new variable, registering the
/// obligation that it normalizes to it (rustc's `normalize` with
/// obligations). Projections that can be decided now are replaced
/// directly.
pub fn normalize<'tcx>(selcx: &SelectionCtxt<'_, 'tcx>, fulfill: &FulfillCtxt<'tcx>, ty: Ty<'tcx>, span: Span) -> Ty<'tcx> {
    struct N<'a, 'b, 'tcx> {
        selcx: &'a SelectionCtxt<'b, 'tcx>,
        fulfill: &'a FulfillCtxt<'tcx>,
        span: Span,
        depth: u32,
    }
    impl<'tcx> TypeFolder<'tcx> for N<'_, '_, 'tcx> {
        fn tcx(&self) -> TyCtxt<'tcx> {
            self.selcx.infcx.tcx
        }
        fn fold_ty(&mut self, t: Ty<'tcx>) -> Ty<'tcx> {
            if self.depth > 16 {
                return t;
            }
            let t = fold::super_fold_ty(self, t);
            match *t.kind() {
                TyKind::Alias(alias) => match self.selcx.normalize_projection(alias, self.span) {
                    Some((ty, nested)) => {
                        for o in nested {
                            self.fulfill.register(o);
                        }
                        if ty != t && !matches!(ty.kind(), TyKind::Alias(a) if a.def_id == alias.def_id && a.args == alias.args) {
                            self.depth += 1;
                            let res = self.fold_ty(ty);
                            self.depth -= 1;
                            res
                        } else {
                            ty
                        }
                    }
                    _ => {
                        let v = self.selcx.infcx.next_ty_var();
                        self.fulfill.register(Obligation { kind: ObligationKind::Projection(alias, v), span: self.span });
                        v
                    }
                },
                _ => t,
            }
        }
    }
    N { selcx, fulfill, span, depth: 0 }.fold_ty(ty)
}

/// Whether `def_id` is one of `core/num`'s `NonZero*` wrapper structs (zero
/// is an invalid bit pattern, so they are not `gpu.Plain`).
fn is_nonzero_struct(tcx: TyCtxt<'_>, def_id: DefId) -> bool {
    def_id.as_local().is_some_and(|l| tcx.is_dependency_def(l))
        && tcx.item_name(def_id).as_str().starts_with("NonZero")
}

/// Returns `true` if a `class` inner type can safely cross threads (`Send + Sync`),
/// meaning its reference count uses atomic (`Arc`) operations; otherwise plain (`Rc`).
pub fn class_is_atomic<'tcx>(tcx: TyCtxt<'tcx>, inner_ty: Ty<'tcx>) -> bool {
    let TyKind::Adt(inner_adt, inner_args) = *inner_ty.kind() else {
        return false;
    };
    if inner_adt.non_enum_variant().fields.iter().any(|f| f.is_var) {
        return false;
    }
    let (Some(send_def), Some(sync_def)) = (
        tcx.lang_items().get(vsc_hir::LangItem::Send),
        tcx.lang_items().get(vsc_hir::LangItem::Sync),
    ) else {
        return false;
    };
    let infcx = InferCtxt::new(tcx);
    let param_env = ParamEnv::default();
    let selcx = SelectionCtxt::new(&infcx, &param_env);
    for f in &inner_adt.non_enum_variant().fields {
        let fty = tcx.erase_regions(tcx.instantiate(tcx.type_of(f.did), inner_args));
        for tr_def in [send_def, sync_def] {
            let tr = TraitRef { def_id: tr_def, args: tcx.mk_args(&[GenericArg::Type(fty)]) };
            if !matches!(selcx.select(tr, vsc_span::DUMMY_SP), Selection::Selected(..)) {
                return false;
            }
        }
    }
    true
}
