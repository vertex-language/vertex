//@ run-pass
//@ no-core-stubs

import { Option } from "option"
import { Iterator, empty, repeat } from "iter"
import { sizeOf, alignOf, needsDrop } from "mem"
import { NonZeroUint32, Wrapping, Saturating } from "num"
import { Duration } from "time"
import { Hasher, Hash, FnvHasher } from "hash"
import { len as arrayLen } from "array"
import { len as sliceLen, first, last, get, iter as sliceIter } from "slice"
import { blackBox, spinLoop } from "hint"
import { RangeInclusive } from "ops"

func main() {
    // Range and iterator adapters
    var sum: int64 = 0
    for i in 1..=5 {
        sum += i
    }
    assertEq(sum, 15)

    let r0: int64 = 0
    let r10: int64 = 10
    var adapted: int64 = 0
    for x in (r0..r10).stepBy(2).take(4) {
        adapted += x * x
    }
    assertEq(adapted, 0 + 4 + 16 + 36)

    assertEq((r0..r10).stepBy(3).count(), 4)
    assertEq(empty<int32>().count(), 0)
    var repSum: int32 = 0
    let seven: int32 = 7
    for v in repeat(seven).take(5) {
        repSum += v
    }
    assertEq(repSum, 35)

    // Slice and array helpers
    let arr: [int64; 4] = [10, 20, 30, 40]
    assertEq(arrayLen(&arr), 4)
    assertEq(sliceLen(&arr), 4)
    assertEq(*first(&arr).unwrap(), 10)
    assertEq(*last(&arr).unwrap(), 40)
    assertEq(*get(&arr, 2).unwrap(), 30)
    assert(get(&arr, 9).isNone())

    var ssum: int64 = 0
    for x in &arr {
        ssum += *x
    }
    assertEq(ssum, 100)
    var midSum: int64 = 0
    for x in sliceIter(&arr).skip(1).take(2) {
        midSum += *x
    }
    assertEq(midSum, 50)

    // Memory layout & hints
    assertEq(sizeOf<int64>(), 8)
    assertEq(alignOf<int64>(), 8)
    assertEq(sizeOf<uint32>(), 4)
    assert(!needsDrop<int64>())
    assertEq(blackBox(42), 42)
    spinLoop()

    // Numbers & bit/math intrinsics
    assert(NonZeroUint32.new(0).isNone())
    assertEq(NonZeroUint32.new(9).unwrap().get(), 9)
    assertEq(Wrapping.new(5).intoInner(), 5)
    assertEq(Saturating.new(8).intoInner(), 8)
    assertEq((0b10110100 as uint32).countOnes(), 4)
    assertEq((1 as uint32).leadingZeros(), 31)
    assertEq((16 as uint32).trailingZeros(), 4)
    assertEq((0x12345678 as uint32).swapBytes(), 0x78563412)
    let high: uint32 = 0x80000001
    assertEq(high.rotateLeft(1), 0x00000003)
    assert((64 as uint32).isPowerOfTwo())
    assert(!(63 as uint32).isPowerOfTwo())
    assertEq((9.0 as float64).sqrt(), 3.0)
    assertEq((-4.5 as float64).abs(), 4.5)
    assertEq((3.7 as float64).floor(), 3.0)
    assertEq((3.2 as float64).ceil(), 4.0)

    // ASCII, char, bool
    assert((53 as uint8).isAsciiDigit())
    assert((97 as uint8).isAsciiAlphabetic())
    assertEq((97 as uint8).toAsciiUppercase(), 65)
    assertEq((90 as uint8).toAsciiLowercase(), 122)
    assert((65 as uint8).eqIgnoreAsciiCase(&97))
    assertEq(true.thenSome(11).unwrap(), 11)
    assert(false.thenSome(11).isNone())
    assertEq('A'.lenUtf8(), 1)
    assertEq('f'.toDigit(16).unwrap(), 15)

    // Time Duration
    let d1 = Duration.fromMillis(1500)
    let d2 = Duration.fromMillis(750)
    let d3 = d1.checkedAdd(d2).unwrap()
    assertEq(d3.asSecs(), 2)
    assertEq(d3.subsecMillis(), 250)
    let d4 = d3.checkedSub(d2).unwrap()
    assertEq(d4.asMillis(), 1500)

    // Hashing
    var h1 = FnvHasher.new()
    var h2 = FnvHasher.new()
    let val: uint64 = 123456789
    val.hash(&mut h1)
    val.hash(&mut h2)
    assertEq(h1.finish(), h2.finish())
    assert(h1.finish() != 0)

    // RangeInclusive check
    let r = RangeInclusive.new(1, 5)
    assert(r.contains(&3))
    assert(!r.contains(&6))
}
