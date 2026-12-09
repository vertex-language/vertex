/// Utilities for the `string` primitive type (`core/str`), Rust's `str`.
package str

import { Option } from "core/option"
import { Result } from "core/result"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { Iterator, FusedIterator } from "core/iter"
import { Error } from "core/error"
import { Index, Range, RangeFrom, RangeTo, RangeFull, RangeInclusive, RangeToInclusive } from "core/ops"
import { fromRawParts } from "core/slice"
import { transmute } from "core/intrinsics"

/// Parsing a value from a string, as `"42".parse<int32>()` does (Rust's
/// `FromStr`).
public trait FromStr {
    /// The error when the string doesn't hold a valid value.
    type Err
    /// Parses `s` into a value of this type.
    func fromStr(s: &string) -> Result<Self, Self.Err>
}

/// The error from parsing a `bool` that isn't `"true"` or `"false"`.
public struct ParseBoolError

implement Clone for ParseBoolError {
    func clone(&self) -> ParseBoolError { ParseBoolError }
}
implement PartialEq for ParseBoolError {
    func eq(&self, other: &ParseBoolError) -> bool { true }
}
implement Eq for ParseBoolError {}
implement Debug for ParseBoolError {
    func fmt(&self, f: &mut Formatter) -> FmtResult { f.writeStr("ParseBoolError") }
}
implement Display for ParseBoolError {
    func fmt(&self, f: &mut Formatter) -> FmtResult { f.writeStr("provided string was not `true` or `false`") }
}

implement FromStr for bool {
    type Err = ParseBoolError
    func fromStr(s: &string) -> Result<bool, ParseBoolError> {
        if s.asBytes() == "true".asBytes() {
            Result.Ok(true)
        } else if s.asBytes() == "false".asBytes() {
            Result.Ok(false)
        } else {
            Result.Err(ParseBoolError)
        }
    }
}

/// Compiler marker for the unsized string slice type (Rust's `str`).
/// Users write `&string`; this name exists so traits like `Deref` and
/// `PartialEq` can refer to the unsized target type.
@lang("str")
public struct Str

implement PartialEq for Str {
    func eq(&self, other: &Str) -> bool {
        let a = self.asBytes()
        let b = other.asBytes()
        a.eq(b)
    }
}

implement Eq for Str {}

implement PartialOrd for Str {
    func partialCmp(&self, other: &Str) -> Option<Ordering> {
        Option.Some(Ord.cmp(self, other))
    }
}

implement Ord for Str {
    func cmp(&self, other: &Str) -> Ordering {
        let a = self.asBytes()
        let b = other.asBytes()
        let n = if a.len() < b.len() { a.len() } else { b.len() }
        var i: uint = 0
        while i < n {
            if a[i] < b[i] {
                return Ordering.Less
            }
            if a[i] > b[i] {
                return Ordering.Greater
            }
            i += 1
        }
        a.len().cmp(&b.len())
    }
}

implement Hash for Str {
    func hash<H: Hasher>(&self, state: &mut H) {
        state.write(self.asBytes())
        state.writeU8(0xFF)
    }
}

implement<a> Hash for &a string {
    func hash<H: Hasher>(&self, state: &mut H) {
        state.write((*self).asBytes())
        state.writeU8(0xFF)
    }
}

implement<a> Eq for &a string {}

implement<a> PartialOrd for &a string {
    func partialCmp(&self, other: &&a string) -> Option<Ordering> {
        Option.Some(Ord.cmp(self, other))
    }
}

implement<a> Ord for &a string {
    func cmp(&self, other: &&a string) -> Ordering {
        let a = (*self).asBytes()
        let b = (*other).asBytes()
        let n = if a.len() < b.len() { a.len() } else { b.len() }
        var i: uint = 0
        while i < n {
            if a[i] < b[i] {
                return Ordering.Less
            }
            if a[i] > b[i] {
                return Ordering.Greater
            }
            i += 1
        }
        a.len().cmp(&b.len())
    }
}

/// Converts a slice of bytes to a string slice without checking that it is
/// valid UTF-8.
@intrinsic("str_from_bytes")
public unsafe func fromUtf8Unchecked(v: &[uint8]) -> &string {
    unsafe { transmute<&[uint8], &string>(v) }
}

// Methods on string slices (Rust's `impl str`). Vertex writes Rust's `&str`
// as `&string` and has no name for the bare `str`, so these methods are on
// `&string` and take `self` by value. Only the standard library crates can
// define methods for a built-in type.
implement<a> &a string {
    /// Parses the string into a value of type `F`: `"42".parse<int32>()`,
    /// or `let n: uint16 = s.parse()?`.
    public func parse<F: FromStr>(self) -> Result<F, F.Err> {
        F.fromStr(self)
    }

    /// Returns `true` if byte `index` starts a char or is the end of the
    /// string.
    public func isCharBoundary(self, index: uint) -> bool {
        isBoundary(self.asBytes(), index)
    }

    /// The length in bytes.
    public func len(self) -> uint {
        self.asBytes().len()
    }

    /// Returns `true` if the string has a length of zero bytes.
    public func isEmpty(self) -> bool {
        self.asBytes().len() == 0
    }

    /// The string's bytes.
    @intrinsic("str_as_bytes")
    public func asBytes(self) -> &a [uint8] {
        unsafe { transmute<&string, &[uint8]>(self) }
    }

    /// A raw pointer to the string's first byte.
    public func asPtr(self) -> *const uint8 {
        self.asBytes().asPtr()
    }

    /// The largest char boundary at or before `index` (the length if
    /// `index` is past the end).
    public func floorCharBoundary(self, index: uint) -> uint {
        let b = self.asBytes()
        if index >= b.len() {
            return b.len()
        }
        var i = index
        while !isBoundary(b, i) {
            i -= 1
        }
        i
    }

    /// The smallest char boundary at or after `index` (the length if
    /// `index` is past the end).
    public func ceilCharBoundary(self, index: uint) -> uint {
        let b = self.asBytes()
        if index > b.len() {
            return b.len()
        }
        var i = index
        while !isBoundary(b, i) {
            i += 1
        }
        i
    }

    /// The parts before and after byte `mid`. Panics if `mid` isn't a char
    /// boundary.
    @trackCaller
    public func splitAt(self, mid: uint) -> (&a string, &a string) {
        match self.splitAtChecked(mid) {
            Option.Some(parts) => parts
            Option.None => strIndexFail(self, 0, mid)
        }
    }

    /// The parts before and after byte `mid`, or `None` if `mid` isn't a
    /// char boundary.
    public func splitAtChecked(self, mid: uint) -> Option<(&a string, &a string)> {
        if !self.isCharBoundary(mid) {
            return Option.None
        }
        Option.Some((sub(self, 0, mid), sub(self, mid, self.len())))
    }

    /// The chars of the string.
    public func chars(self) -> Chars<a> {
        Chars.new(self)
    }

    /// The chars of the string with their byte offsets.
    public func charIndices(self) -> CharIndices<a> {
        CharIndices { chars: Chars.new(self) }
    }

    /// The bytes of the string.
    public func bytes(self) -> Bytes<a> {
        let bytes = self.asBytes()
        Bytes { bytes, front: 0, back: bytes.len() }
    }

    /// The string as UTF-16 code units.
    public func encodeUtf16(self) -> EncodeUtf16<a> {
        EncodeUtf16 { chars: Chars.new(self), extra: 0 }
    }

    /// Whether `pat` matches somewhere in the string.
    public func contains<P: Pattern>(self, var pat: P) -> bool {
        pat.nextMatch(self, 0).isSome()
    }

    /// Whether `pat` matches at the start of the string.
    public func startsWith<P: Pattern>(self, var pat: P) -> bool {
        pat.prefixLen(self).isSome()
    }

    /// Whether `pat` matches at the end of the string.
    public func endsWith<P: Pattern>(self, var pat: P) -> bool {
        pat.suffixStart(self).isSome()
    }

    /// The byte offset of the first match of `pat`.
    public func find<P: Pattern>(self, var pat: P) -> Option<uint> {
        let (s, _) = pat.nextMatch(self, 0)?
        Option.Some(s)
    }

    /// The byte offset of the last match of `pat`.
    public func rfind<P: Pattern>(self, var pat: P) -> Option<uint> {
        let (s, _) = pat.nextMatchBack(self, self.len())?
        Option.Some(s)
    }

    /// The parts of the string between matches of `pat`.
    public func split<P: Pattern>(self, pat: P) -> Split<a, P> {
        Split { inner: SplitInternal.new(self, pat, true) }
    }

    /// The parts of the string between matches of `pat`, from the back.
    public func rsplit<P: Pattern>(self, pat: P) -> RSplit<a, P> {
        RSplit { inner: SplitInternal.new(self, pat, true) }
    }

    /// The parts of the string, each ending with its match of `pat`.
    public func splitInclusive<P: Pattern>(self, pat: P) -> SplitInclusive<a, P> {
        SplitInclusive { inner: SplitInternal.new(self, pat, false) }
    }

    /// `split`, without the empty part after a final match.
    public func splitTerminator<P: Pattern>(self, pat: P) -> SplitTerminator<a, P> {
        SplitTerminator { inner: SplitInternal.new(self, pat, false) }
    }

    /// `rsplit`, without the empty part after a final match.
    public func rsplitTerminator<P: Pattern>(self, pat: P) -> RSplitTerminator<a, P> {
        RSplitTerminator { inner: SplitInternal.new(self, pat, false) }
    }

    /// At most `n` parts split at `pat`, the last holding the rest.
    public func splitn<P: Pattern>(self, n: uint, pat: P) -> SplitN<a, P> {
        SplitN { inner: SplitInternal.new(self, pat, true), count: n }
    }

    /// At most `n` parts split at `pat` from the back, the last holding the
    /// rest.
    public func rsplitn<P: Pattern>(self, n: uint, pat: P) -> RSplitN<a, P> {
        RSplitN { inner: SplitInternal.new(self, pat, true), count: n }
    }

    /// The parts before and after the first match of `pat`.
    public func splitOnce<P: Pattern>(self, var pat: P) -> Option<(&a string, &a string)> {
        let (s, e) = pat.nextMatch(self, 0)?
        Option.Some((sub(self, 0, s), sub(self, e, self.len())))
    }

    /// The parts before and after the last match of `pat`.
    public func rsplitOnce<P: Pattern>(self, var pat: P) -> Option<(&a string, &a string)> {
        let (s, e) = pat.nextMatchBack(self, self.len())?
        Option.Some((sub(self, 0, s), sub(self, e, self.len())))
    }

    /// The matches of `pat`.
    public func matches<P: Pattern>(self, pat: P) -> Matches<a, P> {
        Matches { matcher: Matcher.new(self, pat) }
    }

    /// The matches of `pat`, from the back.
    public func rmatches<P: Pattern>(self, pat: P) -> RMatches<a, P> {
        RMatches { matcher: Matcher.new(self, pat) }
    }

    /// The matches of `pat` with their byte offsets.
    public func matchIndices<P: Pattern>(self, pat: P) -> MatchIndices<a, P> {
        MatchIndices { matcher: Matcher.new(self, pat) }
    }

    /// The matches of `pat` with their byte offsets, from the back.
    public func rmatchIndices<P: Pattern>(self, pat: P) -> RMatchIndices<a, P> {
        RMatchIndices { matcher: Matcher.new(self, pat) }
    }

    /// The lines of the string, without their `\n` or `\r\n`. A final
    /// line ending doesn't start another line.
    public func lines(self) -> Lines<a> {
        Lines { inner: self.splitInclusive('\n') }
    }

    /// The words of the string: the parts between Unicode whitespace.
    public func splitWhitespace(self) -> SplitWhitespace<a> {
        SplitWhitespace { inner: self.split(WhitespacePattern) }
    }

    /// The words of the string: the parts between ASCII whitespace.
    public func splitAsciiWhitespace(self) -> SplitAsciiWhitespace<a> {
        SplitAsciiWhitespace { inner: self.split(AsciiWhitespacePattern) }
    }

    /// The string without leading and trailing Unicode whitespace.
    public func trim(self) -> &a string {
        self.trimMatches(WhitespacePattern)
    }

    /// The string without leading Unicode whitespace.
    public func trimStart(self) -> &a string {
        self.trimStartMatches(WhitespacePattern)
    }

    /// The string without trailing Unicode whitespace.
    public func trimEnd(self) -> &a string {
        self.trimEndMatches(WhitespacePattern)
    }

    /// The string without leading and trailing ASCII whitespace.
    public func trimAscii(self) -> &a string {
        self.trimMatches(AsciiWhitespacePattern)
    }

    /// The string without leading ASCII whitespace.
    public func trimAsciiStart(self) -> &a string {
        self.trimStartMatches(AsciiWhitespacePattern)
    }

    /// The string without trailing ASCII whitespace.
    public func trimAsciiEnd(self) -> &a string {
        self.trimEndMatches(AsciiWhitespacePattern)
    }

    /// The string with every match of `pat` at its start and end removed.
    public func trimMatches<P: DoubleEndedPattern>(self, var pat: P) -> &a string {
        var s = self
        while let Option.Some(n) = pat.prefixLen(s) {
            if n == 0 {
                break
            }
            s = sub(s, n, s.len())
        }
        while let Option.Some(start) = pat.suffixStart(s) {
            if start == s.len() {
                break
            }
            s = sub(s, 0, start)
        }
        s
    }

    /// The string with every match of `pat` at its start removed.
    public func trimStartMatches<P: Pattern>(self, var pat: P) -> &a string {
        var s = self
        while let Option.Some(n) = pat.prefixLen(s) {
            if n == 0 {
                break
            }
            s = sub(s, n, s.len())
        }
        s
    }

    /// The string with every match of `pat` at its end removed.
    public func trimEndMatches<P: Pattern>(self, var pat: P) -> &a string {
        var s = self
        while let Option.Some(start) = pat.suffixStart(s) {
            if start == s.len() {
                break
            }
            s = sub(s, 0, start)
        }
        s
    }

    /// The string without one match of `pat` at its start, or `None` if it
    /// doesn't start with one.
    public func stripPrefix<P: Pattern>(self, var pat: P) -> Option<&a string> {
        let n = pat.prefixLen(self)?
        Option.Some(sub(self, n, self.len()))
    }

    /// The string without one match of `pat` at its end, or `None` if it
    /// doesn't end with one.
    public func stripSuffix<P: Pattern>(self, var pat: P) -> Option<&a string> {
        let start = pat.suffixStart(self)?
        Option.Some(sub(self, 0, start))
    }

    /// Whether every byte is ASCII.
    public func isAscii(self) -> bool {
        self.asBytes().isAscii()
    }

    /// Whether the strings are equal, ignoring ASCII case.
    public func eqIgnoreAsciiCase(self, other: &string) -> bool {
        self.asBytes().eqIgnoreAsciiCase(other.asBytes())
    }

    /// The chars escaped as `char.escapeDebug` does.
    public func escapeDebug(self) -> EscapeDebug<a> {
        EscapeDebug { inner: StrEscape.new(self, EscapeKind.Debug) }
    }

    /// The chars escaped as `char.escapeDefault` does.
    public func escapeDefault(self) -> EscapeDefault<a> {
        EscapeDefault { inner: StrEscape.new(self, EscapeKind.Default) }
    }

    /// The chars as `\u{…}` escapes.
    public func escapeUnicode(self) -> EscapeUnicode<a> {
        EscapeUnicode { inner: StrEscape.new(self, EscapeKind.Unicode) }
    }
}

/// Why a byte slice isn't valid UTF-8.
public struct Utf8Error {
    validUpTo: uint
    /// The length of the invalid sequence, or 0 when the input ended
    /// inside a char.
    errorLen: uint8
}

implement Copy for Utf8Error {}
implement Clone for Utf8Error {
    func clone(&self) -> Utf8Error { *self }
}
implement PartialEq for Utf8Error {
    func eq(&self, other: &Utf8Error) -> bool {
        self.validUpTo == other.validUpTo && self.errorLen == other.errorLen
    }
}
implement Eq for Utf8Error {}

implement Debug for Utf8Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("Utf8Error { validUpTo: ")?
        Debug.fmt(&self.validUpTo, f)?
        f.writeStr(", errorLen: ")?
        Debug.fmt(&self.errorLen(), f)?
        f.writeStr(" }")
    }
}

implement Display for Utf8Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        if self.errorLen != 0 {
            f.writeStr("invalid utf-8 sequence of ")?
            Display.fmt(&self.errorLen, f)?
            f.writeStr(" bytes from index ")?
        } else {
            f.writeStr("incomplete utf-8 byte sequence from index ")?
        }
        Display.fmt(&self.validUpTo, f)
    }
}

implement Error for Utf8Error {}

implement Utf8Error {
    /// The length of the valid UTF-8 before the error.
    public func validUpTo(&self) -> uint { self.validUpTo }

    /// The length of the invalid byte sequence, or `None` when the input
    /// ends in the middle of a char (more bytes might complete it).
    public func errorLen(&self) -> Option<uint8> {
        if self.errorLen == 0 { Option.None } else { Option.Some(self.errorLen) }
    }
}

/// The length of the UTF-8 char whose first byte is `b`, or 0 if `b` can't
/// start one.
func utf8Width(b: uint8) -> uint {
    if b < 0x80 {
        1
    } else if b >= 0xC2 && b <= 0xDF {
        2
    } else if b >= 0xE0 && b <= 0xEF {
        3
    } else if b >= 0xF0 && b <= 0xF4 {
        4
    } else {
        0
    }
}

/// Scans `v` up to its first invalid sequence: the length of the valid
/// UTF-8 before it, and the sequence's length, or 0 if `v` ends inside a
/// char. `(v.len(), 0)` when `v` is all valid.
func scanUtf8(v: &[uint8]) -> (uint, uint) {
    let n = v.len()
    var i: uint = 0
    while i < n {
        let b0 = v[i]
        if b0 < 0x80 {
            i += 1
            continue
        }
        let w = utf8Width(b0)
        if w == 0 {
            return (i, 1)
        }
        // The second byte's range depends on the first (no overlong forms,
        // surrogates or code points past U+10FFFF).
        let (lo, hi): (uint8, uint8) = match b0 {
            0xE0 => (0xA0, 0xBF)
            0xED => (0x80, 0x9F)
            0xF0 => (0x90, 0xBF)
            0xF4 => (0x80, 0x8F)
            _ => (0x80, 0xBF)
        }
        var k: uint = 1
        while k < w {
            if i + k >= n {
                return (i, 0)
            }
            let b = v[i + k]
            let ok = if k == 1 { b >= lo && b <= hi } else { (b & 0xC0) == 0x80 }
            if !ok {
                return (i, k)
            }
            k += 1
        }
        i += w
    }
    (n, 0)
}

/// `v` as a string slice, if it is valid UTF-8.
public func fromUtf8<a>(v: &a [uint8]) -> Result<&a string, Utf8Error> {
    let (valid, bad) = scanUtf8(v)
    if valid == v.len() {
        return Result.Ok(unsafe { fromUtf8Unchecked(v) })
    }
    Result.Err(Utf8Error { validUpTo: valid, errorLen: bad as uint8 })
}

// Lossy decoding (Rust's `str/lossy.rs`).
implement [uint8] {
    /// The slice as runs of valid UTF-8, each followed by the invalid bytes
    /// after it: how to decode bytes, replacing what isn't UTF-8.
    public func utf8Chunks(&self) -> Utf8Chunks {
        Utf8Chunks { source: self }
    }
}

/// A run of valid UTF-8 and the invalid bytes after it.
public struct Utf8Chunk<a> {
    valid: &a string
    invalid: &a [uint8]
}

implement<a> Utf8Chunk<a> {
    /// The valid UTF-8.
    public func valid(&self) -> &a string { self.valid }

    /// The invalid bytes after it: an incomplete or invalid char, at most
    /// 3 bytes long, or none at the end of the input.
    public func invalid(&self) -> &a [uint8] { self.invalid }
}

/// The chunks of `bytes.utf8Chunks()`.
public struct Utf8Chunks<a> {
    source: &a [uint8]
}

implement<a> Iterator for Utf8Chunks<a> {
    type Item = Utf8Chunk<a>

    func next(&mut self) -> Option<Utf8Chunk<a>> {
        if self.source.len() == 0 {
            return Option.None
        }
        let (valid, bad) = scanUtf8(self.source)
        // An incomplete char at the end is all invalid.
        let badLen = if bad == 0 { self.source.len() - valid } else { bad }
        let p = self.source.asPtr()
        let chunk = Utf8Chunk {
            valid: unsafe { fromUtf8Unchecked(fromRawParts(p, valid)) },
            invalid: unsafe { fromRawParts(p.add(valid), badLen) }
        }
        let used = valid + badLen
        self.source = unsafe { fromRawParts(p.add(used), self.source.len() - used) }
        Option.Some(chunk)
    }
}

implement<a> FusedIterator for Utf8Chunks<a> {}

// Slicing a string with a range: `&s[a..b]` and the other range forms (Rust's
// `SliceIndex<str>` impls). Both ends must be on char boundaries; the panics
// read as Rust's do.

/// `true` if `index` is the start of a char, or the end of the string.
func isBoundary(bytes: &[uint8], index: uint) -> bool {
    if index == 0 || index == bytes.len() {
        return true
    }
    index < bytes.len() && (bytes[index] as int8) >= -0x40
}

/// The string shortened to at most 256 bytes, on a char boundary, and the
/// marker that says so (Rust's `s_trunc` and `ellipsis`).
func truncated<a>(s: &a string) -> (&a string, &static string) {
    let bytes = s.asBytes()
    if bytes.len() <= 256 {
        return (s, "")
    }
    var n: uint = 256
    while !isBoundary(bytes, n) {
        n -= 1
    }
    (unsafe { fromUtf8Unchecked(fromRawParts(bytes.asPtr(), n)) }, "[...]")
}

@trackCaller
func strIndexFail(s: &string, begin: uint, end: uint) -> never {
    let bytes = s.asBytes()
    let (shown, ellipsis) = truncated(s)
    if begin > bytes.len() || end > bytes.len() {
        let oob = if begin > bytes.len() { begin } else { end }
        panic("byte index {oob} is out of bounds of `{shown}`{ellipsis}")
    }
    if begin > end {
        panic("begin <= end ({begin} <= {end}) when slicing `{shown}`{ellipsis}")
    }
    let index = if !isBoundary(bytes, begin) { begin } else { end }
    var start = index
    while !isBoundary(bytes, start) {
        start -= 1
    }
    var stop = start + 1
    while !isBoundary(bytes, stop) {
        stop += 1
    }
    let ch = unsafe { fromUtf8Unchecked(fromRawParts(bytes.asPtr().add(start), stop - start)) }
    panic("byte index {index} is not a char boundary; it is inside '{ch}' (bytes {start}..{stop}) of `{shown}`{ellipsis}")
}

@trackCaller
func substr<a>(s: &a string, begin: uint, end: uint) -> &a string {
    let bytes = s.asBytes()
    if begin > end || end > bytes.len() || !isBoundary(bytes, begin) || !isBoundary(bytes, end) {
        strIndexFail(s, begin, end)
    }
    unsafe { fromUtf8Unchecked(fromRawParts(bytes.asPtr().add(begin), end - begin)) }
}

implement Index<Range<uint>> for Str {
    type Output = Str
    @trackCaller
    func index(&self, r: Range<uint>) -> &Str { substr(self, r.start, r.end) }
}

implement Index<RangeFrom<uint>> for Str {
    type Output = Str
    @trackCaller
    func index(&self, r: RangeFrom<uint>) -> &Str { substr(self, r.start, self.len()) }
}

implement Index<RangeTo<uint>> for Str {
    type Output = Str
    @trackCaller
    func index(&self, r: RangeTo<uint>) -> &Str { substr(self, 0, r.end) }
}

implement Index<RangeFull> for Str {
    type Output = Str
    func index(&self, r: RangeFull) -> &Str { self }
}

implement Index<RangeInclusive<uint>> for Str {
    type Output = Str
    @trackCaller
    func index(&self, r: RangeInclusive<uint>) -> &Str {
        if *r.end() == uint.MAX {
            panic("attempted to index str up to maximum usize")
        }
        substr(self, *r.start(), *r.end() + 1)
    }
}

implement Index<RangeToInclusive<uint>> for Str {
    type Output = Str
    @trackCaller
    func index(&self, r: RangeToInclusive<uint>) -> &Str {
        if r.end == uint.MAX {
            panic("attempted to index str up to maximum usize")
        }
        substr(self, 0, r.end + 1)
    }
}
