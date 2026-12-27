//! Inherent implementations (rustc's `coherence/inherent_impls.rs` and
//! `inherent_impls_overlap.rs`). Exception 8 makes these common: every
//! flat receiver method is its own one-method `implement` block, so two
//! flat methods with the same name on the same type are E0592 here.
//!
//! And trait implementations: two that can apply to the same type are E0119
//! (rustc's `specialization_graph`), or E0751 if one of them is negative.
//! One whose trait and types are all other modules' is E0117 or E0210
//! (rustc's `coherence/orphan.rs`).

use vsc_data_structures::FxIndexMap;
use vsc_errors::ErrCode;
use vsc_hir::LangItem;
use vsc_hir::def::DefKind;
use vsc_middle::ty::*;
use vsc_span::Symbol;
use vsc_span::def_id::DefId;
use vsc_trait_selection::coherence::{
    Conflict, Module, OrphanError, Overlap, coherence_module, local_type_within, orphan_check, overlapping_impls,
};

/// What an inherent impl is keyed by: a type definition, or a built-in type.
#[derive(Clone, PartialEq, Eq, Hash)]
enum ImplKey {
    Def(DefId),
    Builtin(String),
}

/// The built-in types the standard library crates (`core`, `alloc`, `std`)
/// can define inherent methods for, as Rust's `#[rustc_coherence_is_core]`
/// and `#[rustc_allow_incoherent_impl]` allow: `string`, slices, arrays,
/// raw pointers and the scalar types. Vertex has no name for Rust's bare
/// `str`, so string slice methods go on `&string` (`implement<a> &a string`)
/// and take `self` by value.
fn builtin_key(ty: Ty<'_>) -> Option<String> {
    Some(match *ty.kind() {
        TyKind::Ref(_, t, Mutability::Not) if matches!(t.kind(), TyKind::Str) => "string".into(),
        TyKind::Bool => "bool".into(),
        TyKind::Char => "char".into(),
        TyKind::Int(i) => format!("{i:?}"),
        TyKind::Uint(u) => format!("{u:?}"),
        TyKind::Float(f) => format!("{f:?}"),
        TyKind::Slice(_) => "slice".into(),
        TyKind::Array(..) => "array".into(),
        TyKind::RawPtr(_, m) => format!("ptr {m:?}"),
        _ => return None,
    })
}

fn is_std_crate(name: vsc_span::Symbol) -> bool {
    matches!(name.as_str(), "core" | "alloc" | "std")
}

pub(crate) fn check(tcx: TyCtxt<'_>) {
    check_inherent(tcx);
    check_trait_impls(tcx);
}

fn check_inherent(tcx: TyCtxt<'_>) {
    // Inherent impls, by the type they're for.
    let mut by_type: FxIndexMap<ImplKey, Vec<DefId>> = FxIndexMap::default();
    for (local, info) in tcx.defs.iter_enumerated() {
        let def = local.to_def_id();
        match info.kind {
            DefKind::Impl { of_trait: false } => {}
            DefKind::Impl { of_trait: true } => {
                if tcx.loaded(def).is_none() {
                    check_duplicates_within(tcx, def);
                }
                continue;
            }
            _ => continue,
        }
        check_duplicates_within(tcx, def);
        let self_ty = tcx.type_of(def);
        let key = match *self_ty.kind() {
            TyKind::Adt(adt, args) if tcx.is_lang_item(adt.did(), LangItem::Class) && args.len() == 1 => match *args[0].expect_ty().kind() {
                TyKind::Adt(inner, _) => Some(ImplKey::Def(inner.did())),
                _ if is_std_crate(tcx.crate_name_of(local)) => Some(ImplKey::Def(adt.did())),
                _ => None,
            },
            TyKind::Adt(adt, _) => Some(ImplKey::Def(adt.did())),
            TyKind::Foreign(d) => Some(ImplKey::Def(d)),
            // `implement dyn Trait`, in the crate that defines the trait
            // (rustc allows it there, as for its own types).
            TyKind::Dynamic(preds, _) => preds.iter().find_map(|p| match p {
                ExistentialPredicate::Trait { def_id, .. }
                    if def_id.as_local().is_some_and(|t| tcx.crate_name_of(t) == tcx.crate_name_of(local)) =>
                {
                    Some(ImplKey::Def(*def_id))
                }
                _ => None,
            }),
            TyKind::Error => continue,
            _ if is_std_crate(tcx.crate_name_of(local)) => builtin_key(self_ty).map(ImplKey::Builtin),
            _ => None,
        };
        match key {
            Some(k) => by_type.entry_or_insert_with(k, Vec::new).push(def),
            None => {
                let span = tcx.def_span(def);
                tcx.dcx()
                    .struct_span_err(span, format!("cannot define inherent methods for `{}`", tcx.ty_to_string(self_ty)))
                    .with_code(ErrCode(390))
                    .with_span_label(span, "not a struct, enum, union or class of this module")
                    .with_help("define a trait with the methods and implement it for the type")
                    .emit();
            }
        }
    }
    for impls in by_type.values() {
        for (i, &a) in impls.iter().enumerate() {
            for &b in &impls[i + 1..] {
                if could_unify(tcx.type_of(a), tcx.type_of(b)) {
                    check_overlap(tcx, a, b);
                }
            }
        }
    }
}

/// Do two items share a namespace? Methods and constants are values.
fn same_ns(a: AssocKind, b: AssocKind) -> bool {
    (a == AssocKind::Type) == (b == AssocKind::Type)
}

fn check_overlap(tcx: TyCtxt<'_>, a: DefId, b: DefId) {
    for x in tcx.associated_items(a) {
        for y in tcx.associated_items(b) {
            if x.name == y.name && same_ns(x.kind, y.kind) {
                let span = tcx.def_span(y.def_id);
                tcx.dcx()
                    .struct_span_err(span, format!("duplicate definitions with name `{}`", y.name))
                    .with_code(ErrCode(592))
                    .with_span_label(span, format!("duplicate definitions for `{}`", y.name))
                    .with_span_note(tcx.def_span(x.def_id), format!("other definition for `{}`", x.name))
                    .emit();
            }
        }
    }
}

fn check_duplicates_within(tcx: TyCtxt<'_>, imp: DefId) {
    let items = tcx.associated_items(imp);
    for (i, x) in items.iter().enumerate() {
        if let Some(y) = items[..i].iter().find(|y| y.name == x.name && same_ns(x.kind, y.kind)) {
            let span = tcx.def_span(x.def_id);
            tcx.dcx()
                .struct_span_err(span, format!("duplicate definitions with name `{}`", x.name))
                .with_code(ErrCode(201))
                .with_span_label(span, "duplicate definition")
                .with_span_note(tcx.def_span(y.def_id), "previous definition here")
                .emit();
        }
    }
}

/// Could the two types be equal for some choice of their parameters?
fn could_unify(a: Ty<'_>, b: Ty<'_>) -> bool {
    match (*a.kind(), *b.kind()) {
        (TyKind::Param(_), _) | (_, TyKind::Param(_)) | (TyKind::Error, _) | (_, TyKind::Error) => true,
        (TyKind::Alias(_), _) | (_, TyKind::Alias(_)) => true,
        (TyKind::Adt(d1, a1), TyKind::Adt(d2, a2)) => {
            d1 == d2
                && a1.iter().zip(a2.iter()).all(|(x, y)| match (x, y) {
                    (GenericArg::Type(x), GenericArg::Type(y)) => could_unify(*x, *y),
                    (GenericArg::Const(x), GenericArg::Const(y)) => {
                        x == y || matches!(x.kind(), ConstKind::Param(_)) || matches!(y.kind(), ConstKind::Param(_))
                    }
                    _ => true,
                })
        }
        (TyKind::Ref(_, x, m1), TyKind::Ref(_, y, m2)) => m1 == m2 && could_unify(x, y),
        (TyKind::RawPtr(x, m1), TyKind::RawPtr(y, m2)) => m1 == m2 && could_unify(x, y),
        (TyKind::Slice(x), TyKind::Slice(y)) | (TyKind::Array(x, _), TyKind::Array(y, _)) => could_unify(x, y),
        (TyKind::Tuple(x), TyKind::Tuple(y)) => x.len() == y.len() && x.iter().zip(y.iter()).all(|(a, b)| could_unify(*a, *b)),
        _ => a == b,
    }
}

/// Checks each trait implementation of this module against the ones before
/// it, the dependencies' included. Each dependency was checked the same way
/// when it was compiled. Two that don't use each other can't conflict: each
/// implementation is in the module of its trait or its type.
fn check_trait_impls(tcx: TyCtxt<'_>) {
    let Some(index) = tcx.impl_index() else { return };
    let mut own: Vec<(DefId, bool)> = Vec::new();
    for (local, info) in tcx.defs.iter_enumerated() {
        let def = local.to_def_id();
        if info.kind == (DefKind::Impl { of_trait: true }) && tcx.loaded(def).is_none() {
            own.push((def, tcx.is_negative_impl(def)));
        }
    }
    for (imp, negative) in own {
        let Some(tr) = tcx.impl_trait_ref(imp) else { continue };
        if has_error(tr) {
            continue;
        }
        if let Err(e) = orphan_check(tcx, imp) {
            report_orphan(tcx, imp, tr, e);
        }
        // A blanket implementation may apply to any type.
        let others = |impls: &ImplsBySelf| match SimplifiedType::of(tr.self_ty()) {
            Some(_) => impls.for_self_ty(tr.self_ty()),
            None => impls.all.clone(),
        };
        let mut before = others(index.trait_impls(tr.def_id));
        before.extend(others(index.negative_trait_impls(tr.def_id)));
        // Two implementations of this module are compared once, at the later.
        before.retain(|&o| tcx.loaded(o).is_some() || (o < imp && !tcx.impl_trait_ref(o).is_some_and(has_error)));
        before.sort_unstable();
        let module = coherence_module(tcx, imp);
        // One error for each implementation is enough.
        if let Some((other, overlap)) = before.iter().find_map(|&o| Some((o, overlapping_impls(tcx, module, o, imp)?))) {
            report_overlap(tcx, module, other, imp, negative, overlap);
        }
    }
}

/// Has a type of the header been reported already?
fn has_error(tr: TraitRef<'_>) -> bool {
    let mut found = false;
    for arg in tr.args {
        if let GenericArg::Type(t) = arg {
            vsc_infer::walk_tys(*t, &mut |t| found |= matches!(t.kind(), TyKind::Error));
        }
    }
    found
}

fn crate_of(tcx: TyCtxt<'_>, def: DefId) -> Symbol {
    def.as_local().map_or(tcx.crate_name, |d| tcx.crate_name_of(d))
}

fn report_orphan<'tcx>(tcx: TyCtxt<'tcx>, imp: DefId, tr: TraitRef<'tcx>, error: OrphanError<'tcx>) {
    let span = tcx.def_span(imp);
    let trait_name = tcx.trait_ref_to_string(tr);
    let self_ty = tcx.ty_to_string(tr.self_ty());
    let implement = if tcx.is_negative_impl(imp) { "rule out" } else { "implement" };
    match error {
        OrphanError::NothingLocal => {
            let mut err = tcx
                .dcx()
                .struct_span_err(span, format!("cannot {implement} `{trait_name}` for `{self_ty}` in this module"))
                .with_code(ErrCode(117))
                .with_span_label(span, "neither the trait nor the type is declared in this module");
            if let Some(inner) = local_type_within(tcx, tr, coherence_module(tcx, imp)) {
                let inner = tcx.ty_to_string(inner);
                err = err.with_note(format!("`{inner}` is this module's, but a type of another module that contains it isn't"));
            }
            err.with_help("wrap the type in a struct of this module, or implement a trait of this module").emit();
        }
        OrphanError::Uncovered { ty, local } => {
            let ty = tcx.ty_to_string(ty);
            let err = tcx
                .dcx()
                .struct_span_err(span, format!("cannot {implement} `{trait_name}` for any type `{ty}` in this module"))
                .with_code(ErrCode(210))
                .with_span_label(span, format!("`{ty}` may be another module's type"));
            let owner = crate_of(tcx, tr.def_id);
            let name = tcx.def_path_str(tr.def_id);
            match local {
                Some(local) => err.with_note(format!("`{}` is this module's, but `{ty}` comes before it", tcx.ty_to_string(local))),
                None => err.with_note(format!("`{name}` is declared in `{owner}`, so this module can {implement} it only for its own types")),
            }
            .emit();
        }
    }
}

fn report_overlap<'tcx>(tcx: TyCtxt<'tcx>, module: Module, first: DefId, second: DefId, negative: bool, overlap: Overlap<'tcx>) {
    let trait_name = tcx.trait_ref_to_string(overlap.trait_ref);
    let self_ty = overlap.trait_ref.self_ty();
    let ty = tcx.ty_to_string(self_ty);
    let span = tcx.def_span(second);
    let first_span = tcx.def_span(first);
    let crate_of = |def| crate_of(tcx, def);
    let first_negative = tcx.is_negative_impl(first);
    let (title, code, label, first_label) = if first_negative != negative {
        let label = |negative: bool| if negative { "ruled out here" } else { "implemented here" }.to_string();
        (format!("`{trait_name}` is both implemented and ruled out for `{ty}`"), 751, label(negative), label(first_negative))
    } else {
        // `_` alone says nothing.
        let (for_ty, label) = match self_ty.kind() {
            TyKind::Infer(_) => (String::new(), "conflicting implementation".to_string()),
            _ => (format!(" for type `{ty}`"), format!("conflicting implementation for `{ty}`")),
        };
        (format!("conflicting implementations of trait `{trait_name}`{for_ty}"), 119, label, "first implementation here".to_string())
    };
    let mut err = tcx.dcx().struct_span_err(span, title).with_code(ErrCode(code)).with_span_label(span, label);
    if coherence_module(tcx, first) == module && crate_of(first) == crate_of(second) {
        err = err.with_span_label(first_span, first_label);
    } else if let Some(tr) = tcx.impl_trait_ref(first) {
        let (name, ty) = (tcx.trait_ref_to_string(tr), tcx.ty_to_string(tr.self_ty()));
        let does = if first_negative { "rules out" } else { "implements" };
        err = err.with_note(format!("`{}` already {does} `{name}` for `{ty}`", crate_of(first)));
    }
    let goal = |tr: TraitRef<'tcx>| (tcx.trait_ref_to_string(tr), tcx.ty_to_string(tr.self_ty()));
    match overlap.conflict {
        Some(Conflict::Upstream(tr)) => {
            let (name, ty) = goal(tr);
            let owner = crate_of(tr.def_id);
            err = err.with_note(format!("`{ty}` doesn't implement `{name}` now, but a later version of `{owner}` may add it"));
        }
        Some(Conflict::Downstream(tr)) => {
            let (name, ty) = goal(tr);
            err = err.with_note(format!("a module that uses this one may implement `{name}` for `{ty}`"));
        }
        None => {}
    }
    err.emit();
}
