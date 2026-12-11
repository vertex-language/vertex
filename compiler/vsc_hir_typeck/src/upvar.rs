//! Which function traits a function literal implements (rustc's
//! `upvar.rs`, without its precise capture analysis). A literal that
//! assigns to a variable it captures, borrows one mutably, or calls a
//! method or function value on one that needs `&mut`, is `FnMut`; any
//! other is `Fn`. (`FnOnce` literals, which move out of what they capture,
//! need exception 14's by-value captures, which aren't inferred yet.)

use vsc_data_structures::FxHashSet;
use vsc_hir::def::Res;
use vsc_hir::intravisit::{self, Visitor};
use vsc_hir::{self as hir, HirId};
use vsc_middle::ty::*;
use vsc_span::{Span, Symbol};

use crate::FnCtxt;

/// The bindings a body declares, its parameters included.
struct Bindings(FxHashSet<HirId>);

impl<'hir> Visitor<'hir> for Bindings {
    fn visit_pat(&mut self, p: &'hir hir::Pat) {
        if let hir::PatKind::Binding(_, id, _, _) = &p.kind {
            self.0.insert(*id);
        }
        intravisit::walk_pat(self, p);
    }
}

struct Mutations<'a, 'b, 'tcx> {
    fcx: &'a FnCtxt<'b, 'tcx>,
    own: FxHashSet<HirId>,
    mutated: Vec<(HirId, Span, Symbol)>,
}

/// The variable at the base of a place expression: `x` in `x.a[i]` or `*x`.
fn place_base(e: &hir::Expr) -> Option<(HirId, Symbol)> {
    match &e.kind {
        hir::ExprKind::Path(hir::QPath::Resolved(None, p)) => match p.res {
            Res::Local(id) => Some((id, p.segments.last()?.ident.name)),
            _ => None,
        },
        hir::ExprKind::Field(b, _) | hir::ExprKind::Index(b, _, _) | hir::ExprKind::Unary(vsc_ast::UnOp::Deref, b) => place_base(b),
        _ => None,
    }
}

impl Mutations<'_, '_, '_> {
    fn note(&mut self, e: &hir::Expr) {
        if let Some((id, name)) = place_base(e) {
            self.push(id, e.span, name);
        }
    }

    fn push(&mut self, id: HirId, span: Span, name: Symbol) {
        if !self.own.contains(&id) && !self.mutated.iter().any(|(v, _, _)| *v == id) {
            self.mutated.push((id, span, name));
        }
    }

    fn borrows_mutably(&self, e: &hir::Expr) -> bool {
        let results = self.fcx.results.borrow();
        results.adjustments.get(&e.hir_id).is_some_and(|adj| {
            adj.iter().any(|a| {
                a.kind == Adjust::Borrow(Mutability::Mut)
                    || matches!(a.kind, Adjust::Deref(Some(od)) if od.mutbl.is_mut())
            })
        })
    }
}

impl<'hir> Visitor<'hir> for Mutations<'_, '_, '_> {
    fn visit_expr(&mut self, e: &'hir hir::Expr) {
        match &e.kind {
            hir::ExprKind::Assign(lhs, _, _) | hir::ExprKind::AssignOp(_, lhs, _) => self.note(lhs),
            hir::ExprKind::AddrOf(_, Mutability::Mut, x) => self.note(x),
            hir::ExprKind::MethodCall(_, recv, _, _) if self.borrows_mutably(recv) => self.note(recv),
            hir::ExprKind::Call(callee, _) => {
                let fn_mut_literal = {
                    let results = self.fcx.results.borrow();
                    match results.node_types.get(&callee.hir_id).map(|t| self.fcx.infcx.shallow_resolve(*t).kind().clone()) {
                        Some(TyKind::Closure(def, _)) => self.fcx.infcx.closure_kinds.borrow().get(&def).is_some_and(|k| *k != ClosureKind::Fn),
                        _ => false,
                    }
                };
                if fn_mut_literal || self.borrows_mutably(callee) {
                    self.note(callee);
                }
            }
            // A literal inside this one mutates what it captures from here.
            hir::ExprKind::Closure(c) => {
                let inner = self.fcx.closure_mutations.borrow().get(&c.def_id).cloned().unwrap_or_default();
                for (id, span, name) in inner {
                    self.push(id, span, name);
                }
            }
            _ => {}
        }
        intravisit::walk_expr(self, e);
    }
}

struct Moves<'a, 'b, 'tcx> {
    fcx: &'a FnCtxt<'b, 'tcx>,
    own: FxHashSet<HirId>,
    moved: FxHashSet<HirId>,
}

impl<'a, 'b, 'tcx> Moves<'a, 'b, 'tcx> {
    fn has_borrow_adj(&self, e: &hir::Expr) -> bool {
        let results = self.fcx.results.borrow();
        results.adjustments.get(&e.hir_id).is_some_and(|adj| {
            adj.iter().any(|a| matches!(a.kind, Adjust::Borrow(_) | Adjust::Deref(_)))
        })
    }

    fn is_likely_copy(&self, ty: Ty<'tcx>) -> bool {
        let ty = self.fcx.infcx.resolve_vars_if_possible(ty);
        // An integer or float literal's type, not yet chosen, is a number.
        if matches!(ty.kind(), TyKind::Infer(InferTy::IntVar(_) | InferTy::FloatVar(_))) {
            return true;
        }
        // A type known in full is checked for `Copy` as borrowck will:
        // a `@derive(Copy)` struct, an array of numbers, a `T: Copy`.
        let mut unresolved = false;
        vsc_infer::walk_tys(ty, &mut |t| unresolved |= matches!(t.kind(), TyKind::Infer(_)));
        if !unresolved {
            return vsc_mir_dataflow::move_paths::type_is_copy(self.fcx.tcx, self.fcx.param_env, ty);
        }
        match *ty.kind() {
            TyKind::Bool
            | TyKind::Char
            | TyKind::Int(_)
            | TyKind::Uint(_)
            | TyKind::Float(_)
            | TyKind::Never
            | TyKind::RawPtr(..)
            | TyKind::FnDef(..)
            | TyKind::FnPtr(..)
            | TyKind::Error => true,
            TyKind::Ref(_, _, Mutability::Not) => true,
            TyKind::Tuple(ts) => ts.iter().all(|&t| self.is_likely_copy(t)),
            _ => false,
        }
    }

    fn mark_if_non_copy_upvar(&mut self, e: &hir::Expr) {
        if let hir::ExprKind::Path(hir::QPath::Resolved(None, p)) = &e.kind
            && let Res::Local(id) = p.res
            && !self.own.contains(&id)
        {
            let ty = self.fcx.results.borrow().node_types.get(&e.hir_id).copied()
                .or_else(|| self.fcx.local_ty(id));
            if ty.is_none_or(|t| !self.is_likely_copy(t)) {
                self.moved.insert(id);
            }
        }
    }

    /// Walks subexpressions inside a borrowed/place position (like `&x.f[i]` or `x.m()`)
    /// without treating the base local itself as moved.
    fn visit_place_expr(&mut self, e: &hir::Expr) {
        match &e.kind {
            hir::ExprKind::Path(_) => {}
            hir::ExprKind::Field(base, _) | hir::ExprKind::Unary(vsc_ast::UnOp::Deref, base) => {
                self.visit_place_expr(base);
            }
            hir::ExprKind::Index(base, idx, _) => {
                self.visit_place_expr(base);
                self.visit_expr(idx);
            }
            _ => self.visit_expr(e),
        }
    }
}

impl<'hir> Visitor<'hir> for Moves<'_, '_, '_> {
    fn visit_expr(&mut self, e: &'hir hir::Expr) {
        match &e.kind {
            hir::ExprKind::AddrOf(_, _, inner) => {
                self.visit_place_expr(inner);
                return;
            }
            hir::ExprKind::Assign(lhs, rhs, _) | hir::ExprKind::AssignOp(_, lhs, rhs) => {
                self.visit_place_expr(lhs);
                self.visit_expr(rhs);
                return;
            }
            hir::ExprKind::MethodCall(_, recv, args, _) => {
                if self.has_borrow_adj(recv) {
                    self.visit_place_expr(recv);
                } else {
                    self.visit_expr(recv);
                }
                for a in args.iter() {
                    self.visit_expr(a);
                }
                return;
            }
            hir::ExprKind::Call(callee, args) => {
                if self.has_borrow_adj(callee) {
                    self.visit_place_expr(callee);
                } else {
                    self.visit_expr(callee);
                }
                for a in args.iter() {
                    self.visit_expr(a);
                }
                return;
            }
            hir::ExprKind::Field(base, _) => {
                if self.has_borrow_adj(e) || self.has_borrow_adj(base) {
                    self.visit_place_expr(base);
                } else {
                    let field_copy = self.fcx.results.borrow().node_types.get(&e.hir_id).copied()
                        .is_some_and(|t| self.is_likely_copy(t));
                    if field_copy {
                        self.visit_place_expr(base);
                    } else {
                        self.visit_expr(base);
                    }
                }
                return;
            }
            hir::ExprKind::Unary(vsc_ast::UnOp::Deref, inner) => {
                self.visit_place_expr(inner);
                return;
            }
            hir::ExprKind::Index(base, idx, _) => {
                self.visit_place_expr(base);
                self.visit_expr(idx);
                return;
            }
            hir::ExprKind::Path(_) => {
                if !self.has_borrow_adj(e) {
                    self.mark_if_non_copy_upvar(e);
                }
                return;
            }
            hir::ExprKind::Closure(c) => {
                let inner = self.fcx.results.borrow().closure_by_value.get(&c.def_id).cloned();
                if let Some(vars) = inner {
                    for id in vars {
                        if !self.own.contains(&id) {
                            self.moved.insert(id);
                        }
                    }
                }
                // An inner literal or coroutine that owns everything it
                // captures (an escaping `async` block, or the future an
                // `async func(...)` literal returns) moves this literal's
                // non-`Copy` captures into it, so this one can run only once.
                let all = c.kind == hir::ClosureKind::AsyncFn
                    || self.fcx.results.borrow().closure_capture_all_by_value.contains(&c.def_id);
                if all {
                    struct Paths<'m, 'a, 'b, 'tcx>(&'m mut Moves<'a, 'b, 'tcx>);
                    impl<'hir> Visitor<'hir> for Paths<'_, '_, '_, '_> {
                        fn visit_expr(&mut self, e: &'hir hir::Expr) {
                            if let hir::ExprKind::Path(_) = e.kind {
                                self.0.mark_if_non_copy_upvar(e);
                            }
                            intravisit::walk_expr(self, e);
                        }
                    }
                    let body = self.fcx.tcx.hir_crate.body(c.body);
                    Paths(self).visit_body(body);
                }
                return;
            }
            _ => {}
        }
        intravisit::walk_expr(self, e);
    }
}

impl<'a, 'tcx> FnCtxt<'a, 'tcx> {
    /// A checked literal's kind, the captured variables it mutates, and the
    /// captured variables it moves by value.
    pub fn closure_kind(&self, body: &hir::Body) -> (ClosureKind, Vec<(HirId, Span, Symbol)>, FxHashSet<HirId>) {
        let mut own = Bindings(FxHashSet::default());
        own.visit_body(body);
        let mut m = Mutations { fcx: self, own: own.0.clone(), mutated: Vec::new() };
        m.visit_body(body);
        let mut mv = Moves { fcx: self, own: own.0, moved: FxHashSet::default() };
        mv.visit_body(body);
        let kind = if !mv.moved.is_empty() {
            ClosureKind::FnOnce
        } else if !m.mutated.is_empty() {
            ClosureKind::FnMut
        } else {
            ClosureKind::Fn
        };
        (kind, m.mutated, mv.moved)
    }

    /// Collects the types of all outer local variables captured by a coroutine body
    /// without invoking `tcx.closure_upvars` (avoiding a recursive `typeck` query cycle).
    ///
    /// A variable captured by reference contributes `&T` (or `&mut T` if
    /// the body mutates it), as the coroutine's field holds.
    pub fn coroutine_upvar_tys(
        &self,
        body: &hir::Body,
        by_value_all: bool,
        moved: &FxHashSet<HirId>,
        mutated: &FxHashSet<HirId>,
    ) -> Vec<Ty<'tcx>> {
        let mut own = Bindings(FxHashSet::default());
        own.visit_body(body);
        struct UpvarCollector<'a, 'b, 'tcx> {
            fcx: &'a FnCtxt<'b, 'tcx>,
            by_value_all: bool,
            moved: &'a FxHashSet<HirId>,
            mutated: &'a FxHashSet<HirId>,
            own: FxHashSet<HirId>,
            seen: FxHashSet<HirId>,
            tys: Vec<Ty<'tcx>>,
        }
        impl<'hir> Visitor<'hir> for UpvarCollector<'_, '_, '_> {
            fn visit_expr(&mut self, e: &'hir hir::Expr) {
                if let hir::ExprKind::Path(hir::QPath::Resolved(None, p)) = &e.kind
                    && let Res::Local(id) = p.res
                    && !self.own.contains(&id)
                    && self.seen.insert(id)
                {
                    if let Some(&ty) = self.fcx.locals.borrow().get(&id) {
                        let ty = self.fcx.infcx.resolve_vars_if_possible(ty);
                        let ty = if self.by_value_all || self.moved.contains(&id) {
                            ty
                        } else {
                            let tcx = self.fcx.tcx;
                            let m = if self.mutated.contains(&id) { Mutability::Mut } else { Mutability::Not };
                            tcx.mk_ref(tcx.regions.re_erased, ty, m)
                        };
                        self.tys.push(ty);
                    }
                }
                intravisit::walk_expr(self, e);
            }
        }
        let mut c = UpvarCollector {
            fcx: self,
            by_value_all,
            moved,
            mutated,
            own: own.0,
            seen: FxHashSet::default(),
            tys: Vec::new(),
        };
        c.visit_body(body);
        c.tys
    }
}
