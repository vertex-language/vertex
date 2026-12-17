//! Writing a crate's metadata (rustc's `rmeta/encoder.rs`).
//!
//! Only the crate's own definitions are written. A reference to another
//! crate's definition is `(slot, index)`: slot 0 is this crate, slot `k` the
//! `k`th dependency in the file's list, and the index counts from that
//! crate's root. Spans are `(slot, file, offsets)` the same way, so a loaded
//! crate's spans land on its own source files, which it carries.

use vsc_data_structures::FxHashMap;
use vsc_hir::def::{CtorKind, DefKind};
use vsc_index::Idx;
use vsc_middle::ty::{Ty, TyCtxt};
use vsc_resolve::ResolverOutputs;
use vsc_span::def_id::{DefId, LocalDefId};
use vsc_span::{BytePos, FileName, Span, Symbol};

use crate::codec::Enc;
use crate::opaque::Encoder;
use crate::{FORMAT_VERSION, MAGIC, tag};

/// A crate loaded from metadata in this compilation, as the encoder needs
/// to know it: where its definitions and source files were placed.
pub struct DepInfo {
    pub name: String,
    pub fingerprint: u64,
    pub base: usize,
    pub len: usize,
    pub file_starts: Vec<BytePos>,
}

pub struct EncodeContext<'a, 'tcx> {
    pub(crate) opaque: Encoder,
    pub(crate) tcx: TyCtxt<'tcx>,
    pub(crate) ty_shorthands: FxHashMap<Ty<'tcx>, usize>,
    symbols: FxHashMap<Symbol, u32>,
    symbol_list: Vec<Symbol>,
    /// This crate's definitions are `0..local_len`.
    local_len: usize,
    deps: &'a [DepInfo],
    /// Each source file, by its start: its slot and index.
    files: FxHashMap<BytePos, (usize, usize)>,
}

impl<'a, 'tcx> EncodeContext<'a, 'tcx> {
    pub(crate) fn symbol(&mut self, s: Symbol) {
        let next = self.symbol_list.len() as u32;
        let i = *self.symbols.entry(s).or_insert(next);
        if i == next {
            self.symbol_list.push(s);
        }
        self.opaque.u32(i);
    }

    pub(crate) fn def_id(&mut self, d: DefId) {
        let (slot, index) = self.slot_of(d);
        self.opaque.usize(slot);
        self.opaque.usize(index);
    }

    fn slot_of(&self, d: DefId) -> (usize, usize) {
        let local = d.as_local().expect("vsc's definitions are all local");
        let i = local.index();
        if i < self.local_len {
            return (0, i);
        }
        for (k, dep) in self.deps.iter().enumerate() {
            if (dep.base..dep.base + dep.len).contains(&i) {
                return (k + 1, i - dep.base);
            }
        }
        // Only core, alloc and std are ever parsed in a compile that writes
        // metadata, when their own metadata couldn't be built.
        self.tcx.sess.dcx.fatal(format!(
            "can't write this module's metadata: it refers to `{}`, from a module that was parsed rather than loaded from metadata (the standard library's metadata couldn't be built; `-Z std-from-source` and `-Z check-dependency-bodies` also parse it)",
            self.tcx.def_path_str(d)
        ))
    }

    pub(crate) fn span(&mut self, span: Span) {
        // What a macro made is where the macro was called.
        let span = span.source_callsite();
        let file = if span.is_dummy() { None } else { self.tcx.sess.source_map.lookup_source_file(span.lo()) };
        let Some(file) = file else {
            self.opaque.u8(0);
            return;
        };
        let Some(&(slot, index)) = self.files.get(&file.start_pos) else {
            self.opaque.u8(0);
            return;
        };
        let lo = span.lo().0 - file.start_pos.0;
        let hi = span.hi().0.saturating_sub(file.start_pos.0).clamp(lo, file.source_len);
        self.opaque.u8(1);
        self.opaque.usize(slot);
        self.opaque.usize(index);
        self.opaque.u32(lo);
        self.opaque.u32(hi - lo);
    }

    /// Writes `v` and returns where it starts.
    fn lazy<T: Enc<'tcx> + ?Sized>(&mut self, v: &T) -> usize {
        let pos = self.opaque.position();
        v.enc(self);
        pos
    }
}

/// Writes the metadata of the crate `tcx` compiled. `deps` are the crates
/// loaded from metadata, in the order they were loaded.
pub fn encode_metadata(tcx: TyCtxt<'_>, resolved: &ResolverOutputs, deps: &[DepInfo]) -> Vec<u8> {
    // The crate's own definitions come first; they end where the first
    // dependency's begin.
    let local_len = (0..tcx.defs.len()).find(|&i| tcx.is_dependency_def(LocalDefId::new(i))).unwrap_or(tcx.defs.len());

    // Source files: a dependency's are at the starts it reported; the rest
    // are this crate's.
    let mut files = FxHashMap::default();
    for (k, dep) in deps.iter().enumerate() {
        for (i, &start) in dep.file_starts.iter().enumerate() {
            files.insert(start, (k + 1, i));
        }
    }
    let own_files: Vec<_> =
        tcx.sess.source_map.files().into_iter().filter(|f| !files.contains_key(&f.start_pos)).collect();
    for (i, f) in own_files.iter().enumerate() {
        files.insert(f.start_pos, (0, i));
    }

    let mut e = EncodeContext {
        opaque: Encoder::new(),
        tcx,
        ty_shorthands: FxHashMap::default(),
        symbols: FxHashMap::default(),
        symbol_list: Vec::new(),
        local_len,
        deps,
        files,
    };
    e.opaque.buf.extend_from_slice(MAGIC);
    e.opaque.buf.extend_from_slice(&FORMAT_VERSION.to_le_bytes());
    e.opaque.buf.extend_from_slice(&0u64.to_le_bytes()); // the root's position, patched below

    let files_pos = e.opaque.position();
    e.opaque.usize(own_files.len());
    for f in &own_files {
        match &f.name {
            FileName::Real(p) => {
                e.opaque.u8(0);
                e.opaque.str(&p.to_string_lossy());
                // What the file was when read, to tell later whether it changed.
                let (len, mtime) = crate::file_stamp(p).unwrap_or((u64::MAX, 0));
                e.opaque.u64(len);
                e.opaque.u128(mtime);
            }
            FileName::Custom(s) => {
                e.opaque.u8(1);
                e.opaque.str(s);
            }
        }
        e.opaque.str(&f.src);
    }

    // What the resolver needs.
    let defs_pos = e.opaque.position();
    e.opaque.usize(local_len);
    for i in 0..local_len {
        let d = &resolved.defs[LocalDefId::new(i)];
        d.kind.enc(&mut e);
        d.parent.map(|p| p.index() as u32).enc(&mut e);
        d.name.enc(&mut e);
        d.span.enc(&mut e);
    }

    let modules_pos = e.opaque.position();
    let mut modules: Vec<_> = resolved.modules.iter().filter(|(d, _)| d.index() < local_len).collect();
    modules.sort_by_key(|(d, _)| d.index());
    e.opaque.usize(modules.len());
    for (def, m) in modules {
        e.opaque.u32(def.index() as u32);
        m.kind.enc(&mut e);
        m.name.enc(&mut e);
        m.parent.map(LocalDefId::to_def_id).enc(&mut e);
        // What a macro defined under a name of its own can't be named here.
        let bindings: Vec<_> = m.bindings.iter().filter(|((name, _), _)| !name.is_marked()).collect();
        e.opaque.usize(bindings.len());
        for (&(name, ns), b) in bindings {
            name.enc(&mut e);
            ns.enc(&mut e);
            b.res.enc(&mut e);
            vis(b.vis).enc(&mut e);
            b.span.enc(&mut e);
        }
        let mut children: Vec<_> = m.children.iter().map(|(&n, &d)| (n, d.to_def_id())).collect();
        children.sort_by(|a, b| a.0.as_str().cmp(b.0.as_str()));
        children.enc(&mut e);
        let prelude = m.name.as_str() == "prelude";
        let wanted = |i: usize| prelude || resolved.macros.iter().any(|(d, f, _)| *d == *def && *f == i);
        let nfiles = (0..m.files.len()).rev().find(|&i| wanted(i)).map_or(0, |i| i + 1);
        e.opaque.usize(nfiles);
        for (i, f) in m.files[..nfiles].iter().enumerate() {
            if !wanted(i) {
                e.opaque.usize(0);
                continue;
            }
            let imports: Vec<_> = f.imports.iter().filter(|(_, (res, _))| !matches!(res, vsc_hir::def::Res::Err | vsc_hir::def::Res::Local(_))).collect();
            e.opaque.usize(imports.len());
            for (&(name, ns), &(res, span)) in imports {
                name.enc(&mut e);
                ns.enc(&mut e);
                res.enc(&mut e);
                span.enc(&mut e);
            }
        }
    }

    let visibilities_pos = e.opaque.position();
    let mut visibilities: Vec<_> =
        resolved.visibilities.iter().filter(|(d, _)| d.index() < local_len).map(|(d, &v)| (d.index() as u32, vis(v))).collect();
    visibilities.sort_by_key(|&(d, _)| d);
    visibilities.enc(&mut e);

    let generics_pos = e.opaque.position();
    let mut generics: Vec<_> =
        resolved.generics_of.iter().filter(|(d, _)| d.index() < local_len).map(|(d, g)| (d.index() as u32, g)).collect();
    generics.sort_by_key(|&(d, _)| d);
    e.opaque.usize(generics.len());
    for (d, params) in generics {
        e.opaque.u32(d);
        e.opaque.usize(params.len());
        for (name, kind) in params {
            name.enc(&mut e);
            kind.enc(&mut e);
        }
    }

    let macros_pos = e.opaque.position();
    e.opaque.usize(resolved.macros.len());
    for (module, file, m) in &resolved.macros {
        e.opaque.u32(module.index() as u32);
        e.opaque.u32(*file as u32);
        m.enc(&mut e);
    }
    resolved.macro_reexports.enc(&mut e);

    // What the type system needs, per definition.
    let mut entries = vec![0u32; local_len];
    for (i, entry) in entries.iter_mut().enumerate() {
        *entry = encode_entry(&mut e, LocalDefId::new(i)) as u32;
    }
    let entries_pos = e.opaque.position();
    for pos in &entries {
        e.opaque.buf.extend_from_slice(&pos.to_le_bytes());
    }

    let lang_items_pos = e.opaque.position();
    let mut lang_items: Vec<(String, DefId)> = tcx
        .lang_items()
        .items
        .iter()
        .filter(|(_, d)| d.as_local().is_some_and(|l| l.index() < local_len))
        .map(|(item, &d)| (item.name().to_string(), d))
        .collect();
    lang_items.sort();
    lang_items.enc(&mut e);

    let native_libs_pos = e.opaque.position();
    let mut libs: Vec<(String, Option<String>)> = Vec::new();
    for i in 0..local_len {
        for attr in tcx.owner_attrs(LocalDefId::new(i)) {
            if let Some(link) = attr.parse_link_attr()
                && !libs.contains(&link)
            {
                libs.push(link);
            }
        }
    }
    libs.enc(&mut e);

    // Symbols last: everything above may have added some.
    let symbols_pos = e.opaque.position();
    e.opaque.usize(e.symbol_list.len());
    for i in 0..e.symbol_list.len() {
        let s = e.symbol_list[i];
        e.opaque.str(s.as_str());
    }

    let root_pos = e.opaque.position();
    let fingerprint = crate::fingerprint(&e.opaque.buf);
    e.opaque.str(tcx.crate_name.as_str());
    e.opaque.str(&crate::compiler_stamp());
    e.opaque.u64(fingerprint);
    e.opaque.usize(deps.len());
    for dep in deps {
        e.opaque.str(&dep.name);
        e.opaque.u64(dep.fingerprint);
    }
    for pos in [
        files_pos,
        defs_pos,
        modules_pos,
        visibilities_pos,
        generics_pos,
        entries_pos,
        lang_items_pos,
        native_libs_pos,
        macros_pos,
        symbols_pos,
    ] {
        e.opaque.usize(pos);
    }

    let mut buf = e.opaque.buf;
    let at = MAGIC.len() + 4;
    buf[at..at + 8].copy_from_slice(&(root_pos as u64).to_le_bytes());
    buf
}

fn vis(v: vsc_resolve::Visibility) -> Option<DefId> {
    match v {
        vsc_resolve::Visibility::Public => None,
        vsc_resolve::Visibility::Restricted(d) => Some(d.to_def_id()),
    }
}

/// Writes everything the queries need about one definition, then the
/// entry listing where each part is. Returns the entry's position, or 0
/// when there is nothing to write.
fn encode_entry(e: &mut EncodeContext<'_, '_>, local: LocalDefId) -> usize {
    let tcx = e.tcx;
    let def = local.to_def_id();
    let kind = tcx.def_kind(def);
    let mut fields: Vec<(u8, usize)> = Vec::new();
    use DefKind::*;

    let is_adt = matches!(kind, Struct | Class | Union | Enum);
    let is_fn = matches!(kind, Fn | AssocFn);

    if !matches!(kind, Mod | ForeignMod | GlobalAsm | Macro) {
        let g = tcx.generics_of(def);
        fields.push((tag::GENERICS, e.lazy(g)));
    }
    if matches!(
        kind,
        Fn | AssocFn
            | Ctor(..)
            | Variant
            | Struct
            | Class
            | Union
            | Enum
            | ForeignTy
            | Field
            | Const
            | Static { .. }
            | TyAlias
            | Impl { .. }
            | AssocConst
            | AssocTy
            | TyParam
            | ConstParam
    ) {
        let t = tcx.type_of(def);
        fields.push((tag::TYPE_OF, e.lazy(&t)));
    }
    if is_fn || matches!(kind, Ctor(_, CtorKind::Fn)) {
        let s = tcx.fn_sig(def);
        fields.push((tag::FN_SIG, e.lazy(&s)));
    }
    if matches!(
        kind,
        Struct
            | Class
            | Union
            | Enum
            | Trait
            | TyAlias
            | Fn
            | AssocFn
            | AssocConst
            | AssocTy
            | Const
            | Static { .. }
            | Impl { .. }
            | Ctor(..)
            | Variant
            | OpaqueTy
            | Closure
            | Coroutine
            | ForeignTy
            | AnonConst
            | InlineConst
    ) {
        let p = tcx.predicates_of(def);
        fields.push((tag::PREDICATES, e.lazy(&p)));
    }
    if matches!(kind, OpaqueTy | AssocTy) {
        let b = tcx.item_bounds(def);
        fields.push((tag::ITEM_BOUNDS, e.lazy(&b)));
    }
    if is_adt {
        let adt = tcx.adt_def(def);
        fields.push((tag::ADT_DEF, e.lazy(adt.data())));
        let r = tcx.repr_options(def);
        fields.push((tag::REPR, e.lazy(&r)));
        let d = tcx.adt_destructor(def);
        fields.push((tag::DESTRUCTOR, e.lazy(&d)));
    }
    if kind == (Impl { of_trait: true }) {
        let t = tcx.impl_trait_ref(def);
        fields.push((tag::IMPL_TRAIT_REF, e.lazy(&t)));
    }
    if matches!(kind, Trait | Impl { .. }) {
        let items = tcx.associated_items(def);
        fields.push((tag::ASSOC_ITEMS, e.lazy(items)));
    }
    if matches!(kind, Impl { .. }) {
        if tcx.is_negative_impl(def) {
            fields.push((tag::NEGATIVE_IMPL, 0));
        }
        let name = tcx.impl_self_name(local);
        fields.push((tag::IMPL_SELF_NAME, e.lazy(&name)));
    }
    if is_fn || matches!(kind, Static { .. } | Closure | Coroutine | Ctor(..)) {
        let a = tcx.codegen_fn_attrs(def);
        fields.push((tag::CODEGEN_ATTRS, e.lazy(a)));
    }
    let has_body = tcx.has_body(def);
    if has_body {
        fields.push((tag::HAS_BODY, 0));
    }
    if has_body || matches!(kind, Closure | Coroutine) {
        let mir = tcx.optimized_mir(def);
        fields.push((tag::MIR, e.lazy(mir)));
    }
    if kind == Closure {
        let k = tcx.closure_kind(def) as u8;
        fields.push((tag::CLOSURE_KIND, e.lazy(&k)));
    }
    if matches!(kind, Closure | Coroutine) {
        let u = tcx.closure_upvars(def);
        fields.push((tag::UPVARS, e.lazy(&u)));
    }
    if kind == Coroutine {
        let l = tcx.coroutine_layout(def);
        fields.push((tag::COROUTINE_LAYOUT, e.lazy(l)));
    }
    if kind == OpaqueTy {
        let t = tcx.opaque_hidden_ty(def);
        fields.push((tag::OPAQUE_HIDDEN, e.lazy(&t)));
    }
    if is_fn {
        let s = tcx.fn_def_span(def);
        fields.push((tag::FN_DEF_SPAN, e.lazy(&s)));
        if let Some(name) = tcx.intrinsic_name(def) {
            fields.push((tag::INTRINSIC, e.lazy(&name)));
        }
    }
    if (is_fn || is_adt || kind == Trait)
        && let Some(msg) = tcx.must_use_attr(def)
    {
        fields.push((tag::MUST_USE, e.lazy(&msg)));
    }
    if matches!(kind, AnonConst | Const | AssocConst)
        && let Some(v) = vsc_ty_utils::eval_const_def_int(tcx, def)
    {
        fields.push((tag::CONST_INT, e.lazy(&v)));
    }
    if kind == ForeignMod
        && let Some(abi) = vsc_ty_utils::foreign_mod_abi(tcx, def)
    {
        fields.push((tag::FOREIGN_ABI, e.lazy(&abi)));
    }

    if fields.is_empty() {
        return 0;
    }
    let pos = e.opaque.position();
    e.opaque.usize(fields.len());
    for (t, p) in fields {
        e.opaque.u8(t);
        e.opaque.usize(p);
    }
    pos
}
