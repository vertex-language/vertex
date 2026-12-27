// Async synchronization primitives (`task.Mutex`, `task.RwLock`): guards may
// safely be held across `.await` points.

package task

import { Option } from "core/option"
import { Send, Sync } from "core/marker"
import { Default } from "core/default"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { Deref, DerefMut, Drop } from "core/ops"
import { UnsafeCell } from "core/cell"
import { Poll, Context, Waker } from "core/task"
import { pollFn } from "core/future"
import { replace } from "core/mem"
import { Vec } from "alloc/vec"
import { Mutex as SyncMutex } from "std/sync"

func parkWaker(list: &mut Vec<Waker>, cx: &mut Context) {
    for w in list.iter() {
        if w.willWake(cx.waker()) {
            return
        }
    }
    list.push(cx.waker().clone())
}

func wakeOne(list: &mut Vec<Waker>) {
    if !list.isEmpty() {
        let w = list.remove(0)
        w.wake()
    }
}

func wakeAll(list: &mut Vec<Waker>) {
    let all = replace(list, Vec.new())
    for w in all {
        w.wake()
    }
}

// ---------------------------------------------------------------------------
// task.Mutex<T>
// ---------------------------------------------------------------------------

struct AsyncMutexState {
    locked: bool
    waiters: Vec<Waker>
}

/// An asynchronous mutual exclusion lock whose guard can be held across `.await`.
///
/// For short critical sections without `.await`, prefer `sync.Mutex`.
public struct Mutex<T> {
    state: SyncMutex<AsyncMutexState>
    value: UnsafeCell<T>
}

unsafe implement<T: Send> Send for Mutex<T> {}
unsafe implement<T: Send> Sync for Mutex<T> {}

/// An RAII guard for an asynchronously locked `task.Mutex<T>`.
public struct MutexGuard<a, T> {
    lock: &a Mutex<T>
}

unsafe implement<a, T: Send> Send for MutexGuard<a, T> {}
unsafe implement<a, T: Sync> Sync for MutexGuard<a, T> {}

implement<T> Mutex<T> {
    /// Creates a new unlocked async `Mutex`.
    public func new(value: T) -> Mutex<T> {
        Mutex {
            state: SyncMutex.new(AsyncMutexState { locked: false, waiters: Vec.new() }),
            value: UnsafeCell.new(value),
        }
    }

    /// Acquires the lock asynchronously, waiting until it becomes available.
    public async func lock<a>(&a self) -> MutexGuard<a, T> {
        pollFn(func(cx: &mut Context) -> Poll<MutexGuard<a, T>> {
            var st = self.state.lock()
            if !st.locked {
                st.locked = true
                return Poll.Ready(MutexGuard { lock: self })
            }
            parkWaker(&mut st.waiters, cx)
            Poll.Pending
        }).await
    }

    /// Attempts to acquire the lock immediately without awaiting.
    public func tryLock<a>(&a self) -> Option<MutexGuard<a, T>> {
        var st = self.state.lock()
        if !st.locked {
            st.locked = true
            Option.Some(MutexGuard { lock: self })
        } else {
            Option.None
        }
    }

    /// Consumes the mutex and returns the underlying data.
    public func intoInner(self) -> T {
        self.value.intoInner()
    }

    /// Returns a mutable reference to the underlying data without locking.
    public func getMut(&mut self) -> &mut T {
        self.value.getMut()
    }
}

implement<a, T> Deref for MutexGuard<a, T> {
    type Target = T
    func deref(&self) -> &T {
        unsafe { &*self.lock.value.get() }
    }
}

implement<a, T> DerefMut for MutexGuard<a, T> {
    func derefMut(&mut self) -> &mut T {
        unsafe { &mut *self.lock.value.get() }
    }
}

implement<a, T> Drop for MutexGuard<a, T> {
    func drop(&mut self) {
        var st = self.lock.state.lock()
        st.locked = false
        wakeOne(&mut st.waiters)
    }
}

implement<T: Default> Default for Mutex<T> {
    func default() -> Mutex<T> { Mutex.new(T.default()) }
}

implement<T: Debug> Debug for Mutex<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match self.tryLock() {
            Option.Some(g) => {
                var ds = f.debugStruct("Mutex")
                ds.field("data", &*g).finish()?
            }
            Option.None => f.writeStr("Mutex { data: <locked> }")?
        }
    }
}

// ---------------------------------------------------------------------------
// task.RwLock<T>
// ---------------------------------------------------------------------------

struct AsyncRwState {
    /// 0 = unlocked, >0 = active readers, -1 = active writer.
    readers: int
    readersWaiting: Vec<Waker>
    writersWaiting: Vec<Waker>
}

/// An asynchronous reader-writer lock whose guards may be held across `.await`.
public struct RwLock<T> {
    state: SyncMutex<AsyncRwState>
    value: UnsafeCell<T>
}

unsafe implement<T: Send> Send for RwLock<T> {}
unsafe implement<T: Send + Sync> Sync for RwLock<T> {}

/// Shared read guard for `task.RwLock<T>`.
public struct RwLockReadGuard<a, T> {
    lock: &a RwLock<T>
}

/// Exclusive write guard for `task.RwLock<T>`.
public struct RwLockWriteGuard<a, T> {
    lock: &a RwLock<T>
}

unsafe implement<a, T: Sync> Send for RwLockReadGuard<a, T> {}
unsafe implement<a, T: Sync> Sync for RwLockReadGuard<a, T> {}
unsafe implement<a, T: Send> Send for RwLockWriteGuard<a, T> {}
unsafe implement<a, T: Sync> Sync for RwLockWriteGuard<a, T> {}

implement<T> RwLock<T> {
    /// Creates a new unlocked async `RwLock`.
    public func new(value: T) -> RwLock<T> {
        RwLock {
            state: SyncMutex.new(AsyncRwState {
                readers: 0,
                readersWaiting: Vec.new(),
                writersWaiting: Vec.new(),
            }),
            value: UnsafeCell.new(value),
        }
    }

    /// Acquires shared read access asynchronously.
    public async func read<a>(&a self) -> RwLockReadGuard<a, T> {
        pollFn(func(cx: &mut Context) -> Poll<RwLockReadGuard<a, T>> {
            var st = self.state.lock()
            if st.readers >= 0 && st.writersWaiting.isEmpty() {
                st.readers += 1
                return Poll.Ready(RwLockReadGuard { lock: self })
            }
            parkWaker(&mut st.readersWaiting, cx)
            Poll.Pending
        }).await
    }

    /// Attempts to acquire shared read access without awaiting.
    public func tryRead<a>(&a self) -> Option<RwLockReadGuard<a, T>> {
        var st = self.state.lock()
        if st.readers >= 0 && st.writersWaiting.isEmpty() {
            st.readers += 1
            Option.Some(RwLockReadGuard { lock: self })
        } else {
            Option.None
        }
    }

    /// Acquires exclusive write access asynchronously.
    public async func write<a>(&a self) -> RwLockWriteGuard<a, T> {
        pollFn(func(cx: &mut Context) -> Poll<RwLockWriteGuard<a, T>> {
            var st = self.state.lock()
            if st.readers == 0 {
                st.readers = -1
                return Poll.Ready(RwLockWriteGuard { lock: self })
            }
            parkWaker(&mut st.writersWaiting, cx)
            Poll.Pending
        }).await
    }

    /// Attempts to acquire exclusive write access without awaiting.
    public func tryWrite<a>(&a self) -> Option<RwLockWriteGuard<a, T>> {
        var st = self.state.lock()
        if st.readers == 0 {
            st.readers = -1
            Option.Some(RwLockWriteGuard { lock: self })
        } else {
            Option.None
        }
    }

    /// Consumes the lock and returns the underlying data.
    public func intoInner(self) -> T {
        self.value.intoInner()
    }

    /// Returns a mutable reference to the underlying data without locking.
    public func getMut(&mut self) -> &mut T {
        self.value.getMut()
    }
}

implement<a, T> Deref for RwLockReadGuard<a, T> {
    type Target = T
    func deref(&self) -> &T {
        unsafe { &*self.lock.value.get() }
    }
}

implement<a, T> Drop for RwLockReadGuard<a, T> {
    func drop(&mut self) {
        var st = self.lock.state.lock()
        st.readers -= 1
        if st.readers == 0 {
            if !st.writersWaiting.isEmpty() {
                wakeOne(&mut st.writersWaiting)
            } else {
                wakeAll(&mut st.readersWaiting)
            }
        }
    }
}

implement<a, T> Deref for RwLockWriteGuard<a, T> {
    type Target = T
    func deref(&self) -> &T {
        unsafe { &*self.lock.value.get() }
    }
}

implement<a, T> DerefMut for RwLockWriteGuard<a, T> {
    func derefMut(&mut self) -> &mut T {
        unsafe { &mut *self.lock.value.get() }
    }
}

implement<a, T> Drop for RwLockWriteGuard<a, T> {
    func drop(&mut self) {
        var st = self.lock.state.lock()
        st.readers = 0
        if !st.writersWaiting.isEmpty() {
            wakeOne(&mut st.writersWaiting)
        } else {
            wakeAll(&mut st.readersWaiting)
        }
    }
}

implement<T: Default> Default for RwLock<T> {
    func default() -> RwLock<T> { RwLock.new(T.default()) }
}

implement<T: Debug> Debug for RwLock<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match self.tryRead() {
            Option.Some(g) => {
                var ds = f.debugStruct("RwLock")
                ds.field("data", &*g).finish()?
            }
            Option.None => f.writeStr("RwLock { data: <locked> }")?
        }
    }
}
