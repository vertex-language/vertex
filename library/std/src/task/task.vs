/// The async runtime (`std/task`): `blockOn`, `spawn` onto a worker pool
/// (`runtime.vs`), `spawnBlocking`, `timeout`, and the `core/future`
/// combinators under `task` names.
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
    yieldNow as coreYieldNow, join2, join3, tryJoin2, race2, select2,
} from "core/future"
import { Result } from "core/result"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { Duration } from "core/time"
import { Sleep, sleep } from "std/time"
import { Arc } from "alloc/sync"
import { Deque } from "alloc/collections"
import { AtomicUint, Ordering } from "core/sync/atomic"
import { Mutex as SyncMutex, Condition } from "std/sync"

struct Parker {
    notified: SyncMutex<bool>
    cond: Condition
}

implement Parker {
    func new() -> Arc<Parker> {
        Arc.new(Parker {
            notified: SyncMutex.new(false),
            cond: Condition.new(),
        })
    }

    func park(&self) {
        var guard = self.notified.lock()
        while !*guard {
            guard = self.cond.wait(guard)
        }
        *guard = false
    }

    func unpark(&self) {
        var guard = self.notified.lock()
        *guard = true
        self.cond.notifyOne()
    }
}

unsafe func parkerClone(data: *const ()) -> RawWaker {
    unsafe { Arc<Parker>.incrementStrongOpaque(data) }
    RawWaker.new(data, &PARKER_VTABLE)
}

unsafe func parkerWake(data: *const ()) {
    let p = unsafe { Arc<Parker>.fromRawOpaque(data) }
    p.unpark()
}

unsafe func parkerWakeByRef(data: *const ()) {
    unsafe { Arc<Parker>.incrementStrongOpaque(data) }
    let p = unsafe { Arc<Parker>.fromRawOpaque(data) }
    p.unpark()
}

unsafe func parkerDrop(data: *const ()) {
    let _p = unsafe { Arc<Parker>.fromRawOpaque(data) }
}

static PARKER_VTABLE: RawWakerVTable = RawWakerVTable {
    clone: parkerClone,
    wake: parkerWake,
    wakeByRef: parkerWakeByRef,
    drop: parkerDrop,
}

func makeParkerWaker(parker: Arc<Parker>) -> Waker {
    let raw = Arc.intoRawOpaque(parker)
    unsafe { Waker.fromRaw(RawWaker.new(raw, &PARKER_VTABLE)) }
}

/// Runs a future to completion on the current thread, parking on a real OS
/// condition variable whenever the future returns `Poll.Pending`.
///
/// This is also the `@lang("blockOn")` entry point backing `async func main`.
@lang("blockOn")
public func blockOn<F: Future>(var fut: F) -> F.Output {
    if onWorker() {
        panic("`task.blockOn` can't run inside the task runtime; use `.await` instead")
    }
    let parker = Parker.new()
    let waker = makeParkerWaker(Clone.clone(&parker))
    var cx = Context.fromWaker(&waker)
    let local = LocalQueue.forBlockOn(Clone.clone(&parker))
    let prev = enterLocal(&local)
    loop {
        let pinned = unsafe { Pin.newUnchecked(&mut fut) }
        match F.poll(pinned, &mut cx) {
            Poll.Ready(val) => {
                leaveLocal(&local, prev)
                return val
            }
            Poll.Pending => {}
        }
        // `spawnLocal` tasks share this thread; a wake-up of either kind
        // unparks it.
        runLocalTasks(&local)
        parker.park()
    }
}

struct LocalRootWake {
    notified: AtomicUint
    reactor: Arc<Reactor>
}

unsafe implement Send for LocalRootWake {}
unsafe implement Sync for LocalRootWake {}

unsafe func localRootClone(data: *const ()) -> RawWaker {
    unsafe { Arc<LocalRootWake>.incrementStrongOpaque(data) }
    RawWaker.new(data, &LOCAL_ROOT_VTABLE)
}

unsafe func localRootWake(data: *const ()) {
    let rw = unsafe { Arc<LocalRootWake>.fromRawOpaque(data) }
    rw.notified.store(1, Ordering.SeqCst)
    wakeSpecificReactor(&*rw.reactor)
}

unsafe func localRootWakeByRef(data: *const ()) {
    unsafe { Arc<LocalRootWake>.incrementStrongOpaque(data) }
    let rw = unsafe { Arc<LocalRootWake>.fromRawOpaque(data) }
    rw.notified.store(1, Ordering.SeqCst)
    wakeSpecificReactor(&*rw.reactor)
}

unsafe func localRootDrop(data: *const ()) {
    let _rw = unsafe { Arc<LocalRootWake>.fromRawOpaque(data) }
}

static LOCAL_ROOT_VTABLE: RawWakerVTable = RawWakerVTable {
    clone: localRootClone,
    wake: localRootWake,
    wakeByRef: localRootWakeByRef,
    drop: localRootDrop,
}

/// Runs `fut` and any `task.spawnLocal` tasks it spawns on the current thread
/// with an isolated thread-local I/O reactor (`kqueue` / `epoll`).
///
/// Async sockets created or first polled inside `runLocal` register on this
/// thread's private reactor, keeping connections pinned to one core with zero
/// cross-thread hops, zero work-stealing, and zero shared reactor contention.
public func runLocal<F: Future>(var fut: F) -> F.Output {
    if onWorker() {
        panic("`task.runLocal` can't run inside a shared runtime worker; spawn an OS thread")
    }
    let localReactor = Reactor.newLocal()
    let rootWake = Arc.new(LocalRootWake {
        notified: AtomicUint.new(1),
        reactor: Clone.clone(&localReactor),
    })
    let waker = unsafe {
        Waker.fromRaw(RawWaker.new(Arc.intoRawOpaque(Clone.clone(&rootWake)), &LOCAL_ROOT_VTABLE))
    }
    var cx = Context.fromWaker(&waker)
    let local = LocalQueue.forRunLocal(Clone.clone(&localReactor))
    let prevReactor = enterLocalReactor(&localReactor)
    let prevLocal = enterLocal(&local)
    loop {
        if rootWake.notified.swap(0, Ordering.AcqRel) != 0 {
            let pinned = unsafe { Pin.newUnchecked(&mut fut) }
            match F.poll(pinned, &mut cx) {
                Poll.Ready(val) => {
                    leaveLocal(&local, prevLocal)
                    leaveLocalReactor(prevReactor)
                    return val
                }
                Poll.Pending => {}
            }
        }
        runLocalTasks(&local)
        if rootWake.notified.load(Ordering.Acquire) != 0 {
            continue
        }
        pollLocalReactor(&localReactor, &local, &rootWake.notified)
    }
}

/// Runs a future on this thread, alongside the `blockOn` (or `async func
/// main`) that's running here, and returns a handle that `.await`s its
/// output. Unlike `spawn`, the future needn't be `Send`. Panics on a thread
/// that isn't inside `blockOn`, such as a runtime worker. Tasks still
/// running when `blockOn` returns are dropped.
@trackCaller
public func spawnLocal<F: Future + static>(fut: F) -> TaskHandle<F.Output> {
    let slot = Arc.new(SyncMutex.new(TaskSlot {
        value: Option.None,
        waker: Option.None,
    }))
    spawnLocalUnit(SpawnedTask { fut, slot: Clone.clone(&slot) })
    TaskHandle { slot }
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
public func joinAll3<A: Future, B: Future, C: Future>(a: A, b: B, c: C) -> Join3<A, B, C> {
    join3(a, b, c)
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
}

/// A handle to a spawned asynchronous or blocking background task.
/// Awaiting the handle resolves to the task's output.
public struct TaskHandle<T> {
    slot: Arc<SyncMutex<TaskSlot<T>>>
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
    let slot = Arc.new(SyncMutex.new(TaskSlot {
        value: Option.None,
        waker: Option.None,
    }))
    let workerSlot = Clone.clone(&slot)
    submitBlocking(func() { complete(&workerSlot, f()) })
    TaskHandle { slot }
}

/// Stores a finished task's output and wakes whoever awaits its handle.
func complete<T>(slot: &Arc<SyncMutex<TaskSlot<T>>>, value: T) {
    let maybeWaker = {
        var guard = slot.lock()
        guard.value = Option.Some(value)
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
    let slot = Arc.new(SyncMutex.new(TaskSlot {
        value: Option.None,
        waker: Option.None,
    }))
    spawnUnit(SpawnedTask { fut, slot: Clone.clone(&slot) })
    TaskHandle { slot }
}

/// Error from `task.timeout` when the deadline passes first.
public struct TimedOut

implement Debug for TimedOut {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("TimedOut")
    }
}

implement Display for TimedOut {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("deadline has elapsed")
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
