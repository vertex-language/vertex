//! Dyn compatibility (rustc's `dyn_compatibility.rs`, once "object
//! safety"): whether a trait can be used as `dyn Trait`. vsc checks it where
//! a value becomes `dyn`, at the unsizing coercion, and reports E0038 with
//! rustc's reasons.

use vsc_hir::def::DefKind;
use vsc_hir::LangItem;
use vsc_middle::ty::fold::{self, TypeFolder};
use vsc_middle::ty::*;
use vsc_span::def_id::DefId;
use vsc_span::Span;

/// Why `trait_def` (or one of its supertraits) can't be `dyn`, as rustc
/// words it after "...because", or `None` if it can.
pub fn dyn_compatibility_violation(tcx: TyCtxt<'_>, trait_def: DefId) -> Option<String> {
    let mut traits = vec![Clause::Trait(TraitRef { def_id: trait_def, args: tcx.identity_args(trait_def) })];
    vsc_trait_selection::elaborate(tcx, &mut traits);
    let sized = tcx.lang_items().get(LangItem::Sized);
    for c in &traits {
        let Clause::Trait(t) = c else { continue };
        if tcx.def_kind(t.def_id) != DefKind::Trait {
            continue;
        }
        // `trait Foo: Sized`.
        if Some(t.def_id) == sized {
            return Some("it requires `Self: Sized`".to_string());
        }
        for item in tcx.associated_items(t.def_id).iter() {
            let name = item.name;
            match item.kind {
                AssocKind::Const => return Some(format!("it contains the associated `const` `{name}`")),
                AssocKind::Type => {}
                AssocKind::Fn { has_self } => {
                    if requires_self_sized(tcx, item.def_id) {
                        continue;
                    }
                    if !has_self {
                        return Some(format!("associated function `{name}` has no `self` parameter"));
                    }
                    let generics = tcx.generics_of(item.def_id);
                    if generics.own_params.iter().any(|p| matches!(p.kind, GenericParamDefKind::Type { .. })) {
                        return Some(format!("method `{name}` has generic type parameters"));
                    }
                    let sig = tcx.fn_sig(item.def_id).skip_binder();
                    if matches!(sig.output().kind(), TyKind::Opaque(..)) {
                        return Some(if is_async(tcx, item.def_id) {
                            format!("method `{name}` is `async`")
                        } else {
                            format!("method `{name}` references an `impl Trait` type in its return type")
                        });
                    }
                    let inputs = sig.inputs();
                    if inputs.iter().skip(1).any(|t| mentions_self(tcx, *t)) {
                        return Some(format!("method `{name}` references the `Self` type in this parameter"));
                    }
                    if mentions_self(tcx, sig.output()) {
                        return Some(format!("method `{name}` references the `Self` type in its return type"));
                    }
                }
            }
        }
    }
    None
}

/// Does the method have `where Self: Sized`, which keeps it off the vtable?
fn requires_self_sized(tcx: TyCtxt<'_>, method: DefId) -> bool {
    let Some(sized) = tcx.lang_items().get(LangItem::Sized) else { return false };
    tcx.predicates_of(method)
        .predicates
        .iter()
        .any(|(c, _)| matches!(c, Clause::Trait(t) if t.def_id == sized && t.self_ty() == tcx.types.self_param))
}

fn is_async(tcx: TyCtxt<'_>, def: DefId) -> bool {
    def.as_local().is_some_and(|local| {
        matches!(
            tcx.hir_node(local),
            Some(vsc_middle::hir::map::Node::AssocItem(vsc_hir::AssocItem { kind: vsc_hir::AssocItemKind::Fn(sig, _), .. }))
                if sig.header.is_async
        )
    }) || tcx.fn_sig(def).skip_binder().output().kind() != &TyKind::Error && is_async_extern(tcx, def)
}

/// For a trait from another crate the HIR isn't here: an opaque return
/// type whose bounds name `Future` came from `async func`.
fn is_async_extern(tcx: TyCtxt<'_>, def: DefId) -> bool {
    let TyKind::Opaque(opaque, _) = *tcx.fn_sig(def).skip_binder().output().kind() else { return false };
    let Some(future) = tcx.lang_items().get(LangItem::Future) else { return false };
    def.as_local().is_none() && tcx.item_bounds(opaque).predicates.iter().any(|(c, _)| matches!(c, Clause::Trait(t) if t.def_id == future))
}

/// Does `ty` mention `Self`, other than through `Self`'s own associated
/// types (`Self.Item` is fine)?
fn mentions_self<'tcx>(tcx: TyCtxt<'tcx>, ty: Ty<'tcx>) -> bool {
    struct Finder<'tcx> {
        tcx: TyCtxt<'tcx>,
        found: bool,
    }
    impl<'tcx> TypeFolder<'tcx> for Finder<'tcx> {
        fn tcx(&self) -> TyCtxt<'tcx> {
            self.tcx
        }
        fn fold_ty(&mut self, t: Ty<'tcx>) -> Ty<'tcx> {
            if t == self.tcx.types.self_param {
                self.found = true;
                return t;
            }
            if let TyKind::Alias(a) = *t.kind() {
                if a.args.first().is_some_and(|s| *s == GenericArg::Type(self.tcx.types.self_param)) {
                    return t;
                }
            }
            fold::super_fold_ty(self, t)
        }
    }
    let mut f = Finder { tcx, found: false };
    f.fold_ty(ty);
    f.found
}

impl<'a, 'tcx> crate::FnCtxt<'a, 'tcx> {
    /// Reports E0038 once per trait if `target` (the type a coercion
    /// unsizes to) is a `dyn` of a trait that can't be one.
    pub(crate) fn check_dyn_compatible(&self, target: Ty<'tcx>, span: Span) {
        let tcx = self.tcx;
        let inner = match *target.kind() {
            TyKind::Ref(_, t, _) | TyKind::RawPtr(t, _) => t,
            TyKind::Adt(_, args) if args.len() == 1 => match args[0] {
                GenericArg::Type(t) => t,
                _ => return,
            },
            _ => return,
        };
        let TyKind::Dynamic(preds, _) = *self.infcx.shallow_resolve(inner).kind() else { return };
        for p in preds {
            let ExistentialPredicate::Trait { def_id, .. } = *p else { continue };
            if vsc_trait_selection::auto_trait_kind(tcx, def_id).is_some() {
                continue;
            }
            if !self.reported_dyn.borrow_mut().insert(def_id) {
                continue;
            }
            if let Some(why) = dyn_compatibility_violation(tcx, def_id) {
                let name = tcx.def_path_str(def_id);
                self.err(span, format!("the trait `{name}` is not dyn compatible"))
                    .with_code(vsc_errors::ErrCode(38))
                    .with_span_label(span, format!("`{name}` is not dyn compatible"))
                    .with_note(format!("for a trait to be dyn compatible it needs to allow building a vtable; `{name}` can't be `dyn` because {why}"))
                    .with_help("a method with `where Self: Sized` is left off the vtable, which can make the trait dyn compatible")
                    .emit();
            }
        }
    }
}
