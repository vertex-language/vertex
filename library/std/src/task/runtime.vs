// The multi-threaded work-stealing executor behind `task.spawn`: per-worker
// lock-free ring queues + 1-task LIFO slot + global injection queue, with idle
// workers driving the I/O reactor directly under `driverLock` (eliminating
// the `io-driver` thread hop and global queue mutex contention).

package task

import { Option } from "core/option"
import { Result } from "core/result"
import { Send, Sync } from "core/marker"
import { Clone } from "core/clone"
import { Drop } from "core/ops"
import { Pin } from "core/pin"
import { Future } from "core/future"
import { Poll, Context, Waker, RawWaker, RawWakerVTable } from "core/task"
import { UnsafeCell } from "core/cell"
import { AtomicUint, Ordering } from "core/sync/atomic"
import { atomicLoadRelaxed, atomicStoreRelaxed } from "core/intrinsics"
import { drop, take, ManuallyDrop } from "core/mem"
import { Box } from "alloc/boxed"
import { Vec } from "alloc/vec"
import { Deque } from "alloc/collections"
import { Arc } from "alloc/sync"
import { Mutex as SyncMutex, Condition } from "std/sync"
import { spawnNamed, yieldNow as threadYield, availableParallelism } from "std/thread"

// A task's state. Only the worker that moved it to RUNNING polls it.
const IDLE: uint = 0        // waiting for a wake-up
const SCHEDULED: uint = 1   // in a run queue
const RUNNING: uint = 2     // being polled
const NOTIFIED: uint = 3    // woken while being polled: poll again
const DONE: uint = 4        // finished; the future has been dropped

/// A spawned future, with its type erased so queues can hold any task.
struct TaskCell {
    state: AtomicUint
    fut: *mut ()
    pollFn: unsafe func(*mut (), &mut Context) -> bool
    dropFn: unsafe func(*mut ())
    /// For a `spawnLocal` task, the thread-local queue it runs on.
    local: Option<Arc<LocalQueue>>
}

unsafe implement Send for TaskCell {}
unsafe implement Sync for TaskCell {}

implement Drop for TaskCell {
    func drop(&mut self) {
        if self.state.load(Ordering.Acquire) != DONE {
            unsafe { (self.dropFn)(self.fut) }
        }
    }
}

unsafe func pollErased<F: Future<Output = ()>>(raw: *mut (), cx: &mut Context) -> bool {
    let f = raw as *mut F
    let pinned = unsafe { Pin.newUnchecked(&mut *f) }
    match F.poll(pinned, cx) {
        Poll.Ready(_) => true
        Poll.Pending => false
    }
}

unsafe func dropErased<F>(raw: *mut ()) {
    let _boxed = unsafe { Box.fromRaw(raw as *mut F) }
}

// ---------------------------------------------------------------------------
// Per-worker lock-free work-stealing ring queue (Tokio-style, 256 slots)
// ---------------------------------------------------------------------------

const LOCAL_CAP: uint = 256
const LOCAL_MASK: uint = 255

struct WorkQueue {
    /// Steal/pop cursor (updated by owner on pop and thieves on steal via CAS).
    head: AtomicUint
    /// Push cursor (updated ONLY by the owning worker).
    tail: AtomicUint
    /// Raw `Arc<TaskCell>.intoRawOpaque` pointers, accessed via relaxed atomics
    /// so concurrent thief reads before CAS validation are data-race-free.
    buf: UnsafeCell<[uint; 256]>
}

unsafe implement Send for WorkQueue {}
unsafe implement Sync for WorkQueue {}

implement WorkQueue {
    func new() -> WorkQueue {
        WorkQueue {
            head: AtomicUint.new(0),
            tail: AtomicUint.new(0),
            buf: UnsafeCell.new([0; 256]),
        }
    }

    func loadSlot(&self, idx: uint) -> uint {
        unsafe { atomicLoadRelaxed((self.buf.get() as *const uint).add(idx)) }
    }

    func storeSlot(&self, idx: uint, val: uint) {
        unsafe { atomicStoreRelaxed((self.buf.get() as *mut uint).add(idx), val) }
    }

    func isEmpty(&self) -> bool {
        self.head.load(Ordering.Acquire) == self.tail.load(Ordering.Acquire)
    }

    /// Owner-only push. Returns `Err(task)` if full.
    func push(&self, task: Arc<TaskCell>) -> Result<(), Arc<TaskCell>> {
        let t = self.tail.load(Ordering.Relaxed)
        let h = self.head.load(Ordering.Acquire)
        if t.wrappingSub(h) >= LOCAL_CAP {
            return Result.Err(task)
        }
        let raw = Arc.intoRawOpaque(task) as uint
        self.storeSlot(t & LOCAL_MASK, raw)
        self.tail.store(t.wrappingAdd(1), Ordering.Release)
        Result.Ok(())
    }

    /// Owner-only pop (FIFO from `head`, competing only with thieves).
    func pop(&self) -> Option<Arc<TaskCell>> {
        loop {
            let h = self.head.load(Ordering.Acquire)
            let t = self.tail.load(Ordering.Relaxed)
            if h == t {
                return Option.None
            }
            let raw = self.loadSlot(h & LOCAL_MASK)
            if self.head.compareExchange(h, h.wrappingAdd(1), Ordering.AcqRel, Ordering.Relaxed).isOk() {
                return Option.Some(unsafe { Arc.fromRawOpaque(raw as *const ()) })
            }
        }
    }

    /// Steals up to half of `self` into `dst`, returning the first stolen task
    /// directly for immediate execution.
    func stealInto(&self, dst: &WorkQueue) -> Option<Arc<TaskCell>> {
        var tmp: [uint; 128] = [0; 128]
        loop {
            let h = self.head.load(Ordering.Acquire)
            let t = self.tail.load(Ordering.Acquire)
            let avail = t.wrappingSub(h)
            if avail == 0 {
                return Option.None
            }
            var takeCount = (avail + 1) / 2
            if takeCount > 128 {
                takeCount = 128
            }
            let dstT = dst.tail.load(Ordering.Relaxed)
            let dstH = dst.head.load(Ordering.Acquire)
            let dstFree = LOCAL_CAP - dstT.wrappingSub(dstH)
            // We return 1 task directly and push (takeCount - 1) into dst.
            if takeCount > dstFree + 1 {
                takeCount = dstFree + 1
            }
            if takeCount == 0 {
                return Option.None
            }
            var k: uint = 0
            while k < takeCount {
                tmp[k] = self.loadSlot(h.wrappingAdd(k) & LOCAL_MASK)
                k += 1
            }
            if self.head.compareExchange(h, h.wrappingAdd(takeCount), Ordering.AcqRel, Ordering.Relaxed).isOk() {
                var j: uint = 1
                var curT = dstT
                while j < takeCount {
                    dst.storeSlot(curT & LOCAL_MASK, tmp[j])
                    curT = curT.wrappingAdd(1)
                    j += 1
                }
                if takeCount > 1 {
                    dst.tail.store(curT, Ordering.Release)
                }
                return Option.Some(unsafe { Arc.fromRawOpaque(tmp[0] as *const ()) })
            }
        }
    }
}

struct WorkerState {
    queue: WorkQueue
    /// 1-task LIFO cache touched ONLY by this worker thread (zero locks/atomics).
    lifo: UnsafeCell<Option<Arc<TaskCell>>>
}

unsafe implement Send for WorkerState {}
unsafe implement Sync for WorkerState {}

struct ParkState {
    parked: uint
    tickets: uint
}

struct Runtime {
    workers: Vec<WorkerState>
    inject: SyncMutex<Deque<Arc<TaskCell>>>
    /// Number of tasks in `inject`, for lock-free empty checks.
    injectLen: AtomicUint
    /// 1 when a worker currently owns the I/O reactor driver token.
    driverLock: AtomicUint
    /// Number of workers parked on `parkCond` (SeqCst mirror for fast checks).
    parkedCount: AtomicUint
    parkMutex: SyncMutex<ParkState>
    parkCond: Condition
}

const RT_UNINIT: uint = 0
const RT_STARTING: uint = 1
const RT_READY: uint = 2

static RUNTIME_STATE: AtomicUint = AtomicUint.new(0)
static RUNTIME_PTR: AtomicUint = AtomicUint.new(0)
static CONFIGURED_THREADS: AtomicUint = AtomicUint.new(0)

/// Sets the worker thread count before the runtime starts (used by `@runtime(threads = N)`).
internal func setWorkerThreads(n: uint) {
    if n > 0 {
        CONFIGURED_THREADS.store(n, Ordering.Release)
    }
}

/// Returns the number of worker threads in the active async runtime.
public func workerCount() -> uint {
    runtime().workers.len()
}

/// Worker index on runtime threads (`>= 0`), or `-1` on non-worker threads.
@threadLocal
static var WORKER_ID: int = -1

func onWorker() -> bool {
    unsafe { WORKER_ID >= 0 }
}

/// The process-wide runtime, started on first use.
func runtime() -> &static Runtime {
    if RUNTIME_STATE.load(Ordering.Acquire) != RT_READY {
        startRuntime()
    }
    unsafe { &*(RUNTIME_PTR.load(Ordering.Acquire) as *const Runtime) }
}

func startRuntime() {
    match RUNTIME_STATE.compareExchange(RT_UNINIT, RT_STARTING, Ordering.AcqRel, Ordering.Acquire) {
        Result.Ok(_) => {
            let configured = CONFIGURED_THREADS.load(Ordering.Acquire)
            var n = if configured > 0 { configured } else { availableParallelism() }
            if n == 0 {
                n = 1
            }
            var workers: Vec<WorkerState> = Vec.withCapacity(n)
            var i: uint = 0
            while i < n {
                workers.push(WorkerState {
                    queue: WorkQueue.new(),
                    lifo: UnsafeCell.new(Option.None),
                })
                i += 1
            }
            let rt = Box.new(Runtime {
                workers,
                inject: SyncMutex.new(Deque.new()),
                injectLen: AtomicUint.new(0),
                driverLock: AtomicUint.new(0),
                parkedCount: AtomicUint.new(0),
                parkMutex: SyncMutex.new(ParkState { parked: 0, tickets: 0 }),
                parkCond: Condition.new(),
            })
            RUNTIME_PTR.store(Box.intoRaw(rt) as uint, Ordering.Release)
            RUNTIME_STATE.store(RT_READY, Ordering.Release)
            var id: uint = 0
            while id < n {
                let wid = id
                spawnNamed("task-worker", func() { workerLoop(wid) })
                id += 1
            }
        }
        Result.Err(_) => {
            while RUNTIME_STATE.load(Ordering.Acquire) != RT_READY {
                threadYield()
            }
        }
    }
}

/// Called by `pollReactor` after arming `sleeping = 1` to avoid losing a wakeup.
func hasPendingRuntimeWork() -> bool {
    if RUNTIME_STATE.load(Ordering.Acquire) != RT_READY {
        return false
    }
    let rt = unsafe { &*(RUNTIME_PTR.load(Ordering.Acquire) as *const Runtime) }
    if rt.injectLen.load(Ordering.SeqCst) > 0 {
        return true
    }
    let wid = unsafe { WORKER_ID }
    if wid >= 0 {
        let w = &rt.workers[wid as uint]
        if unsafe { (*w.lifo.get()).isSome() } || !w.queue.isEmpty() {
            return true
        }
    }
    false
}

/// Wakes one worker sleeping on `parkCond`, if any.
func unparkOne(rt: &Runtime) -> bool {
    if rt.parkedCount.load(Ordering.SeqCst) == 0 {
        return false
    }
    var g = rt.parkMutex.lock()
    if g.parked > 0 {
        g.tickets += 1
        rt.parkCond.notifyOne()
        return true
    }
    false
}

/// Called once when the reactor finishes initializing so an idle worker picks
/// up `driverLock` immediately.
func notifyDriverReady() {
    if RUNTIME_STATE.load(Ordering.Acquire) != RT_READY {
        return
    }
    let rt = unsafe { &*(RUNTIME_PTR.load(Ordering.Acquire) as *const Runtime) }
    let _ = unparkOne(rt)
}

/// Notifies either a parked worker or the worker sleeping in the I/O reactor.
func notifyWork(rt: &Runtime) {
    if !unparkOne(rt) {
        wakeReactor()
    }
}

func pushGlobal(rt: &Runtime, task: Arc<TaskCell>) {
    {
        var q = rt.inject.lock()
        q.pushBack(task)
        let _ = rt.injectLen.fetchAdd(1, Ordering.SeqCst)
    }
    notifyWork(rt)
}

func popGlobal(rt: &Runtime, dst: &WorkQueue, numWorkers: uint) -> Option<Arc<TaskCell>> {
    if rt.injectLen.load(Ordering.Acquire) == 0 {
        return Option.None
    }
    var q = rt.inject.lock()
    let first = q.popFront()
    match first {
        Option.None => Option.None
        Option.Some(task) => {
            let rem = q.len()
            var takeMore = rem / numWorkers
            if takeMore > 31 {
                takeMore = 31
            }
            var taken: uint = 1
            while takeMore > 0 {
                match q.popFront() {
                    Option.Some(extra) => {
                        match dst.push(extra) {
                            Result.Ok(_) => {
                                taken += 1
                                takeMore -= 1
                            }
                            Result.Err(back) => {
                                q.pushFront(back)
                                break
                            }
                        }
                    }
                    Option.None => break
                }
            }
            let _ = rt.injectLen.fetchSub(taken, Ordering.Release)
            Option.Some(task)
        }
    }
}

func workerLoop(id: uint) {
    unsafe { WORKER_ID = id as int }
    let rt = runtime()
    let numWorkers = rt.workers.len()
    let me = &rt.workers[id]
    var tick: uint32 = 0
    var lifoPolls: uint32 = 0
    var rng: uint32 = ((id as uint32) + 1).wrappingMul(0x9e3779b1)
    if rng == 0 {
        rng = 0x12345678
    }

    loop {
        tick = tick.wrappingAdd(1)

        // 1. Periodic fairness check: poll global queue & reactor every 61 ticks.
        if (tick % 61) == 0 {
            if let Option.Some(t) = popGlobal(rt, &me.queue, numWorkers) {
                lifoPolls = 0
                runTask(t)
                continue
            }
            if reactorStarted() && rt.driverLock.compareExchange(0, 1, Ordering.AcqRel, Ordering.Relaxed).isOk() {
                let _ = pollReactor(false)
                rt.driverLock.store(0, Ordering.Release)
            }
        }

        // 2. Hot 1-task LIFO slot (capped at 3 consecutive polls like Tokio so
        //    queued tasks never suffer LIFO tail-latency starvation).
        if lifoPolls < 3 {
            let lifoTask = unsafe { (*me.lifo.get()).take() }
            if let Option.Some(t) = lifoTask {
                lifoPolls += 1
                runTask(t)
                continue
            }
        }

        // 3. Own lock-free local queue (FIFO).
        if let Option.Some(t) = me.queue.pop() {
            lifoPolls = 0
            runTask(t)
            continue
        }

        // 3b. If local FIFO was empty after hitting the LIFO cap, run LIFO now.
        if lifoPolls >= 3 {
            let lifoTask = unsafe { (*me.lifo.get()).take() }
            if let Option.Some(t) = lifoTask {
                lifoPolls = 1
                runTask(t)
                continue
            }
        }

        // 4. Global injection queue (lock-free fast skip when empty).
        if let Option.Some(t) = popGlobal(rt, &me.queue, numWorkers) {
            lifoPolls = 0
            runTask(t)
            continue
        }

        // 5. Work-stealing from a random peer worker.
        if numWorkers > 1 {
            rng = rng ^ (rng << 13)
            rng = rng ^ (rng >> 17)
            rng = rng ^ (rng << 5)
            let start = (rng as uint) % numWorkers
            var stolen: Option<Arc<TaskCell>> = Option.None
            var k: uint = 0
            while k < numWorkers {
                let victim = (start + k) % numWorkers
                if victim != id {
                    if let Option.Some(t) = rt.workers[victim].queue.stealInto(&me.queue) {
                        stolen = Option.Some(t)
                        break
                    }
                }
                k += 1
            }
            if let Option.Some(t) = stolen {
                lifoPolls = 0
                runTask(t)
                continue
            }
        }

        // 6. Idle: if reactor is active and `driverLock` is free, become the
        //    I/O driver right on this worker thread (zero thread hop!).
        if reactorStarted() && rt.driverLock.compareExchange(0, 1, Ordering.AcqRel, Ordering.Relaxed).isOk() {
            let _ = pollReactor(true)
            rt.driverLock.store(0, Ordering.Release)
            // If this worker now has work to run, wake an idle peer (if any)
            // so the reactor stays monitored while we run our task.
            let hasWork = unsafe { (*me.lifo.get()).isSome() } || !me.queue.isEmpty() || rt.injectLen.load(Ordering.Acquire) > 0
            if hasWork {
                let _ = unparkOne(rt)
            }
            continue
        }

        // 7. Otherwise park on the condition variable until notified.
        var g = rt.parkMutex.lock()
        // Re-check before sleeping so we never miss a task or a free driverLock.
        let gotWork = rt.injectLen.load(Ordering.SeqCst) > 0
            || unsafe { (*me.lifo.get()).isSome() }
            || !me.queue.isEmpty()
            || (reactorStarted() && rt.driverLock.load(Ordering.Acquire) == 0)
        if !gotWork {
            g.parked += 1
            let _ = rt.parkedCount.fetchAdd(1, Ordering.SeqCst)
            while g.tickets == 0 {
                // Re-check after incrementing parkedCount (SeqCst barrier).
                if rt.injectLen.load(Ordering.SeqCst) > 0
                    || (reactorStarted() && rt.driverLock.load(Ordering.Acquire) == 0)
                {
                    break
                }
                g = rt.parkCond.wait(g)
            }
            if g.tickets > 0 {
                g.tickets -= 1
            }
            g.parked -= 1
            let _ = rt.parkedCount.fetchSub(1, Ordering.Release)
        }
    }
}

func schedule(task: Arc<TaskCell>) {
    match &task.local {
        Option.Some(q) => {
            let q: Arc<LocalQueue> = Clone.clone(q)
            q.push(task)
            return
        }
        Option.None => {}
    }
    let rt = runtime()
    let wid = unsafe { WORKER_ID }
    if wid >= 0 {
        let me = &rt.workers[wid as uint]
        let lifoRef = unsafe { &mut *me.lifo.get() }
        match lifoRef.take() {
            Option.None => {
                // Fast path: park directly in this worker's LIFO slot (0 atomics, 0 locks!).
                *lifoRef = Option.Some(task)
            }
            Option.Some(prev) => {
                // Move previous LIFO task into the stealable local queue so
                // idle peer workers can run it in parallel.
                *lifoRef = Option.Some(task)
                match me.queue.push(prev) {
                    Result.Ok(_) => {
                        let _ = unparkOne(rt)
                    }
                    Result.Err(overflow) => {
                        pushGlobal(rt, overflow)
                    }
                }
            }
        }
        return
    }
    pushGlobal(rt, task)
}

func runTask(task: Arc<TaskCell>) {
    task.state.store(RUNNING, Ordering.Release)
    // Non-owning `ManuallyDrop<Waker>` with the same `TASK_VTABLE` avoids
    // 2 atomic RMWs per poll while preserving `Waker.willWake`.
    let waker = ManuallyDrop.new(unsafe {
        Waker.fromRaw(RawWaker.new(Arc.asPtr(&task) as *const (), &TASK_VTABLE))
    })
    var cx = Context.fromWaker(&*waker)
    let done = unsafe { (task.pollFn)(task.fut, &mut cx) }
    if done {
        task.state.store(DONE, Ordering.Release)
        unsafe { (task.dropFn)(task.fut) }
        return
    }
    let idle = task.state.compareExchange(RUNNING, IDLE, Ordering.AcqRel, Ordering.Acquire).isOk()
    if !idle {
        // Woken while it ran: run it again.
        task.state.store(SCHEDULED, Ordering.Release)
        schedule(task)
    }
}

func wakeTask(task: Arc<TaskCell>) {
    var toSchedule = false
    loop {
        let s = task.state.load(Ordering.Acquire)
        if s == IDLE {
            if task.state.compareExchange(IDLE, SCHEDULED, Ordering.AcqRel, Ordering.Acquire).isOk() {
                toSchedule = true
                break
            }
        } else if s == RUNNING {
            if task.state.compareExchange(RUNNING, NOTIFIED, Ordering.AcqRel, Ordering.Acquire).isOk() {
                break
            }
        } else {
            break
        }
    }
    if toSchedule {
        schedule(task)
    }
}

unsafe func taskClone(data: *const ()) -> RawWaker {
    unsafe { Arc<TaskCell>.incrementStrongOpaque(data) }
    RawWaker.new(data, &TASK_VTABLE)
}

unsafe func taskWake(data: *const ()) {
    wakeTask(unsafe { Arc<TaskCell>.fromRawOpaque(data) })
}

unsafe func taskWakeByRef(data: *const ()) {
    unsafe { Arc<TaskCell>.incrementStrongOpaque(data) }
    wakeTask(unsafe { Arc<TaskCell>.fromRawOpaque(data) })
}

unsafe func taskDrop(data: *const ()) {
    let _t = unsafe { Arc<TaskCell>.fromRawOpaque(data) }
}

static TASK_VTABLE: RawWakerVTable = RawWakerVTable {
    clone: taskClone,
    wake: taskWake,
    wakeByRef: taskWakeByRef,
    drop: taskDrop,
}

/// Puts a future that produces `()` on the runtime's run queue.
func spawnUnit<F: Future<Output = ()> + Send>(fut: F) {
    let boxed = Box.new(fut)
    let task = Arc.new(TaskCell {
        state: AtomicUint.new(SCHEDULED),
        fut: Box.intoRaw(boxed) as *mut (),
        pollFn: pollErased<F>,
        dropFn: dropErased<F>,
        local: Option.None,
    })
    schedule(task)
}

// ---------------------------------------------------------------------------
// Local tasks (`spawnLocal`)
// ---------------------------------------------------------------------------

/// The tasks pinned to one `blockOn` or `runLocal` thread.
///
/// Same-thread wakes push/pop directly from `fastTasks` with zero mutexes and
/// zero atomics; cross-thread wakes push to `remoteTasks` and wake either the
/// `blockOn` `Parker` or the `runLocal` thread-local reactor.
struct LocalQueue {
    fastTasks: UnsafeCell<Deque<Arc<TaskCell>>>
    remoteTasks: SyncMutex<Deque<Arc<TaskCell>>>
    hasRemote: AtomicUint
    parker: Option<Arc<Parker>>
    reactor: Option<Arc<Reactor>>
    /// Set when `blockOn` / `runLocal` returns: later wake-ups drop the task.
    closed: AtomicUint
}

unsafe implement Send for LocalQueue {}
unsafe implement Sync for LocalQueue {}

implement LocalQueue {
    func forBlockOn(parker: Arc<Parker>) -> Arc<LocalQueue> {
        Arc.new(LocalQueue {
            fastTasks: UnsafeCell.new(Deque.new()),
            remoteTasks: SyncMutex.new(Deque.new()),
            hasRemote: AtomicUint.new(0),
            parker: Option.Some(parker),
            reactor: Option.None,
            closed: AtomicUint.new(0),
        })
    }

    func forRunLocal(reactor: Arc<Reactor>) -> Arc<LocalQueue> {
        Arc.new(LocalQueue {
            fastTasks: UnsafeCell.new(Deque.new()),
            remoteTasks: SyncMutex.new(Deque.new()),
            hasRemote: AtomicUint.new(0),
            parker: Option.None,
            reactor: Option.Some(reactor),
            closed: AtomicUint.new(0),
        })
    }

    func isOnOwner(&self) -> bool {
        unsafe { LOCAL_QUEUE == (self as *const LocalQueue as uint) }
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
        match &self.reactor {
            Option.Some(r) => wakeSpecificReactor(&**r)
            Option.None => {
                match &self.parker {
                    Option.Some(p) => p.unpark()
                    Option.None => {}
                }
            }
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
}

/// This thread's local queue, as an `Arc` raw pointer; 0 outside `blockOn`/`runLocal`.
@threadLocal
static var LOCAL_QUEUE: uint = 0

/// Makes `q` this thread's local queue; returns the one it replaces.
func enterLocal(q: &Arc<LocalQueue>) -> uint {
    let prev = unsafe { LOCAL_QUEUE }
    unsafe { LOCAL_QUEUE = Arc.intoRawOpaque(Clone.clone(q)) as uint }
    prev
}

/// Restores the previous local queue, then closes `q` and drops the tasks
/// still queued on it.
func leaveLocal(q: &Arc<LocalQueue>, prev: uint) {
    let mine = unsafe { LOCAL_QUEUE }
    unsafe { LOCAL_QUEUE = prev }
    if mine != 0 {
        let _arc: Arc<LocalQueue> = unsafe { Arc.fromRawOpaque(mine as *const ()) }
    }
    q.closed.store(1, Ordering.Release)
    let fastRest = unsafe { take(&mut *q.fastTasks.get()) }
    drop(fastRest)
    let remoteRest = take(&mut *q.remoteTasks.lock())
    drop(remoteRest)
}

/// Runs every local task that's ready.
func runLocalTasks(q: &LocalQueue) {
    loop {
        match q.pop() {
            Option.Some(task) => runTask(task)
            Option.None => return
        }
    }
}

/// Puts a future on this thread's local queue. Panics outside `blockOn` / `runLocal`.
@trackCaller
func spawnLocalUnit<F: Future<Output = ()>>(fut: F) {
    let raw = unsafe { LOCAL_QUEUE }
    if raw == 0 {
        panic("`task.spawnLocal` needs `task.blockOn` or `task.runLocal` running on this thread")
    }
    let arc: Arc<LocalQueue> = unsafe { Arc.fromRawOpaque(raw as *const ()) }
    let q = arc.clone()
    let _ = Arc.intoRawOpaque(arc)
    let task = Arc.new(TaskCell {
        state: AtomicUint.new(SCHEDULED),
        fut: Box.intoRaw(Box.new(fut)) as *mut (),
        pollFn: pollErased<F>,
        dropFn: dropErased<F>,
        local: Option.Some(q.clone()),
    })
    q.push(task)
}
