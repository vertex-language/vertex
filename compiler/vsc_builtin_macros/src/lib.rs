//! The built-ins (rustc's `rustc_builtin_macros`; exception 12).
//!
//! In Vertex the built-ins are calls without `!`: `println("{x}")`. Their
//! names are reserved, so a call to one is recognized by its name. Expansion
//! turns each into an `ExprKind::Builtin` with its format string checked, as
//! `format_args!` does in Rust.
//!
//! `@derive` and `@test` come here too once the standard library exists to
//! name their traits and harness.

mod derive;
mod format;
mod values;

pub use format::parse_format_args;

use vsc_ast::mut_visit::{self, MutVisitor};
use vsc_ast::*;
use vsc_session::ParseSess;
use vsc_span::{Span, Symbol, sym};

/// Expands every `@derive(...)` attribute and built-in call in the crate.
/// `debug_assertions` is whether `debugAssert` and its kin check.
pub fn expand_builtins(psess: &ParseSess, krate: &mut Crate, debug_assertions: bool) {
    derive::expand_derives(psess, krate);
    BuiltinExpander { psess, debug_assertions }.visit_crate(krate);
}

/// `name(…)` isn't a macro's call: it's what it looks like. Reports what was
/// held back while parsing it.
pub fn settle_expr(psess: &ParseSess, e: &mut Expr) {
    while let ExprKind::MacCall(m) = &mut e.kind {
        report_held(psess, &mut m.held);
        let attrs = std::mem::take(&mut e.attrs);
        let ExprKind::MacCall(m) = std::mem::replace(&mut e.kind, ExprKind::Err) else { unreachable!() };
        *e = Expr { attrs, ..*m.parse };
    }
}

pub fn settle_pat(psess: &ParseSess, p: &mut Pat) {
    while let PatKind::MacCall(m) = &mut p.kind {
        report_held(psess, &mut m.held);
        let PatKind::MacCall(m) = std::mem::replace(&mut p.kind, PatKind::Err) else { unreachable!() };
        *p = *m.parse;
    }
}

pub fn settle_ty(psess: &ParseSess, t: &mut Ty) {
    while let TyKind::MacCall(m) = &mut t.kind {
        report_held(psess, &mut m.held);
        let TyKind::MacCall(m) = std::mem::replace(&mut t.kind, TyKind::Err) else { unreachable!() };
        *t = *m.parse;
    }
}

fn report_held(psess: &ParseSess, held: &mut Vec<vsc_errors::DiagInner>) {
    for d in std::mem::take(held) {
        psess.dcx.emit_diagnostic(d);
    }
}

struct BuiltinExpander<'a> {
    psess: &'a ParseSess,
    debug_assertions: bool,
}

impl MutVisitor for BuiltinExpander<'_> {
    fn visit_pat(&mut self, p: &mut Pat) {
        settle_pat(self.psess, p);
        mut_visit::walk_pat(self, p);
    }

    fn visit_ty(&mut self, t: &mut Ty) {
        settle_ty(self.psess, t);
        mut_visit::walk_ty(self, t);
    }

    fn visit_expr(&mut self, e: &mut Expr) {
        settle_expr(self.psess, e);
        mut_visit::walk_expr(self, e);
        let ExprKind::Call(callee, args) = &e.kind else { return };
        let ExprKind::Path(None, path) = &callee.kind else { return };
        let Some(name) = path.as_ident() else { return };
        if is_value_builtin(name.name) {
            let ExprKind::Call(_, args) = std::mem::replace(&mut e.kind, ExprKind::Err) else { unreachable!() };
            match values::expand(self.psess, self.debug_assertions, name, e.span, args) {
                Ok(kind) => {
                    e.kind = kind;
                    // What it expanded to may hold built-ins (`assert`).
                    self.visit_expr(e);
                }
                Err(Some(args)) => {
                    // Not the built-in after all (`concat` of non-literals).
                    let callee = P::new(Expr { id: DUMMY_NODE_ID, kind: ExprKind::Path(None, Path::from_ident(name)), span: name.span, attrs: Default::default() });
                    e.kind = ExprKind::Call(callee, args);
                }
                Err(None) => e.kind = ExprKind::Err,
            }
            return;
        }
        if !is_format_builtin(name.name) {
            return;
        }
        // `write` is the built-in only with a format string: other calls
        // are to functions of that name (`ptr.write`, `fmt.write`).
        if name.name == sym::write && !matches!(&args.get(1).map(|a| &a.kind), Some(ExprKind::Lit(token::Lit { kind: token::LitKind::Str | token::LitKind::StrRaw(_), .. }))) {
            return;
        }
        let ExprKind::Call(_, args) = std::mem::replace(&mut e.kind, ExprKind::Err) else { unreachable!() };
        e.kind = match expand(self.psess, name.name, name.span, e.span, args) {
            Some(kind) => ExprKind::Builtin(P::new(BuiltinCall { kind, name_span: name.span })),
            None => ExprKind::Err,
        };
    }
}

/// The built-ins that expand to ordinary expressions (`values.rs`).
fn is_value_builtin(name: Symbol) -> bool {
    [
        sym::debugAssert,
        sym::debugAssertEq,
        sym::debugAssertNe,
        sym::dbg,
        sym::stringify,
        sym::concat,
        sym::includeStr,
        sym::includeBytes,
        sym::compileError,
    ]
    .contains(&name)
}

fn is_format_builtin(name: Symbol) -> bool {
    [
        sym::print,
        sym::println,
        sym::eprint,
        sym::eprintln,
        sym::format,
        sym::error,
        sym::write,
        sym::writeln,
        sym::panic,
        sym::todo,
        sym::unreachable,
        sym::assert,
        sym::assertEq,
        sym::assertNe,
    ]
    .contains(&name)
}

/// The built-in call `name(args)`, checked. `None` after an error.
fn expand(psess: &ParseSess, name: Symbol, name_span: Span, span: Span, mut args: Vec<P<Expr>>) -> Option<BuiltinKind> {
    let dcx = &psess.dcx;
    let needs_args = |n: usize, what: &str| {
        dcx.struct_span_err(span, format!("`{name}` requires {what}"))
            .with_span_label(name_span, format!("expects at least {n} argument{}", if n == 1 { "" } else { "s" }))
            .emit();
        None
    };
    // An optional message: nothing, or a format string and its arguments.
    let optional_msg = |args: Vec<P<Expr>>| -> Option<Option<P<FormatArgs>>> {
        if args.is_empty() { Some(None) } else { parse_format_args(psess, span, args).map(Some) }
    };
    Some(if name == sym::print || name == sym::println || name == sym::eprint || name == sym::eprintln {
        let newline = name == sym::println || name == sym::eprintln;
        let stderr = name == sym::eprint || name == sym::eprintln;
        let args = if args.is_empty() {
            if !newline {
                return needs_args(1, "at least a format string argument");
            }
            P::new(empty_format_args(span))
        } else {
            parse_format_args(psess, span, args)?
        };
        BuiltinKind::Print { newline, stderr, args }
    } else if name == sym::format {
        if args.is_empty() {
            return needs_args(1, "at least a format string argument");
        }
        BuiltinKind::Format(parse_format_args(psess, span, args)?)
    } else if name == sym::error {
        if args.is_empty() {
            return needs_args(1, "a message");
        }
        BuiltinKind::Error(parse_format_args(psess, span, args)?)
    } else if name == sym::write || name == sym::writeln {
        let newline = name == sym::writeln;
        if args.is_empty() || (!newline && args.len() < 2) {
            return needs_args(if newline { 1 } else { 2 }, "a destination and a format string");
        }
        let dest = args.remove(0);
        let args = if args.is_empty() { P::new(empty_format_args(span)) } else { parse_format_args(psess, span, args)? };
        BuiltinKind::Write { dest, newline, args }
    } else if name == sym::panic {
        BuiltinKind::Panic(optional_msg(args)?)
    } else if name == sym::todo {
        BuiltinKind::Todo(optional_msg(args)?)
    } else if name == sym::unreachable {
        BuiltinKind::Unreachable(optional_msg(args)?)
    } else if name == sym::assert {
        if args.is_empty() {
            return needs_args(1, "a boolean expression");
        }
        let cond = args.remove(0);
        BuiltinKind::Assert { cond, msg: optional_msg(args)? }
    } else if name == sym::assertEq || name == sym::assertNe {
        if args.len() < 2 {
            return needs_args(2, "two values to compare");
        }
        let left = args.remove(0);
        let right = args.remove(0);
        BuiltinKind::AssertEq { left, right, msg: optional_msg(args)?, ne: name == sym::assertNe }
    } else {
        unreachable!("not a format built-in: {name}")
    })
}

/// `println()`: just a line feed.
fn empty_format_args(span: Span) -> FormatArgs {
    FormatArgs {
        span,
        lit: token::Lit::new(token::LitKind::Str, vsc_span::kw::Empty, None),
        lit_span: span.shrink_to_hi(),
        template: Vec::new(),
        arguments: Vec::new(),
    }
}

#[cfg(test)]
mod tests;
