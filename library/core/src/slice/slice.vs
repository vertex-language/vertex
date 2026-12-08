//! Utilities for the slice primitive type `[T]` (`core/slice`).

package slice

import { Option } from "core/option"
import { Result } from "core/result"
import { Iterator, IntoIterator, ExactSizeIterator, DoubleEndedIterator, FusedIterator } from "core/iter"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { AsRef, AsMut } from "core/convert"
import { FnMut, Index, IndexMut, Range, RangeFrom, RangeTo, RangeFull, RangeInclusive, RangeToInclusive } from "core/ops"
import { sliceLen, sizeOf } from "core/intrinsics"
import { swap as ptrSwap, copyNonoverlapping } from "core/ptr"
import { Copy } from "core/marker"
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

    /// Returns the last element, or `None` if the slice is empty.
    public func last<a>(&a self) -> Option<&a T> {
        last(self)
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

    /// Divides the slice in two at `mid`: `[0, mid)` and `[mid, len)`.
    @trackCaller
    public func splitAt<a>(&a self, mid: uint) -> (&a [T], &a [T]) {
        let len = sliceLen(self)
        if mid > len {
            panicMsg("mid > len")
        }
        unsafe { (fromRawParts(self.asPtr(), mid), fromRawParts(self.asPtr().add(mid), len - mid)) }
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

    /// Sorts the slice in ascending order in place.
    public func sort(&mut self) where T: Ord {
        self.sortBy(func(a: &T, b: &T) -> Ordering { a.cmp(b) })
    }

    /// Sorts the slice with a comparator function in place (O(n log n) heapsort).
    public func sortBy<F: for<a> FnMut(&a T, &a T) -> Ordering>(&mut self, var compare: F) {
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

    /// Binary searches this sorted slice for `x`.
    public func binarySearch(&self, x: &T) -> Result<uint, uint> where T: Ord {
        var lo: uint = 0
        var hi = sliceLen(self)
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            match self[mid].cmp(x) {
                Ordering.Equal => return Result.Ok(mid)
                Ordering.Less => { lo = mid + 1 }
                Ordering.Greater => { hi = mid }
            }
        }
        Result.Err(lo)
    }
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
