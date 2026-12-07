//! `Barrier` (threads wait for each other) and `Lazy` (a value computed on
//! first use).

package sync

import { Option } from "core/option"
import { Result } from "core/result"
import { Send, Sync } from "core/marker"
import { Deref, FnOnce } from "core/ops"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { UnsafeCell } from "core/cell"
import { AtomicUint, Ordering } from "core/sync/atomic"
import { yieldNow } from "std/thread"

struct BarrierState {
    waiting: uint
    generation: uint
}

/// Makes `n` threads wait until all of them have reached the barrier, then
/// lets them all go. It can be reused for further rounds.
public struct Barrier {
    state: Mutex<BarrierState>
    cond: Condition
    n: uint
}

/// What `Barrier.wait` returns: exactly one thread per round is the leader.
public struct BarrierWaitResult {
    leader: bool
}

implement BarrierWaitResult {
    /// Whether this thread was the last to arrive (one per round).
    public func isLeader(&self) -> bool {
        self.leader
    }
}

implement Barrier {
    /// A barrier for `n` threads.
    public func new(n: uint) -> Barrier {
        Barrier {
            state: Mutex.new(BarrierState { waiting: 0, generation: 0 }),
            cond: Condition.new(),
            n,
        }
    }

    /// Blocks until `n` threads have called `wait` in this round.
    public func wait(&self) -> BarrierWaitResult {
        var guard = self.state.lock()
        let round = guard.generation
        guard.waiting += 1
        if guard.waiting < self.n {
            while round == guard.generation {
                guard = self.cond.wait(guard)
            }
            BarrierWaitResult { leader: false }
        } else {
            guard.waiting = 0
            guard.generation += 1
            self.cond.notifyAll()
            BarrierWaitResult { leader: true }
        }
    }
}

const LAZY_UNINIT: uint = 0
const LAZY_RUNNING: uint = 1
const LAZY_READY: uint = 2

/// A value computed by `f` the first time it's used, from any thread; every
/// later use sees the same value. Works in a `static`:
///
/// ```vertex
/// static TABLE: Lazy<Vec<uint32>, func() -> Vec<uint32>> = Lazy.new(buildTable)
/// ```
public struct Lazy<T, F> {
    state: AtomicUint
    value: UnsafeCell<Option<T>>
    init: UnsafeCell<Option<F>>
}

unsafe implement<T: Send + Sync, F: Send> Sync for Lazy<T, F> {}
unsafe implement<T: Send, F: Send> Send for Lazy<T, F> {}

implement<T, F: FnOnce() -> T> Lazy<T, F> {
    /// A `Lazy` that will run `f` on first use.
    public func new(f: F) -> Lazy<T, F> {
        Lazy {
            state: AtomicUint.new(LAZY_UNINIT),
            value: UnsafeCell.new(Option.None),
            init: UnsafeCell.new(Option.Some(f)),
        }
    }

    /// Computes the value if no one has yet, and returns it.
    public func force<a>(this: &a Lazy<T, F>) -> &a T {
        if this.state.load(Ordering.Acquire) != LAZY_READY {
            match this.state.compareExchange(LAZY_UNINIT, LAZY_RUNNING, Ordering.AcqRel, Ordering.Acquire) {
                Result.Ok(_) => {
                    let f = unsafe { (*this.init.get()).take() }
                    let v = match f {
                        Option.Some(f) => f()
                        Option.None => panic("`Lazy` initializer already taken")
                    }
                    unsafe { *this.value.get() = Option.Some(v) }
                    this.state.store(LAZY_READY, Ordering.Release)
                }
                Result.Err(_) => {
                    // Another thread is computing it.
                    while this.state.load(Ordering.Acquire) != LAZY_READY {
                        yieldNow()
                    }
                }
            }
        }
        match unsafe { &*this.value.get() } {
            Option.Some(v) => v
            Option.None => panic("`Lazy` read before it was set")
        }
    }

    /// The value, if it has been computed.
    public func get<a>(this: &a Lazy<T, F>) -> Option<&a T> {
        if this.state.load(Ordering.Acquire) != LAZY_READY {
            return Option.None
        }
        unsafe { (*this.value.get()).asRef() }
    }
}

implement<T, F: FnOnce() -> T> Deref for Lazy<T, F> {
    type Target = T

    func deref(&self) -> &T {
        Lazy.force(self)
    }
}

implement<T: Debug, F: FnOnce() -> T> Debug for Lazy<T, F> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match Lazy.get(self) {
            Option.Some(v) => {
                f.writeStr("Lazy(")?;
                Debug.fmt(v, f)?;
                f.writeStr(")")
            }
            Option.None => f.writeStr("Lazy(<uninit>)")
        }
    }
}
