//@ run-fail
// Called through a `func` value, a `@trackCaller` function reports its own
// definition (from `func`, without the attribute), as Rust's does through
// a function pointer.

package main

@trackCaller
func check(n: int32) -> int32 {
    if n < 0 {
        panic("negative: {n}")
    }
    n
}

func main() {
    let f: func(int32) -> int32 = check
    println("{}", f(3))
    f(-1)
}
