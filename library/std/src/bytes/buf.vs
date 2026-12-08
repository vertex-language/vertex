//! Typed reads and writes over byte buffers (`bytes` crate's `Buf` and
//! `BufMut`).
//!
//! Plain names (`getUint16`, `putUint32`, …) use network byte order
//! (big-endian), with explicit `…Be` aliases and `…Le` little-endian forms.
//! The same methods are also inherent on `Bytes` and `ByteBuffer`, so they
//! can be called without importing `Buf` or `BufMut`.

package bytes

import { Sized } from "core/marker"
import { min } from "core/cmp"
import { replace, transmute } from "core/mem"
import { fromRawPartsMut } from "core/slice"
import { Box } from "alloc/boxed"
import { Vec } from "alloc/vec"

/// Reads bytes sequentially from a buffer (the `bytes` crate's `Buf`).
public trait Buf {
    /// How many unread bytes remain.
    func remaining(&self) -> uint

    /// The next contiguous slice of unread bytes.
    func chunk(&self) -> &[uint8]

    /// Drops the next `cnt` bytes. Panics if `cnt > self.remaining()`.
    func advance(&mut self, cnt: uint)

    /// `true` if there is at least one unread byte.
    func hasRemaining(&self) -> bool { self.remaining() > 0 }

    /// Copies `dst.len()` bytes into `dst` and advances by `dst.len()`.
    /// Panics if `self.remaining() < dst.len()`.
    func copyToSlice(&mut self, dst: &mut [uint8]) {
        let need = dst.len()
        let rem = self.remaining()
        if rem < need {
            panic("advance out of bounds: the len is {rem} but advancing by {need}")
        }
        var off: uint = 0
        while off < need {
            let src = self.chunk()
            let n = min(src.len(), need - off)
            dst[off..off + n].copyFromSlice(&src[..n])
            off += n
            self.advance(n)
        }
    }

    /// Reads `len` bytes into a `Bytes` value and advances by `len`.
    /// `Bytes` and `ByteBuffer` override this to split without copying.
    func copyToBytes(&mut self, len: uint) -> Bytes {
        var v: Vec<uint8> = Vec.withCapacity(len)
        v.resize(len, 0)
        self.copyToSlice(v.asMutSlice())
        Bytes.fromVec(v)
    }

    func getUint8(&mut self) -> uint8 {
        var b: [uint8; 1] = [0; 1]
        self.copyToSlice(&mut b)
        b[0]
    }

    func getInt8(&mut self) -> int8 { self.getUint8() as int8 }

    /// Reads an unsigned 16-bit integer in big-endian (network) byte order.
    func getUint16(&mut self) -> uint16 {
        var b: [uint8; 2] = [0; 2]
        self.copyToSlice(&mut b)
        ((b[0] as uint16) << 8) | (b[1] as uint16)
    }

    func getUint16Be(&mut self) -> uint16 { self.getUint16() }

    /// Reads an unsigned 16-bit integer in little-endian byte order.
    func getUint16Le(&mut self) -> uint16 {
        var b: [uint8; 2] = [0; 2]
        self.copyToSlice(&mut b)
        (b[0] as uint16) | ((b[1] as uint16) << 8)
    }

    func getInt16(&mut self) -> int16 { self.getUint16() as int16 }
    func getInt16Be(&mut self) -> int16 { self.getUint16() as int16 }
    func getInt16Le(&mut self) -> int16 { self.getUint16Le() as int16 }

    /// Reads an unsigned 32-bit integer in big-endian (network) byte order.
    func getUint32(&mut self) -> uint32 {
        var b: [uint8; 4] = [0; 4]
        self.copyToSlice(&mut b)
        ((b[0] as uint32) << 24)
            | ((b[1] as uint32) << 16)
            | ((b[2] as uint32) << 8)
            | (b[3] as uint32)
    }

    func getUint32Be(&mut self) -> uint32 { self.getUint32() }

    /// Reads an unsigned 32-bit integer in little-endian byte order.
    func getUint32Le(&mut self) -> uint32 {
        var b: [uint8; 4] = [0; 4]
        self.copyToSlice(&mut b)
        (b[0] as uint32)
            | ((b[1] as uint32) << 8)
            | ((b[2] as uint32) << 16)
            | ((b[3] as uint32) << 24)
    }

    func getInt32(&mut self) -> int32 { self.getUint32() as int32 }
    func getInt32Be(&mut self) -> int32 { self.getUint32() as int32 }
    func getInt32Le(&mut self) -> int32 { self.getUint32Le() as int32 }

    /// Reads an unsigned 64-bit integer in big-endian (network) byte order.
    func getUint64(&mut self) -> uint64 {
        var b: [uint8; 8] = [0; 8]
        self.copyToSlice(&mut b)
        ((b[0] as uint64) << 56)
            | ((b[1] as uint64) << 48)
            | ((b[2] as uint64) << 40)
            | ((b[3] as uint64) << 32)
            | ((b[4] as uint64) << 24)
            | ((b[5] as uint64) << 16)
            | ((b[6] as uint64) << 8)
            | (b[7] as uint64)
    }

    func getUint64Be(&mut self) -> uint64 { self.getUint64() }

    /// Reads an unsigned 64-bit integer in little-endian byte order.
    func getUint64Le(&mut self) -> uint64 {
        var b: [uint8; 8] = [0; 8]
        self.copyToSlice(&mut b)
        (b[0] as uint64)
            | ((b[1] as uint64) << 8)
            | ((b[2] as uint64) << 16)
            | ((b[3] as uint64) << 24)
            | ((b[4] as uint64) << 32)
            | ((b[5] as uint64) << 40)
            | ((b[6] as uint64) << 48)
            | ((b[7] as uint64) << 56)
    }

    func getInt64(&mut self) -> int64 { self.getUint64() as int64 }
    func getInt64Be(&mut self) -> int64 { self.getUint64() as int64 }
    func getInt64Le(&mut self) -> int64 { self.getUint64Le() as int64 }

    func getFloat32(&mut self) -> float32 { unsafe { transmute<uint32, float32>(self.getUint32()) } }
    func getFloat32Be(&mut self) -> float32 { self.getFloat32() }
    func getFloat32Le(&mut self) -> float32 { unsafe { transmute<uint32, float32>(self.getUint32Le()) } }

    func getFloat64(&mut self) -> float64 { unsafe { transmute<uint64, float64>(self.getUint64()) } }
    func getFloat64Be(&mut self) -> float64 { self.getFloat64() }
    func getFloat64Le(&mut self) -> float64 { unsafe { transmute<uint64, float64>(self.getUint64Le()) } }
}

/// Appends bytes sequentially to a buffer (the `bytes` crate's `BufMut`).
public trait BufMut {
    /// How many more bytes can be written.
    func remainingMut(&self) -> uint

    /// Appends all of `src`. Panics if `self.remainingMut() < src.len()`.
    func putSlice(&mut self, src: &[uint8])

    /// `true` if at least one more byte can be written.
    func hasRemainingMut(&self) -> bool { self.remainingMut() > 0 }

    /// Appends `cnt` copies of `val`.
    func putBytes(&mut self, val: uint8, cnt: uint) {
        var i: uint = 0
        while i < cnt {
            self.putUint8(val)
            i += 1
        }
    }

    /// Copies all remaining bytes from `src` into `self`.
    func put<T: Buf>(&mut self, var src: T) where Self: Sized {
        while src.hasRemaining() {
            let s = src.chunk()
            let n = s.len()
            self.putSlice(s)
            src.advance(n)
        }
    }

    func putUint8(&mut self, v: uint8) {
        let b: [uint8; 1] = [v]
        self.putSlice(&b)
    }

    func putInt8(&mut self, v: int8) { self.putUint8(v as uint8) }

    /// Writes an unsigned 16-bit integer in big-endian (network) byte order.
    func putUint16(&mut self, v: uint16) {
        let b: [uint8; 2] = [(v >> 8) as uint8, v as uint8]
        self.putSlice(&b)
    }

    func putUint16Be(&mut self, v: uint16) { self.putUint16(v) }

    /// Writes an unsigned 16-bit integer in little-endian byte order.
    func putUint16Le(&mut self, v: uint16) {
        let b: [uint8; 2] = [v as uint8, (v >> 8) as uint8]
        self.putSlice(&b)
    }

    func putInt16(&mut self, v: int16) { self.putUint16(v as uint16) }
    func putInt16Be(&mut self, v: int16) { self.putUint16(v as uint16) }
    func putInt16Le(&mut self, v: int16) { self.putUint16Le(v as uint16) }

    /// Writes an unsigned 32-bit integer in big-endian (network) byte order.
    func putUint32(&mut self, v: uint32) {
        let b: [uint8; 4] = [
            (v >> 24) as uint8,
            (v >> 16) as uint8,
            (v >> 8) as uint8,
            v as uint8,
        ]
        self.putSlice(&b)
    }

    func putUint32Be(&mut self, v: uint32) { self.putUint32(v) }

    /// Writes an unsigned 32-bit integer in little-endian byte order.
    func putUint32Le(&mut self, v: uint32) {
        let b: [uint8; 4] = [
            v as uint8,
            (v >> 8) as uint8,
            (v >> 16) as uint8,
            (v >> 24) as uint8,
        ]
        self.putSlice(&b)
    }

    func putInt32(&mut self, v: int32) { self.putUint32(v as uint32) }
    func putInt32Be(&mut self, v: int32) { self.putUint32(v as uint32) }
    func putInt32Le(&mut self, v: int32) { self.putUint32Le(v as uint32) }

    /// Writes an unsigned 64-bit integer in big-endian (network) byte order.
    func putUint64(&mut self, v: uint64) {
        let b: [uint8; 8] = [
            (v >> 56) as uint8,
            (v >> 48) as uint8,
            (v >> 40) as uint8,
            (v >> 32) as uint8,
            (v >> 24) as uint8,
            (v >> 16) as uint8,
            (v >> 8) as uint8,
            v as uint8,
        ]
        self.putSlice(&b)
    }

    func putUint64Be(&mut self, v: uint64) { self.putUint64(v) }

    /// Writes an unsigned 64-bit integer in little-endian byte order.
    func putUint64Le(&mut self, v: uint64) {
        let b: [uint8; 8] = [
            v as uint8,
            (v >> 8) as uint8,
            (v >> 16) as uint8,
            (v >> 24) as uint8,
            (v >> 32) as uint8,
            (v >> 40) as uint8,
            (v >> 48) as uint8,
            (v >> 56) as uint8,
        ]
        self.putSlice(&b)
    }

    func putInt64(&mut self, v: int64) { self.putUint64(v as uint64) }
    func putInt64Be(&mut self, v: int64) { self.putUint64(v as uint64) }
    func putInt64Le(&mut self, v: int64) { self.putUint64Le(v as uint64) }

    func putFloat32(&mut self, v: float32) { self.putUint32(unsafe { transmute<float32, uint32>(v) }) }
    func putFloat32Be(&mut self, v: float32) { self.putFloat32(v) }
    func putFloat32Le(&mut self, v: float32) { self.putUint32Le(unsafe { transmute<float32, uint32>(v) }) }

    func putFloat64(&mut self, v: float64) { self.putUint64(unsafe { transmute<float64, uint64>(v) }) }
    func putFloat64Be(&mut self, v: float64) { self.putFloat64(v) }
    func putFloat64Le(&mut self, v: float64) { self.putUint64Le(unsafe { transmute<float64, uint64>(v) }) }
}

// --- `Buf` implementations ---

implement Buf for Bytes {
    func remaining(&self) -> uint { self.len }
    func chunk(&self) -> &[uint8] { self.asSlice() }
    func advance(&mut self, cnt: uint) { Bytes.advance(self, cnt) }
    func copyToBytes(&mut self, len: uint) -> Bytes { self.splitTo(len) }
}

implement Buf for ByteBuffer {
    func remaining(&self) -> uint { self.len }
    func chunk(&self) -> &[uint8] { self.asSlice() }
    func advance(&mut self, cnt: uint) { ByteBuffer.advance(self, cnt) }
    func copyToBytes(&mut self, len: uint) -> Bytes { self.splitTo(len).freeze() }
}

implement<a> Buf for &a [uint8] {
    func remaining(&self) -> uint { self.len() }
    func chunk(&self) -> &[uint8] { *self }
    func advance(&mut self, cnt: uint) {
        let len = self.len()
        if cnt > len {
            panic("cannot advance past `remaining`: {cnt} <= {len}")
        }
        *self = &self[cnt..]
    }
}

implement<a, B: Buf + ?Sized> Buf for &a mut B {
    func remaining(&self) -> uint { (**self).remaining() }
    func chunk(&self) -> &[uint8] { (**self).chunk() }
    func advance(&mut self, cnt: uint) { (**self).advance(cnt) }
    func copyToBytes(&mut self, len: uint) -> Bytes { (**self).copyToBytes(len) }
}

implement<B: Buf + ?Sized> Buf for Box<B> {
    func remaining(&self) -> uint { (**self).remaining() }
    func chunk(&self) -> &[uint8] { (**self).chunk() }
    func advance(&mut self, cnt: uint) { (**self).advance(cnt) }
    func copyToBytes(&mut self, len: uint) -> Bytes { (**self).copyToBytes(len) }
}

// --- `BufMut` implementations ---

implement BufMut for ByteBuffer {
    func remainingMut(&self) -> uint { uint.MAX - self.len }
    func putSlice(&mut self, src: &[uint8]) { self.extendFromSlice(src) }
    func putBytes(&mut self, val: uint8, cnt: uint) {
        let newLen = self.len + cnt
        self.resize(newLen, val)
    }
}

implement BufMut for Vec<uint8> {
    func remainingMut(&self) -> uint { uint.MAX - self.len() }
    func putSlice(&mut self, src: &[uint8]) { self.extendFromSlice(src) }
    func putBytes(&mut self, val: uint8, cnt: uint) {
        let newLen = self.len() + cnt
        self.resize(newLen, val)
    }
}

implement<a> BufMut for &a mut [uint8] {
    func remainingMut(&self) -> uint { self.len() }

    func putSlice(&mut self, src: &[uint8]) {
        let n = src.len()
        let rem = self.len()
        if n > rem {
            panic("advance out of bounds: the len is {rem} but advancing by {n}")
        }
        let s = replace(self, unsafe { fromRawPartsMut(dangling(), 0) })
        s[..n].copyFromSlice(src)
        *self = &mut s[n..]
    }
}

implement<a, B: BufMut + ?Sized> BufMut for &a mut B {
    func remainingMut(&self) -> uint { (**self).remainingMut() }
    func putSlice(&mut self, src: &[uint8]) { (**self).putSlice(src) }
    func putBytes(&mut self, val: uint8, cnt: uint) { (**self).putBytes(val, cnt) }
}

implement<B: BufMut + ?Sized> BufMut for Box<B> {
    func remainingMut(&self) -> uint { (**self).remainingMut() }
    func putSlice(&mut self, src: &[uint8]) { (**self).putSlice(src) }
    func putBytes(&mut self, val: uint8, cnt: uint) { (**self).putBytes(val, cnt) }
}

// --- Inherent convenience methods on `Bytes` and `ByteBuffer` ---

implement Bytes {
    public func remaining(&self) -> uint { Buf.remaining(self) }
    public func hasRemaining(&self) -> bool { Buf.hasRemaining(self) }
    public func copyToSlice(&mut self, dst: &mut [uint8]) { Buf.copyToSlice(self, dst) }
    public func copyToBytes(&mut self, len: uint) -> Bytes { Buf.copyToBytes(self, len) }
    public func getUint8(&mut self) -> uint8 { Buf.getUint8(self) }
    public func getInt8(&mut self) -> int8 { Buf.getInt8(self) }
    public func getUint16(&mut self) -> uint16 { Buf.getUint16(self) }
    public func getUint16Be(&mut self) -> uint16 { Buf.getUint16Be(self) }
    public func getUint16Le(&mut self) -> uint16 { Buf.getUint16Le(self) }
    public func getInt16(&mut self) -> int16 { Buf.getInt16(self) }
    public func getInt16Be(&mut self) -> int16 { Buf.getInt16Be(self) }
    public func getInt16Le(&mut self) -> int16 { Buf.getInt16Le(self) }
    public func getUint32(&mut self) -> uint32 { Buf.getUint32(self) }
    public func getUint32Be(&mut self) -> uint32 { Buf.getUint32Be(self) }
    public func getUint32Le(&mut self) -> uint32 { Buf.getUint32Le(self) }
    public func getInt32(&mut self) -> int32 { Buf.getInt32(self) }
    public func getInt32Be(&mut self) -> int32 { Buf.getInt32Be(self) }
    public func getInt32Le(&mut self) -> int32 { Buf.getInt32Le(self) }
    public func getUint64(&mut self) -> uint64 { Buf.getUint64(self) }
    public func getUint64Be(&mut self) -> uint64 { Buf.getUint64Be(self) }
    public func getUint64Le(&mut self) -> uint64 { Buf.getUint64Le(self) }
    public func getInt64(&mut self) -> int64 { Buf.getInt64(self) }
    public func getInt64Be(&mut self) -> int64 { Buf.getInt64Be(self) }
    public func getInt64Le(&mut self) -> int64 { Buf.getInt64Le(self) }
    public func getFloat32(&mut self) -> float32 { Buf.getFloat32(self) }
    public func getFloat32Be(&mut self) -> float32 { Buf.getFloat32Be(self) }
    public func getFloat32Le(&mut self) -> float32 { Buf.getFloat32Le(self) }
    public func getFloat64(&mut self) -> float64 { Buf.getFloat64(self) }
    public func getFloat64Be(&mut self) -> float64 { Buf.getFloat64Be(self) }
    public func getFloat64Le(&mut self) -> float64 { Buf.getFloat64Le(self) }
}

implement ByteBuffer {
    public func remaining(&self) -> uint { Buf.remaining(self) }
    public func hasRemaining(&self) -> bool { Buf.hasRemaining(self) }
    public func copyToSlice(&mut self, dst: &mut [uint8]) { Buf.copyToSlice(self, dst) }
    public func copyToBytes(&mut self, len: uint) -> Bytes { Buf.copyToBytes(self, len) }
    public func getUint8(&mut self) -> uint8 { Buf.getUint8(self) }
    public func getInt8(&mut self) -> int8 { Buf.getInt8(self) }
    public func getUint16(&mut self) -> uint16 { Buf.getUint16(self) }
    public func getUint16Be(&mut self) -> uint16 { Buf.getUint16Be(self) }
    public func getUint16Le(&mut self) -> uint16 { Buf.getUint16Le(self) }
    public func getInt16(&mut self) -> int16 { Buf.getInt16(self) }
    public func getInt16Be(&mut self) -> int16 { Buf.getInt16Be(self) }
    public func getInt16Le(&mut self) -> int16 { Buf.getInt16Le(self) }
    public func getUint32(&mut self) -> uint32 { Buf.getUint32(self) }
    public func getUint32Be(&mut self) -> uint32 { Buf.getUint32Be(self) }
    public func getUint32Le(&mut self) -> uint32 { Buf.getUint32Le(self) }
    public func getInt32(&mut self) -> int32 { Buf.getInt32(self) }
    public func getInt32Be(&mut self) -> int32 { Buf.getInt32Be(self) }
    public func getInt32Le(&mut self) -> int32 { Buf.getInt32Le(self) }
    public func getUint64(&mut self) -> uint64 { Buf.getUint64(self) }
    public func getUint64Be(&mut self) -> uint64 { Buf.getUint64Be(self) }
    public func getUint64Le(&mut self) -> uint64 { Buf.getUint64Le(self) }
    public func getInt64(&mut self) -> int64 { Buf.getInt64(self) }
    public func getInt64Be(&mut self) -> int64 { Buf.getInt64Be(self) }
    public func getInt64Le(&mut self) -> int64 { Buf.getInt64Le(self) }
    public func getFloat32(&mut self) -> float32 { Buf.getFloat32(self) }
    public func getFloat32Be(&mut self) -> float32 { Buf.getFloat32Be(self) }
    public func getFloat32Le(&mut self) -> float32 { Buf.getFloat32Le(self) }
    public func getFloat64(&mut self) -> float64 { Buf.getFloat64(self) }
    public func getFloat64Be(&mut self) -> float64 { Buf.getFloat64Be(self) }
    public func getFloat64Le(&mut self) -> float64 { Buf.getFloat64Le(self) }

    public func remainingMut(&self) -> uint { BufMut.remainingMut(self) }
    public func hasRemainingMut(&self) -> bool { BufMut.hasRemainingMut(self) }
    public func putSlice(&mut self, src: &[uint8]) { BufMut.putSlice(self, src) }
    public func putBytes(&mut self, val: uint8, cnt: uint) { BufMut.putBytes(self, val, cnt) }
    public func put<T: Buf>(&mut self, src: T) { BufMut.put(self, src) }
    public func putUint8(&mut self, v: uint8) { BufMut.putUint8(self, v) }
    public func putInt8(&mut self, v: int8) { BufMut.putInt8(self, v) }
    public func putUint16(&mut self, v: uint16) { BufMut.putUint16(self, v) }
    public func putUint16Be(&mut self, v: uint16) { BufMut.putUint16Be(self, v) }
    public func putUint16Le(&mut self, v: uint16) { BufMut.putUint16Le(self, v) }
    public func putInt16(&mut self, v: int16) { BufMut.putInt16(self, v) }
    public func putInt16Be(&mut self, v: int16) { BufMut.putInt16Be(self, v) }
    public func putInt16Le(&mut self, v: int16) { BufMut.putInt16Le(self, v) }
    public func putUint32(&mut self, v: uint32) { BufMut.putUint32(self, v) }
    public func putUint32Be(&mut self, v: uint32) { BufMut.putUint32Be(self, v) }
    public func putUint32Le(&mut self, v: uint32) { BufMut.putUint32Le(self, v) }
    public func putInt32(&mut self, v: int32) { BufMut.putInt32(self, v) }
    public func putInt32Be(&mut self, v: int32) { BufMut.putInt32Be(self, v) }
    public func putInt32Le(&mut self, v: int32) { BufMut.putInt32Le(self, v) }
    public func putUint64(&mut self, v: uint64) { BufMut.putUint64(self, v) }
    public func putUint64Be(&mut self, v: uint64) { BufMut.putUint64Be(self, v) }
    public func putUint64Le(&mut self, v: uint64) { BufMut.putUint64Le(self, v) }
    public func putInt64(&mut self, v: int64) { BufMut.putInt64(self, v) }
    public func putInt64Be(&mut self, v: int64) { BufMut.putInt64Be(self, v) }
    public func putInt64Le(&mut self, v: int64) { BufMut.putInt64Le(self, v) }
    public func putFloat32(&mut self, v: float32) { BufMut.putFloat32(self, v) }
    public func putFloat32Be(&mut self, v: float32) { BufMut.putFloat32Be(self, v) }
    public func putFloat32Le(&mut self, v: float32) { BufMut.putFloat32Le(self, v) }
    public func putFloat64(&mut self, v: float64) { BufMut.putFloat64(self, v) }
    public func putFloat64Be(&mut self, v: float64) { BufMut.putFloat64Be(self, v) }
    public func putFloat64Le(&mut self, v: float64) { BufMut.putFloat64Le(self, v) }
}
