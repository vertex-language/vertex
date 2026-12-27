/// Monotonic clocks, wall-clock timestamps, and blocking sleep (`std/time`).
///
/// `Duration` lives in `core/time` and is automatically merged into bare
/// `"time"` imports.
package time

import { Option } from "core/option"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { Duration, NANOS_PER_SEC } from "core/time"
import { Add } from "core/ops"
import { AtomicBool, AtomicInt64, Ordering as AtomicOrder } from "core/sync/atomic"
import { lastErrno } from "std/io"
@cfg(target_os = "windows")
import { null } from "core/ptr"
@cfg(target_os = "windows")
import "std/sys"

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
const CLOCK_REALTIME: c_int = 0
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
const CLOCK_MONOTONIC: c_int = 6

@cfg(target_os = "windows")
const CLOCK_REALTIME: c_int = 0
@cfg(target_os = "windows")
const CLOCK_MONOTONIC: c_int = 1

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

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func clock_gettime(clkId: c_int, tp: *mut Timespec) -> c_int
    func nanosleep(req: *const Timespec, rem: *mut Timespec) -> c_int
}

/// Windows: the monotonic clock is the performance counter, and the wall
/// clock is the system time (100 ns ticks since 1601) moved to 1970.
@cfg(target_os = "windows")
unsafe func clock_gettime(clkId: c_int, tp: *mut Timespec) -> c_int {
    if clkId == CLOCK_MONOTONIC {
        var count: int64 = 0
        var freq: int64 = 0
        let _ = unsafe { sys.QueryPerformanceCounter(&mut count as *mut int64) }
        let _ = unsafe { sys.QueryPerformanceFrequency(&mut freq as *mut int64) }
        let secs = count / freq
        let nanos = (count % freq) * 1_000_000_000 / freq
        unsafe { *tp = Timespec { tvSec: secs, tvNsec: nanos } }
    } else {
        var ft: uint64 = 0
        unsafe { sys.GetSystemTimePreciseAsFileTime(&mut ft as *mut uint64) }
        // 1601-01-01 to 1970-01-01, in 100 ns ticks.
        let ticks = ft as int64 - 116_444_736_000_000_000
        var secs = ticks / 10_000_000
        var rest = ticks % 10_000_000
        if rest < 0 {
            secs -= 1
            rest += 10_000_000
        }
        unsafe { *tp = Timespec { tvSec: secs, tvNsec: rest * 100 } }
    }
    0
}

/// Windows: a high-resolution waitable timer, so a short sleep isn't
/// rounded up to the 15.6 ms scheduler tick as `Sleep`'s is; `Sleep` if
/// the system has no such timers (before Windows 10 1803).
@cfg(target_os = "windows")
unsafe func nanosleep(req: *const Timespec, rem: *mut Timespec) -> c_int {
    let r = unsafe { *req }
    let total = r.tvSec as uint128 * 1_000_000_000 + r.tvNsec as uint128
    // CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS
    let timer = unsafe { sys.CreateWaitableTimerExW(null<uint8>(), null<uint16>(), 2, 0x1F0003) }
    if timer != 0 {
        // Negative: relative, in 100 ns units (rounded up).
        let ticks = (total + 99) / 100
        let due: int64 = if ticks > (int64.MAX as uint128) { int64.MIN + 1 } else { -(ticks as int64) }
        if unsafe { sys.SetWaitableTimer(timer, &due as *const int64, 0, null<uint8>(), null<uint8>(), 0) } != 0 {
            let _ = unsafe { sys.WaitForSingleObject(timer, sys.INFINITE) }
            let _ = unsafe { sys.CloseHandle(timer) }
            return 0
        }
        let _ = unsafe { sys.CloseHandle(timer) }
    }
    var left = total
    while left > 0 {
        let ms = sys.timeoutMs(left)
        unsafe { sys.Sleep(ms) }
        let slept = ms as uint128 * 1_000_000
        left = if slept >= left { 0 } else { left - slept }
    }
    0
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
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("Instant { secs: ")?;
        Debug.fmt(&self.secs, f)?;
        f.writeStr(", nanos: ")?;
        Debug.fmt(&self.nanos, f)?;
        f.writeStr(" }")?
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
    /// 1970-01-01T00:00:00Z, the moment timestamps count from.
    public const UNIX_EPOCH: Timestamp = Timestamp { secs: 0, nanos: 0 }

    /// The timestamp `dur` later, or `None` past what a `Timestamp` holds.
    public func checkedAdd(&self, dur: Duration) -> Option<Timestamp> {
        if dur.asSecs() > int64.MAX as uint64 {
            return Option.None
        }
        var secs = self.secs.checkedAdd(dur.asSecs() as int64)?
        var nanos = self.nanos + dur.subsecNanos() as int64
        if nanos >= 1000000000 {
            nanos -= 1000000000
            secs = secs.checkedAdd(1)?
        }
        Option.Some(Timestamp { secs, nanos })
    }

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

implement Add<Duration> for Timestamp {
    type Output = Timestamp
    @trackCaller
    func add(self, dur: Duration) -> Timestamp { self.checkedAdd(dur).expect("overflow when adding duration to timestamp") }
}

implement Debug for Timestamp {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("Timestamp { secs: ")?;
        Debug.fmt(&self.secs, f)?;
        f.writeStr(", nanos: ")?;
        Debug.fmt(&self.nanos, f)?;
        f.writeStr(" }")?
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
