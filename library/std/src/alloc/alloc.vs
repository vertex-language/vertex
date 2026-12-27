/// Default system allocator (`std/alloc`, Rust's `std::alloc`) with a
/// zero-dependency thread-local size-class freelist cache for small blocks
/// (≤ 2048 bytes, 8 power-of-2 buckets, ≤ 32 cached blocks per bucket).
///
/// Wraps libc's `malloc`, `free`, `realloc`, `calloc` and `posix_memalign`
/// (on Windows, the C runtime's `_aligned_malloc` and `_aligned_free`), and
/// exports `__vertex_alloc`, `__vertex_dealloc`, `__vertex_realloc` and
/// `__vertex_alloc_zeroed` for `alloc`.
package alloc

import { Layout, GlobalAlloc } from "core/alloc"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { copyNonoverlapping, writeBytes, nullMut } from "core/ptr"
import { sizeOf } from "core/mem"
import { AtomicUint, Ordering } from "core/sync/atomic"
@cfg(target_os = "windows")
import "std/sys"

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
type PthreadKey = uint
@cfg(any(target_os = "linux", target_os = "android", target_os = "windows"))
type PthreadKey = uint32

unsafe extern "C" {
    func malloc(size: uint) -> *mut uint8
    func free(ptr: *mut uint8)
    func realloc(ptr: *mut uint8, size: uint) -> *mut uint8
    func calloc(nmemb: uint, size: uint) -> *mut uint8
}

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func posix_memalign(memptr: *mut *mut uint8, alignment: uint, size: uint) -> c_int
    func pthread_key_create(key: *mut PthreadKey, destructor: unsafe extern "C" func(*mut uint8)) -> c_int
    func pthread_setspecific(key: PthreadKey, value: *const uint8) -> c_int
}

// Windows: over-aligned blocks come from the C runtime's aligned heap and go
// back to it, and the thread cache's key is a fiber-local slot, whose
// callback runs when a thread exits.
@cfg(target_os = "windows")
unsafe extern "C" {
    func _aligned_malloc(size: uint, alignment: uint) -> *mut uint8
    func _aligned_free(ptr: *mut uint8)
}

@cfg(target_os = "windows")
unsafe func pthread_key_create(key: *mut PthreadKey, destructor: unsafe extern "C" func(*mut uint8)) -> c_int {
    unsafe { *key = sys.FlsAlloc(destructor) }
    0
}

@cfg(target_os = "windows")
unsafe func pthread_setspecific(key: PthreadKey, value: *const uint8) -> c_int {
    let _ = unsafe { sys.FlsSetValue(key, value as *mut uint8) }
    0
}

/// Frees a block that `alignedMalloc` returned.
@cfg(target_os = "windows")
unsafe func alignedFree(ptr: *mut uint8) {
    unsafe { _aligned_free(ptr) }
}

@cfg(not(target_os = "windows"))
unsafe func alignedFree(ptr: *mut uint8) {
    unsafe { free(ptr) }
}

/// Minimum alignment guaranteed by system `malloc` on 64-bit platforms.
const MIN_ALIGN: uint = 16

/// Small-object thread-local cache parameters: 8 power-of-2 size classes
/// (16, 32, 64, 128, 256, 512, 1024, 2048 bytes), up to 32 blocks per class.
const NUM_CLASSES: uint = 8
const MAX_CACHE_SIZE: uint = 2048
const MAX_PER_CLASS: uint = 32
const CACHE_DESTROYED: uint = 1

struct ThreadCache {
    heads: [*mut uint8; 8]
    counts: [uint; 8]
}

const KEY_UNINIT: uint = 0
const KEY_INITING: uint = 1
const KEY_READY: uint = 2

static KEY_STATE: AtomicUint = AtomicUint.new(0)
static KEY_VAL: AtomicUint = AtomicUint.new(0)

@threadLocal
static var TLS_CACHE: uint = 0

func sizeClass(size: uint) -> uint {
    if size <= 64 {
        if size <= 16 { 0 } else if size <= 32 { 1 } else { 2 }
    } else if size <= 512 {
        if size <= 128 { 3 } else if size <= 256 { 4 } else { 5 }
    } else {
        if size <= 1024 { 6 } else { 7 }
    }
}

func classSize(cls: uint) -> uint {
    16 << cls
}

unsafe extern "C" func destroyThreadCache(raw: *mut uint8) {
    unsafe { TLS_CACHE = CACHE_DESTROYED }
    if raw.isNull() {
        return
    }
    let cache = raw as *mut ThreadCache
    var cls: uint = 0
    while cls < NUM_CLASSES {
        var cur = unsafe { (*cache).heads[cls] }
        while !cur.isNull() {
            let next = unsafe { *(cur as *const *mut uint8) }
            unsafe { free(cur) }
            cur = next
        }
        cls += 1
    }
    unsafe { free(raw) }
}

func ensureTlsKey() -> PthreadKey {
    if KEY_STATE.load(Ordering.Acquire) != KEY_READY {
        if KEY_STATE.compareExchange(KEY_UNINIT, KEY_INITING, Ordering.AcqRel, Ordering.Acquire).isOk() {
            var k: PthreadKey = 0
            let _ = unsafe { pthread_key_create(&mut k as *mut PthreadKey, destroyThreadCache) }
            KEY_VAL.store(k as uint, Ordering.Release)
            KEY_STATE.store(KEY_READY, Ordering.Release)
        } else {
            while KEY_STATE.load(Ordering.Acquire) != KEY_READY {}
        }
    }
    KEY_VAL.load(Ordering.Acquire) as PthreadKey
}

func initThreadCache() -> *mut ThreadCache {
    let key = ensureTlsKey()
    let raw = unsafe { calloc(1, sizeOf<ThreadCache>()) }
    if raw.isNull() {
        return nullMut<ThreadCache>()
    }
    let cache = raw as *mut ThreadCache
    unsafe { TLS_CACHE = cache as uint }
    let _ = unsafe { pthread_setspecific(key, raw as *const uint8) }
    cache
}

func getThreadCache() -> *mut ThreadCache {
    let addr = unsafe { TLS_CACHE }
    if addr > CACHE_DESTROYED {
        return addr as *mut ThreadCache
    }
    if addr == CACHE_DESTROYED {
        return nullMut<ThreadCache>()
    }
    initThreadCache()
}

/// The default memory allocator provided by the operating system, accelerated
/// by a per-thread small-object freelist cache.
public struct System

implement Copy for System {}
implement Clone for System {
    func clone(&self) -> System { System }
}
implement Default for System {
    func default() -> System { System }
}
implement Debug for System {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("System")?
    }
}

@cfg(target_os = "windows")
unsafe func alignedMalloc(size: uint, align: uint) -> *mut uint8 {
    unsafe { _aligned_malloc(size, align) }
}

@cfg(not(target_os = "windows"))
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
        if align <= MIN_ALIGN && size <= MAX_CACHE_SIZE {
            let cls = sizeClass(size)
            let cache = getThreadCache()
            if !cache.isNull() {
                let head = unsafe { (*cache).heads[cls] }
                if !head.isNull() {
                    unsafe {
                        (*cache).heads[cls] = *(head as *const *mut uint8)
                        (*cache).counts[cls] -= 1
                    }
                    return head
                }
            }
            return unsafe { malloc(classSize(cls)) }
        }
        if align <= MIN_ALIGN {
            unsafe { malloc(size) }
        } else {
            unsafe { alignedMalloc(size, align) }
        }
    }

    unsafe func dealloc(&self, ptr: *mut uint8, layout: Layout) {
        let size = layout.size()
        if size == 0 {
            return
        }
        if layout.align() <= MIN_ALIGN && size <= MAX_CACHE_SIZE {
            let cls = sizeClass(size)
            let cache = getThreadCache()
            if !cache.isNull() && unsafe { (*cache).counts[cls] } < MAX_PER_CLASS {
                unsafe {
                    *(ptr as *mut *mut uint8) = (*cache).heads[cls]
                    (*cache).heads[cls] = ptr
                    (*cache).counts[cls] += 1
                }
                return
            }
        }
        if layout.align() <= MIN_ALIGN {
            unsafe { free(ptr) }
        } else {
            unsafe { alignedFree(ptr) }
        }
    }

    unsafe func allocZeroed(&self, layout: Layout) -> *mut uint8 {
        let size = layout.size()
        let align = layout.align()
        if size == 0 {
            return layout.dangling()
        }
        if align <= MIN_ALIGN && size <= MAX_CACHE_SIZE {
            let ptr = unsafe { self.alloc(layout) }
            if !ptr.isNull() {
                unsafe { writeBytes(ptr, 0, size) }
            }
            return ptr
        }
        if align <= MIN_ALIGN {
            unsafe { calloc(size, 1) }
        } else {
            let ptr = unsafe { alignedMalloc(size, align) }
            if !ptr.isNull() {
                unsafe { writeBytes(ptr, 0, size) }
            }
            ptr
        }
    }

    unsafe func realloc(&self, ptr: *mut uint8, layout: Layout, newSize: uint) -> *mut uint8 {
        let oldSize = layout.size()
        let align = layout.align()
        if align <= MIN_ALIGN && oldSize > 0 && oldSize <= MAX_CACHE_SIZE && newSize > 0 && newSize <= MAX_CACHE_SIZE {
            if sizeClass(oldSize) == sizeClass(newSize) {
                return ptr
            }
        }
        if align <= MIN_ALIGN && (oldSize <= MAX_CACHE_SIZE || newSize <= MAX_CACHE_SIZE) {
            let newLayout = unsafe { Layout.fromSizeAlignUnchecked(newSize, align) }
            let newPtr = unsafe { self.alloc(newLayout) }
            if !newPtr.isNull() {
                let copyLen = if oldSize < newSize { oldSize } else { newSize }
                if copyLen > 0 {
                    unsafe { copyNonoverlapping(ptr as *const uint8, newPtr, copyLen) }
                }
                unsafe { self.dealloc(ptr, layout) }
            }
            return newPtr
        }
        if align <= MIN_ALIGN {
            unsafe { realloc(ptr, newSize) }
        } else {
            let newPtr = unsafe { alignedMalloc(newSize, align) }
            if !newPtr.isNull() {
                let copyLen = if oldSize < newSize { oldSize } else { newSize }
                unsafe {
                    copyNonoverlapping(ptr as *const uint8, newPtr, copyLen)
                    alignedFree(ptr)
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
