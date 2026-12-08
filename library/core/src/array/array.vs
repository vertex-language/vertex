//! Utilities for the array primitive type `[T; N]` (`core/array`).

package array

import { sliceLen } from "core/intrinsics"
import { Clone } from "core/clone"
import { Copy } from "core/marker"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { AsRef, AsMut, TryFrom } from "core/convert"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { Error } from "core/error"
import { Option } from "core/option"
import { Result } from "core/result"
import { MaybeUninit } from "core/mem"

/// Returns the fixed length of an array.
public func len<T, const N: uint>(arr: &[T; N]) -> uint {
    sliceLen(arr)
}

/// `==` on arrays compares them element by element.
implement<A: PartialEq<B>, B, const N: uint> PartialEq<[B; N]> for [A; N] {
    func eq(&self, other: &[B; N]) -> bool {
        var i: uint = 0
        while i < sliceLen(self) {
            if !self[i].eq(&other[i]) {
                return false
            }
            i += 1
        }
        true
    }
}

implement<T: Eq, const N: uint> Eq for [T; N] {}

/// Arrays compare lexicographically, as slices do.
implement<T: PartialOrd, const N: uint> PartialOrd for [T; N] {
    func partialCmp(&self, other: &[T; N]) -> Option<Ordering> {
        let a: &[T] = self
        let b: &[T] = other
        a.partialCmp(b)
    }
}

implement<T: Ord, const N: uint> Ord for [T; N] {
    func cmp(&self, other: &[T; N]) -> Ordering {
        let a: &[T] = self
        let b: &[T] = other
        a.cmp(b)
    }
}

/// An array hashes as the slice of its elements (length, then elements).
implement<T: Hash, const N: uint> Hash for [T; N] {
    func hash<H: Hasher>(&self, state: &mut H) {
        let a: &[T] = self
        a.hash(state)
    }
}

implement<T: Clone, const N: uint> Clone for [T; N] {
    func clone(&self) -> [T; N] {
        var out: MaybeUninit<[T; N]> = MaybeUninit.uninit()
        let p = out.asMutPtr() as *mut T
        var i: uint = 0
        while i < N {
            unsafe { p.add(i).write(self[i].clone()) }
            i += 1
        }
        unsafe { out.assumeInit() }
    }
}

implement<T, const N: uint> AsRef<[T]> for [T; N] {
    func asRef(&self) -> &[T] { self }
}

implement<T, const N: uint> AsMut<[T]> for [T; N] {
    func asMut(&mut self) -> &mut [T] { self }
}

/// The error when a slice's length doesn't match the array's.
public struct TryFromSliceError

implement Clone for TryFromSliceError {
    func clone(&self) -> TryFromSliceError { TryFromSliceError }
}
implement Copy for TryFromSliceError {}
implement Debug for TryFromSliceError {
    func fmt(&self, f: &mut Formatter) -> FmtResult { f.writeStr("TryFromSliceError(())") }
}
implement Display for TryFromSliceError {
    func fmt(&self, f: &mut Formatter) -> FmtResult { f.writeStr("could not convert slice to array") }
}
implement Error for TryFromSliceError {}

/// `let octets: [uint8; 4] = bytes.tryInto()?`: copies a slice of exactly
/// `N` elements into an array.
implement<a, T: Copy, const N: uint> TryFrom<&a [T]> for [T; N] {
    type Error = TryFromSliceError
    func tryFrom(slice: &a [T]) -> Result<[T; N], TryFromSliceError> {
        if sliceLen(slice) != N {
            return Result.Err(TryFromSliceError)
        }
        var out: MaybeUninit<[T; N]> = MaybeUninit.uninit()
        let p = out.asMutPtr() as *mut T
        var i: uint = 0
        while i < N {
            unsafe { p.add(i).write(slice[i]) }
            i += 1
        }
        Result.Ok(unsafe { out.assumeInit() })
    }
}
