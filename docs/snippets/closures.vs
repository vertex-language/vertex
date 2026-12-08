package main

func applyTwice<F: Fn(int32) -> int32>(f: F, x: int32) -> int32 {
    f(f(x))
}

func makeAdder(n: int32) -> impl Fn(int32) -> int32 {
    func(x) { x + n }
}

func main() {
    let triple = func(x: int32) { x * 3 }
    println("{}", applyTwice(triple, 2)) // 18

    var count = 0
    var bump = func() { count += 1 }
    bump()
    bump()
    println("{count}") // 2

    let addTen = makeAdder(10)
    println("{}", addTen(5)) // 15
}
