/// Tokens, for procedural macros (Rust's `proc_macro`).
///
/// A procedural macro is a function from tokens to tokens, in a module whose
/// `vs.mod` sets `kind = "macro"`:
///
/// ```vertex
/// import { TokenStream } from "macros"
///
/// @macro
/// public func answer(input: TokenStream) -> TokenStream {
///     "42".parse<TokenStream>().unwrap()
/// }
/// ```
///
/// `@macro` makes `answer(…)`, `@attributeMacro` makes `@name` on an item,
/// and `@deriveMacro(Name, attributes(helper))` makes `@derive(Name)`.
///
/// Everything here works outside a running macro too (it's also Rust's
/// `proc-macro2`), so `syntax` and `quote` can be tested like any package.
///
/// Vertex ends statements at line breaks (exception 10), and Rust's tokens
/// carry none. So every token here knows whether a line starts with it:
/// `startsLine()` and `setStartsLine(…)`. Tokens made one by one start no
/// line, so a macro's output either sets them or separates with `;`.
package macros

import { Option } from "core/option"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { From } from "core/convert"
import { Iterator, IntoIterator, FromIterator, Extend } from "core/iter"
import { FromStr, Str } from "core/str"
import { Error as CoreError } from "core/error"
import { Vec, IntoIter as VecIntoIter } from "alloc/vec"
import { String, ToString } from "alloc/string"
import { Stdout, stdout, BlockingWriter } from "std/io"

// ---------------------------------------------------------------------------
// Spans
// ---------------------------------------------------------------------------

/// Where a token came from, for errors and hygiene. Inside a macro it names
/// a place the compiler knows; spans can't be looked inside.
@derive(Clone, Copy, PartialEq, Eq, Hash)
public struct Span {
    id: uint32
}

implement Span {
    /// The macro call. Names with this span mean what they mean there, as if
    /// the caller had written them.
    public func callSite() -> Span { Span { id: 0 } }

    /// Variables, labels and `$crate` from the macro, everything else from
    /// the caller: `macro` hygiene for locals.
    public func mixedSite() -> Span { Span { id: 1 } }

    /// The macro's definition: names mean what they mean in the macro's
    /// module, and the caller can't see what it declares.
    public func defSite() -> Span { Span { id: 2 } }

    /// A span that covers both. Spans can't be looked inside, so this is
    /// always `None`, as in Rust outside nightly.
    public func join(&self, other: Span) -> Option<Span> { Option.None }

    /// Resolves names as `other` does, at this span's place. Spans keep one
    /// place and one way to resolve, so this is `other`.
    public func resolvedAt(&self, other: Span) -> Span { other }

    /// Resolves names as this span does, at `other`'s place.
    public func locatedAt(&self, other: Span) -> Span { *self }

    /// The source text the span covers, if the compiler kept it: `None`.
    public func sourceText(&self) -> Option<String> { Option.None }

    /// The span's number, for the bridge.
    public func id(&self) -> uint32 { self.id }

    public func fromId(id: uint32) -> Span { Span { id } }
}

implement Debug for Span {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("#")?
        Display.fmt(&self.id, f)?
    }
}

// ---------------------------------------------------------------------------
// Token streams
// ---------------------------------------------------------------------------

/// A sequence of token trees. Cheap to build, clone and iterate.
@derive(Clone, Default)
public struct TokenStream {
    trees: Vec<TokenTree>
}

implement TokenStream {
    public func new() -> TokenStream { TokenStream { trees: Vec.new() } }

    public func isEmpty(&self) -> bool { self.trees.isEmpty() }

    /// The trees, without taking the stream.
    public func trees(&self) -> &[TokenTree] { self.trees.asSlice() }

    public func len(&self) -> uint { self.trees.len() }

    public func push(&mut self, tree: TokenTree) { self.trees.push(tree) }

    /// Adds every tree of `other`.
    public func append(&mut self, other: TokenStream) {
        for t in other.trees {
            self.trees.push(t)
        }
    }

    /// Makes the first token start a line (or not), as when the stream is
    /// pasted where a line starts.
    public func setStartsLine(&mut self, starts: bool) {
        if !self.trees.isEmpty() {
            self.trees[0].setStartsLine(starts)
        }
    }

    /// Whether the first token starts a line.
    public func startsLine(&self) -> bool {
        match self.trees.first() {
            Option.Some(t) => t.startsLine()
            Option.None => false
        }
    }
}

implement IntoIterator for TokenStream {
    type Item = TokenTree
    type IntoIter = VecIntoIter<TokenTree>

    func intoIter(self) -> VecIntoIter<TokenTree> { self.trees.intoIter() }
}

implement From<TokenTree> for TokenStream {
    func from(tree: TokenTree) -> TokenStream {
        var trees: Vec<TokenTree> = Vec.new()
        trees.push(tree)
        TokenStream { trees }
    }
}

implement FromIterator<TokenTree> for TokenStream {
    func fromIter<I: IntoIterator<Item = TokenTree>>(iter: I) -> TokenStream
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = TokenTree>
    {
        var s = TokenStream.new()
        s.extend(iter)
        s
    }
}

implement FromIterator<TokenStream> for TokenStream {
    func fromIter<I: IntoIterator<Item = TokenStream>>(iter: I) -> TokenStream
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = TokenStream>
    {
        var s = TokenStream.new()
        s.extend(iter)
        s
    }
}

implement Extend<TokenTree> for TokenStream {
    func extend<I: IntoIterator<Item = TokenTree>>(&mut self, iter: I)
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = TokenTree>
    {
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(t) => self.trees.push(t)
                Option.None => break
            }
        }
    }
}

implement Extend<TokenStream> for TokenStream {
    func extend<I: IntoIterator<Item = TokenStream>>(&mut self, iter: I)
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = TokenStream>
    {
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(s) => self.append(s)
                Option.None => break
            }
        }
    }
}

implement FromStr for TokenStream {
    type Err = LexError

    /// Lexes Vertex source, as the compiler does. Spans are `callSite()`.
    func fromStr(src: &string) -> (TokenStream, error<LexError>) {
        lex(src)?
    }
}

implement Display for TokenStream {
    /// The tokens as source text: a space between tokens, none after a
    /// `Joint` punctuation mark, and a line break before a token that
    /// starts a line. It lexes back to the same tokens.
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        var out = String.new()
        printTrees(self.trees.asSlice(), &mut out)
        f.writeStr(out.asStr())?
    }
}

implement Debug for TokenStream {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("TokenStream ")?
        f.debugList().entries(self.trees.iter()).finish()?
    }
}

func printTrees(trees: &[TokenTree], out: &mut String) {
    var joint = true
    for t in trees {
        if t.startsLine() && !out.isEmpty() {
            out.push('\n')
        } else if !joint {
            out.push(' ')
        }
        joint = false
        match t {
            TokenTree.Group(g) => {
                match g.delimiter {
                    Delimiter.Parenthesis => out.push('(')
                    Delimiter.Brace => out.push('{')
                    Delimiter.Bracket => out.push('[')
                    Delimiter.None => {}
                }
                printTrees(g.stream.trees.asSlice(), out)
                if g.closeStartsLine {
                    out.push('\n')
                }
                match g.delimiter {
                    Delimiter.Parenthesis => out.push(')')
                    Delimiter.Brace => out.push('}')
                    Delimiter.Bracket => out.push(']')
                    Delimiter.None => {}
                }
            }
            TokenTree.Ident(i) => {
                if i.raw {
                    out.pushStr("r#")
                }
                out.pushStr(i.name.asStr())
            }
            TokenTree.Punct(p) => {
                out.push(p.ch)
                joint = p.spacing == Spacing.Joint
            }
            TokenTree.Literal(l) => out.pushStr(l.text.asStr())
        }
    }
}

// ---------------------------------------------------------------------------
// Token trees
// ---------------------------------------------------------------------------

/// One token, or a delimited group of them.
@derive(Clone)
public enum TokenTree {
    Group(Group)
    Ident(Ident)
    Punct(Punct)
    Literal(Literal)
}

implement TokenTree {
    public func span(&self) -> Span {
        match self {
            TokenTree.Group(g) => g.span
            TokenTree.Ident(i) => i.span
            TokenTree.Punct(p) => p.span
            TokenTree.Literal(l) => l.span
        }
    }

    public func setSpan(&mut self, span: Span) {
        match self {
            TokenTree.Group(g) => g.setSpan(span)
            TokenTree.Ident(i) => i.span = span
            TokenTree.Punct(p) => p.span = span
            TokenTree.Literal(l) => l.span = span
        }
    }

    public func startsLine(&self) -> bool {
        match self {
            TokenTree.Group(g) => g.startsLine
            TokenTree.Ident(i) => i.startsLine
            TokenTree.Punct(p) => p.startsLine
            TokenTree.Literal(l) => l.startsLine
        }
    }

    public func setStartsLine(&mut self, starts: bool) {
        match self {
            TokenTree.Group(g) => g.startsLine = starts
            TokenTree.Ident(i) => i.startsLine = starts
            TokenTree.Punct(p) => p.startsLine = starts
            TokenTree.Literal(l) => l.startsLine = starts
        }
    }
}

implement From<Group> for TokenTree {
    func from(g: Group) -> TokenTree { TokenTree.Group(g) }
}

implement From<Ident> for TokenTree {
    func from(i: Ident) -> TokenTree { TokenTree.Ident(i) }
}

implement From<Punct> for TokenTree {
    func from(p: Punct) -> TokenTree { TokenTree.Punct(p) }
}

implement From<Literal> for TokenTree {
    func from(l: Literal) -> TokenTree { TokenTree.Literal(l) }
}

implement Display for TokenTree {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        var out = String.new()
        var one: Vec<TokenTree> = Vec.new()
        var t = self.clone()
        t.setStartsLine(false)
        one.push(t)
        printTrees(one.asSlice(), &mut out)
        f.writeStr(out.asStr())?
    }
}

implement Debug for TokenTree {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match self {
            TokenTree.Group(g) => Debug.fmt(g, f)?
            TokenTree.Ident(i) => Debug.fmt(i, f)?
            TokenTree.Punct(p) => Debug.fmt(p, f)?
            TokenTree.Literal(l) => Debug.fmt(l, f)?
        }
    }
}

/// How a group is delimited.
@derive(Clone, Copy, PartialEq, Eq, Debug, Hash)
public enum Delimiter {
    /// `( … )`
    Parenthesis
    /// `{ … }`
    Brace
    /// `[ … ]`
    Bracket
    /// No delimiters: a fragment a `macro` pasted (`$e:expr`), kept together
    /// so that it stays one expression whatever is around it.
    None
}

/// Tokens between matching delimiters.
@derive(Clone)
public struct Group {
    delimiter: Delimiter
    stream: TokenStream
    span: Span
    spanOpen: Span
    spanClose: Span
    startsLine: bool
    /// Whether the closing delimiter starts a line.
    closeStartsLine: bool
}

implement Group {
    /// A group spanning the call site. The closing delimiter starts a line
    /// when the stream's tokens do, so a block reads as one.
    public func new(delimiter: Delimiter, stream: TokenStream) -> Group {
        let close = stream.trees.iter().any(func(t) { t.startsLine() })
        Group {
            delimiter, stream,
            span: Span.callSite(), spanOpen: Span.callSite(), spanClose: Span.callSite(),
            startsLine: false, closeStartsLine: close,
        }
    }

    public func delimiter(&self) -> Delimiter { self.delimiter }

    /// The tokens inside, without the delimiters.
    public func stream(&self) -> TokenStream { self.stream.clone() }

    /// The tokens inside, borrowed.
    public func trees(&self) -> &[TokenTree] { self.stream.trees.asSlice() }

    public func span(&self) -> Span { self.span }

    public func spanOpen(&self) -> Span { self.spanOpen }

    public func spanClose(&self) -> Span { self.spanClose }

    /// Sets the span of the group and both its delimiters, not its tokens'.
    public func setSpan(&mut self, span: Span) {
        self.span = span
        self.spanOpen = span
        self.spanClose = span
    }

    public func startsLine(&self) -> bool { self.startsLine }

    public func setStartsLine(&mut self, starts: bool) { self.startsLine = starts }

    public func closeStartsLine(&self) -> bool { self.closeStartsLine }

    public func setCloseStartsLine(&mut self, starts: bool) { self.closeStartsLine = starts }

    /// For the bridge and the lexer: every span and line break given.
    public func withSpans(delimiter: Delimiter, stream: TokenStream, open: Span, close: Span, whole: Span, startsLine: bool, closeStartsLine: bool) -> Group {
        Group { delimiter, stream, span: whole, spanOpen: open, spanClose: close, startsLine, closeStartsLine }
    }
}

implement Display for Group {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Display.fmt(&TokenTree.Group(self.clone()), f)?
    }
}

implement Debug for Group {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.debugStruct("Group").field("delimiter", &self.delimiter).field("stream", &self.stream).field("span", &self.span).finish()?
    }
}

/// A name or keyword.
@derive(Clone)
public struct Ident {
    name: String
    raw: bool
    span: Span
    startsLine: bool
}

implement Ident {
    /// `name`, which must be an identifier or keyword. Panics otherwise.
    public func new(name: &string, span: Span) -> Ident {
        if !isIdent(name) {
            panicStr("`Ident.new` needs an identifier, not `", name, "`")
        }
        Ident { name: String.from(name), raw: false, span, startsLine: false }
    }

    /// `r#name`, a keyword used as a name, as in Rust.
    public func newRaw(name: &string, span: Span) -> Ident {
        if !isIdent(name) {
            panicStr("`Ident.newRaw` needs an identifier, not `", name, "`")
        }
        Ident { name: String.from(name), raw: true, span, startsLine: false }
    }

    public func span(&self) -> Span { self.span }

    public func setSpan(&mut self, span: Span) { self.span = span }

    /// The name, without `r#`.
    public func name(&self) -> &string { self.name.asStr() }

    public func isRaw(&self) -> bool { self.raw }

    public func startsLine(&self) -> bool { self.startsLine }

    public func setStartsLine(&mut self, starts: bool) { self.startsLine = starts }

    /// For the bridge: no check of the name.
    public func withSpan(name: String, raw: bool, span: Span, startsLine: bool) -> Ident {
        Ident { name, raw, span, startsLine }
    }
}

implement Display for Ident {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        if self.raw {
            f.writeStr("r#")?
        }
        f.writeStr(self.name.asStr())?
    }
}

implement Debug for Ident {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("Ident(")?
        Display.fmt(self, f)?
        f.writeStr(")")?
    }
}

// Compared by name, as `proc-macro2`'s are: `ident == "self"`.
implement PartialEq for Ident {
    func eq(&self, other: &Ident) -> bool { self.raw == other.raw && self.name == other.name }
}

implement Eq for Ident {}

implement PartialEq<Str> for Ident {
    func eq(&self, other: &Str) -> bool { !self.raw && self.name.asStr() == other }
}

implement<a> PartialEq<&a string> for Ident {
    func eq(&self, other: &&a string) -> bool { !self.raw && self.name.asStr() == *other }
}

implement PartialEq<String> for Ident {
    func eq(&self, other: &String) -> bool { !self.raw && self.name == *other }
}

implement PartialOrd for Ident {
    func partialCmp(&self, other: &Ident) -> Option<Ordering> { Option.Some(self.cmp(other)) }
}

implement Ord for Ident {
    func cmp(&self, other: &Ident) -> Ordering {
        match self.name.cmp(&other.name) {
            Ordering.Equal => self.raw.cmp(&other.raw)
            o => o
        }
    }
}

implement Hash for Ident {
    func hash<H: Hasher>(&self, state: &mut H) {
        self.raw.hash(state)
        self.name.hash(state)
    }
}

/// Whether a punctuation mark is joined to the next one, as `=` in `==`.
@derive(Clone, Copy, PartialEq, Eq, Debug, Hash)
public enum Spacing {
    Alone
    Joint
}

/// One punctuation character: `+`, `=`, `@` and so on. `->` is two, the
/// first `Joint`.
@derive(Clone)
public struct Punct {
    ch: char
    spacing: Spacing
    span: Span
    startsLine: bool
}

implement Punct {
    /// Panics if `ch` isn't one of Vertex's punctuation characters.
    public func new(ch: char, spacing: Spacing) -> Punct {
        if !isPunctChar(ch) {
            panicStr("`Punct.new` needs a punctuation character, not `", "", "`")
        }
        Punct { ch, spacing, span: Span.callSite(), startsLine: false }
    }

    public func asChar(&self) -> char { self.ch }

    public func spacing(&self) -> Spacing { self.spacing }

    public func span(&self) -> Span { self.span }

    public func setSpan(&mut self, span: Span) { self.span = span }

    public func startsLine(&self) -> bool { self.startsLine }

    public func setStartsLine(&mut self, starts: bool) { self.startsLine = starts }

    public func withSpan(ch: char, spacing: Spacing, span: Span, startsLine: bool) -> Punct {
        Punct { ch, spacing, span, startsLine }
    }
}

implement PartialEq<char> for Punct {
    func eq(&self, other: &char) -> bool { self.ch == *other }
}

implement Display for Punct {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeChar(self.ch)? }
}

implement Debug for Punct {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.debugStruct("Punct").field("char", &self.ch).field("spacing", &self.spacing).finish()?
    }
}

/// A literal as written: `1`, `2.5f32`, `"text"`, `'c'`, `b"bytes"`.
@derive(Clone)
public struct Literal {
    text: String
    span: Span
    startsLine: bool
}

implement Literal {
    public func uint8Suffixed(n: uint8) -> Literal { Literal.suffixed(n.toString(), "u8") }
    public func uint16Suffixed(n: uint16) -> Literal { Literal.suffixed(n.toString(), "u16") }
    public func uint32Suffixed(n: uint32) -> Literal { Literal.suffixed(n.toString(), "u32") }
    public func uint64Suffixed(n: uint64) -> Literal { Literal.suffixed(n.toString(), "u64") }
    public func uint128Suffixed(n: uint128) -> Literal { Literal.suffixed(n.toString(), "u128") }
    public func uintSuffixed(n: uint) -> Literal { Literal.suffixed(n.toString(), "usize") }
    public func int8Suffixed(n: int8) -> Literal { Literal.suffixed(n.toString(), "i8") }
    public func int16Suffixed(n: int16) -> Literal { Literal.suffixed(n.toString(), "i16") }
    public func int32Suffixed(n: int32) -> Literal { Literal.suffixed(n.toString(), "i32") }
    public func int64Suffixed(n: int64) -> Literal { Literal.suffixed(n.toString(), "i64") }
    public func int128Suffixed(n: int128) -> Literal { Literal.suffixed(n.toString(), "i128") }
    public func intSuffixed(n: int) -> Literal { Literal.suffixed(n.toString(), "isize") }

    public func uint8Unsuffixed(n: uint8) -> Literal { Literal.plain(n.toString()) }
    public func uint16Unsuffixed(n: uint16) -> Literal { Literal.plain(n.toString()) }
    public func uint32Unsuffixed(n: uint32) -> Literal { Literal.plain(n.toString()) }
    public func uint64Unsuffixed(n: uint64) -> Literal { Literal.plain(n.toString()) }
    public func uint128Unsuffixed(n: uint128) -> Literal { Literal.plain(n.toString()) }
    public func uintUnsuffixed(n: uint) -> Literal { Literal.plain(n.toString()) }
    public func int8Unsuffixed(n: int8) -> Literal { Literal.plain(n.toString()) }
    public func int16Unsuffixed(n: int16) -> Literal { Literal.plain(n.toString()) }
    public func int32Unsuffixed(n: int32) -> Literal { Literal.plain(n.toString()) }
    public func int64Unsuffixed(n: int64) -> Literal { Literal.plain(n.toString()) }
    public func int128Unsuffixed(n: int128) -> Literal { Literal.plain(n.toString()) }
    public func intUnsuffixed(n: int) -> Literal { Literal.plain(n.toString()) }

    /// Panics if `n` isn't finite, as Rust's does.
    public func float32Suffixed(n: float32) -> Literal {
        if !n.isFinite() {
            panicStr("`Literal.float32Suffixed` needs a finite number", "", "")
        }
        Literal.suffixed(n.toString(), "f32")
    }

    public func float64Suffixed(n: float64) -> Literal {
        if !n.isFinite() {
            panicStr("`Literal.float64Suffixed` needs a finite number", "", "")
        }
        Literal.suffixed(n.toString(), "f64")
    }

    /// Always has a `.` or an exponent, so it stays a float.
    public func float32Unsuffixed(n: float32) -> Literal {
        if !n.isFinite() {
            panicStr("`Literal.float32Unsuffixed` needs a finite number", "", "")
        }
        Literal.plain(floatText(n.toString()))
    }

    public func float64Unsuffixed(n: float64) -> Literal {
        if !n.isFinite() {
            panicStr("`Literal.float64Unsuffixed` needs a finite number", "", "")
        }
        Literal.plain(floatText(n.toString()))
    }

    /// `"text"`, escaped.
    public func string(s: &string) -> Literal {
        var out = String.from("\"")
        for c in s.chars() {
            escapeChar(c, false, &mut out)
        }
        out.push('"')
        Literal.plain(out)
    }

    /// `'c'`, escaped.
    public func character(c: char) -> Literal {
        var out = String.from("'")
        escapeChar(c, true, &mut out)
        out.push('\'')
        Literal.plain(out)
    }

    /// `b'c'`.
    public func byteCharacter(b: uint8) -> Literal {
        var out = String.from("b'")
        escapeByte(b, true, &mut out)
        out.push('\'')
        Literal.plain(out)
    }

    /// `b"bytes"`.
    public func byteString(bytes: &[uint8]) -> Literal {
        var out = String.from("b\"")
        for b in bytes {
            escapeByte(*b, false, &mut out)
        }
        out.push('"')
        Literal.plain(out)
    }

    /// `c"text"`, without the closing NUL.
    public func cString(s: &string) -> Literal {
        var out = String.from("c\"")
        for b in s.asBytes() {
            escapeByte(*b, false, &mut out)
        }
        out.push('"')
        Literal.plain(out)
    }

    public func span(&self) -> Span { self.span }

    public func setSpan(&mut self, span: Span) { self.span = span }

    public func startsLine(&self) -> bool { self.startsLine }

    public func setStartsLine(&mut self, starts: bool) { self.startsLine = starts }

    /// The literal as written.
    public func text(&self) -> &string { self.text.asStr() }

    /// For the bridge and the lexer: the text isn't checked.
    public func withSpan(text: String, span: Span, startsLine: bool) -> Literal {
        Literal { text, span, startsLine }
    }

    func plain(text: String) -> Literal { Literal { text, span: Span.callSite(), startsLine: false } }

    func suffixed(text: String, suffix: &string) -> Literal {
        var t = text
        t.pushStr(suffix)
        Literal.plain(t)
    }
}

implement FromStr for Literal {
    type Err = LexError

    /// One literal, optionally negative: `-1`, `"x"`.
    func fromStr(src: &string) -> (Literal, error<LexError>) {
        let stream = lex(src)?
        let trees = stream.trees
        if trees.len() == 1 {
            match &trees[0] {
                TokenTree.Literal(l) => {
                    var l = l.clone()
                    l.startsLine = false
                    return l
                }
                _ => {}
            }
        }
        if trees.len() == 2 {
            match (&trees[0], &trees[1]) {
                (TokenTree.Punct(p), TokenTree.Literal(l)) if p.ch == '-' => {
                    var text = String.from("-")
                    text.pushStr(l.text.asStr())
                    return Literal.plain(text)
                }
                _ => {}
            }
        }
        return (nil, LexError { message: String.from("expected one literal") })
    }
}

implement Display for Literal {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr(self.text.asStr())? }
}

implement Debug for Literal {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("Literal(")?
        f.writeStr(self.text.asStr())?
        f.writeStr(")")?
    }
}

/// `1.0`, not `1`, so an unsuffixed float stays one.
func floatText(s: String) -> String {
    for b in s.asBytes() {
        if *b == 46 || *b == 101 || *b == 69 {
            return s
        }
    }
    var t = s
    t.pushStr(".0")
    t
}

func escapeChar(c: char, inChar: bool, out: &mut String) {
    match c {
        '\n' => out.pushStr("\\n")
        '\r' => out.pushStr("\\r")
        '\t' => out.pushStr("\\t")
        '\\' => out.pushStr("\\\\")
        '\0' => out.pushStr("\\0")
        '\'' if inChar => out.pushStr("\\'")
        '"' if !inChar => out.pushStr("\\\"")
        c if (c as uint32) < 32 || c as uint32 == 127 => {
            out.pushStr("\\u{")
            pushHex(c as uint32, out)
            out.push('}')
        }
        c => out.push(c)
    }
}

func escapeByte(b: uint8, inChar: bool, out: &mut String) {
    match b {
        10 => out.pushStr("\\n")
        13 => out.pushStr("\\r")
        9 => out.pushStr("\\t")
        92 => out.pushStr("\\\\")
        0 => out.pushStr("\\0")
        39 if inChar => out.pushStr("\\'")
        34 if !inChar => out.pushStr("\\\"")
        b if b >= 32 && b < 127 => out.push(b as char)
        b => {
            out.pushStr("\\x")
            let digits = "0123456789abcdef".asBytes()
            out.push(digits[(b >> 4) as uint] as char)
            out.push(digits[(b & 15) as uint] as char)
        }
    }
}

func pushHex(n: uint32, out: &mut String) {
    let digits = "0123456789abcdef".asBytes()
    var shift: uint32 = 28
    var started = false
    loop {
        let d = (n >> shift) & 15
        if d != 0 || started || shift == 0 {
            out.push(digits[d as uint] as char)
            started = true
        }
        if shift == 0 {
            break
        }
        shift -= 4
    }
}

/// Panics with three pieces of text, without `format` (this is std).
func panicStr(a: &string, b: &string, c: &string) -> never {
    var s = String.from(a)
    s.pushStr(b)
    s.pushStr(c)
    panic("{}", s)
}

// ---------------------------------------------------------------------------
// Errors and diagnostics
// ---------------------------------------------------------------------------

/// Why text didn't lex: an unterminated string, unbalanced delimiters, a
/// character Vertex doesn't use.
@derive(Clone, Debug)
public struct LexError {
    message: String
}

implement LexError {
    public func message(&self) -> &string { self.message.asStr() }
}

implement Display for LexError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr(self.message.asStr())? }
}

implement CoreError for LexError {}

/// How serious a diagnostic is.
@derive(Clone, Copy, PartialEq, Eq, Debug)
public enum Level {
    Error
    Warning
    Note
    Help
}

/// An error, warning, note or help the compiler shows at a span. A macro
/// that emits an error still returns tokens; the compilation fails after.
@derive(Clone, Debug)
public struct Diagnostic {
    level: Level
    message: String
    spans: Vec<Span>
    children: Vec<Diagnostic>
}

implement Diagnostic {
    public func new(level: Level, message: &string) -> Diagnostic {
        Diagnostic { level, message: String.from(message), spans: Vec.new(), children: Vec.new() }
    }

    public func spanned(span: Span, level: Level, message: &string) -> Diagnostic {
        var d = Diagnostic.new(level, message)
        d.spans.push(span)
        d
    }

    public func error(span: Span, message: &string) -> Diagnostic { Diagnostic.spanned(span, Level.Error, message) }

    public func warning(span: Span, message: &string) -> Diagnostic { Diagnostic.spanned(span, Level.Warning, message) }

    /// Adds a note, at `span` if it isn't the diagnostic's own.
    public func spanNote(self, span: Span, message: &string) -> Diagnostic { self.child(Level.Note, Option.Some(span), message) }

    public func note(self, message: &string) -> Diagnostic { self.child(Level.Note, Option.None, message) }

    public func help(self, message: &string) -> Diagnostic { self.child(Level.Help, Option.None, message) }

    public func level(&self) -> Level { self.level }

    public func message(&self) -> &string { self.message.asStr() }

    public func spans(&self) -> &[Span] { self.spans.asSlice() }

    func child(self, level: Level, span: Option<Span>, message: &string) -> Diagnostic {
        var d = self
        var c = Diagnostic.new(level, message)
        match span {
            Option.Some(s) => c.spans.push(s)
            Option.None => {}
        }
        d.children.push(c)
        d
    }

    /// Hands it to the compiler. Outside a macro it's written to stderr.
    public func emit(self) {
        var line = String.from("\u{1}VSC-DIAG ")
        pushDiagnostic(&self, &mut line)
        line.push('\n')
        var out = stdout()
        let _ = out.writeAllBlocking(line.asBytes())
    }
}

func pushDiagnostic(d: &Diagnostic, line: &mut String) {
    line.pushStr(match d.level {
        Level.Error => "error"
        Level.Warning => "warning"
        Level.Note => "note"
        Level.Help => "help"
    })
    line.push(' ')
    match d.spans.first() {
        Option.Some(s) => line.pushStr(s.id.toString().asStr())
        Option.None => line.push('-')
    }
    line.push(' ')
    for c in d.message.chars() {
        match c {
            '\n' => line.pushStr("\\n")
            '\r' => line.pushStr("\\r")
            '\\' => line.pushStr("\\\\")
            '\u{1}' => line.pushStr("\\1")
            c => line.push(c)
        }
    }
    for child in &d.children {
        line.pushStr("\u{1}")
        pushDiagnostic(child, line)
    }
}

// ---------------------------------------------------------------------------
// Characters
// ---------------------------------------------------------------------------

/// Whether `s` is an identifier or keyword: a letter or `_`, then letters,
/// digits and `_`.
public func isIdent(s: &string) -> bool {
    var first = true
    for c in s.chars() {
        if first {
            if !isIdentStart(c) {
                return false
            }
            first = false
        } else if !isIdentContinue(c) {
            return false
        }
    }
    !first
}

func isIdentStart(c: char) -> bool { c == '_' || c.isAlphabetic() }

func isIdentContinue(c: char) -> bool { c == '_' || c.isAlphanumeric() }

func isPunctChar(c: char) -> bool {
    match c {
        '=' | '<' | '>' | '!' | '~' | '+' | '-' | '*' | '/' | '%' | '^' | '&' | '|' | '@' | '.' | ',' | ';' | ':' | '#' | '$' | '?' | '\'' => true
        _ => false
    }
}
