//! AST nodes.
//!
//! Names follow rustc's `rustc_ast::ast`. Where Vertex adds something, the doc
//! comment names the exception it comes from.

mod expr;
mod item;
mod ty_pat;

pub use expr::*;
pub use item::*;
pub use ty_pat::*;

use vsc_span::{Ident, Span, Symbol};

use crate::node_id::NodeId;
use crate::token::{self, CommentKind, Delimiter};
use crate::tokenstream::{DelimSpan, TokenTree};

pub type P<T> = Box<T>;
pub type AttrVec = Vec<Attribute>;

// ---------------------------------------------------------------------------
// Crates, packages and source files (exception 1)
// ---------------------------------------------------------------------------

/// A crate: the package tree under the folder of its root file, plus any
/// loaded source-level external crates (such as `core`).
#[derive(Clone, Debug)]
pub struct Crate {
    pub root: Package,
    pub extern_crates: Vec<Package>,
    /// Dependencies loaded from metadata (`.vmeta`) instead of parsed: only
    /// their names are here, for expansion to know they're present.
    pub loaded_crates: Vec<vsc_span::Symbol>,
    /// Macros re-exported by this crate via `public import` / `internal import`.
    pub macro_reexports: Vec<MacroReexport>,
    pub id: NodeId,
    pub span: Span,
}

/// A package: every `.vs` file in one folder (Rust's `mod`). Its subfolders
/// with Vertex files in them are its child packages.
#[derive(Clone, Debug)]
pub struct Package {
    /// The folder's name; for the crate root, the crate's name.
    pub name: Ident,
    pub id: NodeId,
    pub files: Vec<SourceFile>,
    pub children: Vec<Package>,
    pub dir: std::path::PathBuf,
    pub span: Span,
}

impl Package {
    /// Every item in the package, from all its files.
    pub fn items(&self) -> impl Iterator<Item = &P<Item>> {
        self.files.iter().flat_map(|f| f.items.iter())
    }
}

/// One `.vs` file: an optional `package` declaration, imports, then items.
/// A folder's files together make one package (a Rust `mod`).
#[derive(Clone, Debug)]
pub struct SourceFile {
    pub package: Option<PackageDecl>,
    pub imports: Vec<Import>,
    pub items: Vec<P<Item>>,
    pub span: Span,
}

/// `package main`. Attributes on it apply to the whole package, which is
/// where Rust's inner attributes (`#![…]`) go.
#[derive(Clone, Debug)]
pub struct PackageDecl {
    pub attrs: AttrVec,
    pub name: Ident,
    pub span: Span,
}

/// One imported item in `import { HashMap, Error as IoError } from "io"`.
#[derive(Clone, Debug)]
pub struct ImportItem {
    pub ident: Ident,
    pub rename: Option<Ident>,
    pub span: Span,
}

/// `import "fs"`, `import geo from "./geometry"`,
/// `import { HashMap } from "collections"`, or
/// `import http, { Error as HttpError } from "http"`, or `import web from "@acme/web"`.
#[derive(Clone, Debug)]
pub struct Import {
    /// Attributes on the import: `@cfg` keeps it only where its predicate holds.
    pub attrs: AttrVec,
    /// `public import` / `internal import` re-exports what it imports (Rust's `pub use`).
    pub vis: Visibility,
    /// The name the package is bound to, if given.
    pub rename: Option<Ident>,
    /// Named items imported from the package (`{ … }`), if given.
    pub items: Option<Vec<ImportItem>>,
    /// The import path, without quotes.
    pub path: Symbol,
    pub path_span: Span,
    pub span: Span,
}

// ---------------------------------------------------------------------------
// Attributes (exception 9)
// ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub struct Attribute {
    pub kind: AttrKind,
    pub style: token::AttrStyle,
    pub span: Span,
}

#[derive(Clone, Debug)]
pub enum AttrKind {
    /// `@path`, `@path(…)`, `@path = expr`, `@unsafe(path …)`.
    Normal(P<NormalAttr>),
    /// `/// text` or `/** text */`.
    DocComment(CommentKind, Symbol),
}

#[derive(Clone, Debug)]
pub struct NormalAttr {
    pub unsafety: Safety,
    pub path: Path,
    pub args: AttrArgs,
}

#[derive(Clone, Debug)]
pub enum AttrArgs {
    /// `@inline`
    Empty,
    /// `@derive(Debug)`: the tokens between the delimiters.
    Delimited(DelimArgs),
    /// `@doc = "…"`
    Eq { eq_span: Span, expr: P<Expr> },
}

#[derive(Clone, Debug)]
pub struct DelimArgs {
    pub dspan: DelimSpan,
    pub delim: Delimiter,
    pub tokens: Vec<TokenTree>,
}

impl Attribute {
    /// The attribute's name, if it's a one-segment path (`@derive` → `derive`).
    pub fn name(&self) -> Option<Symbol> {
        match &self.kind {
            AttrKind::Normal(n) if n.path.segments.len() == 1 => Some(n.path.segments[0].ident.name),
            _ => None,
        }
    }

    pub fn is_doc_comment(&self) -> bool {
        matches!(self.kind, AttrKind::DocComment(..))
    }

    /// The string argument of `@name("text")` or `@name = "text"`.
    pub fn value_str(&self) -> Option<Symbol> {
        let AttrKind::Normal(n) = &self.kind else { return None };
        let is_str = |lit: &token::Lit| matches!(lit.kind, token::LitKind::Str | token::LitKind::StrRaw(_));
        match &n.args {
            AttrArgs::Eq { expr, .. } => match &expr.kind {
                ExprKind::Lit(lit) if is_str(lit) => Some(lit.symbol),
                _ => None,
            },
            AttrArgs::Delimited(d) => match d.tokens.as_slice() {
                [TokenTree::Token(t)] => match t.kind {
                    token::TokenKind::Literal(lit) if is_str(&lit) => Some(lit.symbol),
                    _ => None,
                },
                _ => None,
            },
            AttrArgs::Empty => None,
        }
    }

    /// Returns `true` if `attrs` contains `@allow(lint)` (including in a comma-separated list).
    pub fn is_lint_allowed(attrs: &[Attribute], lint: Symbol) -> bool {
        attrs.iter().any(|attr| {
            if attr.name() != Some(vsc_span::sym::allow) {
                return false;
            }
            let AttrKind::Normal(n) = &attr.kind else { return false };
            let AttrArgs::Delimited(d) = &n.args else { return false };
            d.tokens.iter().any(|tt| matches!(
                tt,
                TokenTree::Token(t) if matches!(t.kind, token::TokenKind::Ident(s, _) if s == lint)
            ))
        })
    }

    /// Parses `@runtime(threads = N)` from an attribute.
    /// Returns `Ok(None)` if not a `@runtime` attribute, `Ok(Some(n))` on valid positive `N`,
    /// or `Err((span, msg))` if `@runtime` is malformed.
    pub fn parse_runtime_threads(&self) -> Result<Option<u64>, (Span, &'static str)> {
        if self.name() != Some(vsc_span::sym::runtime) {
            return Ok(None);
        }
        let AttrKind::Normal(n) = &self.kind else { return Ok(None) };
        let AttrArgs::Delimited(d) = &n.args else {
            return Err((self.span, "`@runtime` expects arguments, e.g. `@runtime(threads = 1)`"));
        };
        match d.tokens.as_slice() {
            [
                TokenTree::Token(k),
                TokenTree::Token(eq),
                TokenTree::Token(val),
            ] if matches!(k.kind, token::TokenKind::Ident(s, _) if s == vsc_span::sym::threads)
                && matches!(eq.kind, token::TokenKind::Eq) =>
            {
                if let token::TokenKind::Literal(lit) = val.kind
                    && lit.kind == token::LitKind::Integer
                    && let Ok(n) = lit.symbol.as_str().replace('_', "").parse::<u64>()
                {
                    if n == 0 {
                        return Err((val.span, "`@runtime(threads = ...)` must be at least 1"));
                    }
                    return Ok(Some(n));
                }
                Err((val.span, "`@runtime(threads = ...)` expects a positive integer literal"))
            }
            _ => Err((self.span, "expected `@runtime(threads = N)`")),
        }
    }

    /// Parses `@link(name = "...", kind = "...")` or `@link(name = "...")`.
    /// Returns `Some((name, kind))` when valid.
    pub fn parse_link_attr(&self) -> Option<(String, Option<String>)> {
        if self.name() != Some(vsc_span::sym::link) {
            return None;
        }
        let AttrKind::Normal(n) = &self.kind else { return None };
        let AttrArgs::Delimited(d) = &n.args else { return None };
        let mut name: Option<String> = None;
        let mut kind: Option<String> = None;
        let mut i = 0;
        let toks = d.tokens.as_slice();
        while i + 2 < toks.len() {
            if let (
                TokenTree::Token(k),
                TokenTree::Token(eq),
                TokenTree::Token(val),
            ) = (&toks[i], &toks[i + 1], &toks[i + 2])
                && let token::TokenKind::Ident(key_sym, _) = k.kind
                && matches!(eq.kind, token::TokenKind::Eq)
                && let token::TokenKind::Literal(lit) = val.kind
                && matches!(lit.kind, token::LitKind::Str | token::LitKind::StrRaw(_))
            {
                match key_sym.as_str() {
                    "name" => name = Some(lit.symbol.as_str().to_string()),
                    "kind" => kind = Some(lit.symbol.as_str().to_string()),
                    _ => {}
                }
                i += 3;
                if i < toks.len()
                    && matches!(toks[i], TokenTree::Token(ref t) if matches!(t.kind, token::TokenKind::Comma))
                {
                    i += 1;
                }
                continue;
            }
            i += 1;
        }
        name.map(|n| (n, kind))
    }
}

// ---------------------------------------------------------------------------
// Paths (exception 7)
// ---------------------------------------------------------------------------

/// `a.b.C`. In expressions, the trailing segments may turn out to be fields
/// or a method: the parser can't tell `pkg.Name` from `value.field`, so name
/// resolution decides, as Go does.
#[derive(Clone, Debug)]
pub struct Path {
    pub span: Span,
    pub segments: Vec<PathSegment>,
}

impl Path {
    pub fn from_ident(ident: Ident) -> Path {
        Path { span: ident.span, segments: vec![PathSegment::from_ident(ident)] }
    }

    pub fn is_ident(&self, name: Symbol) -> bool {
        self.segments.len() == 1 && self.segments[0].args.is_none() && self.segments[0].ident.name == name
    }

    /// The single identifier, if the path is one plain name.
    pub fn as_ident(&self) -> Option<Ident> {
        match &self.segments[..] {
            [seg] if seg.args.is_none() => Some(seg.ident),
            _ => None,
        }
    }
}

#[derive(Clone, Debug)]
pub struct PathSegment {
    pub ident: Ident,
    pub id: NodeId,
    /// `<T, U>` or `(T) -> U`. Only type paths have these.
    pub args: Option<P<GenericArgs>>,
}

impl PathSegment {
    pub fn from_ident(ident: Ident) -> PathSegment {
        PathSegment { ident, id: crate::DUMMY_NODE_ID, args: None }
    }
}

#[derive(Clone, Debug)]
pub enum GenericArgs {
    /// `<A, B, Item = C>`
    AngleBracketed(AngleBracketedArgs),
    /// `(A, B) -> C`, as in `Fn(int64) -> int64`.
    Parenthesized(ParenthesizedArgs),
}

impl GenericArgs {
    pub fn span(&self) -> Span {
        match self {
            GenericArgs::AngleBracketed(a) => a.span,
            GenericArgs::Parenthesized(p) => p.span,
        }
    }
}

#[derive(Clone, Debug)]
pub struct AngleBracketedArgs {
    pub span: Span,
    pub args: Vec<AngleBracketedArg>,
}

#[derive(Clone, Debug)]
pub enum AngleBracketedArg {
    Arg(GenericArg),
    /// `Item = T` or `Item: Bound`.
    Constraint(AssocItemConstraint),
}

/// A generic argument. A bare name could be a type, a const or a lifetime;
/// the parser reads it as a type and name resolution fixes it up, as rustc
/// does for const arguments.
#[derive(Clone, Debug)]
pub enum GenericArg {
    /// `static`, or a name name resolution found to be a lifetime.
    Lifetime(Lifetime),
    Type(P<Ty>),
    Const(AnonConst),
}

#[derive(Clone, Debug)]
pub struct AssocItemConstraint {
    pub id: NodeId,
    pub ident: Ident,
    pub gen_args: Option<GenericArgs>,
    pub kind: AssocItemConstraintKind,
    pub span: Span,
}

#[derive(Clone, Debug)]
pub enum AssocItemConstraintKind {
    Equality { term: P<Ty> },
    Bound { bounds: GenericBounds },
}

#[derive(Clone, Debug)]
pub struct ParenthesizedArgs {
    pub span: Span,
    pub inputs: Vec<P<Ty>>,
    pub inputs_span: Span,
    /// `Fn(A) -> (B, error)`.
    pub error: Option<FnError>,
    pub output: FnRetTy,
}

/// `<T as Trait>` at the start of a qualified path.
#[derive(Clone, Debug)]
pub struct QSelf {
    pub ty: P<Ty>,
    pub path_span: Span,
    /// How many of the path's segments belong to the trait (`<T as a.Trait>.X`
    /// has 2).
    pub position: usize,
}

// ---------------------------------------------------------------------------
// Lifetimes (exception 13)
// ---------------------------------------------------------------------------

/// A lifetime, Rust's without the `'` (exception 13): `a`, `static`, `_`.
#[derive(Clone, Copy, Debug)]
pub struct Lifetime {
    pub ident: Ident,
}

impl Lifetime {
    pub fn span(&self) -> Span {
        self.ident.span
    }
}

// ---------------------------------------------------------------------------
// Generics
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Default)]
pub struct Generics {
    pub params: Vec<GenericParam>,
    pub where_clause: WhereClause,
    pub span: Span,
}

#[derive(Clone, Debug)]
pub struct GenericParam {
    pub id: NodeId,
    pub ident: Ident,
    pub attrs: AttrVec,
    pub bounds: GenericBounds,
    pub kind: GenericParamKind,
    pub span: Span,
}

#[derive(Clone, Debug)]
pub enum GenericParamKind {
    /// `src: b` (Rust's `'src: 'b`). The `b` parts are bounds.
    Lifetime,
    Type { default: Option<P<Ty>> },
    Const { ty: P<Ty>, kw_span: Span, default: Option<AnonConst> },
}

pub type GenericBounds = Vec<GenericBound>;

#[derive(Clone, Debug)]
pub enum GenericBound {
    Trait(PolyTraitRef),
    /// `a`: the type outlives `a` (Rust's `T: 'a`).
    Outlives(Lifetime),
    /// `use<T, src>`
    Use(Vec<Ident>, Span),
}

impl GenericBound {
    pub fn span(&self) -> Span {
        match self {
            GenericBound::Trait(t) => t.span,
            GenericBound::Outlives(o) => o.span(),
            GenericBound::Use(_, span) => *span,
        }
    }
}

#[derive(Clone, Debug)]
pub struct PolyTraitRef {
    /// `for<a>`
    pub bound_generic_params: Vec<GenericParam>,
    pub modifiers: TraitBoundModifiers,
    pub trait_ref: TraitRef,
    pub span: Span,
    /// Written as `(Trait)`.
    pub parens: bool,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct TraitBoundModifiers {
    /// `?Sized`
    pub maybe: bool,
}

#[derive(Clone, Debug)]
pub struct TraitRef {
    pub path: Path,
    pub ref_id: NodeId,
}

#[derive(Clone, Debug, Default)]
pub struct WhereClause {
    pub has_where_token: bool,
    pub predicates: Vec<WherePredicate>,
    pub span: Span,
}

#[derive(Clone, Debug)]
pub struct WherePredicate {
    pub id: NodeId,
    pub span: Span,
    pub kind: WherePredicateKind,
}

#[derive(Clone, Debug)]
pub enum WherePredicateKind {
    /// `T: Trait + a`, `for<a> &a T: Trait`.
    ///
    /// `a: [b]` (a lifetime outliving another, Rust's `'a: 'b`) parses as
    /// this too, with `a` as a type: only name resolution knows `a` is an
    /// lifetime.
    BoundPredicate { bound_generic_params: Vec<GenericParam>, bounded_ty: P<Ty>, bounds: GenericBounds },
}

