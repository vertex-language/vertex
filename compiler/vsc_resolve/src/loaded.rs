//! Crates loaded from metadata (`.vmeta`), rather than parsed along with
//! the crate being compiled.
//!
//! A loaded crate's definitions are appended to the definition table after
//! this crate's, as a parsed dependency's are, and its packages, enums and
//! traits become modules as if `build_reduced_graph` and `imports` had run
//! on it. Imports of it then work as for any dependency.

use vsc_data_structures::{FxHashMap, FxIndexMap};
use vsc_hir::def::{DefKind, Namespace, Res};
use vsc_index::Idx;
use vsc_span::def_id::{CRATE_DEF_ID, CrateNum, DefId, LocalDefId};
use vsc_span::{Span, Symbol};

use crate::{Binding, DefData, ModuleData, Resolver, Visibility};

/// What the resolver needs from a crate's metadata.
///
/// Inside it, a `DefId`'s `krate` is a *slot*, not a crate number: slot 0
/// is this crate and slot `k` is `deps[k - 1]`, the position of another
/// crate in the list being loaded. Visibilities use the same encoding.
pub struct LoadedCrate {
    pub name: Symbol,
    pub deps: Vec<usize>,
    /// This crate's own definitions; `defs[0]` is its root package.
    pub defs: Vec<LoadedDef>,
    pub modules: Vec<LoadedModule>,
    /// `None` is public; `Some(d)` restricts to the package `d`.
    pub visibilities: Vec<(u32, Option<DefId>)>,
    pub generics_of: Vec<(u32, Vec<(Symbol, DefKind)>)>,
    /// Where each macro is defined: its name's span, its package and file.
    pub macro_homes: Vec<(Span, u32, u32)>,
    /// Macros re-exported by this crate.
    pub macro_reexports: Vec<vsc_ast::MacroReexport>,
}

pub struct LoadedDef {
    pub kind: DefKind,
    /// An index into the crate's own definitions; `None` for the root.
    pub parent: Option<u32>,
    pub name: Option<Symbol>,
    pub span: Span,
}

pub struct LoadedModule {
    pub def: u32,
    pub kind: DefKind,
    pub name: Symbol,
    pub parent: Option<DefId>,
    pub bindings: Vec<(Symbol, Namespace, Res, Option<DefId>, Span)>,
    pub children: Vec<(Symbol, DefId)>,
    /// Each file's imports; kept only for a `prelude` package, whose
    /// imports are what it exports, and for files that define macros.
    pub files: Vec<Vec<(Symbol, Namespace, Res, Span)>>,
}

/// Turns a slot-encoded `DefId` into this compilation's definition.
struct Remap<'a> {
    bases: &'a [LocalDefId],
    deps: &'a [usize],
    own: LocalDefId,
}

impl Remap<'_> {
    fn local(&self, d: DefId) -> LocalDefId {
        let slot = d.krate.as_usize();
        let base = if slot == 0 { self.own } else { self.bases[self.deps[slot - 1]] };
        LocalDefId::new(base.index() + d.index.as_usize())
    }

    fn def(&self, d: DefId) -> DefId {
        self.local(d).to_def_id()
    }

    fn vis(&self, v: Option<DefId>) -> Visibility {
        match v {
            None => Visibility::Public,
            Some(d) => Visibility::Restricted(self.local(d)),
        }
    }

    fn res(&self, res: Res) -> Res {
        match res {
            Res::Def(kind, d) => Res::Def(kind, self.def(d)),
            Res::SelfTyParam { trait_ } => Res::SelfTyParam { trait_: self.def(trait_) },
            Res::SelfTyAlias { alias_to } => Res::SelfTyAlias { alias_to: self.def(alias_to) },
            Res::SelfCtor(d) => Res::SelfCtor(self.def(d)),
            other => other,
        }
    }
}

/// A slot-encoded `DefId`, as the metadata writer makes them.
pub fn slot_def_id(slot: usize, index: usize) -> DefId {
    DefId { krate: CrateNum::from_usize(slot), index: vsc_span::def_id::DefIndex::from_usize(index) }
}

pub(crate) fn add_loaded_crates(r: &mut Resolver<'_>, loaded: &[LoadedCrate]) {
    // Definitions first: every crate's base must be known before any
    // reference to it is translated.
    let mut bases = Vec::with_capacity(loaded.len());
    for krate in loaded {
        let base = LocalDefId::new(r.defs.len());
        bases.push(base);
        for def in &krate.defs {
            let parent = match def.parent {
                Some(p) => Some(LocalDefId::new(base.index() + p as usize)),
                // A dependency's root hangs off this crate's, as a parsed
                // dependency's does.
                None => Some(CRATE_DEF_ID),
            };
            r.defs.push(DefData { kind: def.kind, parent, name: def.name, span: def.span, node_id: vsc_ast::DUMMY_NODE_ID });
        }
        r.extern_crates.insert(krate.name, base);
        r.loaded_roots.push(base);
    }
    for (krate, &own) in loaded.iter().zip(&bases) {
        let map = Remap { bases: &bases, deps: &krate.deps, own };
        r.visibilities.insert(own, Visibility::Public);
        for &(def, vis) in &krate.visibilities {
            r.visibilities.insert(map.local(slot_def_id(0, def as usize)), map.vis(vis));
        }
        for (def, params) in &krate.generics_of {
            r.generics_of.insert(map.local(slot_def_id(0, *def as usize)), params.clone());
        }
        for &(span, module, file) in &krate.macro_homes {
            r.macro_homes.insert(span, (map.local(slot_def_id(0, module as usize)), file as usize));
        }
        for re in &krate.macro_reexports {
            if re.public {
                r.reexported_macros.insert((re.package.clone(), re.name));
            }
        }
        for m in &krate.modules {
            let mut bindings = FxIndexMap::default();
            for &(name, ns, res, vis, span) in &m.bindings {
                bindings.insert((name, ns), Binding { res: map.res(res), vis: map.vis(vis), span });
            }
            let children: FxHashMap<Symbol, LocalDefId> =
                m.children.iter().map(|&(name, d)| (name, map.local(d))).collect();
            let def = map.local(slot_def_id(0, m.def as usize));
            // The root's parent is no package: imports stop climbing there.
            let parent = if def == own { None } else { m.parent.map(|p| map.local(p)) };
            let files = m
                .files
                .iter()
                .map(|imports| {
                    let mut scope = crate::FileScope::default();
                    for &(name, ns, res, span) in imports {
                        scope.imports.insert((name, ns), (map.res(res), span));
                    }
                    scope
                })
                .collect();
            r.modules.insert(def, ModuleData { kind: m.kind, name: m.name, parent, bindings, children, files });
        }
    }
}
