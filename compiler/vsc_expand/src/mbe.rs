//! `macro` items (rustc's `rustc_expand::mbe`): matching a call's tokens
//! against each arm, and writing the output of the first that matches.
//!
//! The matcher is rustc's: it follows every way an arm could match at once,
//! token by token, and only parses a fragment (`$e:expr`) when there's one
//! way left. A fragment, once parsed, is kept as its tokens. An expression or
//! type is pasted in an invisible group if it could otherwise regroup with
//! what's around it.

use std::sync::Arc;

use vsc_ast::token::{Delimiter, Fragment, IdentIsRaw, Token, TokenKind};
use vsc_ast::tokenstream::{TokenBuffer, TokenGroup};
use vsc_ast::{Expr, MacroDef, TyKind};
use vsc_data_structures::FxHashMap;
use vsc_errors::Diag;
use vsc_parse::Parser;
use vsc_parse::parser::needs_grouping;
use vsc_session::ParseSess;
use vsc_span::{ExpnId, Ident, Span, Symbol, SyntaxContext, Transparency, kw};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum KleeneOp {
    ZeroOrMore,
    OneOrMore,
    ZeroOrOne,
}

/// What `$name:…` matches.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum FragmentKind {
    Item,
    Block,
    Stmt,
    /// `pat`, where `A | B` is allowed, and `pat_param`, where it isn't.
    Pat { or: bool },
    Expr,
    Ty,
    Ident,
    Lifetime,
    Literal,
    Meta,
    Path,
    Vis,
    Tt,
}

const FRAGMENTS: &str =
    "`ident`, `block`, `stmt`, `expr`, `pat`, `pat_param`, `ty`, `lifetime`, `literal`, `path`, `meta`, `tt`, `item` and `vis`";

impl FragmentKind {
    fn from_name(name: &str) -> Option<FragmentKind> {
        Some(match name {
            "item" => FragmentKind::Item,
            "block" => FragmentKind::Block,
            "stmt" => FragmentKind::Stmt,
            "pat" => FragmentKind::Pat { or: true },
            "pat_param" => FragmentKind::Pat { or: false },
            "expr" => FragmentKind::Expr,
            "ty" => FragmentKind::Ty,
            "ident" => FragmentKind::Ident,
            "lifetime" => FragmentKind::Lifetime,
            "literal" => FragmentKind::Literal,
            "meta" => FragmentKind::Meta,
            "path" => FragmentKind::Path,
            "vis" => FragmentKind::Vis,
            "tt" => FragmentKind::Tt,
            _ => return None,
        })
    }

    /// Could this fragment start with `token`? (rustc's
    /// `Parser::nonterminal_may_be_ident` and friends.)
    fn can_begin(self, t: &Token) -> bool {
        match self {
            FragmentKind::Expr => t.can_begin_expr() && !t.is_keyword(kw::Let),
            FragmentKind::Ty => t.can_begin_type(),
            FragmentKind::Ident | FragmentKind::Lifetime => macro_ident(t).is_some(),
            FragmentKind::Literal => t.can_begin_literal_maybe_minus(),
            // A visibility can be empty.
            FragmentKind::Vis => true,
            FragmentKind::Block => t.kind == TokenKind::OpenBrace,
            FragmentKind::Path | FragmentKind::Meta => t.is_path_start() || t.kind == TokenKind::OpenInvisible(Fragment::Ty),
            FragmentKind::Pat { or } => match t.kind {
                TokenKind::Ident(..)
                | TokenKind::Literal(..)
                | TokenKind::OpenParen
                | TokenKind::OpenBracket
                | TokenKind::And
                | TokenKind::AndAnd
                | TokenKind::Minus
                | TokenKind::DotDot
                | TokenKind::DotDotEq
                | TokenKind::Lt
                | TokenKind::Shl => true,
                TokenKind::Or => or,
                _ => false,
            },
            FragmentKind::Item | FragmentKind::Stmt | FragmentKind::Tt => t.kind.close_delim().is_none(),
        }
    }
}

fn macro_ident(t: &Token) -> Option<Ident> {
    t.ident().filter(|(i, _)| i.name != kw::Underscore).map(|(i, _)| i)
}

/// A matcher or an arm's output, as a tree.
#[derive(Clone, Debug)]
enum Tt {
    Token(Token),
    Delimited(Token, Vec<Tt>, Token),
    /// `$( … ) separator op`
    Sequence { span: Span, line_break_before: bool, tts: Vec<Tt>, separator: Option<Token>, op: KleeneOp },
    /// `$name` in an output. The token is the `$`.
    Var(Token, Ident),
    /// `$name:kind` in a matcher.
    Decl(Ident, FragmentKind, Span),
}

impl Tt {
    fn span(&self) -> Span {
        match self {
            Tt::Token(t) => t.span,
            Tt::Delimited(open, _, close) => open.span.to(close.span),
            Tt::Sequence { span, .. } | Tt::Decl(_, _, span) => *span,
            Tt::Var(dollar, name) => dollar.span.to(name.span),
        }
    }
}

struct Arm {
    /// The matcher, flattened (see `Loc`).
    matcher: Vec<Loc>,
    /// The fragment names in order, as `Loc::Decl` numbers them.
    names: Vec<Ident>,
    output: Vec<Tt>,
}

/// A declarative macro, ready to expand.
pub struct MacroRules {
    pub ident: Ident,
    /// Where it's defined: its file says what the names in it mean.
    pub def_site: Span,
    pub in_block: bool,
    /// Loaded from another crate's metadata.
    pub imported: bool,
    arms: Vec<Arm>,
    /// A procedural macro instead: it has no arms.
    pub proc: Option<Arc<crate::proc_macro::ProcMacro>>,
}

impl MacroRules {
    /// A procedural macro, as the expander keeps macros.
    pub fn procedural(proc: crate::proc_macro::ProcMacro) -> MacroRules {
        let ident = Ident::new(proc.name, vsc_span::DUMMY_SP);
        MacroRules { ident, def_site: vsc_span::DUMMY_SP, in_block: false, imported: true, arms: Vec::new(), proc: Some(Arc::new(proc)) }
    }
}

/// One step of a matcher.
#[derive(Debug)]
enum Loc {
    Token(Token),
    /// The start of a sequence, which holds the fragments `first..first +
    /// count` and ends before `after`.
    Sequence { op: KleeneOp, first: usize, count: usize, depth: usize, after: usize },
    /// The end of a sequence without a separator, which starts at `start`.
    Repeat { op: KleeneOp, start: usize },
    Separator(Token),
    /// After a separator: back to `start`.
    RepeatAfterSeparator { start: usize },
    Decl { kind: FragmentKind, index: usize, depth: usize },
    End,
}

// ---------------------------------------------------------------------------
// Reading a definition
// ---------------------------------------------------------------------------

/// Reads a macro's arms. Errors are reported.
pub fn compile(psess: &ParseSess, def: &MacroDef, in_block: bool) -> Option<MacroRules> {
    let mut reader = Reader { psess, ok: true };
    let mut arms = Vec::new();
    if let Some(params) = &def.params {
        // `macro name(matcher) { output }`
        arms.extend(reader.arm(params, &def.body));
    } else {
        let buf = &def.body.buffer;
        let end = def.body.close as usize;
        let mut i = def.body.open as usize + 1;
        while i < end {
            while i < end && buf.tokens[i].kind == TokenKind::Semi {
                i += 1;
            }
            if i == end {
                break;
            }
            let Some(matcher) = TokenGroup::at(buf, i) else {
                reader.error(buf.tokens[i].span, "expected a matcher: `(`, `[` or `{`");
                return None;
            };
            i = matcher.close as usize + 1;
            if buf.tokens[i].kind != TokenKind::FatArrow {
                reader.error(buf.tokens[i].span, "expected `=>` after a macro's matcher");
                return None;
            }
            i += 1;
            let Some(output) = TokenGroup::at(buf, i).filter(|_| i < end) else {
                reader.error(buf.tokens[i].span, "a macro's output must be delimited: `{ … }`");
                return None;
            };
            i = output.close as usize + 1;
            if i < end && buf.tokens[i].kind != TokenKind::Semi && !buf.tokens[i].line_break_before {
                psess
                    .dcx
                    .struct_span_err(buf.tokens[i].span, format!("expected `;` or a line break, found {}", buf.tokens[i].to_descr()))
                    .with_note("a macro's arms are separated by line breaks, or by `;` on one line")
                    .emit();
                return None;
            }
            arms.extend(reader.arm(&matcher, &output));
        }
        if arms.is_empty() && reader.ok {
            reader.error(def.ident.span, "a macro needs at least one arm: `(…) => { … }`");
        }
    }
    reader.ok.then_some(MacroRules { ident: def.ident, def_site: def.ident.span, in_block, imported: false, arms, proc: None })
}

struct Reader<'a> {
    psess: &'a ParseSess,
    ok: bool,
}

impl Reader<'_> {
    fn error(&mut self, span: Span, msg: impl Into<String>) {
        self.ok = false;
        self.psess.dcx.span_err(span, msg);
    }

    fn arm(&mut self, matcher: &TokenGroup, output: &TokenGroup) -> Option<Arm> {
        let tts = self.read(&matcher.buffer, matcher.open as usize + 1, matcher.close as usize, true);
        self.check_empty_sequences(&tts);
        self.check_followers(&tts, matcher.delim() == Delimiter::Brace, &[]);
        let mut names: Vec<Ident> = Vec::new();
        let mut locs = Vec::new();
        self.flatten(&tts, 0, &mut names, &mut locs);
        locs.push(Loc::End);
        for (i, n) in names.iter().enumerate() {
            if names[..i].iter().any(|m| m.name == n.name) {
                self.error(n.span, format!("duplicate matcher binding `{n}`"));
            }
        }
        let output = self.read(&output.buffer, output.open as usize + 1, output.close as usize, false);
        self.ok.then_some(Arm { matcher: locs, names, output })
    }

    /// The tokens `i..end`, with `$` read. `$name:kind` only in a matcher.
    fn read(&mut self, buf: &TokenBuffer, mut i: usize, end: usize, matcher: bool) -> Vec<Tt> {
        let mut out = Vec::new();
        while i < end {
            let t = buf.tokens[i];
            if t.kind == TokenKind::Dollar && i + 1 < end {
                let next = buf.tokens[i + 1];
                if next.kind == TokenKind::Dollar {
                    // `$$` is a `$`.
                    out.push(Tt::Token(t));
                    i += 2;
                    continue;
                }
                if next.kind == TokenKind::OpenParen {
                    let close = buf.partner(i + 1).expect("balanced");
                    let tts = self.read(buf, i + 2, close, matcher);
                    i = close + 1;
                    let (separator, op, span) = match self.kleene(buf, &mut i, end, t.span.to(buf.tokens[close].span)) {
                        Some(r) => r,
                        None => return out,
                    };
                    out.push(Tt::Sequence { span: t.span.to(span), line_break_before: t.line_break_before, tts, separator, op });
                    continue;
                }
                if let Some((name, _)) = next.ident() {
                    i += 2;
                    if !matcher {
                        out.push(Tt::Var(t, name));
                        continue;
                    }
                    let kind = (i + 1 < end && buf.tokens[i].kind == TokenKind::Colon).then(|| buf.tokens[i + 1].ident()).flatten();
                    let Some((kind_name, _)) = kind else {
                        self.error(t.span.to(name.span), format!("missing fragment specifier for `${name}`: write `${name}:expr`, say"));
                        continue;
                    };
                    i += 2;
                    match FragmentKind::from_name(kind_name.name.as_str()) {
                        Some(kind) => out.push(Tt::Decl(name, kind, t.span.to(kind_name.span))),
                        None => {
                            self.ok = false;
                            self.psess
                                .dcx
                                .struct_span_err(kind_name.span, format!("invalid fragment specifier `{kind_name}`"))
                                .with_help(format!("valid fragment specifiers are {FRAGMENTS}"))
                                .emit();
                        }
                    }
                    continue;
                }
                self.error(next.span, format!("expected a name or `(` after `$`, found {}", next.to_descr()));
                return out;
            }
            if t.kind.open_delim().is_some() {
                let close = buf.partner(i).expect("balanced");
                let inner = self.read(buf, i + 1, close, matcher);
                out.push(Tt::Delimited(t, inner, buf.tokens[close]));
                i = close + 1;
                continue;
            }
            out.push(Tt::Token(t));
            i += 1;
        }
        out
    }

    /// After `$( … )`: an optional separator, then `*`, `+` or `?`.
    fn kleene(&mut self, buf: &TokenBuffer, i: &mut usize, end: usize, seq: Span) -> Option<(Option<Token>, KleeneOp, Span)> {
        fn op(t: &Token) -> Option<KleeneOp> {
            match t.kind {
                TokenKind::Star => Some(KleeneOp::ZeroOrMore),
                TokenKind::Plus => Some(KleeneOp::OneOrMore),
                TokenKind::Question => Some(KleeneOp::ZeroOrOne),
                _ => None,
            }
        }
        if *i < end {
            let t = buf.tokens[*i];
            if let Some(op) = op(&t) {
                *i += 1;
                return Some((None, op, t.span));
            }
            if *i + 1 < end
                && let Some(o) = op(&buf.tokens[*i + 1])
            {
                if o == KleeneOp::ZeroOrOne {
                    self.error(t.span, "the `?` macro repetition operator does not take a separator");
                    return None;
                }
                *i += 2;
                return Some((Some(t), o, buf.tokens[*i - 1].span));
            }
        }
        self.error(seq, "expected one of: `*`, `+`, or `?` after `$( … )`");
        None
    }

    /// A sequence that can match nothing would match forever.
    fn check_empty_sequences(&mut self, tts: &[Tt]) {
        for tt in tts {
            match tt {
                Tt::Delimited(_, inner, _) => self.check_empty_sequences(inner),
                Tt::Sequence { span, tts, separator, op, .. } => {
                    let empty = separator.is_none()
                        && *op != KleeneOp::ZeroOrOne
                        && tts.iter().all(|t| match t {
                            Tt::Decl(_, FragmentKind::Vis, _) => true,
                            Tt::Sequence { op, .. } => *op != KleeneOp::OneOrMore,
                            _ => false,
                        });
                    if empty {
                        self.error(*span, "repetition matches empty token tree");
                    }
                    self.check_empty_sequences(tts);
                }
                _ => {}
            }
        }
    }

    /// Rust's follow rules: what can come after a fragment, so that new
    /// syntax can't change what a macro matches. In `{ }` a line break can end
    /// a fragment too, so anything can follow.
    fn check_followers(&mut self, tts: &[Tt], braces: bool, after: &[Tt]) {
        for (i, tt) in tts.iter().enumerate() {
            let rest = &tts[i + 1..];
            match tt {
                Tt::Delimited(open, inner, _) => self.check_followers(inner, open.kind == TokenKind::OpenBrace, &[]),
                Tt::Sequence { tts: inner, separator, op, .. } => {
                    // What can follow the sequence's last fragment: its
                    // separator, or itself again, or what comes after it.
                    let mut follow: Vec<Tt> = Vec::new();
                    match separator {
                        Some(s) => follow.push(Tt::Token(*s)),
                        None if *op != KleeneOp::ZeroOrOne => follow.extend(first(inner)),
                        None => {}
                    }
                    follow.extend(first(rest));
                    if can_be_empty(rest) {
                        follow.extend(after.iter().cloned());
                    }
                    self.check_followers(inner, braces, &follow);
                }
                Tt::Decl(name, kind, _) if !braces => {
                    let mut follow = first(rest);
                    if can_be_empty(rest) {
                        follow.extend(after.iter().cloned());
                    }
                    for f in &follow {
                        if let Err(allowed) = may_follow(*kind, f) {
                            let what = match f {
                                Tt::Token(t) | Tt::Delimited(t, ..) => format!("`{}`", t.kind.as_string()),
                                Tt::Decl(n, ..) => format!("`${n}`"),
                                _ => continue,
                            };
                            self.ok = false;
                            self.psess
                                .dcx
                                .struct_span_err(
                                    f.span(),
                                    format!("`${name}` is followed by {what}, which is not allowed for `{}` fragments", kind.name()),
                                )
                                .with_span_label(f.span(), format!("not allowed after `{}` fragments", kind.name()))
                                .with_note(format!("allowed there are: {allowed}"))
                                .emit();
                            return;
                        }
                    }
                }
                _ => {}
            }
        }
    }

    fn flatten(&mut self, tts: &[Tt], depth: usize, names: &mut Vec<Ident>, out: &mut Vec<Loc>) {
        for tt in tts {
            match tt {
                Tt::Token(t) => out.push(Loc::Token(*t)),
                Tt::Delimited(open, inner, close) => {
                    out.push(Loc::Token(*open));
                    self.flatten(inner, depth, names, out);
                    out.push(Loc::Token(*close));
                }
                Tt::Sequence { tts, separator, op, .. } => {
                    let at = out.len();
                    let first = names.len();
                    out.push(Loc::End);
                    self.flatten(tts, depth + 1, names, out);
                    match separator {
                        Some(s) => {
                            out.push(Loc::Repeat { op: KleeneOp::ZeroOrOne, start: at + 1 });
                            *out.last_mut().unwrap() = Loc::Separator(*s);
                            out.push(Loc::RepeatAfterSeparator { start: at + 1 });
                        }
                        None => out.push(Loc::Repeat { op: *op, start: at + 1 }),
                    }
                    out[at] = Loc::Sequence { op: *op, first, count: names.len() - first, depth, after: out.len() };
                }
                Tt::Decl(name, kind, _) => {
                    out.push(Loc::Decl { kind: *kind, index: names.len(), depth });
                    names.push(*name);
                }
                Tt::Var(..) => unreachable!("a matcher has no plain `$name`"),
            }
        }
    }
}

impl FragmentKind {
    fn name(self) -> &'static str {
        match self {
            FragmentKind::Item => "item",
            FragmentKind::Block => "block",
            FragmentKind::Stmt => "stmt",
            FragmentKind::Pat { or: true } => "pat",
            FragmentKind::Pat { or: false } => "pat_param",
            FragmentKind::Expr => "expr",
            FragmentKind::Ty => "ty",
            FragmentKind::Ident => "ident",
            FragmentKind::Lifetime => "lifetime",
            FragmentKind::Literal => "literal",
            FragmentKind::Meta => "meta",
            FragmentKind::Path => "path",
            FragmentKind::Vis => "vis",
            FragmentKind::Tt => "tt",
        }
    }
}

fn can_be_empty(tts: &[Tt]) -> bool {
    tts.iter().all(|t| match t {
        Tt::Sequence { op, tts, .. } => *op != KleeneOp::OneOrMore || can_be_empty(tts),
        Tt::Decl(_, FragmentKind::Vis, _) => true,
        _ => false,
    })
}

/// What `tts` can start with.
fn first(tts: &[Tt]) -> Vec<Tt> {
    let mut out = Vec::new();
    for tt in tts {
        match tt {
            Tt::Sequence { tts: inner, separator, .. } => {
                out.extend(first(inner));
                if can_be_empty(inner)
                    && let Some(s) = separator
                {
                    out.push(Tt::Token(*s));
                }
            }
            _ => out.push(tt.clone()),
        }
        if !can_be_empty(std::slice::from_ref(tt)) {
            break;
        }
    }
    out
}

/// rustc's `is_in_follow`.
fn may_follow(kind: FragmentKind, next: &Tt) -> Result<(), &'static str> {
    use TokenKind as T;
    let token = match next {
        Tt::Token(t) | Tt::Delimited(t, ..) => Some(t.kind),
        _ => None,
    };
    let keyword = |names: &[Symbol]| matches!(token, Some(T::Ident(n, IdentIsRaw::No)) if names.contains(&n));
    let decl = |kinds: &[FragmentKind]| matches!(next, Tt::Decl(_, k, _) if kinds.contains(k));
    let (ok, allowed) = match kind {
        FragmentKind::Stmt | FragmentKind::Expr => {
            (matches!(token, Some(T::FatArrow | T::Comma | T::Semi)), "`=>`, `,` or `;`")
        }
        FragmentKind::Pat { or } => (
            matches!(token, Some(T::FatArrow | T::Comma | T::Eq))
                || (!or && matches!(token, Some(T::Or)))
                || keyword(&[kw::If, kw::In]),
            "`=>`, `,`, `=`, `if` or `in`",
        ),
        FragmentKind::Path | FragmentKind::Ty => (
            matches!(
                token,
                Some(T::OpenBrace | T::OpenBracket | T::Comma | T::FatArrow | T::Colon | T::Eq | T::Gt | T::Shr | T::Semi | T::Or)
            ) || keyword(&[kw::As, kw::Where])
                || decl(&[FragmentKind::Block]),
            "`{`, `[`, `=>`, `,`, `>`, `=`, `:`, `;`, `|`, `as` or `where`",
        ),
        FragmentKind::Vis => (
            matches!(token, Some(T::Comma | T::Ident(..))) || decl(&[FragmentKind::Ident, FragmentKind::Ty, FragmentKind::Path]),
            "`,`, an identifier or a type",
        ),
        _ => (true, ""),
    };
    if ok { Ok(()) } else { Err(allowed) }
}

// ---------------------------------------------------------------------------
// Matching
// ---------------------------------------------------------------------------

/// What a `$name` matched.
#[derive(Clone, Debug)]
enum Matched {
    /// One for each time round a sequence.
    Sequence(Vec<Matched>),
    Tokens(Arc<[Token]>),
}

/// One way the matcher could be matching.
#[derive(Clone)]
struct Way {
    at: usize,
    matched: std::rc::Rc<Vec<Matched>>,
}

impl Way {
    fn push(&mut self, index: usize, depth: usize, m: Matched) {
        let matched = std::rc::Rc::make_mut(&mut self.matched);
        if depth == 0 {
            debug_assert_eq!(matched.len(), index);
            matched.push(m);
            return;
        }
        let mut seq = &mut matched[index];
        for _ in 0..depth - 1 {
            let Matched::Sequence(items) = seq else { unreachable!() };
            seq = items.last_mut().unwrap();
        }
        let Matched::Sequence(items) = seq else { unreachable!() };
        items.push(m);
    }
}

enum Outcome {
    Success(Vec<Matched>),
    /// The token that didn't fit, and how far in it was.
    Failure(usize),
    /// A fragment didn't parse, or the macro is ambiguous: reported, and no
    /// other arm is tried, as in Rust.
    Error,
}

fn match_arm(psess: &ParseSess, rules: &MacroRules, arm: &Arm, args: &Arc<TokenBuffer>, braces: bool) -> Outcome {
    let start = Way { at: 0, matched: Default::default() };
    let mut current = vec![start];
    let mut pos = 0;
    // Whether line feeds end things at `pos`: directly inside `{ }`.
    let mut groups: Vec<bool> = vec![braces];
    loop {
        let token = args.tokens[pos];
        let mut next: Vec<Way> = Vec::new();
        let mut fragments: Vec<Way> = Vec::new();
        let mut finished: Vec<Way> = Vec::new();
        while let Some(mut way) = current.pop() {
            match &arm.matcher[way.at] {
                Loc::Token(t) => {
                    if t.kind == token.kind {
                        way.at += 1;
                        next.push(way);
                    }
                }
                &Loc::Sequence { op, first, count, depth, after } => {
                    for index in first..first + count {
                        way.push(index, depth, Matched::Sequence(Vec::new()));
                    }
                    if op != KleeneOp::OneOrMore {
                        current.push(Way { at: after, matched: way.matched.clone() });
                    }
                    way.at += 1;
                    current.push(way);
                }
                &Loc::Repeat { op, start } => {
                    current.push(Way { at: way.at + 1, matched: way.matched.clone() });
                    if op != KleeneOp::ZeroOrOne {
                        way.at = start;
                        current.push(way);
                    }
                }
                Loc::Separator(s) => {
                    current.push(Way { at: way.at + 2, matched: way.matched.clone() });
                    if s.kind == token.kind {
                        way.at += 1;
                        next.push(way);
                    }
                }
                &Loc::RepeatAfterSeparator { start } => {
                    way.at = start;
                    current.push(way);
                }
                Loc::Decl { kind, .. } => {
                    if token.kind != TokenKind::Eof && kind.can_begin(&token) || *kind == FragmentKind::Vis {
                        fragments.push(way);
                    }
                }
                Loc::End => {
                    if token.kind == TokenKind::Eof {
                        finished.push(way);
                    }
                }
            }
        }
        if token.kind == TokenKind::Eof && fragments.is_empty() {
            return match finished.len() {
                0 => Outcome::Failure(pos),
                1 => Outcome::Success(std::rc::Rc::unwrap_or_clone(finished.pop().unwrap().matched)),
                _ => {
                    psess.dcx.span_err(token.span, "ambiguity: multiple successful parses");
                    Outcome::Error
                }
            };
        }
        match (next.len(), fragments.len()) {
            (0, 0) => return Outcome::Failure(pos),
            (_, 0) => {
                current = next;
                if token.kind.open_delim().is_some() {
                    groups.push(token.kind == TokenKind::OpenBrace);
                } else if token.kind.close_delim().is_some() {
                    groups.pop();
                }
                pos += 1;
            }
            (0, 1) => {
                let mut way = fragments.pop().unwrap();
                let Loc::Decl { kind, index, depth } = arm.matcher[way.at] else { unreachable!() };
                let nl = groups.last().copied().unwrap_or(false);
                let (tokens, end) = match parse_fragment(psess, kind, args, pos, nl) {
                    Ok(r) => r,
                    Err(mut err) => {
                        err.span_label(token.span, format!("while parsing argument for this `{}` macro fragment", kind.name()));
                        err.emit();
                        return Outcome::Error;
                    }
                };
                way.push(index, depth, Matched::Tokens(tokens));
                way.at += 1;
                pos = end;
                current = vec![way];
            }
            (n, _) => {
                let options: Vec<String> = fragments
                    .iter()
                    .map(|w| {
                        let Loc::Decl { kind, index, .. } = arm.matcher[w.at] else { unreachable!() };
                        format!("`{}` (`${}`)", kind.name(), arm.names[index])
                    })
                    .collect();
                let other = match n {
                    0 => String::new(),
                    1 => " or 1 other option".to_string(),
                    n => format!(" or {n} other options"),
                };
                psess.dcx.span_err(
                    token.span,
                    format!(
                        "local ambiguity when calling macro `{}`: multiple parsing options: {}{other}",
                        rules.ident,
                        options.join(" or ")
                    ),
                );
                return Outcome::Error;
            }
        }
    }
}

/// Parses a fragment at `pos`: its tokens, and where it ends.
fn parse_fragment<'a>(
    psess: &'a ParseSess,
    kind: FragmentKind,
    args: &Arc<TokenBuffer>,
    pos: usize,
    nl: bool,
) -> Result<(Arc<[Token]>, usize), Diag<'a>> {
    // Statements, items and loose tokens keep the line breaks between them:
    // those end statements. Anything else is laid out as its `$name` is.
    match kind {
        FragmentKind::Tt => {
            let end = args.partner(pos).unwrap_or(pos) + 1;
            return Ok((args.tokens[pos..end].into(), end));
        }
        FragmentKind::Ident | FragmentKind::Lifetime => {
            return Ok(([Token { line_break_before: false, ..args.tokens[pos] }].into(), pos + 1));
        }
        _ => {}
    }
    let mut p = Parser::at(psess, args, pos, nl);
    // Whether it could regroup with what it's pasted next to.
    let mut group: Option<Fragment> = None;
    // The fragment is parsed again where it's pasted, so errors the parser
    // recovers from would be reported there: here, they're fatal.
    let (parsed, held) = psess.dcx.capture(|| -> Result<(), Diag<'a>> {
        match kind {
            FragmentKind::Expr => {
                let e: Box<Expr> = p.parse_expr()?;
                if needs_grouping(&e) {
                    group = Some(Fragment::Expr);
                }
            }
            FragmentKind::Literal => {
                p.parse_literal_maybe_minus()?;
            }
            FragmentKind::Ty => {
                let t = p.parse_ty()?;
                if !matches!(t.kind, TyKind::Path(None, _) | TyKind::Tup(_) | TyKind::Slice(_) | TyKind::Array(..) | TyKind::Paren(_) | TyKind::Never | TyKind::Error(_) | TyKind::Fallible(..)) {
                    group = Some(Fragment::Ty);
                }
            }
            FragmentKind::Path => {
                p.parse_path(vsc_parse::parser::PathStyle::Type)?;
            }
            FragmentKind::Pat { or: true } => {
                p.parse_pat_allow_top_alt()?;
            }
            FragmentKind::Pat { or: false } => {
                p.parse_pat_no_top_alt()?;
            }
            FragmentKind::Block => {
                p.parse_block()?;
            }
            FragmentKind::Stmt => {
                p.parse_full_stmt()?;
            }
            FragmentKind::Vis => {
                p.parse_visibility()?;
            }
            FragmentKind::Meta => {
                let lo = p.token.span;
                p.parse_attr_item(lo)?;
            }
            FragmentKind::Item => {
                let attrs = p.parse_outer_attributes()?;
                p.parse_item_common(attrs)?;
            }
            FragmentKind::Tt | FragmentKind::Ident | FragmentKind::Lifetime => unreachable!(),
        }
        Ok(())
    });
    parsed?;
    if let Some(first) = held.into_iter().find(|d| d.is_error()) {
        return Err(Diag::from_inner(&psess.dcx, first));
    }
    let Some(end) = p.position() else {
        let mut err = psess.dcx.struct_span_err(p.token.span, "a macro fragment ends in the middle of a token");
        err.note("put a space between the `>`s");
        return Err(err);
    };
    let mut tokens = args.tokens[pos..end].to_vec();
    if !matches!(kind, FragmentKind::Stmt | FragmentKind::Item)
        && let Some(first) = tokens.first_mut()
    {
        first.line_break_before = false;
    }
    // Line feeds between the parts of an expression, type, path or pattern
    // don't mean anything where it's pasted.
    if !matches!(kind, FragmentKind::Block | FragmentKind::Stmt | FragmentKind::Item) {
        let mut depth = 0;
        for t in &mut tokens {
            if t.kind.close_delim().is_some() {
                depth -= 1;
            }
            if depth == 0 {
                t.line_break_before = false;
            }
            if t.kind.open_delim().is_some() {
                depth += 1;
            }
        }
    }
    if let Some(fragment) = group {
        let span = args.tokens[pos].span.to(args.tokens[end - 1].span);
        tokens.insert(0, Token::new(TokenKind::OpenInvisible(fragment), span.shrink_to_lo()));
        tokens.push(Token::new(TokenKind::CloseInvisible(fragment), span.shrink_to_hi()));
    }
    Ok((tokens.into(), end))
}

// ---------------------------------------------------------------------------
// Writing the output
// ---------------------------------------------------------------------------

struct Transcriber<'a> {
    psess: &'a ParseSess,
    matched: FxHashMap<Symbol, &'a Matched>,
    expn: ExpnId,
    /// Contexts already marked with this expansion.
    marked: FxHashMap<SyntaxContext, SyntaxContext>,
    /// Which time round each enclosing sequence is.
    repeats: Vec<usize>,
    /// The next token starts a line: a `$(` or `$name` before it did.
    line_break: bool,
    out: Vec<Token>,
}

/// How many times to go round a sequence, as its variables say.
enum Rounds {
    /// None of its variables repeat here.
    Unconstrained,
    Times(usize, Ident),
    Contradiction(String),
}

impl Transcriber<'_> {
    fn mark(&mut self, span: Span) -> Span {
        let expn = self.expn;
        let ctxt = span.ctxt();
        span.with_ctxt(*self.marked.entry(ctxt).or_insert_with(|| ctxt.apply_mark(expn, Transparency::Opaque)))
    }

    /// Writes a token of the macro's own.
    fn push(&mut self, mut t: Token) {
        t.span = self.mark(t.span);
        self.paste(t);
    }

    fn paste(&mut self, mut t: Token) {
        t.line_break_before |= std::mem::take(&mut self.line_break);
        self.out.push(t);
    }

    /// What `name` matched, this time round.
    fn lookup(&self, name: Ident) -> Option<&Matched> {
        let mut m = *self.matched.get(&name.name)?;
        for &i in &self.repeats {
            match m {
                Matched::Sequence(items) => m = items.get(i)?,
                Matched::Tokens(_) => break,
            }
        }
        Some(m)
    }

    fn rounds(&self, tt: &Tt) -> Rounds {
        let combine = |a: Rounds, b: Rounds| match (a, b) {
            (Rounds::Unconstrained, x) | (x, Rounds::Unconstrained) => x,
            (c @ Rounds::Contradiction(_), _) | (_, c @ Rounds::Contradiction(_)) => c,
            (Rounds::Times(a, x), Rounds::Times(b, _)) if a == b => Rounds::Times(a, x),
            (Rounds::Times(a, x), Rounds::Times(b, y)) => Rounds::Contradiction(format!(
                "meta-variable `{x}` repeats {a} time{}, but `{y}` repeats {b} time{}",
                if a == 1 { "" } else { "s" },
                if b == 1 { "" } else { "s" }
            )),
        };
        match tt {
            Tt::Delimited(_, tts, _) | Tt::Sequence { tts, .. } => {
                tts.iter().map(|t| self.rounds(t)).fold(Rounds::Unconstrained, combine)
            }
            Tt::Var(_, name) => match self.lookup(*name) {
                Some(Matched::Sequence(items)) => Rounds::Times(items.len(), *name),
                _ => Rounds::Unconstrained,
            },
            _ => Rounds::Unconstrained,
        }
    }

    /// `Err` after an error.
    fn write(&mut self, tts: &[Tt]) -> Result<(), ()> {
        for tt in tts {
            match tt {
                Tt::Token(t) => self.push(*t),
                Tt::Delimited(open, inner, close) => {
                    self.push(*open);
                    self.write(inner)?;
                    self.push(*close);
                }
                Tt::Sequence { span, line_break_before, tts: inner, separator, op } => {
                    let times = match self.rounds(tt) {
                        Rounds::Times(n, _) => n,
                        Rounds::Unconstrained => {
                            let msg = "attempted to repeat an expression containing no syntax variables matched as repeating at this depth";
                            self.psess.dcx.span_err(*span, msg);
                            return Err(());
                        }
                        Rounds::Contradiction(msg) => {
                            self.psess.dcx.span_err(*span, msg);
                            return Err(());
                        }
                    };
                    if times == 0 && *op == KleeneOp::OneOrMore {
                        self.psess.dcx.span_err(*span, "this must repeat at least once");
                        return Err(());
                    }
                    for i in 0..times {
                        if i > 0
                            && let Some(s) = separator
                        {
                            self.push(*s);
                        }
                        // Without a separator, each time round is laid out as
                        // the first is.
                        self.line_break |= *line_break_before && (i == 0 || separator.is_none());
                        self.repeats.push(i);
                        let r = self.write(inner);
                        self.repeats.pop();
                        r?;
                    }
                }
                Tt::Var(dollar, name) => match self.lookup(*name) {
                    Some(Matched::Tokens(tokens)) => {
                        let tokens = tokens.clone();
                        for (i, t) in tokens.iter().enumerate() {
                            let mut t = *t;
                            if i == 0 {
                                t.line_break_before |= dollar.line_break_before;
                            }
                            self.paste(t);
                        }
                    }
                    Some(Matched::Sequence(_)) => {
                        self.psess.dcx.span_err(name.span, format!("variable `{name}` is still repeating at this depth"));
                        return Err(());
                    }
                    // Not this macro's: perhaps that of one in its output.
                    None => {
                        self.push(*dollar);
                        self.push(Token::new(TokenKind::Ident(name.name, IdentIsRaw::No), name.span));
                    }
                },
                Tt::Decl(..) => unreachable!("only matchers have `$name:kind`"),
            }
        }
        Ok(())
    }
}

/// Expands a call, or reports why it can't be.
pub fn expand(psess: &ParseSess, rules: &MacroRules, args: &TokenGroup, call_site: Span, expn: ExpnId) -> Option<TokenBuffer> {
    let braces = args.delim() == Delimiter::Brace;
    let input = Arc::new(args.to_buffer());
    let mut best: Option<usize> = None;
    for arm in &rules.arms {
        match match_arm(psess, rules, arm, &input, braces) {
            Outcome::Success(matched) => {
                let mut t = Transcriber {
                    psess,
                    matched: arm.names.iter().map(|n| n.name).zip(&matched).collect(),
                    expn,
                    marked: FxHashMap::default(),
                    repeats: Vec::new(),
                    line_break: false,
                    out: Vec::new(),
                };
                t.write(&arm.output).ok()?;
                let mut tokens = t.out;
                let end = SyntaxContext::ROOT.apply_mark(expn, Transparency::Opaque);
                tokens.push(Token::new(TokenKind::Eof, call_site.shrink_to_hi().with_ctxt(end)));
                return Some(TokenBuffer::new(tokens));
            }
            Outcome::Failure(at) => best = Some(best.map_or(at, |b: usize| b.max(at))),
            Outcome::Error => return None,
        }
    }
    // Report the arm that got furthest, as rustc does.
    let token = input.tokens[best.unwrap_or(0)];
    let mut err = if token.kind == TokenKind::Eof {
        psess
            .dcx
            .struct_span_err(call_site, format!("unexpected end of the arguments of macro `{}`", rules.ident))
            .with_span_label(args.dspan().close, "missing tokens in macro arguments")
    } else {
        psess
            .dcx
            .struct_span_err(token.span, format!("no arm of macro `{}` expected {}", rules.ident, token.to_descr()))
            .with_span_label(token.span, "no arm expected this token in the macro call")
    };
    err.span_note(rules.def_site, format!("the macro `{}` is defined here", rules.ident));
    err.emit();
    None
}
