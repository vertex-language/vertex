/// Memory allocation APIs (`alloc/alloc`, Rust's `alloc::alloc`).
///
/// Reaches the program's global allocator through the extern symbols
/// `__vertex_alloc`, `__vertex_dealloc`, `__vertex_realloc` and
/// `__vertex_alloc_zeroed`. `std` supplies a default implementation over
/// `malloc`/`free`; `@noStd` programs can define their own.
package alloc

import { Layout, LayoutError, GlobalAlloc } from "core/alloc"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { Debug, Formatter, Error as FmtError } from "core/fmt"

unsafe extern "C" {
    @linkName("__vertex_alloc")
    func vertexAlloc(size: uint, align: uint) -> *mut uint8

    @linkName("__vertex_dealloc")
    func vertexDealloc(ptr: *mut uint8, size: uint, align: uint)

    @linkName("__vertex_realloc")
    func vertexRealloc(ptr: *mut uint8, oldSize: uint, align: uint, newSize: uint) -> *mut uint8

    @linkName("__vertex_alloc_zeroed")
    func vertexAllocZeroed(size: uint, align: uint) -> *mut uint8
}

/// Allocates memory with the global allocator.
public unsafe func alloc(layout: Layout) -> *mut uint8 {
    unsafe { vertexAlloc(layout.size(), layout.align()) }
}

/// Deallocates memory with the global allocator.
public unsafe func dealloc(ptr: *mut uint8, layout: Layout) {
    unsafe { vertexDealloc(ptr, layout.size(), layout.align()) }
}

/// Reallocates memory with the global allocator.
public unsafe func realloc(ptr: *mut uint8, layout: Layout, newSize: uint) -> *mut uint8 {
    unsafe { vertexRealloc(ptr, layout.size(), layout.align(), newSize) }
}

/// Allocates zero-initialized memory with the global allocator.
public unsafe func allocZeroed(layout: Layout) -> *mut uint8 {
    unsafe { vertexAllocZeroed(layout.size(), layout.align()) }
}

/// Signals a memory allocation error.
@trackCaller
public func handleAllocError(layout: Layout) -> never {
    panic("memory allocation of {} bytes failed", layout.size())
}

/// The global memory allocator.
public struct Global

implement Copy for Global {}
implement Clone for Global {
    func clone(&self) -> Global { Global }
}
implement Default for Global {
    func default() -> Global { Global }
}
implement Debug for Global {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("Global")?
    }
}

implement GlobalAlloc for Global {
    unsafe func alloc(&self, layout: Layout) -> *mut uint8 {
        unsafe { alloc(layout) }
    }

    unsafe func dealloc(&self, ptr: *mut uint8, layout: Layout) {
        unsafe { dealloc(ptr, layout) }
    }

    unsafe func allocZeroed(&self, layout: Layout) -> *mut uint8 {
        unsafe { allocZeroed(layout) }
    }

    unsafe func realloc(&self, ptr: *mut uint8, layout: Layout, newSize: uint) -> *mut uint8 {
        unsafe { realloc(ptr, layout, newSize) }
    }
}
