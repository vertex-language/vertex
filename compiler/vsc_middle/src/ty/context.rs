//! The type context (rustc's `ty/context.rs`).
//!
//! `TyCtxt` is a copyable handle to the `GlobalCtxt`, which owns the
//! interners, the crate's HIR and definitions, and the query caches. Every
//! interned value lives in the `Arena`, which outlives the context:
//!
//! ```ignore
//! let arena = Arena::default();
//! let gcx_cell = OnceCell::new();
//! let tcx = TyCtxt::create(&arena, &gcx_cell, CtxtInputs { … });
//! ```

use std::cell::{OnceCell, RefCell};
use std::ops::Deref;

use vsc_data_structures::{FxHashMap, FxHashSet};
use vsc_errors::{DiagCtxt, ErrCode};
use vsc_hir::def::DefKind;
use vsc_hir::{self as hir, LangItem};
use vsc_index::{Idx, IndexVec};
use vsc_session::ParseSess;
use vsc_session::config::TargetInfo;
use vsc_span::def_id::{CRATE_DEF_ID, DefId, LocalDefId};
use vsc_span::{Span, Symbol, kw};

use super::*;
use crate::arena::Arena;
use crate::hir::map::{self, Node};
use crate::middle::lang_items::LanguageItems;
use crate::query::{Providers, QueryCache};

/// What resolution knew about a definition.
#[derive(Clone, Debug)]
pub struct DefInfo {
    pub kind: DefKind,
    pub parent: Option<LocalDefId>,
    /// `kw::Empty` for definitions without a name.
    pub name: Symbol,
    pub span: Span,
}

#[derive(Clone, Copy)]
pub struct TyCtxt<'tcx> {
    gcx: &'tcx GlobalCtxt<'tcx>,
}

impl<'tcx> Deref for TyCtxt<'tcx> {
    type Target = &'tcx GlobalCtxt<'tcx>;
    fn deref(&self) -> &Self::Target {
        &self.gcx
    }
}

/// What the context is made from.
pub struct CtxtInputs<'tcx> {
    pub sess: &'tcx ParseSess,
    pub target: &'tcx TargetInfo,
    pub hir: &'tcx hir::Crate,
    pub defs: IndexVec<LocalDefId, DefInfo>,
    pub crate_name: Symbol,
    pub providers: Providers,
}

pub struct GlobalCtxt<'tcx> {
    pub arena: &'tcx Arena<'tcx>,
    pub sess: &'tcx ParseSess,
    pub target: &'tcx TargetInfo,
    pub target_spec: vsc_target::spec::Target,
    pub data_layout: vsc_abi::TargetDataLayout,
    pub options: vsc_session::config::Options,
    pub hir_crate: &'tcx hir::Crate,
    pub defs: IndexVec<LocalDefId, DefInfo>,
    pub crate_name: Symbol,
    pub types: CommonTypes<'tcx>,
    pub regions: CommonRegions<'tcx>,
    providers: Providers,
    interners: Interners<'tcx>,
    hir_nodes: FxHashMap<LocalDefId, Node<'tcx>>,
    lang_items: OnceCell<&'tcx LanguageItems>,
    missing_lang_items: RefCell<FxHashSet<LangItem>>,
    caches: QueryCaches<'tcx>,
    pub(crate) impl_index: super::impls::ImplIndexCell,
    /// For each definition, whether it belongs to a dependency (core,
    /// alloc, std or an `--extern` crate) rather than the crate being
    /// compiled. See [`TyCtxt::is_dependency_def`].
    dependency_defs: OnceCell<Vec<bool>>,
    /// The definitions loaded from metadata, if any.
    cstore: OnceCell<&'tcx dyn crate::cstore::CrateStore<'tcx>>,
}

#[derive(Default)]
struct Interners<'tcx> {
    ty: RefCell<FxHashSet<&'tcx TyKind<'tcx>>>,
    region: RefCell<FxHashSet<&'tcx RegionKind>>,
    konst: RefCell<FxHashSet<&'tcx ConstKind<'tcx>>>,
    args: RefCell<FxHashSet<&'tcx [GenericArg<'tcx>]>>,
    type_lists: RefCell<FxHashSet<&'tcx [Ty<'tcx>]>>,
    existentials: RefCell<FxHashSet<&'tcx [ExistentialPredicate<'tcx>]>>,
    bound_vars: RefCell<FxHashSet<&'tcx [BoundVar]>>,
}

#[derive(Default)]
struct QueryCaches<'tcx> {
    generics_of: QueryCache<DefId, &'tcx Generics>,
    type_of: QueryCache<DefId, Ty<'tcx>>,
    fn_sig: QueryCache<DefId, PolyFnSig<'tcx>>,
    predicates_of: QueryCache<DefId, GenericPredicates<'tcx>>,
    adt_def: QueryCache<DefId, AdtDef<'tcx>>,
    impl_trait_ref: QueryCache<DefId, Option<TraitRef<'tcx>>>,
    associated_items: QueryCache<DefId, &'tcx [AssocItem]>,
    typeck: QueryCache<DefId, &'tcx TypeckResults<'tcx>>,
    thir_body: QueryCache<DefId, &'tcx crate::thir::Thir<'tcx>>,
    mir_built: QueryCache<DefId, &'tcx crate::mir::Body<'tcx>>,
    mir_borrowck: QueryCache<DefId, ()>,
    optimized_mir: QueryCache<DefId, &'tcx crate::mir::Body<'tcx>>,
    closure_upvars: QueryCache<DefId, &'tcx [Ty<'tcx>]>,
    coroutine_layout: QueryCache<DefId, &'tcx crate::mir::CoroutineLayout<'tcx>>,
    item_bounds: QueryCache<DefId, GenericPredicates<'tcx>>,
    repr_options: QueryCache<DefId, vsc_abi::ReprOptions>,
    adt_destructor: QueryCache<DefId, Option<DefId>>,
    layout_of: QueryCache<
        Ty<'tcx>,
        Result<crate::ty::TyAndLayout<'tcx>, crate::ty::layout::LayoutError<'tcx>>,
    >,
    fn_abi_of_fn_ptr: QueryCache<
        (PolyFnSig<'tcx>, &'tcx [Ty<'tcx>]),
        Result<
            &'tcx crate::ty::layout::FnAbi<'tcx, Ty<'tcx>>,
            crate::ty::layout::FnAbiError<'tcx>,
        >,
    >,
    fn_abi_of_instance: QueryCache<
        (crate::ty::Instance<'tcx>, &'tcx [Ty<'tcx>]),
        Result<
            &'tcx crate::ty::layout::FnAbi<'tcx, Ty<'tcx>>,
            crate::ty::layout::FnAbiError<'tcx>,
        >,
    >,
    resolve_instance_raw:
        QueryCache<(DefId, GenericArgsRef<'tcx>), Option<crate::ty::Instance<'tcx>>>,
    needs_drop_raw: QueryCache<Ty<'tcx>, bool>,
    codegen_fn_attrs: QueryCache<DefId, &'tcx crate::middle::codegen_fn_attrs::CodegenFnAttrs>,
    symbol_name: QueryCache<crate::ty::Instance<'tcx>, crate::ty::SymbolName<'tcx>>,
    entry_fn: QueryCache<(), Option<(DefId, crate::ty::EntryFnType)>>,
    collect_and_partition_mono_items: QueryCache<(), &'tcx [crate::mono::CodegenUnit<'tcx>]>,
}

pub struct CommonTypes<'tcx> {
    pub unit: Ty<'tcx>,
    pub bool: Ty<'tcx>,
    pub char: Ty<'tcx>,
    pub isize: Ty<'tcx>,
    pub usize: Ty<'tcx>,
    pub i8: Ty<'tcx>,
    pub i16: Ty<'tcx>,
    pub i32: Ty<'tcx>,
    pub i64: Ty<'tcx>,
    pub i128: Ty<'tcx>,
    pub u8: Ty<'tcx>,
    pub u16: Ty<'tcx>,
    pub u32: Ty<'tcx>,
    pub u64: Ty<'tcx>,
    pub u128: Ty<'tcx>,
    pub f32: Ty<'tcx>,
    pub f64: Ty<'tcx>,
    pub str_: Ty<'tcx>,
    pub never: Ty<'tcx>,
    pub error: Ty<'tcx>,
    /// A trait's `Self`: parameter 0.
    pub self_param: Ty<'tcx>,
}

pub struct CommonRegions<'tcx> {
    pub re_static: Region<'tcx>,
    pub re_erased: Region<'tcx>,
    pub re_error: Region<'tcx>,
}

impl<'tcx> TyCtxt<'tcx> {
    pub fn create(
        arena: &'tcx Arena<'tcx>,
        gcx_cell: &'tcx OnceCell<GlobalCtxt<'tcx>>,
        inputs: CtxtInputs<'tcx>,
    ) -> TyCtxt<'tcx> {
        let mut options = vsc_session::config::Options::default();
        options.target_triple = Some(inputs.target.triple.to_string());
        Self::create_with_options(arena, gcx_cell, inputs, options)
    }

    pub fn create_with_options(
        arena: &'tcx Arena<'tcx>,
        gcx_cell: &'tcx OnceCell<GlobalCtxt<'tcx>>,
        inputs: CtxtInputs<'tcx>,
        options: vsc_session::config::Options,
    ) -> TyCtxt<'tcx> {
        let interners = Interners::default();
        let mk = |k: TyKind<'tcx>| intern_ty(arena, &interners, k);
        let types = CommonTypes {
            unit: mk(TyKind::Tuple(&[])),
            bool: mk(TyKind::Bool),
            char: mk(TyKind::Char),
            isize: mk(TyKind::Int(IntTy::Isize)),
            usize: mk(TyKind::Uint(UintTy::Usize)),
            i8: mk(TyKind::Int(IntTy::I8)),
            i16: mk(TyKind::Int(IntTy::I16)),
            i32: mk(TyKind::Int(IntTy::I32)),
            i64: mk(TyKind::Int(IntTy::I64)),
            i128: mk(TyKind::Int(IntTy::I128)),
            u8: mk(TyKind::Uint(UintTy::U8)),
            u16: mk(TyKind::Uint(UintTy::U16)),
            u32: mk(TyKind::Uint(UintTy::U32)),
            u64: mk(TyKind::Uint(UintTy::U64)),
            u128: mk(TyKind::Uint(UintTy::U128)),
            f32: mk(TyKind::Float(FloatTy::F32)),
            f64: mk(TyKind::Float(FloatTy::F64)),
            str_: mk(TyKind::Str),
            never: mk(TyKind::Never),
            error: mk(TyKind::Error),
            self_param: mk(TyKind::Param(ParamTy { index: 0, name: kw::SelfUpper })),
        };
        let mk_r = |k: RegionKind| intern_region(arena, &interners, k);
        let regions = CommonRegions {
            re_static: mk_r(RegionKind::ReStatic),
            re_erased: mk_r(RegionKind::ReErased),
            re_error: mk_r(RegionKind::ReError),
        };
        let target_spec = inputs.target.to_target().expect("target info must map to Target spec");
        let data_layout = target_spec
            .parse_data_layout()
            .expect("target spec data layout must parse");
        let gcx = gcx_cell.get_or_init(|| GlobalCtxt {
            arena,
            sess: inputs.sess,
            target: inputs.target,
            target_spec,
            data_layout,
            options,
            hir_crate: inputs.hir,
            defs: inputs.defs,
            crate_name: inputs.crate_name,
            types,
            regions,
            providers: inputs.providers,
            interners,
            hir_nodes: map::index_crate(inputs.hir),
            lang_items: OnceCell::new(),
            missing_lang_items: RefCell::new(FxHashSet::default()),
            caches: QueryCaches::default(),
            impl_index: Default::default(),
            dependency_defs: OnceCell::new(),
            cstore: OnceCell::new(),
        });
        TyCtxt { gcx }
    }

    /// Installs the store of definitions loaded from metadata. Call it once,
    /// right after making the context, before any query runs.
    pub fn set_crate_store(self, store: &'tcx dyn crate::cstore::CrateStore<'tcx>) {
        if self.gcx.cstore.set(store).is_err() {
            panic!("the crate store is already set");
        }
    }

    /// The crate store, if `def` was loaded from metadata.
    #[inline]
    pub fn loaded(self, def: DefId) -> Option<&'tcx dyn crate::cstore::CrateStore<'tcx>> {
        let gcx: &'tcx GlobalCtxt<'tcx> = self.gcx;
        let store = *gcx.cstore.get()?;
        def.as_local().is_some_and(|l| store.owns(l)).then_some(store)
    }

    /// Whether `def` has a body whose MIR can be built or loaded.
    pub fn has_body(self, def: DefId) -> bool {
        if let Some(cs) = self.loaded(def) {
            return cs.has_body(def);
        }
        self.is_ctor_fn(def) || def.as_local().is_some_and(|l| self.body_owned_by(l).is_some())
    }

    /// Whether `def` is the constructor of a tuple struct or variant, which
    /// is a function: `numbers.map(Value.Number)`. Its body is made up.
    pub fn is_ctor_fn(self, def: DefId) -> bool {
        matches!(self.def_kind(def), DefKind::Ctor(_, vsc_hir::def::CtorKind::Fn))
    }

    /// The name in an `@intrinsic("name")` attribute on `def`.
    pub fn intrinsic_name(self, def: DefId) -> Option<Symbol> {
        if let Some(cs) = self.loaded(def) {
            return cs.intrinsic_name(def);
        }
        let local = def.as_local()?;
        self.owner_attrs(local).iter().find_map(|a| {
            let vsc_ast::AttrKind::Normal(n) = &a.kind else { return None };
            if a.name()?.as_str() != "intrinsic" {
                return None;
            }
            match &n.args {
                vsc_ast::AttrArgs::Delimited(d) => {
                    let text = vsc_ast_pretty::pprust::tts_to_string(&d.tokens);
                    Some(Symbol::intern(text.trim().trim_matches('"')))
                }
                _ => None,
            }
        })
    }

    /// `@mustUse` on `def`: `Some(message)`, the message `None` when none
    /// is given.
    pub fn must_use_attr(self, def: DefId) -> Option<Option<Symbol>> {
        if let Some(cs) = self.loaded(def) {
            return cs.must_use(def);
        }
        let local = def.as_local()?;
        let attr = self.owner_attrs(local).iter().find(|a| a.name() == Some(vsc_span::sym::mustUse))?;
        Some(attr.value_str())
    }

    /// The native libraries the loaded crates link.
    pub fn loaded_native_libs(self) -> Vec<(String, Option<String>)> {
        self.gcx.cstore.get().map(|s| s.native_libs()).unwrap_or_default()
    }

    pub fn dcx(self) -> &'tcx DiagCtxt {
        &self.gcx.sess.dcx
    }

    /// `&static Location`: the hidden argument of `@trackCaller` functions
    /// and what `Location.caller()` returns (Rust's `caller_location_ty`).
    pub fn caller_location_ty(self) -> Option<Ty<'tcx>> {
        let def = self.lang_items().get(vsc_hir::LangItem::PanicLocation)?;
        Some(self.mk_ref(self.regions.re_static, self.type_of(def), crate::ty::Mutability::Not))
    }

    pub fn overflow_checks(self) -> bool {
        self.gcx.options.cg.overflow_checks()
    }

    // -----------------------------------------------------------------------
    // Interning
    // -----------------------------------------------------------------------

    pub fn mk_ty(self, kind: TyKind<'tcx>) -> Ty<'tcx> {
        intern_ty(self.gcx.arena, &self.gcx.interners, kind)
    }

    pub fn mk_region(self, kind: RegionKind) -> Region<'tcx> {
        intern_region(self.gcx.arena, &self.gcx.interners, kind)
    }

    pub fn mk_const(self, kind: ConstKind<'tcx>) -> Const<'tcx> {
        let set = &self.gcx.interners.konst;
        if let Some(&k) = set.borrow().get(&kind) {
            return Const(k);
        }
        let k = &*self.gcx.arena.const_kinds.alloc(kind);
        set.borrow_mut().insert(k);
        Const(k)
    }

    pub fn mk_args(self, args: &[GenericArg<'tcx>]) -> GenericArgsRef<'tcx> {
        intern_slice(&self.gcx.interners.args, &self.gcx.arena.generic_args, args)
    }

    pub fn mk_type_list(self, tys: &[Ty<'tcx>]) -> &'tcx [Ty<'tcx>] {
        intern_slice(&self.gcx.interners.type_lists, &self.gcx.arena.tys, tys)
    }

    pub fn mk_existentials(self, preds: &[ExistentialPredicate<'tcx>]) -> &'tcx [ExistentialPredicate<'tcx>] {
        intern_slice(&self.gcx.interners.existentials, &self.gcx.arena.existentials, preds)
    }

    pub fn mk_bound_vars(self, vars: &[BoundVar]) -> &'tcx [BoundVar] {
        intern_slice(&self.gcx.interners.bound_vars, &self.gcx.arena.bound_vars, vars)
    }

    pub fn alloc_clauses(self, v: Vec<(Clause<'tcx>, Span)>) -> &'tcx [(Clause<'tcx>, Span)] {
        self.gcx.arena.clauses.alloc_from_iter(v)
    }

    pub fn mk_adt(self, def: AdtDef<'tcx>, args: GenericArgsRef<'tcx>) -> Ty<'tcx> {
        self.mk_ty(TyKind::Adt(def, args))
    }

    pub fn mk_ref(self, r: Region<'tcx>, ty: Ty<'tcx>, m: Mutability) -> Ty<'tcx> {
        self.mk_ty(TyKind::Ref(r, ty, m))
    }

    pub fn mk_tup(self, tys: &[Ty<'tcx>]) -> Ty<'tcx> {
        let list = self.mk_type_list(tys);
        self.mk_ty(TyKind::Tuple(list))
    }

    pub fn mk_param(self, index: u32, name: Symbol) -> Ty<'tcx> {
        self.mk_ty(TyKind::Param(ParamTy { index, name }))
    }

    pub fn mk_fn_def(self, def: DefId, args: GenericArgsRef<'tcx>) -> Ty<'tcx> {
        self.mk_ty(TyKind::FnDef(def, args))
    }

    pub fn mk_early_region(self, index: u32, name: Symbol) -> Region<'tcx> {
        self.mk_region(RegionKind::ReEarlyParam(EarlyParamRegion { index, name }))
    }

    /// The item's own parameters as arguments: `S<T>` inside `S`'s
    /// definition.
    pub fn identity_args(self, def: DefId) -> GenericArgsRef<'tcx> {
        let g = self.generics_of(def);
        let args: Vec<_> = (0..g.count())
            .map(|i| {
                let p = g.param_at(i, self);
                match p.kind {
                    GenericParamDefKind::Lifetime => GenericArg::Region(self.mk_early_region(p.index, p.name)),
                    GenericParamDefKind::Type { .. } => GenericArg::Type(self.mk_param(p.index, p.name)),
                    GenericParamDefKind::Const { .. } => {
                        GenericArg::Const(self.mk_const(ConstKind::Param(ParamConst { index: p.index, name: p.name })))
                    }
                }
            })
            .collect();
        self.mk_args(&args)
    }

    // -----------------------------------------------------------------------
    // Definitions
    // -----------------------------------------------------------------------

    #[track_caller]
    fn info(self, def: DefId) -> &'tcx DefInfo {
        &self.gcx.defs[def.as_local().unwrap_or_else(|| panic!("{def:?} is in another module, which vsc can't read yet"))]
    }

    pub fn def_kind(self, def: DefId) -> DefKind {
        self.info(def).kind
    }

    pub fn def_span(self, def: DefId) -> Span {
        self.info(def).span
    }

    /// A function's signature, without its attributes (what Rust's
    /// `def_span` gives a function); other definitions' spans as they are.
    pub fn fn_def_span(self, def: DefId) -> Span {
        use crate::hir::map::Node;
        if let Some(cs) = self.loaded(def) {
            return cs.fn_def_span(self, def);
        }
        match def.as_local().and_then(|l| self.hir_node(l)) {
            Some(Node::Item(vsc_hir::Item { kind: vsc_hir::ItemKind::Fn { sig, .. }, .. })) => sig.span,
            Some(Node::AssocItem(vsc_hir::AssocItem { kind: vsc_hir::AssocItemKind::Fn(sig, _), .. })) => sig.span,
            _ => self.def_span(def),
        }
    }

    /// Whether `def` belongs to the crate being compiled, not to an extern
    /// crate (such as `core`) compiled along with it.
    pub fn is_local_crate_def(self, def: LocalDefId) -> bool {
        let mut cur = Some(def);
        while let Some(d) = cur {
            if self.hir_crate.extern_roots.contains(&d) {
                return false;
            }
            cur = self.defs[d].parent;
        }
        true
    }

    /// The name of the crate `def` belongs to: this crate or one of the
    /// extern crates compiled along with it.
    pub fn crate_name_of(self, def: LocalDefId) -> Symbol {
        self.extern_root_of(def).map_or(self.crate_name, |root| self.defs[root].name)
    }

    /// The root package of the extern crate `def` belongs to, or `None` for
    /// this crate's own. Names don't tell crates apart: a program may have
    /// the name of the library it uses.
    pub fn extern_root_of(self, def: LocalDefId) -> Option<LocalDefId> {
        let mut cur = Some(def);
        while let Some(d) = cur {
            if self.hir_crate.extern_roots.contains(&d) {
                return Some(d);
            }
            cur = self.defs[d].parent;
        }
        None
    }

    /// Whether `def` comes from a dependency: core, alloc, std or an
    /// `--extern` crate, which vsc merges into the crate it compiles. Their
    /// item signatures are read as usual, but their bodies are checked when
    /// the dependency itself is compiled, not by every crate that uses it,
    /// as in Rust: the whole-crate checking passes skip them, and their MIR
    /// is built only if code generation needs it.
    pub fn is_dependency_def(self, def: LocalDefId) -> bool {
        let deps = self.gcx.dependency_defs.get_or_init(|| {
            // A definition belongs to a dependency when one of its ancestors
            // is the root package of an extern crate (`hir::Crate::
            // extern_roots`); everything else is the crate being compiled.
            let n = self.gcx.defs.len();
            let mut memo: Vec<Option<bool>> = vec![None; n];
            for &root in &self.gcx.hir_crate.extern_roots {
                memo[root.index()] = Some(true);
            }
            let mut chain = Vec::new();
            for start in 0..n {
                let mut cur = start;
                let answer = loop {
                    if let Some(known) = memo[cur] {
                        break known;
                    }
                    match self.gcx.defs[<LocalDefId as Idx>::new(cur)].parent {
                        Some(p) => {
                            chain.push(cur);
                            cur = p.index();
                        }
                        None => {
                            memo[cur] = Some(false);
                            break false;
                        }
                    }
                };
                memo[start] = Some(answer);
                for i in chain.drain(..) {
                    memo[i] = Some(answer);
                }
            }
            memo.into_iter().map(|m| m.unwrap_or(false)).collect()
        });
        deps[def.index()]
    }

    /// Whether the whole-crate checking passes should check `def`'s body:
    /// everything in the crate being compiled, and with
    /// `-Z check-dependency-bodies` the dependencies' too.
    pub fn should_check_body(self, def: LocalDefId) -> bool {
        // Loaded definitions have no bodies to check: their crate checked
        // them when it was compiled.
        if self.loaded(def.to_def_id()).is_some() {
            return false;
        }
        self.options.unstable_opts.check_dependency_bodies || !self.is_dependency_def(def)
    }

    /// The MIR compile-time evaluation runs: as built, or for a definition
    /// loaded from metadata, as stored (optimized; the interpreter treats
    /// drops and storage markers as no-ops).
    pub fn mir_for_ctfe(self, def: DefId) -> &'tcx crate::mir::Body<'tcx> {
        if self.loaded(def).is_some() { self.optimized_mir(def) } else { self.mir_built(def) }
    }

    pub fn opt_parent(self, def: DefId) -> Option<DefId> {
        self.info(def).parent.map(LocalDefId::to_def_id)
    }

    #[track_caller]
    pub fn parent(self, def: DefId) -> DefId {
        self.opt_parent(def).unwrap_or_else(|| panic!("{def:?} has no parent"))
    }

    pub fn item_name(self, def: DefId) -> Symbol {
        self.info(def).name
    }

    pub fn hir_node(self, def: LocalDefId) -> Option<Node<'tcx>> {
        self.gcx.hir_nodes.get(&def).copied()
    }

    /// The body a definition owns: a function's, constant's, static's or
    /// anonymous constant's (function literals' bodies belong to their
    /// enclosing body's owner).
    pub fn body_owned_by(self, def: LocalDefId) -> Option<hir::BodyId> {
        match self.hir_node(def)? {
            Node::Item(i) => match &i.kind {
                hir::ItemKind::Fn { body, .. } | hir::ItemKind::Const(_, _, body) | hir::ItemKind::Static(_, _, body) => Some(*body),
                _ => None,
            },
            Node::AssocItem(a) => match &a.kind {
                hir::AssocItemKind::Fn(_, body) | hir::AssocItemKind::Const(_, body) => *body,
                hir::AssocItemKind::Type(..) => None,
            },
            Node::AnonConst(c) => Some(c.body),
            _ => None,
        }
    }

    /// The attributes on an item-like definition.
    pub fn owner_attrs(self, def: LocalDefId) -> &'tcx [vsc_ast::Attribute] {
        match self.gcx.hir_crate.owners.get(def).and_then(|o| o.as_ref()) {
            Some(o) => o.attrs.get(&hir::ItemLocalId::ZERO).map_or(&[], |v| v.as_slice()),
            None => &[],
        }
    }

    /// The path of a definition as Vertex writes it: `shapes.Circle`,
    /// `Status.Done`, `Task.New`.
    pub fn def_path_str(self, def: DefId) -> String {
        let info = self.info(def);
        let Some(parent) = info.parent else { return self.crate_name.to_string() };
        let name = info.name;
        if name == kw::Empty {
            return match info.kind {
                DefKind::Closure => format!("{}.{{function literal}}", self.def_path_str(parent.to_def_id())),
                DefKind::Coroutine => format!("{}.{{async}}", self.def_path_str(parent.to_def_id())),
                DefKind::OpaqueTy => format!("{}.{{opaque}}", self.def_path_str(parent.to_def_id())),
                DefKind::AnonConst | DefKind::InlineConst => "{constant}".to_string(),
                // A constructor is named by its struct or variant.
                _ => self.def_path_str(parent.to_def_id()),
            };
        }
        let pinfo = &self.gcx.defs[parent];
        let prefix = match pinfo.kind {
            _ if parent == CRATE_DEF_ID => None,
            DefKind::Impl { .. } => Some(self.impl_self_name(parent)),
            DefKind::ForeignMod => match pinfo.parent {
                Some(p) if p != CRATE_DEF_ID => Some(self.def_path_str(p.to_def_id())),
                _ => None,
            },
            _ => Some(self.def_path_str(parent.to_def_id())),
        };
        match prefix {
            Some(p) => format!("{p}.{name}"),
            None => name.to_string(),
        }
    }

    /// An impl's self type's name, from the HIR (asking for its type here
    /// could be a cycle).
    pub fn impl_self_name(self, imp: LocalDefId) -> String {
        if let Some(cs) = self.loaded(imp.to_def_id()) {
            return cs.impl_self_name(imp.to_def_id()).unwrap_or_else(|| "{implementation}".to_string());
        }
        if let Some(Node::Item(hir::Item { kind: hir::ItemKind::Impl(i), .. })) = self.hir_node(imp) {
            if let hir::TyKind::Path(hir::QPath::Resolved(None, p)) = &i.self_ty.kind {
                return p.segments.iter().map(|s| s.ident.to_string()).collect::<Vec<_>>().join(".");
            }
        }
        "{implementation}".to_string()
    }

    // -----------------------------------------------------------------------
    // Lang items
    // -----------------------------------------------------------------------

    pub fn lang_items(self) -> &'tcx LanguageItems {
        self.gcx.lang_items.get_or_init(|| {
            let mut items = (self.gcx.providers.lang_items)(self);
            if let Some(store) = self.gcx.cstore.get() {
                for (item, def) in store.lang_items() {
                    items.items.entry(item).or_insert(def);
                }
            }
            self.gcx.arena.lang_items.alloc(items)
        })
    }

    /// A lang item the code at `span` needs. A missing one is reported
    /// once.
    pub fn require_lang_item(self, item: LangItem, span: Span) -> Option<DefId> {
        if let Some(d) = self.lang_items().get(item) {
            return Some(d);
        }
        if !self.gcx.missing_lang_items.borrow_mut().insert(item) {
            return None;
        }
        if matches!(item, LangItem::AnyError | LangItem::AnyErrorMessage) {
            self.dcx()
                .struct_span_err(span, "a plain `error` needs the standard library")
                .with_help("without it, name the type of the error: `error<E>`")
                .emit();
        } else {
            self.dcx()
                .struct_span_err(span, format!("requires the `{}` lang item", item.name()))
                .with_note(format!(
                    "the standard library defines it; until vsc can build `library/`, a module can define it with `@lang(\"{}\")` on a {}",
                    item.name(),
                    item.target()
                ))
                .emit();
        }
        None
    }

    pub fn is_lang_item(self, def: DefId, item: LangItem) -> bool {
        self.lang_items().get(item) == Some(def)
    }

    /// Whether calling `def` starts a panic: `core`'s panic entry points
    /// and everything else in `core/panicking`. On a GPU a panic ends the
    /// thread (a trap), so device code never calls these, and doesn't
    /// reach the panic handler's formatting and I/O.
    pub fn is_panic_entry(self, def: DefId) -> bool {
        let items = [LangItem::Panic, LangItem::PanicFmt, LangItem::AssertFailed, LangItem::PanicBoundsCheck];
        if items.iter().any(|&i| self.is_lang_item(def, i)) {
            return true;
        }
        let mut cur = self.opt_parent(def);
        while let Some(p) = cur {
            if self.def_kind(p) == DefKind::Mod {
                return self.item_name(p).as_str() == "panicking"
                    && p.as_local().is_some_and(|l| self.is_dependency_def(l))
                    && self.opt_parent(p).is_some_and(|core| self.item_name(core) == vsc_span::sym::core);
            }
            cur = self.opt_parent(p);
        }
        false
    }

    // -----------------------------------------------------------------------
    // Queries
    // -----------------------------------------------------------------------

    fn report_cycle(self, what: &str, def: DefId) {
        self.dcx()
            .struct_span_err(self.def_span(def), format!("cycle detected when computing {what} `{}`", self.def_path_str(def)))
            .with_code(ErrCode(391))
            .emit();
    }

    pub fn generics_of(self, def: DefId) -> &'tcx Generics {
        self.caches.generics_of.get(
            def,
            || self.gcx.arena.generics.alloc(match self.loaded(def) { Some(cs) => cs.generics_of(self, def), None => (self.providers.generics_of)(self, def) }),
            || {
                self.report_cycle("the generics of", def);
                self.gcx.arena.generics.alloc(Generics {
                    parent: None,
                    parent_count: 0,
                    own_params: Vec::new(),
                    param_def_id_to_index: FxHashMap::default(),
                    has_self: false,
                })
            },
        )
    }

    pub fn type_of(self, def: DefId) -> Ty<'tcx> {
        self.caches.type_of.get(
            def,
            || match self.loaded(def) { Some(cs) => cs.type_of(self, def), None => (self.providers.type_of)(self, def) },
            || {
                self.report_cycle("the type of", def);
                self.types.error
            },
        )
    }

    pub fn fn_sig(self, def: DefId) -> PolyFnSig<'tcx> {
        self.caches.fn_sig.get(
            def,
            || match self.loaded(def) { Some(cs) => cs.fn_sig(self, def), None => (self.providers.fn_sig)(self, def) },
            || {
                self.report_cycle("the signature of", def);
                let io = self.mk_type_list(&[self.types.error]);
                Binder::dummy(FnSig { inputs_and_output: io, c_variadic: false, safety: Safety::Safe, abi: None })
            },
        )
    }

    pub fn predicates_of(self, def: DefId) -> GenericPredicates<'tcx> {
        self.caches.predicates_of.get(
            def,
            || match self.loaded(def) { Some(cs) => cs.predicates_of(self, def), None => (self.providers.predicates_of)(self, def) },
            || {
                self.report_cycle("the predicates of", def);
                GenericPredicates { parent: None, predicates: &[] }
            },
        )
    }

    pub fn adt_def(self, def: DefId) -> AdtDef<'tcx> {
        self.caches.adt_def.get(
            def,
            || AdtDef(self.gcx.arena.adt_defs.alloc(match self.loaded(def) { Some(cs) => cs.adt_def(self, def), None => (self.providers.adt_def)(self, def) })),
            || unreachable!("an ADT's definition doesn't depend on itself"),
        )
    }

    pub fn impl_trait_ref(self, def: DefId) -> Option<TraitRef<'tcx>> {
        self.caches.impl_trait_ref.get(
            def,
            || match self.loaded(def) { Some(cs) => cs.impl_trait_ref(self, def), None => (self.providers.impl_trait_ref)(self, def) },
            || {
                self.report_cycle("the trait implemented by", def);
                None
            },
        )
    }

    /// The types in a body (a function's, constant's or static's), after
    /// inference. A function literal's are its enclosing body's.
    pub fn typeck(self, def: DefId) -> &'tcx TypeckResults<'tcx> {
        let root = self.typeck_root_def_id(def);
        self.caches.typeck.get(
            root,
            || self.gcx.arena.typeck_results.alloc((self.providers.typeck)(self, root)),
            || {
                self.report_cycle("the types in", root);
                self.gcx.arena.typeck_results.alloc(TypeckResults::new(root.expect_local()))
            },
        )
    }

    /// A body as THIR. Function literals have their own.
    pub fn thir_body(self, def: DefId) -> &'tcx crate::thir::Thir<'tcx> {
        self.caches.thir_body.get(
            def,
            || self.gcx.arena.thir.alloc((self.providers.thir_body)(self, def)),
            || unreachable!("building THIR doesn't depend on THIR"),
        )
    }

    /// A body's MIR, as built from THIR.
    pub fn alloc_mir(self, body: crate::mir::Body<'tcx>) -> &'tcx crate::mir::Body<'tcx> {
        self.gcx.arena.mir.alloc(body)
    }

    pub fn mir_built(self, def: DefId) -> &'tcx crate::mir::Body<'tcx> {
        self.caches.mir_built.get(
            def,
            || self.gcx.arena.mir.alloc((self.providers.mir_built)(self, def)),
            || unreachable!("building MIR doesn't depend on itself"),
        )
    }

    pub fn mir_borrowck(self, def: DefId) {
        self.caches.mir_borrowck.get(def, || (self.providers.mir_borrowck)(self, def), || ());
    }

    pub fn optimized_mir(self, def: DefId) -> &'tcx crate::mir::Body<'tcx> {
        self.caches.optimized_mir.get(
            def,
            || self.gcx.arena.mir.alloc(match self.loaded(def) { Some(cs) => cs.optimized_mir(self, def), None => (self.providers.optimized_mir)(self, def) }),
            || panic!("cycle computing optimized_mir({def:?})"),
        )
    }

    pub fn closure_upvars(self, def: DefId) -> &'tcx [Ty<'tcx>] {
        self.caches.closure_upvars.get(def, || match self.loaded(def) { Some(cs) => cs.closure_upvars(self, def), None => (self.providers.closure_upvars)(self, def) }, || &[])
    }

    pub fn coroutine_layout(self, def: DefId) -> &'tcx crate::mir::CoroutineLayout<'tcx> {
        self.caches.coroutine_layout.get(
            def,
            || self.gcx.arena.coroutine_layouts.alloc(match self.loaded(def) { Some(cs) => cs.coroutine_layout(self, def), None => (self.providers.coroutine_layout)(self, def) }),
            || self.gcx.arena.coroutine_layouts.alloc(crate::mir::CoroutineLayout::default()),
        )
    }

    pub fn item_bounds(self, def: DefId) -> GenericPredicates<'tcx> {
        self.caches.item_bounds.get(
            def,
            || match self.loaded(def) { Some(cs) => cs.item_bounds(self, def), None => (self.providers.item_bounds)(self, def) },
            || GenericPredicates { parent: None, predicates: &[] },
        )
    }

    /// Looks up the concrete hidden type inferred for an opaque `impl Trait` / `async func` return type.
    /// Whether a closure is `Fn`, `FnMut` or `FnOnce`: from type checking
    /// its body, or from its crate's metadata.
    pub fn closure_kind(self, closure: DefId) -> crate::ty::ClosureKind {
        if let Some(cs) = self.loaded(closure) {
            return cs.closure_kind(closure);
        }
        self.typeck(closure)
            .closure_kinds
            .get(&closure.expect_local())
            .copied()
            .unwrap_or(crate::ty::ClosureKind::Fn)
    }

    pub fn opaque_hidden_ty(self, opaque_def: DefId) -> Option<Ty<'tcx>> {
        if let Some(cs) = self.loaded(opaque_def) {
            return cs.opaque_hidden_ty(self, opaque_def);
        }
        let local = opaque_def.as_local()?;
        let parent = self.opt_parent(opaque_def)?;
        let root = self.typeck_root_def_id(parent);
        if self.body_owned_by(root.as_local()?).is_none() {
            return None;
        }
        self.typeck(root).concrete_opaque_types.get(&local).copied()
    }

    /// Recursively replaces `TyKind::Opaque(def, args)` with its concrete hidden type.
    pub fn reveal_opaque(self, ty: Ty<'tcx>) -> Ty<'tcx> {
        struct Reveal<'tcx> {
            tcx: TyCtxt<'tcx>,
            depth: u32,
        }
        impl<'tcx> super::fold::TypeFolder<'tcx> for Reveal<'tcx> {
            fn tcx(&self) -> TyCtxt<'tcx> {
                self.tcx
            }
            fn fold_ty(&mut self, ty: Ty<'tcx>) -> Ty<'tcx> {
                if self.depth > 32 {
                    return ty;
                }
                if let TyKind::Opaque(def, args) = *ty.kind() {
                    // An `async func` called through `dyn Trait` returns
                    // its future boxed (see `async_trait_future`).
                    if let Some(GenericArg::Type(self_ty)) = args.first()
                        && let TyKind::Dynamic(preds, _) = *self_ty.kind()
                        && self.tcx.async_trait_future(def).is_some()
                    {
                        let send = self.tcx.lang_items().get(LangItem::Send);
                        let send = preds.iter().any(|p| matches!(p, ExistentialPredicate::Trait { def_id, .. } if Some(*def_id) == send));
                        if let Some(boxed) = self.tcx.boxed_future_ty(def, args, send) {
                            self.depth += 1;
                            let out = self.fold_ty(boxed);
                            self.depth -= 1;
                            return out;
                        }
                    }
                    if let Some(parent_fn) = self.tcx.opt_parent(def)
                        && self.tcx.opt_parent(parent_fn).is_some_and(|p| self.tcx.def_kind(p) == DefKind::Trait)
                        && let Some(inst) = super::Instance::try_resolve(self.tcx, parent_fn, args)
                        && let super::InstanceKind::Item(impl_fn) = inst.def
                        && impl_fn != parent_fn
                    {
                        let impl_ret = self.tcx.erase_regions(
                            self.tcx.instantiate(
                                self.tcx.fn_sig(impl_fn).skip_binder().output(),
                                inst.args,
                            ),
                        );
                        self.depth += 1;
                        let out = self.fold_ty(impl_ret);
                        self.depth -= 1;
                        return out;
                    }
                    if let Some(hidden) = self.tcx.opaque_hidden_ty(def) {
                        let inst = self.tcx.erase_regions(self.tcx.instantiate(hidden, args));
                        self.depth += 1;
                        let out = self.fold_ty(inst);
                        self.depth -= 1;
                        return out;
                    }
                }
                super::fold::super_fold_ty(self, ty)
            }
        }
        use super::fold::TypeFolder;
        Reveal { tcx: self, depth: 0 }.fold_ty(ty)
    }

    /// For the return type of an `async func` declared in a trait, the
    /// trait method; `None` for any other opaque type. Such methods can be
    /// called through `dyn`.
    pub fn async_trait_future(self, opaque: DefId) -> Option<DefId> {
        let method = self.opt_parent(opaque)?;
        if !self.opt_parent(method).is_some_and(|p| self.def_kind(p) == DefKind::Trait) {
            return None;
        }
        if !matches!(*self.fn_sig(method).skip_binder().output().kind(), TyKind::Opaque(d, _) if d == opaque) {
            return None;
        }
        let output = self.lang_items().get(LangItem::FutureOutput)?;
        self.item_bounds(opaque)
            .predicates
            .iter()
            .any(|(c, _)| matches!(c, Clause::Projection(a, _) if a.def_id == output))
            .then_some(method)
    }

    /// Is `def` a pointer that unsizes like `Box` (`Box<T>` to `Box<dyn
    /// Trait>`, `Box<[T; N]>` to `Box<[T]>`)? Each holds a `*mut T` to the
    /// value, which turns into a fat pointer.
    pub fn is_unsizing_pointer(self, def: DefId) -> bool {
        self.is_lang_item(def, LangItem::OwnedBox)
            || self.is_lang_item(def, LangItem::Arc)
            || self.is_lang_item(def, LangItem::Rc)
    }

    /// `Pin<Box<dyn Future<Output = T>>>` (with `+ Send` if `send`), the
    /// future an async trait method returns through `dyn`, where `T` is the
    /// output the opaque `opaque` (instantiated with `args`) declares.
    pub fn boxed_future_ty(self, opaque: DefId, args: GenericArgsRef<'tcx>, send: bool) -> Option<Ty<'tcx>> {
        let li = self.lang_items();
        let (future, output) = (li.get(LangItem::Future)?, li.get(LangItem::FutureOutput)?);
        let (pin, owned_box) = (li.get(LangItem::Pin)?, li.get(LangItem::OwnedBox)?);
        let out = self.item_bounds(opaque).predicates.iter().find_map(|(c, _)| match c {
            Clause::Projection(a, t) if a.def_id == output => Some(*t),
            _ => None,
        })?;
        let out = self.erase_regions(self.instantiate(out, args));
        let mut preds = vec![
            ExistentialPredicate::Trait { def_id: future, args: self.mk_args(&[]) },
            ExistentialPredicate::Projection { def_id: output, args: self.mk_args(&[]), term: out },
        ];
        if send {
            preds.push(ExistentialPredicate::Trait { def_id: li.get(LangItem::Send)?, args: self.mk_args(&[]) });
        }
        let dyn_future = self.mk_ty(TyKind::Dynamic(self.mk_existentials(&preds), self.regions.re_erased));
        let boxed = self.mk_adt(self.adt_def(owned_box), self.mk_args(&[GenericArg::Type(dyn_future)]));
        Some(self.mk_adt(self.adt_def(pin), self.mk_args(&[GenericArg::Type(boxed)])))
    }

    pub fn repr_options(self, def: DefId) -> vsc_abi::ReprOptions {
        self.caches.repr_options.get(
            def,
            || match self.loaded(def) { Some(cs) => cs.repr_options(self, def), None => (self.providers.repr_options)(self, def) },
            vsc_abi::ReprOptions::default,
        )
    }

    pub fn adt_destructor(self, def: DefId) -> Option<DefId> {
        self.caches.adt_destructor.get(def, || match self.loaded(def) { Some(cs) => cs.adt_destructor(self, def), None => (self.providers.adt_destructor)(self, def) }, || None)
    }

    /// Walks through structs' last fields to find the dynamically-sized tail
    /// (rustc's `TyCtxt::struct_tail_for_codegen`), e.g. `RawValue { json: Str }` -> `Str`.
    pub fn struct_tail_for_codegen(self, mut ty: Ty<'tcx>) -> Ty<'tcx> {
        loop {
            match *ty.kind() {
                TyKind::Adt(adt, args)
                    if adt.kind() == crate::ty::AdtKind::Struct
                        && !self.is_lang_item(adt.did(), LangItem::Class)
                        && !self.is_lang_item(adt.did(), LangItem::Func) =>
                {
                    let Some(last) = adt.non_enum_variant().fields.last() else { break };
                    ty = self.erase_regions(last.ty(self, args));
                }
                TyKind::Tuple(tys) if !tys.is_empty() => {
                    ty = *tys.last().unwrap();
                }
                _ => break,
            }
        }
        ty
    }

    pub fn layout_of(
        self,
        ty: Ty<'tcx>,
    ) -> Result<crate::ty::TyAndLayout<'tcx>, crate::ty::layout::LayoutError<'tcx>> {
        self.caches.layout_of.get(
            ty,
            || (self.providers.layout_of)(self, ty),
            || Err(crate::ty::layout::LayoutError::Unknown(ty)),
        )
    }

    pub fn fn_abi_of_fn_ptr(
        self,
        key: (PolyFnSig<'tcx>, &'tcx [Ty<'tcx>]),
    ) -> Result<
        &'tcx crate::ty::layout::FnAbi<'tcx, Ty<'tcx>>,
        crate::ty::layout::FnAbiError<'tcx>,
    > {
        self.caches.fn_abi_of_fn_ptr.get(
            key,
            || (self.providers.fn_abi_of_fn_ptr)(self, key),
            || Err(crate::ty::layout::FnAbiError::Layout(crate::ty::layout::LayoutError::Unknown(
                self.types.error,
            ))),
        )
    }

    pub fn fn_abi_of_instance(
        self,
        key: (crate::ty::Instance<'tcx>, &'tcx [Ty<'tcx>]),
    ) -> Result<
        &'tcx crate::ty::layout::FnAbi<'tcx, Ty<'tcx>>,
        crate::ty::layout::FnAbiError<'tcx>,
    > {
        self.caches.fn_abi_of_instance.get(
            key,
            || (self.providers.fn_abi_of_instance)(self, key),
            || Err(crate::ty::layout::FnAbiError::Layout(crate::ty::layout::LayoutError::Unknown(
                self.types.error,
            ))),
        )
    }

    pub fn resolve_instance_raw(
        self,
        key: (DefId, GenericArgsRef<'tcx>),
    ) -> Option<crate::ty::Instance<'tcx>> {
        self.caches.resolve_instance_raw.get(
            key,
            || (self.providers.resolve_instance_raw)(self, key),
            || None,
        )
    }

    pub fn needs_drop_raw(self, ty: Ty<'tcx>) -> bool {
        self.caches.needs_drop_raw.get(ty, || (self.providers.needs_drop_raw)(self, ty), || false)
    }

    pub fn codegen_fn_attrs(
        self,
        def: DefId,
    ) -> &'tcx crate::middle::codegen_fn_attrs::CodegenFnAttrs {
        self.caches.codegen_fn_attrs.get(
            def,
            || self.gcx.arena.codegen_fn_attrs.alloc(match self.loaded(def) { Some(cs) => cs.codegen_fn_attrs(self, def), None => (self.providers.codegen_fn_attrs)(self, def) }),
            || self.gcx.arena.codegen_fn_attrs.alloc(Default::default()),
        )
    }

    pub fn symbol_name(self, instance: crate::ty::Instance<'tcx>) -> crate::ty::SymbolName<'tcx> {
        self.caches.symbol_name.get(
            instance,
            || (self.providers.symbol_name)(self, instance),
            || crate::ty::SymbolName::new(self, "cycle_symbol"),
        )
    }

    pub fn entry_fn(self, _: ()) -> Option<(DefId, crate::ty::EntryFnType)> {
        self.caches.entry_fn.get((), || (self.providers.entry_fn)(self, ()), || None)
    }

    /// Whether the entry function is an `async func main`.
    pub fn entry_is_async(self) -> bool {
        let Some((entry, _)) = self.entry_fn(()) else { return false };
        entry.as_local().is_some_and(|local| {
            matches!(
                self.hir_node(local),
                Some(crate::hir::map::Node::Item(vsc_hir::Item { kind: vsc_hir::ItemKind::Fn { sig, .. }, .. })) if sig.header.is_async
            )
        })
    }

    /// Returns `Some(n)` if `main` carries a valid `@runtime(threads = n)` attribute.
    pub fn entry_runtime_threads(self) -> Option<u64> {
        let (entry, _) = self.entry_fn(())?;
        let local = entry.as_local()?;
        for attr in self.owner_attrs(local) {
            if let Ok(Some(n)) = attr.parse_runtime_threads() {
                return Some(n);
            }
        }
        None
    }

    /// Returns `true` if `@allow(lint)` appears on `def_id` or any enclosing item/module/crate.
    pub fn is_lint_allowed(self, def_id: DefId, lint: Symbol) -> bool {
        let mut cur = Some(def_id);
        while let Some(d) = cur {
            if let Some(local) = d.as_local()
                && vsc_ast::Attribute::is_lint_allowed(self.owner_attrs(local), lint)
            {
                return true;
            }
            cur = self.opt_parent(d);
        }
        false
    }

    /// The std function `main` runs under (Rust's `lang_start`):
    /// `langStart<T>` with `T` the type `main` returns, `langStartAsync<F>`
    /// with `F` the future of an `async func main`, or `langStartAsyncThreads<F>`
    /// when `@runtime(threads = N)` is set on `async func main`.
    /// `None` without std, or for a `main` that takes arguments.
    pub fn entry_start_instance(self) -> Option<crate::ty::Instance<'tcx>> {
        use crate::ty::{EntryFnType, GenericArg, Instance};
        let (entry, kind) = self.entry_fn(())?;
        if !matches!(kind, EntryFnType::Main { .. }) || !self.fn_sig(entry).skip_binder().inputs().is_empty() {
            return None;
        }
        let item = if self.entry_is_async() {
            if self.entry_runtime_threads().is_some() {
                vsc_hir::LangItem::StartAsyncThreads
            } else {
                vsc_hir::LangItem::StartAsync
            }
        } else {
            vsc_hir::LangItem::Start
        };
        let start = self.lang_items().get(item)?;
        if self.generics_of(start).count() != 1 {
            return None;
        }
        let ret = self.erase_regions(self.fn_sig(entry).skip_binder().output());
        let ret = if self.entry_is_async() { self.reveal_opaque(ret) } else { ret };
        let args = self.mk_args(&[GenericArg::Type(ret)]);
        Some(Instance::try_resolve(self, start, args).unwrap_or_else(|| Instance::new_raw(start, args)))
    }

    pub fn collect_and_partition_mono_items(
        self,
        _: (),
    ) -> &'tcx [crate::mono::CodegenUnit<'tcx>] {
        self.caches.collect_and_partition_mono_items.get(
            (),
            || (self.providers.collect_and_partition_mono_items)(self, ()),
            || &[],
        )
    }

    pub fn alloc_layout(
        self,
        data: vsc_abi::LayoutData<vsc_abi::FieldIdx, vsc_abi::VariantIdx>,
    ) -> vsc_abi::Layout<'tcx> {
        vsc_abi::Layout(self.gcx.arena.layouts.alloc(data))
    }

    pub fn alloc_fn_abi(
        self,
        abi: crate::ty::layout::FnAbi<'tcx, Ty<'tcx>>,
    ) -> &'tcx crate::ty::layout::FnAbi<'tcx, Ty<'tcx>> {
        self.gcx.arena.fn_abis.alloc(abi)
    }

    pub fn alloc_codegen_units(
        self,
        units: Vec<crate::mono::CodegenUnit<'tcx>>,
    ) -> &'tcx [crate::mono::CodegenUnit<'tcx>] {
        self.gcx.arena.codegen_units.alloc(units).as_slice()
    }

    pub fn alloc_str(self, s: &str) -> &'tcx str {
        self.gcx.arena.strings.alloc(s.to_owned()).as_str()
    }

    pub fn alloc_bytes(self, bytes: Vec<u8>) -> &'tcx [u8] {
        self.gcx.arena.bytes.alloc(bytes).as_slice()
    }

    /// The body a function literal or inline constant is type checked with.
    pub fn typeck_root_def_id(self, mut def: DefId) -> DefId {
        while matches!(self.def_kind(def), DefKind::Closure | DefKind::Coroutine | DefKind::InlineConst) {
            def = self.parent(def);
        }
        def
    }

    /// The associated items of a trait or impl, in order.
    pub fn associated_items(self, def: DefId) -> &'tcx [AssocItem] {
        self.caches.associated_items.get(
            def,
            || self.gcx.arena.assoc_items.alloc(match self.loaded(def) { Some(cs) => cs.associated_items(self, def), None => (self.providers.associated_items)(self, def) }).as_slice(),
            || &[],
        )
    }
}

fn intern_ty<'tcx>(arena: &'tcx Arena<'tcx>, interners: &Interners<'tcx>, kind: TyKind<'tcx>) -> Ty<'tcx> {
    if let Some(&k) = interners.ty.borrow().get(&kind) {
        return Ty(k);
    }
    let k = &*arena.ty_kinds.alloc(kind);
    interners.ty.borrow_mut().insert(k);
    Ty(k)
}

fn intern_region<'tcx>(arena: &'tcx Arena<'tcx>, interners: &Interners<'tcx>, kind: RegionKind) -> Region<'tcx> {
    if let Some(&k) = interners.region.borrow().get(&kind) {
        return Region(k);
    }
    let k = &*arena.region_kinds.alloc(kind);
    interners.region.borrow_mut().insert(k);
    Region(k)
}

fn intern_slice<'tcx, T: Copy + Eq + std::hash::Hash>(
    set: &RefCell<FxHashSet<&'tcx [T]>>,
    arena: &'tcx vsc_arena::TypedArena<T>,
    items: &[T],
) -> &'tcx [T] {
    if items.is_empty() {
        return &[];
    }
    if let Some(&s) = set.borrow().get(items) {
        return s;
    }
    let s = &*arena.alloc_from_iter(items.iter().copied());
    set.borrow_mut().insert(s);
    s
}
