//@ run-pass
//@ compile-flags: --cfg feature="fast" --cfg mode="quiet"
// `cfg(pred)` is Rust's `cfg!`: a `bool` known while compiling.

package main

func main() {
    println("{}", cfg(feature = "fast"))
    println("{}", cfg(feature = "slow"))
    println("{}", cfg(all(feature = "fast", not(feature = "slow"))))
    println("{}", cfg(any(mode = "loud", mode = "quiet")))
    if cfg(test) {
        println("testing")
    } else {
        println("not testing")
    }
}
