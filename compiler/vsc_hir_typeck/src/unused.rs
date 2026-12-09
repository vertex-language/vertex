//! The unused-`@mustUse` warning (rustc's `unused_must_use` lint): a
//! statement that drops a value whose type is `@mustUse` (`Result`, the
//! iterator adapters), an `impl Trait` or `async` value whose trait is
//! (`Future`), a function literal, or what a `@mustUse` function returns.
//! Runs on a body once its types are known, as rustc's late lints do.

use vsc_hir::intravisit::{self, Visitor};
use vsc_hir::{self as hir, ItemId};
use vsc_middle::ty::{Clause, TyCtxt, TyKind, TypeckResults};
use vsc_span::def_id::DefId;
use vsc_span::{Span, Symbol, sym};

pub(crate) fn check_body<'tcx>(
    tcx: TyCtxt<'tcx>,
    owner: DefId,
    body: &'tcx hir::Body,
    results: &TypeckResults<'tcx>,
) {
    UnusedMustUse { tcx, results }.visit_body(body);
    if !tcx.is_lint_allowed(owner, sym::blockingInAsync) {
        BlockingInAsync { tcx, results, in_async: false }.visit_body(body);
    }
}

struct UnusedMustUse<'a, 'tcx> {
    tcx: TyCtxt<'tcx>,
    results: &'a TypeckResults<'tcx>,
}

/// `@mustUse` on `def`: `Some(message)`, the message empty when none is
/// given.
fn must_use(tcx: TyCtxt<'_>, def: DefId) -> Option<Option<Symbol>> {
    let local = def.as_local()?;
    let attr = tcx.owner_attrs(local).iter().find(|a| a.name() == Some(sym::mustUse))?;
    Some(attr.value_str())
}

impl<'tcx> UnusedMustUse<'_, 'tcx> {
    fn check(&self, e: &hir::Expr) {
        let tcx = self.tcx;
        let Some(ty) = self.results.node_type(e.hir_id) else { return };
        // A value of a `@mustUse` type, or of an `impl Trait` (or `async`
        // block) whose trait is.
        let found = match *ty.kind() {
            TyKind::Adt(adt, _) => must_use(tcx, adt.did()).map(|m| (format!("`{}`", tcx.item_name(adt.did())), m)),
            TyKind::Opaque(def, _) => tcx.item_bounds(def).predicates.iter().find_map(|(c, _)| match c {
                Clause::Trait(t) => must_use(tcx, t.def_id).map(|m| (format!("implementer of `{}`", tcx.item_name(t.def_id)), m)),
                _ => None,
            }),
            TyKind::Coroutine(..) => tcx
                .lang_items()
                .get(vsc_hir::LangItem::Future)
                .and_then(|f| must_use(tcx, f).map(|m| (format!("implementer of `{}`", tcx.item_name(f)), m))),
            TyKind::Closure(..) => Some(("function literal".to_string(), Some(Symbol::intern("function literals are lazy and do nothing unless called")))),
            _ => None,
        };
        if let Some((what, note)) = found {
            self.warn(e.span, &format!("unused {what} that must be used"), note);
        }
        // What a `@mustUse` function returns.
        let callee = match &e.kind {
            hir::ExprKind::Call(f, _) => match *self.results.node_type(f.hir_id).map(|t| t.kind()).unwrap_or(&TyKind::Error) {
                TyKind::FnDef(def, _) => Some(def),
                _ => None,
            },
            hir::ExprKind::MethodCall(..) => self.results.type_dependent_defs.get(&e.hir_id).map(|&(_, d)| d),
            _ => None,
        };
        if let Some(def) = callee
            && let Some(note) = must_use(tcx, def)
        {
            self.warn(e.span, &format!("unused return value of `{}` that must be used", tcx.def_path_str(def)), note);
        }
    }

    fn warn(&self, span: Span, msg: &str, note: Option<Symbol>) {
        let mut d = self.tcx.dcx().struct_span_warn(span, msg.to_string());
        if let Some(note) = note.filter(|n| !n.as_str().is_empty()) {
            d = d.with_note(note.as_str().to_string());
        }
        d.with_span_suggestion(
            span.shrink_to_lo(),
            "use `let _ = ...` to ignore the resulting value",
            "let _ = ",
            vsc_errors::Applicability::MachineApplicable,
        )
        .emit();
    }
}

impl<'tcx> Visitor<'tcx> for UnusedMustUse<'_, 'tcx> {
    fn krate(&self) -> Option<&'tcx hir::Crate> {
        Some(self.tcx.hir_crate)
    }

    // Nested items are bodies of their own.
    fn visit_nested_item(&mut self, _: ItemId) {}

    fn visit_stmt(&mut self, s: &'tcx hir::Stmt) {
        if let hir::StmtKind::Semi(e) = &s.kind {
            // Block-like statements (`if`, `match`, loops, blocks) are `()`;
            // `x?` lowers to a `match` but drops a value.
            let block_like = matches!(
                e.kind,
                hir::ExprKind::Block(..)
                    | hir::ExprKind::Loop(..)
                    | hir::ExprKind::If(..)
                    | hir::ExprKind::Match(_, _, hir::MatchSource::Normal | hir::MatchSource::ForLoopDesugar)
            );
            if !block_like {
                self.check(e);
            }
        }
        intravisit::walk_stmt(self, s)
    }
}

/// The `blockingInAsync` lint: warns when a `*Blocking` function or method is
/// called directly inside an `async func` or `async { ... }` block.
///
/// Calls inside synchronous closures (such as `task.spawnBlocking(func() { ... })`)
/// do not trigger the lint, and `@allow(blockingInAsync)` silences it.
struct BlockingInAsync<'a, 'tcx> {
    tcx: TyCtxt<'tcx>,
    results: &'a TypeckResults<'tcx>,
    in_async: bool,
}

impl<'tcx> BlockingInAsync<'_, 'tcx> {
    fn check_call(&self, span: Span, callee: DefId) {
        let name = self.tcx.item_name(callee);
        let s = name.as_str();
        if !s.ends_with("Blocking") || s == "spawnBlocking" || s.ends_with("NonBlocking") {
            return;
        }
        let async_form = s.strip_suffix("Blocking").unwrap_or(s);
        let path = self.tcx.def_path_str(callee);
        let mut d = self.tcx.dcx().struct_span_warn(
            span,
            format!("blocking call `{path}` inside an `async` context"),
        );
        if !async_form.is_empty() {
            d = d.with_note(format!(
                "blocks the runtime thread; consider `{async_form}` with `.await`, wrap in `task.spawnBlocking(...)`, or silence with `@allow(blockingInAsync)`"
            ));
        } else {
            d = d.with_note(
                "blocks the runtime thread; wrap in `task.spawnBlocking(...)` or silence with `@allow(blockingInAsync)`",
            );
        }
        d.emit();
    }
}

impl<'tcx> Visitor<'tcx> for BlockingInAsync<'_, 'tcx> {
    fn krate(&self) -> Option<&'tcx hir::Crate> {
        Some(self.tcx.hir_crate)
    }

    fn visit_nested_item(&mut self, _: ItemId) {}

    fn visit_expr(&mut self, e: &'tcx hir::Expr) {
        match &e.kind {
            hir::ExprKind::Closure(c) => {
                let prev = self.in_async;
                self.in_async = matches!(
                    c.kind,
                    hir::ClosureKind::AsyncFn | hir::ClosureKind::AsyncBlock | hir::ClosureKind::AsyncClosure
                );
                let body = self.tcx.hir_crate.body(c.body);
                self.visit_body(body);
                self.in_async = prev;
                return;
            }
            hir::ExprKind::Call(f, _) if self.in_async => {
                if let Some(ty) = self.results.node_type(f.hir_id)
                    && let TyKind::FnDef(def, _) = *ty.kind()
                {
                    self.check_call(e.span, def);
                }
            }
            hir::ExprKind::MethodCall(..) if self.in_async => {
                if let Some(&(_, def)) = self.results.type_dependent_defs.get(&e.hir_id) {
                    self.check_call(e.span, def);
                }
            }
            _ => {}
        }
        intravisit::walk_expr(self, e);
    }
}
