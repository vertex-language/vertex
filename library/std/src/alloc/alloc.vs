//! Default system allocator (`std/alloc`, Rust's `std::alloc`).
//!
//! Wraps libc's `malloc`, `free`, `realloc`, `calloc` and `posix_memalign`,
//! and exports `__vertex_alloc`, `__vertex_dealloc`, `__vertex_realloc` and
//! `__vertex_alloc_zeroed` for `alloc`.

package alloc

import { Layout, GlobalAlloc } from "core/alloc"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { copyNonoverlapping, writeBytes, nullMut } from "core/ptr"

unsafe extern "C" {
    func malloc(size: uint) -> *mut uint8
    func free(ptr: *mut uint8)
    func realloc(ptr: *mut uint8, size: uint) -> *mut uint8
    func calloc(nmemb: uint, size: uint) -> *mut uint8
    func posix_memalign(memptr: *mut *mut uint8, alignment: uint, size: uint) -> c_int
}

/// Minimum alignment guaranteed by system `malloc` on 64-bit platforms.
const MIN_ALIGN: uint = 16

/// The default memory allocator provided by the operating system.
public struct System

implement Copy for System {}
implement Clone for System {
    func clone(&self) -> System { System }
}
implement Default for System {
    func default() -> System { System }
}
implement Debug for System {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("System")
    }
}

unsafe func alignedMalloc(size: uint, align: uint) -> *mut uint8 {
    var out: *mut uint8 = nullMut<uint8>()
    let effectiveAlign = if align < 8 { 8 } else { align }
    let ret = unsafe { posix_memalign(&mut out as *mut *mut uint8, effectiveAlign, size) }
    if ret != 0 {
        nullMut<uint8>()
    } else {
        out
    }
}

implement GlobalAlloc for System {
    unsafe func alloc(&self, layout: Layout) -> *mut uint8 {
        let size = layout.size()
        let align = layout.align()
        if size == 0 {
            return layout.dangling()
        }
        if align <= MIN_ALIGN {
            unsafe { malloc(size) }
        } else {
            unsafe { alignedMalloc(size, align) }
        }
    }

    unsafe func dealloc(&self, ptr: *mut uint8, layout: Layout) {
        if layout.size() == 0 {
            return
        }
        unsafe { free(ptr) }
    }

    unsafe func allocZeroed(&self, layout: Layout) -> *mut uint8 {
        let size = layout.size()
        let align = layout.align()
        if size == 0 {
            return layout.dangling()
        }
        if align <= MIN_ALIGN {
            unsafe { calloc(size, 1) }
        } else {
            let ptr = unsafe { alignedMalloc(size, align) }
            if !ptr.isNull() {
                unsafe { writeBytes(ptr, 0u8, size) }
            }
            ptr
        }
    }

    unsafe func realloc(&self, ptr: *mut uint8, layout: Layout, newSize: uint) -> *mut uint8 {
        let align = layout.align()
        if align <= MIN_ALIGN {
            unsafe { realloc(ptr, newSize) }
        } else {
            let newPtr = unsafe { alignedMalloc(newSize, align) }
            if !newPtr.isNull() {
                let oldSize = layout.size()
                let copyLen = if oldSize < newSize { oldSize } else { newSize }
                unsafe {
                    copyNonoverlapping(ptr as *const uint8, newPtr, copyLen)
                    free(ptr)
                }
            }
            newPtr
        }
    }
}

@unsafe(exportName = "__vertex_alloc")
public unsafe extern "C" func vertexAlloc(size: uint, align: uint) -> *mut uint8 {
    let layout = unsafe { Layout.fromSizeAlignUnchecked(size, align) }
    let s = System
    unsafe { s.alloc(layout) }
}

@unsafe(exportName = "__vertex_dealloc")
public unsafe extern "C" func vertexDealloc(ptr: *mut uint8, size: uint, align: uint) {
    let layout = unsafe { Layout.fromSizeAlignUnchecked(size, align) }
    let s = System
    unsafe { s.dealloc(ptr, layout) }
}

@unsafe(exportName = "__vertex_realloc")
public unsafe extern "C" func vertexRealloc(
    ptr: *mut uint8,
    oldSize: uint,
    align: uint,
    newSize: uint
) -> *mut uint8 {
    let layout = unsafe { Layout.fromSizeAlignUnchecked(oldSize, align) }
    let s = System
    unsafe { s.realloc(ptr, layout, newSize) }
}

@unsafe(exportName = "__vertex_alloc_zeroed")
public unsafe extern "C" func vertexAllocZeroed(size: uint, align: uint) -> *mut uint8 {
    let layout = unsafe { Layout.fromSizeAlignUnchecked(size, align) }
    let s = System
    unsafe { s.allocZeroed(layout) }
}
