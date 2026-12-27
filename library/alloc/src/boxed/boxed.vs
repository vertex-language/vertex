/// The `Box<T>` type for heap allocation (`alloc/boxed`, Rust's `alloc::boxed`).
package boxed

import { From } from "core/convert"
import { Layout } from "core/alloc"
import { Send, Sync } from "core/marker"
import { alloc, dealloc, handleAllocError } from "alloc/alloc"
import { Deref, DerefMut, Drop } from "core/ops"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Default } from "core/default"
import { Display, Debug, Formatter, Error as FmtError } from "core/fmt"
import { Hash, Hasher } from "core/hash"
import { Option } from "core/option"
import { sizeOf, alignOf, forget } from "core/mem"
import { read as ptrRead, write as ptrWrite, dropInPlace } from "core/ptr"

/// A pointer type that uniquely owns a heap allocation of type `T`.
@lang("ownedBox")
public struct Box<T> {
    ptr: *mut T
}

unsafe implement<T: Send> Send for Box<T> {}
unsafe implement<T: Sync> Sync for Box<T> {}

implement<T> Box<T> {
    /// Allocates memory on the heap and then places `x` into it.
    public func new(x: T) -> Box<T> {
        let size = sizeOf<T>()
        if size == 0 {
            let ptr = alignOf<T>() as *mut T
            unsafe { ptrWrite(ptr, x) }
            return Box { ptr }
        }
        let layout = Layout.new<T>()
        let raw = unsafe { alloc(layout) }
        if raw.isNull() {
            handleAllocError(layout)
        }
        let ptr = raw as *mut T
        unsafe { ptrWrite(ptr, x) }
        Box { ptr }
    }

    /// Consumes the `Box`, returning a wrapped raw pointer.
    public func intoRaw(b: Box<T>) -> *mut T {
        let ptr = b.ptr
        forget(b)
        ptr
    }

    /// Constructs a box from a raw pointer.
    public unsafe func fromRaw(raw: *mut T) -> Box<T> {
        Box { ptr: raw }
    }

    /// Consumes and leaks the `Box`, returning a mutable reference.
    public func leak<a>(b: Box<T>) -> &a mut T {
        unsafe { &mut *Box.intoRaw(b) }
    }

    /// Consumes the `Box`, returning the wrapped value.
    public func intoInner(b: Box<T>) -> T {
        let ptr = b.ptr
        forget(b)
        let val = unsafe { ptrRead(ptr as *const T) }
        let size = sizeOf<T>()
        if size != 0 {
            let layout = Layout.new<T>()
            unsafe { dealloc(ptr as *mut uint8, layout) }
        }
        val
    }
}

implement<T> Deref for Box<T> {
    type Target = T

    func deref(&self) -> &T {
        unsafe { &*self.ptr }
    }
}

implement<T> DerefMut for Box<T> {
    func derefMut(&mut self) -> &mut T {
        unsafe { &mut *self.ptr }
    }
}

implement<T> Drop for Box<T> {
    func drop(&mut self) {
        let layout = Layout.forValue(unsafe { &*self.ptr })
        unsafe { dropInPlace(self.ptr) }
        if layout.size() != 0 {
            unsafe { dealloc(self.ptr as *mut uint8, layout) }
        }
    }
}

implement<T: Clone> Clone for Box<T> {
    func clone(&self) -> Box<T> {
        Box.new((**self).clone())
    }
}

implement<T: Default> Default for Box<T> {
    func default() -> Box<T> {
        Box.new(T.default())
    }
}

implement<T: PartialEq> PartialEq for Box<T> {
    func eq(&self, other: &Box<T>) -> bool {
        (**self).eq(&**other)
    }
}

implement<T: Eq> Eq for Box<T> {}

implement<T: PartialOrd> PartialOrd for Box<T> {
    func partialCmp(&self, other: &Box<T>) -> Option<Ordering> {
        (**self).partialCmp(&**other)
    }
}

implement<T: Ord> Ord for Box<T> {
    func cmp(&self, other: &Box<T>) -> Ordering {
        (**self).cmp(&**other)
    }
}

implement<T: Display> Display for Box<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Display.fmt(&**self, f)?
    }
}

implement<T: Debug> Debug for Box<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Debug.fmt(&**self, f)?
    }
}

implement<T: Hash> Hash for Box<T> {
    func hash<H: Hasher>(&self, state: &mut H) {
        (**self).hash(state)
    }
}

implement<T> From<T> for Box<T> {
    func from(value: T) -> Box<T> { Box.new(value) }
}
