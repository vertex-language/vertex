//@ run-pass
// A format string's escapes are processed before it is parsed, as in Rust.

package main

func main() {
    println("tab:\t| quote: \" | backslash: \\ | {} | \u{41}", 1)
    println("not a newline: \\n")
}
