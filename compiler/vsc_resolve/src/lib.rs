//! Name resolution (rustc's `rustc_resolve`).
//!
//! 1. `def_collector`: a `LocalDefId` for every definition.
//! 2. `build_reduced_graph`: each package's, enum's and trait's names.
//! 3. `imports`: each file's imports (exception 1: imports belong to their
//!    file, as in Go).
//! 4. `late`: every name in signatures and bodies.
//!
//! Exception 7 is handled in `late`: a path `a.b.c` resolves as far as it
//! names packages, enums and traits; whatever is left (fields, methods,
//! associated items) is recorded as unresolved segments of a `PartialRes`.
//! Exception 13 is handled there too: `[a]` names a lifetime parameter or a
//! function parameter.

mod build_reduced_graph;
mod def_collector;
mod diagnostics;
pub mod dump;
mod ident;
mod imports;
mod late;
mod loaded;

#[cfg(test)]
mod tests;

use vsc_ast::{Crate, NodeId};
use vsc_data_structures::{FxHashMap, FxHashSet, FxIndexMap};
use vsc_hir::def::{DefKind, Namespace, LifetimeRes, PartialRes, Res};
use vsc_index::IndexVec;
use vsc_session::ParseSess;
use vsc_span::def_id::{CRATE_DEF_ID, LocalDefId};
use vsc_span::{Span, Symbol};

pub use loaded::{LoadedCrate, LoadedDef, LoadedModule, slot_def_id};

/// Who can see a name (rustc's `ty::Visibility`). Exception 6: `public` is
/// `Public`, `internal` is `Restricted(crate root)`, and nothing written is
/// `Restricted(the item's package)`.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Visibility {
    Public,
    Restricted(LocalDefId),
}

/// One definition.
#[derive(Clone, Debug)]
pub struct DefData {
    pub kind: DefKind,
    pub parent: Option<LocalDefId>,
    pub name: Option<Symbol>,
    pub span: Span,
    pub node_id: NodeId,
}

/// A name in a scope, and what it means.
#[derive(Clone, Copy, Debug)]
pub struct Binding {
    pub res: Res,
    pub vis: Visibility,
    pub span: Span,
}

/// A package (with its files' imports), an enum (with its variants) or a
/// trait (with its associated items).
pub struct ModuleData {
    pub kind: DefKind,
    pub name: Symbol,
    /// For a package, its parent package; for an enum or trait, its package.
    pub parent: Option<LocalDefId>,
    pub bindings: FxIndexMap<(Symbol, Namespace), Binding>,
    /// Child packages by folder name. They're reached through imports.
    pub children: FxHashMap<Symbol, LocalDefId>,
    /// Each file's imports (packages only).
    pub files: Vec<FileScope>,
}

#[derive(Default)]
pub struct FileScope {
    /// (bound name, namespace) → what it names (or `Res::Err` if the import failed).
    pub imports: FxIndexMap<(Symbol, Namespace), (Res, Span)>,
}

/// What resolution found, for lowering and later passes.
pub struct ResolverOutputs {
    pub defs: IndexVec<LocalDefId, DefData>,
    pub node_id_to_def_id: FxHashMap<NodeId, LocalDefId>,
    /// For every resolved path: keyed by the id of the expression, type or
    /// pattern holding it.
    pub partial_res_map: FxHashMap<NodeId, PartialRes>,
    /// For every lifetime name (`a` in `&[a] T`), keyed by the item it's in
    /// and its span (a macro can paste one name into several items). This also
    /// covers generic arguments that turned out to be lifetimes (`Lines<[doc]>`,
    /// `Highlight<src>`).
    pub lifetime_res_map: FxHashMap<(LocalDefId, Span), LifetimeRes>,
    /// `break`/`continue` expression → the loop or block its label names.
    pub label_res_map: FxHashMap<NodeId, NodeId>,
    /// A flat receiver impl → the parameters its receiver type introduces
    /// (exception 8), with their kinds now known.
    pub flat_receiver_params: FxHashMap<NodeId, Vec<LocalDefId>>,
    /// For `async func` items/methods: `NodeId` → `(opaque_ty_def_id, coroutine_def_id)`.
    pub async_fn_defs: FxHashMap<NodeId, (LocalDefId, Option<LocalDefId>)>,
    /// For `async func(...) { … }` literals: closure `NodeId` → the coroutine
    /// its body returns.
    pub async_closure_coros: FxHashMap<NodeId, LocalDefId>,
    pub visibilities: FxHashMap<LocalDefId, Visibility>,
    pub crate_name: Symbol,
    /// Packages, enums and traits with their names, for writing metadata.
    pub modules: FxHashMap<LocalDefId, ModuleData>,
    /// Generic parameters of types and traits, for flat receivers.
    pub generics_of: FxHashMap<LocalDefId, Vec<(Symbol, DefKind)>>,
    /// The root of each crate loaded from metadata, in the order given:
    /// its definitions are numbered from there.
    pub loaded_roots: Vec<LocalDefId>,
    /// The package and file each `macro` is defined in, by the span of its
    /// name: what's private there can be used from its output.
    pub macro_homes: FxHashMap<Span, (LocalDefId, usize)>,
    /// This crate's macros that others can use, for writing metadata: each
    /// with its package and file.
    pub macros: Vec<(LocalDefId, usize, vsc_ast::LoadedMacro)>,
    /// Macros re-exported by this crate via `public import` / `internal import`.
    pub macro_reexports: Vec<vsc_ast::MacroReexport>,
}

impl ResolverOutputs {
    /// The package that the code at `span`, found in `package`, was written
    /// in: a macro's own, for what comes from its body.
    pub fn written_in(&self, span: Span, package: LocalDefId) -> LocalDefId {
        written_in(&self.macro_homes, span, package)
    }
}

fn written_in(homes: &FxHashMap<Span, (LocalDefId, usize)>, span: Span, package: LocalDefId) -> LocalDefId {
    match span.ctxt().for_items().outer() {
        Some((expn, _)) => homes.get(&expn.def_site).map_or(package, |h| h.0),
        None => package,
    }
}

pub(crate) struct Resolver<'a> {
    psess: &'a ParseSess,
    crate_name: Symbol,
    defs: IndexVec<LocalDefId, DefData>,
    node_id_to_def_id: FxHashMap<NodeId, LocalDefId>,
    async_fn_defs: FxHashMap<NodeId, (LocalDefId, Option<LocalDefId>)>,
    async_closure_coros: FxHashMap<NodeId, LocalDefId>,
    modules: FxHashMap<LocalDefId, ModuleData>,
    /// Item node → (its package, its file index in the package).
    item_file: FxHashMap<NodeId, (LocalDefId, usize)>,
    /// Generic parameters of types and traits, for flat receivers: name, kind.
    generics_of: FxHashMap<LocalDefId, Vec<(Symbol, DefKind)>>,
    visibilities: FxHashMap<LocalDefId, Visibility>,
    partial_res_map: FxHashMap<NodeId, PartialRes>,
    lifetime_res_map: FxHashMap<(LocalDefId, Span), LifetimeRes>,
    label_res_map: FxHashMap<NodeId, NodeId>,
    flat_receiver_params: FxHashMap<NodeId, Vec<LocalDefId>>,
    /// Loaded external crates by crate name → their root package `LocalDefId`.
    extern_crates: FxHashMap<Symbol, LocalDefId>,
    /// Crates already reported as missing, to report each once.
    missing_crates: FxHashSet<Symbol>,
    /// The standard library's `prelude` package, whose names every file can
    /// use without an import.
    prelude: Option<LocalDefId>,
    loaded_roots: Vec<LocalDefId>,
    macro_homes: FxHashMap<Span, (LocalDefId, usize)>,
    macros: Vec<(LocalDefId, usize, vsc_ast::LoadedMacro)>,
    /// `(package_path, name)` of every macro re-exported by this crate or a
    /// loaded crate: `import { name } from "pkg"` succeeds even if no type or
    /// value of that name exists in `pkg`.
    reexported_macros: FxHashSet<(String, Symbol)>,
}

impl<'a> Resolver<'a> {
    fn new(psess: &'a ParseSess, crate_name: Symbol) -> Resolver<'a> {
        Resolver {
            psess,
            crate_name,
            defs: IndexVec::new(),
            node_id_to_def_id: FxHashMap::default(),
            async_fn_defs: FxHashMap::default(),
            async_closure_coros: FxHashMap::default(),
            modules: FxHashMap::default(),
            item_file: FxHashMap::default(),
            generics_of: FxHashMap::default(),
            visibilities: FxHashMap::default(),
            partial_res_map: FxHashMap::default(),
            lifetime_res_map: FxHashMap::default(),
            label_res_map: FxHashMap::default(),
            flat_receiver_params: FxHashMap::default(),
            extern_crates: FxHashMap::default(),
            missing_crates: FxHashSet::default(),
            prelude: None,
            loaded_roots: Vec::new(),
            macro_homes: FxHashMap::default(),
            macros: Vec::new(),
            reexported_macros: FxHashSet::default(),
        }
    }

    pub(crate) fn package_path(&self, mut module: LocalDefId) -> String {
        let mut parts = Vec::new();
        loop {
            let m = &self.modules[&module];
            let name = if module == CRATE_DEF_ID { self.crate_name } else { m.name };
            parts.push(name.as_str().to_string());
            match m.parent {
                Some(p) => module = p,
                None => break,
            }
        }
        parts.reverse();
        parts.join("/")
    }

    pub(crate) fn dcx(&self) -> &'a vsc_errors::DiagCtxt {
        &self.psess.dcx
    }

    pub(crate) fn create_def(
        &mut self,
        parent: Option<LocalDefId>,
        node_id: NodeId,
        name: Option<Symbol>,
        kind: DefKind,
        span: Span,
    ) -> LocalDefId {
        let id = self.defs.push(DefData { kind, parent, name, span, node_id });
        if node_id != vsc_ast::DUMMY_NODE_ID {
            self.node_id_to_def_id.insert(node_id, id);
        }
        id
    }

    pub(crate) fn local_def_id(&self, node: NodeId) -> LocalDefId {
        self.node_id_to_def_id[&node]
    }

    /// Is `module` (a package) `ancestor` or inside it?
    pub(crate) fn is_descendant_of(&self, mut module: LocalDefId, ancestor: LocalDefId) -> bool {
        loop {
            if module == ancestor {
                return true;
            }
            match self.modules.get(&module).and_then(|m| m.parent) {
                Some(p) => module = p,
                None => return false,
            }
        }
    }

    pub(crate) fn is_accessible_from(&self, vis: Visibility, from_package: LocalDefId) -> bool {
        match vis {
            Visibility::Public => true,
            Visibility::Restricted(m) => self.is_descendant_of(from_package, m),
        }
    }
}

/// Resolves every name in the crate. Errors are reported to the session.
pub fn resolve_crate(psess: &ParseSess, krate: &Crate) -> ResolverOutputs {
    resolve_crate_with(psess, krate, &[])
}

/// Resolves every name in the crate, with dependencies loaded from
/// metadata as well as those parsed with it. `loaded` is in dependency
/// order: each crate after the ones it depends on.
pub fn resolve_crate_with(psess: &ParseSess, krate: &Crate, loaded: &[LoadedCrate]) -> ResolverOutputs {
    let mut r = Resolver::new(psess, krate.root.name.name);
    for re in &krate.macro_reexports {
        r.reexported_macros.insert((re.package.clone(), re.name));
    }
    def_collector::collect_definitions(&mut r, krate);
    loaded::add_loaded_crates(&mut r, loaded);
    build_reduced_graph::build(&mut r, krate);
    imports::resolve_imports(&mut r, krate);
    r.prelude = r.find_prelude();
    late::resolve_bodies(&mut r, krate);
    debug_assert_eq!(r.defs[CRATE_DEF_ID].kind, DefKind::Mod);
    ResolverOutputs {
        defs: r.defs,
        node_id_to_def_id: r.node_id_to_def_id,
        partial_res_map: r.partial_res_map,
        lifetime_res_map: r.lifetime_res_map,
        label_res_map: r.label_res_map,
        flat_receiver_params: r.flat_receiver_params,
        async_fn_defs: r.async_fn_defs,
        async_closure_coros: r.async_closure_coros,
        visibilities: r.visibilities,
        crate_name: r.crate_name,
        modules: r.modules,
        generics_of: r.generics_of,
        loaded_roots: r.loaded_roots,
        macro_homes: r.macro_homes,
        macros: r.macros,
        macro_reexports: krate.macro_reexports.clone(),
    }
}
