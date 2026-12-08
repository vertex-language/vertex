//! A contiguous growable array type (`alloc/vec`, Rust's `alloc::vec`).

package vec

import { RawVec } from "alloc/raw_vec"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Default } from "core/default"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { Hash, Hasher } from "core/hash"
import { Iterator, IntoIterator, DoubleEndedIterator, ExactSizeIterator, FromIterator } from "core/iter"
import { ManuallyDrop, sizeOf, alignOf, needsDrop, forget } from "core/mem"
import { Deref, DerefMut, Drop, Index, IndexMut } from "core/ops"
import { Option } from "core/option"
import { panicMsg } from "core/panicking"
import { read as ptrRead, write as ptrWrite, copy as ptrCopy, copyNonoverlapping, dropInPlace } from "core/ptr"
import { fromRawParts, fromRawPartsMut, Iter as SliceIter, IterMut as SliceIterMut } from "core/slice"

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
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeChar('[')?
        var i: uint = 0
        while i < self.len {
            if i > 0 {
                f.writeStr(", ")?
            }
            Debug.fmt(&self[i], f)?
            i += 1
        }
        f.writeChar(']')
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
