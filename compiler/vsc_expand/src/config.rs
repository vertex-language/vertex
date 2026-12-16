//! `@cfg` and `@cfgAttr` (rustc's `expand/config.rs`).
//!
//! The predicate language is Rust's: `name`, `name = "value"`, `all(…)`,
//! `any(…)`, `not(…)`, `true`, `false`. Configuration names keep Rust's
//! spelling (`target_os`); only the attribute names use Go casing.

use vsc_ast::mut_visit::{MutVisitor, walk_block, walk_expr};
use vsc_ast::token::{AttrStyle, Delimiter, IdentIsRaw, Lit, LitKind, TokenKind};
use vsc_ast::tokenstream::TokenTree;
use vsc_ast::{AttrArgs, AttrKind, AttrVec, Attribute, Block, Expr, ExprKind, NormalAttr, Path, Safety, StmtKind};
use vsc_errors::ErrorGuaranteed;
use vsc_session::ParseSess;
use vsc_session::config::Cfg;
use vsc_session::gpu_target::{self, GpuTarget};
use vsc_span::{Ident, Span, Symbol, kw, sym};

/// A parsed configuration predicate.
#[derive(Clone, Debug, PartialEq)]
pub enum CfgPred {
    Option(Symbol, Option<Symbol>, Span),
    All(Vec<CfgPred>),
    Any(Vec<CfgPred>),
    Not(Box<CfgPred>),
    Bool(bool),
}

impl CfgPred {
    pub fn eval(&self, cfg: &Cfg) -> bool {
        match self {
            CfgPred::Option(name, value, _) => cfg.contains(*name, *value),
            CfgPred::All(ps) => ps.iter().all(|p| p.eval(cfg)),
            CfgPred::Any(ps) => ps.iter().any(|p| p.eval(cfg)),
            CfgPred::Not(p) => !p.eval(cfg),
            CfgPred::Bool(b) => *b,
        }
    }
}

/// Parses one predicate from the start of `tts`. Returns it and how many
/// token trees it used.
pub fn parse_cfg_pred(psess: &ParseSess, tts: &[TokenTree]) -> Result<(CfgPred, usize), ErrorGuaranteed> {
    let err = |span: Span, msg: &str| Err(psess.dcx.span_err(span, msg.to_string()));
    let Some(TokenTree::Token(first)) = tts.first() else {
        let span = tts.first().map(|t| t.span()).unwrap_or(vsc_span::DUMMY_SP);
        return err(span, "expected a configuration predicate");
    };
    let TokenKind::Ident(name, IdentIsRaw::No) = first.kind else {
        return err(first.span, "expected a configuration predicate");
    };
    if name == kw::True || name == kw::False {
        return Ok((CfgPred::Bool(name == kw::True), 1));
    }
    // `all(…)`, `any(…)`, `not(…)`
    if let Some(TokenTree::Delimited(dspan, Delimiter::Parenthesis, inner)) = tts.get(1) {
        let list = parse_cfg_pred_list(psess, inner)?;
        let pred = if name == sym::all {
            CfgPred::All(list)
        } else if name == sym::any {
            CfgPred::Any(list)
        } else if name == sym::not {
            if list.len() != 1 {
                return err(dspan.entire(), "`not` takes exactly one predicate");
            }
            CfgPred::Not(Box::new(list.into_iter().next().unwrap()))
        } else {
            return err(first.span, &format!("invalid predicate `{name}`: expected `all`, `any` or `not`"));
        };
        return Ok((pred, 2));
    }
    // `name = "value"`
    if let Some(TokenTree::Token(eq)) = tts.get(1) {
        if eq.kind == TokenKind::Eq {
            return match tts.get(2) {
                Some(TokenTree::Token(t)) => match t.kind {
                    TokenKind::Literal(Lit { kind: LitKind::Str | LitKind::StrRaw(_), symbol, suffix: None }) => {
                        Ok((CfgPred::Option(name, Some(symbol), first.span.to(t.span)), 3))
                    }
                    _ => err(t.span, "expected a string literal"),
                },
                other => err(other.map(|t| t.span()).unwrap_or(eq.span), "expected a string literal"),
            };
        }
    }
    Ok((CfgPred::Option(name, None, first.span), 1))
}

fn parse_cfg_pred_list(psess: &ParseSess, tts: &[TokenTree]) -> Result<Vec<CfgPred>, ErrorGuaranteed> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < tts.len() {
        let (pred, used) = parse_cfg_pred(psess, &tts[i..])?;
        out.push(pred);
        i += used;
        match tts.get(i) {
            None => break,
            Some(TokenTree::Token(t)) if t.kind == TokenKind::Comma => i += 1,
            Some(other) => return Err(psess.dcx.span_err(other.span(), "expected `,`")),
        }
    }
    Ok(out)
}

/// The predicate of `@cfg(pred)`, or `None` with an error reported.
fn cfg_attr_pred(psess: &ParseSess, attr: &Attribute) -> Option<CfgPred> {
    let AttrKind::Normal(n) = &attr.kind else { return None };
    let AttrArgs::Delimited(d) = &n.args else {
        psess.dcx.struct_span_err(attr.span, "malformed `cfg` attribute").with_help("write `@cfg(predicate)`").emit();
        return None;
    };
    match parse_cfg_pred(psess, &d.tokens) {
        Ok((pred, used)) if used == d.tokens.len() => Some(pred),
        Ok((_, used)) => {
            psess.dcx.span_err(d.tokens[used].span(), "`cfg` takes one predicate; combine them with `all` or `any`");
            None
        }
        Err(_) => None,
    }
}

fn pred_mentions_gpu(pred: &CfgPred) -> bool {
    match pred {
        CfgPred::Option(name, _, _) => matches!(name.as_str(), "gpu" | "gpuArch"),
        CfgPred::All(ps) | CfgPred::Any(ps) => ps.iter().any(pred_mentions_gpu),
        CfgPred::Not(p) => pred_mentions_gpu(p),
        CfgPred::Bool(_) => false,
    }
}

/// The targets a host build carries kernels for, each with the cfg its
/// code sees (`gpu_target::host_targets`).
fn host_gpu_cfgs(cfg: &Cfg) -> Vec<(GpuTarget, Cfg)> {
    let os_sym = Symbol::intern("target_os");
    let os = ["macos", "ios", "linux"].into_iter().find(|os| cfg.contains(os_sym, Some(Symbol::intern(os)))).unwrap_or("");
    gpu_target::host_targets(os)
        .iter()
        .map(|t| {
            let mut c = cfg.clone();
            c.insert("gpu", Some(t.gpu));
            if let Some(arch) = t.arch {
                c.insert("gpuArch", Some(arch));
            }
            (*t, c)
        })
        .collect()
}

/// The marker on a statement kept for some of a host build's targets only:
/// `__vscGpuCfg_<mask>`, which lowering makes `if gpuTargetIn(mask)`.
pub const GPU_CFG_MARKER: &str = "__vscGpuCfg_";

fn make_marker_attr(name: &str, span: Span) -> Attribute {
    Attribute {
        kind: AttrKind::Normal(Box::new(NormalAttr {
            unsafety: Safety::Default,
            path: Path::from_ident(Ident::new(Symbol::intern(name), span)),
            args: AttrArgs::Empty,
        })),
        style: AttrStyle::Outer,
        span,
    }
}

/// Removes what `@cfg` turns off and expands `@cfgAttr`.
pub struct StripUnconfigured<'a> {
    pub psess: &'a ParseSess,
    pub cfg: &'a Cfg,
}

impl StripUnconfigured<'_> {
    fn is_host_build(&self) -> bool {
        !self.cfg.contains(Symbol::intern("target_family"), Some(Symbol::intern("gpu")))
    }

    /// Evaluates `@cfg` attributes on a node in a host build for each target
    /// the build carries kernels for. Returns `(any_gpu_pred, kept, all)`:
    /// the bits of the targets it is kept for, and of every target.
    fn eval_host_gpu_attrs(&self, attrs: &AttrVec) -> (bool, u64, u64) {
        let mut any_gpu = false;
        let mut preds = Vec::new();
        for attr in attrs.iter() {
            if attr.name() == Some(sym::cfg)
                && let Some(pred) = cfg_attr_pred(self.psess, attr)
            {
                if pred_mentions_gpu(&pred) {
                    any_gpu = true;
                }
                preds.push(pred);
            }
        }
        if !any_gpu {
            let ok = preds.iter().all(|p| p.eval(self.cfg));
            return (false, u64::from(ok), 1);
        }
        let targets = host_gpu_cfgs(self.cfg);
        let all = targets.iter().fold(0, |m, (t, _)| m | 1 << t.id);
        let kept = targets.iter().filter(|(_, c)| preds.iter().all(|p| p.eval(c))).fold(0, |m, (t, _)| m | 1 << t.id);
        (true, kept, all)
    }

    /// Expands `@cfgAttr(pred, a, b)` into `@a @b` where `pred` holds.
    fn expand_cfg_attrs(&self, attrs: &mut AttrVec) {
        let mut out = AttrVec::with_capacity(attrs.len());
        for attr in attrs.drain(..) {
            if attr.name() != Some(sym::cfgAttr) {
                out.push(attr);
                continue;
            }
            let AttrKind::Normal(n) = &attr.kind else { unreachable!() };
            let AttrArgs::Delimited(d) = &n.args else {
                self.psess.dcx.span_err(attr.span, "malformed `cfgAttr` attribute: write `@cfgAttr(predicate, attribute)`");
                continue;
            };
            let Ok((pred, used)) = parse_cfg_pred(self.psess, &d.tokens) else { continue };
            let rest = &d.tokens[used..];
            let rest = match rest.first() {
                Some(TokenTree::Token(t)) if t.kind == TokenKind::Comma => &rest[1..],
                _ => {
                    self.psess.dcx.span_err(attr.span, "malformed `cfgAttr` attribute: write `@cfgAttr(predicate, attribute)`");
                    continue;
                }
            };
            if pred.eval(self.cfg) {
                let mut inner = vsc_parse::parse_attrs_from_tts(self.psess, rest);
                // The expanded attributes may hold more `cfgAttr`s.
                self.expand_cfg_attrs(&mut inner);
                out.extend(inner);
            }
        }
        *attrs = out;
    }
}

impl MutVisitor for StripUnconfigured<'_> {
    fn keep(&mut self, attrs: &mut AttrVec) -> bool {
        self.expand_cfg_attrs(attrs);
        if self.is_host_build() {
            let (any_gpu, kept, _) = self.eval_host_gpu_attrs(attrs);
            if any_gpu {
                // (An item kept for any target is kept: §4.2 of
                // `proposed_vertex_amd.md`.)
                if kept == 0 {
                    return false;
                }
                attrs.retain(|a| a.name() != Some(sym::cfg));
                return true;
            }
        }
        for attr in attrs.iter() {
            if attr.name() == Some(sym::cfg) {
                match cfg_attr_pred(self.psess, attr) {
                    Some(pred) if !pred.eval(self.cfg) => return false,
                    _ => {}
                }
            }
        }
        // `@cfg` has done its job.
        attrs.retain(|a| a.name() != Some(sym::cfg));
        true
    }

    /// `cfg(pred)`, Rust's `cfg!`: `true` or `false` as `pred` holds.
    fn visit_expr(&mut self, e: &mut Expr) {
        if let ExprKind::MacCall(m) = &e.kind
            && m.path().as_ident().is_some_and(|i| i.name == sym::cfg)
            && m.args.delim() == Delimiter::Parenthesis
        {
            let mut parser = vsc_parse::Parser::new(self.psess, m.args.to_buffer());
            let mut tokens = Vec::new();
            while parser.token.kind != TokenKind::Eof {
                tokens.push(parser.parse_token_tree());
            }
            let value = Some(tokens).and_then(|tokens| {
                match parse_cfg_pred_list(self.psess, &tokens) {
                    Ok(list) if list.len() == 1 => Some(list[0].eval(self.cfg)),
                    Ok(_) => {
                        self.psess.dcx.span_err(m.args.span(), "`cfg` takes one predicate: `cfg(feature = \"name\")`".to_string());
                        None
                    }
                    Err(_) => None,
                }
            });
            e.kind = match value {
                Some(b) => ExprKind::Lit(Lit { kind: LitKind::Bool, symbol: if b { kw::True } else { kw::False }, suffix: None }),
                None => ExprKind::Err,
            };
            return;
        }
        walk_expr(self, e);
    }

    fn visit_block(&mut self, b: &mut Block) {
        if self.is_host_build() {
            b.stmts.retain_mut(|stmt| {
                let span = stmt.span;
                let (is_expr, attrs) = match &mut stmt.kind {
                    StmtKind::Let(l) => (false, &mut l.attrs),
                    StmtKind::Item(i) => (false, &mut i.attrs),
                    StmtKind::Expr(e) => (true, &mut e.attrs),
                };
                self.expand_cfg_attrs(attrs);
                let (any_gpu, kept, all) = self.eval_host_gpu_attrs(attrs);
                if !any_gpu {
                    return true;
                }
                attrs.retain(|a| a.name() != Some(sym::cfg));
                if kept == 0 {
                    return false;
                }
                if is_expr && kept != all {
                    attrs.push(make_marker_attr(&format!("{GPU_CFG_MARKER}{kept}"), span));
                }
                true
            });
        }
        walk_block(self, b);
    }
}
