//! Reference-counted class utilities and weak references (`alloc/rc`).
//!
//! `Class` provides free-standing inspection and weak-reference functions
//! (`Class.strongCount`, `Class.weakCount`, `Class.ptrEq`, `Class.address`,
//! `Class.downgrade`) so they never collide with a class's own methods.
//! `Weak<T>` holds a non-owning reference to a class instance to break cycles.

package rc

import { Class } from "core"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { PhantomData } from "core/marker"
import { transmute } from "core/mem"
import { Drop } from "core/ops"
import { Option } from "core/option"
import { nullMut } from "core/ptr"

@intrinsic("class_strong_count")
func classStrongCount<T>(_c: &Class<T>) -> uint {
    0
}

@intrinsic("class_weak_count")
func classWeakCount<T>(_c: &Class<T>) -> uint {
    0
}

@intrinsic("class_ptr_eq")
func classPtrEq<T>(_a: &Class<T>, _b: &Class<T>) -> bool {
    false
}

@intrinsic("class_address")
func classAddress<T>(_c: &Class<T>) -> uint {
    0
}

@intrinsic("class_downgrade")
func classDowngrade<T>(_c: &Class<T>) -> *mut uint8 {
    nullMut<uint8>()
}

@intrinsic("class_weak_upgrade")
unsafe func classWeakUpgrade<T>(_ptr: *mut uint8) -> *mut uint8 {
    nullMut<uint8>()
}

@intrinsic("class_weak_clone")
unsafe func classWeakClone<T>(_ptr: *mut uint8) -> *mut uint8 {
    nullMut<uint8>()
}

@intrinsic("class_weak_drop")
unsafe func classWeakDrop<T>(_ptr: *mut uint8) {}

@intrinsic("class_weak_strong_count")
unsafe func classWeakStrongCount<T>(_ptr: *mut uint8) -> uint {
    0
}

@intrinsic("class_weak_weak_count")
unsafe func classWeakWeakCount<T>(_ptr: *mut uint8) -> uint {
    0
}

/// A non-owning reference to a heap-allocated `class` instance.
@lang("Weak")
public struct Weak<T> {
    ptr: *mut uint8
    marker: PhantomData<T>
}

implement<T> Weak<T> {
    /// Constructs a new empty `Weak<T>`, without allocating any memory.
    /// Calling `upgrade` on the returned value always gives `None`.
    public func new() -> Weak<T> {
        Weak { ptr: nullMut<uint8>(), marker: PhantomData }
    }

    /// Attempts to upgrade the `Weak` pointer to a strong class reference,
    /// returning `None` if the inner value has already been dropped.
    public func upgrade(&self) -> Option<T> {
        let raw = unsafe { classWeakUpgrade<T>(self.ptr) }
        if raw.isNull() {
            Option.None
        } else {
            Option.Some(unsafe { transmute<*mut uint8, T>(raw) })
        }
    }

    /// Gets the number of strong pointers pointing to this allocation.
    public func strongCount(&self) -> uint {
        unsafe { classWeakStrongCount<T>(self.ptr) }
    }

    /// Gets the number of `Weak` pointers pointing to this allocation.
    public func weakCount(&self) -> uint {
        unsafe { classWeakWeakCount<T>(self.ptr) }
    }

    /// Returns `true` if the two `Weak`s point to the same allocation.
    public func ptrEq(&self, other: &Weak<T>) -> bool {
        (self.ptr as uint) == (other.ptr as uint)
    }
}

implement<T> Default for Weak<T> {
    func default() -> Weak<T> {
        Weak.new()
    }
}

implement<T> Clone for Weak<T> {
    func clone(&self) -> Weak<T> {
        let ptr = unsafe { classWeakClone<T>(self.ptr) }
        Weak { ptr, marker: PhantomData }
    }
}

implement<T> Drop for Weak<T> {
    func drop(&mut self) {
        unsafe { classWeakDrop<T>(self.ptr) }
    }
}

implement<T> Class<T> {
    /// Returns the number of strong references to this class instance.
    public func strongCount(c: &Class<T>) -> uint {
        classStrongCount<T>(c)
    }

    /// Returns the number of weak references to this class instance.
    public func weakCount(c: &Class<T>) -> uint {
        classWeakCount<T>(c)
    }

    /// Returns `true` if `a` and `b` refer to the exact same class object.
    public func ptrEq(a: &Class<T>, b: &Class<T>) -> bool {
        classPtrEq<T>(a, b)
    }

    /// Returns the heap address of this class instance (for logging/debugging).
    public func address(c: &Class<T>) -> uint {
        classAddress<T>(c)
    }

    /// Creates a new `Weak` pointer to this class instance.
    public func downgrade(c: &Class<T>) -> Weak<Class<T>> {
        let ptr = classDowngrade<T>(c)
        Weak { ptr, marker: PhantomData }
    }
}
