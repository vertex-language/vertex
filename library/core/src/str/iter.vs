// The iterators of string slices (Rust's `str::iter`): over chars and bytes,
// and the split and match family, all driven by a `Pattern`.

package str

import { Option } from "core/option"
import { Clone } from "core/clone"
import { Iterator, DoubleEndedIterator, ExactSizeIterator, FusedIterator } from "core/iter"
import { Display, Formatter, Result as FmtResult } from "core/fmt"
import { Escape, escapeDebugExt, escapeDefaultExt } from "core/char"
import { FnMut } from "core/ops"
import { fromRawParts } from "core/slice"

/// `s[start..end]`, both char boundaries.
internal func sub<a>(s: &a string, start: uint, end: uint) -> &a string {
    let bytes = s.asBytes()
    unsafe { fromUtf8Unchecked(fromRawParts(bytes.asPtr().add(start), end - start)) }
}

// ---- Chars and bytes ----

/// The chars of a string slice: `s.chars()`.
public struct Chars<a> {
    bytes: &a [uint8]
    front: uint
    back: uint
}

implement<a> Chars<a> {
    internal func new(s: &a string) -> Chars<a> {
        let bytes = s.asBytes()
        Chars { bytes, front: 0, back: bytes.len() }
    }

    /// The chars not yet visited, as a string slice.
    public func asStr(&self) -> &a string {
        unsafe { fromUtf8Unchecked(fromRawParts(self.bytes.asPtr().add(self.front), self.back - self.front)) }
    }
}

implement<a> Iterator for Chars<a> {
    type Item = char

    func next(&mut self) -> Option<char> {
        if self.front >= self.back {
            return Option.None
        }
        let (c, n) = decodeAt(self.bytes, self.front)
        self.front += n
        Option.Some(c)
    }
}

implement<a> DoubleEndedIterator for Chars<a> {
    func nextBack(&mut self) -> Option<char> {
        if self.front >= self.back {
            return Option.None
        }
        let (c, start) = decodeBefore(self.bytes, self.back)
        self.back = start
        Option.Some(c)
    }
}

implement<a> FusedIterator for Chars<a> {}

implement<a> Clone for Chars<a> {
    func clone(&self) -> Chars<a> {
        Chars { bytes: self.bytes, front: self.front, back: self.back }
    }
}

/// The chars of a string slice with their byte offsets: `s.charIndices()`.
public struct CharIndices<a> {
    chars: Chars<a>
}

implement<a> CharIndices<a> {
    /// The chars not yet visited, as a string slice.
    public func asStr(&self) -> &a string {
        self.chars.asStr()
    }

    /// The byte offset of the next char, or the length if there is none.
    public func offset(&self) -> uint {
        self.chars.front
    }
}

implement<a> Iterator for CharIndices<a> {
    type Item = (uint, char)

    func next(&mut self) -> Option<(uint, char)> {
        let i = self.chars.front
        let c = self.chars.next()?
        Option.Some((i, c))
    }
}

implement<a> DoubleEndedIterator for CharIndices<a> {
    func nextBack(&mut self) -> Option<(uint, char)> {
        let c = self.chars.nextBack()?
        Option.Some((self.chars.back, c))
    }
}

implement<a> FusedIterator for CharIndices<a> {}

implement<a> Clone for CharIndices<a> {
    func clone(&self) -> CharIndices<a> {
        CharIndices { chars: self.chars.clone() }
    }
}

/// The bytes of a string slice: `s.bytes()`.
public struct Bytes<a> {
    bytes: &a [uint8]
    front: uint
    back: uint
}

implement<a> Iterator for Bytes<a> {
    type Item = uint8

    func next(&mut self) -> Option<uint8> {
        if self.front >= self.back {
            return Option.None
        }
        self.front += 1
        Option.Some(self.bytes[self.front - 1])
    }
}

implement<a> DoubleEndedIterator for Bytes<a> {
    func nextBack(&mut self) -> Option<uint8> {
        if self.front >= self.back {
            return Option.None
        }
        self.back -= 1
        Option.Some(self.bytes[self.back])
    }
}

implement<a> ExactSizeIterator for Bytes<a> {
    func len(&self) -> uint {
        self.back - self.front
    }
}

implement<a> FusedIterator for Bytes<a> {}

implement<a> Clone for Bytes<a> {
    func clone(&self) -> Bytes<a> {
        Bytes { bytes: self.bytes, front: self.front, back: self.back }
    }
}

/// The UTF-16 code units of a string slice: `s.encodeUtf16()`.
public struct EncodeUtf16<a> {
    chars: Chars<a>
    /// The trail surrogate still to come, or 0.
    extra: uint16
}

implement<a> Iterator for EncodeUtf16<a> {
    type Item = uint16

    func next(&mut self) -> Option<uint16> {
        if self.extra != 0 {
            let t = self.extra
            self.extra = 0
            return Option.Some(t)
        }
        let code = self.chars.next()? as uint32
        if code < 0x10000 {
            return Option.Some(code as uint16)
        }
        let c = code - 0x10000
        self.extra = (0xDC00 | (c & 0x3FF)) as uint16
        Option.Some((0xD800 | (c >> 10)) as uint16)
    }
}

implement<a> FusedIterator for EncodeUtf16<a> {}

// ---- Splitting ----

/// A pattern that finds the same matches from the back as from the front,
/// so its split and match iterators can run from both ends: every pattern
/// but a `&string` (whose matches may overlap: `"aaa"` in `"aa"`). Rust's
/// `DoubleEndedSearcher`.
public trait DoubleEndedPattern: Pattern {}

implement DoubleEndedPattern for char {}
implement<const N: uint> DoubleEndedPattern for [char; N] {}
implement<b> DoubleEndedPattern for &b [char] {}
implement<F: FnMut(char) -> bool> DoubleEndedPattern for F {}

/// What the split iterators share (Rust's `SplitInternal`).
internal struct SplitInternal<a, P> {
    start: uint
    end: uint
    matcher: Matcher<a, P>
    allowTrailingEmpty: bool
    finished: bool
}

implement<a, P: Pattern> SplitInternal<a, P> {
    internal func new(s: &a string, pat: P, allowTrailingEmpty: bool) -> SplitInternal<a, P> {
        SplitInternal { start: 0, end: s.len(), matcher: Matcher.new(s, pat), allowTrailingEmpty, finished: false }
    }

    internal func getEnd(&mut self) -> Option<&a string> {
        if !self.finished {
            self.finished = true
            if self.allowTrailingEmpty || self.end > self.start {
                return Option.Some(sub(self.matcher.haystack, self.start, self.end))
            }
        }
        Option.None
    }

    internal func next(&mut self) -> Option<&a string> {
        if self.finished {
            return Option.None
        }
        match self.matcher.next() {
            Option.Some((a, b)) => {
                let elt = sub(self.matcher.haystack, self.start, a)
                self.start = b
                Option.Some(elt)
            }
            Option.None => self.getEnd()
        }
    }

    internal func nextInclusive(&mut self) -> Option<&a string> {
        if self.finished {
            return Option.None
        }
        match self.matcher.next() {
            Option.Some((_, b)) => {
                let elt = sub(self.matcher.haystack, self.start, b)
                self.start = b
                Option.Some(elt)
            }
            Option.None => self.getEnd()
        }
    }

    internal func nextBack(&mut self) -> Option<&a string> {
        if self.finished {
            return Option.None
        }
        if !self.allowTrailingEmpty {
            self.allowTrailingEmpty = true
            match self.nextBack() {
                Option.Some(elt) if !elt.isEmpty() => return Option.Some(elt)
                _ => if self.finished {
                    return Option.None
                }
            }
        }
        match self.matcher.nextBack() {
            Option.Some((a, b)) => {
                let elt = sub(self.matcher.haystack, b, self.end)
                self.end = a
                Option.Some(elt)
            }
            Option.None => {
                self.finished = true
                Option.Some(sub(self.matcher.haystack, self.start, self.end))
            }
        }
    }

    internal func nextBackInclusive(&mut self) -> Option<&a string> {
        if self.finished {
            return Option.None
        }
        if !self.allowTrailingEmpty {
            self.allowTrailingEmpty = true
            match self.nextBackInclusive() {
                Option.Some(elt) if !elt.isEmpty() => return Option.Some(elt)
                _ => if self.finished {
                    return Option.None
                }
            }
        }
        match self.matcher.nextBack() {
            Option.Some((_, b)) => {
                let elt = sub(self.matcher.haystack, b, self.end)
                self.end = b
                Option.Some(elt)
            }
            Option.None => {
                self.finished = true
                Option.Some(sub(self.matcher.haystack, self.start, self.end))
            }
        }
    }

    /// What is left to split.
    internal func remainder(&self) -> Option<&a string> {
        if self.finished {
            return Option.None
        }
        Option.Some(sub(self.matcher.haystack, self.start, self.end))
    }
}

/// The parts of a string slice between matches: `s.split(pat)`.
public struct Split<a, P> {
    inner: SplitInternal<a, P>
}

implement<a, P: Pattern> Split<a, P> {
    /// What is left to split, or `None` once done.
    public func remainder(&self) -> Option<&a string> {
        self.inner.remainder()
    }
}

implement<a, P: Pattern> Iterator for Split<a, P> {
    type Item = &a string
    func next(&mut self) -> Option<&a string> { self.inner.next() }
}

implement<a, P: DoubleEndedPattern> DoubleEndedIterator for Split<a, P> {
    func nextBack(&mut self) -> Option<&a string> { self.inner.nextBack() }
}

implement<a, P: Pattern> FusedIterator for Split<a, P> {}

/// `s.split(pat)` from the back: `s.rsplit(pat)`.
public struct RSplit<a, P> {
    inner: SplitInternal<a, P>
}

implement<a, P: Pattern> Iterator for RSplit<a, P> {
    type Item = &a string
    func next(&mut self) -> Option<&a string> { self.inner.nextBack() }
}

implement<a, P: DoubleEndedPattern> DoubleEndedIterator for RSplit<a, P> {
    func nextBack(&mut self) -> Option<&a string> { self.inner.next() }
}

implement<a, P: Pattern> FusedIterator for RSplit<a, P> {}

/// `s.split(pat)` without a trailing empty part: `s.splitTerminator(pat)`.
public struct SplitTerminator<a, P> {
    inner: SplitInternal<a, P>
}

implement<a, P: Pattern> Iterator for SplitTerminator<a, P> {
    type Item = &a string
    func next(&mut self) -> Option<&a string> { self.inner.next() }
}

implement<a, P: DoubleEndedPattern> DoubleEndedIterator for SplitTerminator<a, P> {
    func nextBack(&mut self) -> Option<&a string> { self.inner.nextBack() }
}

implement<a, P: Pattern> FusedIterator for SplitTerminator<a, P> {}

/// `s.splitTerminator(pat)` from the back: `s.rsplitTerminator(pat)`.
public struct RSplitTerminator<a, P> {
    inner: SplitInternal<a, P>
}

implement<a, P: Pattern> Iterator for RSplitTerminator<a, P> {
    type Item = &a string
    func next(&mut self) -> Option<&a string> { self.inner.nextBack() }
}

implement<a, P: DoubleEndedPattern> DoubleEndedIterator for RSplitTerminator<a, P> {
    func nextBack(&mut self) -> Option<&a string> { self.inner.next() }
}

implement<a, P: Pattern> FusedIterator for RSplitTerminator<a, P> {}

/// The parts of a string slice, each ending with its match:
/// `s.splitInclusive(pat)`.
public struct SplitInclusive<a, P> {
    inner: SplitInternal<a, P>
}

implement<a, P: Pattern> SplitInclusive<a, P> {
    /// What is left to split, or `None` once done.
    public func remainder(&self) -> Option<&a string> {
        self.inner.remainder()
    }
}

implement<a, P: Pattern> Iterator for SplitInclusive<a, P> {
    type Item = &a string
    func next(&mut self) -> Option<&a string> { self.inner.nextInclusive() }
}

implement<a, P: DoubleEndedPattern> DoubleEndedIterator for SplitInclusive<a, P> {
    func nextBack(&mut self) -> Option<&a string> { self.inner.nextBackInclusive() }
}

implement<a, P: Pattern> FusedIterator for SplitInclusive<a, P> {}

/// At most `n` parts, the last holding the rest: `s.splitn(n, pat)`.
public struct SplitN<a, P> {
    inner: SplitInternal<a, P>
    count: uint
}

implement<a, P: Pattern> Iterator for SplitN<a, P> {
    type Item = &a string

    func next(&mut self) -> Option<&a string> {
        match self.count {
            0 => Option.None
            1 => {
                self.count = 0
                self.inner.getEnd()
            }
            _ => {
                self.count -= 1
                self.inner.next()
            }
        }
    }
}

implement<a, P: Pattern> FusedIterator for SplitN<a, P> {}

/// At most `n` parts from the back, the last holding the rest:
/// `s.rsplitn(n, pat)`.
public struct RSplitN<a, P> {
    inner: SplitInternal<a, P>
    count: uint
}

implement<a, P: Pattern> Iterator for RSplitN<a, P> {
    type Item = &a string

    func next(&mut self) -> Option<&a string> {
        match self.count {
            0 => Option.None
            1 => {
                self.count = 0
                self.inner.getEnd()
            }
            _ => {
                self.count -= 1
                self.inner.nextBack()
            }
        }
    }
}

implement<a, P: Pattern> FusedIterator for RSplitN<a, P> {}

// ---- Matches ----

/// The matches of a pattern: `s.matches(pat)`.
public struct Matches<a, P> {
    matcher: Matcher<a, P>
}

implement<a, P: Pattern> Iterator for Matches<a, P> {
    type Item = &a string

    func next(&mut self) -> Option<&a string> {
        let (s, e) = self.matcher.next()?
        Option.Some(sub(self.matcher.haystack, s, e))
    }
}

implement<a, P: DoubleEndedPattern> DoubleEndedIterator for Matches<a, P> {
    func nextBack(&mut self) -> Option<&a string> {
        let (s, e) = self.matcher.nextBack()?
        Option.Some(sub(self.matcher.haystack, s, e))
    }
}

implement<a, P: Pattern> FusedIterator for Matches<a, P> {}

/// The matches of a pattern from the back: `s.rmatches(pat)`.
public struct RMatches<a, P> {
    matcher: Matcher<a, P>
}

implement<a, P: Pattern> Iterator for RMatches<a, P> {
    type Item = &a string

    func next(&mut self) -> Option<&a string> {
        let (s, e) = self.matcher.nextBack()?
        Option.Some(sub(self.matcher.haystack, s, e))
    }
}

implement<a, P: DoubleEndedPattern> DoubleEndedIterator for RMatches<a, P> {
    func nextBack(&mut self) -> Option<&a string> {
        let (s, e) = self.matcher.next()?
        Option.Some(sub(self.matcher.haystack, s, e))
    }
}

implement<a, P: Pattern> FusedIterator for RMatches<a, P> {}

/// The matches of a pattern with their byte offsets: `s.matchIndices(pat)`.
public struct MatchIndices<a, P> {
    matcher: Matcher<a, P>
}

implement<a, P: Pattern> Iterator for MatchIndices<a, P> {
    type Item = (uint, &a string)

    func next(&mut self) -> Option<(uint, &a string)> {
        let (s, e) = self.matcher.next()?
        Option.Some((s, sub(self.matcher.haystack, s, e)))
    }
}

implement<a, P: DoubleEndedPattern> DoubleEndedIterator for MatchIndices<a, P> {
    func nextBack(&mut self) -> Option<(uint, &a string)> {
        let (s, e) = self.matcher.nextBack()?
        Option.Some((s, sub(self.matcher.haystack, s, e)))
    }
}

implement<a, P: Pattern> FusedIterator for MatchIndices<a, P> {}

/// `s.matchIndices(pat)` from the back: `s.rmatchIndices(pat)`.
public struct RMatchIndices<a, P> {
    matcher: Matcher<a, P>
}

implement<a, P: Pattern> Iterator for RMatchIndices<a, P> {
    type Item = (uint, &a string)

    func next(&mut self) -> Option<(uint, &a string)> {
        let (s, e) = self.matcher.nextBack()?
        Option.Some((s, sub(self.matcher.haystack, s, e)))
    }
}

implement<a, P: DoubleEndedPattern> DoubleEndedIterator for RMatchIndices<a, P> {
    func nextBack(&mut self) -> Option<(uint, &a string)> {
        let (s, e) = self.matcher.next()?
        Option.Some((s, sub(self.matcher.haystack, s, e)))
    }
}

implement<a, P: Pattern> FusedIterator for RMatchIndices<a, P> {}

// ---- Lines and words ----

/// The lines of a string slice, without their `\n` or `\r\n`: `s.lines()`.
public struct Lines<a> {
    inner: SplitInclusive<a, char>
}

func stripLineEnding<a>(line: &a string) -> &a string {
    let b = line.asBytes()
    var n = b.len()
    if n > 0 && b[n - 1] == 10 {
        n -= 1
        if n > 0 && b[n - 1] == 13 {
            n -= 1
        }
    }
    sub(line, 0, n)
}

implement<a> Lines<a> {
    /// What is left, or `None` once done.
    public func remainder(&self) -> Option<&a string> {
        self.inner.remainder()
    }
}

implement<a> Iterator for Lines<a> {
    type Item = &a string

    func next(&mut self) -> Option<&a string> {
        Option.Some(stripLineEnding(self.inner.next()?))
    }
}

implement<a> DoubleEndedIterator for Lines<a> {
    func nextBack(&mut self) -> Option<&a string> {
        Option.Some(stripLineEnding(self.inner.nextBack()?))
    }
}

implement<a> FusedIterator for Lines<a> {}

/// Unicode whitespace, as a pattern.
public struct WhitespacePattern

implement Pattern for WhitespacePattern {
    func nextMatch(&mut self, haystack: &string, from: uint) -> Option<(uint, uint)> {
        charNext(haystack, from, func(c: char) -> bool { c.isWhitespace() })
    }

    func nextMatchBack(&mut self, haystack: &string, to: uint) -> Option<(uint, uint)> {
        charNextBack(haystack, to, func(c: char) -> bool { c.isWhitespace() })
    }

    func prefixLen(&mut self, haystack: &string) -> Option<uint> {
        charPrefix(haystack, func(c: char) -> bool { c.isWhitespace() })
    }

    func suffixStart(&mut self, haystack: &string) -> Option<uint> {
        charSuffix(haystack, func(c: char) -> bool { c.isWhitespace() })
    }
}

implement DoubleEndedPattern for WhitespacePattern {}

/// ASCII whitespace, as a pattern.
public struct AsciiWhitespacePattern

implement Pattern for AsciiWhitespacePattern {
    func nextMatch(&mut self, haystack: &string, from: uint) -> Option<(uint, uint)> {
        charNext(haystack, from, func(c: char) -> bool { c.isAsciiWhitespace() })
    }

    func nextMatchBack(&mut self, haystack: &string, to: uint) -> Option<(uint, uint)> {
        charNextBack(haystack, to, func(c: char) -> bool { c.isAsciiWhitespace() })
    }

    func prefixLen(&mut self, haystack: &string) -> Option<uint> {
        charPrefix(haystack, func(c: char) -> bool { c.isAsciiWhitespace() })
    }

    func suffixStart(&mut self, haystack: &string) -> Option<uint> {
        charSuffix(haystack, func(c: char) -> bool { c.isAsciiWhitespace() })
    }
}

implement DoubleEndedPattern for AsciiWhitespacePattern {}

/// The words of a string slice, split at Unicode whitespace:
/// `s.splitWhitespace()`.
public struct SplitWhitespace<a> {
    inner: Split<a, WhitespacePattern>
}

implement<a> Iterator for SplitWhitespace<a> {
    type Item = &a string

    func next(&mut self) -> Option<&a string> {
        loop {
            let w = self.inner.next()?
            if !w.isEmpty() {
                return Option.Some(w)
            }
        }
    }
}

implement<a> DoubleEndedIterator for SplitWhitespace<a> {
    func nextBack(&mut self) -> Option<&a string> {
        loop {
            let w = self.inner.nextBack()?
            if !w.isEmpty() {
                return Option.Some(w)
            }
        }
    }
}

implement<a> FusedIterator for SplitWhitespace<a> {}

/// The words of a string slice, split at ASCII whitespace:
/// `s.splitAsciiWhitespace()`.
public struct SplitAsciiWhitespace<a> {
    inner: Split<a, AsciiWhitespacePattern>
}

implement<a> Iterator for SplitAsciiWhitespace<a> {
    type Item = &a string

    func next(&mut self) -> Option<&a string> {
        loop {
            let w = self.inner.next()?
            if !w.isEmpty() {
                return Option.Some(w)
            }
        }
    }
}

implement<a> DoubleEndedIterator for SplitAsciiWhitespace<a> {
    func nextBack(&mut self) -> Option<&a string> {
        loop {
            let w = self.inner.nextBack()?
            if !w.isEmpty() {
                return Option.Some(w)
            }
        }
    }
}

implement<a> FusedIterator for SplitAsciiWhitespace<a> {}

// ---- Escapes ----

/// How a string slice is escaped.
enum EscapeKind {
    Debug
    Default
    Unicode
}

func escapeOf(kind: &EscapeKind, c: char) -> Escape {
    match kind {
        EscapeKind.Debug => escapeDebugExt(c, true, true)
        EscapeKind.Default => escapeDefaultExt(c)
        EscapeKind.Unicode => Escape.unicode(c)
    }
}

/// The chars of a string slice escaped as `char.escapeDebug` does:
/// `s.escapeDebug()`.
public struct EscapeDebug<a> {
    inner: StrEscape<a>
}

/// The chars of a string slice escaped as `char.escapeDefault` does:
/// `s.escapeDefault()`.
public struct EscapeDefault<a> {
    inner: StrEscape<a>
}

/// The chars of a string slice as `\u{…}` escapes: `s.escapeUnicode()`.
public struct EscapeUnicode<a> {
    inner: StrEscape<a>
}

internal struct StrEscape<a> {
    chars: Chars<a>
    current: Escape
    kind: EscapeKind
}

implement<a> StrEscape<a> {
    internal func new(s: &a string, kind: EscapeKind) -> StrEscape<a> {
        StrEscape { chars: Chars.new(s), current: Escape.empty(), kind }
    }

    func next(&mut self) -> Option<char> {
        loop {
            if let Option.Some(c) = self.current.next() {
                return Option.Some(c)
            }
            let c = self.chars.next()?
            self.current = escapeOf(&self.kind, c)
        }
    }

    func writeTo(&self, f: &mut Formatter) -> FmtResult {
        self.current.writeTo(f)?
        var chars = self.chars.clone()
        while let Option.Some(c) = chars.next() {
            escapeOf(&self.kind, c).writeTo(f)?
        }
        FmtResult.Ok(())
    }
}

implement<a> Iterator for EscapeDebug<a> {
    type Item = char
    func next(&mut self) -> Option<char> { self.inner.next() }
}

implement<a> FusedIterator for EscapeDebug<a> {}

implement<a> Display for EscapeDebug<a> {
    func fmt(&self, f: &mut Formatter) -> FmtResult { self.inner.writeTo(f) }
}

implement<a> Iterator for EscapeDefault<a> {
    type Item = char
    func next(&mut self) -> Option<char> { self.inner.next() }
}

implement<a> FusedIterator for EscapeDefault<a> {}

implement<a> Display for EscapeDefault<a> {
    func fmt(&self, f: &mut Formatter) -> FmtResult { self.inner.writeTo(f) }
}

implement<a> Iterator for EscapeUnicode<a> {
    type Item = char
    func next(&mut self) -> Option<char> { self.inner.next() }
}

implement<a> FusedIterator for EscapeUnicode<a> {}

implement<a> Display for EscapeUnicode<a> {
    func fmt(&self, f: &mut Formatter) -> FmtResult { self.inner.writeTo(f) }
}
