// A double-ended queue implemented with a growable ring buffer (`collections`).

package collections

import { RawVec } from "alloc/raw_vec"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Default } from "core/default"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { Hash, Hasher } from "core/hash"
import { Iterator, IntoIterator, DoubleEndedIterator, ExactSizeIterator, FromIterator } from "core/iter"
import { sizeOf, needsDrop } from "core/mem"
import { Drop, Index, IndexMut } from "core/ops"
import { Option } from "core/option"
import { panicMsg } from "core/panicking"
import { read as ptrRead, write as ptrWrite, dropInPlace } from "core/ptr"

/// A double-ended queue implemented with a growable ring buffer.
public struct Deque<T> {
    buf: RawVec<T>
    head: uint
    len: uint
}

/// Rust-compatible alias for `Deque<T>`.
public type VecDeque<T> = Deque<T>

implement<T> Deque<T> {
    /// Creates an empty `Deque`.
    public func new() -> Deque<T> {
        Deque { buf: RawVec.new(), head: 0, len: 0 }
    }

    /// Creates an empty `Deque` with space for at least `cap` elements.
    public func withCapacity(cap: uint) -> Deque<T> {
        if cap == 0 || sizeOf<T>() == 0 {
            return Deque.new()
        }
        var target: uint = 4
        while target < cap {
            target *= 2
        }
        Deque { buf: RawVec.withCapacity(target), head: 0, len: 0 }
    }

    public func len(&self) -> uint {
        self.len
    }

    public func isEmpty(&self) -> bool {
        self.len == 0
    }

    public func capacity(&self) -> uint {
        self.buf.capacity()
    }

    func physicalIdx(&self, logical: uint) -> uint {
        let cap = self.buf.capacity()
        if cap == 0 { 0 } else { (self.head + logical) & (cap - 1) }
    }

    func growIfNeeded(&mut self) {
        if sizeOf<T>() == 0 {
            return
        }
        let oldCap = self.buf.capacity()
        if self.len < oldCap {
            return
        }
        let newCap = if oldCap == 0 { 4 } else { oldCap * 2 }
        var newBuf: RawVec<T> = RawVec.withCapacity(newCap)
        var i: uint = 0
        while i < self.len {
            let phys = (self.head + i) & (oldCap - 1)
            unsafe {
                let v = ptrRead(self.buf.ptr().add(phys) as *const T)
                ptrWrite(newBuf.ptr().add(i), v)
            }
            i += 1
        }
        self.buf = newBuf
        self.head = 0
    }

    /// Appends an element to the back of the deque.
    public func pushBack(&mut self, value: T) {
        self.growIfNeeded()
        let idx = self.physicalIdx(self.len)
        unsafe { ptrWrite(self.buf.ptr().add(idx), value) }
        self.len += 1
    }

    /// Prepends an element to the front of the deque.
    public func pushFront(&mut self, value: T) {
        self.growIfNeeded()
        let cap = self.buf.capacity()
        if cap > 0 {
            self.head = (self.head + cap - 1) & (cap - 1)
        }
        unsafe { ptrWrite(self.buf.ptr().add(self.head), value) }
        self.len += 1
    }

    /// Removes the last element and returns it, or `None` if empty.
    public func popBack(&mut self) -> Option<T> {
        if self.len == 0 {
            return Option.None
        }
        self.len -= 1
        let idx = self.physicalIdx(self.len)
        Option.Some(unsafe { ptrRead(self.buf.ptr().add(idx) as *const T) })
    }

    /// Removes the first element and returns it, or `None` if empty.
    public func popFront(&mut self) -> Option<T> {
        if self.len == 0 {
            return Option.None
        }
        let val = unsafe { ptrRead(self.buf.ptr().add(self.head) as *const T) }
        let cap = self.buf.capacity()
        if cap > 0 {
            self.head = (self.head + 1) & (cap - 1)
        }
        self.len -= 1
        Option.Some(val)
    }

    /// Provides a reference to the front element, or `None` if empty.
    public func front<a>(&a self) -> Option<&a T> {
        self.get(0)
    }

    /// Provides a mutable reference to the front element, or `None` if empty.
    public func frontMut<a>(&a mut self) -> Option<&a mut T> {
        self.getMut(0)
    }

    /// Provides a reference to the back element, or `None` if empty.
    public func back<a>(&a self) -> Option<&a T> {
        if self.len == 0 { Option.None } else { self.get(self.len - 1) }
    }

    /// Provides a mutable reference to the back element, or `None` if empty.
    public func backMut<a>(&a mut self) -> Option<&a mut T> {
        if self.len == 0 { Option.None } else { self.getMut(self.len - 1) }
    }

    /// Provides a reference to the element at the given index.
    public func get<a>(&a self, index: uint) -> Option<&a T> {
        if index >= self.len {
            return Option.None
        }
        let idx = self.physicalIdx(index)
        Option.Some(unsafe { &*(self.buf.ptr().add(idx) as *const T) })
    }

    /// Provides a mutable reference to the element at the given index.
    public func getMut<a>(&a mut self, index: uint) -> Option<&a mut T> {
        if index >= self.len {
            return Option.None
        }
        let idx = self.physicalIdx(index)
        Option.Some(unsafe { &mut *self.buf.ptr().add(idx) })
    }

    /// Clears the deque, dropping all values.
    public func clear(&mut self) {
        if needsDrop<T>() {
            var i: uint = 0
            while i < self.len {
                let idx = self.physicalIdx(i)
                unsafe { dropInPlace(self.buf.ptr().add(idx)) }
                i += 1
            }
        }
        self.head = 0
        self.len = 0
    }

    /// Returns a front-to-back iterator.
    public func iter<a>(&a self) -> DequeIter<a, T> {
        DequeIter { deque: self, start: 0, end: self.len }
    }
}

implement<T> Index<uint> for Deque<T> {
    type Output = T

    @trackCaller
    func index(&self, idx: uint) -> &T {
        match self.get(idx) {
            Option.Some(v) => v
            Option.None => panicMsg("deque index out of bounds")
        }
    }
}

implement<T> IndexMut<uint> for Deque<T> {
    @trackCaller
    func indexMut(&mut self, idx: uint) -> &mut T {
        match self.getMut(idx) {
            Option.Some(v) => v
            Option.None => panicMsg("deque index out of bounds")
        }
    }
}

implement<T> Drop for Deque<T> {
    func drop(&mut self) {
        self.clear()
    }
}

implement<T> Default for Deque<T> {
    func default() -> Deque<T> { Deque.new() }
}

implement<T: Clone> Clone for Deque<T> {
    func clone(&self) -> Deque<T> {
        var out: Deque<T> = Deque.withCapacity(self.len)
        var i: uint = 0
        while i < self.len {
            out.pushBack(self[i].clone())
            i += 1
        }
        out
    }
}

implement<T: PartialEq> PartialEq for Deque<T> {
    func eq(&self, other: &Deque<T>) -> bool {
        if self.len != other.len {
            return false
        }
        var i: uint = 0
        while i < self.len {
            if !self[i].eq(&other[i]) {
                return false
            }
            i += 1
        }
        true
    }
}

implement<T: Eq> Eq for Deque<T> {}

implement<T: PartialOrd> PartialOrd for Deque<T> {
    func partialCmp(&self, other: &Deque<T>) -> Option<Ordering> {
        let shorter = if self.len < other.len { self.len } else { other.len }
        var i: uint = 0
        while i < shorter {
            match self[i].partialCmp(&other[i]) {
                Option.Some(Ordering.Equal) => {}
                unequal => return unequal
            }
            i += 1
        }
        self.len.partialCmp(&other.len)
    }
}

implement<T: Ord> Ord for Deque<T> {
    func cmp(&self, other: &Deque<T>) -> Ordering {
        let shorter = if self.len < other.len { self.len } else { other.len }
        var i: uint = 0
        while i < shorter {
            match self[i].cmp(&other[i]) {
                Ordering.Equal => {}
                unequal => return unequal
            }
            i += 1
        }
        self.len.cmp(&other.len)
    }
}

implement<T: Hash> Hash for Deque<T> {
    func hash<H: Hasher>(&self, state: &mut H) {
        state.writeUint(self.len)
        var i: uint = 0
        while i < self.len {
            self[i].hash(state)
            i += 1
        }
    }
}

implement<T: Debug> Debug for Deque<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        var list = f.debugList()
        for x in self.iter() {
            list.entry(x)
        }
        list.finish()?
    }
}

public struct DequeIter<a, T> {
    deque: &a Deque<T>
    start: uint
    end: uint
}

implement<a, T> Iterator for DequeIter<a, T> {
    type Item = &a T

    func next(&mut self) -> Option<&a T> {
        if self.start < self.end {
            let i = self.start
            self.start += 1
            self.deque.get(i)
        } else {
            Option.None
        }
    }
}

implement<a, T> DoubleEndedIterator for DequeIter<a, T> {
    func nextBack(&mut self) -> Option<&a T> {
        if self.start < self.end {
            self.end -= 1
            self.deque.get(self.end)
        } else {
            Option.None
        }
    }
}

implement<a, T> ExactSizeIterator for DequeIter<a, T> {
    func len(&self) -> uint { self.end - self.start }
}

public struct DequeIntoIter<T> {
    deque: Deque<T>
}

implement<T> Iterator for DequeIntoIter<T> {
    type Item = T

    func next(&mut self) -> Option<T> {
        self.deque.popFront()
    }
}

implement<T> DoubleEndedIterator for DequeIntoIter<T> {
    func nextBack(&mut self) -> Option<T> {
        self.deque.popBack()
    }
}

implement<a, T> IntoIterator for &a Deque<T> {
    type Item = &a T
    type IntoIter = DequeIter<a, T>

    func intoIter(self) -> DequeIter<a, T> { self.iter() }
}

implement<T> IntoIterator for Deque<T> {
    type Item = T
    type IntoIter = DequeIntoIter<T>

    func intoIter(self) -> DequeIntoIter<T> { DequeIntoIter { deque: self } }
}

implement<T> FromIterator<T> for Deque<T> {
    func fromIter<I: IntoIterator<Item = T>>(iter: I) -> Deque<T>
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = T>
    {
        var d: Deque<T> = Deque.new()
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(x) => d.pushBack(x)
                Option.None => break
            }
        }
        d
    }
}
