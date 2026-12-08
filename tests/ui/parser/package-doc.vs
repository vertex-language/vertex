//@ run-pass
// A `///` comment above `package` documents the package; one above an item
// documents the item; `//` is an ordinary comment.

/// The package's documentation.
/// It can run over several lines.
package main

/// Documents `main`.
func main() {
    // An ordinary comment.
    let x = 1
}
