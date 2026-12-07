//! Low-level growable heap buffer (`alloc/raw_vec`, Rust's `alloc::raw_vec`).

package raw_vec

import { Layout } from "core/alloc"
import { Send, Sync } from "core/marker"
import { alloc, dealloc, realloc, handleAllocError } from "alloc/alloc"
import { Drop } from "core/ops"
import { sizeOf, alignOf } from "core/mem"
import { panicMsg } from "core/panicking"

/// Minimum non-zero capacity for a `RawVec<T>`, matching Rust's heuristic.
func minNonZeroCap<T>() -> uint {
    let sz = sizeOf<T>()
    if sz == 1 {
        8
    } else if sz <= 1024 {
        4
    } else {
        1
    }
}

/// A low-level utility for more ergonomically allocating, reallocating, and
/// deallocating a buffer of memory on the heap without having to worry about
/// all the corner cases involved (including zero-sized types).
public struct RawVec<T> {
    ptr: *mut T
    cap: uint
}

unsafe implement<T: Send> Send for RawVec<T> {}
unsafe implement<T: Sync> Sync for RawVec<T> {}

implement<T> RawVec<T> {
    /// Creates the biggest possible `RawVec` (on the system heap) without
    /// allocating. If `T` has positive size, then this makes a `RawVec` with
    /// capacity `0`. If `T` is zero-sized, then it makes a `RawVec` with
    /// capacity `uint::MAX`.
    public func new() -> RawVec<T> {
        let cap = if sizeOf<T>() == 0 { !(0 as uint) } else { 0 }
        RawVec { ptr: alignOf<T>() as *mut T, cap }
    }

    /// Creates a `RawVec` with at least the specified capacity.
    public func withCapacity(capacity: uint) -> RawVec<T> {
        var v: RawVec<T> = RawVec.new()
        if capacity > 0 && sizeOf<T>() > 0 {
            v.growExact(0, capacity)
        }
        v
    }

    /// Gets a raw pointer to the start of the allocation.
    public func ptr(&self) -> *mut T {
        self.ptr
    }

    /// Gets the capacity of the allocation.
    public func capacity(&self) -> uint {
        if sizeOf<T>() == 0 {
            !(0 as uint)
        } else {
            self.cap
        }
    }

    /// Ensures that the buffer contains at least enough space to hold
    /// `len + additional` elements.
    public func reserve(&mut self, len: uint, additional: uint) {
        if sizeOf<T>() == 0 {
            return
        }
        if additional <= self.cap - len {
            return
        }
        let maxUsize = !(0 as uint)
        if additional > maxUsize - len {
            panicMsg("capacity overflow")
        }
        let required = len + additional
        let doubled = if self.cap <= maxUsize / 2 { self.cap * 2 } else { maxUsize }
        let minCap = minNonZeroCap<T>()
        var newCap = if doubled > required { doubled } else { required }
        if newCap < minCap {
            newCap = minCap
        }
        self.growExact(len, newCap)
    }

    /// Ensures exact capacity `newCap` (must be > `self.cap` and `sizeOf<T>() > 0`).
    func growExact(&mut self, _len: uint, newCap: uint) {
        let newLayout = match Layout.array<T>(newCap) {
            Result.Ok(l) => l
            Result.Err(_) => panicMsg("capacity overflow")
        }
        let raw = if self.cap == 0 {
            unsafe { alloc(newLayout) }
        } else {
            let oldLayout = unsafe {
                Layout.fromSizeAlignUnchecked(self.cap * sizeOf<T>(), alignOf<T>())
            }
            unsafe { realloc(self.ptr as *mut uint8, oldLayout, newLayout.size()) }
        }
        if raw.isNull() {
            handleAllocError(newLayout)
        }
        self.ptr = raw as *mut T
        self.cap = newCap
    }
}

implement<T> Drop for RawVec<T> {
    func drop(&mut self) {
        let elemSize = sizeOf<T>()
        if elemSize != 0 && self.cap != 0 {
            let layout = unsafe {
                Layout.fromSizeAlignUnchecked(self.cap * elemSize, alignOf<T>())
            }
            unsafe { dealloc(self.ptr as *mut uint8, layout) }
        }
    }
}
