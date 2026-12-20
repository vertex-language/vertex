//@ check-pass
//@ add-core-stubs
// A statement that drops a `@mustUse` value, or what a `@mustUse` function
// returns, is warned about (Rust's `unused_must_use`).

package main

@mustUse("this `Handle` must be closed")
struct Handle {
    fd: int32
}

@mustUse
struct Token

func open() -> Handle { Handle { fd: 3 } }

func token() -> Token { Token }

@mustUse("the sum is the point")
func total(a: int32, b: int32) -> int32 { a + b }

func plain() -> int32 { 1 }

func main() {
    open() //~ WARN unused `Handle` that must be used
    token() //~ WARN unused `Token` that must be used
    total(1, 2) //~ WARN unused return value of `total` that must be used
    (func(x: int32) -> int32 { x }) //~ WARN unused function literal that must be used
    plain()
    let _ = open()
    let h = open()
    if h.fd == 3 { token() } else { token() } //~ WARN unused `Token` that must be used
    //~^ WARN unused `Token` that must be used
}
