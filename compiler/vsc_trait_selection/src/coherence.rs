//! Whether two implementations of a trait can apply to the same type
//! (rustc's `traits/coherence.rs`).
//!
//! Their headers are unified with a new variable for every parameter. If
//! that works, the implementations overlap unless one of their where
//! clauses can't be met for the types found. A clause fails only when no
//! module could make it hold later: `Vec<int32>: Named` is false for good
//! if `Named` is declared here, but `core` may implement `Display` for more
//! types in its next version. This is what keeps an update of a dependency
//! from breaking the modules that use it.
//!
//! That works because each implementation has one module it can be in: the
//! one that declares the trait, or the one that declares the type (the
//! orphan rule, `orphan_check`).

use std::cell::RefCell;

use vsc_data_structures::FxHashSet;
use vsc_hir::LangItem;
use vsc_infer::InferCtxt;
use vsc_middle::ty::*;
use vsc_span::DUMMY_SP;
use vsc_span::def_id::{DefId, LocalDefId};

use crate::{FulfillCtxt, Obligation, ObligationKind, ParamEnv, Selection, SelectionCtxt, normalize};

/// Why a where clause that doesn't hold now might hold later.
#[derive(Clone, Copy, Debug)]
pub enum Conflict<'tcx> {
    /// A module that uses this one may implement it for its own type.
    Downstream(TraitRef<'tcx>),
    /// The module that declares the trait or the type may implement it.
    Upstream(TraitRef<'tcx>),
}

/// The types two implementations share.
#[derive(Clone, Copy, Debug)]
pub struct Overlap<'tcx> {
    /// The trait as both implement it, `_` for what's left open.
    pub trait_ref: TraitRef<'tcx>,
    /// The where clause that would keep them apart, if it was sure to fail.
    pub conflict: Option<Conflict<'tcx>>,
}

/// The module whose implementations are being checked, and what it can't
/// know about the others.
#[derive(Debug)]
pub struct Intercrate<'tcx> {
    module: Module,
    conflict: RefCell<Option<Conflict<'tcx>>>,
}

impl<'tcx> Intercrate<'tcx> {
    /// Keeps the first conflict, for the error's note.
    pub(crate) fn record(&self, conflict: Conflict<'tcx>) {
        self.conflict.borrow_mut().get_or_insert(conflict);
    }
}

/// A module, as far as whose implementations are whose.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Module {
    /// `core`, `alloc` and `std`, which are released together.
    Std,
    /// A dependency, by its root package.
    Dependency(LocalDefId),
    /// The one being compiled.
    Current,
}

/// The module of `def`.
pub fn coherence_module(tcx: TyCtxt<'_>, def: DefId) -> Module {
    let root = def.as_local().and_then(|d| tcx.extern_root_of(d));
    let name = root.map_or(tcx.crate_name, |r| tcx.defs[r].name);
    match root {
        _ if matches!(name.as_str(), "core" | "alloc" | "std") => Module::Std,
        Some(root) => Module::Dependency(root),
        None => Module::Current,
    }
}

/// Why an implementation can't be in its module.
#[derive(Clone, Copy, Debug)]
pub enum OrphanError<'tcx> {
    /// The trait and every type are other modules'.
    NothingLocal,
    /// A parameter (or an associated type of one) that may be another
    /// module's type, and the type of this module that comes after it.
    Uncovered { ty: Ty<'tcx>, local: Option<Ty<'tcx>> },
}

/// Whether the trait implementation `imp` belongs in its module (rustc's
/// `orphan_check`). For another module's trait, one of the types of the
/// header has to be this module's, with no bare parameter before it: `S`
/// and `Wrap<T>` are, `Vec<S>` isn't. Two modules can't both meet that for
/// the same types.
pub fn orphan_check<'tcx>(tcx: TyCtxt<'tcx>, imp: DefId) -> Result<(), OrphanError<'tcx>> {
    let module = coherence_module(tcx, imp);
    let Some(tr) = tcx.impl_trait_ref(imp) else { return Ok(()) };
    if coherence_module(tcx, tr.def_id) == module {
        return Ok(());
    }
    let infcx = InferCtxt::new(tcx);
    let param_env = ParamEnv::for_item(tcx, imp);
    let selcx = SelectionCtxt::new(&infcx, &param_env);
    let fulfill = FulfillCtxt::default();
    let mut uncovered = None;
    for arg in tr.args {
        let GenericArg::Type(t) = arg else { continue };
        let mut types = Vec::new();
        selcx.uncovered(normalize(&selcx, &fulfill, tcx.erase_regions(*t), DUMMY_SP), &mut types);
        for ty in types {
            // Reported already.
            if matches!(ty.kind(), TyKind::Error) {
                return Ok(());
            }
            if selcx.is_own_type(ty, module) {
                return uncovered.map_or(Ok(()), |u| Err(OrphanError::Uncovered { ty: u, local: Some(ty) }));
            }
            if matches!(ty.kind(), TyKind::Param(_) | TyKind::Alias(_)) {
                uncovered.get_or_insert(ty);
            }
        }
    }
    Err(uncovered.map_or(OrphanError::NothingLocal, |ty| OrphanError::Uncovered { ty, local: None }))
}

/// A type of `module` somewhere in `tr`'s types: `S` in `Vec<S>`, which
/// doesn't make `Vec<S>` the module's.
pub fn local_type_within<'tcx>(tcx: TyCtxt<'tcx>, tr: TraitRef<'tcx>, module: Module) -> Option<Ty<'tcx>> {
    let infcx = InferCtxt::new(tcx);
    let param_env = ParamEnv::default();
    let selcx = SelectionCtxt::new(&infcx, &param_env);
    let mut found = None;
    for arg in tr.args {
        if let GenericArg::Type(t) = arg {
            vsc_infer::walk_tys(*t, &mut |t| {
                if found.is_none() && selcx.is_own_type(t, module) {
                    found = Some(t);
                }
            });
        }
    }
    found
}

/// How many rounds of nested where clauses to follow. A bound that isn't
/// settled by then counts as one that may hold.
const ROUNDS: usize = 16;

/// The types both implementations of a trait apply to, checked for
/// `module`, or `None` if there can't be any.
pub fn overlapping_impls<'tcx>(tcx: TyCtxt<'tcx>, module: Module, a: DefId, b: DefId) -> Option<Overlap<'tcx>> {
    let infcx = InferCtxt::new(tcx);
    let param_env = ParamEnv::default();
    let mut selcx = SelectionCtxt::new(&infcx, &param_env);
    selcx.intercrate = Some(Intercrate { module, conflict: RefCell::new(None) });
    let fulfill = FulfillCtxt::default();

    let (a_args, a_ref) = selcx.fresh_impl(a);
    let (b_args, b_ref) = selcx.fresh_impl(b);
    // Most pairs differ in a type no projection is involved in.
    if a_ref.args.iter().zip(b_ref.args).any(|(x, y)| surely_differ(*x, *y)) {
        return None;
    }
    let norm = |tr: TraitRef<'tcx>| {
        let args: Vec<GenericArg<'tcx>> = tr
            .args
            .iter()
            .map(|&g| match g {
                GenericArg::Type(t) => GenericArg::Type(normalize(&selcx, &fulfill, t, DUMMY_SP)),
                other => other,
            })
            .collect();
        TraitRef { def_id: tr.def_id, args: tcx.mk_args(&args) }
    };
    let (a_ref, b_ref) = (norm(a_ref), norm(b_ref));
    infcx.unify_args(a_ref.args, b_ref.args).ok()?;

    for (imp, args) in [(a, a_args), (b, b_args)] {
        for o in selcx.impl_obligations(imp, args, DUMMY_SP) {
            fulfill.register(o);
        }
    }
    if !may_hold(&selcx, &fulfill) {
        return None;
    }
    let trait_ref = TraitRef { def_id: a_ref.def_id, args: infcx.resolve_args(a_ref.args) };
    Some(Overlap { trait_ref, conflict: selcx.intercrate.and_then(|i| i.conflict.into_inner()) })
}

/// Do two arguments have different outermost types, whatever their
/// parameters are?
fn surely_differ<'tcx>(a: GenericArg<'tcx>, b: GenericArg<'tcx>) -> bool {
    match (a, b) {
        (GenericArg::Type(a), GenericArg::Type(b)) => match (SimplifiedType::of(a), SimplifiedType::of(b)) {
            (Some(a), Some(b)) => a != b,
            _ => false,
        },
        _ => false,
    }
}

/// Whether every goal may hold: none is known to fail.
///
/// `FulfillCtxt` proves what it can until nothing changes, which never
/// happens for a bound on a recursive type (`List` is `Send` if `Box<List>`
/// is, which is if `List` is). Here each goal is tried once, and the number
/// of rounds is limited.
fn may_hold<'tcx>(selcx: &SelectionCtxt<'_, 'tcx>, fulfill: &FulfillCtxt<'tcx>) -> bool {
    let infcx = selcx.infcx;
    let mut proven: FxHashSet<TraitRef<'tcx>> = FxHashSet::default();
    for _ in 0..ROUNDS {
        let goals = fulfill.take();
        if goals.is_empty() {
            return true;
        }
        let mut progress = false;
        for o in goals {
            if let ObligationKind::Trait(tr) = o.kind {
                let tr = TraitRef { def_id: tr.def_id, args: infcx.resolve_args(tr.args) };
                if proven.contains(&tr) {
                    continue;
                }
            }
            match o.kind {
                ObligationKind::Trait(tr) => match selcx.select(tr, o.span) {
                    Selection::NoSolution => return false,
                    Selection::Ambiguous => fulfill.register(o),
                    Selection::Selected(_, nested) => {
                        progress = true;
                        nested.into_iter().for_each(|o| fulfill.register(o));
                        proven.insert(TraitRef { def_id: tr.def_id, args: infcx.resolve_args(tr.args) });
                    }
                },
                ObligationKind::Projection(alias, ty) => match selcx.normalize_projection(alias, o.span) {
                    None => fulfill.register(o),
                    Some((normalized, nested)) => {
                        progress = true;
                        nested.into_iter().for_each(|o| fulfill.register(o));
                        let normalized = normalize(selcx, fulfill, normalized, o.span);
                        let ty = normalize(selcx, fulfill, ty, o.span);
                        if infcx.unify(normalized, ty).is_err() {
                            return false;
                        }
                    }
                },
            }
        }
        if !progress {
            return true;
        }
    }
    true
}

impl<'tcx> SelectionCtxt<'_, 'tcx> {
    /// Whether another module could implement `tr` too, now or later, so
    /// that the implementations known here don't settle it (rustc's
    /// `trait_ref_is_knowable`).
    pub(crate) fn unknowable(&self, tr: TraitRef<'tcx>, inter: &Intercrate<'tcx>) -> Option<Conflict<'tcx>> {
        let tcx = self.infcx.tcx;
        // These hold for what the compiler says they do.
        if let Some(LangItem::Sized | LangItem::Fn | LangItem::FnMut | LangItem::FnOnce | LangItem::GpuKernel | LangItem::GpuPlain) =
            tcx.lang_items().from_def_id(tr.def_id)
        {
            return None;
        }
        if tcx.is_lang_item(tr.def_id, LangItem::Copy) && matches!(self.infcx.shallow_resolve(tr.self_ty()).kind(), TyKind::Ref(..)) {
            return None;
        }
        let tr = TraitRef { def_id: tr.def_id, args: self.infcx.resolve_args(tr.args) };
        let mut types = Vec::new();
        for arg in tr.args {
            if let GenericArg::Type(t) = arg {
                self.uncovered(*t, &mut types);
            }
        }
        if types.iter().any(|t| matches!(t.kind(), TyKind::Infer(InferTy::TyVar(_)) | TyKind::Alias(_))) {
            return Some(Conflict::Downstream(tr));
        }
        let ours = coherence_module(tcx, tr.def_id) == inter.module || types.iter().any(|t| self.is_own_type(*t, inter.module));
        (!ours).then_some(Conflict::Upstream(tr))
    }

    /// The types that say whose an implementation is: `ty`, or what's in it
    /// for the types that belong to whoever declares their contents
    /// (`&T`, `Box<T>`, `Pin<P>`, a class).
    fn uncovered(&self, ty: Ty<'tcx>, out: &mut Vec<Ty<'tcx>>) {
        let tcx = self.infcx.tcx;
        let ty = self.infcx.shallow_resolve(ty);
        match *ty.kind() {
            TyKind::Ref(_, t, _) => self.uncovered(t, out),
            TyKind::Adt(adt, args)
                if [LangItem::OwnedBox, LangItem::Pin, LangItem::Class].iter().any(|&l| tcx.is_lang_item(adt.did(), l)) =>
            {
                for a in args {
                    if let GenericArg::Type(t) = a {
                        self.uncovered(*t, out);
                    }
                }
            }
            _ => out.push(ty),
        }
    }

    fn is_own_type(&self, ty: Ty<'tcx>, module: Module) -> bool {
        let tcx = self.infcx.tcx;
        match *ty.kind() {
            TyKind::Adt(adt, _) => coherence_module(tcx, adt.did()) == module,
            TyKind::Foreign(d) => coherence_module(tcx, d) == module,
            TyKind::Dynamic(preds, _) => preds.iter().any(|p| match p {
                ExistentialPredicate::Trait { def_id, .. } => coherence_module(tcx, *def_id) == module,
                _ => false,
            }),
            // The types built into the language belong to `core`.
            TyKind::Infer(_) | TyKind::Param(_) | TyKind::Alias(_) | TyKind::Error => false,
            _ => module == Module::Std,
        }
    }
}

impl<'tcx> FulfillCtxt<'tcx> {
    /// The goals left, taking them.
    fn take(&self) -> Vec<Obligation<'tcx>> {
        std::mem::take(&mut *self.pending.borrow_mut())
    }
}
