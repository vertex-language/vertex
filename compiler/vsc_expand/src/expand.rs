//! The expansion loop (rustc's `expand.rs` and `rustc_resolve::macros`).
//!
//! Every `name(…)`, `name[…]` and `name {…}` reaches here unsettled: its
//! tokens, and the usual parse of them. If `name` is a macro in scope, the
//! tokens are expanded and the output takes the call's place, and is expanded
//! in turn. Otherwise the parse is used, and the errors held back from it are
//! reported.
//!
//! A macro is found as any name is: in the blocks around the call, the
//! package, or the file's imports, and a nearer variable of the same name
//! hides it. Vertex's imports come first and nothing is re-exported, so this
//! doesn't need the rest of name resolution to have run, as rustc's does.
//!
//! Macros used as items are expanded first, everywhere, until there are none
//! left: what they make may define more macros.

use std::collections::HashMap;
use std::sync::Arc;

use vsc_ast::mut_visit::{self, MutVisitor};
use vsc_ast::token::TokenKind;
use vsc_ast::tokenstream::{TokenBuffer, TokenGroup, TokenTree};
use vsc_ast::*;
use vsc_data_structures::FxHashMap;
use vsc_errors::Diag;
use vsc_parse::Parser;
use vsc_session::ParseSess;
use vsc_session::config::Cfg;
use vsc_span::{ExpnData, ExpnId, Ident, MacroKind, Span, Symbol};

use crate::config::StripUnconfigured;
use crate::mbe::{self, MacroRules};

/// rustc's default. `@recursionLimit(N)` on `package` changes it.
const RECURSION_LIMIT: usize = 128;

#[derive(Clone)]
struct Macro {
    rules: Arc<MacroRules>,
    vis: MacroVis,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum MacroVis {
    Public,
    /// The same crate.
    Internal,
    /// The package and those in it.
    Package,
}

/// What a file's imports bring into scope, as far as macros care.
#[derive(Default)]
struct FileScope {
    /// The package's path, crate first.
    package: String,
    /// Imported packages by the name they're bound to.
    packages: FxHashMap<Symbol, String>,
    /// `import { name } from "path"`: the package and the name in it.
    items: FxHashMap<Symbol, (String, Symbol)>,
}

impl FileScope {
    fn new(package: &str, imports: &[Import]) -> FileScope {
        let mut scope = FileScope { package: package.to_string(), ..Default::default() };
        for import in imports {
            let Some((path, last)) = resolve_import_path(package, import.path.as_str()) else { continue };
            if import.rename.is_some() || import.items.is_none() {
                let name = import.rename.map_or_else(|| Symbol::intern(&last), |r| r.item_key());
                scope.packages.insert(name, path.clone());
            }
            for item in import.items.iter().flatten() {
                scope.items.insert(item.rename.unwrap_or(item.ident).item_key(), (path.clone(), item.ident.name));
            }
        }
        scope
    }
}

fn crate_of(package: &str) -> &str {
    let mut ends = package.match_indices('/').map(|(i, _)| i);
    let end = if package.starts_with('@') { ends.nth(1) } else { ends.next() };
    end.map_or(package, |e| &package[..e])
}

/// The package an import path in `package` names, and its last segment.
fn resolve_import_path(package: &str, path: &str) -> Option<(String, String)> {
    let last = path.rsplit('/').next()?.to_string();
    if let Some(rest) = path.strip_prefix("./") {
        return Some((format!("{package}/{rest}"), last));
    }
    if path.starts_with("../") {
        let (mut base, mut rest) = (package, path);
        while let Some(r) = rest.strip_prefix("../") {
            if base == crate_of(base) {
                return None;
            }
            base = base.rsplit_once('/')?.0;
            rest = r;
        }
        return Some((format!("{base}/{rest}"), last));
    }
    Some((path.to_string(), last))
}

struct Expander<'a> {
    psess: &'a ParseSess,
    cfg: &'a Cfg,
    /// By package and name. A macro made by another's output has the key
    /// hygiene gives it.
    macros: HashMap<(String, Symbol), Macro>,
    /// The file each macro is defined in, by its definition's span.
    homes: FxHashMap<Span, Arc<FileScope>>,
    /// The file being expanded.
    file: Arc<FileScope>,
    /// Macros defined in the blocks around, and the variables that hide
    /// macros, innermost last.
    blocks: Vec<Scope>,
    depth: usize,
    limit: usize,
    over_limit: bool,
}

#[derive(Default)]
struct Scope {
    macros: FxHashMap<Symbol, Arc<MacroRules>>,
    variables: Vec<Symbol>,
}

/// Expands every macro call in the crate.
pub fn expand_macros(psess: &ParseSess, cfg: &Cfg, krate: &mut Crate, loaded: Vec<LoadedMacro>) {
    let mut x = Expander {
        psess,
        cfg,
        macros: HashMap::new(),
        homes: FxHashMap::default(),
        file: Arc::default(),
        blocks: Vec::new(),
        depth: 0,
        limit: recursion_limit(psess, krate),
        over_limit: false,
    };
    for m in loaded {
        let Some(mut rules) = mbe::compile(psess, &m.def, false) else { continue };
        rules.imported = true;
        // Its output can name other macros of its crate, public or not.
        let home = Arc::new(FileScope::new(&m.package, &m.imports));
        x.homes.insert(rules.def_site, home);
        let vis = if m.public { MacroVis::Public } else { MacroVis::Internal };
        x.macros.insert((m.package, m.def.ident.name), Macro { rules: Arc::new(rules), vis });
    }
    let mut calls = false;
    for pkg in packages(krate) {
        let name = pkg.name.name.to_string();
        x.collect(pkg, &name, &mut calls);
    }
    if calls {
        // Until a round expands nothing.
        while packages(krate).fold(false, |any, pkg| {
            let name = pkg.name.name.to_string();
            x.expand_items(pkg, &name) || any
        }) {}
        for pkg in packages(krate) {
            x.report_unknown(pkg);
        }
    }
    if x.macros.is_empty() && !defines_macros(krate) {
        return;
    }
    for pkg in packages(krate) {
        let name = pkg.name.name.to_string();
        x.expand_bodies(pkg, &name);
    }
}

/// The root package's `@recursionLimit(N)`, Rust's `#![recursion_limit = "N"]`.
fn recursion_limit(psess: &ParseSess, krate: &Crate) -> usize {
    let attrs = krate.root.files.iter().filter_map(|f| f.package.as_ref()).flat_map(|p| &p.attrs);
    for attr in attrs.filter(|a| a.name().is_some_and(|n| n.as_str() == "recursionLimit")) {
        let AttrKind::Normal(normal) = &attr.kind else { continue };
        if let AttrArgs::Delimited(args) = &normal.args
            && let [TokenTree::Token(t)] = &args.tokens[..]
            && let TokenKind::Literal(lit) = t.kind
            && let Ok(n) = lit.symbol.as_str().replace('_', "").parse()
        {
            return n;
        }
        psess
            .dcx
            .struct_span_err(attr.span, "`@recursionLimit` takes a number")
            .with_help("write `@recursionLimit(256)`")
            .emit();
    }
    RECURSION_LIMIT
}

fn packages(krate: &mut Crate) -> impl Iterator<Item = &mut Package> {
    std::iter::once(&mut krate.root).chain(&mut krate.extern_crates)
}

/// Whether a block defines a macro. Packages' own are collected already.
fn defines_macros(krate: &Crate) -> bool {
    struct Finder(bool);
    impl<'ast> vsc_ast::visit::Visitor<'ast> for Finder {
        fn visit_item(&mut self, item: &'ast Item) {
            self.0 |= matches!(item.kind, ItemKind::MacroDef(_));
            vsc_ast::visit::walk_item(self, item);
        }
    }
    fn package(f: &mut Finder, pkg: &Package) {
        for item in pkg.items() {
            vsc_ast::visit::Visitor::visit_item(f, item);
        }
        pkg.children.iter().for_each(|c| package(f, c));
    }
    let mut f = Finder(false);
    std::iter::once(&krate.root).chain(&krate.extern_crates).for_each(|p| package(&mut f, p));
    f.0
}

impl Expander<'_> {
    // -----------------------------------------------------------------------
    // Packages
    // -----------------------------------------------------------------------

    fn define(&mut self, item: &Item) {
        let ItemKind::MacroDef(def) = &item.kind else { return };
        let Some(rules) = mbe::compile(self.psess, def, false) else { return };
        let vis = match item.vis.kind {
            VisibilityKind::Public => MacroVis::Public,
            VisibilityKind::Internal => MacroVis::Internal,
            VisibilityKind::Inherited => MacroVis::Package,
        };
        self.homes.insert(rules.def_site, self.file.clone());
        // Two of one name are reported by name resolution, as for any item.
        let key = (self.file.package.clone(), def.ident.item_key());
        self.macros.entry(key).or_insert(Macro { rules: Arc::new(rules), vis });
    }

    fn collect(&mut self, pkg: &Package, path: &str, calls: &mut bool) {
        for file in &pkg.files {
            let mut entered = false;
            for item in &file.items {
                match item.kind {
                    ItemKind::MacroDef(_) => {
                        if !entered {
                            self.file = Arc::new(FileScope::new(path, &file.imports));
                            entered = true;
                        }
                        self.define(item);
                    }
                    ItemKind::MacCall(_) => *calls = true,
                    _ => {}
                }
            }
        }
        for child in &pkg.children {
            self.collect(child, &format!("{path}/{}", child.name), calls);
        }
    }

    /// Expands the macro calls among the package's items that name a macro
    /// known so far. Returns whether there were any.
    fn expand_items(&mut self, pkg: &mut Package, path: &str) -> bool {
        let mut any = false;
        for file in &mut pkg.files {
            if !file.items.iter().any(|i| matches!(i.kind, ItemKind::MacCall(_))) {
                continue;
            }
            self.file = Arc::new(FileScope::new(path, &file.imports));
            let items = std::mem::take(&mut file.items);
            file.items = self.expand_item_list(items, &mut any);
        }
        for child in &mut pkg.children {
            any |= self.expand_items(child, &format!("{path}/{}", child.name));
        }
        any
    }

    fn expand_item_list(&mut self, items: Vec<P<Item>>, any: &mut bool) -> Vec<P<Item>> {
        let mut out = Vec::with_capacity(items.len());
        for item in items {
            let ItemKind::MacCall(call) = &item.kind else {
                out.push(item);
                continue;
            };
            let Some(rules) = self.find(&call.path) else {
                out.push(item);
                continue;
            };
            *any = true;
            let Some(output) = self.expand(&rules, &call.args, item.span) else { continue };
            let mut items = Parser::new(self.psess, output).parse_output_items();
            let mut strip = StripUnconfigured { psess: self.psess, cfg: self.cfg };
            items.retain_mut(|i| strip.keep(&mut i.attrs));
            for i in &mut items {
                strip.visit_item(i);
                self.define(i);
            }
            self.depth += 1;
            out.extend(self.expand_item_list(items, any));
            self.depth -= 1;
        }
        out
    }

    fn report_unknown(&mut self, pkg: &mut Package) {
        for file in &mut pkg.files {
            file.items.retain(|item| {
                let ItemKind::MacCall(call) = &item.kind else { return true };
                report_not_found(self.psess, &call.path);
                false
            });
        }
        for child in &mut pkg.children {
            self.report_unknown(child);
        }
    }

    fn expand_bodies(&mut self, pkg: &mut Package, path: &str) {
        for file in &mut pkg.files {
            self.file = Arc::new(FileScope::new(path, &file.imports));
            for item in &mut file.items {
                self.visit_item(item);
            }
        }
        for child in &mut pkg.children {
            self.expand_bodies(child, &format!("{path}/{}", child.name));
        }
    }

    // -----------------------------------------------------------------------
    // Finding macros
    // -----------------------------------------------------------------------

    /// The macro `path` names where it is, if it names one.
    fn find(&self, path: &Path) -> Option<Arc<MacroRules>> {
        let (first, rest) = path.segments.split_first()?;
        let item = match rest {
            [] => None,
            [item] => Some(item.ident),
            _ => return None,
        };
        let ident = first.ident;
        let hidden = || self.blocks.iter().any(|b| b.variables.contains(&ident.local_key()));
        for (key, expansion) in ident.item_scopes() {
            let file = match expansion {
                None => &self.file,
                Some(expn) => self.homes.get(&expn.def_site)?,
            };
            if item.is_none() && expansion.is_none_or(|e| e.in_block) {
                if let Some(m) = self.blocks.iter().rev().find_map(|b| b.macros.get(&key)) {
                    return (!hidden()).then(|| m.clone());
                }
            }
            let (package, name) = match item {
                Some(item) => match file.packages.get(&key) {
                    Some(package) => (package, item.name),
                    None => continue,
                },
                None if self.macros.contains_key(&(file.package.clone(), key)) => (&file.package, key),
                None => match file.items.get(&key) {
                    Some((package, name)) => (package, *name),
                    None => continue,
                },
            };
            let m = self.macros.get(&(package.clone(), name))?;
            if hidden() {
                return None;
            }
            let here = &file.package;
            let visible = match m.vis {
                MacroVis::Public => true,
                MacroVis::Internal => crate_of(package) == crate_of(here),
                MacroVis::Package => here == package || here.strip_prefix(package.as_str()).is_some_and(|r| r.starts_with('/')),
            };
            // An import of a private one is reported by name resolution.
            if let Some(item) = item
                && !visible
            {
                self.psess
                    .dcx
                    .struct_span_err(item.span, format!("macro `{item}` is private"))
                    .with_code(vsc_errors::ErrCode(603))
                    .with_span_label(item.span, "private macro")
                    .with_span_note(m.rules.def_site, format!("the macro `{item}` is defined here"))
                    .with_help("make it `public`, or `internal` to share it within the module")
                    .emit();
            }
            return Some(m.rules.clone());
        }
        None
    }

    /// A call's output. `None` after an error.
    fn expand(&mut self, rules: &MacroRules, args: &TokenGroup, call_site: Span) -> Option<TokenBuffer> {
        // Once per call written in the source: the rest of that call's
        // output would hit the limit too.
        if self.depth == 0 {
            self.over_limit = false;
        }
        if self.over_limit {
            return None;
        }
        if self.depth >= self.limit {
            // Reported once, as rustc does: every call around it would hit it too.
            self.over_limit = true;
            self.psess
                .dcx
                .struct_span_err(call_site, format!("recursion limit reached while expanding `{}`", rules.ident))
                .with_help(format!("consider increasing it with `@recursionLimit({})` above `package`", self.limit * 2))
                .emit();
            return None;
        }
        let expn = ExpnId::fresh(ExpnData {
            kind: MacroKind::Bang,
            macro_name: rules.ident.name,
            call_site,
            def_site: rules.def_site,
            in_block: rules.in_block,
            imported: rules.imported,
        });
        mbe::expand(self.psess, rules, args, call_site, expn)
    }

    /// Reports an error in a macro's output.
    fn bad_output<T>(&self, r: Result<T, Diag<'_>>) -> Option<T> {
        r.map_err(|e| e.emit()).ok()
    }

    fn strip(&self) -> StripUnconfigured<'_> {
        StripUnconfigured { psess: self.psess, cfg: self.cfg }
    }

    // -----------------------------------------------------------------------
    // Scopes
    // -----------------------------------------------------------------------

    fn with_scope(&mut self, f: impl FnOnce(&mut Self)) {
        self.blocks.push(Scope::default());
        f(self);
        self.blocks.pop();
    }

    fn bind(&mut self, ident: Ident) {
        if let Some(b) = self.blocks.last_mut() {
            b.variables.push(ident.local_key());
        }
    }

    fn visit_stmts(&mut self, stmts: Vec<Stmt>, out: &mut Vec<Stmt>) {
        // A block's macros can be used all through it, as its items can.
        for s in &stmts {
            let StmtKind::Item(item) = &s.kind else { continue };
            let ItemKind::MacroDef(def) = &item.kind else { continue };
            if let Some(rules) = mbe::compile(self.psess, def, true) {
                self.homes.insert(rules.def_site, self.file.clone());
                let macros = &mut self.blocks.last_mut().unwrap().macros;
                if macros.insert(def.ident.item_key(), Arc::new(rules)).is_some() {
                    self.psess
                        .dcx
                        .struct_span_err(def.ident.span, format!("the name `{}` is defined multiple times", def.ident))
                        .with_code(vsc_errors::ErrCode(428))
                        .emit();
                }
            }
        }
        for mut s in stmts {
            match &mut s.kind {
                StmtKind::Let(local) => {
                    // The variable isn't in scope in its own value.
                    match &mut local.kind {
                        LocalKind::Decl => {}
                        LocalKind::Init(e) => self.visit_expr(e),
                        LocalKind::InitElse(e, els) => {
                            self.visit_expr(e);
                            self.visit_block(els);
                        }
                    }
                    if let Some(t) = &mut local.ty {
                        self.visit_ty(t);
                    }
                    self.visit_pat(&mut local.pat);
                }
                StmtKind::Item(item) => {
                    self.visit_item(item);
                }
                StmtKind::Expr(e) => {
                    let call = match &e.kind {
                        ExprKind::MacCall(m) => self.find(m.path()).map(|rules| (rules, m.args.clone())),
                        _ => None,
                    };
                    if let Some((rules, args)) = call {
                        let Some(output) = self.expand(&rules, &args, e.span) else {
                            e.kind = ExprKind::Err;
                            out.push(s);
                            continue;
                        };
                        let stmts = Parser::new(self.psess, output).parse_output_stmts();
                        let mut block = Block { stmts, id: DUMMY_NODE_ID, rules: BlockCheckMode::Default, span: e.span };
                        self.strip().visit_block(&mut block);
                        self.depth += 1;
                        self.visit_stmts(block.stmts, out);
                        self.depth -= 1;
                        continue;
                    }
                    self.visit_expr(e);
                }
            }
            out.push(s);
        }
    }
}

pub(crate) fn report_not_found(psess: &ParseSess, path: &Path) {
    let name = path.segments.iter().map(|s| s.ident.to_string()).collect::<Vec<_>>().join(".");
    psess
        .dcx
        .struct_span_err(path.span, format!("cannot find macro `{name}` in this scope"))
        .with_note("only a macro can be called where an item goes")
        .emit();
}

impl MutVisitor for Expander<'_> {
    fn visit_item(&mut self, item: &mut Item) {
        // A nested item can't see the variables around it, but it can see the
        // macros: those stay.
        let hidden: Vec<Vec<Symbol>> = self.blocks.iter_mut().map(|b| std::mem::take(&mut b.variables)).collect();
        self.with_scope(|this| mut_visit::walk_item(this, item));
        for (b, v) in self.blocks.iter_mut().zip(hidden) {
            b.variables = v;
        }
    }

    fn visit_assoc_item(&mut self, item: &mut AssocItem) {
        self.with_scope(|this| mut_visit::walk_assoc_item(this, item));
    }

    fn visit_block(&mut self, b: &mut Block) {
        self.with_scope(|this| {
            let stmts = std::mem::take(&mut b.stmts);
            b.stmts.reserve(stmts.len());
            this.visit_stmts(stmts, &mut b.stmts);
        });
    }

    fn visit_pat(&mut self, p: &mut Pat) {
        if let PatKind::MacCall(m) = &p.kind {
            if let Some(rules) = self.find(&m.path) {
                let output = self.expand(&rules, &m.args, p.span);
                let parsed = output.and_then(|o| self.bad_output(Parser::new(self.psess, o).parse_output_pat()));
                p.kind = parsed.map_or(PatKind::Err, |q| PatKind::Paren(q));
                self.strip().visit_pat(p);
                self.depth += 1;
                self.visit_pat(p);
                self.depth -= 1;
                return;
            }
            vsc_builtin_macros::settle_pat(self.psess, p);
        }
        if let PatKind::Ident(_, ident, _) = &p.kind {
            self.bind(*ident);
        }
        mut_visit::walk_pat(self, p);
    }

    fn visit_ty(&mut self, t: &mut Ty) {
        if let TyKind::MacCall(m) = &t.kind {
            if let Some(rules) = self.find(&m.path) {
                let output = self.expand(&rules, &m.args, t.span);
                let parsed = output.and_then(|o| self.bad_output(Parser::new(self.psess, o).parse_output_ty()));
                t.kind = parsed.map_or(TyKind::Err, |u| TyKind::Paren(u));
                self.depth += 1;
                self.visit_ty(t);
                self.depth -= 1;
                return;
            }
            vsc_builtin_macros::settle_ty(self.psess, t);
        }
        mut_visit::walk_ty(self, t);
    }

    fn visit_expr(&mut self, e: &mut Expr) {
        if let ExprKind::MacCall(m) = &e.kind {
            if let Some(rules) = self.find(m.path()) {
                let args = m.args.clone();
                let output = self.expand(&rules, &args, e.span);
                let parsed = output.and_then(|o| self.bad_output(Parser::new(self.psess, o).parse_output_expr()));
                // One expression, whatever is around the call. It keeps the
                // output's span, as in rustc, so a call inside it knows which
                // expansion it's in.
                match parsed {
                    Some(x) if vsc_parse::parser::needs_grouping(&x) => e.kind = ExprKind::Paren(x),
                    Some(x) => {
                        e.span = x.span;
                        e.kind = x.kind;
                    }
                    None => e.kind = ExprKind::Err,
                }
                self.strip().visit_expr(e);
                self.depth += 1;
                self.visit_expr(e);
                self.depth -= 1;
                return;
            }
            vsc_builtin_macros::settle_expr(self.psess, e);
            return self.visit_expr(e);
        }
        match &mut e.kind {
            ExprKind::Closure(_) => self.with_scope(|this| mut_visit::walk_expr(this, e)),
            ExprKind::If(cond, then, els) => {
                self.with_scope(|this| {
                    this.visit_expr(cond);
                    this.visit_block(then);
                });
                if let Some(els) = els {
                    self.visit_expr(els);
                }
            }
            ExprKind::Let(pat, value, _) => {
                self.visit_expr(value);
                self.visit_pat(pat);
            }
            ExprKind::While(..) => self.with_scope(|this| mut_visit::walk_expr(this, e)),
            ExprKind::ForLoop { pat, iter, body, .. } => {
                self.visit_expr(iter);
                self.with_scope(|this| {
                    this.visit_pat(pat);
                    this.visit_block(body);
                });
            }
            ExprKind::Match(value, arms) => {
                self.visit_expr(value);
                for arm in arms {
                    self.with_scope(|this| {
                        this.visit_pat(&mut arm.pat);
                        if let Some(g) = &mut arm.guard {
                            this.visit_expr(g);
                        }
                        this.visit_expr(&mut arm.body);
                    });
                }
            }
            _ => mut_visit::walk_expr(self, e),
        }
    }
}
