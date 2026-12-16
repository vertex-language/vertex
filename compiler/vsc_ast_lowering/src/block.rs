//! Lowering blocks and statements (rustc's `block.rs`).
//!
//! Exception 10: Vertex has no `;` to mark a discarded value, so a block's
//! last expression statement is its value and the others are discarded.
//! Type checking discards the last one too when the block's type is `()`.

use vsc_ast::{self as ast};
use vsc_hir::{self as hir, LangItem};

use crate::LoweringContext;

impl LoweringContext<'_> {
    pub(crate) fn lower_block(&mut self, b: &ast::Block) -> hir::Block {
        let hir_id = self.lower_node_id(b.id);
        let mut stmts = Vec::with_capacity(b.stmts.len());
        let mut expr = None;
        let last = b.stmts.len().wrapping_sub(1);
        for (i, s) in b.stmts.iter().enumerate() {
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
                    if i == last {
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
