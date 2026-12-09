//@ run-pass
//@ no-core-stubs
// The integer methods added from Rust's `int_impl!`/`uint_impl!`: rotation,
// byte order, logarithms, square roots, Euclidean division, mixed-sign
// arithmetic, and `From`/`TryFrom` between integer types.

import { TryFrom } from "convert"

func main() {
    // Rotation, byte order and bit order.
    assertEq((0x12345678 as uint32).rotateLeft(8), 0x34567812)
    assertEq((0x12345678 as uint32).rotateRight(8), 0x78123456)
    assertEq((1 as uint8).rotateRight(1), 128)
    assertEq((-2 as int8).rotateLeft(1), -3)
    assertEq((0x1234 as uint16).swapBytes(), 0x3412)
    assertEq((0x12345678 as uint32).swapBytes(), 0x78563412)
    assertEq((1 as uint8).reverseBits(), 128)
    assertEq((0b0000_0111 as uint8).trailingOnes(), 3)
    assertEq((0xF0 as uint8).leadingOnes(), 4)
    assertEq((1 as uint128).leadingZeros(), 127)
    assertEq(((1 as uint128) << 100).trailingZeros(), 100)
    assertEq(uint128.MAX.countOnes(), 128)

    let x: uint32 = 0x12345678
    assertEq(x.toBeBytes(), [0x12, 0x34, 0x56, 0x78])
    assertEq(x.toLeBytes(), [0x78, 0x56, 0x34, 0x12])
    assertEq(uint32.fromBeBytes([0x12, 0x34, 0x56, 0x78]), x)
    assertEq(uint32.fromLeBytes([0x78, 0x56, 0x34, 0x12]), x)
    assertEq(uint32.fromNeBytes(x.toNeBytes()), x)
    assertEq((-2 as int16).toBeBytes(), [0xFF, 0xFE])
    assertEq(int16.fromBeBytes([0xFF, 0xFE]), -2)
    assertEq((258 as uint).toLeBytes()[0], 2)
    assertEq(uint8.fromBeBytes([7]), 7)
    assertEq(uint32.fromBe(x.toBe()), x)

    // Logarithms and roots.
    assertEq((1 as uint32).ilog2(), 0)
    assertEq((1024 as uint32).ilog2(), 10)
    assertEq((999 as int32).ilog10(), 2)
    assertEq((1000 as uint64).ilog10(), 3)
    assertEq((81 as uint32).ilog(3), 4)
    assertEq((0 as uint32).checkedIlog2(), None)
    assertEq((-5 as int32).checkedIlog10(), None)
    assertEq((99 as uint32).isqrt(), 9)
    assertEq((100 as int64).isqrt(), 10)
    assertEq(uint64.MAX.isqrt(), 4294967295)
    assertEq((-1 as int32).checkedIsqrt(), None)

    // Powers of two, multiples and division.
    assertEq((0 as uint32).nextPowerOfTwo(), 1)
    assertEq((5 as uint32).nextPowerOfTwo(), 8)
    assertEq(uint8.MAX.checkedNextPowerOfTwo(), None)
    assertEq((13 as uint32).nextMultipleOf(5), 15)
    assertEq((15 as uint32).nextMultipleOf(5), 15)
    assertEq((13 as uint32).checkedNextMultipleOf(0), None)
    assert((10 as uint32).isMultipleOf(5) && !(10 as uint32).isMultipleOf(3))
    assertEq((7 as uint32).divCeil(2), 4)
    assertEq((-7 as int32).divEuclid(2), -4)
    assertEq((-7 as int32).remEuclid(2), 1)
    assertEq((7 as int32).divEuclid(-2), -3)
    assertEq((-7 as int32).remEuclid(-2), 1)
    assertEq(int32.MIN.checkedDivEuclid(-1), None)
    assertEq(int32.MIN.wrappingDivEuclid(-1), int32.MIN)
    assertEq((0 as uint8).midpoint(255), 127)
    assertEq((-3 as int32).midpoint(0), -1)
    assertEq(int64.MIN.midpoint(int64.MAX), 0)
    assertEq(int8.MIN.unsignedAbs(), 128)

    // Mixed-sign arithmetic.
    assertEq((5 as uint32).checkedAddSigned(-3), Some(2))
    assertEq((2 as uint32).checkedAddSigned(-3), None)
    assertEq((2 as uint32).saturatingAddSigned(-3), 0)
    assertEq((250 as uint8).wrappingAddSigned(10), 4)
    assertEq((5 as uint32).checkedSubSigned(-3), Some(8))
    assertEq((-5 as int32).checkedAddUnsigned(10), Some(5))
    assertEq(int8.MAX.checkedAddUnsigned(1), None)
    assertEq((0 as int8).saturatingSubUnsigned(200), int8.MIN)
    assertEq((-1 as int32).castUnsigned(), uint32.MAX)
    assertEq(uint8.MAX.castSigned(), -1)

    // Shifts.
    assertEq((1 as uint32).unboundedShl(40), 0)
    assertEq((-8 as int32).unboundedShr(40), -1)
    assertEq((1 as uint32).strictAdd(2), 3)
    assertEq(unsafe { (3 as uint32).uncheckedMul(4) }, 12)

    // Conversions.
    let wide: uint64 = 300
    assertEq(uint8.tryFrom(wide).isErr(), true)
    assertEq(uint16.tryFrom(wide).unwrap(), 300)
    assertEq(uint32.tryFrom(-1 as int32).isErr(), true)
    assertEq(int32.tryFrom(uint32.MAX).isErr(), true)
    assertEq(int8.tryFrom(-128 as int64).unwrap(), -128)
    assertEq(uint64.from(7 as uint8), 7)
    assertEq(int64.from(-7 as int32), -7)
    assertEq(int32.from(200 as uint16), 200)
    assertEq(uint.from(9 as uint16), 9)
    let narrowed: Result<uint8, _> = (511 as uint32).tryInto()
    assert(narrowed.isErr())
}
