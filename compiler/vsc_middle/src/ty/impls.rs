//! Impls indexed by trait and by self type (rustc's `trait_impls_of`,
//! `inherent_impls` and `fast_reject::SimplifiedType`).
//!
//! Selection and method lookup used to walk every definition in the crate
//! for each goal, which made type checking quadratic in the size of the
//! program (core, alloc and std included). The index is built once, the
//! first time it's asked for, and groups each impl by the outermost
//! constructor of its self type, so a goal on `Vec<T>` only looks at the
//! impls whose self type is a `Vec`, plus the blanket impls.

use std::cell::{Cell, OnceCell};

use vsc_data_structures::FxHashMap;
use vsc_hir::def::DefKind;
use vsc_span::Symbol;
use vsc_span::def_id::DefId;

use super::{AssocItem, AssocKind, FloatTy, InferTy, IntTy, Ty, TyCtxt, TyKind, UintTy};
use crate::hir::map::Node;

/// The outermost constructor of a type, which two types must share to
/// unify (rustc's `SimplifiedType`). Types with no fixed constructor
/// (parameters, projections, inference variables, errors) have none.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum SimplifiedType {
    Bool,
    Char,
    Int(IntTy),
    Uint(UintTy),
    Float(FloatTy),
    Str,
    Adt(DefId),
    Foreign(DefId),
    Array,
    Slice,
    /// `true` for `*mut`.
    RawPtr(bool),
    /// `true` for `&mut`.
    Ref(bool),
    FnDef(DefId),
    /// The number of inputs and outputs.
    FnPtr(usize),
    /// The number of predicates.
    Dynamic(usize),
    Closure(DefId),
    Coroutine(DefId),
    Opaque(DefId),
    Never,
    /// The number of fields.
    Tuple(usize),
}

impl SimplifiedType {
    /// `ty`'s constructor, or `None` when it has no fixed one.
    pub fn of(ty: Ty<'_>) -> Option<SimplifiedType> {
        use vsc_ast::Mutability;
        Some(match *ty.kind() {
            TyKind::Bool => SimplifiedType::Bool,
            TyKind::Char => SimplifiedType::Char,
            TyKind::Int(i) => SimplifiedType::Int(i),
            TyKind::Uint(u) => SimplifiedType::Uint(u),
            TyKind::Float(f) => SimplifiedType::Float(f),
            TyKind::Str => SimplifiedType::Str,
            TyKind::Adt(def, _) => SimplifiedType::Adt(def.did()),
            TyKind::Foreign(def) => SimplifiedType::Foreign(def),
            TyKind::Array(..) => SimplifiedType::Array,
            TyKind::Slice(_) => SimplifiedType::Slice,
            TyKind::RawPtr(_, m) => SimplifiedType::RawPtr(m == Mutability::Mut),
            TyKind::Ref(_, _, m) => SimplifiedType::Ref(m == Mutability::Mut),
            TyKind::FnDef(def, _) => SimplifiedType::FnDef(def),
            TyKind::FnPtr(sig) => SimplifiedType::FnPtr(sig.value.inputs_and_output.len()),
            TyKind::Dynamic(preds, _) => SimplifiedType::Dynamic(preds.len()),
            TyKind::Closure(def, _) => SimplifiedType::Closure(def),
            TyKind::Coroutine(def, _) => SimplifiedType::Coroutine(def),
            TyKind::Opaque(def, _) => SimplifiedType::Opaque(def),
            TyKind::Never => SimplifiedType::Never,
            TyKind::Tuple(tys) => SimplifiedType::Tuple(tys.len()),
            TyKind::Alias(_) | TyKind::Param(_) | TyKind::Infer(_) | TyKind::Error => return None,
        })
    }
}

/// A set of impls grouped by the constructor of their self type.
#[derive(Default, Debug)]
pub struct ImplsBySelf {
    /// Every impl, in definition order.
    pub all: Vec<DefId>,
    /// Impls whose self type has no fixed constructor (`implement<T> Trait
    /// for T`): they may apply to any type.
    pub blanket: Vec<DefId>,
    pub by_type: FxHashMap<SimplifiedType, Vec<DefId>>,
}

impl ImplsBySelf {
    fn push(&mut self, imp: DefId, self_ty: Ty<'_>) {
        self.all.push(imp);
        match SimplifiedType::of(self_ty) {
            Some(key) => self.by_type.entry(key).or_default().push(imp),
            None => self.blanket.push(imp),
        }
    }

    /// The impls that might apply to `self_ty` (already shallowly
    /// resolved), in definition order. Only impls whose self type can't
    /// unify with `self_ty` are left out, so selection reaches the same
    /// answer as when it tried all of them.
    pub fn for_self_ty(&self, self_ty: Ty<'_>) -> Vec<DefId> {
        let mut out = match *self_ty.kind() {
            // Anything may unify with these.
            TyKind::Infer(InferTy::TyVar(_) | InferTy::Fresh(_)) | TyKind::Error => return self.all.clone(),
            // An integer or float literal unifies with every type of its kind.
            TyKind::Infer(InferTy::IntVar(_)) => {
                let mut v = self.blanket.clone();
                for (key, imps) in &self.by_type {
                    if matches!(key, SimplifiedType::Int(_) | SimplifiedType::Uint(_)) {
                        v.extend_from_slice(imps);
                    }
                }
                v
            }
            TyKind::Infer(InferTy::FloatVar(_)) => {
                let mut v = self.blanket.clone();
                for (key, imps) in &self.by_type {
                    if matches!(key, SimplifiedType::Float(_)) {
                        v.extend_from_slice(imps);
                    }
                }
                v
            }
            _ => {
                let mut v = self.blanket.clone();
                if let Some(imps) = SimplifiedType::of(self_ty).and_then(|key| self.by_type.get(&key)) {
                    v.extend_from_slice(imps);
                }
                v
            }
        };
        // Keep definition order, as the scan this replaces did. DefIds are
        // allocated in tree order, so sorting restores it.
        out.sort_unstable();
        out
    }
}

/// Every impl and trait in the crate, indexed for selection and method
/// lookup.
#[derive(Default, Debug)]
pub struct ImplIndex {
    /// Positive trait impls, by trait.
    pub trait_impls: FxHashMap<DefId, ImplsBySelf>,
    /// Negative impls (`implement !Trait for T`), by trait.
    pub negative_trait_impls: FxHashMap<DefId, ImplsBySelf>,
    /// Inherent impls (`implement Point { … }`).
    pub inherent_impls: ImplsBySelf,
    /// For each associated item name, the traits that declare an item by
    /// that name, the item and its kind, in definition order.
    pub traits_by_item_name: FxHashMap<Symbol, Vec<(DefId, DefId, AssocKind)>>,
    /// Returned for traits with no impls.
    empty: ImplsBySelf,
}

impl ImplIndex {
    pub fn trait_impls(&self, trait_def: DefId) -> &ImplsBySelf {
        self.trait_impls.get(&trait_def).unwrap_or(&self.empty)
    }

    pub fn negative_trait_impls(&self, trait_def: DefId) -> &ImplsBySelf {
        self.negative_trait_impls.get(&trait_def).unwrap_or(&self.empty)
    }

    /// The traits with an associated item named `name`: each trait, the
    /// item and its kind.
    pub fn traits_with_item(&self, name: Symbol) -> &[(DefId, DefId, AssocKind)] {
        self.traits_by_item_name.get(&name).map_or(&[], |v| v.as_slice())
    }
}

/// Where the index lives on the `GlobalCtxt`.
#[derive(Default)]
pub(crate) struct ImplIndexCell {
    index: OnceCell<ImplIndex>,
    building: Cell<bool>,
}

impl<'tcx> TyCtxt<'tcx> {
    /// The crate's impls and traits, indexed. `None` while the index is
    /// being built (computing an impl's header can ask for it again);
    /// callers then fall back to walking the definitions.
    pub fn impl_index(self) -> Option<&'tcx ImplIndex> {
        let gcx: &'tcx super::GlobalCtxt<'tcx> = *self;
        let cell = &gcx.impl_index;
        if let Some(index) = cell.index.get() {
            return Some(index);
        }
        if cell.building.replace(true) {
            return None;
        }
        let index = self.build_impl_index();
        cell.building.set(false);
        let _ = cell.index.set(index);
        cell.index.get()
    }

    /// Whether `imp` is a negative trait impl (`implement !Trait for T`).
    pub fn is_negative_impl(self, imp: DefId) -> bool {
        if let Some(cs) = self.loaded(imp) {
            return cs.is_negative_impl(imp);
        }
        let Some(local) = imp.as_local() else { return false };
        matches!(
            self.hir_node(local),
            Some(Node::Item(vsc_hir::Item { kind: vsc_hir::ItemKind::Impl(vsc_hir::Impl { negative: true, .. }), .. }))
        )
    }

    fn build_impl_index(self) -> ImplIndex {
        let mut index = ImplIndex::default();
        for (id, info) in self.defs.iter_enumerated() {
            let def = id.to_def_id();
            match info.kind {
                DefKind::Impl { of_trait: true } => {
                    let Some(tr) = self.impl_trait_ref(def) else { continue };
                    let map = if self.is_negative_impl(def) { &mut index.negative_trait_impls } else { &mut index.trait_impls };
                    map.entry(tr.def_id).or_default().push(def, tr.self_ty());
                }
                DefKind::Impl { of_trait: false } => {
                    index.inherent_impls.push(def, self.type_of(def));
                }
                DefKind::Trait => {
                    let items: &[AssocItem] = self.associated_items(def);
                    for item in items {
                        index.traits_by_item_name.entry(item.name).or_default().push((def, item.def_id, item.kind));
                    }
                }
                _ => {}
            }
        }
        index
    }
}
