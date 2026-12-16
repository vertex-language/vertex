//! The Vertex parser (rustc's `rustc_parse`).
//!
//! [`parse_source_file`] lexes and parses one `.vs` file. Errors are reported
//! to the session's diagnostics context as they're found; the parser recovers
//! and returns as much of the file as it could read.

pub mod lexer;
pub mod parser;

#[cfg(test)]
mod tests;

use std::path::Path;
use std::sync::Arc;

use vsc_ast::SourceFile as AstSourceFile;
use vsc_ast::token::{Token, TokenKind};
use vsc_ast::tokenstream::TokenTree;
use vsc_session::ParseSess;
use vsc_span::{FileName, SourceFile};

pub use parser::Parser;

/// A parser over a loaded file.
pub fn new_parser_from_file<'a>(psess: &'a ParseSess, file: &Arc<SourceFile>) -> Parser<'a> {
    let buf = lexer::lex_token_trees(psess, &file.src, file.start_pos);
    Parser::new(psess, buf)
}

/// Loads `src` into the source map under `name` and parses it.
pub fn parse_source_str(psess: &ParseSess, name: FileName, src: String) -> AstSourceFile {
    let file = psess.source_map.new_source_file(name, src);
    parse_source_file(psess, &file)
}

/// Parses a file already in the source map.
pub fn parse_source_file(psess: &ParseSess, file: &Arc<SourceFile>) -> AstSourceFile {
    new_parser_from_file(psess, file).parse_source_file()
}

/// Reads and parses a file from disk.
pub fn parse_file(psess: &ParseSess, path: &Path) -> std::io::Result<AstSourceFile> {
    let file = psess.source_map.load_file(path)?;
    Ok(parse_source_file(psess, &file))
}

/// Lexes each text as one literal, as a procedural macro writes a `Literal`:
/// `1u8`, `"text"`, `-2.5`. Gives whether it had a `-` before it, and the
/// literal; `None` for text that isn't exactly one literal. They're lexed
/// together, in one file the source map holds, so errors in them point there.
pub fn lex_literals(psess: &ParseSess, texts: &[String]) -> Vec<Option<(bool, vsc_ast::token::Lit)>> {
    if texts.is_empty() {
        return Vec::new();
    }
    let mut src = String::new();
    let mut starts = Vec::with_capacity(texts.len());
    for t in texts {
        starts.push(src.len());
        src.push_str(t);
        src.push('\n');
    }
    let file = psess.source_map.new_source_file(FileName::Custom("procedural macro literals".into()), src);
    let buf = lexer::lex_token_trees(psess, &file.src, file.start_pos);
    let mut found: Vec<Vec<TokenKind>> = vec![Vec::new(); texts.len()];
    for tok in &buf.tokens {
        if tok.kind == TokenKind::Eof {
            break;
        }
        let at = (tok.span.lo().0 - file.start_pos.0) as usize;
        let i = starts.partition_point(|&s| s <= at) - 1;
        found[i].push(tok.kind);
    }
    found
        .into_iter()
        .map(|kinds| match kinds[..] {
            [TokenKind::Literal(lit)] => Some((false, lit)),
            [TokenKind::Minus, TokenKind::Literal(lit)] => Some((true, lit)),
            _ => None,
        })
        .collect()
}

/// Parses comma-separated attributes (without `@`) from token trees, as
/// `@cfgAttr(predicate, attr, …)` holds them. Errors are reported and the
/// attributes that parsed are returned.
pub fn parse_attrs_from_tts(psess: &ParseSess, tts: &[TokenTree]) -> Vec<vsc_ast::Attribute> {
    fn flatten(tts: &[TokenTree], out: &mut Vec<Token>) {
        for tt in tts {
            match tt {
                TokenTree::Token(t) => out.push(*t),
                TokenTree::Delimited(dspan, delim, inner) => {
                    out.push(Token::new(TokenKind::open_for(*delim), dspan.open));
                    flatten(inner, out);
                    out.push(Token::new(TokenKind::close_for(*delim), dspan.close));
                }
            }
        }
    }
    let mut tokens = Vec::new();
    flatten(tts, &mut tokens);
    let end = tokens.last().map(|t| t.span.shrink_to_hi()).unwrap_or(vsc_span::DUMMY_SP);
    tokens.push(Token::new(TokenKind::Eof, end));
    let buf = lexer::balance_tokens(psess, tokens);
    let mut p = Parser::new(psess, buf);
    let mut attrs = Vec::new();
    while !p.check(TokenKind::Eof) {
        let lo = p.token.span;
        match p.parse_attr_item(lo) {
            Ok(a) => attrs.push(a),
            Err(e) => {
                e.emit();
                break;
            }
        }
        if !p.eat(TokenKind::Comma) {
            if !p.check(TokenKind::Eof) {
                p.expected_found("`,`").emit();
            }
            break;
        }
    }
    attrs
}
