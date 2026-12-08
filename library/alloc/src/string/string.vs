//! A UTF-8–encoded, growable string (`alloc/string`, Rust's `alloc::string`).
//!
//! Vertex writes this type as `string` (borrowed as `&string`, Rust's `&str`).

package string

import { Vec } from "alloc/vec"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Default } from "core/default"
import { Display, Debug, Formatter, Write, Result as FmtResult, encodeUtf8 } from "core/fmt"
import { Hash, Hasher } from "core/hash"
import { Iterator, IntoIterator, FromIterator } from "core/iter"
import { Deref, Add, AddAssign } from "core/ops"
import { Option } from "core/option"
import { transmute } from "core/mem"
import { fromRawParts } from "core/slice"
import { Str, fromUtf8Unchecked } from "core/str"

/// A UTF-8–encoded, growable string (Vertex's `string`).
@lang("String")
public struct String {
    vec: Vec<uint8>
}

implement String {
    /// Creates a new empty `String`.
    public func new() -> String {
        String { vec: Vec.new() }
    }

    /// Creates a new empty `String` with at least the specified capacity.
    public func withCapacity(capacity: uint) -> String {
        String { vec: Vec.withCapacity(capacity) }
    }

    /// Creates a `String` from a string slice.
    public func from(s: &string) -> String {
        var out = String.withCapacity(s.len())
        out.pushStr(s)
        out
    }

    /// Converts a vector of bytes to a `String` without checking UTF-8 validity.
    public unsafe func fromUtf8Unchecked(bytes: Vec<uint8>) -> String {
        String { vec: bytes }
    }

    /// Returns the length of this `String`, in bytes.
    public func len(&self) -> uint {
        self.vec.len()
    }

    /// Returns `true` if this `String` has a length of zero.
    public func isEmpty(&self) -> bool {
        self.vec.isEmpty()
    }

    /// Returns this `String`'s capacity, in bytes.
    public func capacity(&self) -> uint {
        self.vec.capacity()
    }

    /// Reserves capacity for at least `additional` bytes more than the current length.
    public func reserve(&mut self, additional: uint) {
        self.vec.reserve(additional)
    }

    /// Extracts a string slice containing the entire `String`.
    public func asStr(&self) -> &string {
        unsafe { fromUtf8Unchecked(self.vec.asSlice()) }
    }

    /// Returns a byte slice of this `String`'s contents.
    public func asBytes(&self) -> &[uint8] {
        self.vec.asSlice()
    }

    /// Consumes the `String` and returns its underlying byte vector.
    public func intoBytes(self) -> Vec<uint8> {
        self.vec
    }

    /// Appends a given string slice onto the end of this `String`.
    public func pushStr(&mut self, s: &string) {
        let bytes = s.asBytes()
        self.vec.extendFromSlice(bytes)
    }

    /// Appends the given `char` to the end of this `String`.
    public func push(&mut self, ch: char) {
        var buf: [uint8; 4] = [0, 0, 0, 0]
        let n = encodeUtf8(ch, &mut buf)
        let slice = unsafe { fromRawParts(buf.asPtr(), n) }
        self.vec.extendFromSlice(slice)
    }

    /// Removes the last character from the string buffer and returns it.
    public func pop(&mut self) -> Option<char> {
        let len = self.vec.len()
        if len == 0 {
            return Option.None
        }
        var start = len - 1
        while start > 0 && (self.vec[start] & 0xC0) == 0x80 {
            start -= 1
        }
        let first = self.vec[start] as uint32
        let code = if first < 0x80 {
            first
        } else if first < 0xE0 {
            let b1 = (self.vec[start + 1] & 0x3F) as uint32
            ((first & 0x1F) << 6) | b1
        } else if first < 0xF0 {
            let b1 = (self.vec[start + 1] & 0x3F) as uint32
            let b2 = (self.vec[start + 2] & 0x3F) as uint32
            ((first & 0x0F) << 12) | (b1 << 6) | b2
        } else {
            let b1 = (self.vec[start + 1] & 0x3F) as uint32
            let b2 = (self.vec[start + 2] & 0x3F) as uint32
            let b3 = (self.vec[start + 3] & 0x3F) as uint32
            ((first & 0x07) << 18) | (b1 << 12) | (b2 << 6) | b3
        }
        self.vec.truncate(start)
        // Safety: `code` was decoded from valid UTF-8.
        let ch: char = unsafe { transmute<uint32, char>(code) }
        Option.Some(ch)
    }

    /// Truncates this `String`, removing all contents.
    public func clear(&mut self) {
        self.vec.clear()
    }

    /// Shortens this `String` to the specified byte length.
    public func truncate(&mut self, newLen: uint) {
        self.vec.truncate(newLen)
    }
}

implement Deref for String {
    type Target = Str

    func deref(&self) -> &string {
        self.asStr()
    }
}

implement Clone for String {
    func clone(&self) -> String {
        String { vec: self.vec.clone() }
    }
}

implement Default for String {
    func default() -> String {
        String.new()
    }
}

implement PartialEq for String {
    func eq(&self, other: &String) -> bool {
        let a = self.asBytes()
        let b = other.asBytes()
        a.eq(&b)
    }
}

implement<a> PartialEq<&a string> for String {
    func eq(&self, other: &&a string) -> bool {
        let a = self.asBytes()
        let b = (*other).asBytes()
        a.eq(&b)
    }
}

implement<a> PartialEq<String> for &a string {
    func eq(&self, other: &String) -> bool {
        let a = self.asBytes()
        let b = other.asBytes()
        a.eq(&b)
    }
}

implement Eq for String {}

implement PartialOrd for String {
    func partialCmp(&self, other: &String) -> Option<Ordering> {
        Option.Some(self.cmp(other))
    }
}

implement Ord for String {
    func cmp(&self, other: &String) -> Ordering {
        self.asStr().cmp(&other.asStr())
    }
}

implement Hash for String {
    func hash<H: Hasher>(&self, state: &mut H) {
        state.write(self.asBytes())
        state.writeU8(0xFF)
    }
}

implement Display for String {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        let s = self.asStr()
        Display.fmt(&s, f)
    }
}

implement Debug for String {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        let s = self.asStr()
        Debug.fmt(&s, f)
    }
}

implement Write for String {
    func writeStr(&mut self, s: &string) -> FmtResult {
        self.pushStr(s)
        Ok(())
    }
}

implement<a> Add<&a string> for String {
    type Output = String

    func add(var self, other: &a string) -> String {
        self.pushStr(other)
        self
    }
}

implement<a> AddAssign<&a string> for String {
    func addAssign(&mut self, other: &a string) {
        self.pushStr(other)
    }
}

/// A trait for converting a value to a `String`.
public trait ToString {
    /// Converts the given value to a `String`.
    func toString(&self) -> string
}

implement<T: Display + ?Sized> ToString for T {
    func toString(&self) -> string {
        format("{}", self)
    }
}

implement FromIterator<char> for String {
    func fromIter<I: IntoIterator<Item = char>>(iter: I) -> String
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = char>
    {
        var s = String.new()
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(c) => s.push(c)
                Option.None => break
            }
        }
        s
    }
}

implement<a> FromIterator<&a string> for String {
    func fromIter<I: IntoIterator<Item = &a string>>(iter: I) -> String
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = &a string>
    {
        var s = String.new()
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(part) => s.pushStr(part)
                Option.None => break
            }
        }
        s
    }
}
