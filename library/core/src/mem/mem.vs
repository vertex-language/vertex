//! Basic functions for dealing with memory (`core/mem`).

package mem

import { Default } from "core/default"
import { Deref, DerefMut } from "core/ops"
import {
    sizeOf as intrinsicSizeOf,
    alignOf as intrinsicAlignOf,
    sizeOfVal as intrinsicSizeOfVal,
    alignOfVal as intrinsicAlignOfVal,
    needsDrop as intrinsicNeedsDrop,
    transmute as intrinsicTransmute
} from "core/intrinsics"
import { read as ptrRead, write as ptrWrite } from "core/ptr"

/// A wrapper to inhibit the compiler from automatically calling `T`'s destructor.
@lang("ManuallyDrop")
public struct ManuallyDrop<T> {
    value: T
}

implement<T> ManuallyDrop<T> {
    public func new(value: T) -> ManuallyDrop<T> {
        ManuallyDrop { value }
    }

    public func intoInner(slot: ManuallyDrop<T>) -> T {
        slot.value
    }

    public unsafe func take(slot: &mut ManuallyDrop<T>) -> T {
        unsafe { ptrRead(&slot.value as *const T) }
    }
}

implement<T> Deref for ManuallyDrop<T> {
    type Target = T
    func deref(&self) -> &T { &self.value }
}

implement<T> DerefMut for ManuallyDrop<T> {
    func derefMut(&mut self) -> &mut T { &mut self.value }
}

/// Returns the size of a type in bytes.
public func sizeOf<T>() -> uint {
    intrinsicSizeOf<T>()
}

/// Returns the ABI-required minimum alignment of a type in bytes.
public func alignOf<T>() -> uint {
    intrinsicAlignOf<T>()
}

/// Returns the size of the pointed-to value in bytes (supports `dyn Trait` and slices).
public func sizeOfVal<T>(val: &T) -> uint {
    intrinsicSizeOfVal(val)
}

/// Returns the ABI-required minimum alignment of the pointed-to value in bytes.
public func alignOfVal<T>(val: &T) -> uint {
    intrinsicAlignOfVal(val)
}

/// Returns `true` if dropping values of type `T` matters.
public func needsDrop<T>() -> bool {
    intrinsicNeedsDrop<T>()
}

/// Reinterprets the bits of a value of one type as another type.
public unsafe func transmute<Src, Dst>(src: Src) -> Dst {
    unsafe { intrinsicTransmute<Src, Dst>(src) }
}

/// Disposes of a value.
public func drop<T>(_x: T) {}

/// Takes ownership and "forgets" about the value without running its destructor.
public func forget<T>(t: T) {
    let _ = ManuallyDrop.new(t)
}

/// Swaps the values at two mutable locations, without deinitializing either one.
public func swap<T>(x: &mut T, y: &mut T) {
    unsafe {
        let px = x as *mut T
        let py = y as *mut T
        let tmp = ptrRead(px as *const T)
        ptrWrite(px, ptrRead(py as *const T))
        ptrWrite(py, tmp)
    }
}

/// Moves `src` into the referenced `dest`, returning the previous `dest` value.
public func replace<T>(dest: &mut T, src: T) -> T {
    unsafe {
        let pd = dest as *mut T
        let prev = ptrRead(pd as *const T)
        ptrWrite(pd, src)
        prev
    }
}

/// Replaces `dest` with the default value of type `T`, returning the previous value.
public func take<T: Default>(dest: &mut T) -> T {
    replace(dest, T.default())
}

/// Memory for a `T` that may not hold a valid value yet (Rust's
/// `MaybeUninit`). Building an array element by element, or reading into a
/// buffer without zeroing it first, starts from one of these.
public union MaybeUninit<T> {
    uninit: ()
    value: ManuallyDrop<T>
}

implement<T> MaybeUninit<T> {
    /// Memory for a `T`, not initialized.
    public func uninit() -> MaybeUninit<T> {
        MaybeUninit { uninit: () }
    }

    /// Memory holding `value`.
    public func new(value: T) -> MaybeUninit<T> {
        MaybeUninit { value: ManuallyDrop.new(value) }
    }

    /// A pointer to the memory, for writing the value in place.
    public func asPtr(&self) -> *const T {
        self as *const MaybeUninit<T> as *const T
    }

    /// A mutable pointer to the memory, for writing the value in place.
    public func asMutPtr(&mut self) -> *mut T {
        self as *mut MaybeUninit<T> as *mut T
    }

    /// Stores `value`, and returns a reference to it. Doesn't drop what was
    /// there before.
    public func write(&mut self, value: T) -> &mut T {
        unsafe {
            ptrWrite(self.asMutPtr(), value)
            &mut *self.asMutPtr()
        }
    }

    /// The value. The memory must have been initialized.
    public unsafe func assumeInit(self) -> T {
        unsafe { ptrRead(self.asPtr()) }
    }
}
