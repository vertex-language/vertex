//! Single-threaded reference-counting pointer `Rc<T>` (`alloc/rc`).

package rc

import { Send, Sync, PhantomData } from "core/marker"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { PartialEq, Eq } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Deref, Drop } from "core/ops"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { Cell } from "core/cell"
import { Box } from "alloc/boxed"

struct RcInner<T> {
    strong: Cell<uint>
    data: T
}

/// A single-threaded reference-counting pointer (`Rc` = Reference Counted).
public struct Rc<T> {
    ptr: *mut RcInner<T>
    _marker: PhantomData<RcInner<T>>
}

implement<T> !Send for Rc<T> {}
implement<T> !Sync for Rc<T> {}

implement<T> Rc<T> {
    public func new(value: T) -> Rc<T> {
        let inner = Box.new(RcInner {
            strong: Cell.new(1),
            data: value,
        })
        Rc {
            ptr: Box.intoRaw(inner),
            _marker: PhantomData,
        }
    }

    public func strongCount(this: &Rc<T>) -> uint {
        unsafe { (*this.ptr).strong.get() }
    }

    public func ptrEq(a: &Rc<T>, b: &Rc<T>) -> bool {
        (a.ptr as uint) == (b.ptr as uint)
    }
}

implement<T> Deref for Rc<T> {
    type Target = T
    func deref(&self) -> &T { unsafe { &(*self.ptr).data } }
}

implement<T> Clone for Rc<T> {
    func clone(&self) -> Rc<T> {
        let c = unsafe { (*self.ptr).strong.get() }
        unsafe { (*self.ptr).strong.set(c + 1) }
        Rc { ptr: self.ptr, _marker: PhantomData }
    }
}

implement<T> Drop for Rc<T> {
    func drop(&mut self) {
        let c = unsafe { (*self.ptr).strong.get() }
        if c == 1 {
            let _boxed = unsafe { Box.fromRaw(self.ptr) }
        } else {
            unsafe { (*self.ptr).strong.set(c - 1) }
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
    func fmt(&self, f: &mut Formatter) -> FmtResult { Display.fmt(self.deref(), f) }
}

implement<T: Debug> Debug for Rc<T> {
    func fmt(&self, f: &mut Formatter) -> FmtResult { Debug.fmt(self.deref(), f) }
}
