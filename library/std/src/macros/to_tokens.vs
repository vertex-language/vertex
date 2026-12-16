// What `quote` needs at run time: `ToTokens` (quote's trait of the same
// name) and the helpers its output calls. They live here rather than in
// `quote` because a `type macro` module holds only macros.

package macros

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Iterator, IntoIterator } from "core/iter"
import { BitOr } from "core/ops"
import { Iter as SliceIter } from "core/slice"
import { Str } from "core/str"
import { Vec } from "alloc/vec"
import { Box } from "alloc/boxed"
import { String, ToString } from "alloc/string"
import { Rc } from "alloc/rc"

/// Something that can be written as tokens, as `#value` in `quote` writes
/// it (Rust's `quote::ToTokens`).
public trait ToTokens {
    /// Appends its tokens to `tokens`.
    func toTokens(&self, tokens: &mut TokenStream)

    /// Its tokens, as a stream of their own.
    func toTokenStream(&self) -> TokenStream {
        var tokens = TokenStream.new()
        self.toTokens(&mut tokens)
        tokens
    }
}

implement ToTokens for TokenStream {
    func toTokens(&self, tokens: &mut TokenStream) {
        for t in self.trees() {
            tokens.push(t.clone())
        }
    }
}

implement ToTokens for TokenTree {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(self.clone()) }
}

implement ToTokens for Group {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Group(self.clone())) }
}

implement ToTokens for Ident {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Ident(self.clone())) }
}

implement ToTokens for Punct {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Punct(self.clone())) }
}

implement ToTokens for Literal {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(self.clone())) }
}

implement<a, T: ToTokens + ?Sized> ToTokens for &a T {
    func toTokens(&self, tokens: &mut TokenStream) { (**self).toTokens(tokens) }
}

implement<a, T: ToTokens + ?Sized> ToTokens for &a mut T {
    func toTokens(&self, tokens: &mut TokenStream) { (**self).toTokens(tokens) }
}

implement<T: ToTokens + ?Sized> ToTokens for Box<T> {
    func toTokens(&self, tokens: &mut TokenStream) { (**self).toTokens(tokens) }
}

implement<T: ToTokens + ?Sized> ToTokens for Rc<T> {
    func toTokens(&self, tokens: &mut TokenStream) { (**self).toTokens(tokens) }
}

/// Nothing for `None`.
implement<T: ToTokens> ToTokens for Option<T> {
    func toTokens(&self, tokens: &mut TokenStream) {
        if let Option.Some(t) = self {
            t.toTokens(tokens)
        }
    }
}

/// A string literal.
implement ToTokens for Str {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.string(self))) }
}

/// A string literal.
implement ToTokens for String {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.string(self.asStr()))) }
}

implement ToTokens for char {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.character(*self))) }
}

implement ToTokens for bool {
    func toTokens(&self, tokens: &mut TokenStream) {
        let word = if *self { "true" } else { "false" }
        tokens.push(TokenTree.Ident(Ident.new(word, Span.callSite())))
    }
}

/// Numbers are written with their type, as `1i32`.
implement ToTokens for int8 {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.int8Suffixed(*self))) }
}
implement ToTokens for int16 {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.int16Suffixed(*self))) }
}
implement ToTokens for int32 {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.int32Suffixed(*self))) }
}
implement ToTokens for int64 {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.int64Suffixed(*self))) }
}
implement ToTokens for int128 {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.int128Suffixed(*self))) }
}
implement ToTokens for int {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.intSuffixed(*self))) }
}
implement ToTokens for uint8 {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.uint8Suffixed(*self))) }
}
implement ToTokens for uint16 {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.uint16Suffixed(*self))) }
}
implement ToTokens for uint32 {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.uint32Suffixed(*self))) }
}
implement ToTokens for uint64 {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.uint64Suffixed(*self))) }
}
implement ToTokens for uint128 {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.uint128Suffixed(*self))) }
}
implement ToTokens for uint {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.uintSuffixed(*self))) }
}
implement ToTokens for float32 {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.float32Suffixed(*self))) }
}
implement ToTokens for float64 {
    func toTokens(&self, tokens: &mut TokenStream) { tokens.push(TokenTree.Literal(Literal.float64Suffixed(*self))) }
}

// ---------------------------------------------------------------------------
// Appending (quote's `TokenStreamExt`)
// ---------------------------------------------------------------------------

implement TokenStream {
    /// Appends each item's tokens.
    public func appendAll<T: ToTokens, I: IntoIterator<Item = T>>(&mut self, items: I) {
        for item in items {
            item.toTokens(self)
        }
    }

    /// Appends each item's tokens, with `separator`'s between them.
    public func appendSeparated<T: ToTokens, I: IntoIterator<Item = T>, S: ToTokens>(&mut self, items: I, separator: S) {
        var first = true
        for item in items {
            if !first {
                separator.toTokens(self)
            }
            first = false
            item.toTokens(self)
        }
    }

    /// Appends each item's tokens, each followed by `terminator`'s.
    public func appendTerminated<T: ToTokens, I: IntoIterator<Item = T>, S: ToTokens>(&mut self, items: I, terminator: S) {
        for item in items {
            item.toTokens(self)
            terminator.toTokens(self)
        }
    }
}

// ---------------------------------------------------------------------------
// What `quote`'s output calls
// ---------------------------------------------------------------------------

// `#(…)*` (quote's `__private::ext`). Each variable in a repetition is bound
// through `quoteIntoIter`, which method probing resolves as in Rust's
// `quote`: an iterator by value repeats its items, a `Vec`, slice or array
// (by `&`) repeats its elements, and anything else that's `ToTokens` repeats
// itself every time. At least one must repeat: a `ThereIsNoIteratorInRepetition` left at
// the end is a type error, the way `quote` reports "no iterator".

/// A variable in `#(…)*` that repeats.
public struct HasIterator

/// A variable in `#(…)*` that's the same every time.
public struct ThereIsNoIteratorInRepetition

implement BitOr<HasIterator> for HasIterator {
    type Output = HasIterator
    func bitor(self, _: HasIterator) -> HasIterator { HasIterator }
}

implement BitOr<ThereIsNoIteratorInRepetition> for HasIterator {
    type Output = HasIterator
    func bitor(self, _: ThereIsNoIteratorInRepetition) -> HasIterator { HasIterator }
}

implement BitOr<HasIterator> for ThereIsNoIteratorInRepetition {
    type Output = HasIterator
    func bitor(self, _: HasIterator) -> HasIterator { HasIterator }
}

implement BitOr<ThereIsNoIteratorInRepetition> for ThereIsNoIteratorInRepetition {
    type Output = ThereIsNoIteratorInRepetition
    func bitor(self, _: ThereIsNoIteratorInRepetition) -> ThereIsNoIteratorInRepetition { ThereIsNoIteratorInRepetition }
}

/// An iterator in `#(…)*`, taken by value.
public trait RepIteratorExt: Iterator + Sized {
    func quoteIntoIter(self) -> (Self, HasIterator) { (self, HasIterator) }
    func quoteNext(&mut self) -> Option<Self.Item> { self.next() }
}

implement<I: Iterator> RepIteratorExt for I {}

/// A `ToTokens` value in `#(…)*`: the same at every repetition.
public trait RepToTokensExt {
    func quoteNext(&self) -> Option<&Self> { Option.Some(self) }
    func quoteIntoIter(&self) -> (&Self, ThereIsNoIteratorInRepetition) { (self, ThereIsNoIteratorInRepetition) }
}

implement<T: ToTokens + ?Sized> RepToTokensExt for T {}

/// A collection in `#(…)*`, borrowed: its elements in turn.
public trait RepAsIteratorExt<q> {
    type Iter: Iterator
    func quoteIntoIter(&q self) -> (Self.Iter, HasIterator)
}

implement<q, a, T: RepAsIteratorExt<q> + ?Sized> RepAsIteratorExt<q> for &a T {
    type Iter = T.Iter
    func quoteIntoIter(&q self) -> (T.Iter, HasIterator) { <T as RepAsIteratorExt<q>>.quoteIntoIter(*self) }
}

implement<q, a, T: RepAsIteratorExt<q> + ?Sized> RepAsIteratorExt<q> for &a mut T {
    type Iter = T.Iter
    func quoteIntoIter(&q self) -> (T.Iter, HasIterator) { <T as RepAsIteratorExt<q>>.quoteIntoIter(*self) }
}

implement<q, T: q> RepAsIteratorExt<q> for [T] {
    type Iter = SliceIter<q, T>
    func quoteIntoIter(&q self) -> (SliceIter<q, T>, HasIterator) { (self.iter(), HasIterator) }
}

implement<q, T: q, const N: uint> RepAsIteratorExt<q> for [T; N] {
    type Iter = SliceIter<q, T>
    func quoteIntoIter(&q self) -> (SliceIter<q, T>, HasIterator) { (self.iter(), HasIterator) }
}

implement<q, T: q> RepAsIteratorExt<q> for Vec<T> {
    type Iter = SliceIter<q, T>
    func quoteIntoIter(&q self) -> (SliceIter<q, T>, HasIterator) { (self.iter(), HasIterator) }
}

implement<q, T: RepAsIteratorExt<q>> RepAsIteratorExt<q> for RepInterp<T> {
    type Iter = T.Iter
    func quoteIntoIter(&q self) -> (T.Iter, HasIterator) { self.0.quoteIntoIter() }
}

/// A repeated variable's value at one repetition.
public struct RepInterp<T>(public T)

implement<T> RepInterp<T> {
    /// Itself, for a repetition nested in the one that bound it.
    public func quoteNext(self) -> Option<T> { Option.Some(self.0) }
}

implement<T: Iterator> Iterator for RepInterp<T> {
    type Item = T.Item
    func next(&mut self) -> Option<T.Item> { self.0.next() }
}

implement<T: ToTokens> ToTokens for RepInterp<T> {
    func toTokens(&self, tokens: &mut TokenStream) { self.0.toTokens(tokens) }
}

/// Fails to compile, with this type in the message, when a `#(…)*` has no
/// variable that repeats.
public func quoteCheckRepeats(_: HasIterator) {}

/// Appends the tokens of `text`, lexed, the first of them starting a line
/// or not. For `quote`'s output.
public func quoteText(tokens: &mut TokenStream, text: &string, startsLine: bool) {
    var lexed = match lex(text) {
        CoreResult.Ok(s) => s
        CoreResult.Err(e) => panic("quote: {} in `{}`", e, text)
    }
    lexed.setStartsLine(startsLine)
    tokens.append(lexed)
}

/// As `quoteText`, with every token at `span`. For `quoteSpanned`.
public func quoteTextSpanned(tokens: &mut TokenStream, text: &string, startsLine: bool, span: Span) {
    var lexed = TokenStream.new()
    quoteText(&mut lexed, text, startsLine)
    for t in lexed {
        tokens.push(respan(t, span))
    }
}

func respan(tree: TokenTree, span: Span) -> TokenTree {
    match tree {
        TokenTree.Group(g) => {
            var inner = TokenStream.new()
            for t in g.stream {
                inner.push(respan(t, span))
            }
            TokenTree.Group(Group.withSpans(g.delimiter, inner, span, span, span, g.startsLine, g.closeStartsLine))
        }
        other => {
            var other = other
            other.setSpan(span)
            other
        }
    }
}

/// Appends `value`'s tokens, the first of them starting a line or not.
public func quoteInterp<T: ToTokens + ?Sized>(tokens: &mut TokenStream, value: &T, startsLine: bool) {
    var s = value.toTokenStream()
    if startsLine {
        s.setStartsLine(true)
    }
    tokens.append(s)
}

/// Appends a group holding `inner`.
public func quoteGroup(tokens: &mut TokenStream, delimiter: Delimiter, inner: TokenStream, startsLine: bool, closeStartsLine: bool) {
    let span = Span.callSite()
    tokens.push(TokenTree.Group(Group.withSpans(delimiter, inner, span, span, span, startsLine, closeStartsLine)))
}

/// As `quoteGroup`, at `span`.
public func quoteGroupSpanned(tokens: &mut TokenStream, delimiter: Delimiter, inner: TokenStream, startsLine: bool, closeStartsLine: bool, span: Span) {
    tokens.push(TokenTree.Group(Group.withSpans(delimiter, inner, span, span, span, startsLine, closeStartsLine)))
}
