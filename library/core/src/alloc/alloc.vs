//! Memory allocation APIs (`core/alloc`, Rust's `core::alloc`).

package alloc

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Result } from "core/result"
import { Display, Debug, Formatter, Result as FmtResult } from "core/fmt"
import { sizeOf, alignOf, sizeOfVal, alignOfVal } from "core/mem"
import { copyNonoverlapping, writeBytes } from "core/ptr"

/// The parameters given to `Layout.fromSizeAlign` or some other `Layout`
/// constructor do not satisfy its documented constraints.
public struct LayoutError

implement Copy for LayoutError {}
implement Clone for LayoutError {
    func clone(&self) -> LayoutError { LayoutError }
}
implement PartialEq for LayoutError {
    func eq(&self, _other: &LayoutError) -> bool { true }
}
implement Eq for LayoutError {}

implement Debug for LayoutError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("LayoutError")
    }
}

implement Display for LayoutError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("invalid parameters to Layout.fromSizeAlign")
    }
}

/// Layout of a block of memory.
public struct Layout {
    size: uint
    align: uint
}

implement Copy for Layout {}
implement Clone for Layout {
    func clone(&self) -> Layout { *self }
}
implement PartialEq for Layout {
    func eq(&self, other: &Layout) -> bool {
        self.size == other.size && self.align == other.align
    }
}
implement Eq for Layout {}

implement Debug for Layout {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("Layout { size: ")?
        Display.fmt(&self.size, f)?
        f.writeStr(", align: ")?
        Display.fmt(&self.align, f)?
        f.writeStr(" }")
    }
}

func isPowerOfTwo(x: uint) -> bool {
    x != 0 && (x & (x - 1)) == 0
}

implement Layout {
    /// Constructs a `Layout` from a given `size` and `align`, or returns
    /// `Err(LayoutError)` if any of the following conditions are not met:
    /// - `align` must not be zero,
    /// - `align` must be a power of two,
    /// - `size`, when rounded up to the nearest multiple of `align`, must not
    ///   overflow `int` (i.e. `isize::MAX`).
    public func fromSizeAlign(size: uint, align: uint) -> Result<Layout, LayoutError> {
        if !isPowerOfTwo(align) {
            return Result.Err(LayoutError)
        }
        let maxSize = ((!(0 as uint)) >> 1) - (align - 1)
        if size > maxSize {
            return Result.Err(LayoutError)
        }
        Result.Ok(Layout { size, align })
    }

    /// Creates a layout, bypassing all checks.
    public unsafe func fromSizeAlignUnchecked(size: uint, align: uint) -> Layout {
        Layout { size, align }
    }

    /// Constructs a `Layout` suitable for holding a value of type `T`.
    public func new<T>() -> Layout {
        Layout { size: sizeOf<T>(), align: alignOf<T>() }
    }

    /// Constructs a `Layout` suitable for holding the pointed-to value `val`
    /// (supports dynamically sized types such as `dyn Trait` and slices).
    public func forValue<T>(val: &T) -> Layout {
        Layout { size: sizeOfVal(val), align: alignOfVal(val) }
    }

    /// Constructs a `Layout` describing the record for `[T; n]`.
    public func array<T>(n: uint) -> Result<Layout, LayoutError> {
        let elemSize = sizeOf<T>()
        let align = alignOf<T>()
        if elemSize == 0 {
            return Result.Ok(Layout { size: 0, align })
        }
        let maxElems = (((!(0 as uint)) >> 1) - (align - 1)) / elemSize
        if n > maxElems {
            return Result.Err(LayoutError)
        }
        Result.Ok(Layout { size: elemSize * n, align })
    }

    /// The minimum size in bytes for a memory block of this layout.
    public func size(&self) -> uint {
        self.size
    }

    /// The minimum byte alignment for a memory block of this layout.
    public func align(&self) -> uint {
        self.align
    }

    /// Creates a dangling, well-aligned pointer for this layout.
    public func dangling(&self) -> *mut uint8 {
        self.align as *mut uint8
    }
}

/// A memory allocator that can be registered as the standard library's default.
public unsafe trait GlobalAlloc {
    /// Allocate memory as described by the given `layout`.
    unsafe func alloc(&self, layout: Layout) -> *mut uint8

    /// Deallocate the block of memory at the given `ptr` pointer with the given `layout`.
    unsafe func dealloc(&self, ptr: *mut uint8, layout: Layout)

    /// Behaves like `alloc`, but also ensures that the contents are set to zero.
    unsafe func allocZeroed(&self, layout: Layout) -> *mut uint8 {
        let size = layout.size()
        let ptr = unsafe { self.alloc(layout) }
        if !ptr.isNull() {
            unsafe { writeBytes(ptr, 0u8, size) }
        }
        ptr
    }

    /// Shrink or grow a block of memory to the given `newSize`.
    unsafe func realloc(&self, ptr: *mut uint8, layout: Layout, newSize: uint) -> *mut uint8 {
        let newLayout = unsafe { Layout.fromSizeAlignUnchecked(newSize, layout.align()) }
        let newPtr = unsafe { self.alloc(newLayout) }
        if !newPtr.isNull() {
            let oldSize = layout.size()
            let copyLen = if oldSize < newSize { oldSize } else { newSize }
            unsafe {
                copyNonoverlapping(ptr as *const uint8, newPtr, copyLen)
                self.dealloc(ptr, layout)
            }
        }
        newPtr
    }
}
