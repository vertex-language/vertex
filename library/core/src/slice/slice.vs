/// Utilities for the slice primitive type `[T]` (`core/slice`).
package slice

import { Option } from "core/option"
import { Result } from "core/result"
import { Iterator, IntoIterator, ExactSizeIterator, DoubleEndedIterator, FusedIterator } from "core/iter"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { AsRef, AsMut } from "core/convert"
import { FnMut, Index, IndexMut, Range, RangeFrom, RangeTo, RangeFull, RangeInclusive, RangeToInclusive } from "core/ops"
import { sliceLen, sizeOf } from "core/intrinsics"
import { swap as ptrSwap, copy as ptrCopy, copyNonoverlapping, write as ptrWrite } from "core/ptr"
import { MaybeUninit } from "core/mem"
import { Copy } from "core/marker"
import { Default } from "core/default"
import { Clone } from "core/clone"
import { panicMsg } from "core/panicking"

/// Forms a slice from a pointer and a length (Rust's
/// `slice::from_raw_parts`). `data` must point to `len` initialized values
/// that outlive `a`.
@intrinsic("slice_from_raw_parts")
public unsafe func fromRawParts<a, T>(data: *const T, len: uint) -> &a [T] {
    loop {}
}

/// Forms a mutable slice from a pointer and a length.
@intrinsic("slice_from_raw_parts")
public unsafe func fromRawPartsMut<a, T>(data: *mut T, len: uint) -> &a mut [T] {
    loop {}
}

/// Returns the number of elements in the slice.
public func len<T>(s: &[T]) -> uint {
    sliceLen(s)
}

/// Returns `true` if the slice has a length of 0.
public func isEmpty<T>(s: &[T]) -> bool {
    sliceLen(s) == 0
}

/// Returns the first element of the slice, or `None` if it is empty.
public func first<a, T>(s: &a [T]) -> Option<&a T> {
    if sliceLen(s) == 0 {
        Option.None
    } else {
        Option.Some(&s[0])
    }
}

/// Returns the last element of the slice, or `None` if it is empty.
public func last<a, T>(s: &a [T]) -> Option<&a T> {
    let n = sliceLen(s)
    if n == 0 {
        Option.None
    } else {
        Option.Some(&s[n - 1])
    }
}

/// Returns a reference to the element at `index`, or `None` if out of bounds.
public func get<a, T>(s: &a [T], index: uint) -> Option<&a T> {
    if index < sliceLen(s) {
        Option.Some(&s[index])
    } else {
        Option.None
    }
}

/// Immutable slice iterator.
public struct Iter<a, T> {
    s: &a [T]
    start: uint
    end: uint
}

/// Creates an iterator over the elements of a slice.
public func iter<a, T>(s: &a [T]) -> Iter<a, T> {
    Iter { s, start: 0, end: sliceLen(s) }
}

implement<a, T> Clone for Iter<a, T> {
    func clone(&self) -> Iter<a, T> {
        Iter { s: self.s, start: self.start, end: self.end }
    }
}

implement<a, T> Iterator for Iter<a, T> {
    type Item = &a T

    func next(&mut self) -> Option<&a T> {
        if self.start < self.end {
            let x = &self.s[self.start]
            self.start += 1
            Option.Some(x)
        } else {
            Option.None
        }
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        let rem = self.end - self.start
        (rem, Option.Some(rem))
    }
}

implement<a, T> DoubleEndedIterator for Iter<a, T> {
    func nextBack(&mut self) -> Option<&a T> {
        if self.start < self.end {
            self.end -= 1
            Option.Some(&self.s[self.end])
        } else {
            Option.None
        }
    }
}

implement<a, T> ExactSizeIterator for Iter<a, T> {
    func len(&self) -> uint {
        self.end - self.start
    }
}

implement<a, T> FusedIterator for Iter<a, T> {}

/// Mutable slice iterator.
public struct IterMut<a, T> {
    ptr: *mut T
    end: *mut T
}

implement<a, T> Iterator for IterMut<a, T> {
    type Item = &a mut T

    func next(&mut self) -> Option<&a mut T> {
        if (self.ptr as uint) < (self.end as uint) {
            let p = self.ptr
            self.ptr = if sizeOf<T>() == 0 {
                ((p as uint) + 1) as *mut T
            } else {
                unsafe { p.add(1) }
            }
            Option.Some(unsafe { &mut *p })
        } else {
            Option.None
        }
    }
}

implement<a, T> DoubleEndedIterator for IterMut<a, T> {
    func nextBack(&mut self) -> Option<&a mut T> {
        if (self.ptr as uint) < (self.end as uint) {
            let step = if sizeOf<T>() == 0 { 1 } else { sizeOf<T>() }
            let newEnd = ((self.end as uint) - step) as *mut T
            self.end = newEnd
            Option.Some(unsafe { &mut *newEnd })
        } else {
            Option.None
        }
    }
}

implement<a, T> IntoIterator for &a mut [T] {
    type Item = &a mut T
    type IntoIter = IterMut<a, T>

    func intoIter(self) -> IterMut<a, T> {
        self.iterMut()
    }
}

implement<a, T, const N: uint> IntoIterator for &a [T; N] {
    type Item = &a T
    type IntoIter = Iter<a, T>

    func intoIter(self) -> Iter<a, T> {
        Iter { s: self, start: 0, end: sliceLen(self) }
    }
}

implement<a, T> IntoIterator for &a [T] {
    type Item = &a T
    type IntoIter = Iter<a, T>

    func intoIter(self) -> Iter<a, T> {
        Iter { s: self, start: 0, end: sliceLen(self) }
    }
}

// Methods on `[T]` (Rust's `impl<T> [T]`). Only the standard library
// crates can define methods for a built-in type.
implement<T> [T] {
    /// Returns the number of elements in the slice.
    public func len(&self) -> uint {
        sliceLen(self)
    }

    /// Returns `true` if the slice has no elements.
    public func isEmpty(&self) -> bool {
        sliceLen(self) == 0
    }

    /// Returns the first element, or `None` if the slice is empty.
    public func first<a>(&a self) -> Option<&a T> {
        get(self, 0)
    }

    /// Returns a mutable reference to the first element, or `None` if empty.
    public func firstMut<a>(&a mut self) -> Option<&a mut T> {
        if sliceLen(self) == 0 { Option.None } else { Option.Some(&mut self[0]) }
    }

    /// Returns the last element, or `None` if the slice is empty.
    public func last<a>(&a self) -> Option<&a T> {
        last(self)
    }

    /// Returns a mutable reference to the last element, or `None` if empty.
    public func lastMut<a>(&a mut self) -> Option<&a mut T> {
        let n = sliceLen(self)
        if n == 0 { Option.None } else { Option.Some(&mut self[n - 1]) }
    }

    /// Returns the first and all the rest of the elements of the slice, or `None` if empty.
    public func splitFirst<a>(&a self) -> Option<(&a T, &a [T])> {
        let n = sliceLen(self)
        if n == 0 {
            Option.None
        } else {
            let p = self.asPtr()
            unsafe { Option.Some((&*p, fromRawParts(p.add(1), n - 1))) }
        }
    }

    /// Returns the first and all the rest of the elements of the slice mutably, or `None` if empty.
    public func splitFirstMut<a>(&a mut self) -> Option<(&a mut T, &a mut [T])> {
        let n = sliceLen(self)
        if n == 0 {
            Option.None
        } else {
            let p = self.asMutPtr()
            let tail = unsafe { fromRawPartsMut(p.add(1), n - 1) }
            Option.Some((unsafe { &mut *p }, tail))
        }
    }

    /// Returns the last and all the rest of the elements of the slice, or `None` if empty.
    public func splitLast<a>(&a self) -> Option<(&a T, &a [T])> {
        let n = sliceLen(self)
        if n == 0 {
            Option.None
        } else {
            let p = self.asPtr()
            unsafe { Option.Some((&*p.add(n - 1), fromRawParts(p, n - 1))) }
        }
    }

    /// Returns the last and all the rest of the elements of the slice mutably, or `None` if empty.
    public func splitLastMut<a>(&a mut self) -> Option<(&a mut T, &a mut [T])> {
        let n = sliceLen(self)
        if n == 0 {
            Option.None
        } else {
            let p = self.asMutPtr()
            let lastPtr = unsafe { p.add(n - 1) }
            let init = unsafe { fromRawPartsMut(p, n - 1) }
            Option.Some((unsafe { &mut *lastPtr }, init))
        }
    }

    /// Returns the element at `index`, or `None` if it's out of bounds.
    public func get<a>(&a self, index: uint) -> Option<&a T> {
        get(self, index)
    }

    /// Returns an iterator over the elements.
    public func iter<a>(&a self) -> Iter<a, T> {
        Iter { s: self, start: 0, end: sliceLen(self) }
    }

    /// Returns an iterator that allows modifying each value.
    public func iterMut<a>(&a mut self) -> IterMut<a, T> {
        let len = sliceLen(self)
        let ptr = self.asMutPtr()
        let end = if sizeOf<T>() == 0 {
            ((ptr as uint) + len) as *mut T
        } else {
            unsafe { ptr.add(len) }
        }
        IterMut { ptr, end }
    }

    /// Returns a raw pointer to the first element.
    @intrinsic("slice_as_ptr")
    public func asPtr(&self) -> *const T {
        self as *const [T] as *const T
    }

    /// Returns a raw mutable pointer to the first element.
    @intrinsic("slice_as_ptr")
    public func asMutPtr(&mut self) -> *mut T {
        self as *mut [T] as *mut T
    }

    /// Returns `true` if the slice has an element equal to `x`.
    public func contains(&self, x: &T) -> bool where T: PartialEq {
        var i: uint = 0
        while i < sliceLen(self) {
            if self[i].eq(x) {
                return true
            }
            i += 1
        }
        false
    }

    /// Returns `true` if the slice begins with `prefix`.
    public func startsWith(&self, prefix: &[T]) -> bool where T: PartialEq {
        let n = sliceLen(prefix)
        if n > sliceLen(self) {
            return false
        }
        var i: uint = 0
        while i < n {
            if !self[i].eq(&prefix[i]) {
                return false
            }
            i += 1
        }
        true
    }

    /// Returns `true` if the slice ends with `suffix`.
    public func endsWith(&self, suffix: &[T]) -> bool where T: PartialEq {
        let n = sliceLen(suffix)
        let len = sliceLen(self)
        if n > len {
            return false
        }
        var i: uint = 0
        while i < n {
            if !self[len - n + i].eq(&suffix[i]) {
                return false
            }
            i += 1
        }
        true
    }

    /// Swaps the elements at `a` and `b`.
    @trackCaller
    public func swap(&mut self, a: uint, b: uint) {
        let len = sliceLen(self)
        if a >= len || b >= len {
            panicMsg("swap index out of bounds")
        }
        let p = self.asMutPtr()
        unsafe { ptrSwap(p.add(a), p.add(b)) }
    }

    /// Copies all of `src` into `self`. The two must have the same length.
    @trackCaller
    public func copyFromSlice(&mut self, src: &[T]) where T: Copy {
        let (n, m) = (sliceLen(self), sliceLen(src))
        if n != m {
            panic("copyFromSlice: source slice length ({m}) does not match destination slice length ({n})")
        }
        unsafe { copyNonoverlapping(src.asPtr(), self.asMutPtr(), n) }
    }

    /// Fills the slice with clones of `value`.
    public func fill(&mut self, value: T) where T: Clone {
        var i: uint = 0
        while i < sliceLen(self) {
            self[i] = value.clone()
            i += 1
        }
    }

    /// Fills the slice with values produced by calling `f` repeatedly.
    public func fillWith<F: FnMut() -> T>(&mut self, var f: F) {
        var i: uint = 0
        while i < sliceLen(self) {
            self[i] = f()
            i += 1
        }
    }

    /// Clones all elements from `src` into `self`. The two must have the same length.
    @trackCaller
    public func cloneFromSlice(&mut self, src: &[T]) where T: Clone {
        let (n, m) = (sliceLen(self), sliceLen(src))
        if n != m {
            panic("cloneFromSlice: source slice length ({m}) does not match destination slice length ({n})")
        }
        var i: uint = 0
        while i < n {
            self[i] = src[i].clone()
            i += 1
        }
    }

    /// Swaps all elements in `self` with those in `other`. The two must have the same length.
    @trackCaller
    public func swapWithSlice(&mut self, other: &mut [T]) {
        let (n, m) = (sliceLen(self), sliceLen(other))
        if n != m {
            panic("swapWithSlice: destination slice length ({n}) does not match source slice length ({m})")
        }
        let a = self.asMutPtr()
        let b = other.asMutPtr()
        var i: uint = 0
        while i < n {
            unsafe { ptrSwap(a.add(i), b.add(i)) }
            i += 1
        }
    }

    /// Copies elements from one part of the slice to another part of itself, using `memmove`.
    @trackCaller
    public func copyWithin(&mut self, src: Range<uint>, dest: uint) where T: Copy {
        let len = sliceLen(self)
        checkRange(src.start, src.end, len)
        let count = src.end - src.start
        if dest > len || count > len - dest {
            panic("copyWithin: destination range out of bounds")
        }
        let p = self.asMutPtr()
        unsafe { ptrCopy(p.add(src.start) as *const T, p.add(dest), count) }
    }

    /// Rotates the slice in-place such that the first `mid` elements move to the end.
    @trackCaller
    public func rotateLeft(&mut self, mid: uint) {
        let len = sliceLen(self)
        if mid > len {
            panic("rotateLeft: mid ({mid}) > len ({len})")
        }
        if mid == 0 || mid == len {
            return
        }
        (&mut self[..mid]).reverse()
        (&mut self[mid..]).reverse()
        self.reverse()
    }

    /// Rotates the slice in-place such that the last `k` elements move to the front.
    @trackCaller
    public func rotateRight(&mut self, k: uint) {
        let len = sliceLen(self)
        if k > len {
            panic("rotateRight: k ({k}) > len ({len})")
        }
        self.rotateLeft(len - k)
    }

    /// Divides the slice in two at `mid`: `[0, mid)` and `[mid, len)`.
    @trackCaller
    public func splitAt<a>(&a self, mid: uint) -> (&a [T], &a [T]) {
        let len = sliceLen(self)
        if mid > len {
            panicMsg("mid > len")
        }
        unsafe { (fromRawParts(self.asPtr(), mid), fromRawParts(self.asPtr().add(mid), len - mid)) }
    }

    /// Divides one mutable slice into two at `mid`: `[0, mid)` and `[mid, len)`.
    @trackCaller
    public func splitAtMut<a>(&a mut self, mid: uint) -> (&a mut [T], &a mut [T]) {
        let len = sliceLen(self)
        if mid > len {
            panicMsg("mid > len")
        }
        let p = self.asMutPtr()
        unsafe { (fromRawPartsMut(p, mid), fromRawPartsMut(p.add(mid), len - mid)) }
    }

    /// Divides one slice into two at `mid`, returning `None` if `mid > len`.
    public func splitAtChecked<a>(&a self, mid: uint) -> Option<(&a [T], &a [T])> {
        if mid > sliceLen(self) {
            Option.None
        } else {
            Option.Some(self.splitAt(mid))
        }
    }

    /// Divides one mutable slice into two at `mid`, returning `None` if `mid > len`.
    public func splitAtMutChecked<a>(&a mut self, mid: uint) -> Option<(&a mut [T], &a mut [T])> {
        if mid > sliceLen(self) {
            Option.None
        } else {
            Option.Some(self.splitAtMut(mid))
        }
    }

    /// Returns mutable references to many distinct indices at once.
    public func getDisjointMut<a, const N: uint>(&a mut self, indices: [uint; N]) -> Result<[&a mut T; N], GetDisjointMutError> {
        let len = sliceLen(self)
        var i: uint = 0
        while i < N {
            if indices[i] >= len {
                return Result.Err(GetDisjointMutError.IndexOutOfBounds)
            }
            var j: uint = 0
            while j < i {
                if indices[j] == indices[i] {
                    return Result.Err(GetDisjointMutError.OverlappingIndices)
                }
                j += 1
            }
            i += 1
        }
        let base = self.asMutPtr()
        var out: MaybeUninit<[&a mut T; N]> = MaybeUninit.uninit()
        let dst = out.asMutPtr() as *mut &a mut T
        i = 0
        while i < N {
            unsafe {
                let r: &a mut T = &mut *base.add(indices[i])
                ptrWrite(dst.add(i), r)
            }
            i += 1
        }
        Result.Ok(unsafe { out.assumeInit() })
    }

    /// Returns an iterator over all contiguous windows of length `size`.
    @trackCaller
    public func windows<a>(&a self, size: uint) -> Windows<a, T> {
        if size == 0 {
            panicMsg("window size must be non-zero")
        }
        Windows { v: self, size }
    }

    /// Returns an iterator over `chunkSize` elements of the slice at a time.
    @trackCaller
    public func chunks<a>(&a self, chunkSize: uint) -> Chunks<a, T> {
        if chunkSize == 0 {
            panicMsg("chunk size must be non-zero")
        }
        Chunks { v: self, chunkSize }
    }

    /// Returns an iterator over `chunkSize` elements of the slice at a time, mutably.
    @trackCaller
    public func chunksMut<a>(&a mut self, chunkSize: uint) -> ChunksMut<a, T> {
        if chunkSize == 0 {
            panicMsg("chunk size must be non-zero")
        }
        ChunksMut { v: self, chunkSize }
    }

    /// Returns an iterator over `chunkSize` elements of the slice at a time, with a remainder.
    @trackCaller
    public func chunksExact<a>(&a self, chunkSize: uint) -> ChunksExact<a, T> {
        if chunkSize == 0 {
            panicMsg("chunk size must be non-zero")
        }
        let remLen = sliceLen(self) % chunkSize
        let (fst, snd) = self.splitAt(sliceLen(self) - remLen)
        ChunksExact { v: fst, rem: snd, chunkSize }
    }

    /// Returns an iterator over `chunkSize` mutable elements of the slice at a time, with a remainder.
    @trackCaller
    public func chunksExactMut<a>(&a mut self, chunkSize: uint) -> ChunksExactMut<a, T> {
        if chunkSize == 0 {
            panicMsg("chunk size must be non-zero")
        }
        let len = sliceLen(self)
        let remLen = len % chunkSize
        let (fst, snd) = self.splitAtMut(len - remLen)
        ChunksExactMut { v: fst, rem: snd, chunkSize }
    }

    /// Returns an iterator over `chunkSize` elements of the slice at a time, starting from the end.
    @trackCaller
    public func rchunks<a>(&a self, chunkSize: uint) -> RChunks<a, T> {
        if chunkSize == 0 {
            panicMsg("chunk size must be non-zero")
        }
        RChunks { v: self, chunkSize }
    }

    /// Returns an iterator over `chunkSize` mutable elements of the slice at a time, starting from the end.
    @trackCaller
    public func rchunksMut<a>(&a mut self, chunkSize: uint) -> RChunksMut<a, T> {
        if chunkSize == 0 {
            panicMsg("chunk size must be non-zero")
        }
        RChunksMut { v: self, chunkSize }
    }

    /// Returns an iterator over the slice producing non-overlapping runs of elements
    /// using `pred` to separate them.
    public func chunkBy<a, P: for<b> FnMut(&b T, &b T) -> bool>(&a self, pred: P) -> ChunkBy<a, T, P> {
        ChunkBy { slice: self, predicate: pred }
    }

    /// Splits the slice into a slice of `N`-element arrays and a remainder slice.
    @trackCaller
    public func asChunks<a, const N: uint>(&a self) -> (&a [[T; N]], &a [T]) {
        if N == 0 {
            panicMsg("chunk size must be non-zero")
        }
        let len = sliceLen(self)
        let num = len / N
        let split = num * N
        let p = self.asPtr()
        unsafe {
            (fromRawParts(p as *const [T; N], num), fromRawParts(p.add(split), len - split))
        }
    }

    /// Returns an array reference to the first `N` items in the slice, or `None` if `len < N`.
    public func firstChunk<a, const N: uint>(&a self) -> Option<&a [T; N]> {
        if sliceLen(self) < N {
            Option.None
        } else {
            Option.Some(unsafe { &*(self.asPtr() as *const [T; N]) })
        }
    }

    /// Returns an array reference to the last `N` items in the slice, or `None` if `len < N`.
    public func lastChunk<a, const N: uint>(&a self) -> Option<&a [T; N]> {
        let len = sliceLen(self)
        if len < N {
            Option.None
        } else {
            Option.Some(unsafe { &*(self.asPtr().add(len - N) as *const [T; N]) })
        }
    }

    /// Returns an iterator over subslices separated by elements that match `pred`.
    public func split<a, P: for<b> FnMut(&b T) -> bool>(&a self, pred: P) -> Split<a, T, P> {
        Split { v: self, pred, finished: false }
    }

    /// Returns an iterator over subslices separated by elements that match `pred`, starting from the end.
    public func rsplit<a, P: for<b> FnMut(&b T) -> bool>(&a self, pred: P) -> RSplit<a, T, P> {
        RSplit { inner: Split { v: self, pred, finished: false } }
    }

    /// Returns an iterator over subslices separated by elements that match `pred`, limited to `n` items.
    public func splitn<a, P: for<b> FnMut(&b T) -> bool>(&a self, n: uint, pred: P) -> SplitN<a, T, P> {
        SplitN { inner: Split { v: self, pred, finished: false }, count: n }
    }

    /// Reverses the order of elements in the slice, in place.
    public func reverse(&mut self) {
        let n = sliceLen(self)
        var i: uint = 0
        while i < n / 2 {
            self.swap(i, n - 1 - i)
            i += 1
        }
    }

    /// Returns a mutable reference to the element at `index`, or `None` if out of bounds.
    public func getMut<a>(&a mut self, index: uint) -> Option<&a mut T> {
        if index < sliceLen(self) {
            Option.Some(&mut self[index])
        } else {
            Option.None
        }
    }

    /// Sorts the slice in ascending order in place (stable).
    public func sort(&mut self) where T: Ord {
        self.sortBy(func(a: &T, b: &T) -> Ordering { a.cmp(b) })
    }

    /// Sorts the slice with a comparator function in place (stable).
    public func sortBy<F: for<a> FnMut(&a T, &a T) -> Ordering>(&mut self, var compare: F) {
        stableMergeSort(self, &mut compare)
    }

    /// Sorts the slice with a key extraction function in place (stable).
    public func sortByKey<K: Ord, F: for<a> FnMut(&a T) -> K>(&mut self, var f: F) {
        self.sortBy(func(a: &T, b: &T) -> Ordering { f(a).cmp(&f(b)) })
    }

    /// Sorts the slice in ascending order in place, without preserving the order of equal elements.
    public func sortUnstable(&mut self) where T: Ord {
        self.sortUnstableBy(func(a: &T, b: &T) -> Ordering { a.cmp(b) })
    }

    /// Sorts the slice with a key extraction function in place (unstable).
    public func sortUnstableByKey<K: Ord, F: for<a> FnMut(&a T) -> K>(&mut self, var f: F) {
        self.sortUnstableBy(func(a: &T, b: &T) -> Ordering { f(a).cmp(&f(b)) })
    }

    /// Sorts the slice with a comparator function in place (O(n log n) heapsort, unstable).
    public func sortUnstableBy<F: for<a> FnMut(&a T, &a T) -> Ordering>(&mut self, var compare: F) {
        let n = sliceLen(self)
        if n <= 1 {
            return
        }
        // Build max-heap.
        var start = n / 2
        while start > 0 {
            start -= 1
            var root = start
            loop {
                let left = root * 2 + 1
                if left >= n {
                    break
                }
                var largest = root
                if compare(&self[left], &self[largest]) == Ordering.Greater {
                    largest = left
                }
                let right = left + 1
                if right < n && compare(&self[right], &self[largest]) == Ordering.Greater {
                    largest = right
                }
                if largest == root {
                    break
                }
                self.swap(root, largest)
                root = largest
            }
        }
        // Extract max elements one by one.
        var end = n - 1
        while end > 0 {
            self.swap(0, end)
            var root: uint = 0
            loop {
                let left = root * 2 + 1
                if left >= end {
                    break
                }
                var largest = root
                if compare(&self[left], &self[largest]) == Ordering.Greater {
                    largest = left
                }
                let right = left + 1
                if right < end && compare(&self[right], &self[largest]) == Ordering.Greater {
                    largest = right
                }
                if largest == root {
                    break
                }
                self.swap(root, largest)
                root = largest
            }
            end -= 1
        }
    }

    /// Reorders the slice so the element at `index` is in its final sorted position,
    /// returning `(lesser, element, greater)`.
    @trackCaller
    public func selectNthUnstable<a>(&a mut self, index: uint) -> (&a mut [T], &a mut T, &a mut [T]) where T: Ord {
        self.selectNthUnstableBy(index, func(x: &T, y: &T) -> Ordering { x.cmp(y) })
    }

    /// Reorders the slice with a comparator so the element at `index` is in its final sorted position.
    @trackCaller
    public func selectNthUnstableBy<a, F: for<b> FnMut(&b T, &b T) -> Ordering>(&a mut self, index: uint, var compare: F) -> (&a mut [T], &a mut T, &a mut [T]) {
        let len = sliceLen(self)
        if index >= len {
            panic("selectNthUnstable index {index} >= len {len}")
        }
        var lo: uint = 0
        var hi = len - 1
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            self.swap(mid, hi)
            var store = lo
            var i = lo
            while i < hi {
                if compare(&self[i], &self[hi]) == Ordering.Less {
                    self.swap(store, i)
                    store += 1
                }
                i += 1
            }
            self.swap(store, hi)
            if index == store {
                break
            } else if index < store {
                hi = store - 1
            } else {
                lo = store + 1
            }
        }
        let (left, rest) = self.splitAtMut(index)
        let (elem, right) = rest.splitFirstMut().unwrap()
        (left, elem, right)
    }

    /// Binary searches this sorted slice for `x`.
    public func binarySearch(&self, x: &T) -> Result<uint, uint> where T: Ord {
        self.binarySearchBy(func(p: &T) -> Ordering { p.cmp(x) })
    }

    /// Binary searches this sorted slice with a comparator function.
    public func binarySearchBy<F: for<a> FnMut(&a T) -> Ordering>(&self, var f: F) -> Result<uint, uint> {
        var lo: uint = 0
        var hi = sliceLen(self)
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            match f(&self[mid]) {
                Ordering.Equal => return Result.Ok(mid)
                Ordering.Less => { lo = mid + 1 }
                Ordering.Greater => { hi = mid }
            }
        }
        Result.Err(lo)
    }

    /// Binary searches this sorted slice with a key extraction function.
    public func binarySearchByKey<B: Ord, F: for<a> FnMut(&a T) -> B>(&self, b: &B, var f: F) -> Result<uint, uint> {
        self.binarySearchBy(func(k: &T) -> Ordering { f(k).cmp(b) })
    }

    /// Returns the index of the partition point according to the given predicate.
    public func partitionPoint<P: for<a> FnMut(&a T) -> bool>(&self, var pred: P) -> uint {
        var lo: uint = 0
        var hi = sliceLen(self)
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if pred(&self[mid]) {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        lo
    }

    /// Checks if the elements of this slice are sorted.
    public func isSorted(&self) -> bool where T: PartialOrd {
        self.isSortedBy(func(a: &T, b: &T) -> bool { a.le(b) })
    }

    /// Checks if the elements of this slice are sorted using the given comparator function.
    public func isSortedBy<F: for<a> FnMut(&a T, &a T) -> bool>(&self, var compare: F) -> bool {
        let len = sliceLen(self)
        var i: uint = 1
        while i < len {
            if !compare(&self[i - 1], &self[i]) {
                return false
            }
            i += 1
        }
        true
    }

    /// Checks if the elements of this slice are sorted using the given key extraction function.
    public func isSortedByKey<K: PartialOrd, F: for<a> FnMut(&a T) -> K>(&self, var f: F) -> bool {
        let len = sliceLen(self)
        if len <= 1 {
            return true
        }
        var prev = f(&self[0])
        var i: uint = 1
        while i < len {
            let curr = f(&self[i])
            if !prev.le(&curr) {
                return false
            }
            prev = curr
            i += 1
        }
        true
    }
}

/// In-place stable merge sort (insertion sort on short runs, rotation merge on longer ones).
func stableMergeSort<T, F: for<a> FnMut(&a T, &a T) -> Ordering>(s: &mut [T], compare: &mut F) {
    let n = sliceLen(s)
    if n <= 16 {
        var i: uint = 1
        while i < n {
            var j = i
            while j > 0 && (*compare)(&s[j], &s[j - 1]) == Ordering.Less {
                s.swap(j - 1, j)
                j -= 1
            }
            i += 1
        }
        return
    }
    let mid = n / 2
    stableMergeSort(&mut s[..mid], compare)
    stableMergeSort(&mut s[mid..], compare)
    inPlaceMerge(s, mid, compare)
}

func inPlaceMerge<T, F: for<a> FnMut(&a T, &a T) -> Ordering>(s: &mut [T], mid: uint, compare: &mut F) {
    let n = sliceLen(s)
    if mid == 0 || mid == n || (*compare)(&s[mid], &s[mid - 1]) != Ordering.Less {
        return
    }
    if n <= 2 {
        s.swap(0, 1)
        return
    }
    var firstCut: uint = 0
    var secondCut: uint = 0
    if mid >= n - mid {
        firstCut = mid / 2
        // Lower bound of s[firstCut] in s[mid..n].
        var lo = mid
        var hi = n
        while lo < hi {
            let m = lo + (hi - lo) / 2
            if (*compare)(&s[m], &s[firstCut]) == Ordering.Less {
                lo = m + 1
            } else {
                hi = m
            }
        }
        secondCut = lo
    } else {
        secondCut = mid + (n - mid) / 2
        // Upper bound of s[secondCut] in s[0..mid].
        var lo: uint = 0
        var hi = mid
        while lo < hi {
            let m = lo + (hi - lo) / 2
            if (*compare)(&s[secondCut], &s[m]) == Ordering.Less {
                hi = m
            } else {
                lo = m + 1
            }
        }
        firstCut = lo
    }
    (&mut s[firstCut..secondCut]).rotateLeft(mid - firstCut)
    let newMid = firstCut + (secondCut - mid)
    inPlaceMerge(&mut s[..newMid], firstCut, compare)
    inPlaceMerge(&mut s[newMid..], secondCut - newMid, compare)
}

/// `==` on slices compares their lengths, then their elements.
implement<A: PartialEq<B>, B> PartialEq<[B]> for [A] {
    func eq(&self, other: &[B]) -> bool {
        let n = sliceLen(self)
        if n != sliceLen(other) {
            return false
        }
        var i: uint = 0
        while i < n {
            if !self[i].eq(&other[i]) {
                return false
            }
            i += 1
        }
        true
    }
}

// Slicing with a range: `&s[a..b]`, `&mut s[a..]`, `&s[..=b]`, ... (Rust's
// `SliceIndex` impls for ranges). The panics read as Rust's do.

@trackCaller
func sliceStartIndexLenFail(index: uint, len: uint) -> never {
    panic("range start index {index} out of range for slice of length {len}")
}

@trackCaller
func sliceEndIndexLenFail(index: uint, len: uint) -> never {
    panic("range end index {index} out of range for slice of length {len}")
}

@trackCaller
func sliceIndexOrderFail(index: uint, end: uint) -> never {
    panic("slice index starts at {index} but ends at {end}")
}

@trackCaller
func sliceEndIndexOverflowFail() -> never {
    panic("attempted to index slice up to maximum usize")
}

/// Checks `start..end` against a slice of length `len`.
@trackCaller
func checkRange(start: uint, end: uint, len: uint) {
    if start > end {
        sliceIndexOrderFail(start, end)
    }
    if end > len {
        sliceEndIndexLenFail(end, len)
    }
}

/// The end of `..=end`, as an exclusive bound.
@trackCaller
func inclusiveEnd(end: uint) -> uint {
    if end == uint.MAX {
        sliceEndIndexOverflowFail()
    }
    end + 1
}

@trackCaller
func subslice<a, T>(s: &a [T], start: uint, end: uint) -> &a [T] {
    checkRange(start, end, sliceLen(s))
    unsafe { fromRawParts(s.asPtr().add(start), end - start) }
}

@trackCaller
func subsliceMut<a, T>(s: &a mut [T], start: uint, end: uint) -> &a mut [T] {
    checkRange(start, end, sliceLen(s))
    unsafe { fromRawPartsMut(s.asMutPtr().add(start), end - start) }
}

implement<T> Index<Range<uint>> for [T] {
    type Output = [T]
    @trackCaller
    func index(&self, r: Range<uint>) -> &[T] { subslice(self, r.start, r.end) }
}

implement<T> IndexMut<Range<uint>> for [T] {
    @trackCaller
    func indexMut(&mut self, r: Range<uint>) -> &mut [T] { subsliceMut(self, r.start, r.end) }
}

implement<T> Index<RangeFrom<uint>> for [T] {
    type Output = [T]
    @trackCaller
    func index(&self, r: RangeFrom<uint>) -> &[T] {
        let len = sliceLen(self)
        if r.start > len {
            sliceStartIndexLenFail(r.start, len)
        }
        subslice(self, r.start, len)
    }
}

implement<T> IndexMut<RangeFrom<uint>> for [T] {
    @trackCaller
    func indexMut(&mut self, r: RangeFrom<uint>) -> &mut [T] {
        let len = sliceLen(self)
        if r.start > len {
            sliceStartIndexLenFail(r.start, len)
        }
        subsliceMut(self, r.start, len)
    }
}

implement<T> Index<RangeTo<uint>> for [T] {
    type Output = [T]
    @trackCaller
    func index(&self, r: RangeTo<uint>) -> &[T] { subslice(self, 0, r.end) }
}

implement<T> IndexMut<RangeTo<uint>> for [T] {
    @trackCaller
    func indexMut(&mut self, r: RangeTo<uint>) -> &mut [T] { subsliceMut(self, 0, r.end) }
}

implement<T> Index<RangeFull> for [T] {
    type Output = [T]
    func index(&self, r: RangeFull) -> &[T] { self }
}

implement<T> IndexMut<RangeFull> for [T] {
    func indexMut(&mut self, r: RangeFull) -> &mut [T] { self }
}

implement<T> Index<RangeInclusive<uint>> for [T] {
    type Output = [T]
    @trackCaller
    func index(&self, r: RangeInclusive<uint>) -> &[T] { subslice(self, *r.start(), inclusiveEnd(*r.end())) }
}

implement<T> IndexMut<RangeInclusive<uint>> for [T] {
    @trackCaller
    func indexMut(&mut self, r: RangeInclusive<uint>) -> &mut [T] { subsliceMut(self, *r.start(), inclusiveEnd(*r.end())) }
}

implement<T> Index<RangeToInclusive<uint>> for [T] {
    type Output = [T]
    @trackCaller
    func index(&self, r: RangeToInclusive<uint>) -> &[T] { subslice(self, 0, inclusiveEnd(r.end)) }
}

implement<T> IndexMut<RangeToInclusive<uint>> for [T] {
    @trackCaller
    func indexMut(&mut self, r: RangeToInclusive<uint>) -> &mut [T] { subsliceMut(self, 0, inclusiveEnd(r.end)) }
}

implement<T: Eq> Eq for [T] {}

implement<a, T> Default for &a [T] {
    func default() -> &a [T] { &[] }
}

/// Slices compare lexicographically: element by element, then by length.
implement<T: PartialOrd> PartialOrd for [T] {
    func partialCmp(&self, other: &[T]) -> Option<Ordering> {
        let (n, m) = (sliceLen(self), sliceLen(other))
        let shorter = if n < m { n } else { m }
        var i: uint = 0
        while i < shorter {
            match self[i].partialCmp(&other[i]) {
                Option.Some(Ordering.Equal) => {}
                unequal => return unequal
            }
            i += 1
        }
        n.partialCmp(&m)
    }
}

implement<T: Ord> Ord for [T] {
    func cmp(&self, other: &[T]) -> Ordering {
        let (n, m) = (sliceLen(self), sliceLen(other))
        let shorter = if n < m { n } else { m }
        var i: uint = 0
        while i < shorter {
            match self[i].cmp(&other[i]) {
                Ordering.Equal => {}
                unequal => return unequal
            }
            i += 1
        }
        n.cmp(&m)
    }
}

/// A slice hashes its length, then its elements, as `Vec` does.
implement<T: Hash> Hash for [T] {
    func hash<H: Hasher>(&self, state: &mut H) {
        state.writeUint(sliceLen(self))
        var i: uint = 0
        while i < sliceLen(self) {
            self[i].hash(state)
            i += 1
        }
    }
}

implement<T> AsRef<[T]> for [T] {
    func asRef(&self) -> &[T] { self }
}

implement<T> AsMut<[T]> for [T] {
    func asMut(&mut self) -> &mut [T] { self }
}
