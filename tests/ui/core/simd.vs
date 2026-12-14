//@ run-pass
//@ no-core-stubs
// `core/simd`: vector layout, lane-wise operators, min/max and reductions,
// for every element type. Codegen does some of these as one `v128`
// operation and the rest lane by lane; the interpreter runs them directly.
// All must agree, and agree with the scalar operations.

package main

import { Simd } from "simd"

func main() {
    // Layout: lanes rounded up to a power of two, aligned to the size.
    println("{} {} {} {} {}", sizeOf<float32x3>(), alignOf<float32x3>(), sizeOf<float16x3>(), alignOf<uint8x16>(), sizeOf<float64x8>())
    println("{} {}", sizeOf<int8x2>(), alignOf<int8x2>())

    // float32x4: the v128 shape for + - *.
    let a = float32x4.fromArray([1.5, -2.0, 3.25, 1.0e30])
    let b = float32x4.fromArray([0.5, 4.0, -1.0, 1.0e10])
    println("{:?} {:?} {:?}", a + b, a - b, a * b)
    println("{:?} {:?} {:?}", a / b, a % b, -a)
    println("{} {} {} {}", a.reduceSum(), a.reduceProduct(), a.reduceMin(), a.reduceMax())

    // NaN lanes: min and max take the other side; reductions skip them.
    let n = float32x4.fromArray([float32.NAN, 1.0, -0.0, 2.0])
    println("{:?} {:?} {} {}", n.min(b), n.max(b), n.reduceMin(), n.reduceMax())
    let allNan = float64x2.splat(float64.NAN)
    println("{} {}", allNan.reduceMin(), allNan.reduceMax())

    // float32x3: not the v128 shape; done lane by lane.
    let c = float32x3.fromArray([1.0, 2.0, 3.0])
    println("{:?} {}", c * c + c, (c * c).reduceSum())

    // float64x2 and float64x4.
    let d = float64x2.fromArray([0.1, 0.2])
    println("{:?} {:?} {}", d + d, d * float64x2.splat(3.0), (d + d).reduceSum())
    let e = float64x4.fromArray([1.0, 2.0, 3.0, 4.0])
    println("{:?} {}", e / float64x4.splat(3.0), e.reduceProduct())

    // Half floats.
    let h = float16x4.fromArray([1.0f16, 2.5f16, 65504.0f16, -0.125f16])
    println("{:?} {:?} {}", h + h, h * h, h.reduceSum())
    let bh = bfloat16x8.splat(3.0bf16) / bfloat16x8.splat(7.0bf16)
    println("{:?} {}", bh, bh.reduceMax())

    // Integers wrap lane by lane, as `wrappingAdd` does.
    let i8s = int8x16.fromArray([127, -128, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, -1])
    let ones = int8x16.splat(1)
    println("{:?}", i8s + ones)
    println("{:?}", i8s - ones)
    println("{:?} {}", i8s * int8x16.splat(3), i8s.reduceSum())
    let u8s = uint8x16.splat(200) + uint8x16.splat(100)
    println("{:?} {}", u8s, u8s.reduceMax())
    let i16s = int16x8.fromArray([32767, -32768, 300, -300, 1, 2, 3, 4])
    println("{:?} {:?}", i16s + i16s, i16s * i16s)
    let i32s = int32x4.fromArray([2147483647, -2147483648, 65536, -7])
    println("{:?} {:?} {:?}", i32s + i32s, i32s * i32s, i32s - int32x4.splat(1))
    println("{:?} {:?} {:?}", i32s / int32x4.splat(3), i32s % int32x4.splat(3), -i32s)
    println("{:?} {:?} {:?}", i32s & int32x4.splat(0xFF), i32s | int32x4.splat(1), i32s ^ int32x4.splat(-1))
    println("{:?} {}", !i32s, i32s.reduceProduct())
    let u32s = uint32x4.fromArray([4000000000, 1, 2, 3])
    println("{:?} {:?} {}", u32s + u32s, u32s.min(uint32x4.splat(2)), u32s.reduceSum())
    let i64s = int64x2.fromArray([9223372036854775807, -5])
    println("{:?} {:?} {}", i64s + i64s, i64s * i64s, i64s.reduceMin())
    let u64s = uint64x4.fromArray([1, 2, 3, 18446744073709551615])
    println("{:?} {}", u64s + u64s, u64s.reduceSum())
    let i16x3s = int16x3.fromArray([1, -2, 3])
    println("{:?} {}", i16x3s.max(int16x3.splat(0)), i16x3s.reduceProduct())

    // Compound assignment, indexing, equality, Default.
    var acc = float32x4.default()
    var k = 0
    while k < 4 {
        acc += float32x4.splat(k as float32)
        acc[k as uint] *= 10.0
        k += 1
    }
    println("{:?} {} {}", acc, acc == acc, acc == float32x4.splat(0.0))
    println("{:?} {}", acc.clamp(float32x4.splat(10.0), float32x4.splat(40.0)), float32x4.LEN)

    // Vectors in const eval.
    const SUM: float32 = float32x4.fromArray([1.0, 2.0, 3.0, 4.0]).reduceSum()
    println("{}", SUM)
}
