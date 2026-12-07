//! `Display`, `Debug`, `LowerExp` and `UpperExp` for `float32` and
//! `float64` (Rust's `fmt/float.rs`).
//!
//! Without a precision, a float prints the fewest digits that read back as
//! the same value, as Rust's do: the digits are found by trying 1, 2, …
//! significant digits and checking each against the value. Rust finds them
//! exactly (Grisu with a Dragon4 fallback); scaling by powers of ten here
//! is exact up to 10^22, so very large or small exponents can differ from
//! Rust in the last digit.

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

/// Text being built, up to 400 bytes (enough for any `float64` in
/// positional form at the default precision).
struct Buf {
    data: [uint8; 400]
    len: uint
}

implement Buf {
    func new() -> Buf {
        Buf { data: [0; 400], len: 0 }
    }

    func push(&mut self, b: uint8) {
        if self.len < 400 {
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

    func asStr(&self) -> &string {
        unsafe { fromUtf8Unchecked(fromRawParts(self.data.asPtr(), self.len)) }
    }
}

/// 10^n, exactly for n up to 22.
func pow10(n: uint32) -> float64 {
    var r = 1.0
    var i: uint32 = 0
    while i < n {
        r = r * 10.0
        i += 1
    }
    r
}

/// `x × 10^k`.
func scale(x: float64, k: int32) -> float64 {
    if k >= 0 { x * pow10(k as uint32) } else { x / pow10((-k) as uint32) }
}

/// The decimal exponent of `a > 0`: `10^e <= a < 10^(e+1)`, give or take one.
func exponent(a: float64) -> int32 {
    var v = a
    var e: int32 = 0
    while v >= 10.0 {
        v = v / 10.0
        e += 1
    }
    while v < 1.0 {
        v = v * 10.0
        e -= 1
    }
    e
}

/// Whether `back` reads as the same float as `a`.
func same(back: float64, a: float64, isF32: bool) -> bool {
    if isF32 { back as float32 == a as float32 } else { back == a }
}

/// The shortest digits of `a > 0` that read back as `a`, trying at most
/// `maxSig` significant digits.
func shortest(a: float64, maxSig: uint32, isF32: bool) -> Decimal {
    var e = exponent(a)
    var sig: uint32 = 1
    var m: uint64 = 0
    while sig <= maxSig {
        var k = (sig as int32) - 1 - e
        m = (scale(a, k) + 0.5) as uint64
        if m as float64 >= pow10(sig) {
            e += 1
            k -= 1
            m = (scale(a, k) + 0.5) as uint64
        } else if (m as float64) < pow10(sig - 1) {
            e -= 1
            k += 1
            m = (scale(a, k) + 0.5) as uint64
        }
        if same(scale(m as float64, -k), a, isF32) {
            break
        }
        sig += 1
    }
    if sig > maxSig {
        sig = maxSig
    }
    var d = Decimal { digits: [0; 17], len: sig as uint, point: e + 1 }
    var i = sig as uint
    while i > 0 {
        i -= 1
        d.digits[i] = (48 + m % 10) as uint8
        m = m / 10
    }
    while d.len > 1 && d.digits[d.len - 1] == 48 {
        d.len -= 1
    }
    d
}

/// The digits of `a`, rounded to `p` places after the point (ties to even).
func fixedDigits(a: float64, p: uint32, buf: &mut Buf) {
    let scaled = scale(a, p as int32)
    if scaled < 18000000000000000000.0 {
        // Ties round to even, as Rust's do: `{:.0}` of 2.5 is 2.
        var m = scaled as uint64
        let frac = scaled - m as float64
        if frac > 0.5 || (frac == 0.5 && m % 2 == 1) {
            m += 1
        }
        var tmp: [uint8; 20] = [0; 20]
        var n: uint = 0
        loop {
            tmp[n] = (48 + m % 10) as uint8
            n += 1
            m = m / 10
            if m == 0 {
                break
            }
        }
        // At least one digit before the point.
        while n < (p as uint) + 1 {
            tmp[n] = 48
            n += 1
        }
        var i = n
        while i > 0 {
            i -= 1
            buf.push(tmp[i])
            if i == (p as uint) && p > 0 {
                buf.push(46)
            }
        }
    } else {
        // Too large for exact rounding here: the shortest digits, padded.
        let d = shortest(a, 17, false)
        writeDigits(&d, false, buf)
        if p > 0 {
            buf.push(46)
            buf.zeros(p as uint)
        }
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
    buf.push(if upper { 69 } else { 101 })
    var e = d.point - 1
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

/// How a float is written.
enum Style {
    Display
    Debug
    LowerExp
    UpperExp
}

func fmtFloat(x: float64, isF32: bool, style: Style, f: &mut Formatter) -> Result {
    if x != x {
        return f.pad("NaN")
    }
    let bits = unsafe { transmute<float64, uint64>(x) }
    let negative = bits >> 63 == 1
    let a = if negative { -x } else { x }
    // Infinity times zero is NaN.
    if a * 0.0 != 0.0 {
        return f.padIntegral(!negative, "", "inf")
    }
    let maxSig: uint32 = if isF32 { 9 } else { 17 }
    var buf = Buf.new()
    match style {
        Style.LowerExp | Style.UpperExp => {
            let upper = match style {
                Style.UpperExp => true
                _ => false
            }
            if a == 0.0 {
                buf.push(48)
                buf.push(if upper { 69 } else { 101 })
                buf.push(48)
            } else {
                let d = shortest(a, maxSig, isF32)
                writeExp(&d, upper, &mut buf)
            }
        }
        _ => {
            let debug = match style {
                Style.Debug => true
                _ => false
            }
            match f.precision {
                Option.Some(p) => fixedDigits(a, p as uint32, &mut buf)
                Option.None => {
                    if a == 0.0 {
                        buf.push(48)
                        if debug {
                            buf.push(46)
                            buf.push(48)
                        }
                    } else {
                        let d = shortest(a, maxSig, isF32)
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
    f.padIntegral(!negative, "", buf.asStr())
}

implement Display for float64 {
    func fmt(&self, f: &mut Formatter) -> Result {
        fmtFloat(*self, false, Style.Display, f)
    }
}

implement Debug for float64 {
    func fmt(&self, f: &mut Formatter) -> Result {
        fmtFloat(*self, false, Style.Debug, f)
    }
}

implement LowerExp for float64 {
    func fmt(&self, f: &mut Formatter) -> Result {
        fmtFloat(*self, false, Style.LowerExp, f)
    }
}

implement UpperExp for float64 {
    func fmt(&self, f: &mut Formatter) -> Result {
        fmtFloat(*self, false, Style.UpperExp, f)
    }
}

implement Display for float32 {
    func fmt(&self, f: &mut Formatter) -> Result {
        fmtFloat(*self as float64, true, Style.Display, f)
    }
}

implement Debug for float32 {
    func fmt(&self, f: &mut Formatter) -> Result {
        fmtFloat(*self as float64, true, Style.Debug, f)
    }
}

implement LowerExp for float32 {
    func fmt(&self, f: &mut Formatter) -> Result {
        fmtFloat(*self as float64, true, Style.LowerExp, f)
    }
}

implement UpperExp for float32 {
    func fmt(&self, f: &mut Formatter) -> Result {
        fmtFloat(*self as float64, true, Style.UpperExp, f)
    }
}
