//@ run-pass
//@ no-core-stubs
// A const argument left out in a body is inferred, as a type argument is:
// `Buf { bytes }` and `Buf.new(...)` for a `Buf<const N: uint>` take `N`
// from the array. It used to become an error constant, which failed only at
// code generation.

struct Buf<const N: uint> {
    bytes: [uint8; N]
}

implement<const N: uint> Buf<N> {
    func new(bytes: [uint8; N]) -> Buf<N> { Buf { bytes } }
    func len(&self) -> uint { N }
}

func main() {
    let a: Buf<4> = Buf.new([1, 2, 3, 4])
    let b = Buf<2>.new([7, 9])
    let c = Buf.new([1, 2, 3])
    let d = Buf { bytes: [0; 5] }
    assertEq(a.len(), 4)
    assertEq(b.len(), 2)
    assertEq(c.len(), 3)
    assertEq(d.len(), 5)
}
