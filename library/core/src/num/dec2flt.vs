// Parsing floats from strings (Rust's `num/dec2flt`): `FromStr` for
// `float32` and `float64`, and `ParseFloatError`.
//
// The result is the float nearest the decimal, ties to even, for every
// input. Short decimals take Clinger's fast path: an exact integer times an
// exact power of ten, rounded once. The rest take the simple decimal
// conversion (Nigel Tao; Go's `strconv` and Rust's `dec2flt` fall back to
// it): the decimal's digits, kept exactly up to 800 of them, are halved or
// doubled into `[0.5, 1)`, then the mantissa bits are read off and rounded.

package num

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { Error } from "core/error"
import { FromStr } from "core/str"
import { Option } from "core/option"
import { Result } from "core/result"

/// Why parsing a float failed.
enum FloatErrorKind {
    Empty
    Invalid
}

implement Copy for FloatErrorKind {}

implement Clone for FloatErrorKind {
    func clone(&self) -> FloatErrorKind { *self }
}

/// The error from parsing a float (`"x".parse<float64>()`).
public struct ParseFloatError {
    kind: FloatErrorKind
}

implement Clone for ParseFloatError {
    func clone(&self) -> ParseFloatError { ParseFloatError { kind: self.kind } }
}

implement PartialEq for ParseFloatError {
    func eq(&self, other: &ParseFloatError) -> bool {
        match (self.kind, other.kind) {
            (FloatErrorKind.Empty, FloatErrorKind.Empty) => true
            (FloatErrorKind.Invalid, FloatErrorKind.Invalid) => true
            _ => false
        }
    }
}

implement Eq for ParseFloatError {}

implement Debug for ParseFloatError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr(match self.kind {
            FloatErrorKind.Empty => "ParseFloatError { kind: Empty }"
            FloatErrorKind.Invalid => "ParseFloatError { kind: Invalid }"
        })
    }
}

implement Display for ParseFloatError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr(match self.kind {
            FloatErrorKind.Empty => "cannot parse float from empty string"
            FloatErrorKind.Invalid => "invalid float literal"
        })
    }
}

implement Error for ParseFloatError {}

/// The most digits kept exactly; past them, only whether any is non-zero.
const MAX_DIGITS: int32 = 800

/// The most bits shifted at once: `9 << 60` fits in 64 bits.
const MAX_SHIFT: uint32 = 60

/// A decimal `0.d[0]d[1]… × 10^dp`, its digits as values `0`–`9`, with no
/// trailing zeros.
struct Decimal {
    d: [uint8; 800]
    nd: int32
    dp: int32
    /// Digits past the 800 kept were dropped, and some weren't zero.
    trunc: bool
}

implement Decimal {
    func trim(&mut self) {
        while self.nd > 0 && self.d[(self.nd - 1) as uint] == 0 {
            self.nd -= 1
        }
        if self.nd == 0 {
            self.dp = 0
        }
    }

    /// `self /= 2^k`, for `k <= MAX_SHIFT`.
    func rightShift(&mut self, k: uint32) {
        var r: int32 = 0
        var w: int32 = 0
        var n: uint64 = 0
        // Enough leading digits for the first output digit.
        while n >> k == 0 {
            if r >= self.nd {
                if n == 0 {
                    self.nd = 0
                    return
                }
                while n >> k == 0 {
                    n = n * 10
                    r += 1
                }
                break
            }
            n = n * 10 + self.d[r as uint] as uint64
            r += 1
        }
        self.dp -= r - 1
        let mask = ((1 as uint64) << k) - 1
        while r < self.nd {
            let c = self.d[r as uint] as uint64
            self.d[w as uint] = (n >> k) as uint8
            w += 1
            n = (n & mask) * 10 + c
            r += 1
        }
        while n > 0 {
            let dig = n >> k
            n = n & mask
            if w < MAX_DIGITS {
                self.d[w as uint] = dig as uint8
                w += 1
            } else if dig > 0 {
                self.trunc = true
            }
            n = n * 10
        }
        self.nd = w
        self.trim()
    }

    /// Whether the leading digits are less than the decimal `cutoff`.
    func prefixIsLessThan(&self, cutoff: &string) -> bool {
        let s = cutoff.asBytes()
        var i: uint = 0
        while i < s.len() {
            if (i as int32) >= self.nd {
                return true
            }
            let c = s[i] - 48
            if self.d[i] != c {
                return self.d[i] < c
            }
            i += 1
        }
        false
    }

    /// `self *= 2^k`, for `k <= MAX_SHIFT`.
    func leftShift(&mut self, k: uint32) {
        var delta = LEFT_SHIFT_DIGITS[k as uint] as int32
        if self.prefixIsLessThan(LEFT_SHIFT_CUTOFF[k as uint]) {
            delta -= 1
        }
        var r = self.nd
        var w = self.nd + delta
        var n: uint64 = 0
        while r > 0 {
            r -= 1
            n += (self.d[r as uint] as uint64) << k
            let quo = n / 10
            let rem = n - 10 * quo
            w -= 1
            if w < MAX_DIGITS {
                self.d[w as uint] = rem as uint8
            } else if rem != 0 {
                self.trunc = true
            }
            n = quo
        }
        while n > 0 {
            let quo = n / 10
            let rem = n - 10 * quo
            w -= 1
            if w < MAX_DIGITS {
                self.d[w as uint] = rem as uint8
            } else if rem != 0 {
                self.trunc = true
            }
            n = quo
        }
        self.nd += delta
        if self.nd > MAX_DIGITS {
            self.nd = MAX_DIGITS
        }
        self.dp += delta
        self.trim()
    }

    /// `self *= 2^k` (or `/= 2^-k`).
    func shift(&mut self, k: int32) {
        if self.nd == 0 {
            return
        }
        var s = k
        while s > (MAX_SHIFT as int32) {
            self.leftShift(MAX_SHIFT)
            s -= MAX_SHIFT as int32
        }
        while s < -(MAX_SHIFT as int32) {
            self.rightShift(MAX_SHIFT)
            s += MAX_SHIFT as int32
        }
        if s > 0 {
            self.leftShift(s as uint32)
        } else if s < 0 {
            self.rightShift((-s) as uint32)
        }
    }

    /// Whether cutting the digits at `nd` rounds up (half to even).
    func shouldRoundUp(&self, nd: int32) -> bool {
        if nd < 0 || nd >= self.nd {
            return false
        }
        let c = self.d[nd as uint]
        if c == 5 && nd + 1 == self.nd {
            // Exactly half, unless digits were dropped.
            if self.trunc {
                return true
            }
            return nd > 0 && self.d[(nd - 1) as uint] % 2 == 1
        }
        c >= 5
    }

    /// The integer part, rounded half to even.
    func roundedInteger(&self) -> uint64 {
        if self.dp > 20 {
            return 0xFFFFFFFFFFFFFFFF
        }
        var i: int32 = 0
        var n: uint64 = 0
        while i < self.dp && i < self.nd {
            n = n * 10 + self.d[i as uint] as uint64
            i += 1
        }
        while i < self.dp {
            n = n * 10
            i += 1
        }
        if self.shouldRoundUp(self.dp) {
            n += 1
        }
        n
    }

    /// The bits of the float nearest `self`, with `mbits` mantissa bits,
    /// `ebits` exponent bits and exponent bias `bias` (`-1023` for
    /// `float64`).
    func floatBits(&mut self, mbits: uint32, ebits: uint32, bias: int32) -> uint64 {
        let infExp = ((1 as int32) << ebits) - 1
        if self.nd == 0 || self.dp < -330 {
            return 0
        }
        if self.dp > 310 {
            return (infExp as uint64) << mbits
        }
        // Halve or double into [0.5, 1).
        var exp: int32 = 0
        while self.dp > 0 {
            let n = if self.dp < 9 { POWERS[self.dp as uint] } else { 27 }
            self.shift(-n)
            exp += n
        }
        while self.dp < 0 || (self.dp == 0 && self.d[0] < 5) {
            let n = if -self.dp < 9 { POWERS[(-self.dp) as uint] } else { 27 }
            self.shift(n)
            exp -= n
        }
        // [0.5, 1) to [1, 2).
        exp -= 1
        // Below the smallest normal exponent: subnormal.
        if exp < bias + 1 {
            let n = bias + 1 - exp
            self.shift(-n)
            exp += n
        }
        if exp - bias >= infExp {
            return (infExp as uint64) << mbits
        }
        self.shift((1 + mbits) as int32)
        var mant = self.roundedInteger()
        // Rounding up carried into a new bit.
        if mant == (2 as uint64) << mbits {
            mant = mant >> 1
            exp += 1
            if exp - bias >= infExp {
                return (infExp as uint64) << mbits
            }
        }
        if mant & ((1 as uint64) << mbits) == 0 {
            exp = bias
        }
        (mant & (((1 as uint64) << mbits) - 1)) | ((((exp - bias) & infExp) as uint64) << mbits)
    }
}

/// How far to shift to move a decimal point `dp = ±n` towards 0 without
/// overshooting: `2^POWERS[n] <= 10^n`, and a doubling at `n = 0`.
static POWERS: [int32; 9] = [1, 3, 6, 9, 13, 16, 19, 23, 26]

/// A parsed float: special values, or a decimal and its sign.
enum Parsed {
    Number
    Inf
    Nan
}

/// Whether `s[i..]` is `word`, ignoring ASCII case.
func restIs(s: &[uint8], i: uint, word: &string) -> bool {
    let w = word.asBytes()
    if s.len() - i != w.len() {
        return false
    }
    var j: uint = 0
    while j < w.len() {
        let c = s[i + j]
        let lower = if c >= 65 && c <= 90 { c + 32 } else { c }
        if lower != w[j] {
            return false
        }
        j += 1
    }
    true
}

/// Reads `src` into `dec`, returning what it is and whether it's negative.
func parseDecimal(src: &string, dec: &mut Decimal) -> Result<(Parsed, bool), ParseFloatError> {
    let s = src.asBytes()
    if s.len() == 0 {
        return Result.Err(ParseFloatError { kind: FloatErrorKind.Empty })
    }
    let invalid = Result.Err(ParseFloatError { kind: FloatErrorKind.Invalid })
    var i: uint = 0
    var negative = false
    if s[0] == 43 || s[0] == 45 {
        negative = s[0] == 45
        i = 1
    }
    if restIs(s, i, "inf") || restIs(s, i, "infinity") {
        return Result.Ok((Parsed.Inf, negative))
    }
    if restIs(s, i, "nan") {
        return Result.Ok((Parsed.Nan, negative))
    }
    var sawDot = false
    var sawDigits = false
    // Significant digits read, including any past the 800 kept.
    var count: int32 = 0
    while i < s.len() {
        let c = s[i]
        if c == 46 {
            if sawDot {
                return invalid
            }
            sawDot = true
            dec.dp = count
        } else if c >= 48 && c <= 57 {
            sawDigits = true
            if c == 48 && dec.nd == 0 {
                // A leading zero.
                dec.dp -= 1
            } else {
                if dec.nd < MAX_DIGITS {
                    dec.d[dec.nd as uint] = c - 48
                    dec.nd += 1
                } else if c != 48 {
                    dec.trunc = true
                }
                if count < 100000 {
                    count += 1
                }
            }
        } else {
            break
        }
        i += 1
    }
    if !sawDigits {
        return invalid
    }
    if !sawDot {
        dec.dp = count
    }
    if i < s.len() && (s[i] == 101 || s[i] == 69) {
        i += 1
        var esign: int32 = 1
        if i < s.len() && (s[i] == 43 || s[i] == 45) {
            if s[i] == 45 {
                esign = -1
            }
            i += 1
        }
        if i >= s.len() || s[i] < 48 || s[i] > 57 {
            return invalid
        }
        var e: int32 = 0
        while i < s.len() && s[i] >= 48 && s[i] <= 57 {
            if e < 10000 {
                e = e * 10 + (s[i] - 48) as int32
            }
            i += 1
        }
        dec.dp += e * esign
    }
    if i != s.len() {
        return invalid
    }
    dec.trim()
    Result.Ok((Parsed.Number, negative))
}

/// `10^n` for `n` up to 22, the powers of ten `float64` holds exactly.
func exactPow10(n: int32) -> float64 {
    var r = 1.0
    var i: int32 = 0
    while i < n {
        r = r * 10.0
        i += 1
    }
    r
}

/// The decimal's digits as an integer, if there are at most `max` of them.
func smallMantissa(dec: &Decimal, max: int32) -> Option<uint64> {
    if dec.trunc || dec.nd > max {
        return Option.None
    }
    var m: uint64 = 0
    var i: int32 = 0
    while i < dec.nd {
        m = m * 10 + dec.d[i as uint] as uint64
        i += 1
    }
    Option.Some(m)
}

func parseF64(src: &string) -> Result<float64, ParseFloatError> {
    var dec = Decimal { d: [0; 800], nd: 0, dp: 0, trunc: false }
    let (kind, negative) = parseDecimal(src, &mut dec)?
    let sign = if negative { -1.0 } else { 1.0 }
    match kind {
        Parsed.Inf => return Result.Ok(sign * float64.INFINITY)
        Parsed.Nan => return Result.Ok(float64.NAN)
        Parsed.Number => {}
    }
    // Clinger's fast path: up to 15 digits are exact in a `float64`, and so
    // is `10^e` for `e <= 22`; one operation rounds once.
    if let Option.Some(m) = smallMantissa(&dec, 15) {
        let e = dec.dp - dec.nd
        if e >= -22 && e <= 22 {
            let x = m as float64
            let v = if e >= 0 { x * exactPow10(e) } else { x / exactPow10(-e) }
            return Result.Ok(sign * v)
        }
    }
    let bits = dec.floatBits(52, 11, -1023)
    let signBit: uint64 = if negative { (1 as uint64) << 63 } else { 0 }
    Result.Ok(float64.fromBits(bits | signBit))
}

func parseF32(src: &string) -> Result<float32, ParseFloatError> {
    var dec = Decimal { d: [0; 800], nd: 0, dp: 0, trunc: false }
    let (kind, negative) = parseDecimal(src, &mut dec)?
    let sign: float32 = if negative { -1.0 } else { 1.0 }
    match kind {
        Parsed.Inf => return Result.Ok(sign * float32.INFINITY)
        Parsed.Nan => return Result.Ok(float32.NAN)
        Parsed.Number => {}
    }
    // Up to 7 digits are exact in a `float32`, and so is `10^e` for
    // `e <= 10`.
    if let Option.Some(m) = smallMantissa(&dec, 7) {
        let e = dec.dp - dec.nd
        if e >= -10 && e <= 10 {
            let x = m as float32
            let p = exactPow10(if e >= 0 { e } else { -e }) as float32
            let v = if e >= 0 { x * p } else { x / p }
            return Result.Ok(sign * v)
        }
    }
    let bits = dec.floatBits(23, 8, -127) as uint32
    let signBit: uint32 = if negative { (1 as uint32) << 31 } else { 0 }
    Result.Ok(float32.fromBits(bits | signBit))
}

implement FromStr for float64 {
    type Err = ParseFloatError

    /// Parses a decimal float: an optional sign, then `inf`, `infinity` or
    /// `nan` (any case), or digits with an optional point and exponent
    /// (`12`, `1.5`, `.5`, `2.`, `6.02e23`, `1E-7`).
    func fromStr(src: &string) -> Result<float64, ParseFloatError> {
        parseF64(src)
    }
}

implement FromStr for float32 {
    type Err = ParseFloatError

    /// Parses a decimal float, as `float64`'s `fromStr` does, rounding
    /// straight to `float32`.
    func fromStr(src: &string) -> Result<float32, ParseFloatError> {
        parseF32(src)
    }
}
