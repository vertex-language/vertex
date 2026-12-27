// Single-threaded reference-counting pointer `Rc<T>` (`alloc/rc`).

package rc

import { From } from "core/convert"
import { Send, Sync, PhantomData } from "core/marker"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { PartialEq, Eq } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Deref, Drop } from "core/ops"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { Cell } from "core/cell"
import { Layout } from "core/alloc"
import { sizeOf, alignOf } from "core/mem"
import { write as ptrWrite, dropInPlace } from "core/ptr"
import { alloc, dealloc, handleAllocError } from "alloc/alloc"

/// A single-threaded reference-counting pointer (`Rc` = Reference Counted).
///
/// Laid out like `Arc`: it points at the value, so `Rc<dyn Trait>` is a fat
/// pointer, and the count sits right before the value.
@lang("Rc")
public struct Rc<T> {
    ptr: *mut T
    _marker: PhantomData<T>
}

implement<T> !Send for Rc<T> {}
implement<T> !Sync for Rc<T> {}

/// How far before a value with alignment `align` its allocation starts.
func headerSize(align: uint) -> uint {
    if align > sizeOf<Cell<uint>>() { align } else { sizeOf<Cell<uint>>() }
}

/// The allocation for a value of layout `value`, header included.
func allocationLayout(value: Layout) -> Layout {
    let align = if value.align() > alignOf<Cell<uint>>() { value.align() } else { alignOf<Cell<uint>>() }
    unsafe { Layout.fromSizeAlignUnchecked(headerSize(value.align()) + value.size(), align) }
}

/// The strong count of the value at `ptr`.
unsafe func strongOf<a, T>(ptr: *mut T) -> &a Cell<uint> {
    unsafe { &*((ptr as *mut uint8).sub(sizeOf<Cell<uint>>()) as *const Cell<uint>) }
}

implement<T> Rc<T> {
    public func new(value: T) -> Rc<T> {
        let layout = allocationLayout(Layout.new<T>())
        let raw = unsafe { alloc(layout) }
        if raw.isNull() {
            handleAllocError(layout)
        }
        let ptr = unsafe { raw.add(headerSize(alignOf<T>())) } as *mut T
        unsafe {
            ptrWrite((ptr as *mut uint8).sub(sizeOf<Cell<uint>>()) as *mut Cell<uint>, Cell.new(1))
            ptrWrite(ptr, value)
        }
        Rc { ptr, _marker: PhantomData }
    }

    public func strongCount(this: &Rc<T>) -> uint {
        unsafe { strongOf(this.ptr).get() }
    }

    public func ptrEq(a: &Rc<T>, b: &Rc<T>) -> bool {
        (a.ptr as *mut uint8 as uint) == (b.ptr as *mut uint8 as uint)
    }
}

implement<T> Deref for Rc<T> {
    type Target = T
    func deref(&self) -> &T { unsafe { &*self.ptr } }
}

implement<T> Clone for Rc<T> {
    func clone(&self) -> Rc<T> {
        let strong = unsafe { strongOf(self.ptr) }
        strong.set(strong.get() + 1)
        Rc { ptr: self.ptr, _marker: PhantomData }
    }
}

implement<T> Drop for Rc<T> {
    func drop(&mut self) {
        let strong = unsafe { strongOf(self.ptr) }
        let c = strong.get()
        if c != 1 {
            strong.set(c - 1)
            return
        }
        let layout = Layout.forValue(unsafe { &*self.ptr })
        unsafe {
            dropInPlace(self.ptr)
            let start = (self.ptr as *mut uint8).sub(headerSize(layout.align()))
            dealloc(start, allocationLayout(layout))
        }
    }
}

implement<T: Default> Default for Rc<T> {
    func default() -> Rc<T> { Rc.new(T.default()) }
}

implement<T: PartialEq> PartialEq for Rc<T> {
    func eq(&self, other: &Rc<T>) -> bool { PartialEq.eq(self.deref(), other.deref()) }
}

implement<T: Eq> Eq for Rc<T> {}

implement<T: Hash> Hash for Rc<T> {
    func hash<H: Hasher>(&self, state: &mut H) { Hash.hash(self.deref(), state) }
}

implement<T: Display> Display for Rc<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { Display.fmt(self.deref(), f)? }
}

implement<T: Debug> Debug for Rc<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { Debug.fmt(self.deref(), f)? }
}

implement<T> From<T> for Rc<T> {
    func from(value: T) -> Rc<T> { Rc.new(value) }
}
