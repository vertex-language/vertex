//! Utilities for the `string` primitive type (`core/str`), Rust's `str`.

package str

import { Option } from "core/option"
import { Result } from "core/result"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { Iterator } from "core/iter"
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
        a.eq(&b)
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

func isAsciiWs(b: uint8) -> bool {
    b == 32 || b == 9 || b == 10 || b == 13 || b == 12
}

/// Iterator over the lines of a string slice.
public struct Lines<a> {
    rest: &a string
    done: bool
}

implement<a> Iterator for Lines<a> {
    type Item = &a string

    func next(&mut self) -> Option<&a string> {
        if self.done || self.rest.isEmpty() {
            self.done = true
            return Option.None
        }
        let bytes = self.rest.asBytes()
        var i: uint = 0
        while i < bytes.len() && bytes[i] != 10 {
            i += 1
        }
        var end = i
        if end > 0 && bytes[end - 1] == 13 {
            end -= 1
        }
        let line = self.rest.slice(0, end)
        if i < bytes.len() {
            self.rest = self.rest.slice(i + 1, bytes.len())
        } else {
            self.rest = ""
            self.done = true
        }
        Option.Some(line)
    }
}

/// Iterator over whitespace-separated substrings of a string slice.
public struct SplitWhitespace<a> {
    rest: &a string
}

implement<a> Iterator for SplitWhitespace<a> {
    type Item = &a string

    func next(&mut self) -> Option<&a string> {
        let bytes = self.rest.asBytes()
        var start: uint = 0
        while start < bytes.len() && isAsciiWs(bytes[start]) {
            start += 1
        }
        if start >= bytes.len() {
            self.rest = ""
            return Option.None
        }
        var end = start
        while end < bytes.len() && !isAsciiWs(bytes[end]) {
            end += 1
        }
        let word = self.rest.slice(start, end)
        self.rest = self.rest.slice(end, bytes.len())
        Option.Some(word)
    }
}

/// Iterator over substrings separated by a delimiter byte/string.
public struct Split<a, b> {
    rest: &a string
    sep: &b string
    finished: bool
}

implement<a, b> Iterator for Split<a, b> {
    type Item = &a string

    func next(&mut self) -> Option<&a string> {
        if self.finished {
            return Option.None
        }
        match self.rest.find(self.sep) {
            Option.Some(idx) => {
                let part = self.rest.slice(0, idx)
                self.rest = self.rest.slice(idx + self.sep.len(), self.rest.len())
                Option.Some(part)
            }
            Option.None => {
                self.finished = true
                let part = self.rest
                self.rest = ""
                Option.Some(part)
            }
        }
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

    /// Returns `true` if the string begins with `prefix`.
    public func startsWith(self, prefix: &string) -> bool {
        self.asBytes().startsWith(prefix.asBytes())
    }

    /// Returns `true` if the string ends with `suffix`.
    public func endsWith(self, suffix: &string) -> bool {
        self.asBytes().endsWith(suffix.asBytes())
    }

    /// The byte index of the first match of `pat`, or `None`.
    public func find(self, pat: &string) -> Option<uint> {
        let h = self.asBytes()
        let n = pat.asBytes()
        if n.len() > h.len() {
            return Option.None
        }
        var i: uint = 0
        while i + n.len() <= h.len() {
            var j: uint = 0
            while j < n.len() && h[i + j] == n[j] {
                j += 1
            }
            if j == n.len() {
                return Option.Some(i)
            }
            i += 1
        }
        Option.None
    }

    /// Returns `true` if `pat` occurs in the string.
    public func contains(self, pat: &string) -> bool {
        self.find(pat).isSome()
    }

    /// Returns a subslice `self[start..end]` by byte indices.
    public func slice(self, start: uint, end: uint) -> &a string {
        let bytes = self.asBytes()
        let sub = unsafe { fromRawParts(bytes.asPtr().add(start), end - start) }
        unsafe { fromUtf8Unchecked(sub) }
    }

    /// Returns a string slice with leading whitespace removed.
    public func trimStart(self) -> &a string {
        let b = self.asBytes()
        var i: uint = 0
        while i < b.len() && isAsciiWs(b[i]) {
            i += 1
        }
        self.slice(i, b.len())
    }

    /// Returns a string slice with trailing whitespace removed.
    public func trimEnd(self) -> &a string {
        let b = self.asBytes()
        var end = b.len()
        while end > 0 && isAsciiWs(b[end - 1]) {
            end -= 1
        }
        self.slice(0, end)
    }

    /// Returns a string slice with leading and trailing whitespace removed.
    public func trim(self) -> &a string {
        self.trimStart().trimEnd()
    }

    /// Returns a subslice with `prefix` removed, or `None`.
    public func stripPrefix(self, prefix: &string) -> Option<&a string> {
        if self.startsWith(prefix) {
            Option.Some(self.slice(prefix.len(), self.len()))
        } else {
            Option.None
        }
    }

    /// Returns a subslice with `suffix` removed, or `None`.
    public func stripSuffix(self, suffix: &string) -> Option<&a string> {
        if self.endsWith(suffix) {
            Option.Some(self.slice(0, self.len() - suffix.len()))
        } else {
            Option.None
        }
    }

    /// Returns an iterator over the lines of the string.
    public func lines(self) -> Lines<a> {
        Lines { rest: self, done: false }
    }

    /// Splits the string by ASCII whitespace.
    public func splitWhitespace(self) -> SplitWhitespace<a> {
        SplitWhitespace { rest: self }
    }

    /// Splits the string by `sep`.
    public func split<b>(self, sep: &b string) -> Split<a, b> {
        Split { rest: self, sep, finished: false }
    }

    /// Returns the last byte index of `pat`, or `None`.
    public func rfind(self, pat: &string) -> Option<uint> {
        let h = self.asBytes()
        let n = pat.asBytes()
        if n.len() > h.len() {
            return Option.None
        }
        var i = h.len() - n.len() + 1
        while i > 0 {
            i -= 1
            var j: uint = 0
            while j < n.len() && h[i + j] == n[j] {
                j += 1
            }
            if j == n.len() {
                return Option.Some(i)
            }
        }
        Option.None
    }
}

/// Error returned when a byte slice is not valid UTF-8.
public struct Utf8Error {
    validUpTo: uint
}

implement Copy for Utf8Error {}
implement Clone for Utf8Error {
    func clone(&self) -> Utf8Error { *self }
}
implement PartialEq for Utf8Error {
    func eq(&self, other: &Utf8Error) -> bool { self.validUpTo == other.validUpTo }
}
implement Eq for Utf8Error {}

implement Debug for Utf8Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("Utf8Error { validUpTo: ")?;
        Debug.fmt(&self.validUpTo, f)?;
        f.writeStr(" }")
    }
}

implement Display for Utf8Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("invalid utf-8 sequence")
    }
}

implement Utf8Error {
    /// Returns the index in the given byte slice up to which valid UTF-8 was verified.
    public func validUpTo(&self) -> uint { self.validUpTo }
}

/// Converts a slice of bytes to a string slice after validating UTF-8.
public func fromUtf8<a>(v: &a [uint8]) -> Result<&a string, Utf8Error> {
    let n = v.len()
    var i: uint = 0
    while i < n {
        let b0 = v[i]
        if b0 < 0x80 {
            i += 1
        } else if b0 >= 0xC2 && b0 <= 0xDF {
            if i + 1 >= n || (v[i + 1] & 0xC0) != 0x80 {
                return Result.Err(Utf8Error { validUpTo: i })
            }
            i += 2
        } else if b0 >= 0xE0 && b0 <= 0xEF {
            if i + 2 >= n {
                return Result.Err(Utf8Error { validUpTo: i })
            }
            let b1 = v[i + 1]
            let b2 = v[i + 2]
            if (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 {
                return Result.Err(Utf8Error { validUpTo: i })
            }
            if (b0 == 0xE0 && b1 < 0xA0) || (b0 == 0xED && b1 >= 0xA0) {
                return Result.Err(Utf8Error { validUpTo: i })
            }
            i += 3
        } else if b0 >= 0xF0 && b0 <= 0xF4 {
            if i + 3 >= n {
                return Result.Err(Utf8Error { validUpTo: i })
            }
            let b1 = v[i + 1]
            let b2 = v[i + 2]
            let b3 = v[i + 3]
            if (b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80 || (b3 & 0xC0) != 0x80 {
                return Result.Err(Utf8Error { validUpTo: i })
            }
            if (b0 == 0xF0 && b1 < 0x90) || (b0 == 0xF4 && b1 >= 0x90) {
                return Result.Err(Utf8Error { validUpTo: i })
            }
            i += 4
        } else {
            return Result.Err(Utf8Error { validUpTo: i })
        }
    }
    Result.Ok(unsafe { fromUtf8Unchecked(v) })
}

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
