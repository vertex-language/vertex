/// Atomic types and memory orderings (`core/sync/atomic`).
package atomic

import { Copy, Sync } from "core/marker"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { Option } from "core/option"
import { Result } from "core/result"
import { FnMut } from "core/ops"
import { UnsafeCell } from "core/cell"
import { panicMsg } from "core/panicking"
import {
    atomicFenceAcquire, atomicFenceRelease, atomicFenceAcqRel, atomicFenceSeqCst,
    atomicSingleThreadFenceAcquire, atomicSingleThreadFenceRelease,
    atomicSingleThreadFenceAcqRel, atomicSingleThreadFenceSeqCst,
    atomicLoadRelaxed, atomicLoadAcquire, atomicLoadSeqCst,
    atomicStoreRelaxed, atomicStoreRelease, atomicStoreSeqCst,
    atomicXchgRelaxed, atomicXchgAcquire, atomicXchgRelease, atomicXchgAcqRel, atomicXchgSeqCst,
    atomicXaddRelaxed, atomicXaddAcquire, atomicXaddRelease, atomicXaddAcqRel, atomicXaddSeqCst,
    atomicXsubRelaxed, atomicXsubAcquire, atomicXsubRelease, atomicXsubAcqRel, atomicXsubSeqCst,
    atomicAndRelaxed, atomicAndAcqRel, atomicAndSeqCst,
    atomicOrRelaxed, atomicOrAcqRel, atomicOrSeqCst,
    atomicXorRelaxed, atomicXorAcqRel, atomicXorSeqCst,
    atomicCxchgRelaxed, atomicCxchgAcquire, atomicCxchgRelease, atomicCxchgAcqRel, atomicCxchgSeqCst
} from "core/intrinsics"

/// Atomic memory orderings.
public enum Ordering {
    Relaxed
    Release
    Acquire
    AcqRel
    SeqCst
}

implement Copy for Ordering {}

implement Clone for Ordering {
    func clone(&self) -> Ordering { *self }
}

/// An atomic fence.
public func fence(order: Ordering) {
    match order {
        Ordering.Acquire => atomicFenceAcquire()
        Ordering.Release => atomicFenceRelease()
        Ordering.AcqRel => atomicFenceAcqRel()
        Ordering.SeqCst => atomicFenceSeqCst()
        Ordering.Relaxed => panicMsg("there is no such thing as a relaxed fence")
    }
}

/// A compiler memory fence.
public func compilerFence(order: Ordering) {
    match order {
        Ordering.Acquire => atomicSingleThreadFenceAcquire()
        Ordering.Release => atomicSingleThreadFenceRelease()
        Ordering.AcqRel => atomicSingleThreadFenceAcqRel()
        Ordering.SeqCst => atomicSingleThreadFenceSeqCst()
        Ordering.Relaxed => panicMsg("there is no such thing as a relaxed compiler fence")
    }
}

unsafe func atomicLoad<T>(ptr: *const T, order: Ordering) -> T {
    unsafe {
        match order {
            Ordering.Relaxed => atomicLoadRelaxed(ptr)
            Ordering.Acquire => atomicLoadAcquire(ptr)
            Ordering.SeqCst => atomicLoadSeqCst(ptr)
            Ordering.Release => panicMsg("there is no such thing as a release load")
            Ordering.AcqRel => panicMsg("there is no such thing as an acquire-release load")
        }
    }
}

unsafe func atomicStore<T>(ptr: *mut T, val: T, order: Ordering) {
    unsafe {
        match order {
            Ordering.Relaxed => atomicStoreRelaxed(ptr, val)
            Ordering.Release => atomicStoreRelease(ptr, val)
            Ordering.SeqCst => atomicStoreSeqCst(ptr, val)
            Ordering.Acquire => panicMsg("there is no such thing as an acquire store")
            Ordering.AcqRel => panicMsg("there is no such thing as an acquire-release store")
        }
    }
}

unsafe func atomicSwap<T>(ptr: *mut T, val: T, order: Ordering) -> T {
    unsafe {
        match order {
            Ordering.Relaxed => atomicXchgRelaxed(ptr, val)
            Ordering.Acquire => atomicXchgAcquire(ptr, val)
            Ordering.Release => atomicXchgRelease(ptr, val)
            Ordering.AcqRel => atomicXchgAcqRel(ptr, val)
            Ordering.SeqCst => atomicXchgSeqCst(ptr, val)
        }
    }
}

unsafe func atomicAdd<T>(ptr: *mut T, val: T, order: Ordering) -> T {
    unsafe {
        match order {
            Ordering.Relaxed => atomicXaddRelaxed(ptr, val)
            Ordering.Acquire => atomicXaddAcquire(ptr, val)
            Ordering.Release => atomicXaddRelease(ptr, val)
            Ordering.AcqRel => atomicXaddAcqRel(ptr, val)
            Ordering.SeqCst => atomicXaddSeqCst(ptr, val)
        }
    }
}

unsafe func atomicSub<T>(ptr: *mut T, val: T, order: Ordering) -> T {
    unsafe {
        match order {
            Ordering.Relaxed => atomicXsubRelaxed(ptr, val)
            Ordering.Acquire => atomicXsubAcquire(ptr, val)
            Ordering.Release => atomicXsubRelease(ptr, val)
            Ordering.AcqRel => atomicXsubAcqRel(ptr, val)
            Ordering.SeqCst => atomicXsubSeqCst(ptr, val)
        }
    }
}

unsafe func atomicAnd<T>(ptr: *mut T, val: T, order: Ordering) -> T {
    unsafe {
        match order {
            Ordering.Relaxed => atomicAndRelaxed(ptr, val)
            Ordering.AcqRel | Ordering.Acquire | Ordering.Release => atomicAndAcqRel(ptr, val)
            Ordering.SeqCst => atomicAndSeqCst(ptr, val)
        }
    }
}

unsafe func atomicOr<T>(ptr: *mut T, val: T, order: Ordering) -> T {
    unsafe {
        match order {
            Ordering.Relaxed => atomicOrRelaxed(ptr, val)
            Ordering.AcqRel | Ordering.Acquire | Ordering.Release => atomicOrAcqRel(ptr, val)
            Ordering.SeqCst => atomicOrSeqCst(ptr, val)
        }
    }
}

unsafe func atomicXor<T>(ptr: *mut T, val: T, order: Ordering) -> T {
    unsafe {
        match order {
            Ordering.Relaxed => atomicXorRelaxed(ptr, val)
            Ordering.AcqRel | Ordering.Acquire | Ordering.Release => atomicXorAcqRel(ptr, val)
            Ordering.SeqCst => atomicXorSeqCst(ptr, val)
        }
    }
}

unsafe func atomicCompareExchange<T>(
    ptr: *mut T,
    current: T,
    newVal: T,
    success: Ordering
) -> Result<T, T> {
    let pair = unsafe {
        match success {
            Ordering.Relaxed => atomicCxchgRelaxed(ptr, current, newVal)
            Ordering.Acquire => atomicCxchgAcquire(ptr, current, newVal)
            Ordering.Release => atomicCxchgRelease(ptr, current, newVal)
            Ordering.AcqRel => atomicCxchgAcqRel(ptr, current, newVal)
            Ordering.SeqCst => atomicCxchgSeqCst(ptr, current, newVal)
        }
    }
    if pair.1 {
        Result.Ok(pair.0)
    } else {
        Result.Err(pair.0)
    }
}

// ---------------------------------------------------------------------------
// AtomicBool
// ---------------------------------------------------------------------------

/// A boolean type which can be safely shared between threads.
public struct AtomicBool {
    v: UnsafeCell<uint8>
}

implement AtomicBool {
    public func new(v: bool) -> AtomicBool {
        AtomicBool { v: UnsafeCell.new(if v { 1 } else { 0 }) }
    }

    public unsafe func fromPtr<a>(ptr: *mut bool) -> &a AtomicBool {
        unsafe { &*(ptr as *const AtomicBool) }
    }

    public func asPtr(&self) -> *mut bool {
        self.v.get() as *mut bool
    }

    public func getMut(&mut self) -> &mut bool {
        unsafe { &mut *(self.v.getMut() as *mut uint8 as *mut bool) }
    }

    public func intoInner(self) -> bool {
        self.v.intoInner() != 0
    }

    public func load(&self, order: Ordering) -> bool {
        unsafe { atomicLoad(self.v.get() as *const uint8, order) != 0 }
    }

    public func store(&self, val: bool, order: Ordering) {
        unsafe { atomicStore(self.v.get(), if val { 1 } else { 0 }, order) }
    }

    public func swap(&self, val: bool, order: Ordering) -> bool {
        unsafe { atomicSwap(self.v.get(), if val { 1 } else { 0 }, order) != 0 }
    }

    public func compareExchange(
        &self,
        current: bool,
        newVal: bool,
        success: Ordering,
        _failure: Ordering
    ) -> Result<bool, bool> {
        let cur: uint8 = if current { 1 } else { 0 }
        let nxt: uint8 = if newVal { 1 } else { 0 }
        match unsafe { atomicCompareExchange(self.v.get(), cur, nxt, success) } {
            Result.Ok(prev) => Result.Ok(prev != 0)
            Result.Err(prev) => Result.Err(prev != 0)
        }
    }

    public func compareExchangeWeak(
        &self,
        current: bool,
        newVal: bool,
        success: Ordering,
        failure: Ordering
    ) -> Result<bool, bool> {
        self.compareExchange(current, newVal, success, failure)
    }

    public func fetchAnd(&self, val: bool, order: Ordering) -> bool {
        unsafe { atomicAnd(self.v.get(), if val { 1 } else { 0 }, order) != 0 }
    }

    public func fetchNand(&self, val: bool, order: Ordering) -> bool {
        if val {
            self.fetchXor(true, order)
        } else {
            self.swap(true, order)
        }
    }

    public func fetchOr(&self, val: bool, order: Ordering) -> bool {
        unsafe { atomicOr(self.v.get(), if val { 1 } else { 0 }, order) != 0 }
    }

    public func fetchXor(&self, val: bool, order: Ordering) -> bool {
        unsafe { atomicXor(self.v.get(), if val { 1 } else { 0 }, order) != 0 }
    }

    public func fetchNot(&self, order: Ordering) -> bool {
        self.fetchXor(true, order)
    }

    public func fetchUpdate<F: FnMut(bool) -> Option<bool>>(
        &self,
        setOrder: Ordering,
        fetchOrder: Ordering,
        var f: F
    ) -> Result<bool, bool> {
        var prev = self.load(fetchOrder)
        while let Option.Some(next) = f(prev) {
            match self.compareExchangeWeak(prev, next, setOrder, fetchOrder) {
                Result.Ok(x) => return Result.Ok(x)
                Result.Err(nextPrev) => { prev = nextPrev }
            }
        }
        Result.Err(prev)
    }
}

implement Default for AtomicBool {
    func default() -> AtomicBool { AtomicBool.new(false) }
}

implement Debug for AtomicBool {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        let v = self.load(Ordering.Relaxed)
        Debug.fmt(&v, f)?
    }
}

// ---------------------------------------------------------------------------
// AtomicInt8
// ---------------------------------------------------------------------------

/// An `int8` type which can be safely shared between threads.
public struct AtomicInt8 {
    v: UnsafeCell<int8>
}

implement AtomicInt8 {
    public func new(v: int8) -> AtomicInt8 { AtomicInt8 { v: UnsafeCell.new(v) } }
    public unsafe func fromPtr<a>(ptr: *mut int8) -> &a AtomicInt8 { unsafe { &*(ptr as *const AtomicInt8) } }
    public func asPtr(&self) -> *mut int8 { self.v.get() }
    public func intoInner(self) -> int8 { self.v.intoInner() }
    public func getMut(&mut self) -> &mut int8 { self.v.getMut() }
    public func load(&self, order: Ordering) -> int8 { unsafe { atomicLoad(self.v.get() as *const int8, order) } }
    public func store(&self, val: int8, order: Ordering) { unsafe { atomicStore(self.v.get(), val, order) } }
    public func swap(&self, val: int8, order: Ordering) -> int8 { unsafe { atomicSwap(self.v.get(), val, order) } }
    public func fetchAdd(&self, val: int8, order: Ordering) -> int8 { unsafe { atomicAdd(self.v.get(), val, order) } }
    public func fetchSub(&self, val: int8, order: Ordering) -> int8 { unsafe { atomicSub(self.v.get(), val, order) } }
    public func fetchAnd(&self, val: int8, order: Ordering) -> int8 { unsafe { atomicAnd(self.v.get(), val, order) } }
    public func fetchOr(&self, val: int8, order: Ordering) -> int8 { unsafe { atomicOr(self.v.get(), val, order) } }
    public func fetchXor(&self, val: int8, order: Ordering) -> int8 { unsafe { atomicXor(self.v.get(), val, order) } }
    public func compareExchange(&self, current: int8, newVal: int8, success: Ordering, _failure: Ordering) -> Result<int8, int8> {
        unsafe { atomicCompareExchange(self.v.get(), current, newVal, success) }
    }
    public func compareExchangeWeak(&self, current: int8, newVal: int8, success: Ordering, failure: Ordering) -> Result<int8, int8> {
        self.compareExchange(current, newVal, success, failure)
    }
    public func fetchUpdate<F: FnMut(int8) -> Option<int8>>(&self, setOrder: Ordering, fetchOrder: Ordering, var f: F) -> Result<int8, int8> {
        var prev = self.load(fetchOrder)
        while let Option.Some(next) = f(prev) {
            match self.compareExchangeWeak(prev, next, setOrder, fetchOrder) {
                Result.Ok(x) => return Result.Ok(x)
                Result.Err(p) => { prev = p }
            }
        }
        Result.Err(prev)
    }
    public func fetchNand(&self, val: int8, order: Ordering) -> int8 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = !(prev & val)
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMax(&self, val: int8, order: Ordering) -> int8 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val > prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMin(&self, val: int8, order: Ordering) -> int8 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val < prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
}

implement Default for AtomicInt8 { func default() -> AtomicInt8 { AtomicInt8.new(0) } }
implement Debug for AtomicInt8 { func fmt(&self, f: &mut Formatter) -> error<FmtError> { let v = self.load(Ordering.Relaxed); Debug.fmt(&v, f)? } }

// ---------------------------------------------------------------------------
// AtomicInt16
// ---------------------------------------------------------------------------

/// An `int16` type which can be safely shared between threads.
public struct AtomicInt16 {
    v: UnsafeCell<int16>
}

implement AtomicInt16 {
    public func new(v: int16) -> AtomicInt16 { AtomicInt16 { v: UnsafeCell.new(v) } }
    public unsafe func fromPtr<a>(ptr: *mut int16) -> &a AtomicInt16 { unsafe { &*(ptr as *const AtomicInt16) } }
    public func asPtr(&self) -> *mut int16 { self.v.get() }
    public func intoInner(self) -> int16 { self.v.intoInner() }
    public func getMut(&mut self) -> &mut int16 { self.v.getMut() }
    public func load(&self, order: Ordering) -> int16 { unsafe { atomicLoad(self.v.get() as *const int16, order) } }
    public func store(&self, val: int16, order: Ordering) { unsafe { atomicStore(self.v.get(), val, order) } }
    public func swap(&self, val: int16, order: Ordering) -> int16 { unsafe { atomicSwap(self.v.get(), val, order) } }
    public func fetchAdd(&self, val: int16, order: Ordering) -> int16 { unsafe { atomicAdd(self.v.get(), val, order) } }
    public func fetchSub(&self, val: int16, order: Ordering) -> int16 { unsafe { atomicSub(self.v.get(), val, order) } }
    public func fetchAnd(&self, val: int16, order: Ordering) -> int16 { unsafe { atomicAnd(self.v.get(), val, order) } }
    public func fetchOr(&self, val: int16, order: Ordering) -> int16 { unsafe { atomicOr(self.v.get(), val, order) } }
    public func fetchXor(&self, val: int16, order: Ordering) -> int16 { unsafe { atomicXor(self.v.get(), val, order) } }
    public func compareExchange(&self, current: int16, newVal: int16, success: Ordering, _failure: Ordering) -> Result<int16, int16> {
        unsafe { atomicCompareExchange(self.v.get(), current, newVal, success) }
    }
    public func compareExchangeWeak(&self, current: int16, newVal: int16, success: Ordering, failure: Ordering) -> Result<int16, int16> {
        self.compareExchange(current, newVal, success, failure)
    }
    public func fetchUpdate<F: FnMut(int16) -> Option<int16>>(&self, setOrder: Ordering, fetchOrder: Ordering, var f: F) -> Result<int16, int16> {
        var prev = self.load(fetchOrder)
        while let Option.Some(next) = f(prev) {
            match self.compareExchangeWeak(prev, next, setOrder, fetchOrder) {
                Result.Ok(x) => return Result.Ok(x)
                Result.Err(p) => { prev = p }
            }
        }
        Result.Err(prev)
    }
    public func fetchNand(&self, val: int16, order: Ordering) -> int16 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = !(prev & val)
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMax(&self, val: int16, order: Ordering) -> int16 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val > prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMin(&self, val: int16, order: Ordering) -> int16 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val < prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
}

implement Default for AtomicInt16 { func default() -> AtomicInt16 { AtomicInt16.new(0) } }
implement Debug for AtomicInt16 { func fmt(&self, f: &mut Formatter) -> error<FmtError> { let v = self.load(Ordering.Relaxed); Debug.fmt(&v, f)? } }

// ---------------------------------------------------------------------------
// AtomicInt32
// ---------------------------------------------------------------------------

/// An `int32` type which can be safely shared between threads.
public struct AtomicInt32 {
    v: UnsafeCell<int32>
}

implement AtomicInt32 {
    public func new(v: int32) -> AtomicInt32 { AtomicInt32 { v: UnsafeCell.new(v) } }
    public unsafe func fromPtr<a>(ptr: *mut int32) -> &a AtomicInt32 { unsafe { &*(ptr as *const AtomicInt32) } }
    public func asPtr(&self) -> *mut int32 { self.v.get() }
    public func intoInner(self) -> int32 { self.v.intoInner() }
    public func getMut(&mut self) -> &mut int32 { self.v.getMut() }
    public func load(&self, order: Ordering) -> int32 { unsafe { atomicLoad(self.v.get() as *const int32, order) } }
    public func store(&self, val: int32, order: Ordering) { unsafe { atomicStore(self.v.get(), val, order) } }
    public func swap(&self, val: int32, order: Ordering) -> int32 { unsafe { atomicSwap(self.v.get(), val, order) } }
    public func fetchAdd(&self, val: int32, order: Ordering) -> int32 { unsafe { atomicAdd(self.v.get(), val, order) } }
    public func fetchSub(&self, val: int32, order: Ordering) -> int32 { unsafe { atomicSub(self.v.get(), val, order) } }
    public func fetchAnd(&self, val: int32, order: Ordering) -> int32 { unsafe { atomicAnd(self.v.get(), val, order) } }
    public func fetchOr(&self, val: int32, order: Ordering) -> int32 { unsafe { atomicOr(self.v.get(), val, order) } }
    public func fetchXor(&self, val: int32, order: Ordering) -> int32 { unsafe { atomicXor(self.v.get(), val, order) } }
    public func compareExchange(&self, current: int32, newVal: int32, success: Ordering, _failure: Ordering) -> Result<int32, int32> {
        unsafe { atomicCompareExchange(self.v.get(), current, newVal, success) }
    }
    public func compareExchangeWeak(&self, current: int32, newVal: int32, success: Ordering, failure: Ordering) -> Result<int32, int32> {
        self.compareExchange(current, newVal, success, failure)
    }
    public func fetchUpdate<F: FnMut(int32) -> Option<int32>>(&self, setOrder: Ordering, fetchOrder: Ordering, var f: F) -> Result<int32, int32> {
        var prev = self.load(fetchOrder)
        while let Option.Some(next) = f(prev) {
            match self.compareExchangeWeak(prev, next, setOrder, fetchOrder) {
                Result.Ok(x) => return Result.Ok(x)
                Result.Err(p) => { prev = p }
            }
        }
        Result.Err(prev)
    }
    public func fetchNand(&self, val: int32, order: Ordering) -> int32 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = !(prev & val)
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMax(&self, val: int32, order: Ordering) -> int32 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val > prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMin(&self, val: int32, order: Ordering) -> int32 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val < prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
}

implement Default for AtomicInt32 { func default() -> AtomicInt32 { AtomicInt32.new(0) } }
implement Debug for AtomicInt32 { func fmt(&self, f: &mut Formatter) -> error<FmtError> { let v = self.load(Ordering.Relaxed); Debug.fmt(&v, f)? } }

// ---------------------------------------------------------------------------
// AtomicInt64
// ---------------------------------------------------------------------------

/// An `int64` type which can be safely shared between threads.
public struct AtomicInt64 {
    v: UnsafeCell<int64>
}

implement AtomicInt64 {
    public func new(v: int64) -> AtomicInt64 { AtomicInt64 { v: UnsafeCell.new(v) } }
    public unsafe func fromPtr<a>(ptr: *mut int64) -> &a AtomicInt64 { unsafe { &*(ptr as *const AtomicInt64) } }
    public func asPtr(&self) -> *mut int64 { self.v.get() }
    public func intoInner(self) -> int64 { self.v.intoInner() }
    public func getMut(&mut self) -> &mut int64 { self.v.getMut() }
    public func load(&self, order: Ordering) -> int64 { unsafe { atomicLoad(self.v.get() as *const int64, order) } }
    public func store(&self, val: int64, order: Ordering) { unsafe { atomicStore(self.v.get(), val, order) } }
    public func swap(&self, val: int64, order: Ordering) -> int64 { unsafe { atomicSwap(self.v.get(), val, order) } }
    public func fetchAdd(&self, val: int64, order: Ordering) -> int64 { unsafe { atomicAdd(self.v.get(), val, order) } }
    public func fetchSub(&self, val: int64, order: Ordering) -> int64 { unsafe { atomicSub(self.v.get(), val, order) } }
    public func fetchAnd(&self, val: int64, order: Ordering) -> int64 { unsafe { atomicAnd(self.v.get(), val, order) } }
    public func fetchOr(&self, val: int64, order: Ordering) -> int64 { unsafe { atomicOr(self.v.get(), val, order) } }
    public func fetchXor(&self, val: int64, order: Ordering) -> int64 { unsafe { atomicXor(self.v.get(), val, order) } }
    public func compareExchange(&self, current: int64, newVal: int64, success: Ordering, _failure: Ordering) -> Result<int64, int64> {
        unsafe { atomicCompareExchange(self.v.get(), current, newVal, success) }
    }
    public func compareExchangeWeak(&self, current: int64, newVal: int64, success: Ordering, failure: Ordering) -> Result<int64, int64> {
        self.compareExchange(current, newVal, success, failure)
    }
    public func fetchUpdate<F: FnMut(int64) -> Option<int64>>(&self, setOrder: Ordering, fetchOrder: Ordering, var f: F) -> Result<int64, int64> {
        var prev = self.load(fetchOrder)
        while let Option.Some(next) = f(prev) {
            match self.compareExchangeWeak(prev, next, setOrder, fetchOrder) {
                Result.Ok(x) => return Result.Ok(x)
                Result.Err(p) => { prev = p }
            }
        }
        Result.Err(prev)
    }
    public func fetchNand(&self, val: int64, order: Ordering) -> int64 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = !(prev & val)
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMax(&self, val: int64, order: Ordering) -> int64 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val > prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMin(&self, val: int64, order: Ordering) -> int64 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val < prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
}

implement Default for AtomicInt64 { func default() -> AtomicInt64 { AtomicInt64.new(0) } }
implement Debug for AtomicInt64 { func fmt(&self, f: &mut Formatter) -> error<FmtError> { let v = self.load(Ordering.Relaxed); Debug.fmt(&v, f)? } }

// ---------------------------------------------------------------------------
// AtomicInt
// ---------------------------------------------------------------------------

/// An `int` (pointer-sized signed integer) type which can be safely shared between threads.
public struct AtomicInt {
    v: UnsafeCell<int>
}

implement AtomicInt {
    public func new(v: int) -> AtomicInt { AtomicInt { v: UnsafeCell.new(v) } }
    public unsafe func fromPtr<a>(ptr: *mut int) -> &a AtomicInt { unsafe { &*(ptr as *const AtomicInt) } }
    public func asPtr(&self) -> *mut int { self.v.get() }
    public func intoInner(self) -> int { self.v.intoInner() }
    public func getMut(&mut self) -> &mut int { self.v.getMut() }
    public func load(&self, order: Ordering) -> int { unsafe { atomicLoad(self.v.get() as *const int, order) } }
    public func store(&self, val: int, order: Ordering) { unsafe { atomicStore(self.v.get(), val, order) } }
    public func swap(&self, val: int, order: Ordering) -> int { unsafe { atomicSwap(self.v.get(), val, order) } }
    public func fetchAdd(&self, val: int, order: Ordering) -> int { unsafe { atomicAdd(self.v.get(), val, order) } }
    public func fetchSub(&self, val: int, order: Ordering) -> int { unsafe { atomicSub(self.v.get(), val, order) } }
    public func fetchAnd(&self, val: int, order: Ordering) -> int { unsafe { atomicAnd(self.v.get(), val, order) } }
    public func fetchOr(&self, val: int, order: Ordering) -> int { unsafe { atomicOr(self.v.get(), val, order) } }
    public func fetchXor(&self, val: int, order: Ordering) -> int { unsafe { atomicXor(self.v.get(), val, order) } }
    public func compareExchange(&self, current: int, newVal: int, success: Ordering, _failure: Ordering) -> Result<int, int> {
        unsafe { atomicCompareExchange(self.v.get(), current, newVal, success) }
    }
    public func compareExchangeWeak(&self, current: int, newVal: int, success: Ordering, failure: Ordering) -> Result<int, int> {
        self.compareExchange(current, newVal, success, failure)
    }
    public func fetchUpdate<F: FnMut(int) -> Option<int>>(&self, setOrder: Ordering, fetchOrder: Ordering, var f: F) -> Result<int, int> {
        var prev = self.load(fetchOrder)
        while let Option.Some(next) = f(prev) {
            match self.compareExchangeWeak(prev, next, setOrder, fetchOrder) {
                Result.Ok(x) => return Result.Ok(x)
                Result.Err(p) => { prev = p }
            }
        }
        Result.Err(prev)
    }
    public func fetchNand(&self, val: int, order: Ordering) -> int {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = !(prev & val)
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMax(&self, val: int, order: Ordering) -> int {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val > prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMin(&self, val: int, order: Ordering) -> int {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val < prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
}

implement Default for AtomicInt { func default() -> AtomicInt { AtomicInt.new(0) } }
implement Debug for AtomicInt { func fmt(&self, f: &mut Formatter) -> error<FmtError> { let v = self.load(Ordering.Relaxed); Debug.fmt(&v, f)? } }

// ---------------------------------------------------------------------------
// AtomicUint8
// ---------------------------------------------------------------------------

/// A `uint8` type which can be safely shared between threads.
public struct AtomicUint8 {
    v: UnsafeCell<uint8>
}

implement AtomicUint8 {
    public func new(v: uint8) -> AtomicUint8 { AtomicUint8 { v: UnsafeCell.new(v) } }
    public unsafe func fromPtr<a>(ptr: *mut uint8) -> &a AtomicUint8 { unsafe { &*(ptr as *const AtomicUint8) } }
    public func asPtr(&self) -> *mut uint8 { self.v.get() }
    public func intoInner(self) -> uint8 { self.v.intoInner() }
    public func getMut(&mut self) -> &mut uint8 { self.v.getMut() }
    public func load(&self, order: Ordering) -> uint8 { unsafe { atomicLoad(self.v.get() as *const uint8, order) } }
    public func store(&self, val: uint8, order: Ordering) { unsafe { atomicStore(self.v.get(), val, order) } }
    public func swap(&self, val: uint8, order: Ordering) -> uint8 { unsafe { atomicSwap(self.v.get(), val, order) } }
    public func fetchAdd(&self, val: uint8, order: Ordering) -> uint8 { unsafe { atomicAdd(self.v.get(), val, order) } }
    public func fetchSub(&self, val: uint8, order: Ordering) -> uint8 { unsafe { atomicSub(self.v.get(), val, order) } }
    public func fetchAnd(&self, val: uint8, order: Ordering) -> uint8 { unsafe { atomicAnd(self.v.get(), val, order) } }
    public func fetchOr(&self, val: uint8, order: Ordering) -> uint8 { unsafe { atomicOr(self.v.get(), val, order) } }
    public func fetchXor(&self, val: uint8, order: Ordering) -> uint8 { unsafe { atomicXor(self.v.get(), val, order) } }
    public func compareExchange(&self, current: uint8, newVal: uint8, success: Ordering, _failure: Ordering) -> Result<uint8, uint8> {
        unsafe { atomicCompareExchange(self.v.get(), current, newVal, success) }
    }
    public func compareExchangeWeak(&self, current: uint8, newVal: uint8, success: Ordering, failure: Ordering) -> Result<uint8, uint8> {
        self.compareExchange(current, newVal, success, failure)
    }
    public func fetchUpdate<F: FnMut(uint8) -> Option<uint8>>(&self, setOrder: Ordering, fetchOrder: Ordering, var f: F) -> Result<uint8, uint8> {
        var prev = self.load(fetchOrder)
        while let Option.Some(next) = f(prev) {
            match self.compareExchangeWeak(prev, next, setOrder, fetchOrder) {
                Result.Ok(x) => return Result.Ok(x)
                Result.Err(p) => { prev = p }
            }
        }
        Result.Err(prev)
    }
    public func fetchNand(&self, val: uint8, order: Ordering) -> uint8 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = !(prev & val)
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMax(&self, val: uint8, order: Ordering) -> uint8 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val > prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMin(&self, val: uint8, order: Ordering) -> uint8 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val < prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
}

implement Default for AtomicUint8 { func default() -> AtomicUint8 { AtomicUint8.new(0) } }
implement Debug for AtomicUint8 { func fmt(&self, f: &mut Formatter) -> error<FmtError> { let v = self.load(Ordering.Relaxed); Debug.fmt(&v, f)? } }

// ---------------------------------------------------------------------------
// AtomicUint16
// ---------------------------------------------------------------------------

/// A `uint16` type which can be safely shared between threads.
public struct AtomicUint16 {
    v: UnsafeCell<uint16>
}

implement AtomicUint16 {
    public func new(v: uint16) -> AtomicUint16 { AtomicUint16 { v: UnsafeCell.new(v) } }
    public unsafe func fromPtr<a>(ptr: *mut uint16) -> &a AtomicUint16 { unsafe { &*(ptr as *const AtomicUint16) } }
    public func asPtr(&self) -> *mut uint16 { self.v.get() }
    public func intoInner(self) -> uint16 { self.v.intoInner() }
    public func getMut(&mut self) -> &mut uint16 { self.v.getMut() }
    public func load(&self, order: Ordering) -> uint16 { unsafe { atomicLoad(self.v.get() as *const uint16, order) } }
    public func store(&self, val: uint16, order: Ordering) { unsafe { atomicStore(self.v.get(), val, order) } }
    public func swap(&self, val: uint16, order: Ordering) -> uint16 { unsafe { atomicSwap(self.v.get(), val, order) } }
    public func fetchAdd(&self, val: uint16, order: Ordering) -> uint16 { unsafe { atomicAdd(self.v.get(), val, order) } }
    public func fetchSub(&self, val: uint16, order: Ordering) -> uint16 { unsafe { atomicSub(self.v.get(), val, order) } }
    public func fetchAnd(&self, val: uint16, order: Ordering) -> uint16 { unsafe { atomicAnd(self.v.get(), val, order) } }
    public func fetchOr(&self, val: uint16, order: Ordering) -> uint16 { unsafe { atomicOr(self.v.get(), val, order) } }
    public func fetchXor(&self, val: uint16, order: Ordering) -> uint16 { unsafe { atomicXor(self.v.get(), val, order) } }
    public func compareExchange(&self, current: uint16, newVal: uint16, success: Ordering, _failure: Ordering) -> Result<uint16, uint16> {
        unsafe { atomicCompareExchange(self.v.get(), current, newVal, success) }
    }
    public func compareExchangeWeak(&self, current: uint16, newVal: uint16, success: Ordering, failure: Ordering) -> Result<uint16, uint16> {
        self.compareExchange(current, newVal, success, failure)
    }
    public func fetchUpdate<F: FnMut(uint16) -> Option<uint16>>(&self, setOrder: Ordering, fetchOrder: Ordering, var f: F) -> Result<uint16, uint16> {
        var prev = self.load(fetchOrder)
        while let Option.Some(next) = f(prev) {
            match self.compareExchangeWeak(prev, next, setOrder, fetchOrder) {
                Result.Ok(x) => return Result.Ok(x)
                Result.Err(p) => { prev = p }
            }
        }
        Result.Err(prev)
    }
    public func fetchNand(&self, val: uint16, order: Ordering) -> uint16 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = !(prev & val)
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMax(&self, val: uint16, order: Ordering) -> uint16 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val > prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMin(&self, val: uint16, order: Ordering) -> uint16 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val < prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
}

implement Default for AtomicUint16 { func default() -> AtomicUint16 { AtomicUint16.new(0) } }
implement Debug for AtomicUint16 { func fmt(&self, f: &mut Formatter) -> error<FmtError> { let v = self.load(Ordering.Relaxed); Debug.fmt(&v, f)? } }

// ---------------------------------------------------------------------------
// AtomicUint32
// ---------------------------------------------------------------------------

/// A `uint32` type which can be safely shared between threads.
public struct AtomicUint32 {
    v: UnsafeCell<uint32>
}

implement AtomicUint32 {
    public func new(v: uint32) -> AtomicUint32 { AtomicUint32 { v: UnsafeCell.new(v) } }
    public unsafe func fromPtr<a>(ptr: *mut uint32) -> &a AtomicUint32 { unsafe { &*(ptr as *const AtomicUint32) } }
    public func asPtr(&self) -> *mut uint32 { self.v.get() }
    public func intoInner(self) -> uint32 { self.v.intoInner() }
    public func getMut(&mut self) -> &mut uint32 { self.v.getMut() }
    public func load(&self, order: Ordering) -> uint32 { unsafe { atomicLoad(self.v.get() as *const uint32, order) } }
    public func store(&self, val: uint32, order: Ordering) { unsafe { atomicStore(self.v.get(), val, order) } }
    public func swap(&self, val: uint32, order: Ordering) -> uint32 { unsafe { atomicSwap(self.v.get(), val, order) } }
    public func fetchAdd(&self, val: uint32, order: Ordering) -> uint32 { unsafe { atomicAdd(self.v.get(), val, order) } }
    public func fetchSub(&self, val: uint32, order: Ordering) -> uint32 { unsafe { atomicSub(self.v.get(), val, order) } }
    public func fetchAnd(&self, val: uint32, order: Ordering) -> uint32 { unsafe { atomicAnd(self.v.get(), val, order) } }
    public func fetchOr(&self, val: uint32, order: Ordering) -> uint32 { unsafe { atomicOr(self.v.get(), val, order) } }
    public func fetchXor(&self, val: uint32, order: Ordering) -> uint32 { unsafe { atomicXor(self.v.get(), val, order) } }
    public func compareExchange(&self, current: uint32, newVal: uint32, success: Ordering, _failure: Ordering) -> Result<uint32, uint32> {
        unsafe { atomicCompareExchange(self.v.get(), current, newVal, success) }
    }
    public func compareExchangeWeak(&self, current: uint32, newVal: uint32, success: Ordering, failure: Ordering) -> Result<uint32, uint32> {
        self.compareExchange(current, newVal, success, failure)
    }
    public func fetchUpdate<F: FnMut(uint32) -> Option<uint32>>(&self, setOrder: Ordering, fetchOrder: Ordering, var f: F) -> Result<uint32, uint32> {
        var prev = self.load(fetchOrder)
        while let Option.Some(next) = f(prev) {
            match self.compareExchangeWeak(prev, next, setOrder, fetchOrder) {
                Result.Ok(x) => return Result.Ok(x)
                Result.Err(p) => { prev = p }
            }
        }
        Result.Err(prev)
    }
    public func fetchNand(&self, val: uint32, order: Ordering) -> uint32 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = !(prev & val)
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMax(&self, val: uint32, order: Ordering) -> uint32 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val > prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMin(&self, val: uint32, order: Ordering) -> uint32 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val < prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
}

implement Default for AtomicUint32 { func default() -> AtomicUint32 { AtomicUint32.new(0) } }
implement Debug for AtomicUint32 { func fmt(&self, f: &mut Formatter) -> error<FmtError> { let v = self.load(Ordering.Relaxed); Debug.fmt(&v, f)? } }

// ---------------------------------------------------------------------------
// AtomicUint64
// ---------------------------------------------------------------------------

/// A `uint64` type which can be safely shared between threads.
public struct AtomicUint64 {
    v: UnsafeCell<uint64>
}

implement AtomicUint64 {
    public func new(v: uint64) -> AtomicUint64 { AtomicUint64 { v: UnsafeCell.new(v) } }
    public unsafe func fromPtr<a>(ptr: *mut uint64) -> &a AtomicUint64 { unsafe { &*(ptr as *const AtomicUint64) } }
    public func asPtr(&self) -> *mut uint64 { self.v.get() }
    public func intoInner(self) -> uint64 { self.v.intoInner() }
    public func getMut(&mut self) -> &mut uint64 { self.v.getMut() }
    public func load(&self, order: Ordering) -> uint64 { unsafe { atomicLoad(self.v.get() as *const uint64, order) } }
    public func store(&self, val: uint64, order: Ordering) { unsafe { atomicStore(self.v.get(), val, order) } }
    public func swap(&self, val: uint64, order: Ordering) -> uint64 { unsafe { atomicSwap(self.v.get(), val, order) } }
    public func fetchAdd(&self, val: uint64, order: Ordering) -> uint64 { unsafe { atomicAdd(self.v.get(), val, order) } }
    public func fetchSub(&self, val: uint64, order: Ordering) -> uint64 { unsafe { atomicSub(self.v.get(), val, order) } }
    public func fetchAnd(&self, val: uint64, order: Ordering) -> uint64 { unsafe { atomicAnd(self.v.get(), val, order) } }
    public func fetchOr(&self, val: uint64, order: Ordering) -> uint64 { unsafe { atomicOr(self.v.get(), val, order) } }
    public func fetchXor(&self, val: uint64, order: Ordering) -> uint64 { unsafe { atomicXor(self.v.get(), val, order) } }
    public func compareExchange(&self, current: uint64, newVal: uint64, success: Ordering, _failure: Ordering) -> Result<uint64, uint64> {
        unsafe { atomicCompareExchange(self.v.get(), current, newVal, success) }
    }
    public func compareExchangeWeak(&self, current: uint64, newVal: uint64, success: Ordering, failure: Ordering) -> Result<uint64, uint64> {
        self.compareExchange(current, newVal, success, failure)
    }
    public func fetchUpdate<F: FnMut(uint64) -> Option<uint64>>(&self, setOrder: Ordering, fetchOrder: Ordering, var f: F) -> Result<uint64, uint64> {
        var prev = self.load(fetchOrder)
        while let Option.Some(next) = f(prev) {
            match self.compareExchangeWeak(prev, next, setOrder, fetchOrder) {
                Result.Ok(x) => return Result.Ok(x)
                Result.Err(p) => { prev = p }
            }
        }
        Result.Err(prev)
    }
    public func fetchNand(&self, val: uint64, order: Ordering) -> uint64 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = !(prev & val)
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMax(&self, val: uint64, order: Ordering) -> uint64 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val > prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMin(&self, val: uint64, order: Ordering) -> uint64 {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val < prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
}

implement Default for AtomicUint64 { func default() -> AtomicUint64 { AtomicUint64.new(0) } }
implement Debug for AtomicUint64 { func fmt(&self, f: &mut Formatter) -> error<FmtError> { let v = self.load(Ordering.Relaxed); Debug.fmt(&v, f)? } }

// ---------------------------------------------------------------------------
// AtomicUint
// ---------------------------------------------------------------------------

/// A `uint` (pointer-sized unsigned integer) type which can be safely shared between threads.
public struct AtomicUint {
    v: UnsafeCell<uint>
}

implement AtomicUint {
    public func new(v: uint) -> AtomicUint { AtomicUint { v: UnsafeCell.new(v) } }
    public unsafe func fromPtr<a>(ptr: *mut uint) -> &a AtomicUint { unsafe { &*(ptr as *const AtomicUint) } }
    public func asPtr(&self) -> *mut uint { self.v.get() }
    public func intoInner(self) -> uint { self.v.intoInner() }
    public func getMut(&mut self) -> &mut uint { self.v.getMut() }
    public func load(&self, order: Ordering) -> uint { unsafe { atomicLoad(self.v.get() as *const uint, order) } }
    public func store(&self, val: uint, order: Ordering) { unsafe { atomicStore(self.v.get(), val, order) } }
    public func swap(&self, val: uint, order: Ordering) -> uint { unsafe { atomicSwap(self.v.get(), val, order) } }
    public func fetchAdd(&self, val: uint, order: Ordering) -> uint { unsafe { atomicAdd(self.v.get(), val, order) } }
    public func fetchSub(&self, val: uint, order: Ordering) -> uint { unsafe { atomicSub(self.v.get(), val, order) } }
    public func fetchAnd(&self, val: uint, order: Ordering) -> uint { unsafe { atomicAnd(self.v.get(), val, order) } }
    public func fetchOr(&self, val: uint, order: Ordering) -> uint { unsafe { atomicOr(self.v.get(), val, order) } }
    public func fetchXor(&self, val: uint, order: Ordering) -> uint { unsafe { atomicXor(self.v.get(), val, order) } }
    public func compareExchange(&self, current: uint, newVal: uint, success: Ordering, _failure: Ordering) -> Result<uint, uint> {
        unsafe { atomicCompareExchange(self.v.get(), current, newVal, success) }
    }
    public func compareExchangeWeak(&self, current: uint, newVal: uint, success: Ordering, failure: Ordering) -> Result<uint, uint> {
        self.compareExchange(current, newVal, success, failure)
    }
    public func fetchUpdate<F: FnMut(uint) -> Option<uint>>(&self, setOrder: Ordering, fetchOrder: Ordering, var f: F) -> Result<uint, uint> {
        var prev = self.load(fetchOrder)
        while let Option.Some(next) = f(prev) {
            match self.compareExchangeWeak(prev, next, setOrder, fetchOrder) {
                Result.Ok(x) => return Result.Ok(x)
                Result.Err(p) => { prev = p }
            }
        }
        Result.Err(prev)
    }
    public func fetchNand(&self, val: uint, order: Ordering) -> uint {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = !(prev & val)
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMax(&self, val: uint, order: Ordering) -> uint {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val > prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
    public func fetchMin(&self, val: uint, order: Ordering) -> uint {
        var prev = self.load(Ordering.Relaxed)
        loop {
            let next = if val < prev { val } else { prev }
            match self.compareExchangeWeak(prev, next, order, Ordering.Relaxed) {
                Result.Ok(x) => return x
                Result.Err(p) => { prev = p }
            }
        }
    }
}

implement Default for AtomicUint { func default() -> AtomicUint { AtomicUint.new(0) } }
implement Debug for AtomicUint { func fmt(&self, f: &mut Formatter) -> error<FmtError> { let v = self.load(Ordering.Relaxed); Debug.fmt(&v, f)? } }

// ---------------------------------------------------------------------------
// AtomicPtr<T>
// ---------------------------------------------------------------------------

/// A raw pointer type which can be safely shared between threads.
public struct AtomicPtr<T> {
    p: UnsafeCell<*mut T>
}

implement<T> AtomicPtr<T> {
    public func new(p: *mut T) -> AtomicPtr<T> {
        AtomicPtr { p: UnsafeCell.new(p) }
    }

    public unsafe func fromPtr<a>(ptr: *mut *mut T) -> &a AtomicPtr<T> {
        unsafe { &*(ptr as *const AtomicPtr<T>) }
    }

    public func asPtr(&self) -> *mut *mut T {
        self.p.get()
    }

    public func intoInner(self) -> *mut T {
        self.p.intoInner()
    }

    public func getMut(&mut self) -> &mut *mut T {
        self.p.getMut()
    }

    public func load(&self, order: Ordering) -> *mut T {
        let raw = unsafe { atomicLoad(self.p.get() as *const uint, order) }
        raw as *mut T
    }

    public func store(&self, ptr: *mut T, order: Ordering) {
        unsafe { atomicStore(self.p.get() as *mut uint, ptr as uint, order) }
    }

    public func swap(&self, ptr: *mut T, order: Ordering) -> *mut T {
        let raw = unsafe { atomicSwap(self.p.get() as *mut uint, ptr as uint, order) }
        raw as *mut T
    }

    public func compareExchange(
        &self,
        current: *mut T,
        newVal: *mut T,
        success: Ordering,
        _failure: Ordering
    ) -> Result<*mut T, *mut T> {
        match unsafe { atomicCompareExchange(self.p.get() as *mut uint, current as uint, newVal as uint, success) } {
            Result.Ok(prev) => Result.Ok(prev as *mut T)
            Result.Err(prev) => Result.Err(prev as *mut T)
        }
    }

    public func compareExchangeWeak(
        &self,
        current: *mut T,
        newVal: *mut T,
        success: Ordering,
        failure: Ordering
    ) -> Result<*mut T, *mut T> {
        self.compareExchange(current, newVal, success, failure)
    }

    public func fetchUpdate<F: FnMut(*mut T) -> Option<*mut T>>(
        &self,
        setOrder: Ordering,
        fetchOrder: Ordering,
        var f: F
    ) -> Result<*mut T, *mut T> {
        var prev = self.load(fetchOrder)
        while let Option.Some(next) = f(prev) {
            match self.compareExchangeWeak(prev, next, setOrder, fetchOrder) {
                Result.Ok(x) => return Result.Ok(x)
                Result.Err(p) => { prev = p }
            }
        }
        Result.Err(prev)
    }
}

implement<T> Default for AtomicPtr<T> {
    func default() -> AtomicPtr<T> { AtomicPtr.new(0 as uint as *mut T) }
}

implement<T> Debug for AtomicPtr<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        write(f, "{:#x}", self.load(Ordering.Relaxed) as uint)?
    }
}

unsafe implement Sync for AtomicBool {}
unsafe implement Sync for AtomicInt8 {}
unsafe implement Sync for AtomicInt16 {}
unsafe implement Sync for AtomicInt32 {}
unsafe implement Sync for AtomicInt64 {}
unsafe implement Sync for AtomicInt {}
unsafe implement Sync for AtomicUint8 {}
unsafe implement Sync for AtomicUint16 {}
unsafe implement Sync for AtomicUint32 {}
unsafe implement Sync for AtomicUint64 {}
unsafe implement Sync for AtomicUint {}
unsafe implement<T> Sync for AtomicPtr<T> {}
