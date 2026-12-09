// ASCII methods of `uint8` (Rust's `u8` methods in `num/mod.rs`), and the
// escape `uint8.escapeAscii` returns (Rust's `core::ascii`).

package ascii

import { Option } from "core/option"
import { Clone } from "core/clone"
import { Display, Formatter, Result as FmtResult } from "core/fmt"
import { Iterator, DoubleEndedIterator, ExactSizeIterator, FusedIterator } from "core/iter"

implement uint8 {
    /// Whether `self` is ASCII (`0x00`–`0x7F`).
    public func isAscii(&self) -> bool {
        *self < 128
    }

    /// `self` with ASCII `a`–`z` mapped to `A`–`Z`.
    public func toAsciiUppercase(&self) -> uint8 {
        if self.isAsciiLowercase() { *self - 32 } else { *self }
    }

    /// `self` with ASCII `A`–`Z` mapped to `a`–`z`.
    public func toAsciiLowercase(&self) -> uint8 {
        if self.isAsciiUppercase() { *self + 32 } else { *self }
    }

    /// Whether `self` and `other` are equal, ignoring ASCII case.
    public func eqIgnoreAsciiCase(&self, other: &uint8) -> bool {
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
        self.isAsciiUppercase() || self.isAsciiLowercase()
    }

    /// Whether `self` is ASCII `A`–`Z`.
    public func isAsciiUppercase(&self) -> bool {
        *self >= 65 && *self <= 90
    }

    /// Whether `self` is ASCII `a`–`z`.
    public func isAsciiLowercase(&self) -> bool {
        *self >= 97 && *self <= 122
    }

    /// Whether `self` is ASCII `0`–`9`, `A`–`Z` or `a`–`z`.
    public func isAsciiAlphanumeric(&self) -> bool {
        self.isAsciiDigit() || self.isAsciiAlphabetic()
    }

    /// Whether `self` is ASCII `0`–`9`.
    public func isAsciiDigit(&self) -> bool {
        *self >= 48 && *self <= 57
    }

    /// Whether `self` is ASCII `0`–`7`.
    public func isAsciiOctdigit(&self) -> bool {
        *self >= 48 && *self <= 55
    }

    /// Whether `self` is ASCII `0`–`9`, `A`–`F` or `a`–`f`.
    public func isAsciiHexdigit(&self) -> bool {
        self.isAsciiDigit() || (*self >= 65 && *self <= 70) || (*self >= 97 && *self <= 102)
    }

    /// Whether `self` is ASCII punctuation: `!"#$%&'()*+,-./:;<=>?@[\]^_`{|}~`.
    public func isAsciiPunctuation(&self) -> bool {
        (*self >= 33 && *self <= 47) || (*self >= 58 && *self <= 64) || (*self >= 91 && *self <= 96) || (*self >= 123 && *self <= 126)
    }

    /// Whether `self` is a visible ASCII character, `!` to `~`.
    public func isAsciiGraphic(&self) -> bool {
        *self >= 33 && *self <= 126
    }

    /// Whether `self` is ASCII whitespace: space, tab, line feed, form feed
    /// or carriage return.
    public func isAsciiWhitespace(&self) -> bool {
        *self == 32 || *self == 9 || *self == 10 || *self == 12 || *self == 13
    }

    /// Whether `self` is an ASCII control character (`0x00`–`0x1F`, `0x7F`).
    public func isAsciiControl(&self) -> bool {
        *self < 32 || *self == 127
    }

    /// `self` escaped as in a Rust byte string literal: `\t`, `\r`, `\n`,
    /// `\\`, `\'` and `\"`, printable ASCII as it is, and `\xNN` for the
    /// rest.
    public func escapeAscii(self) -> EscapeDefault {
        escapeDefault(self)
    }
}

/// The characters of an escaped byte: up to four (`\xNN`).
public struct EscapeDefault {
    data: [uint8; 4]
    front: uint
    back: uint
}

/// `c` escaped as in a Rust byte string literal (`uint8.escapeAscii`).
public func escapeDefault(c: uint8) -> EscapeDefault {
    var e = EscapeDefault { data: [0; 4], front: 0, back: 2 }
    e.data[0] = 92
    match c {
        9 => e.data[1] = 116
        13 => e.data[1] = 114
        10 => e.data[1] = 110
        92 | 39 | 34 => e.data[1] = c
        _ if c >= 32 && c <= 126 => {
            e.data[0] = c
            e.back = 1
        }
        _ => {
            let hex = "0123456789abcdef".asBytes()
            e.data[1] = 120
            e.data[2] = hex[(c >> 4) as uint]
            e.data[3] = hex[(c & 0xF) as uint]
            e.back = 4
        }
    }
    e
}

implement Clone for EscapeDefault {
    func clone(&self) -> EscapeDefault {
        EscapeDefault { data: self.data, front: self.front, back: self.back }
    }
}

implement Iterator for EscapeDefault {
    type Item = uint8
    func next(&mut self) -> Option<uint8> {
        if self.front < self.back {
            self.front += 1
            Option.Some(self.data[self.front - 1])
        } else {
            Option.None
        }
    }
}

implement DoubleEndedIterator for EscapeDefault {
    func nextBack(&mut self) -> Option<uint8> {
        if self.front < self.back {
            self.back -= 1
            Option.Some(self.data[self.back])
        } else {
            Option.None
        }
    }
}

implement ExactSizeIterator for EscapeDefault {
    func len(&self) -> uint {
        self.back - self.front
    }
}

implement FusedIterator for EscapeDefault {}

implement Display for EscapeDefault {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        var i = self.front
        while i < self.back {
            f.writeChar(self.data[i] as char)?
            i += 1
        }
        FmtResult.Ok(())
    }
}

// ASCII methods of byte slices (Rust's `slice/ascii.rs`).
implement [uint8] {
    /// Whether every byte is ASCII.
    public func isAscii(&self) -> bool {
        for b in self.iter() {
            if *b >= 128 {
                return false
            }
        }
        true
    }

    /// Whether the slices are equal, ignoring ASCII case.
    public func eqIgnoreAsciiCase(&self, other: &[uint8]) -> bool {
        if self.len() != other.len() {
            return false
        }
        var i: uint = 0
        while i < self.len() {
            if !self[i].eqIgnoreAsciiCase(&other[i]) {
                return false
            }
            i += 1
        }
        true
    }

    /// Uppercases the ASCII letters in place.
    public func makeAsciiUppercase(&mut self) {
        var i: uint = 0
        while i < self.len() {
            self[i] = self[i].toAsciiUppercase()
            i += 1
        }
    }

    /// Lowercases the ASCII letters in place.
    public func makeAsciiLowercase(&mut self) {
        var i: uint = 0
        while i < self.len() {
            self[i] = self[i].toAsciiLowercase()
            i += 1
        }
    }

    /// The slice without leading and trailing ASCII whitespace.
    public func trimAscii(&self) -> &[uint8] {
        self.trimAsciiStart().trimAsciiEnd()
    }

    /// The slice without leading ASCII whitespace.
    public func trimAsciiStart(&self) -> &[uint8] {
        var i: uint = 0
        while i < self.len() && self[i].isAsciiWhitespace() {
            i += 1
        }
        &self[i..]
    }

    /// The slice without trailing ASCII whitespace.
    public func trimAsciiEnd(&self) -> &[uint8] {
        var n = self.len()
        while n > 0 && self[n - 1].isAsciiWhitespace() {
            n -= 1
        }
        &self[..n]
    }

    /// The bytes escaped as `uint8.escapeAscii` does.
    public func escapeAscii(&self) -> EscapeAscii {
        EscapeAscii { bytes: self, pos: 0, current: EscapeDefault { data: [0; 4], front: 0, back: 0 } }
    }
}

/// The bytes of a slice escaped as `uint8.escapeAscii` does:
/// `bytes.escapeAscii()`.
public struct EscapeAscii<a> {
    bytes: &a [uint8]
    pos: uint
    current: EscapeDefault
}

implement<a> Iterator for EscapeAscii<a> {
    type Item = uint8

    func next(&mut self) -> Option<uint8> {
        loop {
            if let Option.Some(b) = self.current.next() {
                return Option.Some(b)
            }
            if self.pos >= self.bytes.len() {
                return Option.None
            }
            self.current = escapeDefault(self.bytes[self.pos])
            self.pos += 1
        }
    }
}

implement<a> FusedIterator for EscapeAscii<a> {}

implement<a> Display for EscapeAscii<a> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        Display.fmt(&self.current, f)?
        var i = self.pos
        while i < self.bytes.len() {
            Display.fmt(&escapeDefault(self.bytes[i]), f)?
            i += 1
        }
        FmtResult.Ok(())
    }
}
