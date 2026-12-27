/// A contiguous growable array type (`alloc/vec`, Rust's `alloc::vec`).
package vec

import { From } from "core/convert"
import { Layout } from "core/alloc"
import { alloc, handleAllocError } from "alloc/alloc"
import { Box } from "alloc/boxed"
import { RawVec } from "alloc/raw_vec"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Default } from "core/default"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { Hash, Hasher } from "core/hash"
import { Iterator, IntoIterator, DoubleEndedIterator, ExactSizeIterator, FusedIterator, FromIterator, Extend } from "core/iter"
import { ManuallyDrop, sizeOf, alignOf, needsDrop, isCopy, forget } from "core/mem"
import { Deref, DerefMut, Drop, Index, IndexMut, FnMut, Bound, RangeBounds } from "core/ops"
import { Option } from "core/option"
import { panicMsg } from "core/panicking"
import { read as ptrRead, write as ptrWrite, copy as ptrCopy, copyNonoverlapping, dropInPlace } from "core/ptr"
import { fromRawParts, fromRawPartsMut, Iter as SliceIter, IterMut as SliceIterMut } from "core/slice"
import { KernelArg, PackedArg } from "core/gpu"

/// A contiguous growable array type, written as `Vec<T>`.
public struct Vec<T> {
    buf: RawVec<T>
    len: uint
}

implement<T> Vec<T> {
    /// Constructs a new, empty `Vec<T>` without allocating.
    public func new() -> Vec<T> {
        Vec { buf: RawVec.new(), len: 0 }
    }

    /// Constructs a new, empty `Vec<T>` with at least the specified capacity.
    public func withCapacity(capacity: uint) -> Vec<T> {
        Vec { buf: RawVec.withCapacity(capacity), len: 0 }
    }

    /// Returns the number of elements in the vector.
    @intrinsic("vec_len")
    public func len(&self) -> uint {
        self.len
    }

    /// Returns `true` if the vector contains no elements.
    public func isEmpty(&self) -> bool {
        self.len() == 0
    }

    /// Returns the total number of elements the vector can hold without
    /// reallocating.
    public func capacity(&self) -> uint {
        self.buf.capacity()
    }

    /// Reserves capacity for at least `additional` more elements to be inserted.
    public func reserve(&mut self, additional: uint) {
        let len = self.len
        self.buf.reserve(len, additional)
    }

    /// Returns a raw pointer to the vector's buffer.
    public func asPtr(&self) -> *const T {
        self.buf.ptr() as *const T
    }

    /// Returns an unsafe mutable pointer to the vector's buffer.
    public func asMutPtr(&mut self) -> *mut T {
        self.buf.ptr()
    }

    /// Extracts a slice containing the entire vector.
    public func asSlice(&self) -> &[T] {
        unsafe { fromRawParts(self.asPtr(), self.len) }
    }

    /// Extracts a mutable slice of the entire vector.
    public func asMutSlice(&mut self) -> &mut [T] {
        let len = self.len
        let ptr = self.asMutPtr()
        unsafe { fromRawPartsMut(ptr, len) }
    }

    /// Converts the vector into `Box<[T]>`.
    public func intoBoxedSlice(var self) -> Box<[T]> {
        let len = self.len
        let elemSize = sizeOf<T>()
        if len == 0 || elemSize == 0 {
            let ptr = alignOf<T>() as *mut T
            self.len = 0
            return unsafe { Box.fromRaw(fromRawPartsMut(ptr, len) as *mut [T]) }
        }
        let layout = Layout.array<T>(len).unwrap()
        let raw = unsafe { alloc(layout) }
        if raw.isNull() {
            handleAllocError(layout)
        }
        let dst = raw as *mut T
        unsafe { copyNonoverlapping(self.asPtr(), dst, len) }
        self.len = 0
        unsafe { Box.fromRaw(fromRawPartsMut(dst, len) as *mut [T]) }
    }

    /// Appends an element to the back of the collection.
    @intrinsic("vec_push")
    public func push(&mut self, value: T) {
        let len = self.len
        if len == self.buf.capacity() {
            self.buf.reserve(len, 1)
        }
        unsafe {
            let dst = self.buf.ptr().add(len)
            ptrWrite(dst, value)
        }
        self.len = len + 1
    }

    /// Removes the last element from a vector and returns it, or `None` if it is empty.
    @intrinsic("vec_pop")
    public func pop(&mut self) -> Option<T> {
        if self.len == 0 {
            Option.None
        } else {
            let newLen = self.len - 1
            self.len = newLen
            Option.Some(unsafe { ptrRead(self.buf.ptr().add(newLen) as *const T) })
        }
    }

    /// Clears the vector, removing all values.
    public func clear(&mut self) {
        self.truncate(0)
    }

    /// Shortens the vector, keeping the first `len` elements and dropping the rest.
    public func truncate(&mut self, len: uint) {
        if len >= self.len {
            return
        }
        let oldLen = self.len
        self.len = len
        if needsDrop<T>() {
            var i = len
            let base = self.buf.ptr()
            while i < oldLen {
                unsafe { dropInPlace(base.add(i)) }
                i += 1
            }
        }
    }

    /// Inserts an element at position `index` within the vector, shifting all
    /// elements after it to the right.
    @trackCaller
    public func insert(&mut self, index: uint, element: T) {
        let len = self.len
        if index > len {
            panic("insertion index (is {index}) should be <= len (is {len})")
        }
        if len == self.buf.capacity() {
            self.buf.reserve(len, 1)
        }
        unsafe {
            let p = self.buf.ptr().add(index)
            if index < len {
                ptrCopy(p as *const T, p.add(1), len - index)
            }
            ptrWrite(p, element)
        }
        self.len = len + 1
    }

    /// Removes and returns the element at position `index` within the vector,
    /// shifting all elements after it to the left.
    @trackCaller
    public func remove(&mut self, index: uint) -> T {
        let len = self.len
        if index >= len {
            panic("removal index (is {index}) should be < len (is {len})")
        }
        unsafe {
            let p = self.buf.ptr().add(index)
            let ret = ptrRead(p as *const T)
            if index + 1 < len {
                ptrCopy(p.add(1) as *const T, p, len - index - 1)
            }
            self.len = len - 1
            ret
        }
    }

    /// Removes an element from the vector and returns it, replacing it with the
    /// last element of the vector in O(1) time.
    @trackCaller
    public func swapRemove(&mut self, index: uint) -> T {
        let len = self.len
        if index >= len {
            panic("swapRemove index (is {index}) should be < len (is {len})")
        }
        unsafe {
            let base = self.buf.ptr()
            let lastIdx = len - 1
            let ret = ptrRead(base.add(index) as *const T)
            if index != lastIdx {
                ptrWrite(base.add(index), ptrRead(base.add(lastIdx) as *const T))
            }
            self.len = lastIdx
            ret
        }
    }

    /// Clones and appends all elements in a slice to the `Vec`.
    public func extendFromSlice(&mut self, other: &[T]) where T: Clone {
        let n = other.len()
        if n == 0 {
            return
        }
        self.reserve(n)
        if isCopy<T>() {
            // `Copy` clones are bitwise copies: one `memcpy`.
            unsafe {
                copyNonoverlapping(other.asPtr(), self.buf.ptr().add(self.len), n)
            }
            self.len += n
            return
        }
        var i: uint = 0
        while i < n {
            self.push(other[i].clone())
            i += 1
        }
    }

    /// Resizes the vector to `newLen` elements: truncates, or appends clones
    /// of `value`.
    public func resize(&mut self, newLen: uint, value: T) where T: Clone {
        if newLen <= self.len {
            self.truncate(newLen)
            return
        }
        self.reserve(newLen - self.len)
        while self.len + 1 < newLen {
            self.push(value.clone())
        }
        self.push(value)
    }

    /// Returns an iterator over the elements of the vector.
    public func iter<a>(&a self) -> SliceIter<a, T> {
        self.asSlice().iter()
    }

    /// Returns an iterator that allows modifying each value.
    public func iterMut<a>(&a mut self) -> SliceIterMut<a, T> {
        self.asMutSlice().iterMut()
    }

    /// Sets the length of the vector directly.
    public unsafe func setLen(&mut self, newLen: uint) {
        self.len = newLen
    }

    /// Splits the collection into two at the given index.
    ///
    /// Returns a newly allocated vector containing the elements in `[at, len)`.
    /// After the call, the original vector will be left containing `[0, at)`.
    @trackCaller
    public func splitOff(&mut self, at: uint) -> Vec<T> {
        let len = self.len
        if at > len {
            panic("`at` split index (is {at}) should be <= len (is {len})")
        }
        let otherLen = len - at
        var other: Vec<T> = Vec.withCapacity(otherLen)
        if otherLen > 0 {
            unsafe {
                copyNonoverlapping(self.buf.ptr().add(at) as *const T, other.asMutPtr(), otherLen)
                other.setLen(otherLen)
            }
        }
        self.len = at
        other
    }

    /// Retains only the elements specified by the predicate.
    public func retain<F: for<a> FnMut(&a T) -> bool>(&mut self, var f: F) {
        self.retainMut(func(x: &mut T) -> bool { f(&*x) })
    }

    /// Retains only the elements specified by the predicate, passing a mutable reference.
    public func retainMut<F: for<a> FnMut(&a mut T) -> bool>(&mut self, var f: F) {
        let len = self.len
        let base = self.buf.ptr()
        var readIdx: uint = 0
        var writeIdx: uint = 0
        while readIdx < len {
            let keep = f(unsafe { &mut *base.add(readIdx) })
            if keep {
                if writeIdx != readIdx {
                    unsafe {
                        let val = ptrRead(base.add(readIdx) as *const T)
                        ptrWrite(base.add(writeIdx), val)
                    }
                }
                writeIdx += 1
            } else {
                unsafe { dropInPlace(base.add(readIdx)) }
            }
            readIdx += 1
        }
        self.len = writeIdx
    }

    /// Removes consecutive repeated elements in the vector according to `PartialEq`.
    public func dedup(&mut self) where T: PartialEq {
        self.dedupBy(func(a: &mut T, b: &mut T) -> bool { PartialEq.eq(&*a, &*b) })
    }

    /// Removes all but the first of consecutive elements in the vector that resolve to the same key.
    public func dedupByKey<K: PartialEq, F: for<a> FnMut(&a mut T) -> K>(&mut self, var key: F) {
        self.dedupBy(func(a: &mut T, b: &mut T) -> bool { key(a).eq(&key(b)) })
    }

    /// Removes all but the first of consecutive elements in the vector satisfying `sameBucket`.
    /// Note: as in Rust, `sameBucket` receives `(candidate, kept)` where `candidate` is later in the vector.
    public func dedupBy<F: for<a> FnMut(&a mut T, &a mut T) -> bool>(&mut self, var sameBucket: F) {
        let len = self.len
        if len <= 1 {
            return
        }
        let base = self.buf.ptr()
        var writeIdx: uint = 1
        var readIdx: uint = 1
        while readIdx < len {
            let dup = unsafe {
                let kept = &mut *base.add(writeIdx - 1)
                let cand = &mut *base.add(readIdx)
                sameBucket(cand, kept)
            }
            if dup {
                unsafe { dropInPlace(base.add(readIdx)) }
            } else {
                if writeIdx != readIdx {
                    unsafe {
                        let val = ptrRead(base.add(readIdx) as *const T)
                        ptrWrite(base.add(writeIdx), val)
                    }
                }
                writeIdx += 1
            }
            readIdx += 1
        }
        self.len = writeIdx
    }

    /// Removes the specified range from the vector in bulk, returning all removed elements as an iterator.
    @trackCaller
    public func drain<a, R: RangeBounds<uint>>(&a mut self, range: R) -> Drain<a, T> {
        let len = self.len
        let start: uint = match range.startBound() {
            Bound.Included(n) => *n
            Bound.Excluded(n) => (*n).checkedAdd(1).expect("attempted to index slice from after maximum usize")
            Bound.Unbounded => 0
        }
        let end: uint = match range.endBound() {
            Bound.Included(n) => (*n).checkedAdd(1).expect("attempted to index slice up to maximum usize")
            Bound.Excluded(n) => *n
            Bound.Unbounded => len
        }
        if start > end {
            panic("slice index starts at {start} but ends at {end}")
        }
        if end > len {
            panic("range end index {end} out of range for slice of length {len}")
        }
        // Set len to `start` for leak-safety; Drain.drop restores the tail.
        self.len = start
        Drain {
            vec: self,
            tailStart: end,
            tailLen: len - end,
            pos: start,
            end: end
        }
    }
}

/// A draining iterator for `Vec<T>`.
public struct Drain<a, T> {
    vec: &a mut Vec<T>
    tailStart: uint
    tailLen: uint
    pos: uint
    end: uint
}

implement<a, T> Iterator for Drain<a, T> {
    type Item = T

    func next(&mut self) -> Option<T> {
        if self.pos < self.end {
            let i = self.pos
            self.pos = i + 1
            Option.Some(unsafe { ptrRead(self.vec.buf.ptr().add(i) as *const T) })
        } else {
            Option.None
        }
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        let rem = self.end - self.pos
        (rem, Option.Some(rem))
    }
}

implement<a, T> DoubleEndedIterator for Drain<a, T> {
    func nextBack(&mut self) -> Option<T> {
        if self.pos < self.end {
            let i = self.end - 1
            self.end = i
            Option.Some(unsafe { ptrRead(self.vec.buf.ptr().add(i) as *const T) })
        } else {
            Option.None
        }
    }
}

implement<a, T> ExactSizeIterator for Drain<a, T> {
    func len(&self) -> uint {
        self.end - self.pos
    }
}

implement<a, T> FusedIterator for Drain<a, T> {}

implement<a, T> Drop for Drain<a, T> {
    func drop(&mut self) {
        let base = self.vec.buf.ptr()
        if needsDrop<T>() {
            var i = self.pos
            while i < self.end {
                unsafe { dropInPlace(base.add(i)) }
                i += 1
            }
        }
        let start = self.vec.len
        if self.tailLen > 0 && self.tailStart != start {
            unsafe {
                ptrCopy(base.add(self.tailStart) as *const T, base.add(start), self.tailLen)
            }
        }
        self.vec.len = start + self.tailLen
    }
}

implement<T> Deref for Vec<T> {
    type Target = [T]

    func deref(&self) -> &[T] {
        self.asSlice()
    }
}

implement<T> DerefMut for Vec<T> {
    func derefMut(&mut self) -> &mut [T] {
        self.asMutSlice()
    }
}

implement<a, T> KernelArg<&a [T]> for &a Vec<T> {
    func packArg(&self) -> PackedArg {
        PackedArg.hostSlice((*self).asPtr() as *const uint8, (*self).len(), sizeOf<T>(), false)
    }
}

implement<a, T> KernelArg<&a mut [T]> for &a mut Vec<T> {
    func packArg(&self) -> PackedArg {
        PackedArg.hostSlice((*self).asPtr() as *const uint8, (*self).len(), sizeOf<T>(), true)
    }
}

implement<T> Index<uint> for Vec<T> {
    type Output = T

    @trackCaller
    @intrinsic("vec_index")
    func index(&self, index: uint) -> &T {
        if index >= self.len {
            panic("index out of bounds: the len is {} but the index is {}", self.len, index)
        }
        unsafe { &*self.buf.ptr().add(index) }
    }
}

implement<T> IndexMut<uint> for Vec<T> {
    @trackCaller
    @intrinsic("vec_index_mut")
    func indexMut(&mut self, index: uint) -> &mut T {
        if index >= self.len {
            panic("index out of bounds: the len is {} but the index is {}", self.len, index)
        }
        unsafe { &mut *self.buf.ptr().add(index) }
    }
}

implement<T> Drop for Vec<T> {
    func drop(&mut self) {
        if needsDrop<T>() {
            let len = self.len
            let base = self.buf.ptr()
            var i: uint = 0
            while i < len {
                unsafe { dropInPlace(base.add(i)) }
                i += 1
            }
        }
    }
}

implement<T> Default for Vec<T> {
    func default() -> Vec<T> {
        Vec.new()
    }
}

implement<T: Clone> Clone for Vec<T> {
    func clone(&self) -> Vec<T> {
        let n = self.len
        var out: Vec<T> = Vec.withCapacity(n)
        if isCopy<T>() {
            unsafe {
                copyNonoverlapping(self.asPtr(), out.buf.ptr(), n)
            }
            out.len = n
            return out
        }
        var i: uint = 0
        while i < n {
            out.push(self[i].clone())
            i += 1
        }
        out
    }
}

implement<T: PartialEq<U>, U> PartialEq<Vec<U>> for Vec<T> {
    func eq(&self, other: &Vec<U>) -> bool {
        let a = self.asSlice()
        let b = other.asSlice()
        a.eq(b)
    }
}

implement<T: Eq> Eq for Vec<T> {}

implement<T: PartialOrd> PartialOrd for Vec<T> {
    func partialCmp(&self, other: &Vec<T>) -> Option<Ordering> { self.asSlice().partialCmp(other.asSlice()) }
}

implement<T: Ord> Ord for Vec<T> {
    func cmp(&self, other: &Vec<T>) -> Ordering { self.asSlice().cmp(other.asSlice()) }
}

implement<T: Hash> Hash for Vec<T> {
    func hash<H: Hasher>(&self, state: &mut H) {
        state.writeUint(self.len)
        var i: uint = 0
        while i < self.len {
            self[i].hash(state)
            i += 1
        }
    }
}

implement<T: Debug> Debug for Vec<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Debug.fmt(self.asSlice(), f)?
    }
}

/// An iterator that moves out of a vector.
public struct IntoIter<T> {
    buf: RawVec<T>
    pos: uint
    end: uint
}

implement<T> Iterator for IntoIter<T> {
    type Item = T

    func next(&mut self) -> Option<T> {
        if self.pos < self.end {
            let i = self.pos
            self.pos = i + 1
            Option.Some(unsafe { ptrRead(self.buf.ptr().add(i) as *const T) })
        } else {
            Option.None
        }
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        let rem = self.end - self.pos
        (rem, Option.Some(rem))
    }
}

implement<T> DoubleEndedIterator for IntoIter<T> {
    func nextBack(&mut self) -> Option<T> {
        if self.pos < self.end {
            let i = self.end - 1
            self.end = i
            Option.Some(unsafe { ptrRead(self.buf.ptr().add(i) as *const T) })
        } else {
            Option.None
        }
    }
}

implement<T> ExactSizeIterator for IntoIter<T> {
    func len(&self) -> uint {
        self.end - self.pos
    }
}

implement<T> Drop for IntoIter<T> {
    func drop(&mut self) {
        if needsDrop<T>() {
            let base = self.buf.ptr()
            var i = self.pos
            while i < self.end {
                unsafe { dropInPlace(base.add(i)) }
                i += 1
            }
        }
    }
}

implement<T> IntoIterator for Vec<T> {
    type Item = T
    type IntoIter = IntoIter<T>

    func intoIter(self) -> IntoIter<T> {
        let md = ManuallyDrop.new(self)
        let len = md.len
        let buf = unsafe { ptrRead(&md.buf as *const RawVec<T>) }
        IntoIter { buf, pos: 0, end: len }
    }
}

implement<a, T> IntoIterator for &a Vec<T> {
    type Item = &a T
    type IntoIter = SliceIter<a, T>

    func intoIter(self) -> SliceIter<a, T> {
        self.asSlice().iter()
    }
}

implement<a, T> IntoIterator for &a mut Vec<T> {
    type Item = &a mut T
    type IntoIter = SliceIterMut<a, T>

    func intoIter(self) -> SliceIterMut<a, T> {
        self.asMutSlice().iterMut()
    }
}

/// Builds an empty `Vec<T>` for `vec[]`.
@lang("vecNew")
public func vecNew<T>() -> Vec<T> {
    Vec.new()
}

/// Builds a `Vec<T>` from an array literal for `vec[a, b, c]`.
@lang("vecFromArray")
public func vecFromArray<T, const N: uint>(items: [T; N]) -> Vec<T> {
    let md = ManuallyDrop.new(items)
    var v: Vec<T> = Vec.withCapacity(N)
    if N > 0 {
        if sizeOf<T>() > 0 {
            let slice: &[T] = &*md
            let src = slice.asPtr()
            unsafe { copyNonoverlapping(src, v.asMutPtr(), N) }
        }
        unsafe { v.setLen(N) }
    }
    v
}

/// Builds a `Vec<T>` of `n` copies of `elem` for `vec[elem; n]`.
@lang("vecFromElem")
public func vecFromElem<T: Clone>(elem: T, n: uint) -> Vec<T> {
    var v: Vec<T> = Vec.withCapacity(n)
    if n > 0 && isCopy<T>() {
        // Write one element, then double the filled prefix with `memcpy`.
        unsafe {
            let p = v.buf.ptr()
            ptrWrite(p, elem)
            var filled: uint = 1
            while filled < n {
                let take = if filled < n - filled { filled } else { n - filled }
                copyNonoverlapping(p as *const T, p.add(filled), take)
                filled += take
            }
        }
        v.len = n
        return v
    }
    if n > 0 {
        var i: uint = 0
        while i + 1 < n {
            v.push(elem.clone())
            i += 1
        }
        v.push(elem)
    }
    v
}

implement<T> FromIterator<T> for Vec<T> {
    func fromIter<I: IntoIterator<Item = T>>(iter: I) -> Vec<T>
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = T>
    {
        var v: Vec<T> = Vec.new()
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(x) => v.push(x)
                Option.None => break
            }
        }
        v
    }
}

implement<T> Extend<T> for Vec<T> {
    func extend<I: IntoIterator<Item = T>>(&mut self, iter: I)
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = T>
    {
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(x) => self.push(x)
                Option.None => break
            }
        }
    }
}

implement<a, T: Clone> From<&a [T]> for Vec<T> {
    func from(items: &a [T]) -> Vec<T> { items.toVec() }
}

implement<T, const N: uint> From<[T; N]> for Vec<T> {
    func from(items: [T; N]) -> Vec<T> { items.intoIter().collect() }
}

implement<T: PartialEq<U>, U, const N: uint> PartialEq<[U; N]> for Vec<T> {
    func eq(&self, other: &[U; N]) -> bool { self[..] == other[..] }
}

implement<a, T: PartialEq<U>, U, const N: uint> PartialEq<&a [U; N]> for Vec<T> {
    func eq(&self, other: &&a [U; N]) -> bool { self[..] == other[..] }
}

implement<T: PartialEq<U>, U> PartialEq<[U]> for Vec<T> {
    func eq(&self, other: &[U]) -> bool { self[..] == *other }
}

implement<a, T: PartialEq<U>, U> PartialEq<&a [U]> for Vec<T> {
    func eq(&self, other: &&a [U]) -> bool { self[..] == **other }
}

implement<T: PartialEq<U>, U> PartialEq<Vec<U>> for [T] {
    func eq(&self, other: &Vec<U>) -> bool { *self == other[..] }
}

implement<a, T: PartialEq<U>, U> PartialEq<Vec<U>> for &a [T] {
    func eq(&self, other: &Vec<U>) -> bool { **self == other[..] }
}
