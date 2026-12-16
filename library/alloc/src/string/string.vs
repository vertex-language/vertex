/// A UTF-8–encoded, growable string (`alloc/string`, Rust's `alloc::string`).
///
/// Vertex writes this type as `string` (borrowed as `&string`, Rust's `&str`).
package string

import { From, Infallible } from "core/convert"
import { Box } from "alloc/boxed"
import { Vec } from "alloc/vec"
import { Cow } from "alloc/borrow"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Default } from "core/default"
import { Display, Debug, Formatter, Write, Result as FmtResult } from "core/fmt"
import { Hash, Hasher } from "core/hash"
import { Iterator, IntoIterator, FromIterator, Extend } from "core/iter"
import { Deref, Add, AddAssign, FnMut } from "core/ops"
import { Option } from "core/option"
import { transmute } from "core/mem"
import { fromRawParts } from "core/slice"
import { Str, Utf8Error, fromUtf8 as strFromUtf8, fromUtf8Unchecked, FromStr } from "core/str"
import { Result } from "core/result"
import { Error } from "core/error"
import { copy, copyNonoverlapping } from "core/ptr"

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

    /// Converts this `String` into a `Box<Str>`.
    public func intoBoxedStr(self) -> Box<Str> {
        let slice = self.intoBytes().intoBoxedSlice()
        let raw = unsafe { transmute<*mut [uint8], *mut Str>(Box.intoRaw(slice)) }
        unsafe { Box.fromRaw(raw) }
    }

    /// Appends a given string slice onto the end of this `String`.
    public func pushStr(&mut self, s: &string) {
        let bytes = s.asBytes()
        self.vec.extendFromSlice(bytes)
    }

    /// Appends the given `char` to the end of this `String`.
    public func push(&mut self, ch: char) {
        var buf: [uint8; 4] = [0, 0, 0, 0]
        self.vec.extendFromSlice(ch.encodeUtf8(&mut buf).asBytes())
    }

    /// Removes the last char and returns it.
    public func pop(&mut self) -> Option<char> {
        let c = self.asStr().chars().nextBack()?
        let n = self.len() - c.lenUtf8()
        self.vec.truncate(n)
        Option.Some(c)
    }

    /// Empties the string, keeping its capacity.
    public func clear(&mut self) {
        self.vec.clear()
    }

    /// Shortens the string to `newLen` bytes; nothing happens if it is no
    /// longer. Panics if `newLen` isn't a char boundary.
    @trackCaller
    public func truncate(&mut self, newLen: uint) {
        if newLen < self.len() {
            assert(self.asStr().isCharBoundary(newLen), "assertion failed: self.is_char_boundary(new_len)")
            self.vec.truncate(newLen)
        }
    }

    /// Inserts `ch` at byte `idx`. Panics if `idx` isn't a char boundary.
    @trackCaller
    public func insert(&mut self, idx: uint, ch: char) {
        var buf: [uint8; 4] = [0, 0, 0, 0]
        self.insertStr(idx, ch.encodeUtf8(&mut buf))
    }

    /// Inserts `s` at byte `idx`. Panics if `idx` isn't a char boundary.
    @trackCaller
    public func insertStr(&mut self, idx: uint, s: &string) {
        assert(self.asStr().isCharBoundary(idx), "assertion failed: self.is_char_boundary(idx)")
        let len = self.len()
        let n = s.len()
        self.vec.reserve(n)
        unsafe {
            let p = self.vec.asMutPtr()
            copy(p.add(idx) as *const uint8, p.add(idx + n), len - idx)
            copyNonoverlapping(s.asPtr(), p.add(idx), n)
            self.vec.setLen(len + n)
        }
    }

    /// Removes the char at byte `idx` and returns it. Panics if `idx` isn't
    /// the start of a char.
    @trackCaller
    public func remove(&mut self, idx: uint) -> char {
        let c = match (&self.asStr()[idx..]).chars().next() {
            Option.Some(c) => c
            Option.None => panic("cannot remove a char from the end of a string")
        }
        let n = c.lenUtf8()
        let len = self.len()
        unsafe {
            let p = self.vec.asMutPtr()
            copy(p.add(idx + n) as *const uint8, p.add(idx), len - idx - n)
            self.vec.setLen(len - n)
        }
        c
    }

    /// Keeps only the chars for which `f` holds.
    public func retain<F: FnMut(char) -> bool>(&mut self, var f: F) {
        let len = self.len()
        var read: uint = 0
        var write: uint = 0
        while read < len {
            let c = (&self.asStr()[read..len]).chars().next().unwrap()
            let n = c.lenUtf8()
            if f(c) {
                if write != read {
                    unsafe {
                        let p = self.vec.asMutPtr()
                        copy(p.add(read) as *const uint8, p.add(write), n)
                    }
                }
                write += n
            }
            read += n
        }
        unsafe { self.vec.setLen(write) }
    }

    /// Splits the string at byte `at`: `self` keeps `[0, at)` and the rest
    /// is returned. Panics if `at` isn't a char boundary.
    @trackCaller
    public func splitOff(&mut self, at: uint) -> String {
        assert(self.asStr().isCharBoundary(at), "assertion failed: self.is_char_boundary(at)")
        let other = String.from(&self.asStr()[at..])
        self.vec.truncate(at)
        other
    }

    /// Uppercases the ASCII letters in place.
    public func makeAsciiUppercase(&mut self) {
        self.vec.asMutSlice().makeAsciiUppercase()
    }

    /// Lowercases the ASCII letters in place.
    public func makeAsciiLowercase(&mut self) {
        self.vec.asMutSlice().makeAsciiLowercase()
    }

    /// `bytes` as a string, if they are valid UTF-8; else an error that gives
    /// the bytes back.
    public func fromUtf8(bytes: Vec<uint8>) -> Result<String, FromUtf8Error> {
        match strFromUtf8(bytes.asSlice()) {
            Result.Ok(_) => Result.Ok(String { vec: bytes })
            Result.Err(error) => Result.Err(FromUtf8Error { bytes, error })
        }
    }

    /// Decodes a UTF-8 byte slice into a `Cow<a, Str>`, replacing invalid
    /// sequences with `char.REPLACEMENT_CHARACTER` (`U+FFFD`).
    public func fromUtf8Lossy<a>(v: &a [uint8]) -> Cow<a, Str> {
        var chunks = v.utf8Chunks()
        let first = match chunks.next() {
            Option.Some(c) => c
            Option.None => return Cow.Borrowed("")
        }
        if first.invalid().isEmpty() {
            return Cow.Borrowed(first.valid())
        }
        var out = String.withCapacity(v.len())
        out.pushStr(first.valid())
        out.push(char.REPLACEMENT_CHARACTER)
        while let Option.Some(c) = chunks.next() {
            out.pushStr(c.valid())
            if !c.invalid().isEmpty() {
                out.push(char.REPLACEMENT_CHARACTER)
            }
        }
        Cow.Owned(out)
    }

    /// The string of the UTF-16 units `v`, if they are valid.
    public func fromUtf16(v: &[uint16]) -> Result<String, FromUtf16Error> {
        var out = String.withCapacity(v.len())
        for r in char.decodeUtf16(v.iter().copied()) {
            match r {
                Result.Ok(c) => out.push(c)
                Result.Err(_) => return Result.Err(FromUtf16Error)
            }
        }
        Result.Ok(out)
    }

    /// The string of the UTF-16 units `v`, with `char.REPLACEMENT_CHARACTER`
    /// for each unpaired surrogate.
    public func fromUtf16Lossy(v: &[uint16]) -> String {
        var out = String.withCapacity(v.len())
        for r in char.decodeUtf16(v.iter().copied()) {
            out.push(match r {
                Result.Ok(c) => c
                Result.Err(_) => char.REPLACEMENT_CHARACTER
            })
        }
        out
    }
}

/// Why `String.fromUtf8` failed, with the bytes it was given.
public struct FromUtf8Error {
    bytes: Vec<uint8>
    error: Utf8Error
}

implement FromUtf8Error {
    /// The bytes that weren't UTF-8.
    public func asBytes(&self) -> &[uint8] {
        self.bytes.asSlice()
    }

    /// The bytes that weren't UTF-8, given back.
    public func intoBytes(self) -> Vec<uint8> {
        self.bytes
    }

    /// Where the bytes stop being UTF-8.
    public func utf8Error(&self) -> Utf8Error {
        self.error
    }
}

implement Clone for FromUtf8Error {
    func clone(&self) -> FromUtf8Error {
        FromUtf8Error { bytes: self.bytes.clone(), error: self.error }
    }
}

implement PartialEq for FromUtf8Error {
    func eq(&self, other: &FromUtf8Error) -> bool {
        self.bytes == other.bytes && self.error == other.error
    }
}

implement Eq for FromUtf8Error {}

implement Debug for FromUtf8Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("FromUtf8Error { bytes: ")?
        Debug.fmt(&self.bytes, f)?
        f.writeStr(", error: ")?
        Debug.fmt(&self.error, f)?
        f.writeStr(" }")
    }
}

implement Display for FromUtf8Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        Display.fmt(&self.error, f)
    }
}

implement Error for FromUtf8Error {}

/// Why `String.fromUtf16` failed: an unpaired surrogate.
public struct FromUtf16Error

implement Debug for FromUtf16Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("FromUtf16Error(())")
    }
}

implement Display for FromUtf16Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("invalid utf-16: lone surrogate found")
    }
}

implement Error for FromUtf16Error {}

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
        a.eq(b)
    }
}

implement<a> PartialEq<&a string> for String {
    func eq(&self, other: &&a string) -> bool {
        let a = self.asBytes()
        let b = (*other).asBytes()
        a.eq(b)
    }
}

implement<a> PartialEq<String> for &a string {
    func eq(&self, other: &String) -> bool {
        let a = self.asBytes()
        let b = other.asBytes()
        a.eq(b)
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

implement Extend<char> for String {
    func extend<I: IntoIterator<Item = char>>(&mut self, iter: I)
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = char>
    {
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(c) => self.push(c)
                Option.None => break
            }
        }
    }
}

implement<a> Extend<&a string> for String {
    func extend<I: IntoIterator<Item = &a string>>(&mut self, iter: I)
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = &a string>
    {
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(part) => self.pushStr(part)
                Option.None => break
            }
        }
    }
}

implement<a> From<&a string> for String {
    func from(s: &a string) -> String {
        var out = String.withCapacity(s.len())
        out.pushStr(s)
        out
    }
}

implement<a> From<&a String> for String {
    func from(s: &a String) -> String { s.clone() }
}

implement From<char> for String {
    func from(c: char) -> String {
        var s = String.new()
        s.push(c)
        s
    }
}

implement<a> From<Cow<a, Str>> for String {
    func from(s: Cow<a, Str>) -> String { s.intoOwned() }
}

implement From<String> for Vec<uint8> {
    func from(s: String) -> Vec<uint8> { s.intoBytes() }
}

implement<a> From<&a string> for Vec<uint8> {
    func from(s: &a string) -> Vec<uint8> { s.asBytes().toVec() }
}

implement FromStr for String {
    type Err = Infallible
    func fromStr(s: &string) -> Result<String, Infallible> { Result.Ok(s.toString()) }
}
