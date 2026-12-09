// Methods of `char` (Rust's `char/methods.rs`): classification, case
// mapping, digits, UTF-8 and UTF-16 encoding, and escapes.

package char

import { Option } from "core/option"
import { Iterator } from "core/iter"
import { transmute } from "core/intrinsics"
import { fromUtf8Unchecked } from "core/str"
import { Formatter, Result as FmtResult } from "core/fmt"
import {
    isAlphabetic as uniAlphabetic, isLowercase as uniLowercase, isUppercase as uniUppercase,
    isWhiteSpace as uniWhiteSpace, isNumeric as uniNumeric, needsUnicodeEscape,
    toLower, toUpper, UNICODE_VERSION as VERSION
} from "core/unicode"

implement char {
    /// The lowest valid code point, `'\0'`.
    public const MIN: char = '\0'

    /// The highest valid code point, `'\u{10FFFF}'`.
    public const MAX: char = '\u{10FFFF}'

    /// `U+FFFD REPLACEMENT CHARACTER` (`�`), which stands in for
    /// undecodable input.
    public const REPLACEMENT_CHARACTER: char = '\u{FFFD}'

    /// The version of Unicode the methods follow.
    public const UNICODE_VERSION: (uint8, uint8, uint8) = VERSION

    /// The `char` with code point `i`, or `None` for a surrogate or a value
    /// past `char.MAX`.
    public func fromU32(i: uint32) -> Option<char> {
        if i > 0x10FFFF || (i >= 0xD800 && i <= 0xDFFF) {
            Option.None
        } else {
            Option.Some(unsafe { transmute<uint32, char>(i) })
        }
    }

    /// The `char` with code point `i`, which must be valid.
    public unsafe func fromU32Unchecked(i: uint32) -> char {
        unsafe { transmute<uint32, char>(i) }
    }

    /// The characters of the UTF-16 units of `iter`, each `Err` where a
    /// surrogate isn't paired.
    public func decodeUtf16<I: Iterator<Item = uint16>>(iter: I) -> DecodeUtf16<I> {
        DecodeUtf16 { iter, buf: Option.None }
    }

    /// The digit `num` in base `radix` (`0`–`9`, then lowercase `a`–`z`), or
    /// `None` if `num >= radix`. Panics if `radix` is greater than 36.
    @trackCaller
    public func fromDigit(num: uint32, radix: uint32) -> Option<char> {
        if radix > 36 {
            panic("from_digit: radix is too high (maximum 36)")
        }
        if num >= radix {
            return Option.None
        }
        let b = if num < 10 { 48 + num } else { 87 + num }
        Option.Some(unsafe { transmute<uint32, char>(b) })
    }

    /// Whether `self` is a digit in base `radix`.
    @trackCaller
    public func isDigit(self, radix: uint32) -> bool {
        self.toDigit(radix).isSome()
    }

    /// The value of `self` as a digit in base `radix` (`0`–`9`, then `a`–`z`
    /// or `A`–`Z`). Panics if `radix` isn't in `2..=36`.
    @trackCaller
    public func toDigit(self, radix: uint32) -> Option<uint32> {
        if radix < 2 || radix > 36 {
            panic("to_digit: invalid radix -- radix must be in the range 2 to 36 inclusive")
        }
        let v = self as uint32
        let d: uint32 = if v >= 48 && v <= 57 {
            v - 48
        } else if v >= 65 && v <= 90 {
            v - 55
        } else if v >= 97 && v <= 122 {
            v - 87
        } else {
            return Option.None
        }
        if d < radix { Option.Some(d) } else { Option.None }
    }

    /// The number of bytes `self` takes in UTF-8.
    public func lenUtf8(self) -> uint {
        let code = self as uint32
        if code < 0x80 {
            1
        } else if code < 0x800 {
            2
        } else if code < 0x10000 {
            3
        } else {
            4
        }
    }

    /// The number of 16-bit units `self` takes in UTF-16.
    public func lenUtf16(self) -> uint {
        if (self as uint32) < 0x10000 { 1 } else { 2 }
    }

    /// Writes `self` as UTF-8 at the start of `dst`, returning that part as
    /// a string. Panics if `dst` is too short. (Rust's returns `&mut str`,
    /// which Vertex has no way to write: `&mut string` is `&mut String`.)
    @trackCaller
    public func encodeUtf8<a>(self, dst: &a mut [uint8]) -> &a string {
        let code = self as uint32
        let n = self.lenUtf8()
        if dst.len() < n {
            panic("encode_utf8: need {} bytes to encode U+{:04X} but buffer has just {}", n, code, dst.len())
        }
        if n == 1 {
            dst[0] = code as uint8
        } else if n == 2 {
            dst[0] = (0xC0 | (code >> 6)) as uint8
            dst[1] = (0x80 | (code & 0x3F)) as uint8
        } else if n == 3 {
            dst[0] = (0xE0 | (code >> 12)) as uint8
            dst[1] = (0x80 | ((code >> 6) & 0x3F)) as uint8
            dst[2] = (0x80 | (code & 0x3F)) as uint8
        } else {
            dst[0] = (0xF0 | (code >> 18)) as uint8
            dst[1] = (0x80 | ((code >> 12) & 0x3F)) as uint8
            dst[2] = (0x80 | ((code >> 6) & 0x3F)) as uint8
            dst[3] = (0x80 | (code & 0x3F)) as uint8
        }
        unsafe { fromUtf8Unchecked(&dst[..n]) }
    }

    /// Writes `self` as UTF-16 at the start of `dst`, returning that part.
    /// Panics if `dst` is too short.
    @trackCaller
    public func encodeUtf16<a>(self, dst: &a mut [uint16]) -> &a mut [uint16] {
        let code = self as uint32
        let n = self.lenUtf16()
        if dst.len() < n {
            panic("encode_utf16: need {} units to encode U+{:X}, but the buffer has {}", n, code, dst.len())
        }
        if n == 1 {
            dst[0] = code as uint16
        } else {
            let c = code - 0x10000
            dst[0] = (0xD800 | (c >> 10)) as uint16
            dst[1] = (0xDC00 | (c & 0x3FF)) as uint16
        }
        &mut dst[..n]
    }

    /// Whether `self` has the Unicode `Alphabetic` property.
    public func isAlphabetic(self) -> bool {
        let v = self as uint32
        if v < 128 { (v | 0x20) >= 97 && (v | 0x20) <= 122 } else { uniAlphabetic(self) }
    }

    /// Whether `self` has the Unicode `Lowercase` property.
    public func isLowercase(self) -> bool {
        let v = self as uint32
        if v < 128 { v >= 97 && v <= 122 } else { uniLowercase(self) }
    }

    /// Whether `self` has the Unicode `Uppercase` property.
    public func isUppercase(self) -> bool {
        let v = self as uint32
        if v < 128 { v >= 65 && v <= 90 } else { uniUppercase(self) }
    }

    /// Whether `self` has the Unicode `White_Space` property.
    public func isWhitespace(self) -> bool {
        let v = self as uint32
        if v < 128 { v == 32 || (v >= 9 && v <= 13) } else { uniWhiteSpace(self) }
    }

    /// Whether `self` is alphabetic or numeric.
    public func isAlphanumeric(self) -> bool {
        self.isAlphabetic() || self.isNumeric()
    }

    /// Whether `self` is a control code (general category `Cc`).
    public func isControl(self) -> bool {
        let v = self as uint32
        v < 0x20 || (v >= 0x7F && v <= 0x9F)
    }

    /// Whether `self` is a number (general categories `Nd`, `Nl`, `No`).
    public func isNumeric(self) -> bool {
        let v = self as uint32
        if v < 128 { v >= 48 && v <= 57 } else { uniNumeric(self) }
    }

    /// The lowercase of `self`: one or more characters, per Unicode's
    /// `SpecialCasing` and `UnicodeData` (`'İ'` becomes `"i̇"`).
    public func toLowercase(self) -> ToLowercase {
        ToLowercase { inner: CaseMappingIter.new(toLower(self)) }
    }

    /// The uppercase of `self`: one or more characters (`'ß'` becomes `"SS"`).
    public func toUppercase(self) -> ToUppercase {
        ToUppercase { inner: CaseMappingIter.new(toUpper(self)) }
    }

    /// `self` as Rust's `\u{NNNN}` escape, lowercase hex.
    public func escapeUnicode(self) -> EscapeUnicode {
        EscapeUnicode { inner: Escape.unicode(self) }
    }

    /// `self` escaped as in a Rust char or string literal: `\t`, `\r`, `\n`,
    /// `\\`, `\'`, `\"` and `\0`, `\u{…}` for characters that aren't
    /// printable and for grapheme extenders, and the rest as they are.
    public func escapeDebug(self) -> EscapeDebug {
        EscapeDebug { inner: escapeDebugExt(self, true, true) }
    }

    /// `self` escaped with only printable ASCII left as it is: `\t`, `\r`,
    /// `\n`, `\\`, `\'` and `\"`, and `\u{…}` for everything else.
    public func escapeDefault(self) -> EscapeDefault {
        EscapeDefault { inner: escapeDefaultExt(self) }
    }

    /// Whether `self` is ASCII.
    public func isAscii(&self) -> bool {
        (*self as uint32) < 128
    }

    /// `self` with ASCII `a`–`z` mapped to `A`–`Z`.
    public func toAsciiUppercase(&self) -> char {
        if self.isAsciiLowercase() { ((*self as uint8) - 32) as char } else { *self }
    }

    /// `self` with ASCII `A`–`Z` mapped to `a`–`z`.
    public func toAsciiLowercase(&self) -> char {
        if self.isAsciiUppercase() { ((*self as uint8) + 32) as char } else { *self }
    }

    /// Whether `self` and `other` are equal, ignoring ASCII case.
    public func eqIgnoreAsciiCase(&self, other: &char) -> bool {
        self.toAsciiLowercase() == other.toAsciiLowercase()
    }

    /// Maps ASCII `a`–`z` in place to `A`–`Z`.
    public func makeAsciiUppercase(&mut self) {
        *self = self.toAsciiUppercase()
    }

    /// Maps ASCII `A`–`Z` in place to `a`–`z`.
    public func makeAsciiLowercase(&mut self) {
        *self = self.toAsciiLowercase()
    }

    /// Whether `self` is ASCII `A`–`Z` or `a`–`z`.
    public func isAsciiAlphabetic(&self) -> bool {
        self.isAscii() && (*self as uint8).isAsciiAlphabetic()
    }

    /// Whether `self` is ASCII `A`–`Z`.
    public func isAsciiUppercase(&self) -> bool {
        self.isAscii() && (*self as uint8).isAsciiUppercase()
    }

    /// Whether `self` is ASCII `a`–`z`.
    public func isAsciiLowercase(&self) -> bool {
        self.isAscii() && (*self as uint8).isAsciiLowercase()
    }

    /// Whether `self` is ASCII `0`–`9`, `A`–`Z` or `a`–`z`.
    public func isAsciiAlphanumeric(&self) -> bool {
        self.isAscii() && (*self as uint8).isAsciiAlphanumeric()
    }

    /// Whether `self` is ASCII `0`–`9`.
    public func isAsciiDigit(&self) -> bool {
        self.isAscii() && (*self as uint8).isAsciiDigit()
    }

    /// Whether `self` is ASCII `0`–`7`.
    public func isAsciiOctdigit(&self) -> bool {
        self.isAscii() && (*self as uint8).isAsciiOctdigit()
    }

    /// Whether `self` is ASCII `0`–`9`, `A`–`F` or `a`–`f`.
    public func isAsciiHexdigit(&self) -> bool {
        self.isAscii() && (*self as uint8).isAsciiHexdigit()
    }

    /// Whether `self` is ASCII punctuation: `!"#$%&'()*+,-./:;<=>?@[\]^_`{|}~`.
    public func isAsciiPunctuation(&self) -> bool {
        self.isAscii() && (*self as uint8).isAsciiPunctuation()
    }

    /// Whether `self` is a visible ASCII character, `!` to `~`.
    public func isAsciiGraphic(&self) -> bool {
        self.isAscii() && (*self as uint8).isAsciiGraphic()
    }

    /// Whether `self` is ASCII whitespace: space, tab, line feed, form feed
    /// or carriage return.
    public func isAsciiWhitespace(&self) -> bool {
        self.isAscii() && (*self as uint8).isAsciiWhitespace()
    }

    /// Whether `self` is an ASCII control character.
    public func isAsciiControl(&self) -> bool {
        self.isAscii() && (*self as uint8).isAsciiControl()
    }
}

/// `c` escaped for `Debug`: the escapes of `escapeDebug`, with the quotes
/// escaped only when asked (`char`'s `Debug` escapes `'`, `string`'s `"`).
internal func escapeDebugExt(c: char, singleQuote: bool, doubleQuote: bool) -> Escape {
    match c {
        '\0' => Escape.backslash('0')
        '\t' => Escape.backslash('t')
        '\r' => Escape.backslash('r')
        '\n' => Escape.backslash('n')
        '\\' => Escape.backslash('\\')
        '\'' if singleQuote => Escape.backslash('\'')
        '"' if doubleQuote => Escape.backslash('"')
        _ if (c as uint32) >= 0x20 && (c as uint32) < 0x7F => Escape.single(c)
        _ if needsUnicodeEscape(c) => Escape.unicode(c)
        _ => Escape.single(c)
    }
}

/// `c` escaped as `escapeDefault` does.
internal func escapeDefaultExt(c: char) -> Escape {
    match c {
        '\t' => Escape.backslash('t')
        '\r' => Escape.backslash('r')
        '\n' => Escape.backslash('n')
        '\\' | '\'' | '"' => Escape.backslash(c)
        _ if (c as uint32) >= 0x20 && (c as uint32) <= 0x7E => Escape.single(c)
        _ => Escape.unicode(c)
    }
}

/// The characters of an escape: up to 10 (`\u{10ffff}`).
internal struct Escape {
    chars: [char; 10]
    front: uint
    back: uint
}

implement Escape {
    func single(c: char) -> Escape {
        var e = Escape { chars: ['\0'; 10], front: 0, back: 1 }
        e.chars[0] = c
        e
    }

    func backslash(c: char) -> Escape {
        var e = Escape { chars: ['\0'; 10], front: 0, back: 2 }
        e.chars[0] = '\\'
        e.chars[1] = c
        e
    }

    /// No characters.
    internal func empty() -> Escape {
        Escape { chars: ['\0'; 10], front: 0, back: 0 }
    }

    /// `c` as `\u{…}`.
    internal func unicode(c: char) -> Escape {
        var e = Escape { chars: ['\0'; 10], front: 0, back: 0 }
        let code = c as uint32
        var digits: uint32 = 1
        while digits < 6 && (code >> (4 * digits)) != 0 {
            digits += 1
        }
        e.chars[0] = '\\'
        e.chars[1] = 'u'
        e.chars[2] = '{'
        var i: uint = 3
        while digits > 0 {
            digits -= 1
            let d = (code >> (4 * digits)) & 0xF
            e.chars[i] = (if d < 10 { 48 + d } else { 87 + d }) as uint8 as char
            i += 1
        }
        e.chars[i] = '}'
        e.back = i + 1
        e
    }

    internal func next(&mut self) -> Option<char> {
        if self.front < self.back {
            self.front += 1
            Option.Some(self.chars[self.front - 1])
        } else {
            Option.None
        }
    }

    func nextBack(&mut self) -> Option<char> {
        if self.front < self.back {
            self.back -= 1
            Option.Some(self.chars[self.back])
        } else {
            Option.None
        }
    }

    func len(&self) -> uint {
        self.back - self.front
    }

    /// Whether the escape is just `c` itself.
    internal func isItself(&self, c: char) -> bool {
        self.back - self.front == 1 && self.chars[self.front] == c
    }

    internal func writeTo(&self, f: &mut Formatter) -> FmtResult {
        var i = self.front
        while i < self.back {
            f.writeChar(self.chars[i])?
            i += 1
        }
        FmtResult.Ok(())
    }
}

/// The characters of a case mapping: one to three.
struct CaseMappingIter {
    chars: [char; 3]
    front: uint
    back: uint
}

implement CaseMappingIter {
    func new(chars: [char; 3]) -> CaseMappingIter {
        let len: uint = if chars[2] != '\0' { 3 } else if chars[1] != '\0' { 2 } else { 1 }
        CaseMappingIter { chars, front: 0, back: len }
    }

    func next(&mut self) -> Option<char> {
        if self.front < self.back {
            self.front += 1
            Option.Some(self.chars[self.front - 1])
        } else {
            Option.None
        }
    }

    func nextBack(&mut self) -> Option<char> {
        if self.front < self.back {
            self.back -= 1
            Option.Some(self.chars[self.back])
        } else {
            Option.None
        }
    }

    func len(&self) -> uint {
        self.back - self.front
    }

    func writeTo(&self, f: &mut Formatter) -> FmtResult {
        var i = self.front
        while i < self.back {
            f.writeChar(self.chars[i])?
            i += 1
        }
        FmtResult.Ok(())
    }
}
