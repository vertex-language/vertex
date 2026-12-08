//! Thread-safe reference-counting pointers (`alloc/sync`).

package sync

import { Send, Sync, PhantomData } from "core/marker"
import { Result } from "core/result"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { PartialEq, Eq, PartialOrd, Ord, Ordering as CmpOrdering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Deref, Drop } from "core/ops"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { forget } from "core/mem"
import { AtomicUint, Ordering, fence } from "core/sync/atomic"
import { Box } from "alloc/boxed"

struct ArcInner<T> {
    strong: AtomicUint
    data: T
}

/// A thread-safe reference-counting pointer (`Arc` = Atomically Reference Counted).
public struct Arc<T> {
    ptr: *mut ArcInner<T>
    _marker: PhantomData<ArcInner<T>>
}

unsafe implement<T: Send + Sync> Send for Arc<T> {}
unsafe implement<T: Send + Sync> Sync for Arc<T> {}

implement<T> Arc<T> {
    /// Constructs a new `Arc<T>` on the heap with a strong count of 1.
    public func new(value: T) -> Arc<T> {
        let inner = Box.new(ArcInner {
            strong: AtomicUint.new(1),
            data: value,
        })
        Arc {
            ptr: Box.intoRaw(inner),
            _marker: PhantomData,
        }
    }

    /// Gets the number of strong (`Arc`) pointers to this allocation.
    public func strongCount(this: &Arc<T>) -> uint {
        unsafe { (*this.ptr).strong.load(Ordering.SeqCst) }
    }

    /// Returns `true` if the two `Arc`s point to the same allocation.
    public func ptrEq(a: &Arc<T>, b: &Arc<T>) -> bool {
        (a.ptr as uint) == (b.ptr as uint)
    }

    /// Returns the inner value if this `Arc` is the sole strong reference;
    /// otherwise returns the `Arc` back in `Err`.
    public func tryUnwrap(this: Arc<T>) -> Result<T, Arc<T>> {
        if unsafe { (*this.ptr).strong.compareExchange(1, 0, Ordering.Acquire, Ordering.Relaxed) }.isErr() {
            return Result.Err(this)
        }
        let ptr = this.ptr
        forget(this)
        let inner = Box.intoInner(unsafe { Box.fromRaw(ptr) })
        Result.Ok(inner.data)
    }

    /// Returns a raw pointer to the inner value without consuming the `Arc`.
    public func asPtr(this: &Arc<T>) -> *const T {
        unsafe { &(*this.ptr).data as *const T }
    }

    /// Consumes the `Arc`, returning an opaque raw pointer that preserves its strong count.
    /// Must eventually be reconstructed with `Arc.fromRawOpaque`.
    public func intoRawOpaque(this: Arc<T>) -> *const () {
        let p = this.ptr as *const ()
        forget(this)
        p
    }

    /// Reconstructs an `Arc<T>` from a pointer previously returned by `Arc.intoRawOpaque`.
    public unsafe func fromRawOpaque(ptr: *const ()) -> Arc<T> {
        Arc {
            ptr: ptr as *mut ArcInner<T>,
            _marker: PhantomData,
        }
    }

    /// Increments the strong reference count for an opaque pointer produced by `Arc.intoRawOpaque`.
    public unsafe func incrementStrongOpaque(ptr: *const ()) {
        let inner = ptr as *mut ArcInner<T>
        let _ = unsafe { (*inner).strong.fetchAdd(1, Ordering.Relaxed) }
    }
}

implement<T> Deref for Arc<T> {
    type Target = T

    func deref(&self) -> &T {
        unsafe { &(*self.ptr).data }
    }
}

implement<T> Clone for Arc<T> {
    func clone(&self) -> Arc<T> {
        let _ = unsafe { (*self.ptr).strong.fetchAdd(1, Ordering.Relaxed) }
        Arc {
            ptr: self.ptr,
            _marker: PhantomData,
        }
    }
}

implement<T> Drop for Arc<T> {
    func drop(&mut self) {
        if unsafe { (*self.ptr).strong.fetchSub(1, Ordering.Release) } == 1 {
            fence(Ordering.Acquire)
            let _boxed = unsafe { Box.fromRaw(self.ptr) }
        }
    }
}

implement<T: Default> Default for Arc<T> {
    func default() -> Arc<T> {
        Arc.new(T.default())
    }
}

implement<T: PartialEq> PartialEq for Arc<T> {
    func eq(&self, other: &Arc<T>) -> bool {
        PartialEq.eq(self.deref(), other.deref())
    }
}

implement<T: Eq> Eq for Arc<T> {}

implement<T: PartialOrd> PartialOrd for Arc<T> {
    func partialCmp(&self, other: &Arc<T>) -> Option<CmpOrdering> {
        PartialOrd.partialCmp(self.deref(), other.deref())
    }
}

implement<T: Ord> Ord for Arc<T> {
    func cmp(&self, other: &Arc<T>) -> CmpOrdering {
        Ord.cmp(self.deref(), other.deref())
    }
}

implement<T: Hash> Hash for Arc<T> {
    func hash<H: Hasher>(&self, state: &mut H) {
        Hash.hash(self.deref(), state)
    }
}

implement<T: Display> Display for Arc<T> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        Display.fmt(self.deref(), f)
    }
}

implement<T: Debug> Debug for Arc<T> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        Debug.fmt(self.deref(), f)
    }
}
