// Float formatting: the shortest round-trip digits (Ryū) and exact digits
// for a precision, as Rust prints them.

package coretests_tests

@test
func shortestDisplay() {
    assertEq(format("{}", 0.1 + 0.2), "0.30000000000000004")
    assertEq(format("{}", 1.0), "1")
    assertEq(format("{}", 1.0e21), "1000000000000000000000")
    assertEq(format("{}", 1.0e-7), "0.0000001")
    assertEq(format("{}", float64.MAX).len(), 309)
    assert(format("{}", float64.MAX).startsWith("17976931348623157000"))
    assertEq(format("{}", 1.0e300).len(), 301)
    assertEq(format("{}", -0.0), "-0")
    assertEq(format("{}", float64.NAN), "NaN")
    assertEq(format("{}", float64.NEG_INFINITY), "-inf")
    assertEq(format("{}", 16777216.0 as float32), "16777216")
    assertEq(format("{}", float32.MAX), "340282350000000000000000000000000000000")
    assertEq(format("{}", 0.1 as float32), "0.1")
}

@test
func shortestDebug() {
    assertEq(format("{:?}", 1.0), "1.0")
    assertEq(format("{:?}", 100.0), "100.0")
    assertEq(format("{:?}", -0.0), "-0.0")
    assertEq(format("{:?}", 1.0e16), "1e16")
    assertEq(format("{:?}", 9999999999999998.0), "9999999999999998.0")
    assertEq(format("{:?}", 0.0001), "0.0001")
    assertEq(format("{:?}", 0.00001), "1e-5")
    assertEq(format("{:?}", 5.0e-324), "5e-324")
    assertEq(format("{:?}", 2.2250738585072014e-308), "2.2250738585072014e-308")
    assertEq(format("{:?}", 1.7976931348623157e308), "1.7976931348623157e308")
    assertEq(format("{:?}", 1.0e23), "1e23")
    assertEq(format("{:?}", 9007199254740993.0), "9007199254740992.0")
    assertEq(format("{:?}", 1.0e-7 as float32), "1e-7")
    assertEq(format("{:?}", float32.fromBits(1)), "1e-45")
    assertEq(format("{:?}", 3.4028235e38 as float32), "3.4028235e38")
}

@test
func shortestExp() {
    assertEq(format("{:e}", 1234.5), "1.2345e3")
    assertEq(format("{:E}", 0.00012), "1.2E-4")
    assertEq(format("{:e}", 0.0), "0e0")
    assertEq(format("{:e}", 1.0), "1e0")
    assertEq(format("{:e}", 123456789.0 as float32), "1.2345679e8")
}

@test
func exactFixed() {
    assertEq(format("{:.2}", 3.14159), "3.14")
    assertEq(format("{:.0}", 0.5), "0")
    assertEq(format("{:.0}", 1.5), "2")
    assertEq(format("{:.0}", 2.5), "2")
    assertEq(format("{:.1}", 0.25), "0.2")
    assertEq(format("{:.1}", 0.35), "0.3")
    assertEq(format("{:.1}", 999.96), "1000.0")
    assertEq(format("{:.2}", -0.004), "-0.00")
    assertEq(format("{:.3}", 1.0e-10), "0.000")
    assertEq(format("{:.20}", 0.1), "0.10000000000000000555")
    assertEq(format("{:.0}", 1.0e22), "10000000000000000000000")
    assertEq(format("{:.0}", 1.0e23), "99999999999999991611392")
    assertEq(format("{:.1}", float64.MAX).len(), 311)
    assertEq(format("{:.3}", 2.0 as float32), "2.000")
    assertEq(format("{:8.2}", 3.14159), "    3.14")
    assertEq(format("{:+.1}", 2.0), "+2.0")
}

@test
func exactExp() {
    assertEq(format("{:.2e}", 9.999), "1.00e1")
    assertEq(format("{:.0e}", 9.5), "1e1")
    assertEq(format("{:.0e}", 8.5), "8e0")
    assertEq(format("{:.3e}", 0.0), "0.000e0")
    assertEq(format("{:.16e}", 0.1), "1.0000000000000001e-1")
    assertEq(format("{:.3e}", 5.0e-324), "4.941e-324")
    assertEq(format("{:.2E}", 123456.0), "1.23E5")
}

@test
func roundTrip() {
    var bits: uint64 = 0x0123456789ABCDEF
    var i = 0
    while i < 2000 {
        // An LCG over the finite bit patterns.
        bits = bits.wrappingMul(6364136223846793005).wrappingAdd(1442695040888963407)
        let x = float64.fromBits(bits & 0x7FEFFFFFFFFFFFFF)
        let back: float64 = format("{:e}", x).parse().unwrap()
        assertEq(back.toBits(), x.toBits())
        i += 1
    }
}
