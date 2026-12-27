// `Display`, `Debug`, `LowerExp` and `UpperExp` for `float64`, `float32`,
// `float16` and `bfloat16` (Rust's `fmt/float.rs` and `num/flt2dec`).
//
// Both of Rust's modes, and exact as Rust's are:
//
// - Shortest (no precision): the fewest digits that read back as the same
//   value, closest to it, found with Ryū (Ulf Adams, PLDI 2018; tables in
//   `ryu_tables.vs`). Rust uses Grisu with a Dragon4 fallback; the digits
//   are the same. The half formats try 1, 2, 3, ... exact digits until
//   they read back (at most 5 for `float16`, 4 for `bfloat16`).
// - Exact (`{:.N}`, `{:.Ne}`): the value's exact decimal expansion, from
//   big-integer arithmetic, rounded half to even.

package fmt

import { fromRawParts } from "core/slice"
import { fromUtf8Unchecked } from "core/str"
import { transmute } from "core/intrinsics"

/// A float's decimal digits and where the point goes: the value is
/// `0.d1d2…dk × 10^point`.
struct Decimal {
    digits: [uint8; 17]
    len: uint
    point: int32
}

/// The most bytes a formatted float takes here: a `float64`'s 309 integer
/// digits, the point, and up to 1100 digits after it.
const BUF_LEN: uint = 1500

/// Text being built.
struct Buf {
    data: [uint8; 1500]
    len: uint
}

implement Buf {
    func new() -> Buf {
        Buf { data: [0; 1500], len: 0 }
    }

    func push(&mut self, b: uint8) {
        if self.len < BUF_LEN {
            self.data[self.len] = b
            self.len += 1
        }
    }

    func zeros(&mut self, n: uint) {
        var i: uint = 0
        while i < n {
            self.push(48)
            i += 1
        }
    }

    /// Adds one to the decimal number in `data[start..len]`, skipping the
    /// point; a carry out of the first digit puts a `1` in front.
    func increment(&mut self, start: uint) {
        var i = self.len
        while i > start {
            i -= 1
            let c = self.data[i]
            if c == 46 {
                continue
            }
            if c == 57 {
                self.data[i] = 48
            } else {
                self.data[i] = c + 1
                return
            }
        }
        // All nines: shift right and lead with `1`.
        if self.len < BUF_LEN {
            self.len += 1
        }
        var j = self.len - 1
        while j > start {
            self.data[j] = self.data[j - 1]
            j -= 1
        }
        self.data[start] = 49
    }

    func asStr(&self) -> &string {
        unsafe { fromUtf8Unchecked(fromRawParts(self.data.asPtr(), self.len)) }
    }
}

// ---- Ryū: shortest digits ----

func pow5bits(e: int32) -> int32 {
    (((e as uint32) * 1217359) >> 19) as int32 + 1
}

func log10Pow2(e: int32) -> uint32 {
    ((e as uint32) * 78913) >> 18
}

func log10Pow5(e: int32) -> uint32 {
    ((e as uint32) * 732923) >> 20
}

func pow5Factor64(v: uint64) -> uint32 {
    var x = v
    var count: uint32 = 0
    loop {
        if x % 5 != 0 {
            return count
        }
        x = x / 5
        count += 1
    }
}

func pow5Factor32(v: uint32) -> uint32 {
    var x = v
    var count: uint32 = 0
    loop {
        if x % 5 != 0 {
            return count
        }
        x = x / 5
        count += 1
    }
}

/// `(m × (hi·2^64 + lo)) >> j`, for `j >= 64`.
func mulShift64(m: uint64, lo: uint64, hi: uint64, j: int32) -> uint64 {
    let b0 = (m as uint128) * (lo as uint128)
    let b2 = (m as uint128) * (hi as uint128)
    (((b0 >> 64) + b2) >> ((j - 64) as uint32)) as uint64
}

/// `(m × factor) >> shift`, for `shift > 32`.
func mulShift32(m: uint32, factor: uint64, shift: int32) -> uint32 {
    let bits0 = (m as uint64) * (factor & 0xFFFFFFFF)
    let bits1 = (m as uint64) * (factor >> 32)
    (((bits0 >> 32) + bits1) >> ((shift - 32) as uint32)) as uint32
}

/// The shortest decimal `output × 10^exp` that reads back as the `float64`
/// with these fields (Ryū's `d2d`).
func d2d(ieeeMantissa: uint64, ieeeExponent: uint32) -> (uint64, int32) {
    var e2: int32 = 0
    var m2: uint64 = 0
    if ieeeExponent == 0 {
        e2 = 1 - 1023 - 52 - 2
        m2 = ieeeMantissa
    } else {
        e2 = (ieeeExponent as int32) - 1023 - 52 - 2
        m2 = ((1 as uint64) << 52) | ieeeMantissa
    }
    let acceptBounds = (m2 & 1) == 0
    let mv = 4 * m2
    let mmShift: uint64 = if ieeeMantissa != 0 || ieeeExponent <= 1 { 1 } else { 0 }

    var vr: uint64 = 0
    var vp: uint64 = 0
    var vm: uint64 = 0
    var e10: int32 = 0
    var vmIsTrailingZeros = false
    var vrIsTrailingZeros = false
    if e2 >= 0 {
        let q = log10Pow2(e2) - (if e2 > 3 { 1 } else { 0 })
        e10 = q as int32
        let k = 125 + pow5bits(q as int32) - 1
        let i = -e2 + (q as int32) + k
        let lo = DOUBLE_POW5_INV_SPLIT[2 * (q as uint)]
        let hi = DOUBLE_POW5_INV_SPLIT[2 * (q as uint) + 1]
        vr = mulShift64(4 * m2, lo, hi, i)
        vp = mulShift64(4 * m2 + 2, lo, hi, i)
        vm = mulShift64(4 * m2 - 1 - mmShift, lo, hi, i)
        if q <= 21 {
            if mv % 5 == 0 {
                vrIsTrailingZeros = pow5Factor64(mv) >= q
            } else if acceptBounds {
                vmIsTrailingZeros = pow5Factor64(mv - 1 - mmShift) >= q
            } else if pow5Factor64(mv + 2) >= q {
                vp -= 1
            }
        }
    } else {
        let q = log10Pow5(-e2) - (if -e2 > 1 { 1 } else { 0 })
        e10 = (q as int32) + e2
        let i = -e2 - (q as int32)
        let k = pow5bits(i) - 125
        let j = (q as int32) - k
        let lo = DOUBLE_POW5_SPLIT[2 * (i as uint)]
        let hi = DOUBLE_POW5_SPLIT[2 * (i as uint) + 1]
        vr = mulShift64(4 * m2, lo, hi, j)
        vp = mulShift64(4 * m2 + 2, lo, hi, j)
        vm = mulShift64(4 * m2 - 1 - mmShift, lo, hi, j)
        if q <= 1 {
            vrIsTrailingZeros = true
            if acceptBounds {
                vmIsTrailingZeros = mmShift == 1
            } else {
                vp -= 1
            }
        } else if q < 63 {
            vrIsTrailingZeros = (mv & (((1 as uint64) << q) - 1)) == 0
        }
    }

    var removed: int32 = 0
    var lastRemovedDigit: uint64 = 0
    var output: uint64 = 0
    if vmIsTrailingZeros || vrIsTrailingZeros {
        while vp / 10 > vm / 10 {
            vmIsTrailingZeros = vmIsTrailingZeros && vm % 10 == 0
            vrIsTrailingZeros = vrIsTrailingZeros && lastRemovedDigit == 0
            lastRemovedDigit = vr % 10
            vr = vr / 10
            vp = vp / 10
            vm = vm / 10
            removed += 1
        }
        if vmIsTrailingZeros {
            while vm % 10 == 0 {
                vrIsTrailingZeros = vrIsTrailingZeros && lastRemovedDigit == 0
                lastRemovedDigit = vr % 10
                vr = vr / 10
                vp = vp / 10
                vm = vm / 10
                removed += 1
            }
        }
        if vrIsTrailingZeros && lastRemovedDigit == 5 && vr % 2 == 0 {
            // Round half to even.
            lastRemovedDigit = 4
        }
        let up = (vr == vm && (!acceptBounds || !vmIsTrailingZeros)) || lastRemovedDigit >= 5
        output = vr + (if up { 1 } else { 0 })
    } else {
        var roundUp = false
        if vp / 100 > vm / 100 {
            roundUp = vr % 100 >= 50
            vr = vr / 100
            vp = vp / 100
            vm = vm / 100
            removed += 2
        }
        while vp / 10 > vm / 10 {
            roundUp = vr % 10 >= 5
            vr = vr / 10
            vp = vp / 10
            vm = vm / 10
            removed += 1
        }
        output = vr + (if vr == vm || roundUp { 1 } else { 0 })
    }
    (output, e10 + removed)
}

/// The shortest decimal `output × 10^exp` that reads back as the `float32`
/// with these fields (Ryū's `f2d`).
func f2d(ieeeMantissa: uint32, ieeeExponent: uint32) -> (uint32, int32) {
    var e2: int32 = 0
    var m2: uint32 = 0
    if ieeeExponent == 0 {
        e2 = 1 - 127 - 23 - 2
        m2 = ieeeMantissa
    } else {
        e2 = (ieeeExponent as int32) - 127 - 23 - 2
        m2 = ((1 as uint32) << 23) | ieeeMantissa
    }
    let acceptBounds = (m2 & 1) == 0
    let mv = 4 * m2
    let mp = 4 * m2 + 2
    let mmShift: uint32 = if ieeeMantissa != 0 || ieeeExponent <= 1 { 1 } else { 0 }
    let mm = 4 * m2 - 1 - mmShift

    var vr: uint32 = 0
    var vp: uint32 = 0
    var vm: uint32 = 0
    var e10: int32 = 0
    var vmIsTrailingZeros = false
    var vrIsTrailingZeros = false
    var lastRemovedDigit: uint32 = 0
    if e2 >= 0 {
        let q = log10Pow2(e2)
        e10 = q as int32
        let k = 59 + pow5bits(q as int32) - 1
        let i = -e2 + (q as int32) + k
        let f = FLOAT_POW5_INV_SPLIT[q as uint]
        vr = mulShift32(mv, f, i)
        vp = mulShift32(mp, f, i)
        vm = mulShift32(mm, f, i)
        if q != 0 && (vp - 1) / 10 <= vm / 10 {
            // One removed digit is needed even if the loop below won't run.
            let l = 59 + pow5bits((q - 1) as int32) - 1
            lastRemovedDigit = mulShift32(mv, FLOAT_POW5_INV_SPLIT[(q - 1) as uint], -e2 + (q as int32) - 1 + l) % 10
        }
        if q <= 9 {
            if mv % 5 == 0 {
                vrIsTrailingZeros = pow5Factor32(mv) >= q
            } else if acceptBounds {
                vmIsTrailingZeros = pow5Factor32(mm) >= q
            } else if pow5Factor32(mp) >= q {
                vp -= 1
            }
        }
    } else {
        let q = log10Pow5(-e2)
        e10 = (q as int32) + e2
        let i = -e2 - (q as int32)
        let k = pow5bits(i) - 61
        var j = (q as int32) - k
        let f = FLOAT_POW5_SPLIT[i as uint]
        vr = mulShift32(mv, f, j)
        vp = mulShift32(mp, f, j)
        vm = mulShift32(mm, f, j)
        if q != 0 && (vp - 1) / 10 <= vm / 10 {
            j = (q as int32) - 1 - (pow5bits(i + 1) - 61)
            lastRemovedDigit = mulShift32(mv, FLOAT_POW5_SPLIT[(i + 1) as uint], j) % 10
        }
        if q <= 1 {
            vrIsTrailingZeros = true
            if acceptBounds {
                vmIsTrailingZeros = mmShift == 1
            } else {
                vp -= 1
            }
        } else if q < 31 {
            vrIsTrailingZeros = (mv & (((1 as uint32) << (q - 1)) - 1)) == 0
        }
    }

    var removed: int32 = 0
    var output: uint32 = 0
    if vmIsTrailingZeros || vrIsTrailingZeros {
        while vp / 10 > vm / 10 {
            vmIsTrailingZeros = vmIsTrailingZeros && vm % 10 == 0
            vrIsTrailingZeros = vrIsTrailingZeros && lastRemovedDigit == 0
            lastRemovedDigit = vr % 10
            vr = vr / 10
            vp = vp / 10
            vm = vm / 10
            removed += 1
        }
        if vmIsTrailingZeros {
            while vm % 10 == 0 {
                vrIsTrailingZeros = vrIsTrailingZeros && lastRemovedDigit == 0
                lastRemovedDigit = vr % 10
                vr = vr / 10
                vp = vp / 10
                vm = vm / 10
                removed += 1
            }
        }
        if vrIsTrailingZeros && lastRemovedDigit == 5 && vr % 2 == 0 {
            lastRemovedDigit = 4
        }
        let up = (vr == vm && (!acceptBounds || !vmIsTrailingZeros)) || lastRemovedDigit >= 5
        output = vr + (if up { 1 } else { 0 })
    } else {
        while vp / 10 > vm / 10 {
            lastRemovedDigit = vr % 10
            vr = vr / 10
            vp = vp / 10
            vm = vm / 10
            removed += 1
        }
        output = vr + (if vr == vm || lastRemovedDigit >= 5 { 1 } else { 0 })
    }
    (output, e10 + removed)
}

/// The shortest digits of `a > 0` that read back as `a` in `format`.
func shortest(a: float64, fmt: Format) -> Decimal {
    let isF32 = match fmt {
        Format.F16 | Format.Bf16 => return shortestHalf(a, fmt)
        Format.F32 => true
        Format.F64 => false
    }
    var m: uint64 = 0
    var e: int32 = 0
    if isF32 {
        let bits = unsafe { transmute<float32, uint32>(a as float32) }
        let (o, x) = f2d(bits & 0x7FFFFF, (bits >> 23) & 0xFF)
        m = o as uint64
        e = x
    } else {
        let bits = unsafe { transmute<float64, uint64>(a) }
        let (o, x) = d2d(bits & 0xFFFFFFFFFFFFF, ((bits >> 52) & 0x7FF) as uint32)
        m = o
        e = x
    }
    var tmp: [uint8; 20] = [0; 20]
    var n: uint = 0
    while m > 0 {
        tmp[n] = (48 + m % 10) as uint8
        m = m / 10
        n += 1
    }
    var d = Decimal { digits: [0; 17], len: 0, point: (n as int32) + e }
    while n > 0 {
        n -= 1
        d.digits[d.len] = tmp[n]
        d.len += 1
    }
    while d.len > 1 && d.digits[d.len - 1] == 48 {
        d.len -= 1
    }
    d
}

/// Which fmt a float is printed as: its shortest digits are the fewest
/// that read back as the same value in that format.
enum Format {
    F64
    F32
    F16
    Bf16
}

/// The shortest digits of a `float16` or `bfloat16` `a > 0` (held exactly
/// in `a`): the first count of exact, rounded significant digits that reads
/// back as `a`. The closest such decimal, as Rust's.
func shortestHalf(a: float64, fmt: Format) -> Decimal {
    var p: uint = 0
    loop {
        var buf = Buf.new()
        expDigits(a, p, false, &mut buf)
        // `buf` is `d[.ddd]e[-]x`: the digits, then the exponent.
        var d = Decimal { digits: [0; 17], len: 0, point: 0 }
        var m: uint64 = 0
        var i: uint = 0
        while buf.data[i] != 101 {
            if buf.data[i] != 46 {
                d.digits[d.len] = buf.data[i]
                d.len += 1
                m = m * 10 + ((buf.data[i] - 48) as uint64)
            }
            i += 1
        }
        i += 1
        let negExp = buf.data[i] == 45
        if negExp {
            i += 1
        }
        var exp: int32 = 0
        while i < buf.len {
            exp = exp * 10 + ((buf.data[i] - 48) as int32)
            i += 1
        }
        if negExp {
            exp = -exp
        }
        // `m × 10^(exp - p)` in `float64`. Its rounding error (none up to
        // 10^22, a few ulps past it) is far below a half format's ulp, and a
        // decimal this short is never that close to a halfway point
        // without being on it.
        var scale: float64 = 1.0
        var k = exp - (p as int32)
        let down = k < 0
        if down {
            k = -k
        }
        while k > 0 {
            scale = scale * 10.0
            k -= 1
        }
        let v = if down { (m as float64) / scale } else { (m as float64) * scale }
        let back = match fmt {
            Format.Bf16 => (v as bfloat16) as float64
            _ => (v as float16) as float64
        }
        if back == a {
            d.point = exp + 1
            while d.len > 1 && d.digits[d.len - 1] == 48 {
                d.len -= 1
            }
            return d
        }
        p += 1
    }
}

// ---- Exact digits ----

/// A non-negative integer of up to 1280 bits, least significant limb first.
struct Big {
    limbs: [uint32; 40]
}

implement Big {
    func fromU64(v: uint64) -> Big {
        var b = Big { limbs: [0; 40] }
        b.limbs[0] = v as uint32
        b.limbs[1] = (v >> 32) as uint32
        b
    }

    func isZero(&self) -> bool {
        var i: uint = 0
        while i < 40 {
            if self.limbs[i] != 0 {
                return false
            }
            i += 1
        }
        true
    }

    /// `self <<= n`.
    func shl(&mut self, n: uint32) {
        let words = (n / 32) as uint
        let bits = n % 32
        var i: uint = 40
        while i > 0 {
            i -= 1
            var v: uint32 = 0
            if i >= words {
                v = self.limbs[i - words] << bits
                if bits > 0 && i > words {
                    v = v | (self.limbs[i - words - 1] >> (32 - bits))
                }
            }
            self.limbs[i] = v
        }
    }

    /// `self *= x`.
    func mulSmall(&mut self, x: uint32) {
        var carry: uint64 = 0
        var i: uint = 0
        while i < 40 {
            let v = (self.limbs[i] as uint64) * (x as uint64) + carry
            self.limbs[i] = v as uint32
            carry = v >> 32
            i += 1
        }
    }

    /// `self /= d`, returning the remainder.
    func divRemSmall(&mut self, d: uint32) -> uint32 {
        var rem: uint64 = 0
        var i: uint = 40
        while i > 0 {
            i -= 1
            let v = (rem << 32) | (self.limbs[i] as uint64)
            self.limbs[i] = (v / (d as uint64)) as uint32
            rem = v % (d as uint64)
        }
        rem as uint32
    }

    /// Removes and returns the bits at and above bit `k` (a few bits:
    /// `self < 16 × 2^k`).
    func takeAbove(&mut self, k: uint32) -> uint32 {
        let w = (k / 32) as uint
        let b = k % 32
        var top = self.limbs[w] >> b
        if b > 0 && w + 1 < 40 {
            top = top | (self.limbs[w + 1] << (32 - b))
        }
        self.limbs[w] = if b == 0 { 0 } else { self.limbs[w] & (((1 as uint32) << b) - 1) }
        if w + 1 < 40 {
            self.limbs[w + 1] = 0
        }
        top
    }
}

/// The exact decimal digits of a finite float `m × 2^e`, most significant
/// first: the integer part's, then the fraction's.
struct Exact {
    int: [uint8; 320]
    intLen: uint
    pos: uint
    frac: Big
    /// The fraction is `frac / 2^k`.
    k: uint32
}

implement Exact {
    func new(a: float64) -> Exact {
        let bits = unsafe { transmute<float64, uint64>(a) }
        let be = ((bits >> 52) & 0x7FF) as int32
        var m = bits & 0xFFFFFFFFFFFFF
        var e: int32 = -1074
        if be != 0 {
            m = m | ((1 as uint64) << 52)
            e = be - 1075
        }
        while m != 0 && m & 1 == 0 {
            m = m >> 1
            e += 1
        }
        var x = Exact { int: [0; 320], intLen: 0, pos: 0, frac: Big.fromU64(0), k: 0 }
        var int = Big.fromU64(0)
        if e >= 0 {
            int = Big.fromU64(m)
            int.shl(e as uint32)
        } else {
            let k = (-e) as uint32
            x.k = k
            if k < 64 {
                int = Big.fromU64(m >> k)
                x.frac = Big.fromU64(m & (((1 as uint64) << k) - 1))
            } else {
                x.frac = Big.fromU64(m)
            }
        }
        // The integer part's digits, nine at a time from the bottom.
        var rev: [uint8; 320] = [0; 320]
        var n: uint = 0
        while !int.isZero() {
            var chunk = int.divRemSmall(1000000000)
            var j = 0
            while j < 9 {
                rev[n] = (48 + chunk % 10) as uint8
                chunk = chunk / 10
                n += 1
                j += 1
            }
        }
        while n > 0 && rev[n - 1] == 48 {
            n -= 1
        }
        while x.intLen < n {
            x.int[x.intLen] = rev[n - 1 - x.intLen]
            x.intLen += 1
        }
        x
    }

    /// The next digit (`0`–`9`).
    func next(&mut self) -> uint8 {
        if self.pos < self.intLen {
            self.pos += 1
            return self.int[self.pos - 1] - 48
        }
        if self.k == 0 {
            return 0
        }
        self.frac.mulSmall(10)
        self.frac.takeAbove(self.k) as uint8
    }

    /// Whether every digit after the ones taken is zero.
    func restIsZero(&self) -> bool {
        var i = self.pos
        while i < self.intLen {
            if self.int[i] != 48 {
                return false
            }
            i += 1
        }
        self.frac.isZero()
    }

    /// Whether the digits not yet taken, after `next`'s, round the last one
    /// up (half to even).
    func roundsUp(&mut self, last: uint8) -> bool {
        let d = self.next()
        d > 5 || (d == 5 && (!self.restIsZero() || last % 2 == 1))
    }
}

/// `a ≥ 0` with exactly `p` digits after the point, rounded half to even.
func fixedDigits(a: float64, p: uint, buf: &mut Buf) {
    let start = buf.len
    var x = Exact.new(a)
    var last: uint8 = 0
    if x.intLen == 0 {
        buf.push(48)
    }
    while x.pos < x.intLen {
        last = x.next()
        buf.push(48 + last)
    }
    if p > 0 {
        buf.push(46)
        var i: uint = 0
        while i < p {
            last = x.next()
            buf.push(48 + last)
            i += 1
        }
    }
    if x.roundsUp(last) {
        buf.increment(start)
    }
}

/// `a > 0` as `d.ddd` with `p` digits after the point and `e±x`, rounded
/// half to even.
func expDigits(a: float64, p: uint, upper: bool, buf: &mut Buf) {
    var x = Exact.new(a)
    // The first digit's power of ten, then the first non-zero digit.
    var exp = (x.intLen as int32) - 1
    var first = x.next()
    while first == 0 {
        first = x.next()
        exp -= 1
    }
    let start = buf.len
    buf.push(48 + first)
    var last = first
    if p > 0 {
        buf.push(46)
        var i: uint = 0
        while i < p {
            last = x.next()
            buf.push(48 + last)
            i += 1
        }
    }
    if x.roundsUp(last) {
        let before = buf.len
        buf.increment(start)
        if buf.len > before {
            // `9.99` became `10.00`: write `1.00`, a power of ten up.
            buf.len -= 1
            if p > 0 {
                buf.data[start + 1] = 46
                buf.data[start + 2] = 48
            }
            exp += 1
        }
    }
    pushExponent(exp, upper, buf)
}

func pushExponent(exp: int32, upper: bool, buf: &mut Buf) {
    buf.push(if upper { 69 } else { 101 })
    var e = exp
    if e < 0 {
        buf.push(45)
        e = -e
    }
    var tmp: [uint8; 4] = [0; 4]
    var n: uint = 0
    loop {
        tmp[n] = (48 + e % 10) as uint8
        n += 1
        e = e / 10
        if e == 0 {
            break
        }
    }
    while n > 0 {
        n -= 1
        buf.push(tmp[n])
    }
}

/// `d` in positional form; `debug` adds `.0` to whole numbers.
func writeDigits(d: &Decimal, debug: bool, buf: &mut Buf) {
    let k = d.len as int32
    if d.point <= 0 {
        buf.push(48)
        buf.push(46)
        buf.zeros((-d.point) as uint)
        var i: uint = 0
        while i < d.len {
            buf.push(d.digits[i])
            i += 1
        }
    } else if d.point >= k {
        var i: uint = 0
        while i < d.len {
            buf.push(d.digits[i])
            i += 1
        }
        buf.zeros((d.point - k) as uint)
        if debug {
            buf.push(46)
            buf.push(48)
        }
    } else {
        var i: uint = 0
        while i < d.len {
            if i == d.point as uint {
                buf.push(46)
            }
            buf.push(d.digits[i])
            i += 1
        }
    }
}

/// `d` as `d.ddde±x` (Rust's `{:e}`, and `{:?}` for very large or small).
func writeExp(d: &Decimal, upper: bool, buf: &mut Buf) {
    buf.push(d.digits[0])
    if d.len > 1 {
        buf.push(46)
        var i: uint = 1
        while i < d.len {
            buf.push(d.digits[i])
            i += 1
        }
    }
    pushExponent(d.point - 1, upper, buf)
}

/// How a float is written.
enum Style {
    Display
    Debug
    LowerExp
    UpperExp
}

func fmtFloat(x: float64, fmt: Format, style: Style, f: &mut Formatter) -> error<Error> {
    if x != x {
        f.pad("NaN")?
        return
    }
    let bits = unsafe { transmute<float64, uint64>(x) }
    let negative = bits >> 63 == 1
    let a = if negative { -x } else { x }
    // Infinity times zero is NaN.
    if a * 0.0 != 0.0 {
        f.padIntegral(!negative, "", "inf")?
        return
    }
    var buf = Buf.new()
    match style {
        Style.LowerExp | Style.UpperExp => {
            let upper = match style {
                Style.UpperExp => true
                _ => false
            }
            match f.precision {
                Option.Some(p) => {
                    if a == 0.0 {
                        buf.push(48)
                        if p > 0 {
                            buf.push(46)
                            buf.zeros(p)
                        }
                        pushExponent(0, upper, &mut buf)
                    } else {
                        expDigits(a, p, upper, &mut buf)
                    }
                }
                Option.None => {
                    if a == 0.0 {
                        buf.push(48)
                        pushExponent(0, upper, &mut buf)
                    } else {
                        let d = shortest(a, fmt)
                        writeExp(&d, upper, &mut buf)
                    }
                }
            }
        }
        _ => {
            let debug = match style {
                Style.Debug => true
                _ => false
            }
            match f.precision {
                Option.Some(p) => fixedDigits(a, p, &mut buf)
                Option.None => {
                    if a == 0.0 {
                        buf.push(48)
                        if debug {
                            buf.push(46)
                            buf.push(48)
                        }
                    } else {
                        let d = shortest(a, fmt)
                        // `{:?}` switches to exponent form outside 1e-4..1e16.
                        if debug && (d.point > 16 || d.point < -3) {
                            writeExp(&d, false, &mut buf)
                        } else {
                            writeDigits(&d, debug, &mut buf)
                        }
                    }
                }
            }
        }
    }
    f.padIntegral(!negative, "", buf.asStr())?
}

implement Display for float64 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self, Format.F64, Style.Display, f)?
    }
}

implement Debug for float64 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self, Format.F64, Style.Debug, f)?
    }
}

implement LowerExp for float64 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self, Format.F64, Style.LowerExp, f)?
    }
}

implement UpperExp for float64 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self, Format.F64, Style.UpperExp, f)?
    }
}

implement Display for float32 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self as float64, Format.F32, Style.Display, f)?
    }
}

implement Debug for float32 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self as float64, Format.F32, Style.Debug, f)?
    }
}

implement LowerExp for float32 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self as float64, Format.F32, Style.LowerExp, f)?
    }
}

implement UpperExp for float32 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self as float64, Format.F32, Style.UpperExp, f)?
    }
}

implement Display for float16 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self as float64, Format.F16, Style.Display, f)?
    }
}

implement Debug for float16 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self as float64, Format.F16, Style.Debug, f)?
    }
}

implement LowerExp for float16 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self as float64, Format.F16, Style.LowerExp, f)?
    }
}

implement UpperExp for float16 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self as float64, Format.F16, Style.UpperExp, f)?
    }
}

implement Display for bfloat16 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self as float64, Format.Bf16, Style.Display, f)?
    }
}

implement Debug for bfloat16 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self as float64, Format.Bf16, Style.Debug, f)?
    }
}

implement LowerExp for bfloat16 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self as float64, Format.Bf16, Style.LowerExp, f)?
    }
}

implement UpperExp for bfloat16 {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtFloat(*self as float64, Format.Bf16, Style.UpperExp, f)?
    }
}
