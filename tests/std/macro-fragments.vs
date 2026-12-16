package main

// Every fragment kind, macros that make items and macros, and ones that take
// statements, whose line breaks count.

macro idx($v:expr, $i:expr) { $v[$i] }

macro compare($a:expr, $b:expr) { $a < $b }

macro block($b:block) { $b }

macro stmts { { $($s:stmt)* } => { $($s)* } }

macro vis($v:vis struct $n:ident) { $v struct $n }

vis(public struct Alpha)
vis(struct Beta)

macro lits($($l:literal)*) { [$($l),*] }

macro path($p:path) { $p.new() }

macro meta($(@$m:meta)* $n:ident) { $(@$m)* struct $n(int32) }

meta(@derive(Debug, Clone) @derive(PartialEq) Gamma)

macro life($n:ident, $l:lifetime) { func $n<$l>(x: &$l string) -> &$l string { return x } }

life(first, a)

macro count {
    () => { 0 }
    ($head:tt $($tail:tt)*) => { 1 + count($($tail)*) }
}

macro tests($($name:ident: $value:expr,)*) {
    $(
        func $name() -> int32 { return $value }
    )*
}

tests {
    five: 2 + 3,
    six: 6,
}

macro matrix($([$($x:expr),*]),*) { [$([$($x * 10),*]),*] }

macro callback($cb:ident, $($args:tt)*) { $cb($($args)*) }

macro makeMacro($name:ident, $value:expr) {
    macro $name($$x:expr) { $$x + $value }
}

makeMacro(addTen, 10)

macro closure($p:pat, $t:ty => $body:expr) { func($p: $t) -> int32 { $body } }

macro ifTrue($c:expr, $t:expr) { if $c { Some($t) } else { None } }

macro while5($i:ident, $b:block) {
    outer: loop {
        $b
        if $i >= 5 { break outer }
    }
}

macro implementAll($tr:ident for $($t:ty),+) {
    $(implement $tr for $t {
        func describe(&self) -> string { return format("{} {}", stringify($t), self) }
    })+
}

trait Describe { func describe(&self) -> string }
implementAll(Describe for int32, bool)

func main() {
    let v = vec[1, 2, 3]
    println("{}", idx(v, 1))
    println("{}", compare(1 + 1, 2 * 3))
    println("{}", block({ 3 + 4 }))
    stmts {
        let a = 1
        let b = 2
        println("{}", a + b)
    }
    println("{:?}", lits(1 2 -3))
    let s: Vec<int32> = path(Vec)
    println("{}", s.len())
    println("{:?} {}", Gamma(3), Gamma(3) == Gamma(3).clone())
    println("{}", first("life"))
    println("{}", count(a b (c d) [e] "f"))
    println("{} {}", five(), six())
    println("{:?}", matrix([1, 2], [3, 4 + 5]))
    println("{}", callback(count, x y z))
    println("{}", addTen(5) * 2)
    let f = closure((a, b), (int32, int32) => a * b)
    println("{}", f((6, 7)))
    println("{:?}", ifTrue(v.len() == 3, "yes"))
    var i = 0
    while5(i, { i += 2 })
    println("{i}")
    println("{} {}", 5.describe(), true.describe())
    let t = 2 * addTen(1)
    println("{t}")
}
