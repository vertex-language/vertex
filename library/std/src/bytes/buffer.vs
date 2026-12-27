package bytes

import { Send, Sync } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Default } from "core/default"
import { From } from "core/convert"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { Hash, Hasher } from "core/hash"
import { Deref, DerefMut, Drop } from "core/ops"
import { forget } from "core/mem"
import { nullMut, copyNonoverlapping, writeBytes } from "core/ptr"
import { fromRawParts, fromRawPartsMut } from "core/slice"
import { Vec } from "alloc/vec"

/// A growable byte buffer (the `bytes` crate's `BytesMut`). Its filled part
/// splits off as another buffer, or `freeze`s into `Bytes`, without
/// copying; the pieces share the allocation.
///
/// ```
/// var buf = ByteBuffer.withCapacity(4096)
/// stream.readBuf(&mut buf).await?
/// let line = buf.splitTo(n).freeze()   // the rest stays in `buf`
/// ```
public struct ByteBuffer {
    /// Null until it first allocates.
    shared: *mut Shared
    /// Where this buffer's range of the allocation starts.
    off: uint
    len: uint
    /// Bytes from `off` this buffer may fill.
    cap: uint
}

unsafe implement Send for ByteBuffer {}
unsafe implement Sync for ByteBuffer {}

implement ByteBuffer {
    /// Empty, without allocating.
    public func new() -> ByteBuffer {
        ByteBuffer { shared: nullMut(), off: 0, len: 0, cap: 0 }
    }

    /// Empty, with room for at least `capacity` bytes.
    public func withCapacity(capacity: uint) -> ByteBuffer {
        if capacity == 0 {
            return ByteBuffer.new()
        }
        let s = newShared(Vec.withCapacity(capacity))
        ByteBuffer { shared: s, off: 0, len: 0, cap: allocated(s) }
    }

    /// The contents of `v`, without copying them; its spare capacity is
    /// the buffer's.
    public func fromVec(v: Vec<uint8>) -> ByteBuffer {
        if v.capacity() == 0 {
            return ByteBuffer.new()
        }
        let len = v.len()
        let s = newShared(v)
        ByteBuffer { shared: s, off: 0, len, cap: allocated(s) }
    }

    /// A copy of `data`.
    public func copyFromSlice(data: &[uint8]) -> ByteBuffer {
        var b = ByteBuffer.withCapacity(data.len())
        b.extendFromSlice(data)
        b
    }

    public func len(&self) -> uint { self.len }
    public func isEmpty(&self) -> bool { self.len == 0 }

    /// How many bytes it can hold before it reallocates.
    public func capacity(&self) -> uint { self.cap }

    /// How many more bytes fit before it reallocates.
    public func spareCapacity(&self) -> uint { self.cap - self.len }

    func start(&self) -> *mut uint8 {
        unsafe { base(self.shared).add(self.off) }
    }

    public func asSlice(&self) -> &[uint8] {
        if self.shared.isNull() {
            return "".asBytes()
        }
        unsafe { fromRawParts(self.start() as *const uint8, self.len) }
    }

    public func asMutSlice(&mut self) -> &mut [uint8] {
        if self.shared.isNull() {
            return unsafe { fromRawPartsMut(dangling(), 0) }
        }
        unsafe { fromRawPartsMut(self.start(), self.len) }
    }

    /// Makes room for at least `additional` more bytes. When this is the
    /// only handle to its allocation and the bytes before its range are
    /// free, it moves its bytes to the front instead of reallocating.
    public func reserve(&mut self, additional: uint) {
        if self.cap - self.len >= additional {
            return
        }
        let need = self.len + additional
        if isUnique(self.shared) {
            let whole = allocated(self.shared)
            if whole >= need && self.off >= self.len {
                if self.len > 0 {
                    unsafe { copyNonoverlapping(self.start() as *const uint8, base(self.shared), self.len) }
                }
                self.off = 0
                self.cap = whole
                return
            }
        }
        var newCap = self.cap * 2
        if newCap < need {
            newCap = need
        }
        if newCap < 64 {
            newCap = 64
        }
        var v: Vec<uint8> = Vec.withCapacity(newCap)
        if self.len > 0 {
            unsafe { copyNonoverlapping(self.start() as *const uint8, v.asMutPtr(), self.len) }
        }
        release(self.shared)
        self.shared = newShared(v)
        self.off = 0
        self.cap = allocated(self.shared)
    }

    /// Appends `data`.
    public func extendFromSlice(&mut self, data: &[uint8]) {
        let n = data.len()
        if n == 0 {
            return
        }
        self.reserve(n)
        unsafe { copyNonoverlapping(data.asPtr(), self.start().add(self.len), n) }
        self.len += n
    }

    /// Appends one byte.
    public func push(&mut self, byte: uint8) {
        self.reserve(1)
        unsafe { self.start().add(self.len).write(byte) }
        self.len += 1
    }

    /// Grows to `newLen` bytes of `value`, or truncates to `newLen`.
    public func resize(&mut self, newLen: uint, value: uint8) {
        if newLen <= self.len {
            self.len = newLen
            return
        }
        let extra = newLen - self.len
        self.reserve(extra)
        unsafe { writeBytes(self.start().add(self.len), value, extra) }
        self.len = newLen
    }

    /// Keeps the first `len` bytes.
    public func truncate(&mut self, len: uint) {
        if len < self.len {
            self.len = len
        }
    }

    public func clear(&mut self) {
        self.len = 0
        if !self.shared.isNull() && isUnique(self.shared) {
            self.off = 0
            self.cap = allocated(self.shared)
        }
    }

    /// Drops the first `n` bytes.
    public func advance(&mut self, n: uint) {
        let len = self.len
        if n > len {
            panic("cannot advance past `remaining`: {n} <= {len}")
        }
        self.off += n
        self.len = len - n
        self.cap -= n
        if self.len == 0 && !self.shared.isNull() && isUnique(self.shared) {
            self.off = 0
            self.cap = allocated(self.shared)
        }
    }

    /// Splits off and returns the first `at` bytes; this keeps the rest
    /// and the spare capacity.
    public func splitTo(&mut self, at: uint) -> ByteBuffer {
        let len = self.len
        if at > len {
            panic("split_to out of bounds: {at} <= {len}")
        }
        if at == 0 {
            return ByteBuffer.new()
        }
        retain(self.shared)
        let head = ByteBuffer { shared: self.shared, off: self.off, len: at, cap: at }
        self.off += at
        self.len = len - at
        self.cap -= at
        head
    }

    /// Splits off and returns everything from `at` on, spare capacity
    /// included; this keeps the first `at` bytes.
    public func splitOff(&mut self, at: uint) -> ByteBuffer {
        let cap = self.cap
        if at > cap {
            panic("split_off out of bounds: {at} <= {cap}")
        }
        if at == cap {
            return ByteBuffer.new()
        }
        retain(self.shared)
        let tailLen = if self.len > at { self.len - at } else { 0 }
        let tail = ByteBuffer { shared: self.shared, off: self.off + at, len: tailLen, cap: cap - at }
        self.cap = at
        if self.len > at {
            self.len = at
        }
        tail
    }

    /// Splits off and returns the filled bytes, leaving this empty with the
    /// spare capacity.
    public func split(&mut self) -> ByteBuffer {
        let len = self.len
        self.splitTo(len)
    }

    /// The filled bytes as `Bytes`, without copying.
    public func freeze(self) -> Bytes {
        if self.len == 0 {
            return Bytes.new()
        }
        let b = Bytes { ptr: self.start() as *const uint8, len: self.len, shared: self.shared }
        forget(self)
        b
    }

    /// The spare capacity, to write into before `advanceMut`. Its contents
    /// are unspecified: only write to it.
    public unsafe func spareCapacityMut(&mut self) -> &mut [uint8] {
        if self.shared.isNull() {
            return unsafe { fromRawPartsMut(dangling(), 0) }
        }
        unsafe { fromRawPartsMut(self.start().add(self.len), self.cap - self.len) }
    }

    /// Counts the next `n` bytes of spare capacity, which the caller has
    /// written, as filled.
    public unsafe func advanceMut(&mut self, n: uint) {
        let spare = self.cap - self.len
        if n > spare {
            panic("new_len = {n}; capacity = {spare}")
        }
        self.len += n
    }
}

/// A non-null pointer for empty slices.
func dangling() -> *mut uint8 {
    1 as uint as *mut uint8
}

implement Drop for ByteBuffer {
    func drop(&mut self) {
        release(self.shared)
    }
}

implement Clone for ByteBuffer {
    func clone(&self) -> ByteBuffer { ByteBuffer.copyFromSlice(self.asSlice()) }
}

implement Deref for ByteBuffer {
    type Target = [uint8]
    func deref(&self) -> &[uint8] { self.asSlice() }
}

implement DerefMut for ByteBuffer {
    func derefMut(&mut self) -> &mut [uint8] { self.asMutSlice() }
}

implement Default for ByteBuffer {
    func default() -> ByteBuffer { ByteBuffer.new() }
}

implement Debug for ByteBuffer {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { debugBytes(self.asSlice(), f)? }
}

implement Hash for ByteBuffer {
    func hash<H: Hasher>(&self, state: &mut H) { self.asSlice().hash(state) }
}

implement PartialEq for ByteBuffer {
    func eq(&self, other: &ByteBuffer) -> bool { self.asSlice() == other.asSlice() }
}

implement Eq for ByteBuffer {}

implement<a> PartialEq<&a [uint8]> for ByteBuffer {
    func eq(&self, other: &&a [uint8]) -> bool { self.asSlice() == *other }
}

implement<a> PartialEq<&a string> for ByteBuffer {
    func eq(&self, other: &&a string) -> bool { self.asSlice() == other.asBytes() }
}

implement From<Vec<uint8>> for ByteBuffer {
    func from(v: Vec<uint8>) -> ByteBuffer { ByteBuffer.fromVec(v) }
}

implement<a> From<&a [uint8]> for ByteBuffer {
    func from(b: &a [uint8]) -> ByteBuffer { ByteBuffer.copyFromSlice(b) }
}

implement<a> From<&a string> for ByteBuffer {
    func from(s: &a string) -> ByteBuffer { ByteBuffer.copyFromSlice(s.asBytes()) }
}

implement From<Bytes> for ByteBuffer {
    func from(b: Bytes) -> ByteBuffer { b.intoBuffer() }
}
