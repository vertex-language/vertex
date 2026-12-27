//! Lowering blocks and statements (rustc's `block.rs`).
//!
//! Exception 10: Vertex has no `;` to mark a discarded value, so a block's
//! last expression statement is its value and the others are discarded.
//! Type checking discards the last one too when the block's type is `()`.

use vsc_ast::{self as ast};
use vsc_hir::{self as hir, HirId, LangItem};
use vsc_span::{Ident, Span, Symbol};

use crate::LoweringContext;

/// `let (x, err) = f()` and the `if err != nil { … }` right after it.
struct ErrorCheck<'a> {
    local: &'a ast::Local,
    init: &'a ast::Expr,
    /// The patterns before `err`: none in `let err = f()`.
    values: &'a [ast::P<ast::Pat>],
    err: &'a ast::Pat,
    check: &'a ast::Expr,
    failed: &'a ast::Block,
    worked: Option<&'a ast::Expr>,
}

impl<'a> ErrorCheck<'a> {
    fn new(local: &'a ast::Stmt, check: &'a ast::Stmt) -> Option<Self> {
        let ast::StmtKind::Let(local) = &local.kind else { return None };
        let ast::LocalKind::Init(init) = &local.kind else { return None };
        let (values, err): (&[_], _) = match &local.pat.kind {
            ast::PatKind::Tuple(pats) if pats.len() > 1 => {
                let (err, values) = pats.split_last()?;
                (values, &**err)
            }
            _ => (&[], &*local.pat),
        };
        let ast::PatKind::Ident(_, name, None) = &err.kind else { return None };

        let ast::StmtKind::Expr(check) = &check.kind else { return None };
        let ast::ExprKind::If(cond, failed, worked) = &check.kind else { return None };
        let ast::ExprKind::Binary(op, checked, nil) = &cond.kind else { return None };
        if op.node != ast::BinOpKind::Ne || !matches!(nil.kind, ast::ExprKind::Nil) {
            return None;
        }
        let ast::ExprKind::Path(None, path) = &checked.kind else { return None };
        if path.as_ident()? != *name {
            return None;
        }
        Some(ErrorCheck { local, init, values, err, check, failed, worked: worked.as_deref() })
    }
}

/// A binding whose name `let (x, err) = f()` declares before it has a value.
struct Renamed {
    /// The variable the rest of the block uses.
    var: HirId,
    /// The binding in `Ok(value)`.
    renamed: HirId,
    ident: Ident,
    mutbl: ast::Mutability,
    span: Span,
}

impl LoweringContext<'_> {
    pub(crate) fn lower_block(&mut self, b: &ast::Block) -> hir::Block {
        let hir_id = self.lower_node_id(b.id);
        let mut stmts = Vec::with_capacity(b.stmts.len());
        let mut expr = None;
        let last = b.stmts.len().wrapping_sub(1);
        let mut i = 0;
        while let Some(s) = b.stmts.get(i) {
            // `let (x, err) = f()`, then `if err != nil { … }`.
            if let Some(next) = b.stmts.get(i + 1)
                && let Some(check) = ErrorCheck::new(s, next)
            {
                let check = self.lower_error_check(check, next, &mut stmts);
                if i + 1 == last {
                    expr = Some(Box::new(check));
                } else {
                    stmts.push(hir::Stmt { hir_id: self.lower_node_id(next.id), kind: hir::StmtKind::Semi(check), span: next.span });
                }
                i += 2;
                continue;
            }
            let is_last = i == last;
            i += 1;
            let kind = match &s.kind {
                ast::StmtKind::Let(l) => hir::StmtKind::Let(Box::new(self.lower_local(l))),
                ast::StmtKind::Item(item) if matches!(item.kind, ast::ItemKind::MacroDef(_)) => continue,
                ast::StmtKind::Item(item) => hir::StmtKind::Item(self.lower_item(item)),
                ast::StmtKind::Expr(e) => {
                    // `@cfg(gpu = …)` kept for some targets only
                    // (`vsc_expand::config::GPU_CFG_MARKER`): `if gpuTargetIn(mask) { … }`.
                    let gpu_cfg_mask = e.attrs.iter().find_map(|a| a.name()?.as_str().strip_prefix("__vscGpuCfg_")?.parse::<usize>().ok());
                    let mut lowered = self.lower_expr(e);
                    if let Some(mask) = gpu_cfg_mask {
                        let mask = self.expr_uint(s.span, mask);
                        let cond = self.expr_call_lang_item_fn(s.span, LangItem::GpuTargetIn, vec![mask]);
                        let then_block = hir::Block {
                            hir_id: self.next_id(),
                            stmts: vec![hir::Stmt {
                                hir_id: self.next_id(),
                                kind: hir::StmtKind::Semi(lowered),
                                span: s.span,
                            }],
                            expr: None,
                            rules: hir::BlockCheckMode::Default,
                            span: s.span,
                        };
                        let then_expr = self.expr_block(then_block);
                        lowered = hir::Expr {
                            hir_id: self.next_id(),
                            kind: hir::ExprKind::If(Box::new(cond), Box::new(then_expr), None),
                            span: s.span,
                        };
                    }
                    if is_last {
                        expr = Some(Box::new(lowered));
                        continue;
                    }
                    hir::StmtKind::Semi(lowered)
                }
            };
            stmts.push(hir::Stmt { hir_id: self.lower_node_id(s.id), kind, span: s.span });
        }
        let rules = match b.rules {
            ast::BlockCheckMode::Default => hir::BlockCheckMode::Default,
            ast::BlockCheckMode::Unsafe => hir::BlockCheckMode::Unsafe,
        };
        hir::Block { hir_id, stmts, expr, rules, span: b.span }
    }

    /// ```text
    /// let (x, err) = f()
    /// if err != nil { failed } else { worked }
    /// ```
    ///
    /// is
    ///
    /// ```text
    /// let result = f()
    /// let x
    /// match result {
    ///     Err(err) => { failed }
    ///     Ok(value) => { x = value; worked }
    /// }
    /// ```
    ///
    /// So `x` has no value where `f` failed: using it after a `failed` that
    /// carries on is a use of an uninitialized variable. Returns the `match`.
    fn lower_error_check(&mut self, c: ErrorCheck<'_>, check: &ast::Stmt, stmts: &mut Vec<hir::Stmt>) -> hir::Expr {
        let l = c.local;
        // `let result = f()`
        let hir_id = self.lower_node_id(l.id);
        self.lower_attrs(hir_id, &l.attrs);
        let ty = l.ty.as_ref().map(|t| self.lower_ty(t));
        let init = self.lower_expr(c.init);
        let init_span = init.span;
        let result_ident = Ident::new(Symbol::intern("result"), init_span);
        let (pat, result) = self.pat_ident_binding(init_span, result_ident, ast::Mutability::Not);
        let let_stmt = hir::LetStmt { hir_id, pat, ty, init: Some(init), els: None, span: l.span };
        stmts.push(hir::Stmt { hir_id: self.next_id(), kind: hir::StmtKind::Let(Box::new(let_stmt)), span: l.span });

        // `let x`, for each name on the left, which `Ok`'s pattern gives a
        // name of its own.
        let pat_span = l.pat.span;
        let mut ok_pat = match c.values {
            [] => hir::Pat { hir_id: self.next_id(), kind: hir::PatKind::Tuple(Vec::new(), None), span: pat_span },
            [one] => self.lower_pat_var(one, l.is_var),
            many => {
                let pats = many.iter().map(|p| self.lower_pat_var(p, l.is_var)).collect();
                hir::Pat { hir_id: self.next_id(), kind: hir::PatKind::Tuple(pats, None), span: pat_span }
            }
        };
        let mut names = Vec::new();
        self.rename_bindings(&mut ok_pat, &mut names);
        let mut ok_stmts = Vec::new();
        for n in names {
            let kind = hir::PatKind::Binding(hir::BindingMode(ast::ByRef::No, n.mutbl), n.var, n.ident, None);
            let pat = hir::Pat { hir_id: n.var, kind, span: n.span };
            let decl = hir::LetStmt { hir_id: self.next_id(), pat, ty: None, init: None, els: None, span: n.span };
            stmts.push(hir::Stmt { hir_id: self.next_id(), kind: hir::StmtKind::Let(Box::new(decl)), span: n.span });
            let place = self.expr_local(n.span, n.ident, n.var);
            let value = self.expr_local(n.span, n.ident, n.renamed);
            let assign = self.expr(n.span, hir::ExprKind::Assign(Box::new(place), Box::new(value), n.span));
            ok_stmts.push(hir::Stmt { hir_id: self.next_id(), kind: hir::StmtKind::Semi(assign), span: n.span });
        }

        // `Err(err) => { failed }`. Without an `else`, the block's value is
        // discarded, as that of any `if` is.
        let err_pat = self.lower_pat(c.err);
        let err_pat = self.pat_lang_item_variant(c.err.span, LangItem::ResultErr, vec![err_pat]);
        let failed = self.lower_block_expr(c.failed);
        self.closed_errors.insert(c.err.id);
        let failed = match c.worked {
            Some(_) => failed,
            None => {
                let span = failed.span;
                let stmt = hir::Stmt { hir_id: self.next_id(), kind: hir::StmtKind::Semi(failed), span };
                let block = hir::Block { hir_id: self.next_id(), stmts: vec![stmt], expr: None, rules: hir::BlockCheckMode::Default, span };
                self.expr_block(block)
            }
        };
        let err_arm = self.arm(err_pat, failed);

        // `Ok(value) => { x = value; worked }`
        let worked = c.worked.map(|e| Box::new(self.lower_expr(e)));
        let ok_span = worked.as_ref().map_or(check.span, |e| e.span);
        let ok_pat = self.pat_lang_item_variant(pat_span, LangItem::ResultOk, vec![ok_pat]);
        let block = hir::Block { hir_id: self.next_id(), stmts: ok_stmts, expr: worked, rules: hir::BlockCheckMode::Default, span: ok_span };
        let ok_body = self.expr_block(block);
        let ok_arm = self.arm(ok_pat, ok_body);

        let scrutinee = self.expr_local(init_span, result_ident, result);
        let hir_id = self.lower_node_id(c.check.id);
        self.lower_attrs(hir_id, &c.check.attrs);
        let kind = hir::ExprKind::Match(Box::new(scrutinee), vec![err_arm, ok_arm], hir::MatchSource::ErrorCheck);
        hir::Expr { hir_id, kind, span: c.check.span }
    }

    /// Gives every binding in `pat` a new id, and says which it replaced.
    fn rename_bindings(&mut self, pat: &mut hir::Pat, out: &mut Vec<Renamed>) {
        match &mut pat.kind {
            hir::PatKind::Binding(mode, var, ident, sub) => {
                let id = self.next_id();
                // Every alternative of an or-pattern binds the same variable.
                let renamed = match out.iter().find(|n| n.var == *var) {
                    Some(n) => n.renamed,
                    None => {
                        out.push(Renamed { var: *var, renamed: id, ident: *ident, mutbl: mode.1, span: pat.span });
                        id
                    }
                };
                mode.1 = ast::Mutability::Not;
                *var = renamed;
                pat.hir_id = id;
                if let Some(sub) = sub {
                    self.rename_bindings(sub, out);
                }
            }
            hir::PatKind::Tuple(pats, _) | hir::PatKind::TupleStruct(_, pats, _) => pats.iter_mut().for_each(|p| self.rename_bindings(p, out)),
            hir::PatKind::Struct(_, fields, _) => fields.iter_mut().for_each(|f| self.rename_bindings(&mut f.pat, out)),
            hir::PatKind::Ref(p, _) => self.rename_bindings(p, out),
            hir::PatKind::Slice(before, rest, after) => {
                before.iter_mut().chain(rest.as_deref_mut()).chain(after).for_each(|p| self.rename_bindings(p, out));
            }
            hir::PatKind::Or(alts) => alts.iter_mut().for_each(|p| self.rename_bindings(p, out)),
            _ => {}
        }
    }

    /// A block as an expression.
    pub(crate) fn lower_block_expr(&mut self, b: &ast::Block) -> hir::Expr {
        let block = self.lower_block(b);
        self.expr_block(block)
    }

    fn lower_local(&mut self, l: &ast::Local) -> hir::LetStmt {
        let hir_id = self.lower_node_id(l.id);
        self.lower_attrs(hir_id, &l.attrs);
        let ty = l.ty.as_ref().map(|t| self.lower_ty(t));
        let (init, els) = match &l.kind {
            // `group var x: T`: `let x: &mut T = gpuGroupZero(gpuGroupAlloc())`.
            // The allocation is its own call here, in the kernel, so each
            // declaration gets its own group memory.
            ast::LocalKind::Decl if l.group => {
                let alloc = self.expr_call_lang_item_fn(l.span, LangItem::GpuGroupAlloc, Vec::new());
                (Some(self.expr_call_lang_item_fn(l.span, LangItem::GpuGroupZero, vec![alloc])), None)
            }
            ast::LocalKind::Decl => (None, None),
            ast::LocalKind::Init(e) => (Some(self.lower_expr(e)), None),
            ast::LocalKind::InitElse(e, b) => (Some(self.lower_expr(e)), Some(Box::new(self.lower_block(b)))),
        };
        let pat = self.lower_pat_var(&l.pat, l.is_var);
        hir::LetStmt { hir_id, pat, ty, init, els, span: l.span }
    }
}
