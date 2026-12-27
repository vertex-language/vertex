// A plain `error` is on the heap, so it's part of `std`.

@noStd
package main

func any(n: int) -> (int, error) { n } //~ ERROR a plain `error` needs the standard library

func typed(n: int) -> (int, error<bool>) {
    if n == 0 { return (nil, true) }
    n
}
