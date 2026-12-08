//@ compile-flags: -Z parse-only
//! Rust's inner doc comments.
//~^ ERROR Vertex has no `//!` doc comments
// Vertex documents a package with `///` above `package` (exception 9), so
// `//!` and `/*!` are errors that say so.

/*! Block form. */
//~^ ERROR Vertex has no `/*!` doc comments
package main

func main() {
    //! Not at the top of a file either.
    //~^ ERROR Vertex has no `//!` doc comments
    let x = 1
}
