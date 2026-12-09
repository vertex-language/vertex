// The timer behind `time.sleep` and `task.timeout`: one background thread
// wakes every sleeping future when its deadline passes, so a sleep costs a
// list entry rather than an OS thread.

package time

import { Option } from "core/option"
import { Result } from "core/result"
import { Unpin } from "core/marker"
import { Clone } from "core/clone"
import { Pin } from "core/pin"
import { Drop } from "core/ops"
import { Future } from "core/future"
import { Poll, Context, Waker } from "core/task"
import { AtomicUint, Ordering } from "core/sync/atomic"
import { Duration } from "core/time"
import { Box } from "alloc/boxed"
import { Vec } from "alloc/vec"
import { Arc } from "alloc/sync"
import { Mutex, Condition } from "std/sync"
import { spawnNamed, yieldNow } from "std/thread"

/// One sleeping future: its deadline and the waker to call when it passes.
struct TimerEntry {
    deadline: Instant
    waker: Mutex<Option<Waker>>
}

struct TimerDriver {
    entries: Mutex<Vec<Arc<TimerEntry>>>
    changed: Condition
}

const UNINIT: uint = 0
const STARTING: uint = 1
const READY: uint = 2

static TIMER_STATE: AtomicUint = AtomicUint.new(0)
static TIMER_PTR: AtomicUint = AtomicUint.new(0)

/// The process-wide timer, started on first use.
func driver() -> &static TimerDriver {
    if TIMER_STATE.load(Ordering.Acquire) != READY {
        startDriver()
    }
    unsafe { &*(TIMER_PTR.load(Ordering.Acquire) as *const TimerDriver) }
}

func startDriver() {
    match TIMER_STATE.compareExchange(UNINIT, STARTING, Ordering.AcqRel, Ordering.Acquire) {
        Result.Ok(_) => {
            let drv = Box.new(TimerDriver {
                entries: Mutex.new(Vec.new()),
                changed: Condition.new(),
            })
            TIMER_PTR.store(Box.intoRaw(drv) as uint, Ordering.Release)
            TIMER_STATE.store(READY, Ordering.Release)
            spawnNamed("time-driver", func() { runTimer() })
        }
        Result.Err(_) => {
            while TIMER_STATE.load(Ordering.Acquire) != READY {
                yieldNow()
            }
        }
    }
}

func runTimer() {
    let drv = driver()
    var guard = drv.entries.lock()
    loop {
        let now = Instant.now()
        var next: Option<Instant> = Option.None
        var i: uint = 0
        while i < guard.len() {
            let deadline = guard[i].deadline
            if deadline <= now {
                let entry = guard.swapRemove(i)
                let w = entry.waker.lock().take()
                match w {
                    Option.Some(w) => w.wake()
                    Option.None => {}
                }
            } else {
                next = match next {
                    Option.Some(n) => if deadline < n { Option.Some(deadline) } else { Option.Some(n) }
                    Option.None => Option.Some(deadline)
                }
                i += 1
            }
        }
        guard = match next {
            Option.Some(n) if !isClockPaused() => drv.changed.waitTimeout(guard, n.durationSince(now)).0
            _ => drv.changed.wait(guard)
        }
    }
}

internal func notifyTimerDriver() {
    if TIMER_STATE.load(Ordering.Acquire) == READY {
        let drv = driver()
        let _guard = drv.entries.lock()
        drv.changed.notifyOne()
    }
}

internal func wakeExpiredTimers() {
    if TIMER_STATE.load(Ordering.Acquire) != READY {
        return
    }
    let drv = driver()
    var guard = drv.entries.lock()
    let now = Instant.now()
    var i: uint = 0
    while i < guard.len() {
        if guard[i].deadline <= now {
            let entry = guard.swapRemove(i)
            let w = entry.waker.lock().take()
            if let Option.Some(w) = w {
                w.wake()
            }
        } else {
            i += 1
        }
    }
    drv.changed.notifyOne()
}

func register(entry: Arc<TimerEntry>) {
    let drv = driver()
    var guard = drv.entries.lock()
    guard.push(entry)
    drv.changed.notifyOne()
}

/// A future that finishes once its deadline has passed. Made by `time.sleep`
/// and `time.sleepUntil`; dropping it cancels the sleep.
public struct Sleep {
    deadline: Instant
    entry: Option<Arc<TimerEntry>>
}

implement Unpin for Sleep {}

implement Sleep {
    /// The instant this sleep finishes at.
    public func deadline(&self) -> Instant {
        self.deadline
    }

    /// Whether the deadline has already passed.
    public func isElapsed(&self) -> bool {
        Instant.now() >= self.deadline
    }
}

implement Future for Sleep {
    type Output = ()

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<()> {
        let this = unsafe { self.getUncheckedMut() }
        if Instant.now() >= this.deadline {
            return Poll.Ready(())
        }
        match &this.entry {
            Option.Some(e) => {
                *e.waker.lock() = Option.Some(Clone.clone(cx.waker()))
            }
            Option.None => {
                let e = Arc.new(TimerEntry {
                    deadline: this.deadline,
                    waker: Mutex.new(Option.Some(Clone.clone(cx.waker()))),
                })
                register(Clone.clone(&e))
                this.entry = Option.Some(e)
            }
        }
        // The timer only fires after the deadline, so if it still lies ahead
        // the timer will see the waker just stored.
        if Instant.now() >= this.deadline {
            return Poll.Ready(())
        }
        Poll.Pending
    }
}

implement Drop for Sleep {
    func drop(&mut self) {
        match &self.entry {
            Option.Some(e) => {
                let _ = e.waker.lock().take()
            }
            Option.None => {}
        }
    }
}

/// Waits until at least `dur` has passed: `time.sleep(d).await`.
public func sleep(dur: Duration) -> Sleep {
    Sleep { deadline: Instant.now().saturatingAdd(dur), entry: Option.None }
}

/// Waits until `deadline`: `time.sleepUntil(t).await`.
public func sleepUntil(deadline: Instant) -> Sleep {
    Sleep { deadline, entry: Option.None }
}

/// A repeating timer that ticks every `period` (`time.interval`).
public struct Interval {
    period: Duration
    nextTick: Instant
}

implement Interval {
    /// Waits until the next tick instant and returns it.
    /// The first tick completes immediately (matching `tokio::time::interval`).
    public async func tick(&mut self) -> Instant {
        let target = self.nextTick
        sleepUntil(target).await
        let now = Instant.now()
        var next = target.saturatingAdd(self.period)
        if next < now {
            next = now.saturatingAdd(self.period)
        }
        self.nextTick = next
        target
    }

    /// Resets the interval to complete one `period` after now.
    public func reset(&mut self) {
        self.nextTick = Instant.now().saturatingAdd(self.period)
    }

    /// Returns the interval's period.
    public func period(&self) -> Duration {
        self.period
    }
}

/// Creates a repeating `Interval` that ticks every `period` (first tick is immediate).
@trackCaller
public func interval(period: Duration) -> Interval {
    if period.isZero() {
        panic("time.interval: period must be non-zero")
    }
    Interval { period, nextTick: Instant.now() }
}
