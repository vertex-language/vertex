//@ run-pass
//@ no-core-stubs
// A number literal under `as` takes the cast's type when it is a number
// type (rustc's `ExpectCastableToType`), so `0x8f1bbcdc as uint32` is a
// `uint32` and not an out-of-range `int32`.

func main() {
    let b: uint32 = 3
    let (f, k) = if b > 2 { (b, 0x8f1bbcdc as uint32) } else { (b, 0xca62c1d6 as uint32) }
    assertEq(f, 3)
    assertEq(k, 2400959708)
    assertEq(0xffffffffffffffff as uint64, 18446744073709551615)
    assertEq(-1 as int8, -1)
    assertEq(2.5 as int32, 2)
    assertEq(3 as float64, 3.0)
}
