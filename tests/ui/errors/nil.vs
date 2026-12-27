// `nil` is for `err != nil` and `return (nil, err)`, and nothing else.

package main

func value() {
    let x = nil //~ ERROR `nil` isn't a value
}

func argument() {
    println("{}", nil) //~ ERROR `nil` isn't a value
}

func compared(a: Option<int>) -> bool { a == nil } //~ ERROR an error is checked with `if err != nil`

func forNone() -> Option<int> { return nil } //~ ERROR `nil` isn't a value

func lastLine() -> (int, error) {
    (nil, error("no")) //~ ERROR `nil` isn't a value
}
