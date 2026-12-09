/// Monotonic clocks, wall-clock timestamps, and blocking sleep (`std/time`).
///
/// `Duration` lives in `core/time` and is automatically merged into bare
/// `"time"` imports.
package time

import { Option } from "core/option"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { Duration, NANOS_PER_SEC } from "core/time"
import { AtomicBool, AtomicInt64, Ordering as AtomicOrder } from "core/sync/atomic"
import { lastErrno } from "std/io"

@cfg(not(any(target_os = "linux", target_os = "android")))
const CLOCK_REALTIME: c_int = 0
@cfg(not(any(target_os = "linux", target_os = "android")))
const CLOCK_MONOTONIC: c_int = 6

@cfg(any(target_os = "linux", target_os = "android"))
const CLOCK_REALTIME: c_int = 0
@cfg(any(target_os = "linux", target_os = "android"))
const CLOCK_MONOTONIC: c_int = 1

@repr(C)
struct Timespec {
    tvSec: int64
    tvNsec: int64
}

implement Copy for Timespec {}
implement Clone for Timespec {
    func clone(&self) -> Timespec { *self }
}

unsafe extern "C" {
    func clock_gettime(clkId: c_int, tp: *mut Timespec) -> c_int
    func nanosleep(req: *const Timespec, rem: *mut Timespec) -> c_int
}

/// A measurement of a monotonically nondecreasing clock.
public struct Instant {
    secs: int64
    nanos: int64
}

implement Copy for Instant {}
implement Clone for Instant {
    func clone(&self) -> Instant { *self }
}
implement PartialEq for Instant {
    func eq(&self, other: &Instant) -> bool {
        self.secs == other.secs && self.nanos == other.nanos
    }
}
implement Eq for Instant {}
implement PartialOrd for Instant {
    func partialCmp(&self, other: &Instant) -> Option<Ordering> {
        Option.Some(self.cmp(other))
    }
}
implement Ord for Instant {
    func cmp(&self, other: &Instant) -> Ordering {
        self.secs.cmp(&other.secs).then(self.nanos.cmp(&other.nanos))
    }
}

// Mock clock state for `time.pause` / `time.advance` / `time.resume` in tests.
static CLOCK_PAUSED: AtomicBool = AtomicBool.new(false)
static MOCK_SECS: AtomicInt64 = AtomicInt64.new(0)
static MOCK_NANOS: AtomicInt64 = AtomicInt64.new(0)

internal func isClockPaused() -> bool {
    CLOCK_PAUSED.load(AtomicOrder.Acquire)
}

func realMonotonicNow() -> Instant {
    var ts = Timespec { tvSec: 0, tvNsec: 0 }
    let _ = unsafe { clock_gettime(CLOCK_MONOTONIC, &mut ts as *mut Timespec) }
    Instant { secs: ts.tvSec, nanos: ts.tvNsec }
}

/// Pauses the monotonic clock for tests (`time.advance` moves it forward).
public func pause() {
    if !CLOCK_PAUSED.load(AtomicOrder.Acquire) {
        let now = realMonotonicNow()
        MOCK_SECS.store(now.secs, AtomicOrder.Release)
        MOCK_NANOS.store(now.nanos, AtomicOrder.Release)
        CLOCK_PAUSED.store(true, AtomicOrder.Release)
        notifyTimerDriver()
    }
}

/// Resumes the monotonic clock after `time.pause()`.
public func resume() {
    CLOCK_PAUSED.store(false, AtomicOrder.Release)
    notifyTimerDriver()
}

/// Advances the paused clock by `dur` and immediately wakes any timers whose
/// deadlines have now passed. Panics if the clock is not paused.
public func advance(dur: Duration) {
    if !CLOCK_PAUSED.load(AtomicOrder.Acquire) {
        panic("time.advance called while the clock is not paused; call time.pause() first")
    }
    let cur = Instant {
        secs: MOCK_SECS.load(AtomicOrder.Acquire),
        nanos: MOCK_NANOS.load(AtomicOrder.Acquire),
    }
    let next = cur.saturatingAdd(dur)
    MOCK_SECS.store(next.secs, AtomicOrder.Release)
    MOCK_NANOS.store(next.nanos, AtomicOrder.Release)
    wakeExpiredTimers()
}

implement Instant {
    /// Returns an `Instant` corresponding to "now".
    public func now() -> Instant {
        if CLOCK_PAUSED.load(AtomicOrder.Acquire) {
            return Instant {
                secs: MOCK_SECS.load(AtomicOrder.Acquire),
                nanos: MOCK_NANOS.load(AtomicOrder.Acquire),
            }
        }
        realMonotonicNow()
    }

    /// Returns the amount of time elapsed from `earlier` to `self`, or `None` if `earlier` is later.
    public func checkedDurationSince(&self, earlier: Instant) -> Option<Duration> {
        if self.secs < earlier.secs || (self.secs == earlier.secs && self.nanos < earlier.nanos) {
            return Option.None
        }
        var ds = self.secs - earlier.secs
        var dn = self.nanos - earlier.nanos
        if dn < 0 {
            ds -= 1
            dn += NANOS_PER_SEC as int64
        }
        Option.Some(Duration.new(ds as uint64, dn as uint32))
    }

    /// Returns the amount of time elapsed from `earlier` to `self`, saturating at zero.
    public func durationSince(&self, earlier: Instant) -> Duration {
        match self.checkedDurationSince(earlier) {
            Option.Some(d) => d
            Option.None => Duration.zero()
        }
    }

    /// Returns the amount of time elapsed since this instant was created.
    public func elapsed(&self) -> Duration {
        Instant.now().durationSince(*self)
    }

    /// The instant `dur` after this one, or `None` if it would overflow.
    public func checkedAdd(&self, dur: Duration) -> Option<Instant> {
        let addSecs = dur.asSecs()
        let maxSecs: uint64 = 9223372036854775807
        if addSecs > maxSecs {
            return Option.None
        }
        var secs = match self.secs.checkedAdd(addSecs as int64) {
            Option.Some(s) => s
            Option.None => return Option.None
        }
        var nanos = self.nanos + dur.subsecNanos() as int64
        if nanos >= NANOS_PER_SEC as int64 {
            nanos -= NANOS_PER_SEC as int64
            secs = match secs.checkedAdd(1) {
                Option.Some(s) => s
                Option.None => return Option.None
            }
        }
        Option.Some(Instant { secs, nanos })
    }

    /// The instant `dur` after this one, or the latest representable instant.
    public func saturatingAdd(&self, dur: Duration) -> Instant {
        match self.checkedAdd(dur) {
            Option.Some(t) => t
            Option.None => Instant { secs: 9223372036854775807, nanos: 999999999 }
        }
    }
}

implement Debug for Instant {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("Instant { secs: ")?;
        Debug.fmt(&self.secs, f)?;
        f.writeStr(", nanos: ")?;
        Debug.fmt(&self.nanos, f)?;
        f.writeStr(" }")
    }
}

/// A wall-clock timestamp relative to the Unix epoch (1970-01-01T00:00:00Z).
public struct Timestamp {
    secs: int64
    nanos: int64
}

/// Rust-compatible alias for `Timestamp`.
public type SystemTime = Timestamp

implement Copy for Timestamp {}
implement Clone for Timestamp {
    func clone(&self) -> Timestamp { *self }
}
implement PartialEq for Timestamp {
    func eq(&self, other: &Timestamp) -> bool {
        self.secs == other.secs && self.nanos == other.nanos
    }
}
implement Eq for Timestamp {}
implement PartialOrd for Timestamp {
    func partialCmp(&self, other: &Timestamp) -> Option<Ordering> {
        Option.Some(self.cmp(other))
    }
}
implement Ord for Timestamp {
    func cmp(&self, other: &Timestamp) -> Ordering {
        self.secs.cmp(&other.secs).then(self.nanos.cmp(&other.nanos))
    }
}

implement Timestamp {
    /// Returns the current wall-clock timestamp.
    public func now() -> Timestamp {
        var ts = Timespec { tvSec: 0, tvNsec: 0 }
        let _ = unsafe { clock_gettime(CLOCK_REALTIME, &mut ts as *mut Timespec) }
        Timestamp { secs: ts.tvSec, nanos: ts.tvNsec }
    }

    /// Returns whole seconds since the Unix epoch.
    public func asSecs(&self) -> int64 { self.secs }

    /// Returns whole milliseconds since the Unix epoch.
    public func asMillis(&self) -> int64 {
        self.secs * 1000 + self.nanos / 1000000
    }

    /// Returns the `Duration` elapsed since the Unix epoch (saturating at zero for pre-1970).
    public func durationSinceUnixEpoch(&self) -> Duration {
        if self.secs < 0 {
            Duration.zero()
        } else {
            Duration.new(self.secs as uint64, self.nanos as uint32)
        }
    }
}

implement Debug for Timestamp {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("Timestamp { secs: ")?;
        Debug.fmt(&self.secs, f)?;
        f.writeStr(", nanos: ")?;
        Debug.fmt(&self.nanos, f)?;
        f.writeStr(" }")
    }
}

/// Puts the current OS thread to sleep for at least `dur`.
public func sleepBlocking(dur: Duration) {
    if dur.isZero() {
        return
    }
    var req = Timespec {
        tvSec: dur.asSecs() as int64,
        tvNsec: dur.subsecNanos() as int64,
    }
    var rem = Timespec { tvSec: 0, tvNsec: 0 }
    loop {
        let rc = unsafe { nanosleep(&req as *const Timespec, &mut rem as *mut Timespec) }
        if rc == 0 {
            break
        }
        // EINTR = 4 on macOS & Linux
        if lastErrno() == 4 {
            req = rem
            continue
        }
        break
    }
}
