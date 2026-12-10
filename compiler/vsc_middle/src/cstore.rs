//! Definitions loaded from other crates' metadata (rustc's `CrateStore`).
//!
//! vsc numbers a dependency's definitions after the crate's own, whether it
//! was parsed along with the crate or loaded from a `.vmeta` file. For the
//! loaded ones there is no HIR: the queries below answer from the metadata
//! instead, and `TyCtxt` asks the store before running a provider.

use vsc_hir::LangItem;
use vsc_span::def_id::{DefId, LocalDefId};
use vsc_span::{Span, Symbol};

use crate::middle::codegen_fn_attrs::CodegenFnAttrs;
use crate::mir::{Body, CoroutineLayout};
use crate::ty::{AdtDefData, AssocItem, GenericPredicates, Generics, PolyFnSig, TraitRef, Ty, TyCtxt};

pub trait CrateStore<'tcx> {
    /// Whether `def` was loaded from metadata.
    fn owns(&self, def: LocalDefId) -> bool;

    fn generics_of(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Generics;
    fn type_of(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Ty<'tcx>;
    fn fn_sig(&self, tcx: TyCtxt<'tcx>, def: DefId) -> PolyFnSig<'tcx>;
    fn predicates_of(&self, tcx: TyCtxt<'tcx>, def: DefId) -> GenericPredicates<'tcx>;
    fn item_bounds(&self, tcx: TyCtxt<'tcx>, def: DefId) -> GenericPredicates<'tcx>;
    fn adt_def(&self, tcx: TyCtxt<'tcx>, def: DefId) -> AdtDefData;
    fn impl_trait_ref(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Option<TraitRef<'tcx>>;
    fn associated_items(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Vec<AssocItem>;
    fn repr_options(&self, tcx: TyCtxt<'tcx>, def: DefId) -> vsc_abi::ReprOptions;
    fn adt_destructor(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Option<DefId>;
    fn codegen_fn_attrs(&self, tcx: TyCtxt<'tcx>, def: DefId) -> CodegenFnAttrs;
    fn optimized_mir(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Body<'tcx>;
    fn closure_upvars(&self, tcx: TyCtxt<'tcx>, def: DefId) -> &'tcx [Ty<'tcx>];
    fn coroutine_layout(&self, tcx: TyCtxt<'tcx>, def: DefId) -> CoroutineLayout<'tcx>;
    /// The type an opaque type (`-> impl Trait`, an `async func`'s future)
    /// stands for, as type checking its defining body found.
    fn opaque_hidden_ty(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Option<Ty<'tcx>>;

    /// Whether the definition has a body (a function, constant, static or
    /// anonymous constant with one): whether `optimized_mir` has an answer.
    fn closure_kind(&self, def: DefId) -> crate::ty::ClosureKind;
    fn has_body(&self, def: DefId) -> bool;
    /// A function's signature span (see `TyCtxt::fn_def_span`).
    fn fn_def_span(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Span;
    /// The name in an `@intrinsic("name")` attribute.
    fn intrinsic_name(&self, def: DefId) -> Option<Symbol>;
    /// `@mustUse`: `Some(message)`, the message `None` when none is given.
    fn must_use(&self, def: DefId) -> Option<Option<Symbol>>;
    fn is_negative_impl(&self, def: DefId) -> bool;
    /// The value of a constant whose body is a simple integer expression
    /// (an enum discriminant, an array length).
    fn const_int(&self, def: DefId) -> Option<i128>;
    /// The ABI of an `extern` block (`ForeignMod`), such as `"C"`.
    fn foreign_mod_abi(&self, def: DefId) -> Option<Symbol>;
    /// An impl's self type as written, for paths in messages.
    fn impl_self_name(&self, def: DefId) -> Option<String>;

    /// The lang items the loaded crates define.
    fn lang_items(&self) -> Vec<(LangItem, DefId)>;
    /// Native libraries the loaded crates link (`@link(name = …, kind = …)`).
    fn native_libs(&self) -> Vec<(String, Option<String>)>;
}
