// A 128-bit integer next to another scalar, passed to functions and returned
// from them. Both halves have to arrive.

package coretests_tests

@derive(Clone, Copy, PartialEq, Debug)
struct Tagged { tag: uint8; n: int128 }

@inline(never)
func some(n: int128) -> Option<int128> { Some(n) }

@inline(never)
func unwrapped(n: Option<int128>) -> int128 { n.unwrapOr(0) }

@inline(never)
func swap(p: (uint128, uint128)) -> (uint128, uint128) { (p.1, p.0) }

@inline(never)
func bump(t: Tagged, by: int128) -> Tagged { Tagged { tag: t.tag + 1, n: t.n + by } }

@inline(never)
func call(f: func(int128) -> Option<int128>, n: int128) -> Option<int128> { f(n) }

trait Give {
    func give(&self) -> Option<uint128>
}

implement Give for uint128 {
    func give(&self) -> Option<uint128> { Some(*self) }
}

@test
func widePairs() {
    for n in [0, 1, -1, -7, int128.MAX, int128.MIN, 1 << 64, -(1 << 64)] {
        let n: int128 = n
        assertEq(some(n), Some(n))
        assertEq(unwrapped(some(n)), n)
        assertEq(call(some, n), Some(n))
        assertEq(bump(Tagged { tag: 1, n: n }, 0), Tagged { tag: 2, n: n })
        assertEq(format("{n}").parse<int128>().unwrap(), n)
    }
    assertEq(unwrapped(None), 0)
    assertEq(swap((uint128.MAX, 5)), (5, uint128.MAX))
    let giver: &dyn Give = &(uint128.MAX - 1)
    assertEq(giver.give(), Some(uint128.MAX - 1))
}

@test
func wideArithmetic() {
    let n: int128 = -7
    assertEq(n.checkedMul(10), Some(-70))
    assertEq(n.checkedSub(int128.MAX), None)
    assertEq(n.overflowingMul(10), (-70, false))
    assertEq(int128.MIN.checkedSub(1), None)
    assertEq("170141183460469231731687303715884105728".parse<int128>().isErr(), true)
}
