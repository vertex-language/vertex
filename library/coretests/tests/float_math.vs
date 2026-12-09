// Float methods compiled by the back end: bit casts and the C math library.

package coretests_tests

@test
func bits() {
    assertEq((1.0 as float64).toBits(), 0x3FF0000000000000)
    assertEq(float32.fromBits(0x3F800000), 1.0)
    assertEq((-2.0 as float64).toBeBytes(), [0xC0, 0, 0, 0, 0, 0, 0, 0])
    assert(float64.fromBits(1).isSubnormal())
}

@test
func libm() {
    assert(((1.0 as float64).exp() - float64.E).abs() < 1.0e-15)
    assertEq((8.0 as float64).log2(), 3.0)
    assertEq((3.0 as float64).hypot(4.0), 5.0)
    assert((float64.FRAC_PI_2.sin() - 1.0).abs() < 1.0e-15)
    assertEq((2.0 as float64).powf(10.0), 1024.0)
    assertEq((2.0 as float64).mulAdd(3.0, 1.0), 7.0)
    assert(((0.5 as float32).cos() - 0.87758255).abs() < 1.0e-6)
}

@test
func integerMethods() {
    assertEq((0x12345678 as uint32).swapBytes(), 0x78563412)
    assertEq((1 as uint8).reverseBits(), 128)
    assertEq((0x12345678 as uint32).toBeBytes(), [0x12, 0x34, 0x56, 0x78])
    assertEq(uint64.MAX.isqrt(), 4294967295)
    assertEq((1 as uint128).leadingZeros(), 127)
    assertEq(int8.tryFrom(200 as uint8).isErr(), true)
}
