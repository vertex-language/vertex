//! Utilities for the `string` primitive type (`core/str`), Rust's `str`.

package str

import { Option } from "core/option"
import { PartialEq, Eq } from "core/cmp"
import { transmute } from "core/intrinsics"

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
}
