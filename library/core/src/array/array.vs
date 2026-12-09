/// Utilities for the array primitive type `[T; N]` (`core/array`).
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
import { FnMut, Drop } from "core/ops"
import { Iterator, IntoIterator, DoubleEndedIterator, ExactSizeIterator, FusedIterator } from "core/iter"
import { MaybeUninit, ManuallyDrop, needsDrop } from "core/mem"
import { read as ptrRead, write as ptrWrite, dropInPlace } from "core/ptr"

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

/// Creates an array `[T; N]`, where each element `T` is returned from `cb` using that element's index.
public func fromFn<T, const N: uint, F: FnMut(uint) -> T>(var cb: F) -> [T; N] {
    var out: MaybeUninit<[T; N]> = MaybeUninit.uninit()
    let p = out.asMutPtr() as *mut T
    var i: uint = 0
    while i < N {
        unsafe { ptrWrite(p.add(i), cb(i)) }
        i += 1
    }
    unsafe { out.assumeInit() }
}

implement<T, const N: uint> [T; N] {
    /// Returns a slice containing the entire array.
    public func asSlice(&self) -> &[T] {
        self
    }

    /// Returns a mutable slice containing the entire array.
    public func asMutSlice(&mut self) -> &mut [T] {
        self
    }

    /// Borrows each element and returns an array of references with the same size as `self`.
    public func eachRef<a>(&a self) -> [&a T; N] {
        var out: MaybeUninit<[&a T; N]> = MaybeUninit.uninit()
        let dst = out.asMutPtr() as *mut &a T
        let src = self.asSlice().asPtr()
        var i: uint = 0
        while i < N {
            unsafe {
                let r: &a T = &*src.add(i)
                ptrWrite(dst.add(i), r)
            }
            i += 1
        }
        unsafe { out.assumeInit() }
    }

    /// Borrows each element mutably and returns an array of mutable references with the same size as `self`.
    public func eachMut<a>(&a mut self) -> [&a mut T; N] {
        var out: MaybeUninit<[&a mut T; N]> = MaybeUninit.uninit()
        let dst = out.asMutPtr() as *mut &a mut T
        let src = self.asMutSlice().asMutPtr()
        var i: uint = 0
        while i < N {
            unsafe {
                let r: &a mut T = &mut *src.add(i)
                ptrWrite(dst.add(i), r)
            }
            i += 1
        }
        unsafe { out.assumeInit() }
    }

    /// Returns an array of the same size as `self`, with function `f` applied to each element in order.
    public func map<U, F: FnMut(T) -> U>(self, var f: F) -> [U; N] {
        let md = ManuallyDrop.new(self)
        let src = (&*md).asSlice().asPtr()
        var out: MaybeUninit<[U; N]> = MaybeUninit.uninit()
        let dst = out.asMutPtr() as *mut U
        var i: uint = 0
        while i < N {
            let elem = unsafe { ptrRead(src.add(i)) }
            unsafe { ptrWrite(dst.add(i), f(elem)) }
            i += 1
        }
        unsafe { out.assumeInit() }
    }
}

/// A by-value array iterator.
public struct IntoIter<T, const N: uint> {
    data: [MaybeUninit<T>; N]
    start: uint
    end: uint
}

implement<T, const N: uint> Iterator for IntoIter<T, N> {
    type Item = T

    func next(&mut self) -> Option<T> {
        if self.start < self.end {
            let i = self.start
            self.start = i + 1
            Option.Some(unsafe { ptrRead(self.data[i].asPtr()) })
        } else {
            Option.None
        }
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        let rem = self.end - self.start
        (rem, Option.Some(rem))
    }
}

implement<T, const N: uint> DoubleEndedIterator for IntoIter<T, N> {
    func nextBack(&mut self) -> Option<T> {
        if self.start < self.end {
            let i = self.end - 1
            self.end = i
            Option.Some(unsafe { ptrRead(self.data[i].asPtr()) })
        } else {
            Option.None
        }
    }
}

implement<T, const N: uint> ExactSizeIterator for IntoIter<T, N> {
    func len(&self) -> uint {
        self.end - self.start
    }
}

implement<T, const N: uint> FusedIterator for IntoIter<T, N> {}

implement<T, const N: uint> Drop for IntoIter<T, N> {
    func drop(&mut self) {
        if needsDrop<T>() {
            var i = self.start
            while i < self.end {
                unsafe { dropInPlace(self.data[i].asMutPtr()) }
                i += 1
            }
        }
    }
}

implement<T, const N: uint> IntoIterator for [T; N] {
    type Item = T
    type IntoIter = IntoIter<T, N>

    func intoIter(self) -> IntoIter<T, N> {
        let md = ManuallyDrop.new(self)
        let src = (&*md).asSlice().asPtr()
        var buf: MaybeUninit<[MaybeUninit<T>; N]> = MaybeUninit.uninit()
        let dst = buf.asMutPtr() as *mut T
        var i: uint = 0
        while i < N {
            unsafe { ptrWrite(dst.add(i), ptrRead(src.add(i))) }
            i += 1
        }
        IntoIter<T, N> { data: unsafe { buf.assumeInit() }, start: 0, end: N }
    }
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
