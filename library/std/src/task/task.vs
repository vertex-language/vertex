/// The async runtime (`std/task`). Work runs in one of four places:
///
/// - the worker pool, one thread per core (`spawn`, `runtime.vs`);
/// - the blocking pool (`spawnBlocking`, `blocking.vs`);
/// - the main thread's executor (`spawnMain`, `onMain`, `main.vs`);
/// - the current thread's executor (`blockOn`, `runLocal`, `spawnLocal`,
///   `local.vs`).
///
/// A task runs where it was spawned and never moves. Plus `timeout`, `scope`
/// and the `core/future` combinators under `task` names.
///
/// `core/task` (`Poll`, `Context`, `Waker`, `RawWaker`, `RawWakerVTable`) merges
/// automatically into bare `"task"` imports.
package task

import { Option } from "core/option"
import { Send, Sync, Unpin } from "core/marker"
import { Clone } from "core/clone"
import { FnOnce } from "core/ops"
import { Pin } from "core/pin"
import { Poll, Context, Waker, RawWaker, RawWakerVTable } from "core/task"
import {
    Future, YieldNow, Join2, Join3, TryJoin2, Race2, Select2, Either,
    yieldNow as coreYieldNow, join2, join3 as coreJoin3, tryJoin2, race2, select2,
} from "core/future"
import { Result } from "core/result"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { Duration } from "core/time"
import { Sleep, sleep } from "std/time"
import { Arc } from "alloc/sync"
import { Deque } from "alloc/collections"
import { AtomicUint, Ordering } from "core/sync/atomic"
import { Mutex as SyncMutex, Condition } from "std/sync"

/// Runs a future on this thread, alongside the `blockOn`, `runLocal` (or
/// `async func main`) that's running here, and returns a handle that
/// `.await`s its output. Unlike `spawn`, the future needn't be `Send`.
///
/// On the main thread it goes on the main executor, the same queue as
/// `spawnMain`, even outside the runtime. Elsewhere it panics on a thread
/// that isn't inside `blockOn` or `runLocal`, such as a runtime worker, and
/// tasks still running when `blockOn` returns are dropped.
@trackCaller
public func spawnLocal<F: Future + static>(fut: F) -> TaskHandle<F.Output> {
    let slot = newSlot()
    let task = spawnLocalUnit(SpawnedTask { fut, slot: Clone.clone(&slot) })
    TaskHandle { slot, task: Option.Some(task) }
}

/// Cooperatively yields execution back to the task executor once.
public func yieldNow() -> YieldNow {
    coreYieldNow()
}

/// Runs two futures concurrently until both complete, returning `(A.Output, B.Output)`.
public func join<A: Future, B: Future>(a: A, b: B) -> Join2<A, B> {
    join2(a, b)
}

/// Runs three futures concurrently until all complete.
public func join3<A: Future, B: Future, C: Future>(a: A, b: B, c: C) -> Join3<A, B, C> {
    coreJoin3(a, b, c)
}

/// Deprecated: use `task.join3`.
public func joinAll3<A: Future, B: Future, C: Future>(a: A, b: B, c: C) -> Join3<A, B, C> {
    coreJoin3(a, b, c)
}

/// Races two futures returning the same type, returning the first to complete.
public func race<T, A: Future<Output = T>, B: Future<Output = T>>(a: A, b: B) -> Race2<T, A, B> {
    race2(a, b)
}

/// Races two futures of potentially different types, returning `Either.Left` or `Either.Right`.
public func select<A: Future, B: Future>(a: A, b: B) -> Select2<A, B> {
    select2(a, b)
}

struct TaskSlot<T> {
    value: Option<T>
    waker: Option<Waker>
    finished: bool
}

func newSlot<T>() -> Arc<SyncMutex<TaskSlot<T>>> {
    Arc.new(SyncMutex.new(TaskSlot {
        value: Option.None,
        waker: Option.None,
        finished: false,
    }))
}

/// A handle to a spawned task. Awaiting it gives the task's output.
/// Dropping it detaches the task, which keeps running.
public struct TaskHandle<T> {
    slot: Arc<SyncMutex<TaskSlot<T>>>
    /// The async task, for `cancel`; `None` for `spawnBlocking`.
    task: Option<Arc<TaskCell>>
}

implement<T> TaskHandle<T> {
    /// Stops the task: its future is dropped, on the thread it runs on,
    /// instead of being polled again. Takes the handle, so nothing can wait
    /// for a value that will never come. A `spawnBlocking` function can't be
    /// interrupted; its result is discarded.
    public func cancel(self) {
        match &self.task {
            Option.Some(t) => {
                t.cancelled.store(1, Ordering.Release)
                wakeTask(t.clone())
            }
            Option.None => {}
        }
    }

    /// Returns true once the task has produced its value.
    public func isFinished(&self) -> bool {
        self.slot.lock().finished
    }
}

implement<T> Unpin for TaskHandle<T> {}
unsafe implement<T: Send> Send for TaskHandle<T> {}

implement<T> Future for TaskHandle<T> {
    type Output = T

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<T> {
        let this = unsafe { self.getUncheckedMut() }
        var guard = this.slot.lock()
        match guard.value.take() {
            Option.Some(v) => Poll.Ready(v)
            Option.None => {
                guard.waker = Option.Some(Clone.clone(cx.waker()))
                Poll.Pending
            }
        }
    }
}

/// Runs a blocking function on the blocking-thread pool, off the async
/// workers, and returns a handle that `.await`s its result. The pool grows
/// up to 512 threads; past that, jobs wait for a free thread.
public func spawnBlocking<T: Send + static, F: FnOnce() -> T + Send + static>(f: F) -> TaskHandle<T> {
    let slot = newSlot()
    let workerSlot = Clone.clone(&slot)
    submitBlocking(func() { complete(&workerSlot, f()) })
    TaskHandle { slot, task: Option.None }
}

/// Stores a finished task's output and wakes whoever awaits its handle.
func complete<T>(slot: &Arc<SyncMutex<TaskSlot<T>>>, value: T) {
    let maybeWaker = {
        var guard = slot.lock()
        guard.value = Option.Some(value)
        guard.finished = true
        guard.waker.take()
    }
    match maybeWaker {
        Option.Some(w) => w.wake()
        Option.None => {}
    }
}

/// A spawned future plus the slot its output goes to.
struct SpawnedTask<F: Future> {
    fut: F
    slot: Arc<SyncMutex<TaskSlot<F.Output>>>
}

implement<F: Future> Future for SpawnedTask<F> {
    type Output = ()

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<()> {
        let this = unsafe { self.getUncheckedMut() }
        let fut = unsafe { Pin.newUnchecked(&mut this.fut) }
        match F.poll(fut, cx) {
            Poll.Ready(v) => {
                complete(&this.slot, v)
                Poll.Ready(())
            }
            Poll.Pending => Poll.Pending
        }
    }
}

/// Runs a `Send` future on the runtime's worker pool (one thread per CPU)
/// and returns a handle that `.await`s its output. The task keeps running if
/// the handle is dropped.
public func spawn<F: Future + Send + static>(fut: F) -> TaskHandle<F.Output>
where
    F.Output: Send
{
    let slot = newSlot()
    let task = spawnUnit(SpawnedTask { fut, slot: Clone.clone(&slot) })
    TaskHandle { slot, task: Option.Some(task) }
}

/// Error from `task.timeout` when the deadline passes first.
public struct TimedOut

implement Debug for TimedOut {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("TimedOut")?
    }
}

implement Display for TimedOut {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("deadline has elapsed")?
    }
}

/// The future returned by `task.timeout`.
public struct Timeout<F> {
    fut: F
    sleep: Sleep
}

implement<F: Future> Future for Timeout<F> {
    type Output = Result<F.Output, TimedOut>

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<Result<F.Output, TimedOut>> {
        let this = unsafe { self.getUncheckedMut() }
        let fut = unsafe { Pin.newUnchecked(&mut this.fut) }
        match F.poll(fut, cx) {
            Poll.Ready(v) => return Poll.Ready(Result.Ok(v))
            Poll.Pending => {}
        }
        let sleep = unsafe { Pin.newUnchecked(&mut this.sleep) }
        match Sleep.poll(sleep, cx) {
            Poll.Ready(_) => Poll.Ready(Result.Err(TimedOut))
            Poll.Pending => Poll.Pending
        }
    }
}

/// Runs `fut`, failing with `TimedOut` if it hasn't finished after `dur`.
/// The future is dropped (cancelled) when it times out.
public func timeout<F: Future>(dur: Duration, fut: F) -> Timeout<F> {
    Timeout { fut, sleep: sleep(dur) }
}

/// Runs two fallible futures together; stops at the first error.
public func tryJoin<T1, T2, E, A: Future<Output = Result<T1, E>>, B: Future<Output = Result<T2, E>>>(
    a: A,
    b: B,
) -> TryJoin2<A, B> {
    tryJoin2(a, b)
}
