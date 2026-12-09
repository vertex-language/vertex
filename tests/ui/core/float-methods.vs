//@ run-pass
//@ no-core-stubs
// Float constants and methods: classification, bits, rounding, ordering
// (`core/num`), and the C math library ones (`std/num`).

import { FpCategory } from "num"
import { Ordering } from "cmp"

func close(a: float64, b: float64) -> bool {
    (a - b).abs() < 1.0e-12
}

func main() {
    // Constants.
    assert(float64.NAN.isNan() && !float64.INFINITY.isNan())
    assert(float64.INFINITY.isInfinite() && float64.NEG_INFINITY.isInfinite())
    assert(!float64.INFINITY.isFinite() && float64.MAX.isFinite())
    assertEq(float64.MAX.toBits(), 0x7FEFFFFFFFFFFFFF)
    assertEq(float64.MIN_POSITIVE.toBits(), 0x0010000000000000)
    assertEq(float64.EPSILON, (1.0 as float64).nextUp() - 1.0)
    assertEq(float32.MAX.toBits(), 0x7F7FFFFF)
    assertEq(float32.EPSILON, (1.0 as float32).nextUp() - 1.0)
    assertEq(float64.MANTISSA_DIGITS, 53)
    assert(close(float64.PI, 3.141592653589793))
    assert(close(float64.TAU, 2.0 * float64.PI))
    assert((float32.PI - 3.1415927).abs() < 1.0e-6)

    // Classification and sign.
    assertEq((0.0 as float64).classify(), FpCategory.Zero)
    assertEq((1.0 as float64).classify(), FpCategory.Normal)
    assertEq(float64.fromBits(1).classify(), FpCategory.Subnormal)
    assertEq(float64.NAN.classify(), FpCategory.Nan)
    assertEq(float32.NEG_INFINITY.classify(), FpCategory.Infinite)
    assert(float64.fromBits(1).isSubnormal())
    assert((-0.0 as float64).isSignNegative() && (0.0 as float64).isSignPositive())

    // Bits and bytes.
    assertEq((1.0 as float64).toBits(), 0x3FF0000000000000)
    assertEq(float64.fromBits(0x4000000000000000), 2.0)
    assertEq((1.0 as float32).toBits(), 0x3F800000)
    assertEq((1.0 as float32).toBeBytes(), [0x3F, 0x80, 0, 0])
    assertEq(float32.fromLeBytes([0, 0, 0x80, 0x3F]), 1.0)
    assertEq((0.0 as float64).nextUp(), float64.fromBits(1))
    assertEq((0.0 as float64).nextDown(), -float64.fromBits(1))
    assertEq((-1.0 as float64).nextUp(), -1.0 + float64.EPSILON / 2.0)

    // Rounding.
    assertEq((2.5 as float64).round(), 3.0)
    assertEq((-2.5 as float64).round(), -3.0)
    assertEq((0.49999999999999994 as float64).round(), 0.0)
    assertEq((2.5 as float64).roundTiesEven(), 2.0)
    assertEq((-3.7 as float64).floor(), -4.0)
    assertEq((-3.7 as float64).ceil(), -3.0)
    assertEq((-3.7 as float64).trunc(), -3.0)
    assert(close((3.75 as float64).fract(), 0.75))
    assertEq((-4.0 as float64).abs(), 4.0)
    assertEq((-4.0 as float64).signum(), -1.0)
    assert(float64.NAN.signum().isNan())
    assertEq((3.0 as float64).copysign(-0.0), -3.0)
    assertEq((2.0 as float64).powi(10), 1024.0)
    assertEq((2.0 as float64).powi(-2), 0.25)
    assertEq((16.0 as float32).sqrt(), 4.0)
    assertEq((-7.0 as float64).divEuclid(2.0), -4.0)
    assertEq((-7.0 as float64).remEuclid(2.0), 1.0)
    assertEq((4.0 as float64).recip(), 0.25)
    assert(close(float64.PI.toDegrees(), 180.0))
    assert(close((180.0 as float64).toRadians(), float64.PI))

    // Ordering.
    assertEq((1.0 as float64).max(float64.NAN), 1.0)
    assertEq(float64.NAN.min(2.0), 2.0)
    assert((1.0 as float64).maximum(float64.NAN).isNan())
    assert((-0.0 as float64).maximum(0.0).isSignPositive())
    assert((0.0 as float64).minimum(-0.0).isSignNegative())
    assertEq((5.0 as float64).clamp(0.0, 1.0), 1.0)
    assertEq(float64.MAX.midpoint(float64.MAX), float64.MAX)
    assertEq((1.0 as float32).midpoint(4.0), 2.5)
    assertEq((-0.0 as float64).totalCmp(&0.0), Ordering.Less)
    assertEq(float64.NAN.totalCmp(&float64.INFINITY), Ordering.Greater)
    assertEq((1.0 as float64).totalCmp(&1.0), Ordering.Equal)

    // The C math library.
    assert(close((1.0 as float64).exp(), float64.E))
    assert(close(float64.E.ln(), 1.0))
    assertEq((8.0 as float64).log2(), 3.0)
    assertEq((1000.0 as float64).log10(), 3.0)
    assert(close((100.0 as float64).log(10.0), 2.0))
    assertEq((2.0 as float64).powf(0.5), (2.0 as float64).sqrt())
    assertEq((27.0 as float64).cbrt(), 3.0)
    assertEq((3.0 as float64).hypot(4.0), 5.0)
    assert(close(float64.FRAC_PI_2.sin(), 1.0))
    assert(close((0.0 as float64).cos(), 1.0))
    assert(close(float64.FRAC_PI_4.tan(), 1.0))
    assert(close((1.0 as float64).atan2(1.0), float64.FRAC_PI_4))
    assert(close((1.0 as float64).asin(), float64.FRAC_PI_2))
    let (s, c) = (0.5 as float64).sinCos()
    assert(close(s * s + c * c, 1.0))
    assert(close((0.5 as float64).tanh().atanh(), 0.5))
    assert(close((2.0 as float64).mulAdd(3.0, 1.0), 7.0))
    assert(((2.0 as float32).exp2() - 4.0).abs() < 1.0e-6)
    assert(((0.5 as float32).sinh().asinh() - 0.5).abs() < 1.0e-6)
}
