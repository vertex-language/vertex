//! Looking names up in packages and files (rustc's `ident.rs`).

use vsc_hir::def::{DefKind, Namespace, PrimTy, Res};
use vsc_span::def_id::{CRATE_DEF_ID, LocalDefId};
use vsc_span::{Ident, Span, Symbol, sym};

use crate::{Binding, Resolver, Visibility};

impl Resolver<'_> {
    pub(crate) fn module_binding(&self, module: LocalDefId, name: Symbol, ns: Namespace) -> Option<Binding> {
        self.modules.get(&module)?.bindings.get(&(name, ns)).copied()
    }

    /// As [`Self::module_binding`], for a name that may be a macro's.
    pub(crate) fn module_binding_of(&self, module: LocalDefId, ident: Ident, ns: Namespace) -> Option<Binding> {
        if ident.span.ctxt().is_root() || self.modules.get(&module)?.kind != DefKind::Mod {
            return self.module_binding(module, ident.name, ns);
        }
        ident.item_scopes().into_iter().find_map(|(key, _)| self.module_binding(module, key, ns))
    }

    pub(crate) fn written_in(&self, span: Span, package: LocalDefId) -> LocalDefId {
        crate::written_in(&self.macro_homes, span, package)
    }

    /// The `prelude` package of `std` (or of `core`, until `std` can be
    /// built), as Rust injects `use std::prelude::rust_2024::*`. A crate
    /// marked `@noCore` gets none, unless it is the standard library itself.
    pub(crate) fn find_prelude(&self) -> Option<LocalDefId> {
        let prelude = Symbol::intern("prelude");
        let mut roots: Vec<LocalDefId> = Vec::new();
        for k in [sym::std, sym::core] {
            if let Some(&root) = self.extern_crates.get(&k) {
                roots.push(root);
            } else if self.crate_name == k {
                roots.push(CRATE_DEF_ID);
            }
        }
        roots.into_iter().find_map(|root| self.modules.get(&root)?.children.get(&prelude).copied())
    }

    /// A name from the prelude: the prelude package's public items and the
    /// names its files import (the prelude's imports are its exports, as
    /// Rust's prelude is a list of `pub use`).
    pub(crate) fn prelude_res(&self, name: Symbol, ns: Namespace) -> Option<Res> {
        let module = self.modules.get(&self.prelude?)?;
        if let Some(b) = module.bindings.get(&(name, ns))
            && matches!(b.vis, Visibility::Public)
        {
            return Some(b.res);
        }
        module.files.iter().find_map(|f| f.imports.get(&(name, ns)).map(|&(res, _)| res))
    }

    pub(crate) fn import_res(&self, package: LocalDefId, file: usize, name: Symbol, ns: Namespace) -> Option<Res> {
        self.modules.get(&package)?.files.get(file)?.imports.get(&(name, ns)).map(|&(res, _)| res)
    }
}

/// Built-in calls (exception 12).
pub(crate) fn builtin_value(name: Symbol) -> Option<Res> {
    let builtins = [
        sym::print,
        sym::println,
        sym::eprint,
        sym::eprintln,
        sym::format,
        sym::error,
        sym::writeln,
        sym::debugAssert,
        sym::debugAssertEq,
        sym::debugAssertNe,
        sym::dbg,
        sym::stringify,
        sym::includeStr,
        sym::includeBytes,
        sym::compileError,
        sym::vec,
        sym::assert,
        sym::assertEq,
        sym::assertNe,
        sym::panic,
        sym::todo,
        sym::unreachable,
        sym::asm,
        sym::nakedAsm,
        sym::globalAsm,
    ];
    builtins.contains(&name).then_some(Res::Builtin(name))
}

/// Built-in types: the primitives (exception 2), `cstring`, and C's types.
pub(crate) fn builtin_type(name: Symbol) -> Option<Res> {
    if let Some(p) = PrimTy::from_name(name) {
        return Some(Res::PrimTy(p));
    }
    let c_types = [
        sym::cstring,
        sym::c_char,
        sym::c_schar,
        sym::c_uchar,
        sym::c_short,
        sym::c_ushort,
        sym::c_int,
        sym::c_uint,
        sym::c_long,
        sym::c_ulong,
        sym::c_longlong,
        sym::c_ulonglong,
        sym::c_float,
        sym::c_double,
        sym::c_void,
    ];
    c_types.contains(&name).then_some(Res::BuiltinTy(name))
}
