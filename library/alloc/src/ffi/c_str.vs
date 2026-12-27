/// Owned C strings (`alloc/ffi`, merged with `core/ffi`).
package ffi

import { Vec } from "alloc/vec"
import { String } from "alloc/string"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { Error } from "core/error"
import { Deref } from "core/ops"
import { Option } from "core/option"
import { Result } from "core/result"
import { Utf8Error } from "core/str"
import { CStr } from "core/ffi"

/// An error indicating that an interior nul byte was found when building a `CString`.
public struct NulError {
    pos: uint
    data: Vec<uint8>
}

implement NulError {
    /// Returns the position of the nul byte in the slice that caused `CString.new` to fail.
    public func nulPosition(&self) -> uint {
        self.pos
    }

    /// Consumes this error, returning the underlying vector of bytes.
    public func intoVec(self) -> Vec<uint8> {
        self.data
    }
}

implement Clone for NulError {
    func clone(&self) -> NulError {
        NulError { pos: self.pos, data: self.data.clone() }
    }
}

implement PartialEq for NulError {
    func eq(&self, other: &NulError) -> bool {
        self.pos == other.pos && self.data == other.data
    }
}

implement Eq for NulError {}

implement Debug for NulError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        write(f, "NulError({}, {:?})", self.pos, self.data)?
    }
}

implement Display for NulError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        write(f, "nul byte found in provided data at position: {}", self.pos)?
    }
}

implement Error for NulError {}

/// An error indicating that a `CString` was not valid UTF-8.
public struct IntoStringError {
    inner: CString
    error: Utf8Error
}

implement IntoStringError {
    /// Consumes this error, returning the original `CString`.
    public func intoCString(self) -> CString {
        self.inner
    }

    /// Returns the underlying `Utf8Error`.
    public func utf8Error(&self) -> Utf8Error {
        self.error
    }
}

implement Debug for IntoStringError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        write(f, "IntoStringError({:?})", self.error)?
    }
}

implement Display for IntoStringError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("C string contained non-utf8 bytes")?
    }
}

implement Error for IntoStringError {}

/// A type representing an owned, C-compatible, nul-terminated string with no nul bytes in the middle.
@lang("CString")
public struct CString {
    inner: Vec<uint8>
}

implement CString {
    /// Creates a new C-compatible string from a byte slice, checking for interior nul bytes.
    public func new(bytes: &[uint8]) -> (CString, error<NulError>) {
        var v: Vec<uint8> = Vec.withCapacity(bytes.len() + 1)
        var i: uint = 0
        while i < bytes.len() {
            if bytes[i] == 0 {
                v.extendFromSlice(bytes)
                return (nil, NulError { pos: i, data: v })
            }
            i += 1
        }
        v.extendFromSlice(bytes)
        v.push(0)
        CString { inner: v }
    }

    /// Creates a new `CString` from a UTF-8 string slice, checking for interior nul bytes.
    public func fromStr(s: &string) -> (CString, error<NulError>) {
        CString.new(s.asBytes())?
    }

    /// Extracts a `CStr` slice containing the entire string.
    public func asCStr(&self) -> &CStr {
        unsafe { CStr.fromPtr(self.inner.asPtr()) }
    }

    /// Returns the inner pointer to this C string.
    public func asPtr(&self) -> *const uint8 {
        self.inner.asPtr()
    }

    /// Returns the contents of this `CString` as a slice of bytes without the trailing nul.
    public func asBytes(&self) -> &[uint8] {
        let len = self.inner.len()
        &self.inner.asSlice()[..len - 1]
    }

    /// Returns the contents of this `CString` as a slice of bytes including the trailing nul.
    public func asBytesWithNul(&self) -> &[uint8] {
        self.inner.asSlice()
    }

    /// Consumes the `CString` and returns the underlying byte buffer without the trailing nul.
    public func intoBytes(var self) -> Vec<uint8> {
        let _ = self.inner.pop()
        self.inner
    }

    /// Consumes the `CString` and returns the underlying byte buffer including the trailing nul.
    public func intoBytesWithNul(self) -> Vec<uint8> {
        self.inner
    }

    /// Converts the `CString` into a `String` if it contains valid UTF-8.
    public func intoString(self) -> (String, error<IntoStringError>) {
        match self.asCStr().toStr() {
            Result.Ok(_) => {
                let bytes = self.intoBytes()
                match String.fromUtf8(bytes) {
                    Result.Ok(s) => s
                    Result.Err(_) => unreachable()
                }
            }
            Result.Err(e) => return (nil, IntoStringError { inner: self, error: e })
        }
    }
}

implement Deref for CString {
    type Target = CStr

    func deref(&self) -> &CStr {
        self.asCStr()
    }
}

implement Default for CString {
    func default() -> CString {
        var v: Vec<uint8> = Vec.withCapacity(1)
        v.push(0)
        CString { inner: v }
    }
}

implement Clone for CString {
    func clone(&self) -> CString {
        CString { inner: self.inner.clone() }
    }
}

implement PartialEq for CString {
    func eq(&self, other: &CString) -> bool {
        self.asBytes() == other.asBytes()
    }
}

implement Eq for CString {}

implement PartialOrd for CString {
    func partialCmp(&self, other: &CString) -> Option<Ordering> {
        self.asBytes().partialCmp(other.asBytes())
    }
}

implement Ord for CString {
    func cmp(&self, other: &CString) -> Ordering {
        self.asBytes().cmp(other.asBytes())
    }
}

implement Hash for CString {
    func hash<H: Hasher>(&self, state: &mut H) {
        self.asCStr().hash(state)
    }
}

implement Debug for CString {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Debug.fmt(self.asCStr(), f)?
    }
}
