//@ run-pass
// A borrow of a constant temporary lives forever (constant promotion), as
// does one a constant or static directly holds.

package main

struct Point { x: int32; y: &static string }

enum Shape {
    Dot
    At(Point)
}

struct Both {
    names: &static [&static string]
    point: &static Point
}

const names: &static [&static string] = &["a", "b"]
static numbers: &static [int32] = &[1, 2, 3]
const nested: &static [&static [int32]] = &[&[1], &[2, 3], &[]]
const both: Both = Both { names: &["x"], point: &Point { x: 7, y: "seven" } }
const made: &static Point = &makePoint(4)

const func makePoint(x: int32) -> Point {
    Point { x: x, y: "made" }
}

func slice() -> &static [&static string] { &["c", "d", "e"] }
func point() -> &static Point { &Point { x: -1, y: "q" } }
func shape() -> &static Shape { &Shape.At(Point { x: 5, y: "s" }) }
func sum() -> &static int32 { &(1 + 2 * 3) }
func none<T>() -> &static Option<T> { &Option.None }
func empty() -> &static mut [int32] { &mut [] }
func matches(xs: &static mut [int32]) -> bool { if let [] = xs { true } else { false } }
func tuple() -> &static int64 { &(1 as int32, 9 as int64).1 }
func zeros<const N: uint>() -> &static [uint8; N] { &[0; N] }

func same() -> &static int32 {
    var last: &static int32 = &0
    for _ in 0..3 { last = &8 }
    last
}

func takes(fields: &static [&static string]) -> &static string {
    match fields {
        [_, second] => second
        _ => "?"
    }
}

func main() {
    println("{names:?} {numbers:?} {nested:?}")
    println("{:?} {} {}", both.names, both.point.x, both.point.y)
    println("{} {}", made.x, made.y)
    println("{:?} {} {}", slice(), point().x, point().y)
    if let Shape.At(p) = shape() { println("{} {}", p.x, p.y) }
    println("{} {} {}", sum(), none<string>().isNone(), matches(empty()))
    println("{} {:?} {}", tuple(), zeros<4>(), same())
    println("{}", takes(&["one", "two"]))
    // A temporary that changes isn't a constant.
    let n = 3
    var a = [n, 2]
    a[1] = 5
    let b = &[a[0], a[1]]
    println("{b:?}")
}
