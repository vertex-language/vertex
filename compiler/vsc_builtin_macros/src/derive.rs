//! Built-in `@derive(...)` expansion (rustc's `rustc_builtin_macros::deriving`).
//!
//! Expands `@derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default)`
//! on `struct`, `enum` and `class` items into standard `implement` blocks,
//! adding file-local mangled imports for the referenced standard packages so
//! derived items need no manual imports and cannot clash with user names.

use std::collections::BTreeSet;
use std::fmt::Write;

use vsc_ast::*;
use vsc_ast_pretty::pprust;
use vsc_session::ParseSess;
use vsc_span::{FileName, Ident, Span};

/// Expands all `@derive(...)` attributes across `krate`.
pub(crate) fn expand_derives(psess: &ParseSess, krate: &mut Crate) {
    // Only expand derives when the standard library is available (not `@noCore`,
    // unless this crate itself is `core`).
    let has_core = krate.root.name.name.as_str() == "core"
        || krate.extern_crates.iter().any(|e| e.name.name.as_str() == "core")
        || krate.loaded_crates.iter().any(|n| n.as_str() == "core");
    let is_std_crate = matches!(krate.root.name.name.as_str(), "core" | "alloc" | "std");
    expand_package(psess, &mut krate.root, has_core, is_std_crate);
    for ext in &mut krate.extern_crates {
        let ext_is_std = matches!(ext.name.name.as_str(), "core" | "alloc" | "std");
        expand_package(psess, ext, has_core || ext_is_std, ext_is_std);
    }
}

fn expand_package(psess: &ParseSess, pkg: &mut Package, has_core: bool, is_std_crate: bool) {
    for file in &mut pkg.files {
        expand_file(psess, file, has_core, is_std_crate);
    }
    for child in &mut pkg.children {
        expand_package(psess, child, has_core, is_std_crate);
    }
}

fn expand_file(psess: &ParseSess, file: &mut SourceFile, has_core: bool, is_std_crate: bool) {
    if !has_core {
        return;
    }
    let mut needed_pkgs: BTreeSet<&'static str> = BTreeSet::new();
    let mut generated_code = String::new();

    for item in &mut file.items {
        let mut derive_traits: Vec<(String, Span)> = Vec::new();
        let mut kept_attrs = Vec::with_capacity(item.attrs.len());
        for attr in std::mem::take(&mut item.attrs) {
            if attr.name().is_some_and(|n| n.as_str() == "derive") {
                if let AttrKind::Normal(n) = &attr.kind {
                    if let AttrArgs::Delimited(d) = &n.args {
                        for (name, sp) in parse_derive_list(&d.tokens) {
                            derive_traits.push((name, sp));
                        }
                    } else {
                        psess
                            .dcx
                            .struct_span_err(attr.span, "`@derive` expects a list of traits: `@derive(Debug, Clone)`")
                            .emit();
                    }
                }
            } else {
                kept_attrs.push(attr);
            }
        }
        item.attrs = kept_attrs;
        if derive_traits.is_empty() {
            continue;
        }
        for (trait_name, sp) in derive_traits {
            generate_derive(psess, item, &trait_name, sp, &mut needed_pkgs, &mut generated_code);
        }
    }

    if generated_code.is_empty() {
        return;
    }

    let mut full = String::new();
    let prefix = if is_std_crate { "core/" } else { "" };
    for pkg in &needed_pkgs {
        let _ = writeln!(full, "import __vsc_derive_{pkg} from \"{prefix}{pkg}\"");
    }
    full.push('\n');
    full.push_str(&generated_code);

    let parsed = vsc_parse::parse_source_str(psess, FileName::Custom("derive".to_string()), full);
    file.imports.extend(parsed.imports);
    file.items.extend(parsed.items);
}

fn parse_derive_list(tts: &[tokenstream::TokenTree]) -> Vec<(String, Span)> {
    let mut out = Vec::new();
    let mut current = String::new();
    let mut cur_span: Option<Span> = None;
    for tt in tts {
        if let tokenstream::TokenTree::Token(tok) = tt {
            match tok.kind {
                token::TokenKind::Comma => {
                    if !current.is_empty() {
                        out.push((std::mem::take(&mut current), cur_span.take().unwrap_or(tok.span)));
                    }
                }
                token::TokenKind::Ident(sym, _) => {
                    if cur_span.is_none() {
                        cur_span = Some(tok.span);
                    }
                    if !current.is_empty() {
                        current.push('.');
                    }
                    current.push_str(sym.as_str());
                }
                token::TokenKind::Dot => {}
                _ => {}
            }
        }
    }
    if !current.is_empty() {
        out.push((current, cur_span.unwrap_or(vsc_span::DUMMY_SP)));
    }
    out
}

enum TargetKind<'a> {
    Struct { ident: Ident, generics: &'a Generics, data: &'a VariantData, is_class: bool },
    Enum { ident: Ident, generics: &'a Generics, def: &'a EnumDef },
}

fn generate_derive(
    psess: &ParseSess,
    item: &Item,
    trait_name: &str,
    span: Span,
    pkgs: &mut BTreeSet<&'static str>,
    out: &mut String,
) {
    let target = match &item.kind {
        ItemKind::Struct(ident, generics, data) => {
            TargetKind::Struct { ident: *ident, generics, data, is_class: false }
        }
        ItemKind::Class(ident, generics, data) => {
            TargetKind::Struct { ident: *ident, generics, data, is_class: true }
        }
        ItemKind::Enum(ident, generics, def) => TargetKind::Enum { ident: *ident, generics, def },
        _ => {
            psess
                .dcx
                .struct_span_err(span, "`@derive` can only be applied to `struct`, `enum`, or `class`")
                .emit();
            return;
        }
    };

    let short = trait_name.rsplit('.').next().unwrap_or(trait_name);
    match short {
        "Copy" => derive_copy(psess, &target, span, pkgs, out),
        "Clone" => derive_clone(&target, pkgs, out),
        "Debug" => derive_debug(&target, pkgs, out),
        "PartialEq" => derive_partial_eq(&target, pkgs, out),
        "Eq" => derive_eq(&target, pkgs, out),
        "PartialOrd" => derive_partial_ord(&target, pkgs, out),
        "Ord" => derive_ord(&target, pkgs, out),
        "Hash" => derive_hash(&target, pkgs, out),
        "Default" => derive_default(psess, &target, span, pkgs, out),
        other => {
            psess
                .dcx
                .struct_span_err(span, format!("unknown derive trait `{other}`"))
                .with_help("supported traits are: Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default")
                .emit();
        }
    }
}

fn format_generic_bound(b: &GenericBound) -> String {
    match b {
        GenericBound::Trait(ptr) => pprust::path_to_string(&ptr.trait_ref.path),
        GenericBound::Outlives(lt) => lt.ident.as_str().to_string(),
        GenericBound::Use(ids, _) => {
            let parts: Vec<&str> = ids.iter().map(|i| i.as_str()).collect();
            format!("use<{}>", parts.join(", "))
        }
    }
}

fn format_where_predicate(pred: &WherePredicate) -> Option<String> {
    match &pred.kind {
        WherePredicateKind::BoundPredicate { bounded_ty, bounds, .. } => {
            let bs: Vec<String> = bounds.iter().map(format_generic_bound).collect();
            Some(format!("{}: {}", pprust::ty_to_string(bounded_ty), bs.join(" + ")))
        }
    }
}

/// Formats `implement<params> Trait for Name<args> where ...`.
fn impl_header(
    ident: Ident,
    generics: &Generics,
    trait_path: &str,
    bound_trait: &str,
) -> (String, String) {
    let mut decl_params = Vec::new();
    let mut use_args = Vec::new();
    let mut type_param_names = Vec::new();
    for p in &generics.params {
        match &p.kind {
            GenericParamKind::Lifetime => {
                let s = p.ident.as_str().to_string();
                decl_params.push(s.clone());
                use_args.push(s);
            }
            GenericParamKind::Type { .. } => {
                let name = p.ident.as_str().to_string();
                type_param_names.push(name.clone());
                if p.bounds.is_empty() {
                    decl_params.push(name.clone());
                } else {
                    let b: Vec<String> = p.bounds.iter().map(format_generic_bound).collect();
                    decl_params.push(format!("{name}: {}", b.join(" + ")));
                }
                use_args.push(name);
            }
            GenericParamKind::Const { ty, .. } => {
                let name = p.ident.as_str().to_string();
                decl_params.push(format!("const {name}: {}", pprust::ty_to_string(ty)));
                use_args.push(name);
            }
        }
    }

    let impl_generics = if decl_params.is_empty() {
        String::new()
    } else {
        format!("<{}>", decl_params.join(", "))
    };
    let self_ty = if use_args.is_empty() {
        ident.as_str().to_string()
    } else {
        format!("{}<{}>", ident.as_str(), use_args.join(", "))
    };

    let mut where_preds: Vec<String> = Vec::new();
    for pred in &generics.where_clause.predicates {
        if let Some(s) = format_where_predicate(pred) {
            where_preds.push(s);
        }
    }
    for tp in &type_param_names {
        where_preds.push(format!("{tp}: {bound_trait}"));
    }
    let where_str = if where_preds.is_empty() {
        String::new()
    } else {
        format!(" where {}", where_preds.join(", "))
    };
    (format!("implement{impl_generics} {trait_path} for {self_ty}{where_str}"), self_ty)
}

fn target_ident_generics<'a>(t: &'a TargetKind<'a>) -> (Ident, &'a Generics) {
    match t {
        TargetKind::Struct { ident, generics, .. } | TargetKind::Enum { ident, generics, .. } => {
            (*ident, *generics)
        }
    }
}

fn derive_copy(
    psess: &ParseSess,
    target: &TargetKind<'_>,
    span: Span,
    pkgs: &mut BTreeSet<&'static str>,
    out: &mut String,
) {
    if let TargetKind::Struct { is_class: true, ident, .. } = target {
        psess
            .dcx
            .struct_span_err(span, format!("`Copy` cannot be derived for class `{ident}`"))
            .with_note("classes are already shared on assignment via reference counting")
            .emit();
        return;
    }
    pkgs.insert("marker");
    let (ident, generics) = target_ident_generics(target);
    let (hdr, _) = impl_header(ident, generics, "__vsc_derive_marker.Copy", "__vsc_derive_marker.Copy");
    let _ = writeln!(out, "{hdr} {{}}");
}

fn derive_clone(target: &TargetKind<'_>, pkgs: &mut BTreeSet<&'static str>, out: &mut String) {
    pkgs.insert("clone");
    let (ident, generics) = target_ident_generics(target);
    let (hdr, self_ty) =
        impl_header(ident, generics, "__vsc_derive_clone.Clone", "__vsc_derive_clone.Clone");
    let _ = writeln!(out, "{hdr} {{");
    let _ = writeln!(out, "    func clone(&self) -> {self_ty} {{");
    match target {
        TargetKind::Struct { ident, data, .. } => {
            let name = ident.as_str();
            match data {
                VariantData::Unit(_) => {
                    let _ = writeln!(out, "        {name}");
                }
                VariantData::Tuple(fields, _) => {
                    let parts: Vec<String> = (0..fields.len())
                        .map(|i| format!("__vsc_derive_clone.Clone.clone(&self.{i})"))
                        .collect();
                    let _ = writeln!(out, "        {name}({})", parts.join(", "));
                }
                VariantData::Struct { fields } => {
                    let parts: Vec<String> = fields
                        .iter()
                        .map(|f| {
                            let fnm = f.ident.unwrap().as_str();
                            format!("{fnm}: __vsc_derive_clone.Clone.clone(&self.{fnm})")
                        })
                        .collect();
                    let _ = writeln!(out, "        {name} {{ {} }}", parts.join(", "));
                }
            }
        }
        TargetKind::Enum { ident, def, .. } => {
            let name = ident.as_str();
            let _ = writeln!(out, "        match self {{");
            for v in &def.variants {
                let vn = v.ident.as_str();
                match &v.data {
                    VariantData::Unit(_) => {
                        let _ = writeln!(out, "            {name}.{vn} => {name}.{vn}");
                    }
                    VariantData::Tuple(fields, _) => {
                        let pats: Vec<String> = (0..fields.len()).map(|i| format!("__f{i}")).collect();
                        let args: Vec<String> = (0..fields.len())
                            .map(|i| format!("__vsc_derive_clone.Clone.clone(__f{i})"))
                            .collect();
                        let _ = writeln!(
                            out,
                            "            {name}.{vn}({}) => {name}.{vn}({})",
                            pats.join(", "),
                            args.join(", ")
                        );
                    }
                    VariantData::Struct { fields } => {
                        let pats: Vec<String> =
                            fields.iter().map(|f| f.ident.unwrap().as_str().to_string()).collect();
                        let args: Vec<String> = pats
                            .iter()
                            .map(|fnm| format!("{fnm}: __vsc_derive_clone.Clone.clone({fnm})"))
                            .collect();
                        let _ = writeln!(
                            out,
                            "            {name}.{vn} {{ {} }} => {name}.{vn} {{ {} }}",
                            pats.join(", "),
                            args.join(", ")
                        );
                    }
                }
            }
            let _ = writeln!(out, "        }}");
        }
    }
    let _ = writeln!(out, "    }}");
    let _ = writeln!(out, "}}");
}

fn derive_debug(target: &TargetKind<'_>, pkgs: &mut BTreeSet<&'static str>, out: &mut String) {
    pkgs.insert("fmt");
    let (ident, generics) = target_ident_generics(target);
    let (hdr, _) = impl_header(ident, generics, "__vsc_derive_fmt.Debug", "__vsc_derive_fmt.Debug");
    let _ = writeln!(out, "{hdr} {{");
    let _ = writeln!(
        out,
        "    func fmt(&self, __f: &mut __vsc_derive_fmt.Formatter) -> __vsc_derive_fmt.Result {{"
    );
    match target {
        TargetKind::Struct { ident, data, .. } => {
            let name = ident.as_str();
            match data {
                VariantData::Unit(_) => {
                    let _ = writeln!(out, "        __f.writeStr(\"{name}\")");
                }
                VariantData::Tuple(fields, _) => {
                    let _ = writeln!(out, "        var __b = __f.debugTuple(\"{name}\")");
                    for i in 0..fields.len() {
                        let _ = writeln!(out, "        __b.field(&self.{i})");
                    }
                    let _ = writeln!(out, "        __b.finish()");
                }
                VariantData::Struct { fields } => {
                    let _ = writeln!(out, "        var __b = __f.debugStruct(\"{name}\")");
                    for f in fields {
                        let fnm = f.ident.unwrap().as_str();
                        let _ = writeln!(out, "        __b.field(\"{fnm}\", &self.{fnm})");
                    }
                    let _ = writeln!(out, "        __b.finish()");
                }
            }
        }
        TargetKind::Enum { ident, def, .. } => {
            let name = ident.as_str();
            let _ = writeln!(out, "        match self {{");
            for v in &def.variants {
                let vn = v.ident.as_str();
                match &v.data {
                    VariantData::Unit(_) => {
                        let _ = writeln!(out, "            {name}.{vn} => __f.writeStr(\"{vn}\")");
                    }
                    VariantData::Tuple(fields, _) => {
                        let pats: Vec<String> = (0..fields.len()).map(|i| format!("__f{i}")).collect();
                        let _ = writeln!(out, "            {name}.{vn}({}) => {{", pats.join(", "));
                        let _ = writeln!(out, "                var __b = __f.debugTuple(\"{vn}\")");
                        for i in 0..fields.len() {
                            let _ = writeln!(out, "                __b.field(__f{i})");
                        }
                        let _ = writeln!(out, "                __b.finish()");
                        let _ = writeln!(out, "            }}");
                    }
                    VariantData::Struct { fields } => {
                        let pats: Vec<String> =
                            fields.iter().map(|f| f.ident.unwrap().as_str().to_string()).collect();
                        let _ =
                            writeln!(out, "            {name}.{vn} {{ {} }} => {{", pats.join(", "));
                        let _ = writeln!(out, "                var __b = __f.debugStruct(\"{vn}\")");
                        for fnm in &pats {
                            let _ = writeln!(out, "                __b.field(\"{fnm}\", {fnm})");
                        }
                        let _ = writeln!(out, "                __b.finish()");
                        let _ = writeln!(out, "            }}");
                    }
                }
            }
            let _ = writeln!(out, "        }}");
        }
    }
    let _ = writeln!(out, "    }}");
    let _ = writeln!(out, "}}");
}

fn derive_partial_eq(target: &TargetKind<'_>, pkgs: &mut BTreeSet<&'static str>, out: &mut String) {
    pkgs.insert("cmp");
    let (ident, generics) = target_ident_generics(target);
    let (hdr, self_ty) =
        impl_header(ident, generics, "__vsc_derive_cmp.PartialEq", "__vsc_derive_cmp.PartialEq");
    let _ = writeln!(out, "{hdr} {{");
    let _ = writeln!(out, "    func eq(&self, __other: &{self_ty}) -> bool {{");
    match target {
        TargetKind::Struct { data, .. } => match data {
            VariantData::Unit(_) => {
                let _ = writeln!(out, "        true");
            }
            VariantData::Tuple(fields, _) => {
                if fields.is_empty() {
                    let _ = writeln!(out, "        true");
                } else {
                    let parts: Vec<String> = (0..fields.len())
                        .map(|i| format!("__vsc_derive_cmp.PartialEq.eq(&self.{i}, &__other.{i})"))
                        .collect();
                    let _ = writeln!(out, "        {}", parts.join(" && "));
                }
            }
            VariantData::Struct { fields } => {
                if fields.is_empty() {
                    let _ = writeln!(out, "        true");
                } else {
                    let parts: Vec<String> = fields
                        .iter()
                        .map(|f| {
                            let fnm = f.ident.unwrap().as_str();
                            format!("__vsc_derive_cmp.PartialEq.eq(&self.{fnm}, &__other.{fnm})")
                        })
                        .collect();
                    let _ = writeln!(out, "        {}", parts.join(" && "));
                }
            }
        },
        TargetKind::Enum { ident, def, .. } => {
            let name = ident.as_str();
            let _ = writeln!(out, "        match (self, __other) {{");
            for v in &def.variants {
                let vn = v.ident.as_str();
                match &v.data {
                    VariantData::Unit(_) => {
                        let _ = writeln!(out, "            ({name}.{vn}, {name}.{vn}) => true");
                    }
                    VariantData::Tuple(fields, _) => {
                        let lp: Vec<String> = (0..fields.len()).map(|i| format!("__a{i}")).collect();
                        let rp: Vec<String> = (0..fields.len()).map(|i| format!("__b{i}")).collect();
                        let cond = if fields.is_empty() {
                            "true".to_string()
                        } else {
                            (0..fields.len())
                                .map(|i| format!("__vsc_derive_cmp.PartialEq.eq(__a{i}, __b{i})"))
                                .collect::<Vec<_>>()
                                .join(" && ")
                        };
                        let _ = writeln!(
                            out,
                            "            ({name}.{vn}({}), {name}.{vn}({})) => {cond}",
                            lp.join(", "),
                            rp.join(", ")
                        );
                    }
                    VariantData::Struct { fields } => {
                        let lp: Vec<String> = fields
                            .iter()
                            .enumerate()
                            .map(|(i, f)| format!("{}: __a{i}", f.ident.unwrap().as_str()))
                            .collect();
                        let rp: Vec<String> = fields
                            .iter()
                            .enumerate()
                            .map(|(i, f)| format!("{}: __b{i}", f.ident.unwrap().as_str()))
                            .collect();
                        let cond = if fields.is_empty() {
                            "true".to_string()
                        } else {
                            (0..fields.len())
                                .map(|i| format!("__vsc_derive_cmp.PartialEq.eq(__a{i}, __b{i})"))
                                .collect::<Vec<_>>()
                                .join(" && ")
                        };
                        let _ = writeln!(
                            out,
                            "            ({name}.{vn} {{ {} }}, {name}.{vn} {{ {} }}) => {cond}",
                            lp.join(", "),
                            rp.join(", ")
                        );
                    }
                }
            }
            if def.variants.len() > 1 {
                let _ = writeln!(out, "            _ => false");
            }
            let _ = writeln!(out, "        }}");
        }
    }
    let _ = writeln!(out, "    }}");
    let _ = writeln!(out, "}}");
}

fn derive_eq(target: &TargetKind<'_>, pkgs: &mut BTreeSet<&'static str>, out: &mut String) {
    pkgs.insert("cmp");
    let (ident, generics) = target_ident_generics(target);
    let (hdr, _) = impl_header(ident, generics, "__vsc_derive_cmp.Eq", "__vsc_derive_cmp.Eq");
    let _ = writeln!(out, "{hdr} {{}}");
}

fn emit_enum_discriminant_fn(name: &str, def: &EnumDef, var_name: &str, scrutinee: &str, out: &mut String) {
    let _ = writeln!(out, "        let {var_name}: uint = match {scrutinee} {{");
    for (idx, v) in def.variants.iter().enumerate() {
        let vn = v.ident.as_str();
        match &v.data {
            VariantData::Unit(_) => {
                let _ = writeln!(out, "            {name}.{vn} => {idx}");
            }
            VariantData::Tuple(..) => {
                let _ = writeln!(out, "            {name}.{vn}(..) => {idx}");
            }
            VariantData::Struct { .. } => {
                let _ = writeln!(out, "            {name}.{vn} {{ .. }} => {idx}");
            }
        }
    }
    let _ = writeln!(out, "        }}");
}

fn derive_partial_ord(target: &TargetKind<'_>, pkgs: &mut BTreeSet<&'static str>, out: &mut String) {
    pkgs.insert("cmp");
    pkgs.insert("option");
    let (ident, generics) = target_ident_generics(target);
    let (hdr, self_ty) =
        impl_header(ident, generics, "__vsc_derive_cmp.PartialOrd", "__vsc_derive_cmp.PartialOrd");
    let _ = writeln!(out, "{hdr} {{");
    let _ = writeln!(
        out,
        "    func partialCmp(&self, __other: &{self_ty}) -> __vsc_derive_option.Option<__vsc_derive_cmp.Ordering> {{"
    );
    match target {
        TargetKind::Struct { data, .. } => {
            let fields: Vec<String> = match data {
                VariantData::Unit(_) => Vec::new(),
                VariantData::Tuple(fs, _) => (0..fs.len()).map(|i| i.to_string()).collect(),
                VariantData::Struct { fields } => {
                    fields.iter().map(|f| f.ident.unwrap().as_str().to_string()).collect()
                }
            };
            for fnm in &fields {
                let _ = writeln!(
                    out,
                    "        match __vsc_derive_cmp.PartialOrd.partialCmp(&self.{fnm}, &__other.{fnm}) {{"
                );
                let _ = writeln!(
                    out,
                    "            __vsc_derive_option.Option.Some(__vsc_derive_cmp.Ordering.Equal) => {{}}"
                );
                let _ = writeln!(out, "            __ord => return __ord");
                let _ = writeln!(out, "        }}");
            }
            let _ = writeln!(
                out,
                "        __vsc_derive_option.Option.Some(__vsc_derive_cmp.Ordering.Equal)"
            );
        }
        TargetKind::Enum { ident, def, .. } => {
            let name = ident.as_str();
            emit_enum_discriminant_fn(name, def, "__self_tag", "self", out);
            emit_enum_discriminant_fn(name, def, "__other_tag", "__other", out);
            let _ = writeln!(out, "        if __self_tag != __other_tag {{");
            let _ = writeln!(
                out,
                "            return __vsc_derive_cmp.PartialOrd.partialCmp(&__self_tag, &__other_tag)"
            );
            let _ = writeln!(out, "        }}");
            let _ = writeln!(out, "        match (self, __other) {{");
            for v in &def.variants {
                let vn = v.ident.as_str();
                match &v.data {
                    VariantData::Unit(_) => {
                        let _ = writeln!(
                            out,
                            "            ({name}.{vn}, {name}.{vn}) => __vsc_derive_option.Option.Some(__vsc_derive_cmp.Ordering.Equal)"
                        );
                    }
                    VariantData::Tuple(fields, _) => {
                        let lp: Vec<String> = (0..fields.len()).map(|i| format!("__a{i}")).collect();
                        let rp: Vec<String> = (0..fields.len()).map(|i| format!("__b{i}")).collect();
                        let _ = writeln!(
                            out,
                            "            ({name}.{vn}({}), {name}.{vn}({})) => {{",
                            lp.join(", "),
                            rp.join(", ")
                        );
                        for i in 0..fields.len() {
                            let _ = writeln!(
                                out,
                                "                match __vsc_derive_cmp.PartialOrd.partialCmp(__a{i}, __b{i}) {{"
                            );
                            let _ = writeln!(
                                out,
                                "                    __vsc_derive_option.Option.Some(__vsc_derive_cmp.Ordering.Equal) => {{}}"
                            );
                            let _ = writeln!(out, "                    __ord => return __ord");
                            let _ = writeln!(out, "                }}");
                        }
                        let _ = writeln!(
                            out,
                            "                __vsc_derive_option.Option.Some(__vsc_derive_cmp.Ordering.Equal)"
                        );
                        let _ = writeln!(out, "            }}");
                    }
                    VariantData::Struct { fields } => {
                        let lp: Vec<String> = fields
                            .iter()
                            .enumerate()
                            .map(|(i, f)| format!("{}: __a{i}", f.ident.unwrap().as_str()))
                            .collect();
                        let rp: Vec<String> = fields
                            .iter()
                            .enumerate()
                            .map(|(i, f)| format!("{}: __b{i}", f.ident.unwrap().as_str()))
                            .collect();
                        let _ = writeln!(
                            out,
                            "            ({name}.{vn} {{ {} }}, {name}.{vn} {{ {} }}) => {{",
                            lp.join(", "),
                            rp.join(", ")
                        );
                        for i in 0..fields.len() {
                            let _ = writeln!(
                                out,
                                "                match __vsc_derive_cmp.PartialOrd.partialCmp(__a{i}, __b{i}) {{"
                            );
                            let _ = writeln!(
                                out,
                                "                    __vsc_derive_option.Option.Some(__vsc_derive_cmp.Ordering.Equal) => {{}}"
                            );
                            let _ = writeln!(out, "                    __ord => return __ord");
                            let _ = writeln!(out, "                }}");
                        }
                        let _ = writeln!(
                            out,
                            "                __vsc_derive_option.Option.Some(__vsc_derive_cmp.Ordering.Equal)"
                        );
                        let _ = writeln!(out, "            }}");
                    }
                }
            }
            if def.variants.len() > 1 {
                let _ = writeln!(
                    out,
                    "            _ => __vsc_derive_option.Option.Some(__vsc_derive_cmp.Ordering.Equal)"
                );
            }
            let _ = writeln!(out, "        }}");
        }
    }
    let _ = writeln!(out, "    }}");
    let _ = writeln!(out, "}}");
}

fn derive_ord(target: &TargetKind<'_>, pkgs: &mut BTreeSet<&'static str>, out: &mut String) {
    pkgs.insert("cmp");
    let (ident, generics) = target_ident_generics(target);
    let (hdr, self_ty) =
        impl_header(ident, generics, "__vsc_derive_cmp.Ord", "__vsc_derive_cmp.Ord");
    let _ = writeln!(out, "{hdr} {{");
    let _ = writeln!(
        out,
        "    func cmp(&self, __other: &{self_ty}) -> __vsc_derive_cmp.Ordering {{"
    );
    match target {
        TargetKind::Struct { data, .. } => {
            let fields: Vec<String> = match data {
                VariantData::Unit(_) => Vec::new(),
                VariantData::Tuple(fs, _) => (0..fs.len()).map(|i| i.to_string()).collect(),
                VariantData::Struct { fields } => {
                    fields.iter().map(|f| f.ident.unwrap().as_str().to_string()).collect()
                }
            };
            for fnm in &fields {
                let _ = writeln!(
                    out,
                    "        match __vsc_derive_cmp.Ord.cmp(&self.{fnm}, &__other.{fnm}) {{"
                );
                let _ = writeln!(out, "            __vsc_derive_cmp.Ordering.Equal => {{}}");
                let _ = writeln!(out, "            __ord => return __ord");
                let _ = writeln!(out, "        }}");
            }
            let _ = writeln!(out, "        __vsc_derive_cmp.Ordering.Equal");
        }
        TargetKind::Enum { ident, def, .. } => {
            let name = ident.as_str();
            emit_enum_discriminant_fn(name, def, "__self_tag", "self", out);
            emit_enum_discriminant_fn(name, def, "__other_tag", "__other", out);
            let _ = writeln!(out, "        if __self_tag != __other_tag {{");
            let _ = writeln!(
                out,
                "            return __vsc_derive_cmp.Ord.cmp(&__self_tag, &__other_tag)"
            );
            let _ = writeln!(out, "        }}");
            let _ = writeln!(out, "        match (self, __other) {{");
            for v in &def.variants {
                let vn = v.ident.as_str();
                match &v.data {
                    VariantData::Unit(_) => {
                        let _ = writeln!(
                            out,
                            "            ({name}.{vn}, {name}.{vn}) => __vsc_derive_cmp.Ordering.Equal"
                        );
                    }
                    VariantData::Tuple(fields, _) => {
                        let lp: Vec<String> = (0..fields.len()).map(|i| format!("__a{i}")).collect();
                        let rp: Vec<String> = (0..fields.len()).map(|i| format!("__b{i}")).collect();
                        let _ = writeln!(
                            out,
                            "            ({name}.{vn}({}), {name}.{vn}({})) => {{",
                            lp.join(", "),
                            rp.join(", ")
                        );
                        for i in 0..fields.len() {
                            let _ = writeln!(
                                out,
                                "                match __vsc_derive_cmp.Ord.cmp(__a{i}, __b{i}) {{"
                            );
                            let _ = writeln!(
                                out,
                                "                    __vsc_derive_cmp.Ordering.Equal => {{}}"
                            );
                            let _ = writeln!(out, "                    __ord => return __ord");
                            let _ = writeln!(out, "                }}");
                        }
                        let _ = writeln!(out, "                __vsc_derive_cmp.Ordering.Equal");
                        let _ = writeln!(out, "            }}");
                    }
                    VariantData::Struct { fields } => {
                        let lp: Vec<String> = fields
                            .iter()
                            .enumerate()
                            .map(|(i, f)| format!("{}: __a{i}", f.ident.unwrap().as_str()))
                            .collect();
                        let rp: Vec<String> = fields
                            .iter()
                            .enumerate()
                            .map(|(i, f)| format!("{}: __b{i}", f.ident.unwrap().as_str()))
                            .collect();
                        let _ = writeln!(
                            out,
                            "            ({name}.{vn} {{ {} }}, {name}.{vn} {{ {} }}) => {{",
                            lp.join(", "),
                            rp.join(", ")
                        );
                        for i in 0..fields.len() {
                            let _ = writeln!(
                                out,
                                "                match __vsc_derive_cmp.Ord.cmp(__a{i}, __b{i}) {{"
                            );
                            let _ = writeln!(
                                out,
                                "                    __vsc_derive_cmp.Ordering.Equal => {{}}"
                            );
                            let _ = writeln!(out, "                    __ord => return __ord");
                            let _ = writeln!(out, "                }}");
                        }
                        let _ = writeln!(out, "                __vsc_derive_cmp.Ordering.Equal");
                        let _ = writeln!(out, "            }}");
                    }
                }
            }
            if def.variants.len() > 1 {
                let _ = writeln!(out, "            _ => __vsc_derive_cmp.Ordering.Equal");
            }
            let _ = writeln!(out, "        }}");
        }
    }
    let _ = writeln!(out, "    }}");
    let _ = writeln!(out, "}}");
}

fn derive_hash(target: &TargetKind<'_>, pkgs: &mut BTreeSet<&'static str>, out: &mut String) {
    pkgs.insert("hash");
    let (ident, generics) = target_ident_generics(target);
    let (hdr, _) = impl_header(ident, generics, "__vsc_derive_hash.Hash", "__vsc_derive_hash.Hash");
    let _ = writeln!(out, "{hdr} {{");
    let _ = writeln!(
        out,
        "    func hash<__H: __vsc_derive_hash.Hasher>(&self, __state: &mut __H) {{"
    );
    match target {
        TargetKind::Struct { data, .. } => match data {
            VariantData::Unit(_) => {}
            VariantData::Tuple(fields, _) => {
                for i in 0..fields.len() {
                    let _ = writeln!(out, "        __vsc_derive_hash.Hash.hash(&self.{i}, __state)");
                }
            }
            VariantData::Struct { fields } => {
                for f in fields {
                    let fnm = f.ident.unwrap().as_str();
                    let _ =
                        writeln!(out, "        __vsc_derive_hash.Hash.hash(&self.{fnm}, __state)");
                }
            }
        },
        TargetKind::Enum { ident, def, .. } => {
            let name = ident.as_str();
            let _ = writeln!(out, "        match self {{");
            for (idx, v) in def.variants.iter().enumerate() {
                let vn = v.ident.as_str();
                match &v.data {
                    VariantData::Unit(_) => {
                        let _ = writeln!(out, "            {name}.{vn} => __state.writeUint({idx})");
                    }
                    VariantData::Tuple(fields, _) => {
                        let pats: Vec<String> = (0..fields.len()).map(|i| format!("__f{i}")).collect();
                        let _ = writeln!(out, "            {name}.{vn}({}) => {{", pats.join(", "));
                        let _ = writeln!(out, "                __state.writeUint({idx})");
                        for i in 0..fields.len() {
                            let _ = writeln!(
                                out,
                                "                __vsc_derive_hash.Hash.hash(__f{i}, __state)"
                            );
                        }
                        let _ = writeln!(out, "            }}");
                    }
                    VariantData::Struct { fields } => {
                        let pats: Vec<String> =
                            fields.iter().map(|f| f.ident.unwrap().as_str().to_string()).collect();
                        let _ =
                            writeln!(out, "            {name}.{vn} {{ {} }} => {{", pats.join(", "));
                        let _ = writeln!(out, "                __state.writeUint({idx})");
                        for fnm in &pats {
                            let _ = writeln!(
                                out,
                                "                __vsc_derive_hash.Hash.hash({fnm}, __state)"
                            );
                        }
                        let _ = writeln!(out, "            }}");
                    }
                }
            }
            let _ = writeln!(out, "        }}");
        }
    }
    let _ = writeln!(out, "    }}");
    let _ = writeln!(out, "}}");
}

fn derive_default(
    psess: &ParseSess,
    target: &TargetKind<'_>,
    span: Span,
    pkgs: &mut BTreeSet<&'static str>,
    out: &mut String,
) {
    pkgs.insert("default");
    let (ident, generics) = target_ident_generics(target);
    let (hdr, self_ty) =
        impl_header(ident, generics, "__vsc_derive_default.Default", "__vsc_derive_default.Default");
    match target {
        TargetKind::Struct { ident, data, .. } => {
            let name = ident.as_str();
            let _ = writeln!(out, "{hdr} {{");
            let _ = writeln!(out, "    func default() -> {self_ty} {{");
            match data {
                VariantData::Unit(_) => {
                    let _ = writeln!(out, "        {name}");
                }
                VariantData::Tuple(fields, _) => {
                    let parts: Vec<&str> =
                        vec!["__vsc_derive_default.Default.default()"; fields.len()];
                    let _ = writeln!(out, "        {name}({})", parts.join(", "));
                }
                VariantData::Struct { fields } => {
                    let parts: Vec<String> = fields
                        .iter()
                        .map(|f| {
                            let fnm = f.ident.unwrap().as_str();
                            format!("{fnm}: __vsc_derive_default.Default.default()")
                        })
                        .collect();
                    let _ = writeln!(out, "        {name} {{ {} }}", parts.join(", "));
                }
            }
            let _ = writeln!(out, "    }}");
            let _ = writeln!(out, "}}");
        }
        TargetKind::Enum { ident, def, .. } => {
            let default_variants: Vec<&Variant> = def
                .variants
                .iter()
                .filter(|v| v.attrs.iter().any(|a| a.name().is_some_and(|n| n.as_str() == "default")))
                .collect();
            if default_variants.len() != 1 {
                psess
                    .dcx
                    .struct_span_err(
                        span,
                        if default_variants.is_empty() {
                            "no `@default` variant declared for `@derive(Default)` on enum"
                        } else {
                            "multiple `@default` variants declared for `@derive(Default)` on enum"
                        },
                    )
                    .with_help("mark exactly one unit variant with `@default`")
                    .emit();
                return;
            }
            let v = default_variants[0];
            if !matches!(v.data, VariantData::Unit(_)) {
                psess
                    .dcx
                    .struct_span_err(v.span, "`@default` variant must be a unit variant")
                    .emit();
                return;
            }
            let name = ident.as_str();
            let vn = v.ident.as_str();
            let _ = writeln!(out, "{hdr} {{");
            let _ = writeln!(out, "    func default() -> {self_ty} {{");
            let _ = writeln!(out, "        {name}.{vn}");
            let _ = writeln!(out, "    }}");
            let _ = writeln!(out, "}}");
        }
    }
}
