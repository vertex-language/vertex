//! The multi-threaded executor behind `task.spawn`: a pool of worker
//! threads, one per CPU, sharing a run queue. A task is put back on the
//! queue when its waker is called.

package task

import { Option } from "core/option"
import { Result } from "core/result"
import { Send, Sync } from "core/marker"
import { Clone } from "core/clone"
import { Drop } from "core/ops"
import { Pin } from "core/pin"
import { Future } from "core/future"
import { Poll, Context, Waker, RawWaker, RawWakerVTable } from "core/task"
import { AtomicUint, Ordering } from "core/sync/atomic"
import { drop, take } from "core/mem"
import { Box } from "alloc/boxed"
import { Deque } from "alloc/collections"
import { Arc } from "alloc/sync"
import { Mutex, Condition } from "std/sync"
import { spawnNamed, yieldNow as threadYield, availableParallelism } from "std/thread"

// A task's state. Only the worker that moved it to RUNNING polls it.
const IDLE: uint = 0        // waiting for a wake-up
const SCHEDULED: uint = 1   // in the run queue
const RUNNING: uint = 2     // being polled
const NOTIFIED: uint = 3    // woken while being polled: poll again
const DONE: uint = 4        // finished; the future has been dropped

/// A spawned future, with its type erased so the queue can hold any task.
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

struct Runtime {
    queue: Mutex<Deque<Arc<TaskCell>>>
    available: Condition
}

const RT_UNINIT: uint = 0
const RT_STARTING: uint = 1
const RT_READY: uint = 2

static RUNTIME_STATE: AtomicUint = AtomicUint.new(0)
static RUNTIME_PTR: AtomicUint = AtomicUint.new(0)

/// True on the runtime's worker threads, where `blockOn` would deadlock.
@threadLocal
static var ON_WORKER: bool = false

func onWorker() -> bool {
    unsafe { ON_WORKER }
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
            let rt = Box.new(Runtime {
                queue: Mutex.new(Deque.new()),
                available: Condition.new(),
            })
            RUNTIME_PTR.store(Box.intoRaw(rt) as uint, Ordering.Release)
            RUNTIME_STATE.store(RT_READY, Ordering.Release)
            var n = availableParallelism()
            while n > 0 {
                spawnNamed("task-worker", func() { workerLoop() })
                n -= 1
            }
        }
        Result.Err(_) => {
            while RUNTIME_STATE.load(Ordering.Acquire) != RT_READY {
                threadYield()
            }
        }
    }
}

func workerLoop() {
    unsafe { ON_WORKER = true }
    let rt = runtime()
    loop {
        let task = {
            var q = rt.queue.lock()
            var next = q.popFront()
            while next.isNone() {
                q = rt.available.wait(q)
                next = q.popFront()
            }
            next.unwrap()
        }
        runTask(task)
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
    rt.queue.lock().pushBack(task)
    rt.available.notifyOne()
}

func runTask(task: Arc<TaskCell>) {
    task.state.store(RUNNING, Ordering.Release)
    let waker = taskWaker(Clone.clone(&task))
    var cx = Context.fromWaker(&waker)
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

func taskWaker(task: Arc<TaskCell>) -> Waker {
    let raw = Arc.intoRawOpaque(task)
    unsafe { Waker.fromRaw(RawWaker.new(raw, &TASK_VTABLE)) }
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

/// The tasks pinned to one `blockOn` thread. Wakers on any thread push
/// here and unpark that thread.
struct LocalQueue {
    tasks: Mutex<Deque<Arc<TaskCell>>>
    parker: Arc<Parker>
    /// Set when the `blockOn` returns: later wake-ups drop the task.
    closed: AtomicUint
}

unsafe implement Send for LocalQueue {}
unsafe implement Sync for LocalQueue {}

implement LocalQueue {
    func push(&self, task: Arc<TaskCell>) {
        if self.closed.load(Ordering.Acquire) != 0 {
            return
        }
        self.tasks.lock().pushBack(task)
        self.parker.unpark()
    }

    func pop(&self) -> Option<Arc<TaskCell>> {
        self.tasks.lock().popFront()
    }
}

/// This thread's local queue, as an `Arc` raw pointer; 0 outside `blockOn`.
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
    let rest = take(&mut *q.tasks.lock())
    drop(rest)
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

/// Puts a future on this thread's local queue. Panics outside `blockOn`.
@trackCaller
func spawnLocalUnit<F: Future<Output = ()>>(fut: F) {
    let raw = unsafe { LOCAL_QUEUE }
    if raw == 0 {
        panic("`task.spawnLocal` needs `task.blockOn` (or `async func main`) running on this thread")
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
