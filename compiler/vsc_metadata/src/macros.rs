//! A crate's `macro` items, as tokens, with the imports of the file each is
//! in: names in a macro's output mean what they mean there.

use std::sync::Arc;

use vsc_ast::token::{AttrStyle, CommentKind, Fragment, IdentIsRaw, Lit, LitKind, Token, TokenKind};
use vsc_ast::tokenstream::{TokenBuffer, TokenGroup};
use vsc_ast::{Import, ImportItem, LoadedMacro, MacroDef, MacroReexport, Visibility, VisibilityKind};
use vsc_span::{Ident, Span, Symbol};

use crate::codec::{Dec, Enc};
use crate::decoder::DecodeContext;
use crate::encoder::EncodeContext;

/// The tokens with nothing in them; each is written as its place here.
const SIMPLE: &[TokenKind] = {
    use TokenKind::*;
    &[
        Eq, Lt, Le, EqEq, Ne, Ge, Gt, AndAnd, OrOr, Bang, Tilde, Plus, Minus, Star, Slash, Percent, Caret, And, Or, Shl, Shr,
        PlusEq, MinusEq, StarEq, SlashEq, PercentEq, CaretEq, AndEq, OrEq, ShlEq, ShrEq, At, Dot, DotDot, DotDotDot, DotDotEq,
        Comma, Semi, Colon, RArrow, LArrow, FatArrow, Pound, Dollar, Question, OpenParen, CloseParen, OpenBrace, CloseBrace,
        OpenBracket, CloseBracket,
        OpenInvisible(Fragment::Expr), CloseInvisible(Fragment::Expr), OpenInvisible(Fragment::Ty), CloseInvisible(Fragment::Ty),
        Eof,
    ]
};

const LITERAL: u8 = 100;
const IDENT: u8 = 101;
const RAW_IDENT: u8 = 102;
const LIFETIME: u8 = 103;
const RAW_LIFETIME: u8 = 104;
const DOC_COMMENT: u8 = 105;
/// Set on a token that starts a line.
const LINE_BREAK: u8 = 0x80;

impl<'tcx> Enc<'tcx> for Token {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        let nl = if self.line_break_before { LINE_BREAK } else { 0 };
        match self.kind {
            TokenKind::Literal(Lit { kind, symbol, suffix }) => {
                e.opaque.u8(LITERAL | nl);
                let (k, n) = match kind {
                    LitKind::Bool => (0, 0),
                    LitKind::Byte => (1, 0),
                    LitKind::Char => (2, 0),
                    LitKind::Integer => (3, 0),
                    LitKind::Float => (4, 0),
                    LitKind::Str => (5, 0),
                    LitKind::StrRaw(n) => (6, n),
                    LitKind::ByteStr => (7, 0),
                    LitKind::ByteStrRaw(n) => (8, n),
                    LitKind::CStr => (9, 0),
                    LitKind::CStrRaw(n) => (10, n),
                    LitKind::Err => (11, 0),
                };
                e.opaque.u8(k);
                e.opaque.u8(n);
                symbol.enc(e);
                suffix.enc(e);
            }
            TokenKind::Ident(name, raw) => {
                e.opaque.u8(if raw == IdentIsRaw::Yes { RAW_IDENT } else { IDENT } | nl);
                name.enc(e);
            }
            TokenKind::Lifetime(name, raw) => {
                e.opaque.u8(if raw == IdentIsRaw::Yes { RAW_LIFETIME } else { LIFETIME } | nl);
                name.enc(e);
            }
            TokenKind::DocComment(kind, style, text) => {
                e.opaque.u8(DOC_COMMENT | nl);
                (kind == CommentKind::Block).enc(e);
                (style == AttrStyle::Inner).enc(e);
                text.enc(e);
            }
            kind => {
                let i = SIMPLE.iter().position(|&k| k == kind).expect("a token without contents");
                e.opaque.u8(i as u8 | nl);
            }
        }
        self.span.enc(e);
    }
}

impl<'a, 'tcx> Dec<'a, 'tcx> for Token {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Token {
        let tag = d.opaque.u8();
        let kind = match tag & !LINE_BREAK {
            LITERAL => {
                let k = d.opaque.u8();
                let n = d.opaque.u8();
                let kind = match k {
                    0 => LitKind::Bool,
                    1 => LitKind::Byte,
                    2 => LitKind::Char,
                    3 => LitKind::Integer,
                    4 => LitKind::Float,
                    5 => LitKind::Str,
                    6 => LitKind::StrRaw(n),
                    7 => LitKind::ByteStr,
                    8 => LitKind::ByteStrRaw(n),
                    9 => LitKind::CStr,
                    10 => LitKind::CStrRaw(n),
                    _ => LitKind::Err,
                };
                let symbol = Symbol::dec(d);
                TokenKind::Literal(Lit { kind, symbol, suffix: Option::dec(d) })
            }
            IDENT => TokenKind::Ident(Symbol::dec(d), IdentIsRaw::No),
            RAW_IDENT => TokenKind::Ident(Symbol::dec(d), IdentIsRaw::Yes),
            LIFETIME => TokenKind::Lifetime(Symbol::dec(d), IdentIsRaw::No),
            RAW_LIFETIME => TokenKind::Lifetime(Symbol::dec(d), IdentIsRaw::Yes),
            DOC_COMMENT => {
                let kind = if bool::dec(d) { CommentKind::Block } else { CommentKind::Line };
                let style = if bool::dec(d) { AttrStyle::Inner } else { AttrStyle::Outer };
                TokenKind::DocComment(kind, style, Symbol::dec(d))
            }
            i => SIMPLE[i as usize],
        };
        Token { kind, span: Span::dec(d), line_break_before: tag & LINE_BREAK != 0 }
    }
}

impl<'tcx> Enc<'tcx> for Ident {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.name.enc(e);
        self.span.enc(e);
    }
}

impl<'a, 'tcx> Dec<'a, 'tcx> for Ident {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Ident {
        let name = Symbol::dec(d);
        Ident::new(name, Span::dec(d))
    }
}

impl<'tcx> Enc<'tcx> for TokenGroup {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.buffer.tokens[self.open as usize..=self.close as usize].enc(e);
    }
}

impl<'a, 'tcx> Dec<'a, 'tcx> for TokenGroup {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> TokenGroup {
        let mut tokens = Vec::<Token>::dec(d);
        tokens.push(Token::new(TokenKind::Eof, tokens.last().unwrap().span));
        TokenGroup::at(&Arc::new(TokenBuffer::new(tokens)), 0).expect("a group starts with a delimiter")
    }
}

/// As much of an import as binds names.
impl<'tcx> Enc<'tcx> for Import {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        let vis_tag: u8 = match self.vis.kind {
            VisibilityKind::Inherited => 0,
            VisibilityKind::Internal => 1,
            VisibilityKind::Public => 2,
        };
        e.opaque.u8(vis_tag);
        self.vis.span.enc(e);
        self.rename.enc(e);
        self.path.enc(e);
        self.path_span.enc(e);
        self.span.enc(e);
        self.items.is_some().enc(e);
        if let Some(items) = &self.items {
            e.opaque.usize(items.len());
            for i in items {
                i.ident.enc(e);
                i.rename.enc(e);
                i.span.enc(e);
            }
        }
    }
}

impl<'a, 'tcx> Dec<'a, 'tcx> for Import {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Import {
        let vis_kind = match d.opaque.u8() {
            1 => VisibilityKind::Internal,
            2 => VisibilityKind::Public,
            _ => VisibilityKind::Inherited,
        };
        let vis = Visibility { kind: vis_kind, span: Span::dec(d) };
        let rename = Option::<Ident>::dec(d);
        let path = Symbol::dec(d);
        let path_span = Span::dec(d);
        let span = Span::dec(d);
        let items = bool::dec(d).then(|| {
            let n = d.opaque.usize();
            (0..n)
                .map(|_| {
                    let ident = Ident::dec(d);
                    let rename = Option::dec(d);
                    ImportItem { ident, rename, span: Span::dec(d) }
                })
                .collect()
        });
        Import { attrs: Vec::new(), vis, rename, items, path, path_span, span }
    }
}

impl<'tcx> Enc<'tcx> for MacroReexport {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.package.enc(e);
        self.name.enc(e);
        self.target_package.enc(e);
        self.target_name.enc(e);
        self.public.enc(e);
    }
}

impl<'a, 'tcx> Dec<'a, 'tcx> for MacroReexport {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> MacroReexport {
        let package = String::dec(d);
        let name = Symbol::dec(d);
        let target_package = String::dec(d);
        let target_name = Symbol::dec(d);
        let public = bool::dec(d);
        MacroReexport { package, name, target_package, target_name, public }
    }
}

impl<'tcx> Enc<'tcx> for LoadedMacro {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.package.enc(e);
        self.public.enc(e);
        self.def.ident.enc(e);
        self.def.params.enc(e);
        self.def.body.enc(e);
        self.imports.enc(e);
    }
}

impl<'a, 'tcx> Dec<'a, 'tcx> for LoadedMacro {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> LoadedMacro {
        let package = String::dec(d);
        let public = bool::dec(d);
        let ident = Ident::dec(d);
        let params = Option::dec(d);
        let def = MacroDef { ident, params, body: TokenGroup::dec(d) };
        LoadedMacro { package, public, def, imports: Vec::dec(d) }
    }
}
