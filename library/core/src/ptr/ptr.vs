/// Manually manage memory through raw pointers (`core/ptr`).
package ptr

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Option } from "core/option"
import {
    copy as intrinsicCopy,
    copyNonoverlapping as intrinsicCopyNonoverlapping,
    writeBytes as intrinsicWriteBytes,
    volatileLoad,
    volatileStore,
    readViaCopy,
    writeViaMove,
    sizeOf,
    alignOf
} from "core/intrinsics"
import { fromRawParts as sliceFromRawPartsRef, fromRawPartsMut as sliceFromRawPartsMutRef } from "core/slice"
import { MaybeUninit } from "core/mem"

/// `p` moved by `bytes`, wrapping, as pointer arithmetic: the result keeps
/// `p`'s provenance and, on a GPU, its memory space (group or device),
/// which a round trip through `uint` loses. The body runs only in the
/// interpreter.
@intrinsic("ptr_add_bytes")
func addBytes<T>(p: *const T, bytes: uint) -> *const T {
    ((p as uint).wrappingAdd(bytes)) as *const T
}

/// Creates a null raw pointer.
public func null<T>() -> *const T {
    0 as uint as *const T
}

/// Creates a null mutable raw pointer.
public func nullMut<T>() -> *mut T {
    0 as uint as *mut T
}

/// Executes the destructor (if any) of the pointed-to value.
@lang("dropInPlace")
public unsafe func dropInPlace<T>(_toDrop: *mut T) {}

/// Reads the value from `src` without moving it.
public unsafe func read<T>(src: *const T) -> T {
    unsafe { readViaCopy(src) }
}

/// Reads the value from `src` without moving it, allowing unaligned pointers.
public unsafe func readUnaligned<T>(src: *const T) -> T {
    var tmp: MaybeUninit<T> = MaybeUninit.uninit()
    unsafe {
        copyNonoverlapping(src as *const uint8, tmp.asMutPtr() as *mut uint8, sizeOf<T>())
        tmp.assumeInit()
    }
}

/// Overwrites a memory location with the given value without reading or
/// dropping the old value.
public unsafe func write<T>(dst: *mut T, src: T) {
    unsafe { writeViaMove(dst, src) }
}

/// Overwrites a memory location with `src` without requiring alignment.
public unsafe func writeUnaligned<T>(dst: *mut T, src: T) {
    let tmp = MaybeUninit.new(src)
    unsafe {
        copyNonoverlapping(tmp.asPtr() as *const uint8, dst as *mut uint8, sizeOf<T>())
    }
}

/// Forms a raw slice pointer from a data pointer and a length.
public func sliceFromRawParts<T>(data: *const T, len: uint) -> *const [T] {
    unsafe { sliceFromRawPartsRef(data, len) as *const [T] }
}

/// Forms a mutable raw slice pointer from a data pointer and a length.
public func sliceFromRawPartsMut<T>(data: *mut T, len: uint) -> *mut [T] {
    unsafe { sliceFromRawPartsMutRef(data, len) as *mut [T] }
}

/// Compares two pointers by their addresses only.
public func addrEq<T, U>(p: *const T, q: *const U) -> bool {
    (p as uint) == (q as uint)
}

/// Compares two pointers for equality.
public func eq<T>(a: *const T, b: *const T) -> bool {
    (a as uint) == (b as uint)
}

/// Performs a volatile read of the value from `src` without moving it.
public unsafe func readVolatile<T>(src: *const T) -> T {
    unsafe { volatileLoad(src) }
}

/// Performs a volatile write of a memory location with the given value.
public unsafe func writeVolatile<T>(dst: *mut T, src: T) {
    unsafe { volatileStore(dst, src) }
}

/// Copies `count * sizeOf<T>()` bytes from `src` to `dst`. The source and
/// destination may overlap.
public unsafe func copy<T>(src: *const T, dst: *mut T, count: uint) {
    unsafe { intrinsicCopy(src, dst, count) }
}

/// Copies `count * sizeOf<T>()` bytes from `src` to `dst`. The source and
/// destination must *not* overlap.
public unsafe func copyNonoverlapping<T>(src: *const T, dst: *mut T, count: uint) {
    unsafe { intrinsicCopyNonoverlapping(src, dst, count) }
}

/// Sets `count * sizeOf<T>()` bytes of memory starting at `dst` to `val`.
public unsafe func writeBytes<T>(dst: *mut T, val: uint8, count: uint) {
    unsafe { intrinsicWriteBytes(dst, val, count) }
}

/// Swaps the values at two mutable locations of the same type.
public unsafe func swap<T>(x: *mut T, y: *mut T) {
    unsafe {
        let tmp = read(x as *const T)
        write(x, read(y as *const T))
        write(y, tmp)
    }
}

/// Moves `src` into the pointed `dst`, returning the previous `dst` value.
public unsafe func replace<T>(dst: *mut T, src: T) -> T {
    unsafe {
        let prev = read(dst as *const T)
        write(dst, src)
        prev
    }
}

/// `*mut T` that is guaranteed to be non-null.
public struct NonNull<T> {
    pointer: *mut T
}

implement<T> Copy for NonNull<T> {}

implement<T> Clone for NonNull<T> {
    func clone(&self) -> NonNull<T> { *self }
}

implement<T> NonNull<T> {
    public unsafe func newUnchecked(ptr: *mut T) -> NonNull<T> {
        NonNull { pointer: ptr }
    }

    public func new(ptr: *mut T) -> Option<NonNull<T>> {
        if (ptr as uint) == 0 {
            Option.None
        } else {
            Option.Some(NonNull { pointer: ptr })
        }
    }

    public func asPtr(self) -> *mut T {
        self.pointer
    }

    public unsafe func asRef<a>(&self) -> &a T {
        unsafe { &*self.pointer }
    }

    public unsafe func asMut<a>(&mut self) -> &a mut T {
        unsafe { &mut *self.pointer }
    }
}

// Methods on raw pointers (Rust's `impl<T> *const T` and `*mut T`).

implement<T> *const T {
    /// Returns `true` if the pointer is null.
    @intrinsic("ptr_is_null")
    public func isNull(self) -> bool {
        self as uint == 0
    }

    /// The pointer `count` elements after this one.
    @intrinsic("ptr_add")
    public unsafe func add(self, count: uint) -> *const T {
        addBytes(self, count * sizeOf<T>())
    }

    /// The pointer `count` elements before this one.
    public unsafe func sub(self, count: uint) -> *const T {
        addBytes(self, (0 as uint).wrappingSub(count.wrappingMul(sizeOf<T>())))
    }

    /// Calculates the offset from a pointer in units of `T`.
    public unsafe func offset(self, count: int) -> *const T {
        addBytes(self, (count as uint).wrappingMul(sizeOf<T>()))
    }

    /// Calculates the distance between two pointers in units of `T`.
    public unsafe func offsetFrom(self, origin: *const T) -> int {
        let diff = (self as uint).wrappingSub(origin as uint) as int
        let sz = sizeOf<T>() as int
        diff / sz
    }

    /// Adds an unsigned offset in bytes to a pointer.
    public unsafe func byteAdd(self, count: uint) -> *const T {
        addBytes(self, count)
    }

    /// Subtracts an unsigned offset in bytes from a pointer.
    public unsafe func byteSub(self, count: uint) -> *const T {
        addBytes(self, (0 as uint).wrappingSub(count))
    }

    /// Adds a signed offset in bytes to a pointer.
    public unsafe func byteOffset(self, count: int) -> *const T {
        addBytes(self, count as uint)
    }

    /// Casts to a pointer of another type.
    public func cast<U>(self) -> *const U {
        self as *const U
    }

    /// Changes constness without changing the type.
    public func castMut(self) -> *mut T {
        self as *mut T
    }

    /// Reads the value without moving it.
    public unsafe func read(self) -> T {
        unsafe { read(self) }
    }

    /// Reads the value without requiring alignment.
    public unsafe func readUnaligned(self) -> T {
        unsafe { readUnaligned(self) }
    }

    /// Copies `count` elements from `self` to `dest` (may overlap).
    public unsafe func copyTo(self, dest: *mut T, count: uint) {
        unsafe { copy(self, dest, count) }
    }

    /// Copies `count` elements from `self` to `dest` (must not overlap).
    public unsafe func copyToNonoverlapping(self, dest: *mut T, count: uint) {
        unsafe { copyNonoverlapping(self, dest, count) }
    }

    /// Returns whether the pointer is properly aligned for `T`.
    public func isAligned(self) -> bool {
        let a = alignOf<T>()
        ((self as uint) & (a - 1)) == 0
    }

    /// Computes the number of elements to add to align the pointer to `align`.
    public func alignOffset(self, align: uint) -> uint {
        let sz = sizeOf<T>()
        if sz == 0 {
            return if ((self as uint) % align) == 0 { 0 } else { uint.MAX }
        }
        let rem = (self as uint) % align
        if rem == 0 {
            return 0
        }
        let need = align - rem
        if need % sz == 0 {
            need / sz
        } else {
            // Walk up to `align` steps to find a multiple of `sz` congruent to `need (mod align)`.
            var step: uint = 1
            while step < align {
                if (((self as uint) + step * sz) % align) == 0 {
                    return step
                }
                step += 1
            }
            uint.MAX
        }
    }
}

implement<T> *mut T {
    /// Returns `true` if the pointer is null.
    @intrinsic("ptr_is_null")
    public func isNull(self) -> bool {
        self as uint == 0
    }

    /// The pointer `count` elements after this one.
    @intrinsic("ptr_add")
    public unsafe func add(self, count: uint) -> *mut T {
        addBytes(self as *const T, count * sizeOf<T>()) as *mut T
    }

    /// The pointer `count` elements before this one.
    public unsafe func sub(self, count: uint) -> *mut T {
        addBytes(self as *const T, (0 as uint).wrappingSub(count.wrappingMul(sizeOf<T>()))) as *mut T
    }

    /// Calculates the offset from a pointer in units of `T`.
    public unsafe func offset(self, count: int) -> *mut T {
        addBytes(self as *const T, (count as uint).wrappingMul(sizeOf<T>())) as *mut T
    }

    /// Calculates the distance between two pointers in units of `T`.
    public unsafe func offsetFrom(self, origin: *const T) -> int {
        unsafe { (self as *const T).offsetFrom(origin) }
    }

    /// Adds an unsigned offset in bytes to a pointer.
    public unsafe func byteAdd(self, count: uint) -> *mut T {
        addBytes(self as *const T, count) as *mut T
    }

    /// Subtracts an unsigned offset in bytes from a pointer.
    public unsafe func byteSub(self, count: uint) -> *mut T {
        addBytes(self as *const T, (0 as uint).wrappingSub(count)) as *mut T
    }

    /// Adds a signed offset in bytes to a pointer.
    public unsafe func byteOffset(self, count: int) -> *mut T {
        addBytes(self as *const T, count as uint) as *mut T
    }

    /// Casts to a pointer of another type.
    public func cast<U>(self) -> *mut U {
        self as *mut U
    }

    /// Changes constness without changing the type.
    public func castConst(self) -> *const T {
        self as *const T
    }

    /// Reads the value without moving it.
    public unsafe func read(self) -> T {
        unsafe { read(self as *const T) }
    }

    /// Reads the value without requiring alignment.
    public unsafe func readUnaligned(self) -> T {
        unsafe { readUnaligned(self as *const T) }
    }

    /// Overwrites the value without reading or dropping the old one.
    public unsafe func write(self, value: T) {
        unsafe { write(self, value) }
    }

    /// Overwrites the value without requiring alignment.
    public unsafe func writeUnaligned(self, value: T) {
        unsafe { writeUnaligned(self, value) }
    }

    /// Sets `count * sizeOf<T>()` bytes to `val`.
    public unsafe func writeBytes(self, val: uint8, count: uint) {
        unsafe { writeBytes(self, val, count) }
    }

    /// Copies `count` elements from `self` to `dest` (may overlap).
    public unsafe func copyTo(self, dest: *mut T, count: uint) {
        unsafe { copy(self as *const T, dest, count) }
    }

    /// Copies `count` elements from `self` to `dest` (must not overlap).
    public unsafe func copyToNonoverlapping(self, dest: *mut T, count: uint) {
        unsafe { copyNonoverlapping(self as *const T, dest, count) }
    }

    /// Copies `count` elements from `src` to `self` (may overlap).
    public unsafe func copyFrom(self, src: *const T, count: uint) {
        unsafe { copy(src, self, count) }
    }

    /// Copies `count` elements from `src` to `self` (must not overlap).
    public unsafe func copyFromNonoverlapping(self, src: *const T, count: uint) {
        unsafe { copyNonoverlapping(src, self, count) }
    }

    /// Executes the destructor of the pointed-to value.
    public unsafe func dropInPlace(self) {
        unsafe { dropInPlace(self) }
    }

    /// Swaps the value pointed to by `self` with `with`.
    public unsafe func swap(self, with: *mut T) {
        unsafe { swap(self, with) }
    }

    /// Returns whether the pointer is properly aligned for `T`.
    public func isAligned(self) -> bool {
        (self as *const T).isAligned()
    }

    /// Computes the number of elements to add to align the pointer to `align`.
    public func alignOffset(self, align: uint) -> uint {
        (self as *const T).alignOffset(align)
    }
}

implement<T> Clone for *const T {
    func clone(&self) -> *const T { *self }
}

implement<T> Clone for *mut T {
    func clone(&self) -> *mut T { *self }
}

implement<T> PartialEq for *const T {
    func eq(&self, other: &*const T) -> bool { (*self as uint) == (*other as uint) }
}

implement<T> Eq for *const T {}

implement<T> PartialEq for *mut T {
    func eq(&self, other: &*mut T) -> bool { (*self as uint) == (*other as uint) }
}

implement<T> Eq for *mut T {}
