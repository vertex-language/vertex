// The pool behind `task.spawnBlocking`: OS threads for blocking work, kept
// off the async workers. Like tokio's, it grows on demand up to 512 threads,
// and a thread with nothing to do for 10 seconds exits.

package task

import { Option } from "core/option"
import { Result } from "core/result"
import { Send, Sync } from "core/marker"
import { FnOnce } from "core/ops"
import { AtomicUint, Ordering } from "core/sync/atomic"
import { Duration } from "core/time"
import { drop } from "core/mem"
import { Box } from "alloc/boxed"
import { Deque } from "alloc/collections"
import { Mutex as SyncMutex, Condition } from "std/sync"
import { spawnNamed, yieldNow as threadYield } from "std/thread"

/// The most threads the pool runs at once; more jobs wait in the queue.
const MAX_BLOCKING_THREADS: uint = 512

/// How long an idle pool thread waits for work before exiting.
const KEEP_ALIVE_SECS: uint64 = 10

/// A boxed `FnOnce()` with its type erased.
struct Job {
    data: *mut ()
    run: unsafe func(*mut ())
}

unsafe implement Send for Job {}

unsafe func runBoxed<F: FnOnce()>(data: *mut ()) {
    let f = Box.intoInner(unsafe { Box.fromRaw(data as *mut F) })
    f()
}

implement Job {
    func new<F: FnOnce() + Send>(f: F) -> Job {
        Job { data: Box.intoRaw(Box.new(f)) as *mut (), run: runBoxed<F> }
    }

    func run(self) {
        unsafe { (self.run)(self.data) }
    }
}

struct PoolState {
    queue: Deque<Job>
    /// Threads waiting for a job.
    idle: uint
    /// Threads alive, idle or not.
    threads: uint
}

struct BlockingPool {
    state: SyncMutex<PoolState>
    available: Condition
}

unsafe implement Sync for BlockingPool {}

static POOL_STATE: AtomicUint = AtomicUint.new(0)
static POOL_PTR: AtomicUint = AtomicUint.new(0)

/// The process-wide pool, made on first use and never freed.
func pool() -> &static BlockingPool {
    if POOL_STATE.load(Ordering.Acquire) != 2 {
        match POOL_STATE.compareExchange(0, 1, Ordering.AcqRel, Ordering.Acquire) {
            Result.Ok(_) => {
                let p = Box.new(BlockingPool {
                    state: SyncMutex.new(PoolState { queue: Deque.new(), idle: 0, threads: 0 }),
                    available: Condition.new(),
                })
                POOL_PTR.store(Box.intoRaw(p) as uint, Ordering.Release)
                POOL_STATE.store(2, Ordering.Release)
            }
            Result.Err(_) => {
                while POOL_STATE.load(Ordering.Acquire) != 2 {
                    threadYield()
                }
            }
        }
    }
    unsafe { &*(POOL_PTR.load(Ordering.Acquire) as *const BlockingPool) }
}

/// Queues `f` for a pool thread, starting a new one if every thread is busy
/// and there's room.
internal func submitBlocking<F: FnOnce() + Send + static>(f: F) {
    let p = pool()
    var spawnOne = false
    {
        var st = p.state.lock()
        st.queue.pushBack(Job.new(f))
        if st.queue.len() > st.idle && st.threads < MAX_BLOCKING_THREADS {
            st.threads += 1
            spawnOne = true
        } else {
            p.available.notifyOne()
        }
    }
    if spawnOne {
        spawnNamed("task-blocking", func() { blockingWorker() })
    }
}

func blockingWorker() {
    let p = pool()
    let keepAlive = Duration.fromSecs(KEEP_ALIVE_SECS)
    var st = p.state.lock()
    loop {
        match st.queue.popFront() {
            Option.Some(job) => {
                drop(st)
                job.run()
                st = p.state.lock()
            }
            Option.None => {
                st.idle += 1
                let (g, timedOut) = p.available.waitTimeout(st, keepAlive)
                st = g
                st.idle -= 1
                if timedOut && st.queue.isEmpty() {
                    st.threads -= 1
                    return
                }
            }
        }
    }
}

/// How many pool threads are alive (for tests).
internal func blockingThreads() -> uint {
    pool().state.lock().threads
}
