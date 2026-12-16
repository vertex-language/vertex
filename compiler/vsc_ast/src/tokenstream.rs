//! Token trees: tokens grouped by their delimiters. Attribute arguments
//! (`@derive(Debug, Clone)`) are kept as token trees until
//! `vsc_attr_parsing` reads them.

use std::sync::Arc;

use vsc_span::Span;

use crate::token::{Delimiter, Token, TokenKind};

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub struct DelimSpan {
    pub open: Span,
    pub close: Span,
}

impl DelimSpan {
    pub fn entire(self) -> Span {
        self.open.to(self.close)
    }
}

#[derive(Clone, PartialEq, Debug)]
pub enum TokenTree {
    Token(Token),
    Delimited(DelimSpan, Delimiter, Vec<TokenTree>),
}

impl TokenTree {
    pub fn span(&self) -> Span {
        match self {
            TokenTree::Token(t) => t.span,
            TokenTree::Delimited(d, ..) => d.entire(),
        }
    }
}

/// Tokens in order, ending with `Eof`, with matching delimiters linked. The
/// groups are always balanced. Parsers read these, and share them: a macro
/// call keeps its arguments by pointing into the buffer it was parsed from.
#[derive(Clone, PartialEq, Debug)]
pub struct TokenBuffer {
    pub tokens: Vec<Token>,
    /// For an opening delimiter, the index of its closer, and the other way
    /// round. `u32::MAX` for other tokens.
    pub matching: Vec<u32>,
}

impl TokenBuffer {
    /// Links the delimiters of `tokens`, which are balanced and end with
    /// `Eof`.
    pub fn new(tokens: Vec<Token>) -> TokenBuffer {
        let mut matching = vec![u32::MAX; tokens.len()];
        let mut opens = Vec::new();
        for (i, tok) in tokens.iter().enumerate() {
            if tok.kind.open_delim().is_some() {
                opens.push(i);
            } else if tok.kind.close_delim().is_some() {
                let open = opens.pop().expect("token buffer is balanced");
                matching[open] = i as u32;
                matching[i] = open as u32;
            }
        }
        debug_assert!(opens.is_empty());
        TokenBuffer { tokens, matching }
    }

    pub fn partner(&self, index: usize) -> Option<usize> {
        let m = *self.matching.get(index)?;
        (m != u32::MAX).then_some(m as usize)
    }
}

/// A delimited group in a [`TokenBuffer`]: a macro call's arguments, or a
/// macro's body.
#[derive(Clone)]
pub struct TokenGroup {
    pub buffer: Arc<TokenBuffer>,
    pub open: u32,
    pub close: u32,
}

impl TokenGroup {
    /// The group opened by the token at `open`.
    pub fn at(buffer: &Arc<TokenBuffer>, open: usize) -> Option<TokenGroup> {
        let close = buffer.partner(open)?;
        Some(TokenGroup { buffer: buffer.clone(), open: open as u32, close: close as u32 })
    }

    pub fn delim(&self) -> Delimiter {
        self.buffer.tokens[self.open as usize].kind.open_delim().expect("a group starts with a delimiter")
    }

    /// The tokens between the delimiters.
    pub fn inner(&self) -> &[Token] {
        &self.buffer.tokens[self.open as usize + 1..self.close as usize]
    }

    pub fn dspan(&self) -> DelimSpan {
        DelimSpan { open: self.buffer.tokens[self.open as usize].span, close: self.buffer.tokens[self.close as usize].span }
    }

    pub fn span(&self) -> Span {
        self.dspan().entire()
    }

    /// The tokens between the delimiters as a buffer of their own.
    pub fn to_buffer(&self) -> TokenBuffer {
        let mut tokens = self.inner().to_vec();
        tokens.push(Token::new(TokenKind::Eof, self.dspan().close));
        TokenBuffer::new(tokens)
    }
}

impl std::fmt::Debug for TokenGroup {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "TokenGroup({:?}, {} tokens)", self.delim(), self.inner().len())
    }
}
