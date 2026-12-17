//! Imports (rustc's `imports.rs`; exception 1).
//!
//! An import path says who owns the code it names:
//!
//! - `"fs"`, `"sync/atomic"`, `"http"`: the Vertex project. A bare path is
//!   this crate (by its own name), an official package passed with
//!   `--extern`, or a standard library package. Until `std` can be built,
//!   std paths resolve against `core`, which std will re-export.
//! - `"@acme/web"`, `"@acme/web/router"`: a community package, always under
//!   its owner's scope (`--extern @acme/web=PATH`).
//! - `"./geometry"`, `"../shared"`: this crate's own packages, relative to the
//!   importing package. `../` stops at the crate root.
//!
//! The import binds the last segment, or the name given
//! (`import geo from "./geometry"`), in the importing file only, as in Go.
//! `import _ "path"` binds nothing.

use vsc_ast::{Crate, Import, Package, VisibilityKind};
use vsc_errors::ErrCode;
use vsc_hir::def::{DefKind, Namespace, Res};
use vsc_span::def_id::{CRATE_DEF_ID, LocalDefId};
use vsc_span::{Ident, Symbol, kw, sym};

use crate::{Binding, Resolver, Visibility};

/// Standard library packages (used to give a clearer message when `std` isn't loaded).
const STD_PACKAGES: &[&str] = &[
    "bytes", "channel", "collections", "encoding", "env", "error", "fs", "hash",
    "io", "net", "num", "path", "process", "random", "signal", "sync", "task",
    "thread", "time",
];

/// The parts of an import path.
enum ImportPath<'a> {
    /// `./a/b` (`up == 0`) or `../../a/b` (`up == 2`).
    Relative { up: usize, segments: Vec<&'a str> },
    /// `@scope/name/a/b`: the dependency `@scope/name`, then `a/b` inside it.
    Scoped { key: String, segments: Vec<&'a str> },
    /// `a/b`: the Vertex project's namespace.
    Bare { segments: Vec<&'a str> },
}

impl ImportPath<'_> {
    fn parse(text: &str) -> Option<ImportPath<'_>> {
        fn split_idents(s: &str) -> Option<Vec<&str>> {
            let segs: Vec<&str> = s.split('/').collect();
            (!s.is_empty() && segs.iter().all(|s| is_ident(s))).then_some(segs)
        }
        if let Some(rest) = text.strip_prefix("./") {
            return Some(ImportPath::Relative { up: 0, segments: split_idents(rest)? });
        }
        if text.starts_with("../") {
            let mut rest = text;
            let mut up = 0;
            while let Some(r) = rest.strip_prefix("../") {
                rest = r;
                up += 1;
            }
            return Some(ImportPath::Relative { up, segments: split_idents(rest)? });
        }
        if let Some(rest) = text.strip_prefix('@') {
            if rest.is_empty() {
                return None;
            }
            let segs: Vec<&str> = rest.split('/').collect();
            if segs.len() < 2
                || !is_mod_segment(segs[0])
                || !is_mod_segment(segs[1])
                || !segs[2..].iter().all(|s| is_ident(s))
            {
                return None;
            }
            return Some(ImportPath::Scoped { key: format!("@{}/{}", segs[0], segs[1]), segments: segs[2..].to_vec() });
        }
        if text.is_empty() {
            return None;
        }
        let segs: Vec<&str> = text.split('/').collect();
        if !is_mod_segment(segs[0]) || !segs[1..].iter().all(|s| is_ident(s)) {
            return None;
        }
        Some(ImportPath::Bare { segments: segs })
    }

    /// The name a plain `import "path"` binds: the last segment.
    fn last(&self) -> &str {
        match self {
            ImportPath::Relative { segments, .. } | ImportPath::Bare { segments } => segments.last().unwrap(),
            ImportPath::Scoped { key, segments } => match segments.last() {
                Some(s) => s,
                None => key.rsplit('/').next().unwrap(),
            },
        }
    }
}

pub(crate) fn resolve_imports(r: &mut Resolver<'_>, krate: &Crate) {
    let std_crates = [sym::core, sym::alloc, sym::std];
    // Resolve imports inside standard library crates first, then re-export
    // matching packages up the std layers (`core` → `alloc` → `std`) before
    // resolving user crates so user imports see unified packages (e.g.
    // `import { Layout, alloc, System } from "alloc"`).
    // When the crate being compiled is itself one of them (building std),
    // it belongs to the first group: resolved after the re-exports, its own
    // imports would collide with the names they copied in.
    let root_is_std = std_crates.contains(&r.crate_name);
    for ext in &krate.extern_crates {
        if std_crates.contains(&ext.name.name) {
            resolve_package(r, ext);
        }
    }
    if root_is_std {
        resolve_package(r, &krate.root);
    }
    reexport_std_layers(r);
    if !root_is_std {
        resolve_public_imports(r, &krate.root);
        resolve_package(r, &krate.root);
    }
    for ext in &krate.extern_crates {
        if !std_crates.contains(&ext.name.name) {
            resolve_public_imports(r, ext);
            resolve_package(r, ext);
        }
    }
}

/// Resolves `public import` and `internal import` declarations in `pkg` to a
/// fixpoint before regular imports run, so re-export chains work in any order.
fn resolve_public_imports(r: &mut Resolver<'_>, pkg: &Package) {
    fn visit(r: &mut Resolver<'_>, pkg: &Package, changed: &mut bool) {
        let module = r.local_def_id(pkg.id);
        for file in &pkg.files {
            for import in &file.imports {
                if import.vis.kind != VisibilityKind::Inherited {
                    try_export_import(r, module, import, changed);
                }
            }
        }
        for child in &pkg.children {
            visit(r, child, changed);
        }
    }
    loop {
        let mut changed = false;
        visit(r, pkg, &mut changed);
        if !changed {
            break;
        }
    }
}

fn crate_root_of(r: &Resolver<'_>, mut module: LocalDefId) -> LocalDefId {
    while let Some(parent) = r.modules[&module].parent {
        module = parent;
    }
    module
}

fn export_vis(r: &Resolver<'_>, module: LocalDefId, kind: VisibilityKind) -> Visibility {
    match kind {
        VisibilityKind::Public => Visibility::Public,
        VisibilityKind::Internal => Visibility::Restricted(crate_root_of(r, module)),
        VisibilityKind::Inherited => Visibility::Restricted(module),
    }
}

/// Quietly resolves a `public`/`internal` import's path and adds any found
/// bindings to `module.bindings`. Unresolved ones wait for the diagnostic pass.
fn try_export_import(r: &mut Resolver<'_>, module: LocalDefId, import: &Import, changed: &mut bool) {
    let Some(path) = ImportPath::parse(import.path.as_str()) else { return };
    let res = match &path {
        ImportPath::Relative { up, segments } => {
            let mut cur = module;
            for _ in 0..*up {
                let Some(p) = r.modules[&cur].parent else { return };
                cur = p;
            }
            let Some((target, kind)) = walk_quiet(r, cur, segments) else { return };
            Res::Def(kind, target.to_def_id())
        }
        ImportPath::Scoped { key, segments } => {
            let sym_key = Symbol::intern(key);
            let root = r.extern_crates.get(&sym_key).copied().or_else(|| {
                let own = crate_root_of(r, module);
                let own_name = if own == CRATE_DEF_ID { r.crate_name } else { r.modules[&own].name };
                (own_name == sym_key).then_some(own)
            });
            let Some(root) = root else { return };
            let Some((target, kind)) = walk_quiet(r, root, segments) else { return };
            Res::Def(kind, target.to_def_id())
        }
        ImportPath::Bare { segments } => {
            let first = Symbol::intern(segments[0]);
            let own = crate_root_of(r, module);
            let own_name = if own == CRATE_DEF_ID { r.crate_name } else { r.modules[&own].name };
            let root = if own_name == first {
                Some(own)
            } else if let Some(&ext) = r.extern_crates.get(&first) {
                Some(ext)
            } else {
                None
            };
            let target = if let Some(root) = root {
                walk_quiet(r, root, &segments[1..])
            } else {
                let roots: Vec<LocalDefId> =
                    [sym::std, sym::alloc, sym::core].iter().filter_map(|k| r.extern_crates.get(k).copied()).collect();
                let Some(&std_root) = roots.iter().find(|rt| r.modules[rt].children.contains_key(&first)).or(roots.first())
                else {
                    return;
                };
                walk_quiet(r, std_root, segments)
            };
            let Some((target, kind)) = target else { return };
            Res::Def(kind, target.to_def_id())
        }
    };
    let vis = export_vis(r, module, import.vis.kind);
    if import.rename.is_some() || import.items.is_none() {
        let name = match import.rename {
            Some(rename) if rename.name == kw::Underscore => None,
            Some(rename) => Some(rename.name),
            None => is_ident(path.last()).then(|| Symbol::intern(path.last())),
        };
        if let Some(name) = name {
            let bindings = &mut r.modules.get_mut(&module).unwrap().bindings;
            if !bindings.contains_key(&(name, Namespace::TypeNS)) {
                bindings.insert((name, Namespace::TypeNS), Binding { res, vis, span: import.span });
                *changed = true;
            }
        }
    }
    if let (Some(items), Res::Def(DefKind::Mod | DefKind::Enum, def)) = (&import.items, res) {
        let target = def.expect_local();
        for item in items {
            let bound = item.rename.unwrap_or(item.ident);
            if bound.name == kw::Underscore {
                continue;
            }
            for ns in [Namespace::TypeNS, Namespace::ValueNS] {
                let Some(b) = r.module_binding_of(target, item.ident, ns) else { continue };
                if !r.is_accessible_from(b.vis, module) {
                    continue;
                }
                let bindings = &mut r.modules.get_mut(&module).unwrap().bindings;
                if !bindings.contains_key(&(bound.name, ns)) {
                    bindings.insert((bound.name, ns), Binding { res: b.res, vis, span: item.span });
                    *changed = true;
                }
            }
        }
    }
}

fn walk_quiet(r: &Resolver<'_>, start: LocalDefId, segments: &[&str]) -> Option<(LocalDefId, DefKind)> {
    let mut current = (start, DefKind::Mod);
    for (i, seg) in segments.iter().enumerate() {
        current = step(r, current.0, seg, i + 1 == segments.len())?;
    }
    Some(current)
}

fn reexport_std_layers(r: &mut Resolver<'_>) {
    let root_of = |r: &Resolver<'_>, name: Symbol| -> Option<LocalDefId> {
        r.extern_crates
            .get(&name)
            .copied()
            .or_else(|| (r.crate_name == name).then_some(CRATE_DEF_ID))
    };
    for (from_name, to_name) in [(sym::core, sym::alloc), (sym::core, sym::std), (sym::alloc, sym::std)] {
        if let (Some(from_root), Some(to_root)) = (root_of(r, from_name), root_of(r, to_name)) {
            let pairs: Vec<(LocalDefId, LocalDefId)> = r.modules[&from_root]
                .children
                .iter()
                .filter_map(|(&name, &fc)| {
                    if name.as_str() == "prelude" {
                        return None;
                    }
                    r.modules[&to_root].children.get(&name).map(|&tc| (fc, tc))
                })
                .collect();
            for (fc, tc) in pairs {
                merge_module_reexports(r, fc, tc);
            }
        }
    }
}

fn merge_module_reexports(r: &mut Resolver<'_>, from: LocalDefId, to: LocalDefId) {
    let pub_bindings: Vec<((Symbol, Namespace), crate::Binding)> = r.modules[&from]
        .bindings
        .iter()
        .filter(|(_, b)| matches!(b.vis, Visibility::Public))
        .map(|(&k, &b)| (k, b))
        .collect();
    let to_mod = r.modules.get_mut(&to).unwrap();
    for (k, b) in pub_bindings {
        if !to_mod.bindings.contains_key(&k) {
            to_mod.bindings.insert(k, b);
        }
    }
    let from_children: Vec<(Symbol, LocalDefId)> =
        r.modules[&from].children.iter().map(|(&k, &v)| (k, v)).collect();
    for (name, fc) in from_children {
        if let Some(&tc) = r.modules[&to].children.get(&name) {
            merge_module_reexports(r, fc, tc);
        } else {
            r.modules.get_mut(&to).unwrap().children.insert(name, fc);
        }
    }
}

fn resolve_package(r: &mut Resolver<'_>, pkg: &Package) {
    let module = r.local_def_id(pkg.id);
    for (file_index, file) in pkg.files.iter().enumerate() {
        for import in &file.imports {
            resolve_import(r, module, file_index, import);
        }
    }
    for child in &pkg.children {
        resolve_package(r, child);
    }
}

fn resolve_import(r: &mut Resolver<'_>, module: LocalDefId, file: usize, import: &Import) {
    let text = import.path.as_str();
    let Some(path) = ImportPath::parse(text) else {
        r.dcx()
            .struct_span_err(import.path_span, format!("invalid import path `{text}`"))
            .with_note("an import path is a package (`\"fs\"`, `\"sync/atomic\"`), a scoped package (`\"@acme/web\"`), or a folder of this module (`\"./geometry\"`, `\"../shared\"`)")
            .emit();
        return;
    };

    let res = match &path {
        ImportPath::Relative { up, segments } => match climb(r, module, *up, import) {
            Some(start) => walk_children(r, start, segments, import),
            None => Res::Err,
        },
        ImportPath::Scoped { key, segments } => {
            let sym_key = Symbol::intern(key);
            let root = r.extern_crates.get(&sym_key).copied().or_else(|| {
                let mut own_root = module;
                while let Some(parent) = r.modules[&own_root].parent {
                    own_root = parent;
                }
                let own_name = if own_root == CRATE_DEF_ID { r.crate_name } else { r.modules[&own_root].name };
                (own_name == sym_key).then_some(own_root)
            });
            match root {
                Some(root) => walk_children(r, root, segments, import),
                None => {
                    report_missing_package(r, key, import, false);
                    Res::Err
                }
            }
        }
        ImportPath::Bare { segments } => resolve_bare(r, module, segments, import),
    };

    let is_reexport = import.vis.kind != VisibilityKind::Inherited;
    let reexport_vis = export_vis(r, module, import.vis.kind);

    if import.rename.is_some() || import.items.is_none() {
        let name = match import.rename {
            Some(rename) if rename.name == kw::Underscore => None,
            Some(rename) => Some(rename),
            None => {
                let last = path.last();
                if !is_ident(last) {
                    let suggested = last.replace('-', "_");
                    r.dcx()
                        .struct_span_err(
                            import.path_span,
                            format!("import `{text}` needs an alias because `{last}` isn't a valid identifier"),
                        )
                        .with_help(format!("give it an alias: `import {suggested} from \"{text}\"`"))
                        .emit();
                    None
                } else {
                    let lo = vsc_span::BytePos(import.path_span.hi().0 - 1 - last.len() as u32);
                    Some(Ident::new(Symbol::intern(last), vsc_span::Span::new(lo, vsc_span::BytePos(lo.0 + last.len() as u32))))
                }
            }
        };
        if let Some(name) = name {
            if is_reexport {
                bind_export(r, module, name, Namespace::TypeNS, res, reexport_vis, import.span);
            } else {
                bind_import(r, module, file, name, Namespace::TypeNS, res, import.span);
            }
        }
    }

    if let Some(items) = &import.items {
        for item in items {
            let bound = item.rename.unwrap_or(item.ident);
            match res {
                Res::Def(DefKind::Mod | DefKind::Enum, def) => {
                    let target = def.expect_local();
                    let ty_b = r.module_binding_of(target, item.ident, Namespace::TypeNS);
                    let val_b = r.module_binding_of(target, item.ident, Namespace::ValueNS);
                    if ty_b.is_none() && val_b.is_none() {
                        if r.reexported_macros.contains(&(r.package_path(target), item.ident.name)) {
                            continue;
                        }
                        let pkg = r.modules[&target].name;
                        r.dcx()
                            .struct_span_err(item.span, format!("unresolved import `{}`", item.ident))
                            .with_code(ErrCode(432))
                            .with_span_label(item.span, format!("no `{}` in `{pkg}`", item.ident))
                            .emit();
                        if bound.name != kw::Underscore {
                            if is_reexport {
                                bind_export(r, module, bound, Namespace::TypeNS, Res::Err, reexport_vis, item.span);
                                bind_export(r, module, bound, Namespace::ValueNS, Res::Err, reexport_vis, item.span);
                            } else {
                                bind_import(r, module, file, bound, Namespace::TypeNS, Res::Err, item.span);
                                bind_import(r, module, file, bound, Namespace::ValueNS, Res::Err, item.span);
                            }
                        }
                        continue;
                    }
                    let mut reported_priv = false;
                    for (ns, b) in [(Namespace::TypeNS, ty_b), (Namespace::ValueNS, val_b)] {
                        let Some(b) = b else { continue };
                        if !reported_priv && !r.is_accessible_from(b.vis, module) {
                            reported_priv = true;
                            r.dcx()
                                .struct_span_err(item.ident.span, format!("{} `{}` is private", b.res.descr(), item.ident))
                                .with_code(ErrCode(603))
                                .with_span_label(item.ident.span, format!("private {}", b.res.descr()))
                                .with_span_note(b.span, format!("the {} `{}` is defined here", b.res.descr(), item.ident))
                                .with_help("make it `public`, or `internal` to share it within the module")
                                .emit();
                        }
                        if bound.name != kw::Underscore {
                            if is_reexport {
                                bind_export(r, module, bound, ns, b.res, reexport_vis, item.span);
                            } else {
                                bind_import(r, module, file, bound, ns, b.res, item.span);
                            }
                        }
                    }
                }
                Res::Err => {
                    if bound.name != kw::Underscore {
                        if is_reexport {
                            bind_export(r, module, bound, Namespace::TypeNS, Res::Err, reexport_vis, item.span);
                            bind_export(r, module, bound, Namespace::ValueNS, Res::Err, reexport_vis, item.span);
                        } else {
                            bind_import(r, module, file, bound, Namespace::TypeNS, Res::Err, item.span);
                            bind_import(r, module, file, bound, Namespace::ValueNS, Res::Err, item.span);
                        }
                    }
                }
                _ => {}
            }
        }
    }
}

fn bind_export(
    r: &mut Resolver<'_>,
    module: LocalDefId,
    name: Ident,
    ns: Namespace,
    res: Res,
    vis: Visibility,
    span: vsc_span::Span,
) {
    if let Some(prev) = r.modules[&module].bindings.get(&(name.name, ns)).copied() {
        // Already inserted by `resolve_public_imports` for this same declaration.
        if prev.span == span {
            return;
        }
        r.dcx()
            .struct_span_err(span, format!("the name `{name}` is defined multiple times"))
            .with_code(ErrCode(255))
            .with_span_label(prev.span, format!("the {} `{name}` is defined here", prev.res.descr()))
            .with_span_label(span, format!("`{name}` re-exported here"))
            .emit();
        return;
    }
    r.modules.get_mut(&module).unwrap().bindings.insert((name.name, ns), Binding { res, vis, span });
}

fn bind_import(
    r: &mut Resolver<'_>,
    module: LocalDefId,
    file: usize,
    name: Ident,
    ns: Namespace,
    res: Res,
    span: vsc_span::Span,
) {
    if let Some(item) = r.modules[&module].bindings.get(&(name.name, ns)).copied() {
        r.dcx()
            .struct_span_err(span, format!("the name `{name}` is defined multiple times"))
            .with_code(ErrCode(255))
            .with_span_label(item.span, format!("the {} `{name}` is defined here", item.res.descr()))
            .with_span_label(span, format!("`{name}` imported here"))
            .with_help("rename the import: `import other from \"path\"`")
            .emit();
        return;
    }
    let scope = &mut r.modules.get_mut(&module).unwrap().files[file];
    if let Some(&(_, prev)) = scope.imports.get(&(name.name, ns)) {
        r.dcx()
            .struct_span_err(span, format!("the name `{name}` is imported multiple times"))
            .with_code(ErrCode(252))
            .with_span_label(prev, format!("previous import of `{name}` here"))
            .with_span_label(span, format!("`{name}` reimported here"))
            .emit();
        return;
    }
    scope.imports.insert((name.name, ns), (res, span));
}

fn walk_children(r: &mut Resolver<'_>, start: LocalDefId, segments: &[&str], import: &Import) -> Res {
    let mut current = (start, DefKind::Mod);
    for (i, seg) in segments.iter().enumerate() {
        match step(r, current.0, seg, i + 1 == segments.len()) {
            Some(next) => current = next,
            None => {
                let parent = r.modules[&current.0].name.to_string();
                let label = missing_step_label(r, current.0, seg, &parent);
                r.dcx()
                    .struct_span_err(import.path_span, format!("unresolved import `{}`", import.path))
                    .with_code(ErrCode(432))
                    .with_span_label(import.path_span, label)
                    .emit();
                return Res::Err;
            }
        }
    }
    Res::Def(current.1, current.0.to_def_id())
}

/// One step of an import path: a child package, or, as the last step, a
/// public enum in the package, so its variants can be imported by name
/// (`import { Some, None } from "option/Option"`, Rust's
/// `use core::option::Option::{Some, None}`).
fn step(r: &Resolver<'_>, current: LocalDefId, seg: &str, last: bool) -> Option<(LocalDefId, DefKind)> {
    let name = Symbol::intern(seg);
    let module = &r.modules[&current];
    if let Some(&child) = module.children.get(&name) {
        return Some((child, DefKind::Mod));
    }
    if !last || module.kind != DefKind::Mod {
        return None;
    }
    match module.bindings.get(&(name, Namespace::TypeNS)) {
        Some(b) if matches!(b.vis, Visibility::Public) => match b.res {
            Res::Def(DefKind::Enum, def) => {
                let def = def.as_local()?;
                r.modules.contains_key(&def).then_some((def, DefKind::Enum))
            }
            _ => None,
        },
        _ => None,
    }
}

/// Why `seg` isn't a step from `current`: no such package, or an item
/// that a path can only end in.
fn missing_step_label(r: &Resolver<'_>, current: LocalDefId, seg: &str, parent: &str) -> String {
    let binding = r.modules[&current].bindings.get(&(Symbol::intern(seg), Namespace::TypeNS));
    match binding.map(|b| b.res) {
        Some(Res::Def(DefKind::Enum, _)) => format!("`{seg}` is an enum: an import path can only end in one"),
        Some(res @ Res::Def(..)) => format!("`{seg}` is a {} in `{parent}`, not a package", res.descr()),
        _ => format!("no package `{seg}` in `{parent}`"),
    }
}

/// Goes `up` packages above `module` for `../`, stopping at the crate root.
fn climb(r: &mut Resolver<'_>, module: LocalDefId, up: usize, import: &Import) -> Option<LocalDefId> {
    let mut current = module;
    for _ in 0..up {
        match r.modules[&current].parent {
            Some(parent) => current = parent,
            None => {
                r.dcx()
                    .struct_span_err(import.path_span, format!("unresolved import `{}`", import.path))
                    .with_code(ErrCode(432))
                    .with_span_label(import.path_span, "`../` goes above the module root")
                    .with_note("`../` reaches this module's other packages; import another module by its name")
                    .emit();
                return None;
            }
        }
    }
    Some(current)
}

/// A bare path: this crate by its own name, an official package passed with
/// `--extern`, or the standard library.
impl Resolver<'_> {
    /// The package `import "NAME"` names, for a one-segment `NAME`: a
    /// dependency, or one of the standard library's packages.
    pub(crate) fn package_named(&self, name: Symbol) -> Option<LocalDefId> {
        if name == self.crate_name {
            return Some(CRATE_DEF_ID);
        }
        if let Some(&root) = self.extern_crates.get(&name) {
            return Some(root);
        }
        [sym::std, sym::alloc, sym::core].iter().filter_map(|k| self.extern_crates.get(k)).find_map(|root| {
            self.modules[root].children.get(&name).copied()
        })
    }
}

fn resolve_bare(r: &mut Resolver<'_>, module: LocalDefId, segments: &[&str], import: &Import) -> Res {
    let first = Symbol::intern(segments[0]);
    // A crate imports its own packages by its own name (`"core/option"` inside `core`).
    let mut own_root = module;
    while let Some(parent) = r.modules[&own_root].parent {
        own_root = parent;
    }
    let own_name = if own_root == CRATE_DEF_ID { r.crate_name } else { r.modules[&own_root].name };
    if first == own_name {
        return walk_children(r, own_root, &segments[1..], import);
    }
    // The standard library's own crates name each other: `std` imports
    // `"core/fmt"`, as Rust's `std` uses `core::fmt`.
    let std_crates = [sym::std, sym::core, sym::alloc];
    if std_crates.contains(&first)
        && std_crates.contains(&own_name)
        && let Some(&root) = r.extern_crates.get(&first)
    {
        return walk_children(r, root, &segments[1..], import);
    }
    // The old spellings: `std/fs`, `core/option`, `alloc/vec`.
    if std_crates.contains(&first) {
        let rest = segments[1..].join("/");
        let mut err = r
            .dcx()
            .struct_span_err(import.path_span, format!("unresolved import `{}`", import.path))
            .with_code(ErrCode(432))
            .with_span_label(import.path_span, format!("standard library paths don't start with `{first}/`"));
        if rest.is_empty() {
            err.help("import a package from it directly: `import \"fs\"`, `import \"sync/atomic\"`");
        } else {
            err.help(format!("write `import \"{rest}\"`"));
        }
        err.emit();
        return Res::Err;
    }
    if let Some(&root) = r.extern_crates.get(&first) {
        return walk_children(r, root, &segments[1..], import);
    }
    let local_folder = r.modules[&module].children.contains_key(&first);
    // The standard library: `std`'s packages, then `alloc`'s and `core`'s,
    // as Rust's `std` re-exports theirs.
    let roots: Vec<LocalDefId> = [sym::std, sym::alloc, sym::core].iter().filter_map(|k| r.extern_crates.get(k).copied()).collect();
    let Some(&std_root) = roots.iter().find(|root| r.modules[root].children.contains_key(&first)).or(roots.first()) else {
        report_missing_package(r, segments[0], import, local_folder);
        return Res::Err;
    };
    let mut current = (std_root, DefKind::Mod);
    for (i, seg) in segments.iter().enumerate() {
        match step(r, current.0, seg, i + 1 == segments.len()) {
            Some(next) => current = next,
            None if i == 0 => {
                report_missing_package(r, seg, import, local_folder);
                return Res::Err;
            }
            None => {
                let parent = segments[..i].join("/");
                let mut err = r
                    .dcx()
                    .struct_span_err(import.path_span, format!("unresolved import `{}`", import.path))
                    .with_code(ErrCode(432))
                    .with_span_label(import.path_span, missing_step_label(r, current.0, seg, &parent));
                // Go's `net/http`: in Vertex, `http` is its own package.
                if import.path.as_str() == "net/http" {
                    err.help("`http` is its own package: `import \"http\"`");
                }
                err.emit();
                return Res::Err;
            }
        }
    }
    Res::Def(current.1, current.0.to_def_id())
}

/// A package that is neither in the standard library nor passed as a dependency.
fn report_missing_package(r: &mut Resolver<'_>, name: &str, import: &Import, local_folder: bool) {
    let key = Symbol::intern(name);
    if !r.missing_crates.insert(key) {
        return;
    }
    let std_loaded = r.extern_crates.contains_key(&sym::std);
    let known_std = !std_loaded && STD_PACKAGES.contains(&name);
    let label = if known_std {
        "the standard library isn't available yet"
    } else {
        "not in the standard library or this module's dependencies"
    };
    let mut err = r
        .dcx()
        .struct_span_err(import.path_span, format!("can't find package `{name}`"))
        .with_code(ErrCode(463))
        .with_span_label(import.path_span, label);
    if known_std {
        err.note(format!("`{name}` is part of the standard library, which vsc can't build yet"));
        err.note("until then, only `core`'s packages can be imported, such as `\"option\"` and `\"sync/atomic\"`");
    } else if !std_loaded && !name.starts_with('@') {
        err.note("vsc can't build the standard library yet, so only `core`'s packages can be imported, such as `\"option\"` and `\"sync/atomic\"`");
    }
    if name == "net" && import.path.as_str() == "net/http" {
        err.help("`http` is its own package: `import \"http\"`");
    } else if !known_std {
        err.help(format!("add it to `vs.mod` with `vertex add {name}`, or pass `--extern {name}=PATH`"));
    }
    if local_folder {
        err.help(format!("to import this package's own `{name}` folder, write `\"./{name}\"`"));
    }
    err.emit();
}

fn is_ident(s: &str) -> bool {
    let mut chars = s.chars();
    matches!(chars.next(), Some(c) if c == '_' || c.is_alphabetic()) && chars.all(|c| c == '_' || c.is_alphanumeric())
}

fn is_mod_segment(s: &str) -> bool {
    let mut chars = s.chars();
    matches!(chars.next(), Some(c) if c == '_' || c.is_alphabetic())
        && chars.all(|c| c == '_' || c == '-' || c.is_alphanumeric())
}
