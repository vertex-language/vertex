//! The built-ins that expand to ordinary expressions (Rust's
//! `debug_assert!`, `dbg!`, `stringify!`, `concat!`, `include_str!`,
//! `include_bytes!` and `compile_error!`).

use vsc_ast::*;
use vsc_session::ParseSess;
use vsc_span::{Ident, Span, Symbol, kw, sym};

/// What a built-in expands to: `Ok` the expression, `Err(Some(args))` when
/// the call isn't the built-in after all (`concat` of non-literals, an
/// ordinary function), `Err(None)` after an error.
pub(crate) type Expansion = Result<ExprKind, Option<Vec<P<Expr>>>>;

pub(crate) fn expand(psess: &ParseSess, debug_assertions: bool, name: Ident, span: Span, args: Vec<P<Expr>>) -> Expansion {
    let dcx = &psess.dcx;
    let n = name.name;
    if n == sym::debugAssert || n == sym::debugAssertEq || n == sym::debugAssertNe {
        // `if <debug assertions> { assert(…) }`: checked by the type checker
        // either way, run only in debug builds.
        let checked = if n == sym::debugAssert {
            sym::assert
        } else if n == sym::debugAssertEq {
            sym::assertEq
        } else {
            sym::assertNe
        };
        let call = expr(span, ExprKind::Call(path_expr(Ident::new(checked, name.span)), args));
        let cond = expr(span, ExprKind::Lit(token::Lit::new(token::LitKind::Bool, if debug_assertions { kw::True } else { kw::False }, None)));
        return Ok(ExprKind::If(cond, block(span, vec![call]), None));
    }
    if n == sym::dbg {
        return Ok(dbg(psess, name, span, args));
    }
    if n == sym::stringify {
        let text = match (args.first(), args.last()) {
            (Some(a), Some(b)) => psess.source_map.span_to_snippet(a.span.to(b.span)).unwrap_or_default(),
            _ => String::new(),
        };
        return Ok(ExprKind::Lit(str_lit(&text)));
    }
    if n == sym::concat {
        let mut text = String::new();
        for a in &args {
            match literal_text(a) {
                Some(t) => text.push_str(&t),
                None => return Err(Some(args)),
            }
        }
        return Ok(ExprKind::Lit(str_lit(&text)));
    }
    if n == sym::includeStr || n == sym::includeBytes {
        let path = match args.as_slice() {
            [a] => match &a.kind {
                ExprKind::Lit(l) if matches!(l.kind, token::LitKind::Str | token::LitKind::StrRaw(_)) => l.symbol,
                _ => {
                    dcx.struct_span_err(a.span, "argument must be a string literal").emit();
                    return Err(None);
                }
            },
            _ => {
                dcx.struct_span_err(span, format!("`{n}` takes 1 argument")).emit();
                return Err(None);
            }
        };
        // Relative to the file the call is in, as in Rust.
        let base = psess
            .source_map
            .lookup_source_file(span.lo())
            .and_then(|f| std::path::PathBuf::from(f.name.to_string()).parent().map(|p| p.to_path_buf()))
            .unwrap_or_default();
        let full = base.join(path.as_str());
        let bytes = match std::fs::read(&full) {
            Ok(b) => b,
            Err(e) => {
                dcx.struct_span_err(span, format!("couldn't read `{path}`: {e}")).emit();
                return Err(None);
            }
        };
        if n == sym::includeStr {
            return match String::from_utf8(bytes) {
                Ok(text) => Ok(ExprKind::Lit(str_lit(&text))),
                Err(_) => {
                    dcx.struct_span_err(span, format!("`{path}` wasn't a utf-8 file")).emit();
                    Err(None)
                }
            };
        }
        let mut escaped = String::with_capacity(bytes.len());
        for b in bytes {
            match b {
                b'"' | b'\\' => {
                    escaped.push('\\');
                    escaped.push(b as char);
                }
                0x20..=0x7E => escaped.push(b as char),
                _ => escaped.push_str(&format!("\\x{b:02x}")),
            }
        }
        return Ok(ExprKind::Lit(token::Lit::new(token::LitKind::ByteStr, Symbol::intern(&escaped), None)));
    }
    if n == sym::compileError {
        match args.first().and_then(|a| literal_text(a).filter(|_| matches!(a.kind, ExprKind::Lit(_)))) {
            Some(msg) if args.len() == 1 => {
                dcx.struct_span_err(span, msg).emit();
            }
            _ => {
                dcx.struct_span_err(span, "`compileError` takes 1 string literal argument").emit();
            }
        }
        return Err(None);
    }
    unreachable!("not a value built-in: {n}")
}

/// `dbg(x)`: prints `[file:line:column] x = {x:#?}` to stderr and gives
/// `x` back. `dbg()` prints the location; `dbg(a, b)` is `(dbg(a), dbg(b))`.
fn dbg(psess: &ParseSess, name: Ident, span: Span, mut args: Vec<P<Expr>>) -> ExprKind {
    let loc = psess.source_map.span_to_location(span);
    let eprintln = |text: String, value: Option<P<Expr>>| {
        let mut a = vec![expr(span, ExprKind::Lit(str_lit(&text)))];
        a.extend(value);
        expr(span, ExprKind::Call(path_expr(Ident::new(sym::eprintln, name.span)), a))
    };
    match args.len() {
        0 => eprintln(format!("[{}]", escape_braces(&loc)), None).kind.clone(),
        1 => {
            let value = args.remove(0);
            let src = psess.source_map.span_to_snippet(value.span).unwrap_or_default();
            let tmp = Ident::new(Symbol::intern("dbgValue"), span);
            let print = eprintln(format!("[{}] {} = {{:#?}}", escape_braces(&loc), escape_braces(&src)), Some(path_expr(tmp)));
            let body = expr(span, ExprKind::Block(block(span, vec![print, path_expr(tmp)]), None));
            let pat = P::new(Pat { id: DUMMY_NODE_ID, kind: PatKind::Ident(BindingMode::NONE, tmp, None), span });
            let arm = Arm { attrs: Default::default(), pat, guard: None, body, span, id: DUMMY_NODE_ID };
            ExprKind::Match(value, vec![arm])
        }
        _ => ExprKind::Tup(
            // Each at the call's own location, as Rust's nested `dbg!`.
            args.into_iter().map(|a| expr(span, ExprKind::Call(path_expr(Ident::new(sym::dbg, name.span)), vec![a]))).collect(),
        ),
    }
}

/// The text of a literal for `concat`, or `None` if `e` isn't one.
fn literal_text(e: &Expr) -> Option<String> {
    match &e.kind {
        ExprKind::Lit(l) => match l.kind {
            token::LitKind::Str => {
                let mut out = String::new();
                let mut ok = true;
                vsc_lexer::unescape::unescape_unicode(l.symbol.as_str(), vsc_lexer::unescape::Mode::Str, &mut |_, r| match r {
                    Ok(c) => out.push(c),
                    Err(_) => ok = false,
                });
                ok.then_some(out)
            }
            token::LitKind::StrRaw(_) | token::LitKind::Integer | token::LitKind::Float | token::LitKind::Bool => {
                if l.suffix.is_some() {
                    return None;
                }
                Some(l.symbol.as_str().to_string())
            }
            token::LitKind::Char => {
                let mut out = String::new();
                vsc_lexer::unescape::unescape_unicode(l.symbol.as_str(), vsc_lexer::unescape::Mode::Char, &mut |_, r| {
                    if let Ok(c) = r {
                        out.push(c)
                    }
                });
                Some(out)
            }
            _ => None,
        },
        ExprKind::Unary(UnOp::Neg, inner) => match &inner.kind {
            ExprKind::Lit(l) if matches!(l.kind, token::LitKind::Integer | token::LitKind::Float) => Some(format!("-{}", literal_text(inner)?)),
            _ => None,
        },
        _ => None,
    }
}

fn escape_braces(s: &str) -> String {
    s.replace('{', "{{").replace('}', "}}")
}

/// A raw string literal holding `text` exactly.
fn str_lit(text: &str) -> token::Lit {
    let mut hashes = 0u8;
    while text.contains(&format!("\"{}", "#".repeat(hashes as usize))) {
        hashes += 1;
    }
    token::Lit::new(token::LitKind::StrRaw(hashes), Symbol::intern(text), None)
}

fn expr(span: Span, kind: ExprKind) -> P<Expr> {
    P::new(Expr { id: DUMMY_NODE_ID, kind, span, attrs: Default::default() })
}

fn path_expr(ident: Ident) -> P<Expr> {
    expr(ident.span, ExprKind::Path(None, Path::from_ident(ident)))
}

fn block(span: Span, exprs: Vec<P<Expr>>) -> P<Block> {
    let stmts = exprs.into_iter().map(|e| Stmt { id: DUMMY_NODE_ID, kind: StmtKind::Expr(e), span }).collect();
    P::new(Block { stmts, id: DUMMY_NODE_ID, rules: BlockCheckMode::Default, span })
}
