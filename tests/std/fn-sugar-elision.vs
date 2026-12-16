package main

// `Fn(&T)` with its lifetime left out is `for<a> Fn(&a T)`, as in Rust: the
// closure takes a reference of any lifetime, including one to a local.

struct Counter {
    n: int32
}

func each<F: FnMut(&mut Counter) -> bool>(f: F) {
    var f = f
    var c = Counter { n: 0 }
    while f(&mut c) {}
    println("stopped at {}", c.n)
}

func firstWord<F: Fn(&string) -> &string>(f: F) -> String {
    let text = String.from("hello world")
    f(text.asStr()).toString()
}

func apply(f: &dyn Fn(&int32) -> int32) -> int32 {
    let x = 20
    f(&x)
}

func main() {
    each(func(c) {
        c.n += 1
        c.n < 3
    })
    println("{}", firstWord(func(s) { s.split(' ').next().unwrap() }))
    println("{}", apply(&func(x: &int32) { *x * 2 + 2 }))
}
