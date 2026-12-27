// The iterators `char`'s methods return, its conversions to and from other
// types, and their errors (Rust's `char/mod.rs` and `char/convert.rs`).

package char

import { Option } from "core/option"
import { Result } from "core/result"
import { Clone } from "core/clone"
import { Copy } from "core/marker"
import { PartialEq, Eq } from "core/cmp"
import { From, TryFrom } from "core/convert"
import { Error } from "core/error"
import { Debug, Display, LowerHex, Formatter, Error as FmtError } from "core/fmt"
import { Iterator, DoubleEndedIterator, ExactSizeIterator, FusedIterator } from "core/iter"
import { FromStr } from "core/str"
import { transmute } from "core/intrinsics"

/// The characters of `char.toLowercase`.
public struct ToLowercase {
    inner: CaseMappingIter
}

/// The characters of `char.toUppercase`.
public struct ToUppercase {
    inner: CaseMappingIter
}

/// The characters of `char.escapeUnicode`.
public struct EscapeUnicode {
    inner: Escape
}

/// The characters of `char.escapeDebug`.
public struct EscapeDebug {
    inner: Escape
}

/// The characters of `char.escapeDefault`.
public struct EscapeDefault {
    inner: Escape
}

implement Iterator for ToLowercase {
    type Item = char
    func next(&mut self) -> Option<char> { self.inner.next() }
}

implement DoubleEndedIterator for ToLowercase {
    func nextBack(&mut self) -> Option<char> { self.inner.nextBack() }
}

implement ExactSizeIterator for ToLowercase {
    func len(&self) -> uint { self.inner.len() }
}

implement FusedIterator for ToLowercase {}

implement Display for ToLowercase {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { self.inner.writeTo(f)? }
}

implement Iterator for ToUppercase {
    type Item = char
    func next(&mut self) -> Option<char> { self.inner.next() }
}

implement DoubleEndedIterator for ToUppercase {
    func nextBack(&mut self) -> Option<char> { self.inner.nextBack() }
}

implement ExactSizeIterator for ToUppercase {
    func len(&self) -> uint { self.inner.len() }
}

implement FusedIterator for ToUppercase {}

implement Display for ToUppercase {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { self.inner.writeTo(f)? }
}

implement Iterator for EscapeUnicode {
    type Item = char
    func next(&mut self) -> Option<char> { self.inner.next() }
}

implement ExactSizeIterator for EscapeUnicode {
    func len(&self) -> uint { self.inner.len() }
}

implement FusedIterator for EscapeUnicode {}

implement Display for EscapeUnicode {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { self.inner.writeTo(f)? }
}

implement Iterator for EscapeDebug {
    type Item = char
    func next(&mut self) -> Option<char> { self.inner.next() }
}

implement ExactSizeIterator for EscapeDebug {
    func len(&self) -> uint { self.inner.len() }
}

implement FusedIterator for EscapeDebug {}

implement Display for EscapeDebug {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { self.inner.writeTo(f)? }
}

implement Iterator for EscapeDefault {
    type Item = char
    func next(&mut self) -> Option<char> { self.inner.next() }
}

implement ExactSizeIterator for EscapeDefault {
    func len(&self) -> uint { self.inner.len() }
}

implement FusedIterator for EscapeDefault {}

implement Display for EscapeDefault {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { self.inner.writeTo(f)? }
}

/// The characters of `char.decodeUtf16`.
public struct DecodeUtf16<I> {
    iter: I
    /// A unit read ahead: what followed a lead surrogate that wasn't a
    /// trail one.
    buf: Option<uint16>
}

implement<I: Iterator<Item = uint16>> Iterator for DecodeUtf16<I> {
    type Item = Result<char, DecodeUtf16Error>

    func next(&mut self) -> Option<Result<char, DecodeUtf16Error>> {
        let u = match self.buf.take() {
            Option.Some(b) => b
            Option.None => self.iter.next()?
        }
        if u < 0xD800 || u > 0xDFFF {
            return Option.Some(Result.Ok(unsafe { transmute<uint32, char>(u as uint32) }))
        }
        if u >= 0xDC00 {
            // A trail surrogate first.
            return Option.Some(Result.Err(DecodeUtf16Error { code: u }))
        }
        let u2 = match self.iter.next() {
            Option.Some(u2) => u2
            Option.None => return Option.Some(Result.Err(DecodeUtf16Error { code: u }))
        }
        if u2 < 0xDC00 || u2 > 0xDFFF {
            // Not a trail surrogate: report the lead one, keep this one.
            self.buf = Option.Some(u2)
            return Option.Some(Result.Err(DecodeUtf16Error { code: u }))
        }
        let c = (((u & 0x3FF) as uint32) << 10 | (u2 & 0x3FF) as uint32) + 0x10000
        Option.Some(Result.Ok(unsafe { transmute<uint32, char>(c) }))
    }
}

/// An unpaired surrogate from `char.decodeUtf16`.
public struct DecodeUtf16Error {
    code: uint16
}

implement DecodeUtf16Error {
    /// The unpaired surrogate.
    public func unpairedSurrogate(&self) -> uint16 {
        self.code
    }
}

implement Clone for DecodeUtf16Error {
    func clone(&self) -> DecodeUtf16Error { DecodeUtf16Error { code: self.code } }
}

implement PartialEq for DecodeUtf16Error {
    func eq(&self, other: &DecodeUtf16Error) -> bool { self.code == other.code }
}

implement Eq for DecodeUtf16Error {}

implement Debug for DecodeUtf16Error {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("DecodeUtf16Error { code: ")?
        Debug.fmt(&self.code, f)?
        f.writeStr(" }")?
    }
}

implement Display for DecodeUtf16Error {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("unpaired surrogate found: ")?
        LowerHex.fmt(&self.code, f)?
    }
}

implement Error for DecodeUtf16Error {}

// ---- Conversions ----

implement From<char> for uint32 {
    func from(c: char) -> uint32 { c as uint32 }
}

implement From<char> for uint64 {
    func from(c: char) -> uint64 { c as uint64 }
}

implement From<char> for uint128 {
    func from(c: char) -> uint128 { c as uint128 }
}

/// A byte as the `char` with that code point (Latin-1, `U+0000`–`U+00FF`).
implement From<uint8> for char {
    func from(b: uint8) -> char { b as char }
}

implement TryFrom<uint32> for char {
    type Error = CharTryFromError
    func tryFrom(i: uint32) -> (char, error<CharTryFromError>) {
        match char.fromU32(i) {
            Option.Some(c) => c
            Option.None => return (nil, CharTryFromError)
        }
    }
}

implement TryFrom<char> for uint8 {
    type Error = TryFromCharError
    func tryFrom(c: char) -> (uint8, error<TryFromCharError>) {
        if (c as uint32) < 256 { c as uint8 } else { return (nil, TryFromCharError) }
    }
}

implement TryFrom<char> for uint16 {
    type Error = TryFromCharError
    func tryFrom(c: char) -> (uint16, error<TryFromCharError>) {
        if (c as uint32) < 65536 { c as uint16 } else { return (nil, TryFromCharError) }
    }
}

/// A string of exactly one `char`.
implement FromStr for char {
    type Err = ParseCharError
    func fromStr(s: &string) -> (char, error<ParseCharError>) {
        let b = s.asBytes()
        if b.len() == 0 {
            return (nil, ParseCharError { tooMany: false })
        }
        let n: uint = if b[0] < 0x80 { 1 } else if b[0] < 0xE0 { 2 } else if b[0] < 0xF0 { 3 } else { 4 }
        if b.len() != n {
            return (nil, ParseCharError { tooMany: true })
        }
        var code: uint32 = if n == 1 { b[0] as uint32 } else if n == 2 { (b[0] & 0x1F) as uint32 } else if n == 3 { (b[0] & 0x0F) as uint32 } else { (b[0] & 0x07) as uint32 }
        var i: uint = 1
        while i < n {
            code = (code << 6) | (b[i] & 0x3F) as uint32
            i += 1
        }
        unsafe { transmute<uint32, char>(code) }
    }
}

// ---- Errors ----

/// The error from `char.tryFrom(uint32)`: a surrogate or past `char.MAX`.
public struct CharTryFromError

implement Copy for CharTryFromError {}

implement Clone for CharTryFromError {
    func clone(&self) -> CharTryFromError { CharTryFromError }
}

implement PartialEq for CharTryFromError {
    func eq(&self, other: &CharTryFromError) -> bool { true }
}

implement Eq for CharTryFromError {}

implement Debug for CharTryFromError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr("CharTryFromError(())")? }
}

implement Display for CharTryFromError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr("converted integer out of range for `char`")? }
}

implement Error for CharTryFromError {}

/// The error from `uint8.tryFrom(char)` and `uint16.tryFrom(char)`.
public struct TryFromCharError

implement Copy for TryFromCharError {}

implement Clone for TryFromCharError {
    func clone(&self) -> TryFromCharError { TryFromCharError }
}

implement PartialEq for TryFromCharError {
    func eq(&self, other: &TryFromCharError) -> bool { true }
}

implement Eq for TryFromCharError {}

implement Debug for TryFromCharError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr("TryFromCharError(())")? }
}

implement Display for TryFromCharError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr("unicode code point out of range")? }
}

implement Error for TryFromCharError {}

/// The error from parsing a `char`: the string was empty or held more than
/// one.
public struct ParseCharError {
    tooMany: bool
}

implement Clone for ParseCharError {
    func clone(&self) -> ParseCharError { ParseCharError { tooMany: self.tooMany } }
}

implement PartialEq for ParseCharError {
    func eq(&self, other: &ParseCharError) -> bool { self.tooMany == other.tooMany }
}

implement Eq for ParseCharError {}

implement Debug for ParseCharError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr(if self.tooMany { "ParseCharError { kind: TooManyChars }" } else { "ParseCharError { kind: EmptyString }" })?
    }
}

implement Display for ParseCharError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr(if self.tooMany { "too many characters in string" } else { "cannot parse char from empty string" })?
    }
}

implement Error for ParseCharError {}
