package bytes

import { Send, Sync } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ordering as CmpOrdering } from "core/cmp"
import { Default } from "core/default"
import { From } from "core/convert"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { Hash, Hasher } from "core/hash"
import { Deref, Drop, RangeBounds } from "core/ops"
import { Option } from "core/option"
import { forget } from "core/mem"
import { nullMut, copyNonoverlapping } from "core/ptr"
import { fromRawParts } from "core/slice"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"

/// An immutable run of bytes that's cheap to clone and slice: copies share
/// one reference-counted allocation, and each sees its own range of it
/// (the `bytes` crate's `Bytes`). It reads as `&[uint8]`.
///
/// ```
/// let msg = Bytes.from("GET / HTTP/1.1\r\n")
/// let method = msg.slice(..3)         // no copy
/// ```
public struct Bytes {
    ptr: *const uint8
    len: uint
    /// Null for static data, which is never freed.
    shared: *mut Shared
}

unsafe implement Send for Bytes {}
unsafe implement Sync for Bytes {}

implement Bytes {
    /// Empty, without allocating.
    public func new() -> Bytes {
        Bytes.fromStatic("".asBytes())
    }

    /// Bytes that live for the whole program, without copying them.
    public func fromStatic(bytes: &static [uint8]) -> Bytes {
        Bytes { ptr: bytes.asPtr(), len: bytes.len(), shared: nullMut() }
    }

    /// A copy of `data`.
    public func copyFromSlice(data: &[uint8]) -> Bytes {
        var v: Vec<uint8> = Vec.withCapacity(data.len())
        v.extendFromSlice(data)
        Bytes.fromVec(v)
    }

    /// The contents of `v`, without copying them.
    public func fromVec(v: Vec<uint8>) -> Bytes {
        if v.capacity() == 0 {
            return Bytes.new()
        }
        let len = v.len()
        let s = newShared(v)
        Bytes { ptr: base(s) as *const uint8, len, shared: s }
    }

    public func len(&self) -> uint { self.len }
    public func isEmpty(&self) -> bool { self.len == 0 }

    public func asSlice(&self) -> &[uint8] {
        unsafe { fromRawParts(self.ptr, self.len) }
    }

    /// The bytes in `range`, sharing this allocation.
    public func slice<R: RangeBounds<uint>>(&self, range: R) -> Bytes {
        let (start, end) = bounds(&range, self.len)
        if start == end {
            return Bytes.new()
        }
        retain(self.shared)
        Bytes { ptr: unsafe { self.ptr.add(start) }, len: end - start, shared: self.shared }
    }

    /// Splits off and returns the first `at` bytes; this keeps the rest.
    public func splitTo(&mut self, at: uint) -> Bytes {
        let len = self.len
        if at > len {
            panic("split_to out of bounds: {at} <= {len}")
        }
        retain(self.shared)
        let head = Bytes { ptr: self.ptr, len: at, shared: self.shared }
        self.ptr = unsafe { self.ptr.add(at) }
        self.len = len - at
        head
    }

    /// Splits off and returns the bytes from `at` on; this keeps the first
    /// `at`.
    public func splitOff(&mut self, at: uint) -> Bytes {
        let len = self.len
        if at > len {
            panic("split_off out of bounds: {at} <= {len}")
        }
        retain(self.shared)
        let tail = Bytes { ptr: unsafe { self.ptr.add(at) }, len: len - at, shared: self.shared }
        self.len = at
        tail
    }

    /// Drops the first `n` bytes.
    public func advance(&mut self, n: uint) {
        let len = self.len
        if n > len {
            panic("cannot advance past `remaining`: {n} <= {len}")
        }
        self.ptr = unsafe { self.ptr.add(n) }
        self.len = len - n
    }

    /// Keeps the first `len` bytes.
    public func truncate(&mut self, len: uint) {
        if len < self.len {
            self.len = len
        }
    }

    public func clear(&mut self) { self.len = 0 }

    /// A copy in a `Vec`.
    public func toVec(&self) -> Vec<uint8> {
        var v: Vec<uint8> = Vec.withCapacity(self.len)
        v.extendFromSlice(self.asSlice())
        v
    }

    /// A `ByteBuffer` holding these bytes. When this is the only handle to
    /// its allocation, the buffer takes it over without copying (and can
    /// grow into it); otherwise it's a copy.
    public func intoBuffer(self) -> ByteBuffer {
        if isUnique(self.shared) {
            let s = self.shared
            let off = self.ptr as uint - base(s) as uint
            let len = self.len
            forget(self)
            return ByteBuffer { shared: s, off, len, cap: allocated(s) - off }
        }
        ByteBuffer.copyFromSlice(self.asSlice())
    }
}

implement Clone for Bytes {
    func clone(&self) -> Bytes {
        retain(self.shared)
        Bytes { ptr: self.ptr, len: self.len, shared: self.shared }
    }
}

implement Drop for Bytes {
    func drop(&mut self) {
        release(self.shared)
    }
}

implement Deref for Bytes {
    type Target = [uint8]
    func deref(&self) -> &[uint8] { self.asSlice() }
}

implement Default for Bytes {
    func default() -> Bytes { Bytes.new() }
}

implement Debug for Bytes {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { debugBytes(self.asSlice(), f)? }
}

implement Hash for Bytes {
    func hash<H: Hasher>(&self, state: &mut H) { self.asSlice().hash(state) }
}

implement PartialEq for Bytes {
    func eq(&self, other: &Bytes) -> bool { self.asSlice() == other.asSlice() }
}

implement Eq for Bytes {}

implement PartialOrd for Bytes {
    func partialCmp(&self, other: &Bytes) -> Option<CmpOrdering> { self.asSlice().partialCmp(other.asSlice()) }
}

implement PartialEq<[uint8]> for Bytes {
    func eq(&self, other: &[uint8]) -> bool { self.asSlice() == other }
}

implement<a> PartialEq<&a [uint8]> for Bytes {
    func eq(&self, other: &&a [uint8]) -> bool { self.asSlice() == *other }
}

implement<a> PartialEq<&a string> for Bytes {
    func eq(&self, other: &&a string) -> bool { self.asSlice() == other.asBytes() }
}

implement From<Vec<uint8>> for Bytes {
    func from(v: Vec<uint8>) -> Bytes { Bytes.fromVec(v) }
}

implement From<String> for Bytes {
    func from(s: String) -> Bytes { Bytes.fromVec(s.intoBytes()) }
}

implement From<&static [uint8]> for Bytes {
    func from(b: &static [uint8]) -> Bytes { Bytes.fromStatic(b) }
}

implement From<&static string> for Bytes {
    func from(s: &static string) -> Bytes { Bytes.fromStatic(s.asBytes()) }
}

implement From<ByteBuffer> for Bytes {
    func from(b: ByteBuffer) -> Bytes { b.freeze() }
}
