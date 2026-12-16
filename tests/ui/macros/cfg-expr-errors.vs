// `cfg` takes one predicate.

package main

func main() {
    let a = cfg(unix, windows) //~ ERROR `cfg` takes one predicate
    let b = cfg(feature = 1) //~ ERROR expected a string literal
}
