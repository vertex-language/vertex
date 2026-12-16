//! Reading metadata back (rustc's `rmeta/decoder.rs` and `creader.rs`).
//!
//! Loading a crate reads its file, adds its source files to the source map
//! and gives the resolver its definitions and packages ([`LoadedCrate`]).
//! Everything else is read lazily, one definition and query at a time, by
//! [`MetadataStore`] when the type system asks.

use std::cell::{OnceCell, RefCell};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use vsc_data_structures::FxHashMap;
use vsc_hir::LangItem;
use vsc_hir::def::{DefKind, Namespace, Res};
use vsc_index::Idx;
use vsc_middle::cstore::CrateStore;
use vsc_middle::middle::codegen_fn_attrs::CodegenFnAttrs;
use vsc_middle::mir::{Body, CoroutineLayout};
use vsc_middle::ty::{
    AdtDefData, AssocItem, ClosureKind, GenericPredicates, Generics, PolyFnSig, TraitRef, Ty, TyCtxt, TyKind,
};
use vsc_ast::{LoadedMacro, MacroReexport};
use vsc_resolve::{LoadedCrate, LoadedDef, LoadedModule, slot_def_id};
use vsc_span::def_id::{DefId, LocalDefId};
use vsc_span::{BytePos, FileName, SourceMap, Span, Symbol, DUMMY_SP};

use crate::codec::Dec;
use crate::opaque::Decoder;
use crate::{FORMAT_VERSION, MAGIC, tag};

/// Where each part of a metadata file is.
struct Root {
    files: usize,
    defs: usize,
    modules: usize,
    visibilities: usize,
    generics: usize,
    entries: usize,
    lang_items: usize,
    native_libs: usize,
    macros: usize,
}

/// One crate's metadata, loaded.
pub struct CrateMetadata {
    pub name: Symbol,
    /// The crates it refers to, by name; slot `k` is `dep_names[k - 1]`.
    pub dep_names: Vec<String>,
    pub path: PathBuf,
    /// Whether this build of vsc wrote it (see [`crate::compiler_stamp`]).
    pub same_compiler: bool,
    /// Identifies this build of the crate (rustc's SVH): crates built
    /// against it record it, so a mismatched set is refused.
    pub fingerprint: u64,
    dep_fingerprints: Vec<u64>,
    blob: Vec<u8>,
    root: Root,
    /// Each slot's crate, as a position in the list of loaded crates.
    pub(crate) deps: Vec<usize>,
    symbol_offsets: Vec<usize>,
    symbols: Vec<OnceCell<Symbol>>,
    /// Where each of its source files starts in this compilation.
    pub file_starts: Vec<BytePos>,
    /// Where its definitions start in this compilation's numbering.
    pub base: usize,
    pub def_count: usize,
}

impl CrateMetadata {
    /// Reads a `.vmeta` file and checks it is one this compiler wrote.
    pub fn open(path: &Path) -> Result<CrateMetadata, String> {
        let blob = std::fs::read(path).map_err(|e| format!("couldn't read `{}`: {e}", path.display()))?;
        let header = MAGIC.len() + 4 + 8;
        if blob.len() < header || &blob[..MAGIC.len()] != MAGIC {
            return Err(format!("`{}` isn't a Vertex metadata file", path.display()));
        }
        let version = u32::from_le_bytes(blob[MAGIC.len()..MAGIC.len() + 4].try_into().unwrap());
        if version != FORMAT_VERSION {
            return Err(format!(
                "`{}` was written by a different version of vsc (format {version}, this vsc reads {FORMAT_VERSION}); rebuild it",
                path.display()
            ));
        }
        let at = MAGIC.len() + 4;
        let root_pos = u64::from_le_bytes(blob[at..at + 8].try_into().unwrap()) as usize;
        let mut d = Decoder::new(&blob, root_pos);
        let name = Symbol::intern(d.str());
        let same_compiler = d.str() == crate::compiler_stamp();
        let fingerprint = d.u64();
        let n = d.usize();
        let mut dep_names = Vec::with_capacity(n);
        let mut dep_fingerprints = Vec::with_capacity(n);
        for _ in 0..n {
            dep_names.push(d.str().to_string());
            dep_fingerprints.push(d.u64());
        }
        let mut next = || d.usize();
        let root = Root {
            files: next(),
            defs: next(),
            modules: next(),
            visibilities: next(),
            generics: next(),
            entries: next(),
            lang_items: next(),
            native_libs: next(),
            macros: next(),
        };
        let symbols_pos = next();
        // Find each symbol's string without interning it yet.
        let mut d = Decoder::new(&blob, symbols_pos);
        let n = d.usize();
        let mut symbol_offsets = Vec::with_capacity(n);
        for _ in 0..n {
            symbol_offsets.push(d.position());
            d.str();
        }
        let def_count = Decoder::new(&blob, root.defs).usize();
        Ok(CrateMetadata {
            name,
            same_compiler,
            fingerprint,
            dep_fingerprints,
            dep_names,
            path: path.to_path_buf(),
            symbols: (0..n).map(|_| OnceCell::new()).collect(),
            symbol_offsets,
            root,
            blob,
            deps: Vec::new(),
            file_starts: Vec::new(),
            base: 0,
            def_count,
        })
    }

    /// Whether every source file the crate was compiled from is as it was
    /// then (same size and modification time).
    pub fn sources_unchanged(&self) -> bool {
        let mut d = Decoder::new(&self.blob, self.root.files);
        let n = d.usize();
        for _ in 0..n {
            if d.u8() == 0 {
                let path = PathBuf::from(d.str());
                let len = d.u64();
                let mtime = d.u128();
                if crate::file_stamp(&path) != Some((len, mtime)) {
                    return false;
                }
            } else {
                d.str();
            }
            d.bytes();
        }
        true
    }

    fn symbol(&self, i: u32) -> Symbol {
        *self.symbols[i as usize]
            .get_or_init(|| Symbol::intern(Decoder::new(&self.blob, self.symbol_offsets[i as usize]).str()))
    }

    /// Adds the crate's source files to the source map, so its spans point
    /// into them.
    pub fn register_files(&mut self, source_map: &SourceMap) {
        let mut d = Decoder::new(&self.blob, self.root.files);
        let n = d.usize();
        let mut starts = Vec::with_capacity(n);
        for _ in 0..n {
            let name = match d.u8() {
                0 => {
                    let path = PathBuf::from(d.str());
                    d.u64();
                    d.u128();
                    FileName::Real(path)
                }
                _ => FileName::Custom(d.str().to_string()),
            };
            let src = d.str().to_string();
            starts.push(source_map.new_source_file(name, src).start_pos);
        }
        self.file_starts = starts;
    }

    fn decoder<'a, 'tcx>(
        &'a self,
        crates: &'a [CrateMetadata],
        pos: usize,
        tcx: Option<TyCtxt<'tcx>>,
        ty_cache: Option<&'a RefCell<FxHashMap<usize, Ty<'tcx>>>>,
    ) -> DecodeContext<'a, 'tcx> {
        DecodeContext { opaque: Decoder::new(&self.blob, pos), cdata: self, crates, tcx, ty_cache }
    }

    /// Its macros, for expansion.
    pub fn macros(&self, crates: &[CrateMetadata]) -> Vec<LoadedMacro> {
        self.macros_and_homes(crates).0.into_iter().map(|(_, _, m)| m).collect()
    }

    /// Its re-exported macros, for expansion.
    pub fn macro_reexports(&self, crates: &[CrateMetadata]) -> Vec<MacroReexport> {
        self.macros_and_homes(crates).1
    }

    fn macros_and_homes(&self, crates: &[CrateMetadata]) -> (Vec<(u32, u32, LoadedMacro)>, Vec<MacroReexport>) {
        let mut d = self.decoder(crates, self.root.macros, None, None);
        let n = d.opaque.usize();
        let macros = (0..n)
            .map(|_| {
                let package = d.opaque.u32();
                let file = d.opaque.u32();
                (package, file, LoadedMacro::dec(&mut d))
            })
            .collect();
        let reexports = Vec::<MacroReexport>::dec(&mut d);
        (macros, reexports)
    }

    /// What the resolver needs. `crates` is the list this crate is in.
    pub fn resolver_data(&self, crates: &[CrateMetadata]) -> LoadedCrate {
        let mut d = self.decoder(crates, self.root.defs, None, None);
        let n = d.opaque.usize();
        let defs = (0..n)
            .map(|_| {
                let kind = DefKind::dec(&mut d);
                let parent = Option::<u32>::dec(&mut d);
                let name = Option::<Symbol>::dec(&mut d);
                let span = Span::dec(&mut d);
                LoadedDef { kind, parent, name, span }
            })
            .collect();

        let mut d = self.decoder(crates, self.root.modules, None, None);
        let n = d.opaque.usize();
        let modules = (0..n)
            .map(|_| {
                let def = d.opaque.u32();
                let kind = DefKind::dec(&mut d);
                let name = Symbol::dec(&mut d);
                let parent = Option::<DefId>::dec(&mut d);
                let nb = d.opaque.usize();
                let bindings = (0..nb)
                    .map(|_| {
                        let name = Symbol::dec(&mut d);
                        let ns = Namespace::dec(&mut d);
                        let res = Res::dec(&mut d);
                        let vis = Option::<DefId>::dec(&mut d);
                        let span = Span::dec(&mut d);
                        (name, ns, res, vis, span)
                    })
                    .collect();
                let children = Vec::<(Symbol, DefId)>::dec(&mut d);
                let nf = d.opaque.usize();
                let files = (0..nf)
                    .map(|_| {
                        let ni = d.opaque.usize();
                        (0..ni)
                            .map(|_| {
                                let name = Symbol::dec(&mut d);
                                let ns = Namespace::dec(&mut d);
                                let res = Res::dec(&mut d);
                                (name, ns, res, Span::dec(&mut d))
                            })
                            .collect()
                    })
                    .collect();
                LoadedModule { def, kind, name, parent, bindings, children, files }
            })
            .collect();

        let mut d = self.decoder(crates, self.root.visibilities, None, None);
        let visibilities = Vec::<(u32, Option<DefId>)>::dec(&mut d);

        let mut d = self.decoder(crates, self.root.generics, None, None);
        let n = d.opaque.usize();
        let generics_of = (0..n)
            .map(|_| {
                let def = d.opaque.u32();
                let np = d.opaque.usize();
                let params = (0..np)
                    .map(|_| {
                        let name = Symbol::dec(&mut d);
                        (name, DefKind::dec(&mut d))
                    })
                    .collect();
                (def, params)
            })
            .collect();

        let (macros, macro_reexports) = self.macros_and_homes(crates);
        let macro_homes = macros.into_iter().map(|(package, file, m)| (m.def.ident.span, package, file)).collect();

        LoadedCrate { name: self.name, deps: self.deps.clone(), defs, modules, visibilities, generics_of, macro_homes, macro_reexports }
    }

    /// Where definition `index`'s part `tag` is, if written.
    fn field(&self, index: usize, tag: u8) -> Option<usize> {
        let at = self.root.entries + index * 4;
        let entry = u32::from_le_bytes(self.blob[at..at + 4].try_into().unwrap()) as usize;
        if entry == 0 {
            return None;
        }
        let mut d = Decoder::new(&self.blob, entry);
        let n = d.usize();
        for _ in 0..n {
            let t = d.u8();
            let pos = d.usize();
            if t == tag {
                return Some(pos);
            }
        }
        None
    }
}

/// Loads the `wanted` crates and every crate they depend on, dependencies
/// first, and adds their source files to the source map. `opened` holds
/// crates already read; `find` locates any other crate's `.vmeta` by name.
pub fn load_crates(
    wanted: &[Symbol],
    mut opened: Vec<CrateMetadata>,
    find: &dyn Fn(&str) -> Option<PathBuf>,
    source_map: &SourceMap,
) -> Result<Vec<CrateMetadata>, String> {
    let mut crates: Vec<CrateMetadata> = Vec::new();
    fn visit(
        name: &str,
        opened: &mut Vec<CrateMetadata>,
        find: &dyn Fn(&str) -> Option<PathBuf>,
        crates: &mut Vec<CrateMetadata>,
        stack: &mut Vec<String>,
    ) -> Result<usize, String> {
        if let Some(i) = crates.iter().position(|c| c.name.as_str() == name) {
            return Ok(i);
        }
        if stack.iter().any(|s| s == name) {
            return Err(format!("modules depend on each other in a cycle: {} -> {name}", stack.join(" -> ")));
        }
        let mut cdata = match opened.iter().position(|c| c.name.as_str() == name) {
            Some(i) => opened.remove(i),
            None => {
                let path = find(name).ok_or_else(|| match stack.last() {
                    Some(user) => format!("can't find the metadata (`{name}.vmeta`) of `{name}`, which `{user}` depends on"),
                    None => format!("can't find the metadata (`{name}.vmeta`) of `{name}`"),
                })?;
                CrateMetadata::open(&path)?
            }
        };
        stack.push(name.to_string());
        let mut deps = Vec::with_capacity(cdata.dep_names.len());
        for (dep, &want) in cdata.dep_names.clone().iter().zip(&cdata.dep_fingerprints) {
            let k = visit(dep, opened, find, crates, stack)?;
            if crates[k].fingerprint != want {
                return Err(format!(
                    "`{}` was built against a different `{dep}` than `{}`; rebuild `{name}`",
                    cdata.path.display(),
                    crates[k].path.display()
                ));
            }
            deps.push(k);
        }
        stack.pop();
        cdata.deps = deps;
        crates.push(cdata);
        Ok(crates.len() - 1)
    }
    for name in wanted {
        visit(name.as_str(), &mut opened, find, &mut crates, &mut Vec::new())?;
    }
    for c in &mut crates {
        c.register_files(source_map);
    }
    Ok(crates)
}

pub struct DecodeContext<'a, 'tcx> {
    pub(crate) opaque: Decoder<'a>,
    cdata: &'a CrateMetadata,
    crates: &'a [CrateMetadata],
    tcx: Option<TyCtxt<'tcx>>,
    ty_cache: Option<&'a RefCell<FxHashMap<usize, Ty<'tcx>>>>,
}

impl<'a, 'tcx> DecodeContext<'a, 'tcx> {
    pub(crate) fn tcx(&self) -> TyCtxt<'tcx> {
        self.tcx.expect("decoding types needs a TyCtxt")
    }

    pub(crate) fn symbol(&mut self) -> Symbol {
        let i = self.opaque.u32();
        self.cdata.symbol(i)
    }

    fn crate_of_slot(&self, slot: usize) -> &'a CrateMetadata {
        if slot == 0 { self.cdata } else { &self.crates[self.cdata.deps[slot - 1]] }
    }

    pub(crate) fn def_id(&mut self) -> DefId {
        let slot = self.opaque.usize();
        let index = self.opaque.usize();
        if self.tcx.is_none() {
            // For the resolver, which numbers the crates itself.
            return slot_def_id(slot, index);
        }
        LocalDefId::new(self.crate_of_slot(slot).base + index).to_def_id()
    }

    pub(crate) fn span(&mut self) -> Span {
        if self.opaque.u8() == 0 {
            return DUMMY_SP;
        }
        let slot = self.opaque.usize();
        let file = self.opaque.usize();
        let lo = self.opaque.u32();
        let len = self.opaque.u32();
        match self.crate_of_slot(slot).file_starts.get(file) {
            Some(start) => Span::new(BytePos(start.0 + lo), BytePos(start.0 + lo + len)),
            None => DUMMY_SP,
        }
    }

    pub(crate) fn peek_u8(&self) -> u8 {
        self.opaque.clone().u8()
    }

    /// The type written at `pos`, decoded once.
    pub(crate) fn ty_at(&mut self, pos: usize) -> Ty<'tcx> {
        if let Some(cache) = self.ty_cache
            && let Some(&ty) = cache.borrow().get(&pos)
        {
            return ty;
        }
        let mut sub = DecodeContext {
            opaque: Decoder::new(&self.cdata.blob, pos),
            cdata: self.cdata,
            crates: self.crates,
            tcx: self.tcx,
            ty_cache: self.ty_cache,
        };
        let kind = TyKind::dec(&mut sub);
        let ty = self.tcx().mk_ty(kind);
        self.remember_ty(pos, ty);
        ty
    }

    pub(crate) fn remember_ty(&mut self, pos: usize, ty: Ty<'tcx>) {
        if let Some(cache) = self.ty_cache {
            cache.borrow_mut().insert(pos, ty);
        }
    }
}

/// The loaded crates, answering the type system's queries about their
/// definitions.
pub struct MetadataStore<'tcx> {
    crates: Vec<CrateMetadata>,
    ty_caches: Vec<RefCell<FxHashMap<usize, Ty<'tcx>>>>,
}

impl<'tcx> MetadataStore<'tcx> {
    pub fn new(crates: Vec<CrateMetadata>) -> MetadataStore<'tcx> {
        let ty_caches = crates.iter().map(|_| RefCell::new(FxHashMap::default())).collect();
        MetadataStore { crates, ty_caches }
    }

    /// The crate `def` is in and its index there.
    fn locate(&self, def: DefId) -> Option<(usize, usize)> {
        let i = def.as_local()?.index();
        self.crates.iter().position(|c| (c.base..c.base + c.def_count).contains(&i)).map(|k| (k, i - self.crates[k].base))
    }

    fn get<T: for<'a> Dec<'a, 'tcx>>(&self, tcx: TyCtxt<'tcx>, def: DefId, tag: u8) -> Option<T> {
        let (k, index) = self.locate(def)?;
        let cdata = &self.crates[k];
        let pos = cdata.field(index, tag)?;
        let mut d = cdata.decoder(&self.crates, pos, Some(tcx), Some(&self.ty_caches[k]));
        Some(T::dec(&mut d))
    }

    fn has(&self, def: DefId, tag: u8) -> bool {
        self.locate(def).is_some_and(|(k, index)| self.crates[k].field(index, tag).is_some())
    }

    #[track_caller]
    fn expect<T: for<'a> Dec<'a, 'tcx>>(&self, tcx: TyCtxt<'tcx>, def: DefId, tag: u8, what: &str) -> T {
        self.get(tcx, def, tag).unwrap_or_else(|| {
            panic!("the metadata of `{}` ({:?}) has no {what}", tcx.def_path_str(def), tcx.def_kind(def))
        })
    }
}

impl<'tcx> CrateStore<'tcx> for MetadataStore<'tcx> {
    fn owns(&self, def: LocalDefId) -> bool {
        let i = def.index();
        self.crates.iter().any(|c| (c.base..c.base + c.def_count).contains(&i))
    }

    fn generics_of(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Generics {
        self.get(tcx, def, tag::GENERICS).unwrap_or_else(|| Generics {
            parent: None,
            parent_count: 0,
            own_params: Vec::new(),
            param_def_id_to_index: FxHashMap::default(),
            has_self: false,
        })
    }

    fn type_of(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Ty<'tcx> {
        self.expect(tcx, def, tag::TYPE_OF, "type")
    }

    fn fn_sig(&self, tcx: TyCtxt<'tcx>, def: DefId) -> PolyFnSig<'tcx> {
        self.expect(tcx, def, tag::FN_SIG, "signature")
    }

    fn predicates_of(&self, tcx: TyCtxt<'tcx>, def: DefId) -> GenericPredicates<'tcx> {
        self.get(tcx, def, tag::PREDICATES).unwrap_or(GenericPredicates { parent: None, predicates: &[] })
    }

    fn item_bounds(&self, tcx: TyCtxt<'tcx>, def: DefId) -> GenericPredicates<'tcx> {
        self.get(tcx, def, tag::ITEM_BOUNDS).unwrap_or(GenericPredicates { parent: None, predicates: &[] })
    }

    fn adt_def(&self, tcx: TyCtxt<'tcx>, def: DefId) -> AdtDefData {
        self.expect(tcx, def, tag::ADT_DEF, "ADT definition")
    }

    fn impl_trait_ref(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Option<TraitRef<'tcx>> {
        self.get::<Option<TraitRef<'tcx>>>(tcx, def, tag::IMPL_TRAIT_REF).flatten()
    }

    fn associated_items(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Vec<AssocItem> {
        self.get(tcx, def, tag::ASSOC_ITEMS).unwrap_or_default()
    }

    fn repr_options(&self, tcx: TyCtxt<'tcx>, def: DefId) -> vsc_abi::ReprOptions {
        self.get(tcx, def, tag::REPR).unwrap_or_default()
    }

    fn adt_destructor(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Option<DefId> {
        self.get::<Option<DefId>>(tcx, def, tag::DESTRUCTOR).flatten()
    }

    fn codegen_fn_attrs(&self, tcx: TyCtxt<'tcx>, def: DefId) -> CodegenFnAttrs {
        self.get(tcx, def, tag::CODEGEN_ATTRS).unwrap_or(CodegenFnAttrs::EMPTY)
    }

    fn optimized_mir(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Body<'tcx> {
        self.expect(tcx, def, tag::MIR, "MIR")
    }

    fn closure_upvars(&self, tcx: TyCtxt<'tcx>, def: DefId) -> &'tcx [Ty<'tcx>] {
        self.get(tcx, def, tag::UPVARS).unwrap_or(&[])
    }

    fn coroutine_layout(&self, tcx: TyCtxt<'tcx>, def: DefId) -> CoroutineLayout<'tcx> {
        self.get(tcx, def, tag::COROUTINE_LAYOUT).unwrap_or_default()
    }

    fn opaque_hidden_ty(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Option<Ty<'tcx>> {
        self.get::<Option<Ty<'tcx>>>(tcx, def, tag::OPAQUE_HIDDEN).flatten()
    }

    fn closure_kind(&self, def: DefId) -> ClosureKind {
        let kind = self.locate(def).and_then(|(k, index)| {
            let cdata = &self.crates[k];
            let pos = cdata.field(index, tag::CLOSURE_KIND)?;
            Some(Decoder::new(&cdata.blob, pos).u8())
        });
        match kind {
            Some(2) => ClosureKind::FnOnce,
            Some(1) => ClosureKind::FnMut,
            _ => ClosureKind::Fn,
        }
    }

    fn has_body(&self, def: DefId) -> bool {
        self.has(def, tag::HAS_BODY)
    }

    fn fn_def_span(&self, tcx: TyCtxt<'tcx>, def: DefId) -> Span {
        self.get(tcx, def, tag::FN_DEF_SPAN).unwrap_or_else(|| tcx.def_span(def))
    }

    fn intrinsic_name(&self, def: DefId) -> Option<Symbol> {
        let (k, index) = self.locate(def)?;
        let cdata = &self.crates[k];
        let pos = cdata.field(index, tag::INTRINSIC)?;
        let mut d: DecodeContext<'_, 'tcx> = cdata.decoder(&self.crates, pos, None, None);
        Some(d.symbol())
    }

    fn must_use(&self, def: DefId) -> Option<Option<Symbol>> {
        let (k, index) = self.locate(def)?;
        let cdata = &self.crates[k];
        let pos = cdata.field(index, tag::MUST_USE)?;
        let mut d: DecodeContext<'_, 'tcx> = cdata.decoder(&self.crates, pos, None, None);
        Some(Option::<Symbol>::dec(&mut d))
    }

    fn is_negative_impl(&self, def: DefId) -> bool {
        self.has(def, tag::NEGATIVE_IMPL)
    }

    fn impl_self_name(&self, def: DefId) -> Option<String> {
        let (k, index) = self.locate(def)?;
        let cdata = &self.crates[k];
        let pos = cdata.field(index, tag::IMPL_SELF_NAME)?;
        Some(Decoder::new(&cdata.blob, pos).str().to_string())
    }

    fn const_int(&self, def: DefId) -> Option<i128> {
        let (k, index) = self.locate(def)?;
        let cdata = &self.crates[k];
        let pos = cdata.field(index, tag::CONST_INT)?;
        Some(Decoder::new(&cdata.blob, pos).i128())
    }

    fn foreign_mod_abi(&self, def: DefId) -> Option<Symbol> {
        let (k, index) = self.locate(def)?;
        let cdata = &self.crates[k];
        let pos = cdata.field(index, tag::FOREIGN_ABI)?;
        let mut d: DecodeContext<'_, 'tcx> = cdata.decoder(&self.crates, pos, None, None);
        Some(d.symbol())
    }

    fn lang_items(&self) -> Vec<(LangItem, DefId)> {
        let mut out = Vec::new();
        for c in &self.crates {
            let mut d = Decoder::new(&c.blob, c.root.lang_items);
            for _ in 0..d.usize() {
                let name = Symbol::intern(d.str());
                let slot = d.usize();
                let index = d.usize();
                let base = if slot == 0 { c.base } else { self.crates[c.deps[slot - 1]].base };
                if let Some(item) = LangItem::from_name(name) {
                    out.push((item, LocalDefId::new(base + index).to_def_id()));
                }
            }
        }
        out
    }

    fn native_libs(&self) -> Vec<(String, Option<String>)> {
        let mut out = Vec::new();
        for c in &self.crates {
            let mut d = Decoder::new(&c.blob, c.root.native_libs);
            for _ in 0..d.usize() {
                let name = d.str().to_string();
                let kind = match d.u8() {
                    0 => None,
                    _ => Some(d.str().to_string()),
                };
                if !out.iter().any(|(n, k)| *n == name && *k == kind) {
                    out.push((name, kind));
                }
            }
        }
        out
    }
}

impl CrateMetadata {
    /// The source files this crate brought, as registered.
    pub fn source_files(&self, source_map: &SourceMap) -> Vec<Arc<vsc_span::SourceFile>> {
        self.file_starts.iter().filter_map(|&s| source_map.lookup_source_file(s)).collect()
    }
}
