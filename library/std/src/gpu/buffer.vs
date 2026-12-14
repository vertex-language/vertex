// Owned typed GPU buffers and sub-slices (`proposed_vertex_gpu.md` §5.2).

package gpu

import { Plain, Result, Error, KernelArg, PackedArg } from "core/gpu"
import { PhantomData, Send, Sync, Unpin } from "core/marker"
import { Drop, Range } from "core/ops"
import { Future } from "core/future"
import { Pin } from "core/pin"
import { Context, Poll } from "core/task"
import { sizeOf } from "core/mem"
import { nullMut } from "core/ptr"
import { fromRawParts, fromRawPartsMut } from "core/slice"
import { panicMsg } from "core/panicking"
import { Vec } from "alloc/vec"
import {
    rtFreeBuffer, rtUploadBuffer, rtDownloadBuffer, rtCopyBuffer, rtBufferContents,
} from "std/rt/gpu"

/// Owned, typed GPU memory (`proposed_vertex_gpu.md` §5.2).
///
/// Passed directly to kernels as `&buf` (for `&[T]`) or `&mut buf` (for
/// `&mut [T]`) with zero host copy. On unified memory (Apple Silicon),
/// `asSlice()` / `asMutSlice()` map it directly without copying.
///
/// The runtime tracks GPU launches pending on each buffer, and `download`,
/// `upload`, `copyFrom`, `asSlice`, `asMutSlice`, and `drop` wait for them.
public struct Buffer<T: Plain> {
    device: Device
    handle: uint64
    id: uint64
    len: uint
    marker: PhantomData<T>
}

unsafe implement<T: Plain> Send for Buffer<T> {}
unsafe implement<T: Plain> Sync for Buffer<T> {}

implement<T: Plain> Buffer<T> {
    func fromRaw(device: Device, handle: uint64, id: uint64, len: uint) -> Buffer<T> {
        Buffer {
            device: device,
            handle: handle,
            id: id,
            len: len,
            marker: PhantomData,
        }
    }

    /// Number of `T` elements in this buffer.
    public func len(&self) -> uint {
        self.len
    }

    /// True if this buffer holds zero elements.
    public func isEmpty(&self) -> bool {
        self.len == 0
    }

    /// The device that owns this buffer's memory.
    public func device(&self) -> &Device {
        &self.device
    }

    /// Overwrites this buffer with `data` (lengths must match).
    public func upload(&mut self, data: &[T]) -> Result<()> {
        if data.len() != self.len {
            return Err(Error.Unsupported("upload slice length does not match buffer length"))
        }
        rtUploadBuffer(self.device.index, self.handle, self.id, data.asPtr() as *const uint8, self.len * sizeOf<T>())
    }

    /// Copies this buffer back to a host `Vec<T>`, waiting for any pending GPU
    /// work on it first.
    public func downloadBlocking(&self) -> Result<Vec<T>> {
        var out: Vec<T> = Vec.withCapacity(self.len)
        let bytes = self.len * sizeOf<T>()
        if bytes > 0 {
            rtDownloadBuffer(self.device.index, self.handle, self.id, out.asMutPtr() as *mut uint8, bytes)?
            unsafe { out.setLen(self.len) }
        }
        Ok(out)
    }

    /// Asynchronous download into a host `Vec<T>`: `let out = y.download().await?`.
    public func download<a>(&a self) -> Download<a, T> {
        Download { buf: self }
    }

    /// Copies elements on the GPU from `src` into `self` (lengths must match).
    public func copyFrom(&mut self, src: &Buffer<T>) -> Result<()> {
        if src.len != self.len {
            return Err(Error.Unsupported("copyFrom buffer lengths do not match"))
        }
        rtCopyBuffer(self.device.index, self.handle, self.id, src.handle, src.id, self.len * sizeOf<T>())
    }

    /// Maps this buffer directly as a host slice on unified-memory GPUs
    /// (Apple Silicon), waiting for pending GPU work first. Returns `None` on
    /// discrete GPUs where device memory is not CPU-accessible.
    public func asSlice(&self) -> Option<&[T]> {
        if !self.device.unifiedMemory {
            return None
        }
        let ptr = rtBufferContents(self.device.index, self.handle, self.id)
        if ptr == nullMut<uint8>() {
            return None
        }
        Some(unsafe { fromRawParts(ptr as *const T, self.len) })
    }

    /// Maps this buffer directly as a mutable host slice on unified-memory
    /// GPUs, waiting for pending GPU work first. Returns `None` on discrete GPUs.
    public func asMutSlice(&mut self) -> Option<&mut [T]> {
        if !self.device.unifiedMemory {
            return None
        }
        let ptr = rtBufferContents(self.device.index, self.handle, self.id)
        if ptr == nullMut<uint8>() {
            return None
        }
        Some(unsafe { fromRawPartsMut(ptr as *mut T, self.len) })
    }

    /// A borrowed read-only sub-slice `self[range]` that can be passed to a
    /// kernel taking `&[T]`.
    public func slice<a>(&a self, range: Range<uint>) -> BufferSlice<a, T> {
        if range.start > range.end || range.end > self.len {
            panicMsg("Buffer.slice range out of bounds")
        }
        BufferSlice {
            buf: self,
            start: range.start,
            len: range.end - range.start,
        }
    }

    /// A borrowed mutable sub-slice `self[range]` that can be passed to a
    /// kernel taking `&mut [T]`.
    public func sliceMut<a>(&a mut self, range: Range<uint>) -> BufferSliceMut<a, T> {
        if range.start > range.end || range.end > self.len {
            panicMsg("Buffer.sliceMut range out of bounds")
        }
        BufferSliceMut {
            buf: self,
            start: range.start,
            len: range.end - range.start,
        }
    }
}

implement<T: Plain> Drop for Buffer<T> {
    func drop(&mut self) {
        if self.handle != 0 {
            rtFreeBuffer(self.device.index, self.handle, self.id)
            self.handle = 0
        }
    }
}

/// Future returned by `buffer.download()`.
@mustUse("a GPU download does nothing unless awaited")
public struct Download<a, T: Plain> {
    buf: &a Buffer<T>
}

implement<a, T: Plain> Unpin for Download<a, T> {}

implement<a, T: Plain> Future for Download<a, T> {
    type Output = Result<Vec<T>>

    func poll(self: Pin<&mut Self>, _cx: &mut Context) -> Poll<Result<Vec<T>>> {
        let this = unsafe { self.getUncheckedMut() }
        Poll.Ready(this.buf.downloadBlocking())
    }
}

/// Borrowed read-only view into a `Buffer<T>` (`buf.slice(a..b)`).
public struct BufferSlice<a, T: Plain> {
    buf: &a Buffer<T>
    start: uint
    len: uint
}

implement<a, T: Plain> BufferSlice<a, T> {
    public func len(&self) -> uint { self.len }
    public func isEmpty(&self) -> bool { self.len == 0 }
}

/// Borrowed mutable view into a `Buffer<T>` (`buf.sliceMut(a..b)`).
public struct BufferSliceMut<a, T: Plain> {
    buf: &a mut Buffer<T>
    start: uint
    len: uint
}

implement<a, T: Plain> BufferSliceMut<a, T> {
    public func len(&self) -> uint { self.len }
    public func isEmpty(&self) -> bool { self.len == 0 }
}

implement<a, T: Plain> KernelArg<&a [T]> for &a Buffer<T> {
    func packArg(&self) -> PackedArg {
        PackedArg.deviceBuffer(self.handle, 0, self.len, sizeOf<T>(), false, self.id)
    }
}

implement<a, T: Plain> KernelArg<&a mut [T]> for &a mut Buffer<T> {
    func packArg(&self) -> PackedArg {
        PackedArg.deviceBuffer(self.handle, 0, self.len, sizeOf<T>(), true, self.id)
    }
}

implement<a, T: Plain> KernelArg<&a [T]> for BufferSlice<a, T> {
    func packArg(&self) -> PackedArg {
        PackedArg.deviceBuffer(self.buf.handle, self.start * sizeOf<T>(), self.len, sizeOf<T>(), false, self.buf.id)
    }
}

implement<a, b, T: Plain> KernelArg<&a [T]> for &a BufferSlice<b, T> {
    func packArg(&self) -> PackedArg {
        PackedArg.deviceBuffer(self.buf.handle, self.start * sizeOf<T>(), self.len, sizeOf<T>(), false, self.buf.id)
    }
}

implement<a, T: Plain> KernelArg<&a mut [T]> for BufferSliceMut<a, T> {
    func packArg(&self) -> PackedArg {
        PackedArg.deviceBuffer(self.buf.handle, self.start * sizeOf<T>(), self.len, sizeOf<T>(), true, self.buf.id)
    }
}

implement<a, b, T: Plain> KernelArg<&a mut [T]> for &a mut BufferSliceMut<b, T> {
    func packArg(&self) -> PackedArg {
        PackedArg.deviceBuffer(self.buf.handle, self.start * sizeOf<T>(), self.len, sizeOf<T>(), true, self.buf.id)
    }
}
