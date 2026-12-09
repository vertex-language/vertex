// Tests for `std/task`: the main executor (`spawnMain`, `onMain`,
// `spawnLocal` on main, `MainLoop`), `TaskHandle.cancel` / `isFinished`,
// `join3` / `joinAll` / `tryJoin3` / `tryJoinAll`, `scopeLocal`, and
// `thread.isMain` / `thread.MainThread`.
//
// The test runner calls every `@test` on the main thread, so `task.blockOn`
// here is the main executor.

package coretests_tests

import "task"
import "thread"
import "time"
import { Arc, Mutex } from "sync"
import { AtomicBool, AtomicUint, Ordering } from "sync/atomic"
import { Condition } from "sync"
import { Vec } from "vec"
import { Rc } from "rc"
import { Box } from "boxed"
import { drop } from "mem"
import { Duration } from "time"
import { pollFn } from "future"

// ---------------------------------------------------------------------------
// Main thread identity
// ---------------------------------------------------------------------------

@test
func thread_is_main_and_main_thread_token() {
    assert(thread.isMain())
    assert(thread.MainThread.current().isSome())
    assert(task.isMainThread())
    let h = thread.spawn(func() -> bool {
        !thread.isMain() && thread.MainThread.current().isNone()
    })
    assert(h.join().unwrap())
}

// ---------------------------------------------------------------------------
// The main executor
// ---------------------------------------------------------------------------

@test
func on_main_from_main_itself() {
    let v = task.blockOn(async {
        task.onMain(async { 7 }).await
    })
    assertEq(v, 7)
}

@test
func on_main_from_a_worker() {
    let wasMain: bool = task.blockOn(async {
        task.spawn(async {
            task.onMain(async { thread.isMain() }).await
        }).await
    })
    assert(wasMain)
}

@test
func spawn_main_from_a_plain_thread() {
    // A thread outside the runtime hands work to main and gets the handle
    // back; main runs it once it is inside blockOn.
    let (tx, rx) = std_channel()
    let t = thread.spawn(func() {
        let h = task.spawnMain(async { thread.isMain() })
        tx.send(h)
    })
    t.join().unwrap()
    let h: task.TaskHandle<bool> = rx.take()
    let ran: bool = task.blockOn(h)
    assert(ran)
}

@test
func spawn_local_and_spawn_main_share_one_queue() {
    let order: Arc<Mutex<Vec<uint>>> = Arc.new(Mutex.new(Vec.new()))
    let shared = order.clone()
    task.blockOn(async {
        let o1 = shared.clone()
        let o2 = shared.clone()
        let o3 = shared.clone()
        let a = task.spawnLocal(async { o1.lock().push(1) })
        let b = task.spawnMain(async { o2.lock().push(2) })
        let c = task.spawnLocal(async { o3.lock().push(3) })
        a.await
        b.await
        c.await
    })
    let got = order.lock()
    assertEq(got.len(), 3)
    assertEq(got[0], 1)
    assertEq(got[1], 2)
    assertEq(got[2], 3)
}

@test
func spawn_local_on_main_outside_the_runtime() {
    // Queued on the main executor; runs at the next blockOn.
    let ran = Arc.new(AtomicBool.new(false))
    let r = ran.clone()
    let h = task.spawnLocal(async { r.store(true, Ordering.SeqCst) })
    assert(!ran.load(Ordering.SeqCst))
    task.blockOn(h)
    assert(ran.load(Ordering.SeqCst))
}

async func startWaiter(rx: SignalRx) -> task.TaskHandle<uint> {
    task.spawnLocal(async { rx.wait().await })
}

@test
func main_tasks_survive_between_block_ons() {
    // A main task that outlives one blockOn finishes in the next.
    let (tx, rx) = task_channel()
    let h = task.blockOn(startWaiter(rx))
    assert(!h.isFinished())
    tx.signal(5)
    assertEq(task.blockOn(h), 5)
}

// ---------------------------------------------------------------------------
// TaskHandle.cancel and isFinished
// ---------------------------------------------------------------------------

struct SetOnDrop {
    flag: Arc<AtomicBool>
}

implement Drop for SetOnDrop {
    func drop(&mut self) {
        self.flag.store(true, Ordering.SeqCst)
    }
}

func waitFor(flag: &AtomicBool) -> bool {
    var tries: uint = 0
    while tries < 200 {
        if flag.load(Ordering.SeqCst) {
            return true
        }
        thread.sleep(Duration.fromMillis(5))
        tries += 1
    }
    false
}

async func cancelWorker(d: Arc<AtomicBool>) {
    // Built outside so it drops even if the task is cancelled before its
    // first poll.
    let guard = SetOnDrop { flag: d }
    let h = task.spawn(async {
        let _guard = guard
        time.sleep(Duration.fromSecs(30)).await
    })
    task.yieldNow().await
    h.cancel()
}

async func cancelLocal(d: Arc<AtomicBool>) {
    // Built outside so it drops even if the task is cancelled before its
    // first poll.
    let guard = SetOnDrop { flag: d }
    let h = task.spawnLocal(async {
        let _guard = guard
        time.sleep(Duration.fromSecs(30)).await
    })
    task.yieldNow().await
    h.cancel()
    task.yieldNow().await
}

@test
func cancel_drops_a_worker_task() {
    let dropped = Arc.new(AtomicBool.new(false))
    task.blockOn(cancelWorker(dropped.clone()))
    assert(waitFor(&*dropped))
}

@test
func cancel_drops_a_local_task_on_its_thread() {
    let dropped = Arc.new(AtomicBool.new(false))
    task.blockOn(cancelLocal(dropped.clone()))
    assert(dropped.load(Ordering.SeqCst))
}

@test
func is_finished_turns_true() {
    task.blockOn(async {
        let h = task.spawn(async { 41 + 1 })
        while !h.isFinished() {
            task.yieldNow().await
        }
        assertEq(h.await, 42)
        let b = task.spawnBlocking(func() -> uint { 3 })
        while !b.isFinished() {
            time.sleep(Duration.fromMillis(1)).await
        }
        assertEq(b.await, 3)
    })
}

// ---------------------------------------------------------------------------
// join3, joinAll, tryJoin3, tryJoinAll
// ---------------------------------------------------------------------------

async func double(x: uint) -> uint {
    task.yieldNow().await
    x * 2
}

async func check(x: uint) -> Result<uint, uint> {
    task.yieldNow().await
    if x == 13 { Result.Err(x) } else { Result.Ok(x) }
}

@test
func join_family() {
    task.blockOn(async {
        let (a, b, c) = task.join3(double(1), double(2), double(3)).await
        assertEq((a, b, c), (2, 4, 6))
        let (d, e, f) = task.joinAll3(double(4), double(5), double(6)).await
        assertEq((d, e, f), (8, 10, 12))

        var fs: Vec<_> = Vec.new()
        var i: uint = 0
        while i < 5 {
            fs.push(double(i))
            i += 1
        }
        let all = task.joinAll(fs).await
        assertEq(all.len(), 5)
        assertEq(all[4], 8)

        let ok = task.tryJoin3(check(1), check(2), check(3)).await
        assertEq(ok, Result.Ok((1, 2, 3)))
        let bad = task.tryJoin3(check(1), check(13), check(3)).await
        assertEq(bad, Result.Err(13))

        var gs: Vec<_> = Vec.new()
        gs.push(check(1))
        gs.push(check(2))
        assertEq(task.tryJoinAll(gs).await.unwrap().len(), 2)
        var hs: Vec<_> = Vec.new()
        hs.push(check(1))
        hs.push(check(13))
        assertEq(task.tryJoinAll(hs).await, Result.Err(13))
    })
}

// ---------------------------------------------------------------------------
// scopeLocal
// ---------------------------------------------------------------------------

async func readRc(v: &Rc<uint>) -> Result<uint, ()> {
    task.yieldNow().await
    Result.Ok(**v)
}

@test
func scope_local_takes_non_send_children() {
    let shared = Rc.new(21)
    let (a, b) = task.blockOn(async {
        task.scopeLocal(func(s) {
            (s.spawn(readRc(&shared)), s.spawn(readRc(&shared)))
        }).await
    }).unwrap()
    assertEq(a + b, 42)
}

// ---------------------------------------------------------------------------
// setMainLoop (last: it stays installed for the rest of the run)
// ---------------------------------------------------------------------------

/// A host loop that behaves like a parker and counts its calls. After each
/// wake it runs `task.drainMain()` before returning, as an OS loop that keeps
/// the thread (AppKit live resize) would.
struct CountingLoop {
    notified: Mutex<bool>
    cond: Condition
    parks: AtomicUint
    wakes: AtomicUint
    finishedInsidePark: AtomicUint
}

static ROOT_FINISHED: AtomicBool = AtomicBool.new(false)

implement task.MainLoop for CountingLoop {
    func park(&self, _deadline: Option<time.Instant>) {
        self.parks.fetchAdd(1, Ordering.SeqCst)
        var g = self.notified.lock()
        while !*g {
            g = self.cond.wait(g)
        }
        *g = false
        drop(g)
        task.drainMain()
        if ROOT_FINISHED.load(Ordering.SeqCst) {
            self.finishedInsidePark.fetchAdd(1, Ordering.SeqCst)
        }
    }

    func wake(&self) {
        self.wakes.fetchAdd(1, Ordering.SeqCst)
        var g = self.notified.lock()
        *g = true
        self.cond.notifyOne()
    }
}

@test
func zz_set_main_loop_parks_in_the_host() {
    let host: &static CountingLoop = Box.leak(Box.new(CountingLoop {
        notified: Mutex.new(false),
        cond: Condition.new(),
        parks: AtomicUint.new(0),
        wakes: AtomicUint.new(0),
        finishedInsidePark: AtomicUint.new(0),
    }))
    assert(task.setMainLoop(host).isOk())
    assert(task.setMainLoop(host).isErr())
    let v = task.blockOn(async {
        let v = task.spawn(async {
            time.sleep(Duration.fromMillis(20)).await
            task.onMain(async { 9 }).await
        }).await
        ROOT_FINISHED.store(true, Ordering.SeqCst)
        v
    })
    assertEq(v, 9)
    assert(host.parks.load(Ordering.SeqCst) > 0)
    assert(host.wakes.load(Ordering.SeqCst) > 0)
    // `drainMain` inside `park` ran the root future to the end.
    assert(host.finishedInsidePark.load(Ordering.SeqCst) > 0)
    // Outside `park` it does nothing.
    task.drainMain()
}

// ---------------------------------------------------------------------------
// Helpers: a one-shot slot between threads
// ---------------------------------------------------------------------------

struct OneShot<T> {
    value: Mutex<Option<T>>
    cond: Condition
}

struct OneShotTx<T> {
    inner: Arc<OneShot<T>>
}

struct OneShotRx<T> {
    inner: Arc<OneShot<T>>
}

func std_channel<T>() -> (OneShotTx<T>, OneShotRx<T>) {
    let inner = Arc.new(OneShot { value: Mutex.new(Option.None), cond: Condition.new() })
    (OneShotTx { inner: inner.clone() }, OneShotRx { inner })
}

implement<T> OneShotTx<T> {
    func send(&self, v: T) {
        *self.inner.value.lock() = Option.Some(v)
        self.inner.cond.notifyOne()
    }
}

implement<T> OneShotRx<T> {
    func take(&self) -> T {
        var g = self.inner.value.lock()
        loop {
            match g.take() {
                Option.Some(v) => return v
                Option.None => { g = self.inner.cond.wait(g) }
            }
        }
    }
}

/// An async one-shot: `wait()` resolves once `signal` is called.
struct Signal {
    value: Mutex<Option<uint>>
    waker: Mutex<Option<task.Waker>>
}

struct SignalTx {
    inner: Arc<Signal>
}

struct SignalRx {
    inner: Arc<Signal>
}

func task_channel() -> (SignalTx, SignalRx) {
    let inner = Arc.new(Signal { value: Mutex.new(Option.None), waker: Mutex.new(Option.None) })
    (SignalTx { inner: inner.clone() }, SignalRx { inner })
}

implement SignalTx {
    func signal(&self, v: uint) {
        *self.inner.value.lock() = Option.Some(v)
        match self.inner.waker.lock().take() {
            Option.Some(w) => w.wake()
            Option.None => {}
        }
    }
}

implement SignalRx {
    async func wait(self) -> uint {
        let inner = self.inner
        pollFn(func(cx: &mut task.Context) -> task.Poll<uint> {
            match inner.value.lock().take() {
                Option.Some(v) => task.Poll.Ready(v)
                Option.None => {
                    *inner.waker.lock() = Option.Some(cx.waker().clone())
                    task.Poll.Pending
                }
            }
        }).await
    }
}
