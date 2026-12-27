/// Thread-safe reference-counting pointers (`alloc/sync`).
package sync

import { From } from "core/convert"
import { Send, Sync, PhantomData } from "core/marker"
import { Result } from "core/result"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { PartialEq, Eq, PartialOrd, Ord, Ordering as CmpOrdering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Deref, Drop } from "core/ops"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { Layout } from "core/alloc"
import { forget, sizeOf, alignOf } from "core/mem"
import { read as ptrRead, write as ptrWrite, dropInPlace } from "core/ptr"
import { AtomicUint, Ordering, fence } from "core/sync/atomic"
import { alloc, dealloc, handleAllocError } from "alloc/alloc"

/// A thread-safe reference-counting pointer (`Arc` = Atomically Reference Counted).
///
/// It points at the value itself, as `Box` does, so `Arc<dyn Trait>` and
/// `Arc<[T]>` are fat pointers. The strong count sits right before the
/// value, in a header as large as the value's alignment (at least the
/// count's size).
@lang("Arc")
public struct Arc<T> {
    ptr: *mut T
    _marker: PhantomData<T>
}

unsafe implement<T: Send + Sync> Send for Arc<T> {}
unsafe implement<T: Send + Sync> Sync for Arc<T> {}

/// How far before a value with alignment `align` its allocation starts.
func headerSize(align: uint) -> uint {
    if align > sizeOf<AtomicUint>() { align } else { sizeOf<AtomicUint>() }
}

/// The allocation for a value of layout `value`, header included.
func allocationLayout(value: Layout) -> Layout {
    let align = if value.align() > alignOf<AtomicUint>() { value.align() } else { alignOf<AtomicUint>() }
    unsafe { Layout.fromSizeAlignUnchecked(headerSize(value.align()) + value.size(), align) }
}

/// The strong count of the value at `ptr`.
unsafe func strongOf<a, T>(ptr: *mut T) -> &a AtomicUint {
    unsafe { &*((ptr as *mut uint8).sub(sizeOf<AtomicUint>()) as *const AtomicUint) }
}

/// Frees the allocation holding the value at `ptr`, without dropping it.
unsafe func freeValue<T>(ptr: *mut T, value: Layout) {
    let start = unsafe { (ptr as *mut uint8).sub(headerSize(value.align())) }
    unsafe { dealloc(start, allocationLayout(value)) }
}

implement<T> Arc<T> {
    /// Constructs a new `Arc<T>` on the heap with a strong count of 1.
    public func new(value: T) -> Arc<T> {
        let layout = allocationLayout(Layout.new<T>())
        let raw = unsafe { alloc(layout) }
        if raw.isNull() {
            handleAllocError(layout)
        }
        let ptr = unsafe { raw.add(headerSize(alignOf<T>())) } as *mut T
        unsafe {
            ptrWrite((ptr as *mut uint8).sub(sizeOf<AtomicUint>()) as *mut AtomicUint, AtomicUint.new(1))
            ptrWrite(ptr, value)
        }
        Arc { ptr, _marker: PhantomData }
    }

    /// Gets the number of strong (`Arc`) pointers to this allocation.
    public func strongCount(this: &Arc<T>) -> uint {
        unsafe { strongOf(this.ptr).load(Ordering.SeqCst) }
    }

    /// Returns `true` if the two `Arc`s point to the same allocation.
    public func ptrEq(a: &Arc<T>, b: &Arc<T>) -> bool {
        (a.ptr as *mut uint8 as uint) == (b.ptr as *mut uint8 as uint)
    }

    /// Returns the inner value if this `Arc` is the sole strong reference;
    /// otherwise returns the `Arc` back in `Err`.
    public func tryUnwrap(this: Arc<T>) -> Result<T, Arc<T>> {
        if unsafe { strongOf(this.ptr).compareExchange(1, 0, Ordering.Acquire, Ordering.Relaxed) }.isErr() {
            return Result.Err(this)
        }
        let ptr = this.ptr
        forget(this)
        let value = unsafe { ptrRead(ptr as *const T) }
        unsafe { freeValue(ptr, Layout.new<T>()) }
        Result.Ok(value)
    }

    /// Returns a raw pointer to the inner value without consuming the `Arc`.
    public func asPtr(this: &Arc<T>) -> *const T {
        this.ptr as *const T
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
        Arc { ptr: ptr as *mut T, _marker: PhantomData }
    }

    /// Increments the strong reference count for an opaque pointer produced by `Arc.intoRawOpaque`.
    public unsafe func incrementStrongOpaque(ptr: *const ()) {
        let _ = unsafe { strongOf(ptr as *mut T).fetchAdd(1, Ordering.Relaxed) }
    }
}

implement<T> Deref for Arc<T> {
    type Target = T

    func deref(&self) -> &T {
        unsafe { &*self.ptr }
    }
}

implement<T> Clone for Arc<T> {
    func clone(&self) -> Arc<T> {
        let _ = unsafe { strongOf(self.ptr).fetchAdd(1, Ordering.Relaxed) }
        Arc { ptr: self.ptr, _marker: PhantomData }
    }
}

implement<T> Drop for Arc<T> {
    func drop(&mut self) {
        if unsafe { strongOf(self.ptr).fetchSub(1, Ordering.Release) } == 1 {
            fence(Ordering.Acquire)
            let layout = Layout.forValue(unsafe { &*self.ptr })
            unsafe {
                dropInPlace(self.ptr)
                freeValue(self.ptr, layout)
            }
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
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Display.fmt(self.deref(), f)?
    }
}

implement<T: Debug> Debug for Arc<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Debug.fmt(self.deref(), f)?
    }
}

implement<T> From<T> for Arc<T> {
    func from(value: T) -> Arc<T> { Arc.new(value) }
}
