//! Hygiene (rustc's `rustc_span::hygiene`): which macro call made a token.
//!
//! Every [`Span`] has a [`SyntaxContext`]: the chain of macro expansions its
//! token came through, each with a [`Transparency`] that says whether a name
//! there means what it means where the macro was *called* or where it was
//! *defined*. Code written by hand is in the root context.
//!
//! `macro` items are `Opaque`, as Rust's are: a name in a macro's body is
//! looked up where the macro is, and a variable it declares can't be seen by
//! the caller. Procedural macros choose with `Span.callSite()`,
//! `Span.mixedSite()` and `Span.defSite()`.

use std::sync::Mutex;

use vsc_data_structures::FxHashMap;

use crate::{DUMMY_SP, Ident, Span, Symbol};

/// A chain of expansions. `SyntaxContext::ROOT` is code written by hand.
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default, Debug)]
pub struct SyntaxContext(u32);

/// One expansion of one macro call.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub struct ExpnId(u32);

#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Debug)]
pub enum Transparency {
    /// Names mean what they mean at the call: `callSite`.
    Transparent,
    /// Variables and labels belong to the macro, and everything else is
    /// looked up at the call: `mixedSite`.
    SemiOpaque,
    /// Names mean what they mean at the macro's definition: `defSite`.
    Opaque,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum MacroKind {
    /// `name(…)`
    Bang,
    /// `@name` on an item
    Attr,
    /// `@derive(Name)`
    Derive,
}

impl MacroKind {
    pub fn descr(self) -> &'static str {
        match self {
            MacroKind::Bang => "macro",
            MacroKind::Attr => "attribute macro",
            MacroKind::Derive => "derive macro",
        }
    }
}

/// What made an expansion.
#[derive(Clone, Copy, Debug)]
pub struct ExpnData {
    pub kind: MacroKind,
    pub macro_name: Symbol,
    /// The call, in the context it was written in.
    pub call_site: Span,
    /// The macro's definition.
    pub def_site: Span,
    /// The macro is defined in a function's body, so its names can be the
    /// function's variables and items.
    pub in_block: bool,
    /// The macro is another crate's, loaded from its metadata.
    pub imported: bool,
    /// The macro is procedural: what it makes has no package of its own to
    /// be written in, so it names packages without importing them (Rust's
    /// `::serde::Serialize`).
    pub procedural: bool,
}

#[derive(Clone, Copy)]
struct ContextData {
    outer_expn: ExpnId,
    outer_transparency: Transparency,
    parent: SyntaxContext,
    /// This context with only its `Opaque` marks.
    opaque: SyntaxContext,
    /// This context without its `Transparent` marks.
    opaque_and_semiopaque: SyntaxContext,
}

struct HygieneData {
    expansions: Vec<ExpnData>,
    contexts: Vec<ContextData>,
    marks: FxHashMap<(SyntaxContext, ExpnId, Transparency), SyntaxContext>,
}

static DATA: Mutex<Option<HygieneData>> = Mutex::new(None);

fn with<T>(f: impl FnOnce(&mut HygieneData) -> T) -> T {
    let mut data = DATA.lock().unwrap();
    f(data.get_or_insert_with(|| {
        let root = ContextData {
            outer_expn: ExpnId(0),
            outer_transparency: Transparency::Opaque,
            parent: SyntaxContext::ROOT,
            opaque: SyntaxContext::ROOT,
            opaque_and_semiopaque: SyntaxContext::ROOT,
        };
        let expn = ExpnData { kind: MacroKind::Bang, macro_name: crate::kw::Empty, call_site: DUMMY_SP, def_site: DUMMY_SP, in_block: false, imported: false, procedural: false };
        HygieneData { expansions: vec![expn], contexts: vec![root], marks: FxHashMap::default() }
    }))
}

impl HygieneData {
    fn ctxt(&self, c: SyntaxContext) -> ContextData {
        self.contexts[c.0 as usize]
    }

    fn marks(&self, mut c: SyntaxContext) -> Vec<(ExpnId, Transparency)> {
        let mut marks = Vec::new();
        while c != SyntaxContext::ROOT {
            let d = self.ctxt(c);
            marks.push((d.outer_expn, d.outer_transparency));
            c = d.parent;
        }
        marks.reverse();
        marks
    }

    fn apply_mark(&mut self, ctxt: SyntaxContext, expn: ExpnId, transparency: Transparency) -> SyntaxContext {
        if transparency == Transparency::Opaque {
            return self.apply_mark_internal(ctxt, expn, transparency);
        }
        let call = self.ctxt(self.expansions[expn.0 as usize].call_site.ctxt());
        let mut call_ctxt = if transparency == Transparency::SemiOpaque { call.opaque } else { call.opaque_and_semiopaque };
        if call_ctxt == SyntaxContext::ROOT {
            return self.apply_mark_internal(ctxt, expn, transparency);
        }
        // The call is itself in a macro's output: the marks of its tokens
        // go on top of the call's own.
        for (expn, transparency) in self.marks(ctxt) {
            call_ctxt = self.apply_mark_internal(call_ctxt, expn, transparency);
        }
        self.apply_mark_internal(call_ctxt, expn, transparency)
    }

    fn apply_mark_internal(&mut self, ctxt: SyntaxContext, expn: ExpnId, transparency: Transparency) -> SyntaxContext {
        let data = self.ctxt(ctxt);
        let mut opaque = data.opaque;
        let mut opaque_and_semiopaque = data.opaque_and_semiopaque;
        if transparency >= Transparency::Opaque {
            let parent = opaque;
            opaque = self.mark(parent, expn, transparency, |new| (new, new));
        }
        if transparency >= Transparency::SemiOpaque {
            let parent = opaque_and_semiopaque;
            opaque_and_semiopaque = self.mark(parent, expn, transparency, |new| (opaque, new));
        }
        self.mark(ctxt, expn, transparency, |_| (opaque, opaque_and_semiopaque))
    }

    fn mark(
        &mut self,
        parent: SyntaxContext,
        expn: ExpnId,
        transparency: Transparency,
        normalized: impl FnOnce(SyntaxContext) -> (SyntaxContext, SyntaxContext),
    ) -> SyntaxContext {
        if let Some(&c) = self.marks.get(&(parent, expn, transparency)) {
            return c;
        }
        let new = SyntaxContext(self.contexts.len() as u32);
        let (opaque, opaque_and_semiopaque) = normalized(new);
        self.contexts.push(ContextData { outer_expn: expn, outer_transparency: transparency, parent, opaque, opaque_and_semiopaque });
        self.marks.insert((parent, expn, transparency), new);
        new
    }
}

impl ExpnId {
    /// A new expansion.
    pub fn fresh(data: ExpnData) -> ExpnId {
        with(|d| {
            d.expansions.push(data);
            ExpnId(d.expansions.len() as u32 - 1)
        })
    }

    pub fn data(self) -> ExpnData {
        with(|d| d.expansions[self.0 as usize])
    }
}

impl SyntaxContext {
    pub const ROOT: SyntaxContext = SyntaxContext(0);

    #[inline]
    pub fn is_root(self) -> bool {
        self.0 == 0
    }

    /// This context, inside the expansion `expn`.
    pub fn apply_mark(self, expn: ExpnId, transparency: Transparency) -> SyntaxContext {
        with(|d| d.apply_mark(self, expn, transparency))
    }

    /// The context a *variable* or label belongs to.
    pub fn for_locals(self) -> SyntaxContext {
        if self.is_root() { self } else { with(|d| d.ctxt(self).opaque_and_semiopaque) }
    }

    /// The context an *item* is looked up in.
    pub fn for_items(self) -> SyntaxContext {
        if self.is_root() { self } else { with(|d| d.ctxt(self).opaque) }
    }

    /// Whether a procedural macro made what has this context.
    pub fn from_procedural_macro(self) -> bool {
        let mut c = self;
        while let Some((expn, parent)) = c.outer() {
            if expn.procedural {
                return true;
            }
            c = parent;
        }
        false
    }

    /// The outermost expansion's data, and the context without it.
    pub fn outer(self) -> Option<(ExpnData, SyntaxContext)> {
        if self.is_root() {
            return None;
        }
        Some(with(|d| {
            let c = d.ctxt(self);
            (d.expansions[c.outer_expn.0 as usize], c.parent)
        }))
    }
}

impl Span {
    /// Where the code this came from was written by hand: the outermost
    /// macro call, or the span itself.
    pub fn source_callsite(self) -> Span {
        let mut span = self;
        while let Some((expn, _)) = span.ctxt().outer() {
            span = expn.call_site;
        }
        span
    }

    /// The innermost call that's written in this crate, for code that another
    /// crate's macro made; otherwise the span itself.
    pub fn leave_imported_macros(self) -> Span {
        let mut span = self;
        while let Some((expn, _)) = span.ctxt().outer() {
            if !expn.imported {
                break;
            }
            span = expn.call_site;
        }
        span
    }

    /// The macro calls this came through, innermost first.
    pub fn macro_backtrace(self) -> Vec<ExpnData> {
        let mut calls: Vec<ExpnData> = Vec::new();
        let mut span = self;
        while let Some((expn, _)) = span.ctxt().outer() {
            // A macro that calls itself is listed once per place.
            if calls.last().is_none_or(|c| c.call_site != expn.call_site) {
                calls.push(expn);
            }
            span = expn.call_site;
        }
        calls
    }

    /// Both spans, seen from the innermost context they share.
    pub(crate) fn prepare_to_combine(self, other: Span) -> (Span, Span) {
        if self.ctxt() == other.ctxt() {
            return (self, other);
        }
        let mut outer = vec![self];
        while let Some((expn, _)) = outer.last().unwrap().ctxt().outer() {
            outer.push(expn.call_site);
        }
        let mut b = other;
        loop {
            if let Some(&a) = outer.iter().find(|a| a.ctxt() == b.ctxt()) {
                return (a, b);
            }
            match b.ctxt().outer() {
                Some((expn, _)) => b = expn.call_site,
                None => return (self.source_callsite(), b),
            }
        }
    }
}

/// `name` as it's written in `ctxt`. Names made by different expansions are
/// different symbols, so a scope keyed by symbol is hygienic as it is.
fn marked(name: Symbol, ctxt: SyntaxContext) -> Symbol {
    if ctxt.is_root() { name } else { Symbol::intern(&format!("{name}{MARK}{}", ctxt.0)) }
}

/// Separates a name from its context in a marked symbol; no source name has it.
const MARK: char = '\u{1}';

impl Symbol {
    /// Whether hygiene added something to the name: only a macro's own output
    /// can use it.
    pub fn is_marked(self) -> bool {
        self.as_str().contains(MARK)
    }

    /// The name as written, without what hygiene added.
    pub fn unmarked(self) -> Symbol {
        match self.as_str().split_once(MARK) {
            Some((name, _)) => Symbol::intern(name),
            None => self,
        }
    }
}

impl Ident {
    /// The key for a variable, parameter or label of this name.
    #[inline]
    pub fn local_key(self) -> Symbol {
        if self.span.ctxt().is_root() { self.name } else { marked(self.name, self.span.ctxt().for_locals()) }
    }

    /// The key for an item of this name.
    #[inline]
    pub fn item_key(self) -> Symbol {
        if self.span.ctxt().is_root() { self.name } else { marked(self.name, self.span.ctxt().for_items()) }
    }

    /// This name as it was before it came through the macro defined at
    /// `def_site`, if that's the last one it came through.
    pub fn leave_macro(self, def_site: Span) -> Option<Ident> {
        let (expn, parent) = self.span.ctxt().outer()?;
        (expn.def_site == def_site).then(|| Ident::new(self.name, self.span.with_ctxt(parent)))
    }

    pub fn for_locals(self) -> Ident {
        Ident::new(self.name, self.span.with_ctxt(self.span.ctxt().for_locals()))
    }

    pub fn for_items(self) -> Ident {
        Ident::new(self.name, self.span.with_ctxt(self.span.ctxt().for_items()))
    }

    /// The scopes to look an item of this name up in: the key to use where
    /// the name is, then for each macro it was written in, the key to use
    /// where that macro is defined.
    pub fn item_scopes(self) -> Vec<(Symbol, Option<ExpnData>)> {
        let mut ctxt = self.span.ctxt().for_items();
        let mut scopes = vec![(marked(self.name, ctxt), None)];
        while let Some((expn, parent)) = ctxt.outer() {
            ctxt = parent;
            scopes.push((marked(self.name, ctxt), Some(expn)));
        }
        scopes
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::BytePos;

    fn expansion(call: Span, at: u32) -> ExpnId {
        let def = Span::new(BytePos(at), BytePos(at + 1));
        ExpnId::fresh(ExpnData { kind: MacroKind::Bang, macro_name: Symbol::intern("m"), call_site: call, def_site: def, in_block: false, imported: false, procedural: false })
    }

    #[test]
    fn names_of_different_expansions_differ() {
        let call = Span::new(BytePos(10), BytePos(20));
        let body = Span::new(BytePos(2), BytePos(3));
        let x = Symbol::intern("x");
        let one = Ident::new(x, body.with_ctxt(SyntaxContext::ROOT.apply_mark(expansion(call, 1), Transparency::Opaque)));
        let two = Ident::new(x, body.with_ctxt(SyntaxContext::ROOT.apply_mark(expansion(call, 1), Transparency::Opaque)));
        assert_ne!(one.local_key(), two.local_key());
        assert_ne!(one.local_key(), x);
        assert_eq!(one.local_key().unmarked(), x);
        assert_eq!(one.item_scopes().last().unwrap().0, x);
    }

    #[test]
    fn call_site_and_mixed_site() {
        let call = Span::new(BytePos(10), BytePos(20));
        let x = Symbol::intern("x");
        let at = |t| Ident::new(x, call.with_ctxt(SyntaxContext::ROOT.apply_mark(expansion(call, 1), t)));
        assert_eq!(at(Transparency::Transparent).local_key(), x);
        assert_ne!(at(Transparency::SemiOpaque).local_key(), x);
        assert_eq!(at(Transparency::SemiOpaque).item_key(), x);
    }

    #[test]
    fn combining() {
        let call = Span::new(BytePos(10), BytePos(20));
        let arg = Span::new(BytePos(14), BytePos(15));
        let body = Span::new(BytePos(2), BytePos(3)).with_ctxt(SyntaxContext::ROOT.apply_mark(expansion(call, 1), Transparency::Opaque));
        assert_eq!(arg.to(body), call);
        assert_eq!(body.to(arg), call);
        assert_eq!(body.source_callsite(), call);
    }
}
