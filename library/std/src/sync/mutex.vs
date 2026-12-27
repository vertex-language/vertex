// Synchronization primitives (`std/sync`): `Mutex`, `RwLock`, `Condition`, `Once`.
//
// `Arc` lives in `alloc/sync` and `atomic` lives in `core/sync/atomic`; both
// merge automatically into bare `"sync"` imports.

package sync

import { Option } from "core/option"
import { Send, Sync } from "core/marker"
import { Default } from "core/default"
import { Deref, DerefMut, Drop, FnOnce } from "core/ops"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { UnsafeCell } from "core/cell"
import { AtomicBool, Ordering } from "core/sync/atomic"
import { null } from "core/ptr"
import { Box } from "alloc/boxed"
import { Duration } from "core/time"
@cfg(target_os = "windows")
import "std/sys"

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func pthread_mutex_init(mutex: *mut uint8, attr: *const uint8) -> c_int
    func pthread_mutex_destroy(mutex: *mut uint8) -> c_int
    func pthread_mutex_lock(mutex: *mut uint8) -> c_int
    func pthread_mutex_trylock(mutex: *mut uint8) -> c_int
    func pthread_mutex_unlock(mutex: *mut uint8) -> c_int

    func pthread_rwlock_init(lock: *mut uint8, attr: *const uint8) -> c_int
    func pthread_rwlock_destroy(lock: *mut uint8) -> c_int
    func pthread_rwlock_rdlock(lock: *mut uint8) -> c_int
    func pthread_rwlock_tryrdlock(lock: *mut uint8) -> c_int
    func pthread_rwlock_wrlock(lock: *mut uint8) -> c_int
    func pthread_rwlock_trywrlock(lock: *mut uint8) -> c_int
    func pthread_rwlock_unlock(lock: *mut uint8) -> c_int

    func pthread_cond_init(cond: *mut uint8, attr: *const uint8) -> c_int
    func pthread_cond_destroy(cond: *mut uint8) -> c_int
    func pthread_cond_wait(cond: *mut uint8, mutex: *mut uint8) -> c_int
    func pthread_cond_signal(cond: *mut uint8) -> c_int
    func pthread_cond_broadcast(cond: *mut uint8) -> c_int
    func pthread_cond_timedwait(cond: *mut uint8, mutex: *mut uint8, abstime: *const Timespec) -> c_int
    func clock_gettime(clkId: c_int, tp: *mut Timespec) -> c_int
}

// Windows: the same operations on slim reader/writer locks and condition
// variables. Both are pointer-sized and ready when zeroed, so the heap
// storage below works as is, and neither needs destroying.
@cfg(target_os = "windows")
unsafe func pthread_mutex_init(mutex: *mut uint8, attr: *const uint8) -> c_int { 0 }
@cfg(target_os = "windows")
unsafe func pthread_mutex_destroy(mutex: *mut uint8) -> c_int { 0 }
@cfg(target_os = "windows")
unsafe func pthread_mutex_lock(mutex: *mut uint8) -> c_int {
    unsafe { sys.AcquireSRWLockExclusive(mutex) }
    0
}
@cfg(target_os = "windows")
unsafe func pthread_mutex_trylock(mutex: *mut uint8) -> c_int {
    if unsafe { sys.TryAcquireSRWLockExclusive(mutex) } != 0 { 0 } else { 16 }
}
@cfg(target_os = "windows")
unsafe func pthread_mutex_unlock(mutex: *mut uint8) -> c_int {
    unsafe { sys.ReleaseSRWLockExclusive(mutex) }
    0
}
@cfg(target_os = "windows")
unsafe func pthread_rwlock_init(lock: *mut uint8, attr: *const uint8) -> c_int { 0 }
@cfg(target_os = "windows")
unsafe func pthread_rwlock_destroy(lock: *mut uint8) -> c_int { 0 }
@cfg(target_os = "windows")
unsafe func pthread_rwlock_rdlock(lock: *mut uint8) -> c_int {
    unsafe { sys.AcquireSRWLockShared(lock) }
    0
}
@cfg(target_os = "windows")
unsafe func pthread_rwlock_tryrdlock(lock: *mut uint8) -> c_int {
    if unsafe { sys.TryAcquireSRWLockShared(lock) } != 0 { 0 } else { 16 }
}
@cfg(target_os = "windows")
unsafe func pthread_rwlock_wrlock(lock: *mut uint8) -> c_int {
    unsafe { sys.AcquireSRWLockExclusive(lock) }
    0
}
@cfg(target_os = "windows")
unsafe func pthread_rwlock_trywrlock(lock: *mut uint8) -> c_int {
    if unsafe { sys.TryAcquireSRWLockExclusive(lock) } != 0 { 0 } else { 16 }
}
@cfg(target_os = "windows")
unsafe func pthread_cond_init(cond: *mut uint8, attr: *const uint8) -> c_int { 0 }
@cfg(target_os = "windows")
unsafe func pthread_cond_destroy(cond: *mut uint8) -> c_int { 0 }
@cfg(target_os = "windows")
unsafe func pthread_cond_wait(cond: *mut uint8, mutex: *mut uint8) -> c_int {
    let _ = unsafe { sys.SleepConditionVariableSRW(cond, mutex, sys.INFINITE, 0) }
    0
}
@cfg(target_os = "windows")
unsafe func pthread_cond_signal(cond: *mut uint8) -> c_int {
    unsafe { sys.WakeConditionVariable(cond) }
    0
}
@cfg(target_os = "windows")
unsafe func pthread_cond_broadcast(cond: *mut uint8) -> c_int {
    unsafe { sys.WakeAllConditionVariable(cond) }
    0
}

/// `struct timespec`, for `pthread_cond_timedwait`'s absolute deadline.
@cfg(not(target_os = "windows"))
@repr(C)
struct Timespec {
    tvSec: int64
    tvNsec: int64
}

// `CLOCK_REALTIME` is 0 on macOS, Linux and Android; condition variables
// time out against it by default.
@cfg(not(target_os = "windows"))
const CLOCK_REALTIME: c_int = 0

/// Heap-pinned raw `pthread_mutex_t` storage (64 bytes, 8-byte aligned).
struct RawMutex {
    storage: *mut [uint64; 8]
}

implement RawMutex {
    func new() -> RawMutex {
        let b = Box.new([0 as uint64; 8])
        let ptr = Box.intoRaw(b)
        let _ = unsafe { pthread_mutex_init(ptr as *mut uint8, null<uint8>()) }
        RawMutex { storage: ptr }
    }

    func rawPtr(&self) -> *mut uint8 {
        self.storage as *mut uint8
    }

    func lock(&self) {
        let _ = unsafe { pthread_mutex_lock(self.storage as *mut uint8) }
    }

    func tryLock(&self) -> bool {
        unsafe { pthread_mutex_trylock(self.storage as *mut uint8) == 0 }
    }

    func unlock(&self) {
        let _ = unsafe { pthread_mutex_unlock(self.storage as *mut uint8) }
    }
}

implement Drop for RawMutex {
    func drop(&mut self) {
        let _ = unsafe { pthread_mutex_destroy(self.storage as *mut uint8) }
        let _boxed = unsafe { Box.fromRaw(self.storage) }
    }
}

/// A mutual exclusion primitive useful for protecting shared data.
///
/// Vertex's `Mutex` does not poison on panic; `lock()` returns a `MutexGuard`
/// directly.
public struct Mutex<T> {
    raw: RawMutex
    data: UnsafeCell<T>
}

unsafe implement<T: Send> Send for Mutex<T> {}
unsafe implement<T: Send> Sync for Mutex<T> {}

implement<T> Mutex<T> {
    /// Creates a new mutex in an unlocked state ready for use.
    public func new(value: T) -> Mutex<T> {
        Mutex {
            raw: RawMutex.new(),
            data: UnsafeCell.new(value),
        }
    }

    /// Acquires the mutex, blocking the current thread until it is able to do so.
    public func lock<a>(&a self) -> MutexGuard<a, T> {
        self.raw.lock()
        MutexGuard { lock: self }
    }

    /// Attempts to acquire this lock without blocking.
    public func tryLock<a>(&a self) -> Option<MutexGuard<a, T>> {
        if self.raw.tryLock() {
            Option.Some(MutexGuard { lock: self })
        } else {
            Option.None
        }
    }

    /// Returns a mutable reference to the underlying data (safe because `&mut self` guarantees exclusive access).
    public func getMut(&mut self) -> &mut T {
        self.data.getMut()
    }

    /// Consumes this mutex, returning the underlying data.
    public func intoInner(self) -> T {
        self.data.intoInner()
    }
}

implement<T: Default> Default for Mutex<T> {
    func default() -> Mutex<T> { Mutex.new(T.default()) }
}

implement<T: Debug> Debug for Mutex<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("Mutex { data: ")?;
        let guard = self.lock()
        Debug.fmt(guard.deref(), f)?;
        f.writeStr(" }")?
    }
}

/// An RAII implementation of a scoped lock of a `Mutex`.
public struct MutexGuard<a, T> {
    lock: &a Mutex<T>
}

unsafe implement<a, T: Sync> Sync for MutexGuard<a, T> {}

implement<a, T> Deref for MutexGuard<a, T> {
    type Target = T

    func deref(&self) -> &T {
        unsafe { &*self.lock.data.get() }
    }
}

implement<a, T> DerefMut for MutexGuard<a, T> {
    func derefMut(&mut self) -> &mut T {
        unsafe { &mut *self.lock.data.get() }
    }
}

implement<a, T> Drop for MutexGuard<a, T> {
    func drop(&mut self) {
        self.lock.raw.unlock()
    }
}

/// Heap-pinned raw `pthread_rwlock_t` storage (200 bytes, 8-byte aligned).
struct RawRwLock {
    storage: *mut [uint64; 25]
}

implement RawRwLock {
    func new() -> RawRwLock {
        let b = Box.new([0 as uint64; 25])
        let ptr = Box.intoRaw(b)
        let _ = unsafe { pthread_rwlock_init(ptr as *mut uint8, null<uint8>()) }
        RawRwLock { storage: ptr }
    }

    func read(&self) {
        let _ = unsafe { pthread_rwlock_rdlock(self.storage as *mut uint8) }
    }

    func tryRead(&self) -> bool {
        unsafe { pthread_rwlock_tryrdlock(self.storage as *mut uint8) == 0 }
    }

    func write(&self) {
        let _ = unsafe { pthread_rwlock_wrlock(self.storage as *mut uint8) }
    }

    func tryWrite(&self) -> bool {
        unsafe { pthread_rwlock_trywrlock(self.storage as *mut uint8) == 0 }
    }

    @cfg(not(target_os = "windows"))
    func readUnlock(&self) {
        let _ = unsafe { pthread_rwlock_unlock(self.storage as *mut uint8) }
    }

    @cfg(not(target_os = "windows"))
    func writeUnlock(&self) {
        let _ = unsafe { pthread_rwlock_unlock(self.storage as *mut uint8) }
    }

    @cfg(target_os = "windows")
    func readUnlock(&self) {
        unsafe { sys.ReleaseSRWLockShared(self.storage as *mut uint8) }
    }

    @cfg(target_os = "windows")
    func writeUnlock(&self) {
        unsafe { sys.ReleaseSRWLockExclusive(self.storage as *mut uint8) }
    }
}

implement Drop for RawRwLock {
    func drop(&mut self) {
        let _ = unsafe { pthread_rwlock_destroy(self.storage as *mut uint8) }
        let _boxed = unsafe { Box.fromRaw(self.storage) }
    }
}

/// A reader-writer lock allowing multiple concurrent readers or one exclusive writer.
public struct RwLock<T> {
    raw: RawRwLock
    data: UnsafeCell<T>
}

unsafe implement<T: Send> Send for RwLock<T> {}
unsafe implement<T: Send + Sync> Sync for RwLock<T> {}

implement<T> RwLock<T> {
    public func new(value: T) -> RwLock<T> {
        RwLock { raw: RawRwLock.new(), data: UnsafeCell.new(value) }
    }

    public func read<a>(&a self) -> RwLockReadGuard<a, T> {
        self.raw.read()
        RwLockReadGuard { lock: self }
    }

    public func tryRead<a>(&a self) -> Option<RwLockReadGuard<a, T>> {
        if self.raw.tryRead() {
            Option.Some(RwLockReadGuard { lock: self })
        } else {
            Option.None
        }
    }

    public func write<a>(&a self) -> RwLockWriteGuard<a, T> {
        self.raw.write()
        RwLockWriteGuard { lock: self }
    }

    public func tryWrite<a>(&a self) -> Option<RwLockWriteGuard<a, T>> {
        if self.raw.tryWrite() {
            Option.Some(RwLockWriteGuard { lock: self })
        } else {
            Option.None
        }
    }

    public func getMut(&mut self) -> &mut T { self.data.getMut() }
    public func intoInner(self) -> T { self.data.intoInner() }
}

implement<T: Default> Default for RwLock<T> {
    func default() -> RwLock<T> { RwLock.new(T.default()) }
}

public struct RwLockReadGuard<a, T> {
    lock: &a RwLock<T>
}

implement<a, T> Deref for RwLockReadGuard<a, T> {
    type Target = T
    func deref(&self) -> &T { unsafe { &*self.lock.data.get() } }
}

implement<a, T> Drop for RwLockReadGuard<a, T> {
    func drop(&mut self) { self.lock.raw.readUnlock() }
}

public struct RwLockWriteGuard<a, T> {
    lock: &a RwLock<T>
}

implement<a, T> Deref for RwLockWriteGuard<a, T> {
    type Target = T
    func deref(&self) -> &T { unsafe { &*self.lock.data.get() } }
}

implement<a, T> DerefMut for RwLockWriteGuard<a, T> {
    func derefMut(&mut self) -> &mut T { unsafe { &mut *self.lock.data.get() } }
}

implement<a, T> Drop for RwLockWriteGuard<a, T> {
    func drop(&mut self) { self.lock.raw.writeUnlock() }
}

/// A condition variable (Rust's `Condvar`).
public struct Condition {
    storage: *mut [uint64; 6]
}

/// Rust-compatible alias for `Condition`.
public type Condvar = Condition

unsafe implement Send for Condition {}
unsafe implement Sync for Condition {}

implement Condition {
    /// Creates a new condition variable ready to be waited on and notified.
    public func new() -> Condition {
        let b = Box.new([0 as uint64; 6])
        let ptr = Box.intoRaw(b)
        let _ = unsafe { pthread_cond_init(ptr as *mut uint8, null<uint8>()) }
        Condition { storage: ptr }
    }

    /// Blocks the current thread until this condition variable receives a notification.
    public func wait<a, T>(&self, guard: MutexGuard<a, T>) -> MutexGuard<a, T> {
        let _ = unsafe { pthread_cond_wait(self.storage as *mut uint8, guard.lock.raw.rawPtr()) }
        guard
    }

    /// Blocks like `wait`, but for at most `dur`. Returns the guard and
    /// whether the wait timed out; like `wait`, it may also return early.
    @cfg(target_os = "windows")
    public func waitTimeout<a, T>(&self, guard: MutexGuard<a, T>, dur: Duration) -> (MutexGuard<a, T>, bool) {
        let ms = sys.timeoutMs(dur.asNanos())
        let ok = unsafe { sys.SleepConditionVariableSRW(self.storage as *mut uint8, guard.lock.raw.rawPtr(), ms, 0) }
        (guard, ok == 0 && unsafe { sys.GetLastError() } == sys.ERROR_TIMEOUT)
    }

    /// Blocks like `wait`, but for at most `dur`. Returns the guard and
    /// whether the wait timed out; like `wait`, it may also return early.
    @cfg(not(target_os = "windows"))
    public func waitTimeout<a, T>(&self, guard: MutexGuard<a, T>, dur: Duration) -> (MutexGuard<a, T>, bool) {
        var now = Timespec { tvSec: 0, tvNsec: 0 }
        let _ = unsafe { clock_gettime(CLOCK_REALTIME, &mut now as *mut Timespec) }
        // Cap at about 100 years so the deadline can't overflow.
        let capSecs: uint64 = 3155760000
        let secs = if dur.asSecs() > capSecs { capSecs } else { dur.asSecs() }
        var tvSec = now.tvSec + secs as int64
        var tvNsec = now.tvNsec + dur.subsecNanos() as int64
        if tvNsec >= 1000000000 {
            tvNsec -= 1000000000
            tvSec += 1
        }
        let deadline = Timespec { tvSec, tvNsec }
        let rc = unsafe {
            pthread_cond_timedwait(self.storage as *mut uint8, guard.lock.raw.rawPtr(), &deadline as *const Timespec)
        }
        // ETIMEDOUT is 60 on macOS and 110 on Linux and Android.
        (guard, rc == 60 || rc == 110)
    }

    /// Wakes up one blocked thread on this condition variable.
    public func notifyOne(&self) {
        let _ = unsafe { pthread_cond_signal(self.storage as *mut uint8) }
    }

    /// Wakes up all blocked threads on this condition variable.
    public func notifyAll(&self) {
        let _ = unsafe { pthread_cond_broadcast(self.storage as *mut uint8) }
    }
}

implement Default for Condition {
    func default() -> Condition { Condition.new() }
}

implement Drop for Condition {
    func drop(&mut self) {
        let _ = unsafe { pthread_cond_destroy(self.storage as *mut uint8) }
        let _boxed = unsafe { Box.fromRaw(self.storage) }
    }
}

/// A synchronization primitive for running a one-time initialization.
public struct Once {
    done: AtomicBool
    lock: Mutex<bool>
}

unsafe implement Send for Once {}
unsafe implement Sync for Once {}

implement Once {
    public func new() -> Once {
        Once { done: AtomicBool.new(false), lock: Mutex.new(false) }
    }

    public func isCompleted(&self) -> bool {
        self.done.load(Ordering.Acquire)
    }

    public func callOnce<F: FnOnce()>(&self, f: F) {
        if self.done.load(Ordering.Acquire) {
            return
        }
        var guard = self.lock.lock()
        if !*guard {
            f()
            *guard = true
            self.done.store(true, Ordering.Release)
        }
    }
}

implement Default for Once {
    func default() -> Once { Once.new() }
}
