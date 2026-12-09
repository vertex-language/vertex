/// Utilities related to FFI bindings (`core/ffi`).
package ffi

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { Error } from "core/error"
import { Option } from "core/option"
import { Result } from "core/result"
import { fromRawParts } from "core/slice"
import { Utf8Error, fromUtf8 } from "core/str"

/// Equivalent to C's `void` type when used as a pointer.
@lang("c_void")
public enum CVoid {
    Variant1
    Variant2
}

/// An error indicating that a nul byte was not in the expected position.
public enum FromBytesWithNulError {
    /// Data was provided with an interior nul byte at this index.
    InteriorNul(uint)
    /// Data was provided without a terminating nul byte.
    NotNulTerminated
}

implement Copy for FromBytesWithNulError {}
implement Clone for FromBytesWithNulError {
    func clone(&self) -> FromBytesWithNulError { *self }
}
implement PartialEq for FromBytesWithNulError {
    func eq(&self, other: &FromBytesWithNulError) -> bool {
        match (self, other) {
            (FromBytesWithNulError.InteriorNul(a), FromBytesWithNulError.InteriorNul(b)) => *a == *b
            (FromBytesWithNulError.NotNulTerminated, FromBytesWithNulError.NotNulTerminated) => true
            _ => false
        }
    }
}
implement Eq for FromBytesWithNulError {}
implement Debug for FromBytesWithNulError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match self {
            FromBytesWithNulError.InteriorNul(pos) => write(f, "FromBytesWithNulError(InteriorNul({}))", pos)
            FromBytesWithNulError.NotNulTerminated => f.writeStr("FromBytesWithNulError(NotNulTerminated)")
        }
    }
}
implement Display for FromBytesWithNulError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match self {
            FromBytesWithNulError.InteriorNul(pos) => write(f, "data provided contains an interior nul byte at pos {}", pos)
            FromBytesWithNulError.NotNulTerminated => f.writeStr("data provided is not nul terminated")
        }
    }
}
implement Error for FromBytesWithNulError {}

/// An error indicating that no nul byte was present in a byte slice.
public struct FromBytesUntilNulError

implement Copy for FromBytesUntilNulError {}
implement Clone for FromBytesUntilNulError {
    func clone(&self) -> FromBytesUntilNulError { FromBytesUntilNulError }
}
implement PartialEq for FromBytesUntilNulError {
    func eq(&self, _other: &FromBytesUntilNulError) -> bool { true }
}
implement Eq for FromBytesUntilNulError {}
implement Debug for FromBytesUntilNulError {
    func fmt(&self, f: &mut Formatter) -> FmtResult { f.writeStr("FromBytesUntilNulError") }
}
implement Display for FromBytesUntilNulError {
    func fmt(&self, f: &mut Formatter) -> FmtResult { f.writeStr("data provided does not contain a nul") }
}
implement Error for FromBytesUntilNulError {}

/// Representation of a borrowed C string (a NUL-terminated byte sequence).
@lang("CStr")
public struct CStr {
    first: uint8
}

implement CStr {
    /// Wraps a raw C string pointer with a safe C string wrapper.
    public unsafe func fromPtr<a>(ptr: *const uint8) -> &a CStr {
        unsafe { &*(ptr as *const CStr) }
    }

    /// Creates a C string wrapper from a byte slice with a single trailing nul byte.
    public func fromBytesWithNul<a>(bytes: &a [uint8]) -> Result<&a CStr, FromBytesWithNulError> {
        let len = bytes.len()
        if len == 0 {
            return Result.Err(FromBytesWithNulError.NotNulTerminated)
        }
        var i: uint = 0
        while i + 1 < len {
            if bytes[i] == 0 {
                return Result.Err(FromBytesWithNulError.InteriorNul(i))
            }
            i += 1
        }
        if bytes[len - 1] != 0 {
            return Result.Err(FromBytesWithNulError.NotNulTerminated)
        }
        Result.Ok(unsafe { CStr.fromPtr(bytes.asPtr()) })
    }

    /// Creates a C string wrapper from a byte slice containing at least one nul byte.
    public func fromBytesUntilNul<a>(bytes: &a [uint8]) -> Result<&a CStr, FromBytesUntilNulError> {
        var i: uint = 0
        while i < bytes.len() {
            if bytes[i] == 0 {
                return Result.Ok(unsafe { CStr.fromPtr(bytes.asPtr()) })
            }
            i += 1
        }
        Result.Err(FromBytesUntilNulError)
    }

    /// Returns the inner pointer to this C string.
    public func asPtr(&self) -> *const uint8 {
        self as *const CStr as *const uint8
    }

    /// Returns the length of this C string in bytes, excluding the trailing nul byte.
    public func countBytes(&self) -> uint {
        let p = self.asPtr()
        var n: uint = 0
        while unsafe { *p.add(n) } != 0 {
            n += 1
        }
        n
    }

    /// Returns `true` if `toBytes()` has a length of 0.
    public func isEmpty(&self) -> bool {
        unsafe { *self.asPtr() == 0 }
    }

    /// Converts this C string to a byte slice without the trailing nul byte.
    public func toBytes(&self) -> &[uint8] {
        unsafe { fromRawParts(self.asPtr(), self.countBytes()) }
    }

    /// Converts this C string to a byte slice containing the trailing nul byte.
    public func toBytesWithNul(&self) -> &[uint8] {
        unsafe { fromRawParts(self.asPtr(), self.countBytes() + 1) }
    }

    /// Yields a `&string` slice if the `CStr` contains valid UTF-8.
    public func toStr(&self) -> Result<&string, Utf8Error> {
        fromUtf8(self.toBytes())
    }
}

implement PartialEq for CStr {
    func eq(&self, other: &CStr) -> bool {
        self.toBytes() == other.toBytes()
    }
}

implement Eq for CStr {}

implement PartialOrd for CStr {
    func partialCmp(&self, other: &CStr) -> Option<Ordering> {
        self.toBytes().partialCmp(other.toBytes())
    }
}

implement Ord for CStr {
    func cmp(&self, other: &CStr) -> Ordering {
        self.toBytes().cmp(other.toBytes())
    }
}

implement Hash for CStr {
    func hash<H: Hasher>(&self, state: &mut H) {
        self.toBytesWithNul().hash(state)
    }
}

implement Debug for CStr {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeChar('"')?
        for b in self.toBytes().escapeAscii() {
            f.writeChar(b as char)?
        }
        f.writeChar('"')
    }
}
