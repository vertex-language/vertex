//! Instance resolution (`rustc_ty_utils::instance`).

use vsc_hir::def::DefKind;
use vsc_infer::InferCtxt;
use vsc_middle::ty::{
    GenericArg, GenericArgsRef, Instance, InstanceKind, TraitRef, Ty, TyCtxt, TyKind,
};
use vsc_span::DUMMY_SP;
use vsc_span::def_id::DefId;
use vsc_trait_selection::{Candidate, ParamEnv, Selection, SelectionCtxt};

fn normalize_mono_ty<'tcx>(tcx: TyCtxt<'tcx>, ty: Ty<'tcx>) -> Ty<'tcx> {
    let ty = tcx.reveal_opaque(tcx.erase_regions(ty));
    let infcx = InferCtxt::new(tcx);
    let param_env = ParamEnv::default();
    let selcx = SelectionCtxt::new(&infcx, &param_env);
    let fulfill = vsc_trait_selection::FulfillCtxt::default();
    let norm = vsc_trait_selection::normalize(&selcx, &fulfill, ty, DUMMY_SP);
    let _ = fulfill.select_where_possible(&selcx);
    let resolved = tcx.reveal_opaque(tcx.erase_regions(infcx.resolve_vars_if_possible(norm)));
    if resolved == tcx.types.error || matches!(resolved.kind(), TyKind::Infer(_)) {
        ty
    } else {
        resolved
    }
}

pub(crate) fn resolve_instance_raw<'tcx>(
    tcx: TyCtxt<'tcx>,
    (def_id, args): (DefId, GenericArgsRef<'tcx>),
) -> Option<Instance<'tcx>> {
    let args = tcx.erase_regions_args(args);
    let revealed_args: Vec<GenericArg<'tcx>> = args
        .iter()
        .map(|a| match *a {
            GenericArg::Type(t) => GenericArg::Type(normalize_mono_ty(tcx, t)),
            other => other,
        })
        .collect();
    let args = tcx.mk_args(&revealed_args);

    if tcx.is_lang_item(def_id, vsc_hir::LangItem::DropInPlace)
        && let Some(GenericArg::Type(ty)) = args.first()
    {
        return Some(Instance::resolve_drop_in_place(tcx, *ty));
    }

    match tcx.def_kind(def_id) {
        DefKind::AssocFn | DefKind::AssocConst => {
            let container = tcx.parent(def_id);
            if tcx.def_kind(container) == DefKind::Trait {
                return resolve_associated_item(tcx, def_id, container, args);
            }
        }
        DefKind::Fn => {
            let parent = tcx.parent(def_id);
            if foreign_mod_abi(tcx, parent).is_some_and(|abi| abi.as_str() == "rust-intrinsic") {
                return Some(Instance { def: InstanceKind::Intrinsic(def_id), args });
            }
        }
        _ => {}
    }

    if let Some(abi) = fn_abi_str(tcx, def_id)
        && abi == "rust-intrinsic"
    {
        return Some(Instance { def: InstanceKind::Intrinsic(def_id), args });
    }

    Some(Instance::new_raw(def_id, args))
}

fn fn_abi_str<'tcx>(tcx: TyCtxt<'tcx>, def_id: DefId) -> Option<&'tcx str> {
    match tcx.def_kind(def_id) {
        DefKind::Fn | DefKind::AssocFn => tcx.fn_sig(def_id).value.abi.map(|s| s.as_str()),
        _ => None,
    }
}

fn resolve_associated_item<'tcx>(
    tcx: TyCtxt<'tcx>,
    trait_item_id: DefId,
    trait_id: DefId,
    args: GenericArgsRef<'tcx>,
) -> Option<Instance<'tcx>> {
    let trait_generics = tcx.generics_of(trait_id);
    let trait_arg_count = trait_generics.count().min(args.len());
    let trait_args = tcx.mk_args(&args[..trait_arg_count]);
    let self_ty = trait_args.first().map(|a| a.expect_ty()).unwrap_or(tcx.types.error);

    if let TyKind::Dynamic(preds, _) = *self_ty.kind()
        && let Some((principal_def, principal_args)) = vsc_middle::ty::principal_trait(tcx, preds)
    {
        let methods = vsc_middle::ty::vtable_methods(tcx, principal_def, principal_args, self_ty);
        if let Some(idx) = methods.iter().position(|(def, _)| *def == trait_item_id) {
            return Some(Instance { def: InstanceKind::Virtual(trait_item_id, idx), args });
        }
    }

    let infcx = InferCtxt::new(tcx);
    let param_env = ParamEnv::default();
    let selcx = SelectionCtxt::new(&infcx, &param_env);
    let trait_ref = TraitRef { def_id: trait_id, args: trait_args };

    match selcx.select(trait_ref, DUMMY_SP) {
        Selection::Selected(Candidate::Impl(impl_def_id, impl_args), nested) => {
            if !nested.is_empty() {
                let fulfill = vsc_trait_selection::FulfillCtxt::default();
                for o in nested {
                    fulfill.register(o);
                }
                let _ = fulfill.select_where_possible(&selcx);
            }
            let resolved_impl_args: Vec<GenericArg<'tcx>> = impl_args
                .iter()
                .map(|a| match a {
                    GenericArg::Type(t) => {
                        GenericArg::Type(tcx.erase_regions(infcx.resolve_vars_if_possible(*t)))
                    }
                    GenericArg::Region(_) => GenericArg::Region(tcx.regions.re_erased),
                    GenericArg::Const(c) => GenericArg::Const(infcx.resolve_const(*c)),
                })
                .collect();

            let item_name = tcx.item_name(trait_item_id);
            if let Some(impl_assoc) =
                tcx.associated_items(impl_def_id).iter().find(|a| a.name == item_name)
            {
                let mut combined = resolved_impl_args;
                combined.extend_from_slice(&args[trait_arg_count..]);
                let combined_args = tcx.erase_regions_args(tcx.mk_args(&combined));
                return Some(Instance::new_raw(impl_assoc.def_id, combined_args));
            }
            // Fallback to trait default method body using trait args.
            Some(Instance::new_raw(trait_item_id, args))
        }
        Selection::Selected(Candidate::Builtin, _) => {
            if let TyKind::Closure(closure_def, cargs) = *self_ty.kind() {
                if let Some(kind) = crate::instance::closure_trait_kind(tcx, trait_id) {
                    return Some(Instance::resolve_closure(tcx, closure_def, cargs, kind));
                }
            }
            if let TyKind::Coroutine(coro_def, cargs) = *self_ty.kind() {
                if tcx.is_lang_item(trait_id, vsc_hir::LangItem::Future) {
                    let parent_args = if cargs.len() > 1 { &cargs[..cargs.len() - 1] } else { &[] };
                    return Some(Instance::new_raw(coro_def, tcx.mk_args(parent_args)));
                }
            }
            // `gpu.Kernel`'s methods are its default bodies.
            if tcx.is_lang_item(trait_id, vsc_hir::LangItem::GpuKernel) {
                return Some(Instance::new_raw(trait_item_id, args));
            }
            Some(Instance { def: InstanceKind::Intrinsic(trait_item_id), args })
        }
        _ => Some(Instance::new_raw(trait_item_id, args)),
    }
}

fn closure_trait_kind(tcx: TyCtxt<'_>, trait_id: DefId) -> Option<vsc_middle::ty::ClosureKind> {
    if tcx.is_lang_item(trait_id, vsc_hir::LangItem::Fn) {
        Some(vsc_middle::ty::ClosureKind::Fn)
    } else if tcx.is_lang_item(trait_id, vsc_hir::LangItem::FnMut) {
        Some(vsc_middle::ty::ClosureKind::FnMut)
    } else if tcx.is_lang_item(trait_id, vsc_hir::LangItem::FnOnce) {
        Some(vsc_middle::ty::ClosureKind::FnOnce)
    } else {
        None
    }
}

/// The ABI of an `extern` block, as written (`"C"`, `"rust-intrinsic"`).
pub fn foreign_mod_abi(tcx: TyCtxt<'_>, def: DefId) -> Option<vsc_span::Symbol> {
    if let Some(cs) = tcx.loaded(def) {
        return cs.foreign_mod_abi(def);
    }
    let local = def.as_local()?;
    match tcx.hir_node(local) {
        Some(vsc_middle::hir::map::Node::Item(vsc_hir::Item { kind: vsc_hir::ItemKind::ForeignMod { abi, .. }, .. })) => *abi,
        _ => None,
    }
}
