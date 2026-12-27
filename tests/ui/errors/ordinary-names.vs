//@ check-pass
// `raises`, `raise`, `try` and `except` mean nothing, and `error` is a name
// wherever it isn't a type or a call with a message.

package main

struct Entry { error: string; try: int }

func raise(except: int) -> int { except }

func main() {
    let raises = raise(1)
    let try = raises + 1
    let error = "an ordinary variable"
    let e = Entry { error: error.toString(), try }
    println("{raises} {} {} {error}", e.error, e.try)
}
