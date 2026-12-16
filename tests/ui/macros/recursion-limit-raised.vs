// `@recursionLimit(N)` above `package` raises the limit, as Rust's
// `#![recursion_limit = "N"]` does.
@recursionLimit(300)
package main

macro count {
    () => { 0 }
    (x $($rest:tt)*) => { 1 + count($($rest)*) }
}

func main() {
    let n = count(x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x x)
    println("{n}")
}
