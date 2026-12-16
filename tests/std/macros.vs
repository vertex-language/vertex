package main

// `macro` items: repetitions, recursion, hygiene, and calls where an
// expression, statement, item, type or pattern goes.

import "collections"

macro square2($x:expr) { $x * $x }

macro sum {
    () => { 0 }
    ($first:expr $(, $rest:expr)* $(,)?) => { $first + sum($($rest),*) }
}

macro list {
    ($($x:expr),* $(,)?) => {{
        var out = Vec.new()
        $(out.push($x))*
        out
    }}
}

macro table {
    ($($k:expr => $v:expr),* $(,)?) => {{
        var m = collections.BTreeMap.new()
        $(m.insert($k, $v))*
        m
    }}
}

macro newType($name:ident, $t:ty) {
    @derive(Debug, Clone, PartialEq)
    public struct $name($t)

    func (n: &$name) get() -> &$t {
        return &n.0
    }
}

newType(Meters, float64)
newType(Names, Vec<string>)

macro swap($a:ident, $b:ident) {
    let tmp = $a
    $a = $b
    $b = tmp
}

macro pair($t:ty) { ($t, $t) }

func add(p: pair(int32)) -> int32 { return p.0 + p.1 }

macro num($n:pat) { Some($n) }

// `{v}` in the macro's string is the macro's own `v`.
macro show($x:expr) {
    let v = $x
    println("{v}")
}

// A parameter hides a macro of the same name.
func hides(sum: func(int32) -> int32) -> int32 { return sum(5) }

func labels() -> int32 {
    macro leave($e:expr) {
        outer: loop { break outer $e }
    }
    var n = 0
    outer: loop {
        n += leave(1)
        if n == 3 { break outer }
    }
    return n
}

func main() {
    let v = 1
    show(v + 1)
    println("{}", hides(func(x) { x + 1 }))
    println("{}", labels())
    println("{}", square2(1 + 2))
    println("{}", sum(1, 2, 3, 4 * 2))
    println("{:?}", list[1, 2, 3])
    let t = table { "a" => 1, "b" => 2 }
    println("{:?}", t)
    println("{:?} {}", Meters(2.5), Meters(3.5).get())
    var tmp = 1
    var other = 2
    swap(tmp, other)
    println("{tmp} {other}")
    println("{}", add((3, 4)))
    match Some(5) {
        num(1 | 5) => println("one or five")
        _ => println("no")
    }
    let hidden = 10
    macro addHidden($x:expr) { $x + hidden }
    let hidden = 20
    println("{} {hidden}", addHidden(1))
}
