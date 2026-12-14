// Inherent constants and methods of `float16` and `bfloat16` (Rust's
// `core::f16`, and the same for `bfloat16`). These work on the bits, so
// they need no math library and no hardware half support: on a CPU,
// obsidian does half arithmetic in software.
//
// Math (`sqrt`, `sin`, ...) and rounding (`floor`, ...) are left out for
// now: convert to `float32` and back.

package num

import { transmute } from "core/intrinsics"
import { Ord, Ordering } from "core/cmp"

/// IEEE 754 binary16.
implement float16 {
    /// The radix (base) of the internal representation.
    public const RADIX: uint32 = 2

    /// Number of significant digits in base 2.
    public const MANTISSA_DIGITS: uint32 = 11

    /// The number of significant decimal digits that survive a round trip.
    public const DIGITS: uint32 = 3

    /// The difference between `1.0` and the next larger number.
    public const EPSILON: float16 = 0.0009765625

    /// The smallest finite value.
    public const MIN: float16 = -65504.0

    /// The smallest positive normal value.
    public const MIN_POSITIVE: float16 = 0.00006103515625

    /// The largest finite value.
    public const MAX: float16 = 65504.0

    /// One greater than the minimum normal power of 2 exponent.
    public const MIN_EXP: int32 = -13

    /// One greater than the maximum power of 2 exponent.
    public const MAX_EXP: int32 = 16

    /// The minimum `x` for which `10^x` is a normal value.
    public const MIN_10_EXP: int32 = -4

    /// The maximum `x` for which `10^x` is a normal value.
    public const MAX_10_EXP: int32 = 4

    /// Not a Number (NaN).
    public const NAN: float16 = 0.0 / 0.0

    /// Infinity (∞).
    public const INFINITY: float16 = 1.0 / 0.0

    /// Negative infinity (−∞).
    public const NEG_INFINITY: float16 = -1.0 / 0.0

    /// The raw bits of `self`.
    public func toBits(self) -> uint16 {
        unsafe { transmute<float16, uint16>(self) }
    }

    /// The float with the raw bits `v`.
    public func fromBits(v: uint16) -> float16 {
        unsafe { transmute<uint16, float16>(v) }
    }

    /// The bytes of `self`, big-endian.
    public func toBeBytes(self) -> [uint8; 2] {
        self.toBits().toBeBytes()
    }

    /// The bytes of `self`, little-endian.
    public func toLeBytes(self) -> [uint8; 2] {
        self.toBits().toLeBytes()
    }

    /// The float with big-endian `bytes`.
    public func fromBeBytes(bytes: [uint8; 2]) -> float16 {
        float16.fromBits(uint16.fromBeBytes(bytes))
    }

    /// The float with little-endian `bytes`.
    public func fromLeBytes(bytes: [uint8; 2]) -> float16 {
        float16.fromBits(uint16.fromLeBytes(bytes))
    }

    /// `true` if `self` is NaN.
    public func isNan(self) -> bool {
        self.toBits() & 0x7FFF > 0x7C00
    }

    /// `true` if `self` is positive or negative infinity.
    public func isInfinite(self) -> bool {
        self.toBits() & 0x7FFF == 0x7C00
    }

    /// `true` if `self` is neither infinite nor NaN.
    public func isFinite(self) -> bool {
        self.toBits() & 0x7C00 != 0x7C00
    }

    /// `true` if `self` is subnormal.
    public func isSubnormal(self) -> bool {
        self.toBits() & 0x7C00 == 0 && self.toBits() & 0x03FF != 0
    }

    /// `true` if `self` is neither zero, infinite, subnormal nor NaN.
    public func isNormal(self) -> bool {
        let e = self.toBits() & 0x7C00
        e != 0 && e != 0x7C00
    }

    /// What kind of number `self` is.
    public func classify(self) -> FpCategory {
        let b = self.toBits()
        let e = b & 0x7C00
        let m = b & 0x03FF
        if e == 0x7C00 {
            if m == 0 { FpCategory.Infinite } else { FpCategory.Nan }
        } else if e == 0 {
            if m == 0 { FpCategory.Zero } else { FpCategory.Subnormal }
        } else {
            FpCategory.Normal
        }
    }

    /// `true` if `self` has a positive sign, including `+0.0` and NaNs
    /// with a positive sign bit.
    public func isSignPositive(self) -> bool {
        self.toBits() & 0x8000 == 0
    }

    /// `true` if `self` has a negative sign, including `-0.0` and NaNs
    /// with a negative sign bit.
    public func isSignNegative(self) -> bool {
        self.toBits() & 0x8000 != 0
    }

    /// The absolute value.
    public func abs(self) -> float16 {
        float16.fromBits(self.toBits() & 0x7FFF)
    }

    /// `1.0` if `self` is positive (or `+0.0`), `-1.0` if negative (or
    /// `-0.0`), NaN if NaN.
    public func signum(self) -> float16 {
        if self.isNan() {
            float16.NAN
        } else {
            let one: float16 = 1.0
            one.copysign(self)
        }
    }

    /// The magnitude of `self` with the sign of `sign`.
    public func copysign(self, sign: float16) -> float16 {
        float16.fromBits((self.toBits() & 0x7FFF) | (sign.toBits() & 0x8000))
    }

    /// The larger of two numbers, ignoring NaN.
    public func max(self, other: float16) -> float16 {
        if self.isNan() || self < other { other } else { self }
    }

    /// The smaller of two numbers, ignoring NaN.
    public func min(self, other: float16) -> float16 {
        if self.isNan() || other < self { other } else { self }
    }

    /// `self` limited to `min..=max`; NaN stays NaN.
    public func clamp(self, min: float16, max: float16) -> float16 {
        var x = self
        if x < min {
            x = min
        }
        if x > max {
            x = max
        }
        x
    }

    /// IEEE 754 `totalOrder`: `-NaN < -inf < ... < -0.0 < +0.0 < ... < +inf < +NaN`.
    public func totalCmp(&self, other: &float16) -> Ordering {
        var left = self.toBits() as int16
        var right = other.toBits() as int16
        left = left ^ ((((left >> 15) as uint16) >> 1) as int16)
        right = right ^ ((((right >> 15) as uint16) >> 1) as int16)
        left.cmp(&right)
    }
}

/// bfloat16: the top 16 bits of a `float32`.
implement bfloat16 {
    /// The radix (base) of the internal representation.
    public const RADIX: uint32 = 2

    /// Number of significant digits in base 2.
    public const MANTISSA_DIGITS: uint32 = 8

    /// The number of significant decimal digits that survive a round trip.
    public const DIGITS: uint32 = 2

    /// The difference between `1.0` and the next larger number.
    public const EPSILON: bfloat16 = 0.0078125

    /// The smallest finite value.
    public const MIN: bfloat16 = -3.3895313892515355e38

    /// The smallest positive normal value.
    public const MIN_POSITIVE: bfloat16 = 1.1754943508222875e-38

    /// The largest finite value.
    public const MAX: bfloat16 = 3.3895313892515355e38

    /// One greater than the minimum normal power of 2 exponent.
    public const MIN_EXP: int32 = -125

    /// One greater than the maximum power of 2 exponent.
    public const MAX_EXP: int32 = 128

    /// The minimum `x` for which `10^x` is a normal value.
    public const MIN_10_EXP: int32 = -37

    /// The maximum `x` for which `10^x` is a normal value.
    public const MAX_10_EXP: int32 = 38

    /// Not a Number (NaN).
    public const NAN: bfloat16 = 0.0 / 0.0

    /// Infinity (∞).
    public const INFINITY: bfloat16 = 1.0 / 0.0

    /// Negative infinity (−∞).
    public const NEG_INFINITY: bfloat16 = -1.0 / 0.0

    /// The raw bits of `self`.
    public func toBits(self) -> uint16 {
        unsafe { transmute<bfloat16, uint16>(self) }
    }

    /// The float with the raw bits `v`.
    public func fromBits(v: uint16) -> bfloat16 {
        unsafe { transmute<uint16, bfloat16>(v) }
    }

    /// The bytes of `self`, big-endian.
    public func toBeBytes(self) -> [uint8; 2] {
        self.toBits().toBeBytes()
    }

    /// The bytes of `self`, little-endian.
    public func toLeBytes(self) -> [uint8; 2] {
        self.toBits().toLeBytes()
    }

    /// The float with big-endian `bytes`.
    public func fromBeBytes(bytes: [uint8; 2]) -> bfloat16 {
        bfloat16.fromBits(uint16.fromBeBytes(bytes))
    }

    /// The float with little-endian `bytes`.
    public func fromLeBytes(bytes: [uint8; 2]) -> bfloat16 {
        bfloat16.fromBits(uint16.fromLeBytes(bytes))
    }

    /// `true` if `self` is NaN.
    public func isNan(self) -> bool {
        self.toBits() & 0x7FFF > 0x7F80
    }

    /// `true` if `self` is positive or negative infinity.
    public func isInfinite(self) -> bool {
        self.toBits() & 0x7FFF == 0x7F80
    }

    /// `true` if `self` is neither infinite nor NaN.
    public func isFinite(self) -> bool {
        self.toBits() & 0x7F80 != 0x7F80
    }

    /// `true` if `self` is subnormal.
    public func isSubnormal(self) -> bool {
        self.toBits() & 0x7F80 == 0 && self.toBits() & 0x007F != 0
    }

    /// `true` if `self` is neither zero, infinite, subnormal nor NaN.
    public func isNormal(self) -> bool {
        let e = self.toBits() & 0x7F80
        e != 0 && e != 0x7F80
    }

    /// What kind of number `self` is.
    public func classify(self) -> FpCategory {
        let b = self.toBits()
        let e = b & 0x7F80
        let m = b & 0x007F
        if e == 0x7F80 {
            if m == 0 { FpCategory.Infinite } else { FpCategory.Nan }
        } else if e == 0 {
            if m == 0 { FpCategory.Zero } else { FpCategory.Subnormal }
        } else {
            FpCategory.Normal
        }
    }

    /// `true` if `self` has a positive sign, including `+0.0` and NaNs
    /// with a positive sign bit.
    public func isSignPositive(self) -> bool {
        self.toBits() & 0x8000 == 0
    }

    /// `true` if `self` has a negative sign, including `-0.0` and NaNs
    /// with a negative sign bit.
    public func isSignNegative(self) -> bool {
        self.toBits() & 0x8000 != 0
    }

    /// The absolute value.
    public func abs(self) -> bfloat16 {
        bfloat16.fromBits(self.toBits() & 0x7FFF)
    }

    /// `1.0` if `self` is positive (or `+0.0`), `-1.0` if negative (or
    /// `-0.0`), NaN if NaN.
    public func signum(self) -> bfloat16 {
        if self.isNan() {
            bfloat16.NAN
        } else {
            let one: bfloat16 = 1.0
            one.copysign(self)
        }
    }

    /// The magnitude of `self` with the sign of `sign`.
    public func copysign(self, sign: bfloat16) -> bfloat16 {
        bfloat16.fromBits((self.toBits() & 0x7FFF) | (sign.toBits() & 0x8000))
    }

    /// The larger of two numbers, ignoring NaN.
    public func max(self, other: bfloat16) -> bfloat16 {
        if self.isNan() || self < other { other } else { self }
    }

    /// The smaller of two numbers, ignoring NaN.
    public func min(self, other: bfloat16) -> bfloat16 {
        if self.isNan() || other < self { other } else { self }
    }

    /// `self` limited to `min..=max`; NaN stays NaN.
    public func clamp(self, min: bfloat16, max: bfloat16) -> bfloat16 {
        var x = self
        if x < min {
            x = min
        }
        if x > max {
            x = max
        }
        x
    }

    /// IEEE 754 `totalOrder`: `-NaN < -inf < ... < -0.0 < +0.0 < ... < +inf < +NaN`.
    public func totalCmp(&self, other: &bfloat16) -> Ordering {
        var left = self.toBits() as int16
        var right = other.toBits() as int16
        left = left ^ ((((left >> 15) as uint16) >> 1) as int16)
        right = right ^ ((((right >> 15) as uint16) >> 1) as int16)
        left.cmp(&right)
    }
}
