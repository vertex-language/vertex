//! Macros: calls that may be a macro's, and `macro` items.
//!
//! Rust marks a macro call with `!`. Vertex calls macros like functions, so
//! for every `name(…)`, `name[…]` and `name {…}` the parser keeps the tokens
//! between the delimiters, parses them as usual too, and holds back what goes
//! wrong. Expansion knows what `name` is, and uses one or the other.

use vsc_ast::token::{Delimiter, Fragment, TokenKind};
use vsc_ast::tokenstream::{TokenBuffer, TokenGroup};
use vsc_ast::{Expr, ExprKind, ItemKind, ItemMacCall, MacCall, MacroDef, P, Pat, Path, Stmt, Ty};
use vsc_errors::DiagInner;
use vsc_span::kw;

use super::path::PathStyle;
use super::{PResult, Parser};

impl<'a> Parser<'a> {
    /// Whether `e` could be a macro's name: a plain path.
    pub(super) fn is_macro_name(&self, e: &Expr) -> bool {
        matches!(&e.kind, ExprKind::Path(None, p) if is_plain(p))
    }

    /// Parses the group at the current token with `f`, which makes the usual
    /// expression of it, as a call that may be a macro's. When `f` fails,
    /// `failed` is the expression to go on with, and parsing resumes after
    /// the group.
    pub(super) fn parse_tentative_call(
        &mut self,
        f: impl FnOnce(&mut Self) -> PResult<'a, P<Expr>>,
        failed: impl FnOnce(&mut Self) -> P<Expr>,
    ) -> P<Expr> {
        match self.parse_tentative(f, failed) {
            (parse, Some(args), held) => self.mk_expr(parse.span, ExprKind::MacCall(P::new(MacCall { parse, args, held }))),
            (parse, None, _) => parse,
        }
    }

    pub(super) fn parse_tentative<T>(
        &mut self,
        f: impl FnOnce(&mut Self) -> PResult<'a, T>,
        failed: impl FnOnce(&mut Self) -> T,
    ) -> (T, Option<TokenGroup>, Vec<DiagInner>) {
        let open = self.pos;
        let Some(args) = TokenGroup::at(&self.buf, open) else { return (failed(self), None, Vec::new()) };
        let dcx = self.dcx();
        let (parsed, mut held): (_, Vec<DiagInner>) = dcx.capture(|| match f(self) {
            Ok(e) => Some(e),
            Err(err) => {
                err.emit();
                None
            }
        });
        let parse = match parsed {
            Some(e) if self.pos > args.close as usize => e,
            _ => {
                self.jump_to_close_of(open);
                self.bump();
                failed(self)
            }
        };
        if !held.iter().any(|d| d.is_error()) {
            for warning in std::mem::take(&mut held) {
                dcx.emit_diagnostic(warning);
            }
        }
        (parse, Some(args), held)
    }

    /// Whether a macro call starts here, where an item goes: a path, then a
    /// group.
    pub(super) fn check_item_mac_call(&self) -> bool {
        self.check_macro_call(&[TokenKind::OpenParen, TokenKind::OpenBrace, TokenKind::OpenBracket])
    }

    /// Whether a path and then one of `opens` is here, on one line.
    pub(super) fn check_macro_call(&self, opens: &[TokenKind]) -> bool {
        let mut i = 0;
        loop {
            if !self.look_ahead(i).is_non_keyword_ident() {
                return false;
            }
            match self.look_ahead(i + 1).kind {
                TokenKind::Dot => i += 2,
                k if opens.contains(&k) => return !self.look_ahead(i + 1).line_break_before,
                _ => return false,
            }
        }
    }

    pub(super) fn parse_item_mac_call(&mut self) -> PResult<'a, ItemKind> {
        let path = self.parse_path(PathStyle::Mod)?;
        let args = self.parse_token_group()?;
        Ok(ItemKind::MacCall(P::new(ItemMacCall { path, args })))
    }

    /// `macro name { (matcher) => { output } … }`, or `macro name(matcher)
    /// { output }`.
    pub(super) fn parse_item_macro(&mut self) -> PResult<'a, ItemKind> {
        self.bump(); // `macro`
        if self.check(TokenKind::Bang) {
            let span = self.token.span;
            return Err(self.dcx().struct_span_err(span, "macros are defined with `macro name { … }` in Vertex"));
        }
        let ident = self.parse_ident()?;
        let params = if self.check(TokenKind::OpenParen) { Some(self.parse_token_group()?) } else { None };
        if !self.check(TokenKind::OpenBrace) {
            return Err(self.expected_found("`{`"));
        }
        let body = self.parse_token_group()?;
        Ok(ItemKind::MacroDef(P::new(MacroDef { ident, params, body })))
    }

    /// The group at the current token, unparsed.
    pub(super) fn parse_token_group(&mut self) -> PResult<'a, TokenGroup> {
        let Some(group) = self.token.kind.open_delim().and_then(|_| TokenGroup::at(&self.buf, self.pos)) else {
            return Err(self.expected_found("`(`, `[` or `{`"));
        };
        self.skip_group_or_token();
        Ok(group)
    }

    /// The contents of an invisible group: a fragment a macro pasted.
    pub(super) fn parse_invisible<T>(&mut self, fragment: Fragment, f: impl FnOnce(&mut Self) -> PResult<'a, T>) -> PResult<'a, T> {
        self.bump();
        let r = self.with_nl(false, |this| this.with_res(super::Restrictions::NONE, f))?;
        self.expect(TokenKind::CloseInvisible(fragment))?;
        Ok(r)
    }

    // -----------------------------------------------------------------------
    // A macro's output
    // -----------------------------------------------------------------------

    /// The whole buffer as one expression.
    pub fn parse_output_expr(mut self) -> PResult<'a, P<Expr>> {
        let e = self.with_nl(false, |this| {
            let e = this.parse_expr()?;
            while this.eat(TokenKind::Semi) {}
            Ok(e)
        })?;
        self.expect_output_end("an expression")?;
        Ok(e)
    }

    pub fn parse_output_pat(mut self) -> PResult<'a, P<Pat>> {
        let p = self.with_nl(false, |this| this.parse_pat_allow_top_alt())?;
        self.expect_output_end("a pattern")?;
        Ok(p)
    }

    pub fn parse_output_ty(mut self) -> PResult<'a, P<Ty>> {
        let t = self.with_nl(false, |this| this.parse_ty())?;
        self.expect_output_end("a type")?;
        Ok(t)
    }

    /// The whole buffer as statements. Errors are reported.
    pub fn parse_output_stmts(mut self) -> Vec<Stmt> {
        let mut stmts = self.parse_stmts_until_close();
        while !self.check(TokenKind::Eof) {
            self.expected_found("a statement").emit();
            self.bump();
            stmts.extend(self.parse_stmts_until_close());
        }
        stmts
    }

    /// The whole buffer as items. Errors are reported.
    pub fn parse_output_items(mut self) -> Vec<P<vsc_ast::Item>> {
        self.parse_item_list(false)
    }

    fn expect_output_end(&mut self, what: &str) -> PResult<'a, ()> {
        if self.check(TokenKind::Eof) {
            return Ok(());
        }
        let span = self.token.span;
        Err(self
            .dcx()
            .struct_span_err(span, format!("macro expansion ignores {} and anything after it", self.token.to_descr()))
            .with_note(format!("the macro is used as {what}, so it must expand to just one")))
    }

    // -----------------------------------------------------------------------
    // A macro's input
    // -----------------------------------------------------------------------

    /// A parser at `pos` of a macro call's arguments. `nl`: whether line
    /// feeds end things there, as they do directly inside `{ }`.
    pub fn at(psess: &'a vsc_session::ParseSess, buf: &std::sync::Arc<TokenBuffer>, pos: usize, nl: bool) -> Parser<'a> {
        let mut p = Parser::new(psess, buf.clone());
        p.pos = pos;
        p.token = buf.tokens[pos];
        p.nl = nl;
        p
    }

    /// Where the parser is, or `None` in the middle of a token (after the
    /// first `>` of `>>`).
    pub fn position(&self) -> Option<usize> {
        (self.token == self.buf.tokens[self.pos]).then_some(self.pos)
    }

    /// Whether an item starts here, including a macro's definition.
    pub fn check_item(&self) -> bool {
        self.is_item_start()
    }

    pub fn check_macro_item(&self) -> bool {
        self.check_keyword(kw::Macro) && self.look_ahead(1).is_non_keyword_ident()
    }
}

pub(super) fn is_plain(p: &Path) -> bool {
    p.segments.iter().all(|s| s.args.is_none() && !s.ident.is_reserved())
}

/// Whether a pasted expression needs its invisible group: without it, what's
/// around the expression could regroup it (`$a * 2` with `$a` as `1 + 2`).
pub fn needs_grouping(e: &Expr) -> bool {
    use vsc_ast::UnOp;
    match &e.kind {
        ExprKind::Lit(_)
        | ExprKind::Path(None, _)
        | ExprKind::Array(_)
        | ExprKind::Vec(_)
        | ExprKind::Paren(_)
        | ExprKind::Tup(_) => false,
        ExprKind::Unary(UnOp::Neg, x) => !matches!(x.kind, ExprKind::Lit(_)),
        ExprKind::Call(f, _) => needs_grouping(f),
        ExprKind::Index(x, ..) | ExprKind::Field(x, _) | ExprKind::Try(x) => needs_grouping(x),
        ExprKind::MethodCall(m) => needs_grouping(&m.receiver),
        ExprKind::MacCall(m) => m.args.delim() == Delimiter::Brace || needs_grouping(&m.parse),
        _ => true,
    }
}
