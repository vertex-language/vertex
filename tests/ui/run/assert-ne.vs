//@ run-fail
// `assertNe` is Rust's `assert_ne!`.

package main

func main() {
    assertNe(1 + 1, 3)
    assertNe(2 * 2, 4)
}
