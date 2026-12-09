// Parsing floats: correctly rounded, ties to even, as Rust's `parse` is.

package coretests_tests

func f64(s: &string) -> float64 {
    s.parse().unwrap()
}

func f32(s: &string) -> float32 {
    s.parse().unwrap()
}

@test
func simple() {
    assertEq(f64("1"), 1.0)
    assertEq(f64("-2.5"), -2.5)
    assertEq(f64("+.5"), 0.5)
    assertEq(f64("2."), 2.0)
    assertEq(f64("6.02e23"), 6.02e23)
    assertEq(f64("1E-7"), 1.0e-7)
    assertEq(f64("0.1").toBits(), 0x3FB999999999999A)
    assertEq(f64("0.30000000000000004"), 0.1 + 0.2)
    assert(f64("-0").isSignNegative())
    assertEq(f32("0.1").toBits(), 0x3DCCCCCD)
    assertEq(f32("16777217"), 16777216.0)
}

@test
func special() {
    assertEq(f64("inf"), float64.INFINITY)
    assertEq(f64("-Infinity"), float64.NEG_INFINITY)
    assert(f64("NaN").isNan())
    assertEq(f64("1e400"), float64.INFINITY)
    assertEq(f64("1e-400"), 0.0)
    assertEq(f32("3.4028236e38"), float32.INFINITY)
}

@test
func hard() {
    // Halfway between 1 and the next float64: ties to even, so 1.
    assertEq(f64("1.00000000000000011102230246251565404236316680908203125"), 1.0)
    // A hair above halfway rounds up.
    assertEq(f64("1.00000000000000011102230246251565404236316680908203126").toBits(), 0x3FF0000000000001)
    assertEq(f64("2.2250738585072011e-308").toBits(), 0x000FFFFFFFFFFFFF)
    assertEq(f64("4.9e-324").toBits(), 1)
    assertEq(f64("2.4e-324"), 0.0)
    assertEq(f64("2.5e-324").toBits(), 1)
    assertEq(f64("1.7976931348623157e308"), float64.MAX)
    assertEq(f64("9007199254740993"), 9007199254740992.0)
    assertEq(f64("123456789012345678901234567890e-10"), 12345678901234567890.0)
    assertEq(f32("1.4e-45").toBits(), 1)
    assertEq(f32("7e-46"), 0.0)
}

@test
func errors() {
    let empty: Result<float64, _> = "".parse()
    assertEq(format("{}", empty.unwrapErr()), "cannot parse float from empty string")
    let bad = ["-", ".", "e5", "1e", "1e+", "1.2.3", "1x", " 1", "infx", "0x10", "1_000"]
    for s in bad.iter() {
        let r: Result<float64, _> = s.parse()
        assertEq(format("{}", r.unwrapErr()), "invalid float literal")
    }
}
