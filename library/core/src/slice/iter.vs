// Slice view and splitting iterators (`core/slice`).

package slice

import { Option } from "core/option"
import { Clone } from "core/clone"
import { Copy } from "core/marker"
import { PartialEq, Eq } from "core/cmp"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { Error } from "core/error"
import { Iterator, DoubleEndedIterator, ExactSizeIterator, FusedIterator } from "core/iter"
import { FnMut } from "core/ops"
import { sliceLen } from "core/intrinsics"
import { replace } from "core/mem"

/// The error returned by `slice.getDisjointMut`.
public enum GetDisjointMutError {
    /// An index provided was out of bounds for the slice.
    IndexOutOfBounds
    /// Two indices provided were overlapping.
    OverlappingIndices
}

implement Copy for GetDisjointMutError {}

implement Clone for GetDisjointMutError {
    func clone(&self) -> GetDisjointMutError { *self }
}

implement PartialEq for GetDisjointMutError {
    func eq(&self, other: &GetDisjointMutError) -> bool {
        match (self, other) {
            (GetDisjointMutError.IndexOutOfBounds, GetDisjointMutError.IndexOutOfBounds) => true
            (GetDisjointMutError.OverlappingIndices, GetDisjointMutError.OverlappingIndices) => true
            _ => false
        }
    }
}

implement Eq for GetDisjointMutError {}

implement Debug for GetDisjointMutError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match self {
            GetDisjointMutError.IndexOutOfBounds => f.writeStr("IndexOutOfBounds")?
            GetDisjointMutError.OverlappingIndices => f.writeStr("OverlappingIndices")?
        }
    }
}

implement Display for GetDisjointMutError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match self {
            GetDisjointMutError.IndexOutOfBounds => f.writeStr("an index is out of bounds")?
            GetDisjointMutError.OverlappingIndices => f.writeStr("two indices are overlapping")?
        }
    }
}

implement Error for GetDisjointMutError {}

/// An iterator over overlapping subslices of length `size`.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Windows<a, T> {
    internal v: &a [T]
    internal size: uint
}

implement<a, T> Clone for Windows<a, T> {
    func clone(&self) -> Windows<a, T> { Windows { v: self.v, size: self.size } }
}

implement<a, T> Iterator for Windows<a, T> {
    type Item = &a [T]

    func next(&mut self) -> Option<&a [T]> {
        let len = sliceLen(self.v)
        if self.size > len {
            return Option.None
        }
        let ret = &self.v[..self.size]
        self.v = &self.v[1..]
        Option.Some(ret)
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        let n = self.len()
        (n, Option.Some(n))
    }
}

implement<a, T> DoubleEndedIterator for Windows<a, T> {
    func nextBack(&mut self) -> Option<&a [T]> {
        let len = sliceLen(self.v)
        if self.size > len {
            return Option.None
        }
        let ret = &self.v[len - self.size..]
        self.v = &self.v[..len - 1]
        Option.Some(ret)
    }
}

implement<a, T> ExactSizeIterator for Windows<a, T> {
    func len(&self) -> uint {
        let len = sliceLen(self.v)
        if self.size > len { 0 } else { len - self.size + 1 }
    }
}

implement<a, T> FusedIterator for Windows<a, T> {}

/// An iterator over a slice in (non-overlapping) chunks (`chunkSize` elements at a time).
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Chunks<a, T> {
    internal v: &a [T]
    internal chunkSize: uint
}

implement<a, T> Clone for Chunks<a, T> {
    func clone(&self) -> Chunks<a, T> { Chunks { v: self.v, chunkSize: self.chunkSize } }
}

implement<a, T> Iterator for Chunks<a, T> {
    type Item = &a [T]

    func next(&mut self) -> Option<&a [T]> {
        let len = sliceLen(self.v)
        if len == 0 {
            return Option.None
        }
        let sz = if self.chunkSize < len { self.chunkSize } else { len }
        let (fst, snd) = self.v.splitAt(sz)
        self.v = snd
        Option.Some(fst)
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        let n = self.len()
        (n, Option.Some(n))
    }
}

implement<a, T> DoubleEndedIterator for Chunks<a, T> {
    func nextBack(&mut self) -> Option<&a [T]> {
        let len = sliceLen(self.v)
        if len == 0 {
            return Option.None
        }
        let rem = len % self.chunkSize
        let sz = if rem == 0 { self.chunkSize } else { rem }
        let (fst, snd) = self.v.splitAt(len - sz)
        self.v = fst
        Option.Some(snd)
    }
}

implement<a, T> ExactSizeIterator for Chunks<a, T> {
    func len(&self) -> uint {
        let len = sliceLen(self.v)
        if len == 0 { 0 } else { (len - 1) / self.chunkSize + 1 }
    }
}

implement<a, T> FusedIterator for Chunks<a, T> {}

/// An iterator over a mutable slice in (non-overlapping) chunks.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct ChunksMut<a, T> {
    internal v: &a mut [T]
    internal chunkSize: uint
}

implement<a, T> Iterator for ChunksMut<a, T> {
    type Item = &a mut [T]

    func next(&mut self) -> Option<&a mut [T]> {
        let len = sliceLen(self.v)
        if len == 0 {
            return Option.None
        }
        let sz = if self.chunkSize < len { self.chunkSize } else { len }
        let empty = unsafe { fromRawPartsMut(self.v.asMutPtr(), 0) }
        let tmp = replace(&mut self.v, empty)
        let (fst, snd) = tmp.splitAtMut(sz)
        self.v = snd
        Option.Some(fst)
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        let n = self.len()
        (n, Option.Some(n))
    }
}

implement<a, T> DoubleEndedIterator for ChunksMut<a, T> {
    func nextBack(&mut self) -> Option<&a mut [T]> {
        let len = sliceLen(self.v)
        if len == 0 {
            return Option.None
        }
        let rem = len % self.chunkSize
        let sz = if rem == 0 { self.chunkSize } else { rem }
        let empty = unsafe { fromRawPartsMut(self.v.asMutPtr(), 0) }
        let tmp = replace(&mut self.v, empty)
        let (fst, snd) = tmp.splitAtMut(len - sz)
        self.v = fst
        Option.Some(snd)
    }
}

implement<a, T> ExactSizeIterator for ChunksMut<a, T> {
    func len(&self) -> uint {
        let len = sliceLen(self.v)
        if len == 0 { 0 } else { (len - 1) / self.chunkSize + 1 }
    }
}

implement<a, T> FusedIterator for ChunksMut<a, T> {}

/// An iterator over a slice in exact-sized non-overlapping chunks, plus a remainder.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct ChunksExact<a, T> {
    internal v: &a [T]
    internal rem: &a [T]
    internal chunkSize: uint
}

implement<a, T> ChunksExact<a, T> {
    /// Returns the remainder of the original slice that is not going to be returned by the iterator.
    public func remainder(&self) -> &a [T] {
        self.rem
    }
}

implement<a, T> Clone for ChunksExact<a, T> {
    func clone(&self) -> ChunksExact<a, T> {
        ChunksExact { v: self.v, rem: self.rem, chunkSize: self.chunkSize }
    }
}

implement<a, T> Iterator for ChunksExact<a, T> {
    type Item = &a [T]

    func next(&mut self) -> Option<&a [T]> {
        if sliceLen(self.v) < self.chunkSize {
            return Option.None
        }
        let (fst, snd) = self.v.splitAt(self.chunkSize)
        self.v = snd
        Option.Some(fst)
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        let n = self.len()
        (n, Option.Some(n))
    }
}

implement<a, T> DoubleEndedIterator for ChunksExact<a, T> {
    func nextBack(&mut self) -> Option<&a [T]> {
        let len = sliceLen(self.v)
        if len < self.chunkSize {
            return Option.None
        }
        let (fst, snd) = self.v.splitAt(len - self.chunkSize)
        self.v = fst
        Option.Some(snd)
    }
}

implement<a, T> ExactSizeIterator for ChunksExact<a, T> {
    func len(&self) -> uint {
        sliceLen(self.v) / self.chunkSize
    }
}

implement<a, T> FusedIterator for ChunksExact<a, T> {}

/// An iterator over a mutable slice in exact-sized non-overlapping chunks, plus a remainder.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct ChunksExactMut<a, T> {
    internal v: &a mut [T]
    internal rem: &a mut [T]
    internal chunkSize: uint
}

implement<a, T> ChunksExactMut<a, T> {
    /// Returns the remainder of the original slice that is not going to be returned by the iterator.
    public func intoRemainder(self) -> &a mut [T] {
        self.rem
    }
}

implement<a, T> Iterator for ChunksExactMut<a, T> {
    type Item = &a mut [T]

    func next(&mut self) -> Option<&a mut [T]> {
        if sliceLen(self.v) < self.chunkSize {
            return Option.None
        }
        let empty = unsafe { fromRawPartsMut(self.v.asMutPtr(), 0) }
        let tmp = replace(&mut self.v, empty)
        let (fst, snd) = tmp.splitAtMut(self.chunkSize)
        self.v = snd
        Option.Some(fst)
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        let n = self.len()
        (n, Option.Some(n))
    }
}

implement<a, T> DoubleEndedIterator for ChunksExactMut<a, T> {
    func nextBack(&mut self) -> Option<&a mut [T]> {
        let len = sliceLen(self.v)
        if len < self.chunkSize {
            return Option.None
        }
        let empty = unsafe { fromRawPartsMut(self.v.asMutPtr(), 0) }
        let tmp = replace(&mut self.v, empty)
        let (fst, snd) = tmp.splitAtMut(len - self.chunkSize)
        self.v = fst
        Option.Some(snd)
    }
}

implement<a, T> ExactSizeIterator for ChunksExactMut<a, T> {
    func len(&self) -> uint {
        sliceLen(self.v) / self.chunkSize
    }
}

implement<a, T> FusedIterator for ChunksExactMut<a, T> {}

/// An iterator over a slice in non-overlapping chunks starting at the end.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct RChunks<a, T> {
    internal v: &a [T]
    internal chunkSize: uint
}

implement<a, T> Clone for RChunks<a, T> {
    func clone(&self) -> RChunks<a, T> { RChunks { v: self.v, chunkSize: self.chunkSize } }
}

implement<a, T> Iterator for RChunks<a, T> {
    type Item = &a [T]

    func next(&mut self) -> Option<&a [T]> {
        let len = sliceLen(self.v)
        if len == 0 {
            return Option.None
        }
        let sz = if self.chunkSize < len { self.chunkSize } else { len }
        let (fst, snd) = self.v.splitAt(len - sz)
        self.v = fst
        Option.Some(snd)
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        let n = self.len()
        (n, Option.Some(n))
    }
}

implement<a, T> DoubleEndedIterator for RChunks<a, T> {
    func nextBack(&mut self) -> Option<&a [T]> {
        let len = sliceLen(self.v)
        if len == 0 {
            return Option.None
        }
        let rem = len % self.chunkSize
        let sz = if rem == 0 { self.chunkSize } else { rem }
        let (fst, snd) = self.v.splitAt(sz)
        self.v = snd
        Option.Some(fst)
    }
}

implement<a, T> ExactSizeIterator for RChunks<a, T> {
    func len(&self) -> uint {
        let len = sliceLen(self.v)
        if len == 0 { 0 } else { (len - 1) / self.chunkSize + 1 }
    }
}

implement<a, T> FusedIterator for RChunks<a, T> {}

/// An iterator over a mutable slice in non-overlapping chunks starting at the end.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct RChunksMut<a, T> {
    internal v: &a mut [T]
    internal chunkSize: uint
}

implement<a, T> Iterator for RChunksMut<a, T> {
    type Item = &a mut [T]

    func next(&mut self) -> Option<&a mut [T]> {
        let len = sliceLen(self.v)
        if len == 0 {
            return Option.None
        }
        let sz = if self.chunkSize < len { self.chunkSize } else { len }
        let empty = unsafe { fromRawPartsMut(self.v.asMutPtr(), 0) }
        let tmp = replace(&mut self.v, empty)
        let (fst, snd) = tmp.splitAtMut(len - sz)
        self.v = fst
        Option.Some(snd)
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        let n = self.len()
        (n, Option.Some(n))
    }
}

implement<a, T> DoubleEndedIterator for RChunksMut<a, T> {
    func nextBack(&mut self) -> Option<&a mut [T]> {
        let len = sliceLen(self.v)
        if len == 0 {
            return Option.None
        }
        let rem = len % self.chunkSize
        let sz = if rem == 0 { self.chunkSize } else { rem }
        let empty = unsafe { fromRawPartsMut(self.v.asMutPtr(), 0) }
        let tmp = replace(&mut self.v, empty)
        let (fst, snd) = tmp.splitAtMut(sz)
        self.v = snd
        Option.Some(fst)
    }
}

implement<a, T> ExactSizeIterator for RChunksMut<a, T> {
    func len(&self) -> uint {
        let len = sliceLen(self.v)
        if len == 0 { 0 } else { (len - 1) / self.chunkSize + 1 }
    }
}

implement<a, T> FusedIterator for RChunksMut<a, T> {}

/// An iterator over a slice in non-overlapping runs separated by a predicate.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct ChunkBy<a, T, P> {
    internal slice: &a [T]
    internal predicate: P
}

implement<a, T, P: for<b> FnMut(&b T, &b T) -> bool> Iterator for ChunkBy<a, T, P> {
    type Item = &a [T]

    func next(&mut self) -> Option<&a [T]> {
        let len = sliceLen(self.slice)
        if len == 0 {
            return Option.None
        }
        var end: uint = 1
        while end < len && (self.predicate)(&self.slice[end - 1], &self.slice[end]) {
            end += 1
        }
        let (head, tail) = self.slice.splitAt(end)
        self.slice = tail
        Option.Some(head)
    }
}

implement<a, T, P: for<b> FnMut(&b T, &b T) -> bool> DoubleEndedIterator for ChunkBy<a, T, P> {
    func nextBack(&mut self) -> Option<&a [T]> {
        let len = sliceLen(self.slice)
        if len == 0 {
            return Option.None
        }
        var start = len - 1
        while start > 0 && (self.predicate)(&self.slice[start - 1], &self.slice[start]) {
            start -= 1
        }
        let (head, tail) = self.slice.splitAt(start)
        self.slice = head
        Option.Some(tail)
    }
}

implement<a, T, P: for<b> FnMut(&b T, &b T) -> bool> FusedIterator for ChunkBy<a, T, P> {}

/// An iterator over subslices separated by elements that match `pred`.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Split<a, T, P> {
    internal v: &a [T]
    internal pred: P
    internal finished: bool
}

implement<a, T, P: for<b> FnMut(&b T) -> bool> Iterator for Split<a, T, P> {
    type Item = &a [T]

    func next(&mut self) -> Option<&a [T]> {
        if self.finished {
            return Option.None
        }
        let len = sliceLen(self.v)
        var i: uint = 0
        while i < len {
            if (self.pred)(&self.v[i]) {
                let ret = &self.v[..i]
                self.v = &self.v[i + 1..]
                return Option.Some(ret)
            }
            i += 1
        }
        self.finished = true
        Option.Some(self.v)
    }
}

implement<a, T, P: for<b> FnMut(&b T) -> bool> DoubleEndedIterator for Split<a, T, P> {
    func nextBack(&mut self) -> Option<&a [T]> {
        if self.finished {
            return Option.None
        }
        let len = sliceLen(self.v)
        var i = len
        while i > 0 {
            i -= 1
            if (self.pred)(&self.v[i]) {
                let ret = &self.v[i + 1..]
                self.v = &self.v[..i]
                return Option.Some(ret)
            }
        }
        self.finished = true
        Option.Some(self.v)
    }
}

implement<a, T, P: for<b> FnMut(&b T) -> bool> FusedIterator for Split<a, T, P> {}

/// An iterator over subslices separated by elements that match `pred`, starting from the end.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct RSplit<a, T, P> {
    internal inner: Split<a, T, P>
}

implement<a, T, P: for<b> FnMut(&b T) -> bool> Iterator for RSplit<a, T, P> {
    type Item = &a [T]

    func next(&mut self) -> Option<&a [T]> {
        self.inner.nextBack()
    }
}

implement<a, T, P: for<b> FnMut(&b T) -> bool> DoubleEndedIterator for RSplit<a, T, P> {
    func nextBack(&mut self) -> Option<&a [T]> {
        self.inner.next()
    }
}

implement<a, T, P: for<b> FnMut(&b T) -> bool> FusedIterator for RSplit<a, T, P> {}

/// An iterator over subslices separated by elements that match `pred`, limited to returning at most `n` items.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct SplitN<a, T, P> {
    internal inner: Split<a, T, P>
    internal count: uint
}

implement<a, T, P: for<b> FnMut(&b T) -> bool> Iterator for SplitN<a, T, P> {
    type Item = &a [T]

    func next(&mut self) -> Option<&a [T]> {
        if self.count == 0 {
            return Option.None
        }
        if self.count == 1 {
            self.count = 0
            if self.inner.finished {
                return Option.None
            }
            self.inner.finished = true
            return Option.Some(self.inner.v)
        }
        self.count -= 1
        self.inner.next()
    }
}

implement<a, T, P: for<b> FnMut(&b T) -> bool> FusedIterator for SplitN<a, T, P> {}
