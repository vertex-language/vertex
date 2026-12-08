//! Temporal quantification (`core/time`).

package time

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { Ordering, PartialEq, Eq, PartialOrd, Ord } from "core/cmp"
import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Hash, Hasher } from "core/hash"
import { Debug, Formatter, Alignment, Result as FmtResult } from "core/fmt"
import { fromUtf8Unchecked } from "core/str"

public const NANOS_PER_SEC: uint32 = 1000000000
public const NANOS_PER_MILLI: uint32 = 1000000
public const NANOS_PER_MICRO: uint32 = 1000
public const MILLIS_PER_SEC: uint64 = 1000
public const MICROS_PER_SEC: uint64 = 1000000

/// A `Duration` type to represent a span of time, typically used for system timeouts.
public struct Duration {
    secs: uint64
    nanos: uint32
}

implement Copy for Duration {}

implement Clone for Duration {
    func clone(&self) -> Duration { *self }
}

implement Default for Duration {
    func default() -> Duration { Duration.zero() }
}

implement PartialEq<Duration> for Duration {
    func eq(&self, other: &Duration) -> bool {
        self.secs == other.secs && self.nanos == other.nanos
    }
}

implement Eq for Duration {}

implement PartialOrd<Duration> for Duration {
    func partialCmp(&self, other: &Duration) -> Option<Ordering> {
        Option.Some(self.cmp(other))
    }
}

implement Ord for Duration {
    func cmp(&self, other: &Duration) -> Ordering {
        self.secs.cmp(&other.secs).then(self.nanos.cmp(&other.nanos))
    }
}

implement Hash for Duration {
    func hash<H: Hasher>(&self, state: &mut H) {
        state.writeU64(self.secs)
        state.writeU32(self.nanos)
    }
}

// Rust's `fmt_decimal`: `integer.fraction` then `suffix`. The fraction is
// `fractional / (divisor * 10)`, printed to the precision asked for (all
// its significant digits by default) and rounded half up; the whole text
// is padded as one piece, left-aligned by default.
func fmtDecimal(f: &mut Formatter, integer: uint64, fractional: uint32, divisor: uint32, prefix: &string, suffix: &string) -> FmtResult {
    var digits: [uint8; 9] = [48; 9]
    var pos: uint = 0
    var frac = fractional
    var div = divisor
    let limit: uint = match f.precision() {
        Option.Some(p) => if p < 9 { p } else { 9 }
        Option.None => 9
    }
    while frac > 0 && pos < limit {
        digits[pos] = 48 + (frac / div) as uint8
        frac = frac % div
        div = div / 10
        pos += 1
    }
    var whole = integer
    var overflow = false
    if frac > 0 && frac >= div * 5 {
        var carry = true
        var i = pos
        while carry && i > 0 {
            i -= 1
            if digits[i] < 57 {
                digits[i] += 1
                carry = false
            } else {
                digits[i] = 48
            }
        }
        if carry {
            if whole == 0xFFFFFFFFFFFFFFFF { overflow = true } else { whole += 1 }
        }
    }
    let end: uint = match f.precision() {
        Option.Some(p) => if p < 9 { p } else { 9 }
        Option.None => pos
    }
    // A sign, up to 20 integer digits, '.', 9 digits and a 3-byte suffix.
    var out: [uint8; 40] = [0; 40]
    var n: uint = 0
    for b in prefix.asBytes().iter() {
        out[n] = *b
        n += 1
    }
    if overflow {
        for b in "18446744073709551616".asBytes().iter() {
            out[n] = *b
            n += 1
        }
    } else {
        var rev: [uint8; 20] = [0; 20]
        var k: uint = 0
        var x = whole
        loop {
            rev[k] = 48 + (x % 10) as uint8
            k += 1
            x = x / 10
            if x == 0 { break }
        }
        while k > 0 {
            k -= 1
            out[n] = rev[k]
            n += 1
        }
    }
    if end > 0 {
        out[n] = 46
        n += 1
        var i: uint = 0
        while i < end {
            out[n] = digits[i]
            n += 1
            i += 1
        }
    }
    var chars = n
    for b in suffix.asBytes().iter() {
        out[n] = *b
        n += 1
        // Count characters, not bytes: `µ` is two bytes.
        if (*b & 0xC0) != 0x80 { chars += 1 }
    }
    let text = unsafe { fromUtf8Unchecked(&out[..n]) }
    match f.width() {
        Option.Some(w) if w > chars => {
            let pad = w - chars
            let (before, after) = match f.align() {
                Option.Some(Alignment.Right) => (pad, 0)
                Option.Some(Alignment.Center) => (pad / 2, (pad + 1) / 2)
                _ => (0, pad)
            }
            let fill = f.fill()
            var i: uint = 0
            while i < before {
                f.writeChar(fill)?;
                i += 1
            }
            f.writeStr(text)?;
            i = 0
            while i < after {
                f.writeChar(fill)?;
                i += 1
            }
            CoreResult.Ok(())
        }
        _ => f.writeStr(text)
    }
}

/// `1.5s`, `30ms`, `2µs` or `7ns`, as Rust prints a `Duration`.
implement Debug for Duration {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        let prefix = if f.signPlus() { "+" } else { "" }
        if self.secs > 0 {
            fmtDecimal(f, self.secs, self.nanos, NANOS_PER_SEC / 10, prefix, "s")
        } else if self.nanos >= NANOS_PER_MILLI {
            fmtDecimal(f, (self.nanos / NANOS_PER_MILLI) as uint64, self.nanos % NANOS_PER_MILLI, NANOS_PER_MILLI / 10, prefix, "ms")
        } else if self.nanos >= NANOS_PER_MICRO {
            fmtDecimal(f, (self.nanos / NANOS_PER_MICRO) as uint64, self.nanos % NANOS_PER_MICRO, NANOS_PER_MICRO / 10, prefix, "µs")
        } else {
            fmtDecimal(f, self.nanos as uint64, 0, 1, prefix, "ns")
        }
    }
}

implement Duration {
    public func zero() -> Duration {
        Duration { secs: 0, nanos: 0 }
    }

    public func new(secs: uint64, nanos: uint32) -> Duration {
        let extraSecs = (nanos / NANOS_PER_SEC) as uint64
        let remNanos = nanos % NANOS_PER_SEC
        Duration { secs: secs + extraSecs, nanos: remNanos }
    }

    public func fromSecs(secs: uint64) -> Duration {
        Duration { secs, nanos: 0 }
    }

    public func fromMillis(millis: uint64) -> Duration {
        let secs = millis / MILLIS_PER_SEC
        let subsecNanos = ((millis % MILLIS_PER_SEC) as uint32) * NANOS_PER_MILLI
        Duration { secs, nanos: subsecNanos }
    }

    public func fromMicros(micros: uint64) -> Duration {
        let secs = micros / MICROS_PER_SEC
        let subsecNanos = ((micros % MICROS_PER_SEC) as uint32) * NANOS_PER_MICRO
        Duration { secs, nanos: subsecNanos }
    }

    public func fromNanos(nanos: uint64) -> Duration {
        let nps = NANOS_PER_SEC as uint64
        let secs = nanos / nps
        let subsecNanos = (nanos % nps) as uint32
        Duration { secs, nanos: subsecNanos }
    }

    public func isZero(&self) -> bool {
        self.secs == 0 && self.nanos == 0
    }

    public func asSecs(&self) -> uint64 {
        self.secs
    }

    public func subsecMillis(&self) -> uint32 {
        self.nanos / NANOS_PER_MILLI
    }

    public func subsecMicros(&self) -> uint32 {
        self.nanos / NANOS_PER_MICRO
    }

    public func subsecNanos(&self) -> uint32 {
        self.nanos
    }

    public func asMillis(&self) -> uint128 {
        (self.secs as uint128) * (MILLIS_PER_SEC as uint128) + ((self.nanos / NANOS_PER_MILLI) as uint128)
    }

    public func asMicros(&self) -> uint128 {
        (self.secs as uint128) * (MICROS_PER_SEC as uint128) + ((self.nanos / NANOS_PER_MICRO) as uint128)
    }

    public func asNanos(&self) -> uint128 {
        (self.secs as uint128) * (NANOS_PER_SEC as uint128) + (self.nanos as uint128)
    }

    public func checkedAdd(self, rhs: Duration) -> Option<Duration> {
        var nanos = self.nanos + rhs.nanos
        var carry: uint64 = 0
        if nanos >= NANOS_PER_SEC {
            nanos -= NANOS_PER_SEC
            carry = 1
        }
        let maxU64: uint64 = 18446744073709551615
        if rhs.secs > maxU64 - self.secs {
            return Option.None
        }
        let sum = self.secs + rhs.secs
        if carry > maxU64 - sum {
            return Option.None
        }
        Option.Some(Duration { secs: sum + carry, nanos })
    }

    public func checkedSub(self, rhs: Duration) -> Option<Duration> {
        if self.secs < rhs.secs {
            return Option.None
        }
        if self.nanos >= rhs.nanos {
            Option.Some(Duration { secs: self.secs - rhs.secs, nanos: self.nanos - rhs.nanos })
        } else if self.secs > rhs.secs {
            Option.Some(Duration {
                secs: self.secs - rhs.secs - 1,
                nanos: self.nanos + NANOS_PER_SEC - rhs.nanos
            })
        } else {
            Option.None
        }
    }

    public func saturatingAdd(self, rhs: Duration) -> Duration {
        match self.checkedAdd(rhs) {
            Option.Some(d) => d
            Option.None => Duration { secs: 18446744073709551615, nanos: NANOS_PER_SEC - 1 }
        }
    }

    public func saturatingSub(self, rhs: Duration) -> Duration {
        match self.checkedSub(rhs) {
            Option.Some(d) => d
            Option.None => Duration.zero()
        }
    }
}
