package main

func main() {
    let a: int32 = -17
    let b: int32 = 5
    println("{} {} {} {} {}", a + b, a - b, a * b, a / b, a % b)
    let x: uint8 = 200
    // A literal under `as` takes the cast's type (`-1 as uint32` is an
    // error, as in rustc), so the wrapping casts go through variables.
    let minusOne: int32 = -1
    let big: int32 = 300
    println("{} {} {}", x as int8, minusOne as uint32, big as uint8)
    let max: int64 = 9223372036854775807
    println("{} {}", max as float64, 3.99 as int32)
    println("{} {} {}", (1 as uint32) << 5, (0xF0 as uint8) >> 4, !(0 as uint16))
    println("{} {}", -7 >> 1, 7 & 3 | 8 ^ 1)
    println("{} {}", 'A' as uint32, (97 as uint8) as char)
    let big: uint64 = 1 << 40
    println("{big}")
}
