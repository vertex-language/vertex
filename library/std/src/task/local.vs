// Executors that own one thread: `blockOn`, `runLocal`, and the main thread's
// executor (`main.vs`) are all a `LocalExecutor`. They differ only in how the
// thread waits for work (`Park`): on a `Parker`, in a private I/O reactor, or
// through the main thread's park (a `Parker`, a reactor, or the host's
// `MainLoop`).

package task

import { Option } from "core/option"
import { Send, Sync } from "core/marker"
import { Clone } from "core/clone"
import { Pin } from "core/pin"
import { Future } from "core/future"
import { Poll, Context, Waker, RawWaker, RawWakerVTable } from "core/task"
import { UnsafeCell } from "core/cell"
import { AtomicUint, Ordering } from "core/sync/atomic"
import { drop, take } from "core/mem"
import { Box } from "alloc/boxed"
import { Deque } from "alloc/collections"
import { Arc } from "alloc/sync"
import { Mutex as SyncMutex, Condition } from "std/sync"
import { isMain } from "std/thread"

// ---------------------------------------------------------------------------
// Parker: a thread that sleeps until woken
// ---------------------------------------------------------------------------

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

    /// Sleeps until `unpark`. An `unpark` that came first is not lost: the
    /// next `park` returns at once.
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

    /// Consumes a pending `unpark` without sleeping; true if there was one.
    func tryTake(&self) -> bool {
        var guard = self.notified.lock()
        let was = *guard
        *guard = false
        was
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

// ---------------------------------------------------------------------------
// LocalExecutor
// ---------------------------------------------------------------------------

/// How a `LocalExecutor`'s thread waits, and so how other threads wake it.
enum Park {
    /// `blockOn` on any thread but main.
    Thread(Arc<Parker>)
    /// `runLocal` on any thread but main: its private reactor.
    Reactor(Arc<Reactor>)
    /// The main thread, whatever it is waiting in (`main.vs`).
    Main
}

/// The tasks pinned to one thread: `spawnLocal` tasks, and on the main thread
/// also `spawnMain` tasks.
///
/// Same-thread wakes push/pop `fastTasks` with no locks or atomics;
/// cross-thread wakes push to `remoteTasks` and wake the thread through its
/// `Park`.
struct LocalExecutor {
    fastTasks: UnsafeCell<Deque<Arc<TaskCell>>>
    remoteTasks: SyncMutex<Deque<Arc<TaskCell>>>
    hasRemote: AtomicUint
    park: Park
    /// Set when `blockOn` / `runLocal` returns: later wake-ups drop the task.
    /// Never set on the main executor, whose tasks outlive any one `blockOn`.
    closed: AtomicUint
}

unsafe implement Send for LocalExecutor {}
unsafe implement Sync for LocalExecutor {}

/// How many tasks `runLocalTasks` runs before letting its caller check the
/// root future again, so a task that keeps yielding can't starve it.
const LOCAL_BUDGET: uint = 128

implement LocalExecutor {
    func new(park: Park) -> Arc<LocalExecutor> {
        Arc.new(LocalExecutor {
            fastTasks: UnsafeCell.new(Deque.new()),
            remoteTasks: SyncMutex.new(Deque.new()),
            hasRemote: AtomicUint.new(0),
            park,
            closed: AtomicUint.new(0),
        })
    }

    func isOnOwner(&self) -> bool {
        unsafe { LOCAL_EXECUTOR == (self as *const LocalExecutor as uint) }
    }

    func push(&self, task: Arc<TaskCell>) {
        if self.closed.load(Ordering.Acquire) != 0 {
            return
        }
        if self.isOnOwner() {
            unsafe { (*self.fastTasks.get()).pushBack(task) }
            return
        }
        {
            var q = self.remoteTasks.lock()
            q.pushBack(task)
            self.hasRemote.store(1, Ordering.SeqCst)
        }
        self.unpark()
    }

    /// Wakes the owning thread from wherever it waits.
    func unpark(&self) {
        match &self.park {
            Park.Thread(p) => p.unpark()
            Park.Reactor(r) => wakeSpecificReactor(&**r)
            Park.Main => unparkMain()
        }
    }

    func pop(&self) -> Option<Arc<TaskCell>> {
        let fast = unsafe { (*self.fastTasks.get()).popFront() }
        if fast.isSome() {
            return fast
        }
        if self.hasRemote.load(Ordering.Acquire) == 0 {
            return Option.None
        }
        let batch = {
            var q = self.remoteTasks.lock()
            self.hasRemote.store(0, Ordering.Release)
            take(&mut *q)
        }
        var fastRef = unsafe { &mut *self.fastTasks.get() }
        *fastRef = batch
        fastRef.popFront()
    }

    func hasWork(&self) -> bool {
        if unsafe { !(*self.fastTasks.get()).isEmpty() } {
            return true
        }
        self.hasRemote.load(Ordering.SeqCst) != 0
    }

    /// Stops accepting wake-ups and drops the tasks still queued.
    func close(&self) {
        self.closed.store(1, Ordering.Release)
        let fastRest = unsafe { take(&mut *self.fastTasks.get()) }
        drop(fastRest)
        let remoteRest = take(&mut *self.remoteTasks.lock())
        drop(remoteRest)
    }
}

/// This thread's executor, as an `Arc` raw pointer; 0 outside `blockOn` and
/// `runLocal`.
@threadLocal
static var LOCAL_EXECUTOR: uint = 0

/// Makes `ex` this thread's executor; returns the one it replaces.
func enterLocal(ex: &Arc<LocalExecutor>) -> uint {
    let prev = unsafe { LOCAL_EXECUTOR }
    unsafe { LOCAL_EXECUTOR = Arc.intoRawOpaque(Clone.clone(ex)) as uint }
    prev
}

/// Restores the previous executor. The caller decides whether to close the
/// one it leaves.
func leaveLocal(prev: uint) {
    let mine = unsafe { LOCAL_EXECUTOR }
    unsafe { LOCAL_EXECUTOR = prev }
    if mine != 0 {
        let _arc: Arc<LocalExecutor> = unsafe { Arc.fromRawOpaque(mine as *const ()) }
    }
}

/// This thread's executor, if it is inside `blockOn` or `runLocal`.
func currentLocal() -> Option<Arc<LocalExecutor>> {
    let raw = unsafe { LOCAL_EXECUTOR }
    if raw == 0 {
        return Option.None
    }
    let arc: Arc<LocalExecutor> = unsafe { Arc.fromRawOpaque(raw as *const ()) }
    let ex = arc.clone()
    let _ = Arc.intoRawOpaque(arc)
    Option.Some(ex)
}

/// Runs ready local tasks, up to `LOCAL_BUDGET` of them.
func runLocalTasks(ex: &LocalExecutor) {
    var n: uint = 0
    while n < LOCAL_BUDGET {
        match ex.pop() {
            Option.Some(task) => runTask(task)
            Option.None => return
        }
        n += 1
    }
}

/// Wraps `fut` in a task pinned to `ex`, queues it, and returns the task.
func spawnOnto<F: Future<Output = ()>>(ex: Arc<LocalExecutor>, fut: F) -> Arc<TaskCell> {
    let task = Arc.new(TaskCell {
        state: AtomicUint.new(SCHEDULED),
        cancelled: AtomicUint.new(0),
        fut: Box.intoRaw(Box.new(fut)) as *mut (),
        pollFn: pollErased<F>,
        dropFn: dropErased<F>,
        local: Option.Some(ex.clone()),
    })
    ex.push(task.clone())
    task
}

/// Puts a future on this thread's executor. On the main thread outside the
/// runtime it goes on the main executor and runs once main enters the
/// runtime. Panics on any other thread outside `blockOn` / `runLocal`.
@trackCaller
func spawnLocalUnit<F: Future<Output = ()>>(fut: F) -> Arc<TaskCell> {
    match currentLocal() {
        Option.Some(ex) => spawnOnto(ex, fut)
        Option.None => {
            if isMain() {
                return spawnOnto(mainExecutor(), fut)
            }
            panic("`task.spawnLocal` needs `task.blockOn` or `task.runLocal` running on this thread")
        }
    }
}

// ---------------------------------------------------------------------------
// Root wakers: a flag for the root future, plus a way to wake the thread
// ---------------------------------------------------------------------------

/// The root future's waker in `runLocal` and on the main thread: sets
/// `notified`, then wakes the executor's thread.
struct RootWake {
    notified: AtomicUint
    executor: Arc<LocalExecutor>
}

unsafe implement Send for RootWake {}
unsafe implement Sync for RootWake {}

unsafe func rootClone(data: *const ()) -> RawWaker {
    unsafe { Arc<RootWake>.incrementStrongOpaque(data) }
    RawWaker.new(data, &ROOT_VTABLE)
}

unsafe func rootWake(data: *const ()) {
    let rw = unsafe { Arc<RootWake>.fromRawOpaque(data) }
    rw.notified.store(1, Ordering.SeqCst)
    rw.executor.unpark()
}

unsafe func rootWakeByRef(data: *const ()) {
    unsafe { Arc<RootWake>.incrementStrongOpaque(data) }
    let rw = unsafe { Arc<RootWake>.fromRawOpaque(data) }
    rw.notified.store(1, Ordering.SeqCst)
    rw.executor.unpark()
}

unsafe func rootDrop(data: *const ()) {
    let _rw = unsafe { Arc<RootWake>.fromRawOpaque(data) }
}

static ROOT_VTABLE: RawWakerVTable = RawWakerVTable {
    clone: rootClone,
    wake: rootWake,
    wakeByRef: rootWakeByRef,
    drop: rootDrop,
}

func makeRootWaker(rw: &Arc<RootWake>) -> Waker {
    unsafe { Waker.fromRaw(RawWaker.new(Arc.intoRawOpaque(Clone.clone(rw)), &ROOT_VTABLE)) }
}

// ---------------------------------------------------------------------------
// blockOn and runLocal
// ---------------------------------------------------------------------------

/// Runs a future to completion on the current thread, running the
/// `spawnLocal` tasks it starts alongside it, and sleeping while there is
/// nothing to do.
///
/// On the main thread this is the main executor: `spawnMain` and `onMain`
/// tasks from other threads run here too, and tasks still queued when it
/// returns wait for main's next `blockOn`. On other threads, local tasks
/// still running when it returns are dropped.
///
/// This is also the `@lang("blockOn")` entry point backing `async func main`.
@lang("blockOn")
public func blockOn<F: Future>(var fut: F) -> F.Output {
    if onWorker() {
        panic("`task.blockOn` can't run inside the task runtime; use `.await` instead")
    }
    if isMain() {
        return blockOnMain(fut)
    }
    let parker = Parker.new()
    let waker = makeParkerWaker(Clone.clone(&parker))
    var cx = Context.fromWaker(&waker)
    let ex = LocalExecutor.new(Park.Thread(Clone.clone(&parker)))
    let prev = enterLocal(&ex)
    loop {
        let pinned = unsafe { Pin.newUnchecked(&mut fut) }
        match F.poll(pinned, &mut cx) {
            Poll.Ready(val) => {
                leaveLocal(prev)
                ex.close()
                return val
            }
            Poll.Pending => {}
        }
        // `spawnLocal` tasks share this thread; a wake-up of either kind
        // unparks it.
        runLocalTasks(&ex)
        if ex.hasWork() {
            continue
        }
        parker.park()
    }
}

/// `blockOn` on the main thread: the main executor runs the root future and
/// every main task, and parks through `parkMain`.
func blockOnMain<F: Future>(var fut: F) -> F.Output {
    let ex = mainExecutor()
    let root = Arc.new(RootWake { notified: AtomicUint.new(1), executor: ex.clone() })
    let waker = makeRootWaker(&root)
    var cx = Context.fromWaker(&waker)
    let prev = enterLocal(&ex)
    loop {
        if root.notified.swap(0, Ordering.AcqRel) != 0 {
            let pinned = unsafe { Pin.newUnchecked(&mut fut) }
            match F.poll(pinned, &mut cx) {
                Poll.Ready(val) => {
                    leaveLocal(prev)
                    return val
                }
                Poll.Pending => {}
            }
        }
        runLocalTasks(&ex)
        if root.notified.load(Ordering.Acquire) != 0 || ex.hasWork() {
            continue
        }
        // While parked, a host stuck in a nested OS loop can run a turn of
        // this `blockOn` through `drainMain`.
        var turn = RootTurn<F> {
            fut: &mut fut as *mut F,
            waker: &waker as *const Waker,
            root: &*root as *const RootWake,
            out: Option.None,
        }
        var parked = ParkedRoot {
            data: &mut turn as *mut RootTurn<F> as *mut (),
            turn: turnRoot<F>,
            done: rootDone<F>,
        }
        let prevParked = unsafe { PARKED_ROOT }
        unsafe { PARKED_ROOT = &mut parked as *mut ParkedRoot as uint }
        parkMain()
        unsafe { PARKED_ROOT = prevParked }
        match turn.out.take() {
            Option.Some(val) => {
                leaveLocal(prev)
                return val
            }
            Option.None => {}
        }
    }
}

/// The parked `blockOnMain` frame, type-erased, for `drainMain`.
struct ParkedRoot {
    data: *mut ()
    turn: unsafe func(*mut ())
    done: unsafe func(*mut ()) -> bool
}

/// `*mut ParkedRoot` of the `blockOnMain` sleeping in `parkMain`, or 0.
@threadLocal
static var PARKED_ROOT: uint = 0

struct RootTurn<F: Future> {
    fut: *mut F
    waker: *const Waker
    root: *const RootWake
    out: Option<F.Output>
}

/// Polls a parked root future if it was woken, keeping its output.
unsafe func turnRoot<F: Future>(data: *mut ()) {
    let t = unsafe { &mut *(data as *mut RootTurn<F>) }
    if t.out.isSome() {
        return
    }
    if unsafe { (*t.root).notified.swap(0, Ordering.AcqRel) } == 0 {
        return
    }
    var cx = Context.fromWaker(unsafe { &*t.waker })
    let pinned = unsafe { Pin.newUnchecked(&mut *t.fut) }
    match F.poll(pinned, &mut cx) {
        Poll.Ready(val) => t.out = Option.Some(val)
        Poll.Pending => {}
    }
}

/// Runs the main-thread work that is ready now: the `blockOn` future if it
/// was woken, then ready main tasks.
///
/// For a `MainLoop` host whose OS takes over the thread inside `park` with a
/// loop of its own (AppKit's live resize, menu tracking and modal panels,
/// Win32's `WM_SIZING`), so tasks keep running until it returns. Does
/// nothing off the main thread, outside `park`, or when called from inside
/// itself.
public func drainMain() {
    if !isMain() {
        return
    }
    let p = unsafe { PARKED_ROOT }
    if p == 0 {
        return
    }
    unsafe { PARKED_ROOT = 0 }
    let parked = unsafe { &*(p as *const ParkedRoot) }
    unsafe { (parked.turn)(parked.data) }
    let ex = mainExecutor()
    runLocalTasks(&ex)
    unsafe { PARKED_ROOT = p }
    // Leftover tasks, or a finished root, need `park` to return.
    if ex.hasWork() || unsafe { (parked.done)(parked.data) } {
        unparkMain()
    }
}

unsafe func rootDone<F: Future>(data: *mut ()) -> bool {
    unsafe { (*(data as *mut RootTurn<F>)).out.isSome() }
}

/// Runs `fut` and any `task.spawnLocal` tasks it spawns on the current thread
/// with an isolated thread-local I/O reactor (`kqueue` / `epoll`).
///
/// Async sockets created or first polled inside `runLocal` register on this
/// thread's private reactor, keeping connections pinned to one core with zero
/// cross-thread hops, zero work-stealing, and zero shared reactor contention.
///
/// On the main thread it also runs main tasks (`spawnMain`, `onMain`), as
/// `blockOn` does there. It can't run on main while a host loop (`window`)
/// owns the thread.
public func runLocal<F: Future>(var fut: F) -> F.Output {
    if onWorker() {
        panic("`task.runLocal` can't run inside a shared runtime worker; spawn an OS thread")
    }
    let localReactor = Reactor.newLocal()
    let onMain = isMain()
    let ex = if onMain {
        enterMainReactor(&localReactor)
        mainExecutor()
    } else {
        LocalExecutor.new(Park.Reactor(Clone.clone(&localReactor)))
    }
    let root = Arc.new(RootWake { notified: AtomicUint.new(1), executor: ex.clone() })
    let waker = makeRootWaker(&root)
    var cx = Context.fromWaker(&waker)
    let prevReactor = enterLocalReactor(&localReactor)
    let prevLocal = enterLocal(&ex)
    loop {
        if root.notified.swap(0, Ordering.AcqRel) != 0 {
            let pinned = unsafe { Pin.newUnchecked(&mut fut) }
            match F.poll(pinned, &mut cx) {
                Poll.Ready(val) => {
                    leaveLocal(prevLocal)
                    leaveLocalReactor(prevReactor)
                    if onMain {
                        leaveMainReactor()
                    } else {
                        ex.close()
                    }
                    return val
                }
                Poll.Pending => {}
            }
        }
        runLocalTasks(&ex)
        if root.notified.load(Ordering.Acquire) != 0 || ex.hasWork() {
            continue
        }
        pollLocalReactor(&localReactor, &ex, &root.notified)
    }
}
