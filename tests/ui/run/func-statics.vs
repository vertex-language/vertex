//@ run-pass
// A `static` can hold a `func()` value: a named function or a function
// literal, alone or inside another type.

package main

func seven() -> int32 { 7 }

static F: func() -> int32 = seven
static G: Option<func() -> int32> = Option.Some(seven)
static H: func() -> int32 = func() { 42 }

func main() {
    println("F={}", F())
    match G {
        Option.Some(f) => println("G={}", f())
        Option.None => println("G=None")
    }
    println("H={}", H())
}
