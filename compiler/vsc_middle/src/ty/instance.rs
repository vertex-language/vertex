//! Monomorphized function and static instances (`rustc_middle::ty::instance`).

use std::fmt;

use vsc_hir::LangItem;
use vsc_hir::def::DefKind;
use vsc_span::def_id::{CRATE_DEF_ID, DefId};

use crate::ty::{
    AssocKind, Binder, Clause, ClosureKind, Const, ExistentialPredicate, FnSig, GenericArg,
    GenericArgsRef, GenericParamDefKind, TraitRef, Ty, TyCtxt, TyKind,
};

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum InstanceKind<'tcx> {
    Item(DefId),
    Intrinsic(DefId),
    VTableShim(DefId),
    ReifyShim(DefId),
    FnPtrShim(DefId, Ty<'tcx>),
    Virtual(DefId, usize),
    ClosureOnceShim { call_once: DefId, closure: DefId, track_caller: bool },
    DropGlue(DefId, Option<Ty<'tcx>>),
    /// The vtable entry of an `async func` trait method: calls the method
    /// for the concrete `Self` in `args` and returns its future boxed, as
    /// `Pin<Box<dyn Future<Output = T>>>`.
    AsyncBoxShim(DefId),
}

impl<'tcx> InstanceKind<'tcx> {
    #[inline]
    pub fn def_id(self) -> DefId {
        match self {
            InstanceKind::Item(def_id)
            | InstanceKind::Intrinsic(def_id)
            | InstanceKind::VTableShim(def_id)
            | InstanceKind::ReifyShim(def_id)
            | InstanceKind::FnPtrShim(def_id, _)
            | InstanceKind::Virtual(def_id, _)
            | InstanceKind::AsyncBoxShim(def_id)
            | InstanceKind::DropGlue(def_id, _) => def_id,
            InstanceKind::ClosureOnceShim { call_once, .. } => call_once,
        }
    }

    /// Whether the function takes its caller's location as a hidden last
    /// argument (`@trackCaller`, Rust's `#[track_caller]`). Shims that make
    /// a function pointer of one don't: they pass their own location.
    pub fn requires_caller_location(self, tcx: TyCtxt<'tcx>) -> bool {
        match self {
            InstanceKind::Item(def_id) => tcx
                .codegen_fn_attrs(def_id)
                .flags
                .contains(crate::middle::codegen_fn_attrs::CodegenFnAttrFlags::TRACK_CALLER),
            _ => false,
        }
    }

    pub fn requires_monomorphization(self, tcx: TyCtxt<'tcx>) -> bool {
        match self {
            InstanceKind::Item(def_id) => {
                let g = tcx.generics_of(def_id);
                g.parent_count > 0 || !g.own_params.is_empty()
            }
            InstanceKind::ClosureOnceShim { .. }
            | InstanceKind::DropGlue(..)
            | InstanceKind::FnPtrShim(..)
            | InstanceKind::ReifyShim(..)
            | InstanceKind::AsyncBoxShim(..)
            | InstanceKind::VTableShim(..) => true,
            InstanceKind::Intrinsic(_) | InstanceKind::Virtual(..) => false,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub struct Instance<'tcx> {
    pub def: InstanceKind<'tcx>,
    pub args: GenericArgsRef<'tcx>,
}

impl fmt::Display for Instance<'_> {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:?}", self.def)
    }
}

impl<'tcx> Instance<'tcx> {
    #[inline]
    pub fn new_raw(def_id: DefId, args: GenericArgsRef<'tcx>) -> Self {
        Instance { def: InstanceKind::Item(def_id), args }
    }

    #[inline]
    pub fn new(def_id: DefId, args: GenericArgsRef<'tcx>) -> Self {
        Instance { def: InstanceKind::Item(def_id), args }
    }

    #[inline]
    pub fn mono(tcx: TyCtxt<'tcx>, def_id: DefId) -> Self {
        let args = tcx.erase_regions_args(tcx.identity_args(def_id));
        Instance { def: InstanceKind::Item(def_id), args }
    }

    #[inline]
    pub fn def_id(&self) -> DefId {
        self.def.def_id()
    }

    /// What a vtable slot for the trait method `method` (with the concrete
    /// `Self` in `args`) points to: the method itself, a shim that passes
    /// its location to a `@trackCaller` one, or for an `async func` a shim
    /// that boxes the future.
    pub fn vtable_entry(tcx: TyCtxt<'tcx>, method: DefId, args: GenericArgsRef<'tcx>) -> Self {
        if let TyKind::Opaque(opaque, _) = *tcx.fn_sig(method).skip_binder().output().kind()
            && tcx.async_trait_future(opaque) == Some(method)
        {
            return Instance { def: InstanceKind::AsyncBoxShim(method), args };
        }
        let inst = Instance::try_resolve(tcx, method, args).unwrap_or_else(|| Instance::new_raw(method, args));
        if inst.def.requires_caller_location(tcx) {
            return Instance { def: InstanceKind::ReifyShim(inst.def_id()), args: inst.args };
        }
        inst
    }

    /// The concrete future the method behind an `AsyncBoxShim` returns.
    pub fn async_shim_future(&self, tcx: TyCtxt<'tcx>) -> Ty<'tcx> {
        let target = Instance::try_resolve(tcx, self.def_id(), self.args)
            .unwrap_or_else(|| Instance::new_raw(self.def_id(), self.args));
        target.instantiate_ty(tcx, tcx.fn_sig(target.def_id()).skip_binder().output())
    }

    /// The future type `Pin<Box<dyn Future<Output = T>>>` an
    /// `AsyncBoxShim` returns.
    pub fn async_box_shim_output(&self, tcx: TyCtxt<'tcx>) -> Ty<'tcx> {
        let output = tcx.fn_sig(self.def_id()).skip_binder().output();
        let TyKind::Opaque(opaque, oargs) = *tcx.erase_regions(tcx.instantiate(output, self.args)).kind() else {
            panic!("async shim for a method without an opaque return type");
        };
        tcx.boxed_future_ty(opaque, oargs, false).expect("`boxFuture` needs the `Future` and `Pin` lang items")
    }

    #[inline]
    pub fn instantiate_ty(&self, tcx: TyCtxt<'tcx>, ty: Ty<'tcx>) -> Ty<'tcx> {
        let substituted = tcx.instantiate(ty, self.args);
        tcx.reveal_opaque(tcx.erase_regions(substituted))
    }

    #[inline]
    pub fn instantiate_args(
        &self,
        tcx: TyCtxt<'tcx>,
        args: GenericArgsRef<'tcx>,
    ) -> GenericArgsRef<'tcx> {
        let substituted = tcx.instantiate_args(args, self.args);
        tcx.erase_regions_args(substituted)
    }

    #[inline]
    pub fn instantiate_const(&self, tcx: TyCtxt<'tcx>, c: Const<'tcx>) -> Const<'tcx> {
        tcx.instantiate_const(c, self.args)
    }

    pub fn ty(&self, tcx: TyCtxt<'tcx>) -> Ty<'tcx> {
        match self.def {
            InstanceKind::DropGlue(_, inner_ty) => {
                let target_ty = inner_ty.unwrap_or_else(|| {
                    self.args.first().map(|a| a.expect_ty()).unwrap_or(tcx.types.unit)
                });
                let ptr_ty = tcx.mk_ty(TyKind::RawPtr(target_ty, vsc_ast::Mutability::Mut));
                let sig = FnSig {
                    inputs_and_output: tcx.mk_type_list(&[ptr_ty, tcx.types.unit]),
                    c_variadic: false,
                    safety: crate::ty::Safety::Unsafe,
                    abi: None,
                };
                tcx.mk_ty(TyKind::FnPtr(Binder::dummy(sig)))
            }
            InstanceKind::Item(def_id) if tcx.def_kind(def_id) == DefKind::Closure => {
                tcx.mk_ty(TyKind::Closure(def_id, self.args))
            }
            InstanceKind::ClosureOnceShim { closure, .. } => {
                tcx.mk_ty(TyKind::Closure(closure, self.args))
            }
            InstanceKind::Item(def_id)
            | InstanceKind::Intrinsic(def_id)
            | InstanceKind::VTableShim(def_id)
            | InstanceKind::ReifyShim(def_id)
            | InstanceKind::AsyncBoxShim(def_id)
            | InstanceKind::FnPtrShim(def_id, _)
            | InstanceKind::Virtual(def_id, _) => {
                let base = tcx.type_of(def_id);
                self.instantiate_ty(tcx, base)
            }
        }
    }

    pub fn try_resolve(
        tcx: TyCtxt<'tcx>,
        def_id: DefId,
        args: GenericArgsRef<'tcx>,
    ) -> Option<Self> {
        let erased = tcx.erase_regions_args(args);
        tcx.resolve_instance_raw((def_id, erased))
    }

    pub fn expect_resolve(
        tcx: TyCtxt<'tcx>,
        def_id: DefId,
        args: GenericArgsRef<'tcx>,
    ) -> Self {
        Self::try_resolve(tcx, def_id, args).unwrap_or_else(|| {
            Instance { def: InstanceKind::Item(def_id), args: tcx.erase_regions_args(args) }
        })
    }

    pub fn resolve_drop_in_place(tcx: TyCtxt<'tcx>, ty: Ty<'tcx>) -> Self {
        let ty = tcx.erase_regions(ty);
        let drop_in_place =
            tcx.lang_items().get(LangItem::DropInPlace).unwrap_or_else(|| CRATE_DEF_ID.to_def_id());
        let needs_drop = tcx.needs_drop_raw(ty);
        let args = tcx.mk_args(&[GenericArg::Type(ty)]);
        let inner = needs_drop.then_some(ty);
        Instance { def: InstanceKind::DropGlue(drop_in_place, inner), args }
    }

    pub fn resolve_closure(
        tcx: TyCtxt<'tcx>,
        def_id: DefId,
        args: GenericArgsRef<'tcx>,
        requested_kind: ClosureKind,
    ) -> Self {
        let erased = tcx.erase_regions_args(args);
        let closure_kind = tcx
            .typeck(def_id)
            .closure_kinds
            .get(&def_id.expect_local())
            .copied()
            .unwrap_or(ClosureKind::Fn);
        // rustc's `needs_fn_once_shim`: only a call through `FnOnce` of a
        // closure that takes its environment by reference needs the by-value
        // shim. A `Fn` closure called through `FnMut` takes `&mut env` where
        // its body takes `&env`, the same pointer, so it's called directly.
        let direct = match (closure_kind, requested_kind) {
            (ClosureKind::FnOnce, _) => true,
            (ClosureKind::Fn, ClosureKind::Fn | ClosureKind::FnMut) => true,
            (ClosureKind::FnMut, ClosureKind::FnMut) => true,
            _ => false,
        };
        if direct {
            return Instance::new_raw(def_id, erased);
        }
        let call_once = tcx
            .lang_items()
            .get(LangItem::FnOnce)
            .and_then(|tr| tcx.associated_items(tr).first().map(|a| a.def_id))
            .unwrap_or(def_id);
        Instance {
            def: InstanceKind::ClosureOnceShim {
                call_once,
                closure: def_id,
                track_caller: false,
            },
            args: erased,
        }
    }

    pub fn resolve_for_fn_ptr(
        tcx: TyCtxt<'tcx>,
        def_id: DefId,
        args: GenericArgsRef<'tcx>,
    ) -> Option<Self> {
        let inst = Self::try_resolve(tcx, def_id, args)?;
        match tcx.def_kind(inst.def_id()) {
            DefKind::AssocFn | DefKind::Fn => Some(inst),
            _ => Some(inst),
        }
    }

    pub fn is_user_defined(&self) -> bool {
        matches!(self.def, InstanceKind::Item(..))
    }

    pub fn name(&self, tcx: TyCtxt<'tcx>) -> String {
        tcx.print_instance_name(*self)
    }
}

/// Returns the principal (non-auto) trait of a `dyn Trait` existential predicate list.
pub fn principal_trait<'tcx>(
    tcx: TyCtxt<'tcx>,
    preds: &'tcx [ExistentialPredicate<'tcx>],
) -> Option<(DefId, GenericArgsRef<'tcx>)> {
    let li = tcx.lang_items();
    let is_auto = |d: DefId| {
        li.get(LangItem::Send) == Some(d)
            || li.get(LangItem::Sync) == Some(d)
            || li.get(LangItem::Unpin) == Some(d)
    };
    for pred in preds {
        if let ExistentialPredicate::Trait { def_id, args } = *pred
            && !is_auto(def_id)
        {
            return Some((def_id, args));
        }
    }
    None
}

/// Returns the ordered list of vtable method entries `(method_def_id, trait_args_with_self)`
/// for a trait object whose principal trait is `principal_trait` with existential arguments
/// `principal_args`, instantiated with `self_ty` (either the concrete type or `dyn Trait`).
///
/// Supertrait methods come before subtrait methods in deterministic DFS order.
pub fn vtable_methods<'tcx>(
    tcx: TyCtxt<'tcx>,
    principal_trait: DefId,
    principal_args: GenericArgsRef<'tcx>,
    self_ty: Ty<'tcx>,
) -> Vec<(DefId, GenericArgsRef<'tcx>)> {
    let mut full_args = Vec::with_capacity(1 + principal_args.len());
    full_args.push(GenericArg::Type(self_ty));
    full_args.extend_from_slice(principal_args);
    let root = TraitRef { def_id: principal_trait, args: tcx.erase_regions_args(tcx.mk_args(&full_args)) };

    let mut visited: Vec<TraitRef<'tcx>> = Vec::new();
    let mut methods: Vec<(DefId, GenericArgsRef<'tcx>)> = Vec::new();

    fn visit<'tcx>(
        tcx: TyCtxt<'tcx>,
        tr: TraitRef<'tcx>,
        self_ty: Ty<'tcx>,
        visited: &mut Vec<TraitRef<'tcx>>,
        methods: &mut Vec<(DefId, GenericArgsRef<'tcx>)>,
    ) {
        if visited.contains(&tr) {
            return;
        }
        visited.push(tr);
        if tcx.def_kind(tr.def_id) == DefKind::Trait {
            for (pred, _) in tcx.predicates_of(tr.def_id).predicates.iter().skip(1) {
                if let Clause::Trait(sup) = tcx.erase_regions_clause(tcx.instantiate_clause(*pred, tr.args))
                    && sup.self_ty() == self_ty
                {
                    visit(tcx, sup, self_ty, visited, methods);
                }
            }
            for item in tcx.associated_items(tr.def_id) {
                if matches!(item.kind, AssocKind::Fn { has_self: true }) {
                    let g = tcx.generics_of(item.def_id);
                    let dispatchable = g
                        .own_params
                        .iter()
                        .all(|p| p.kind == GenericParamDefKind::Lifetime);
                    if dispatchable {
                        methods.push((item.def_id, tr.args));
                    }
                }
            }
        }
    }

    visit(tcx, root, self_ty, &mut visited, &mut methods);
    methods
}

/// Unwraps a pointer-like wrapper (`&T`, `&mut T`, `*const T`, `*mut T`, or `Box<T>`)
/// from a pair of unsizing `(src, dst)` types, returning the inner `(src_pointee, dst_pointee)`.
pub fn unwrap_unsizing_types<'tcx>(
    tcx: TyCtxt<'tcx>,
    src: Ty<'tcx>,
    dst: Ty<'tcx>,
) -> Option<(Ty<'tcx>, Ty<'tcx>)> {
    match (*src.kind(), *dst.kind()) {
        (TyKind::Ref(_, a, _), TyKind::Ref(_, b, _))
        | (TyKind::RawPtr(a, _), TyKind::RawPtr(b, _)) => Some((a, b)),
        (TyKind::Adt(da, args_a), TyKind::Adt(db, args_b))
            if da == db
                && tcx.is_lang_item(da.did(), LangItem::OwnedBox)
                && args_a.len() == 1
                && args_b.len() == 1 =>
        {
            Some((args_a[0].expect_ty(), args_b[0].expect_ty()))
        }
        _ => None,
    }
}
