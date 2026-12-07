//@ run-fail
// A panic inside `@trackCaller` functions reports where the outermost of
// them was called, as Rust's `#[track_caller]` does: the `outer(-1)` call
// in `main`, not the `panic` in `check`.

package main

@trackCaller
func check(n: int32) -> int32 {
    if n < 0 {
        panic("negative: {n}")
    }
    n
}

@trackCaller
func outer(n: int32) -> int32 {
    check(n)
}

func main() {
    println("{}", outer(1))
    outer(-1)
}
