// A literal that moves a captured value out is `FnOnce`: calling it moves
// the literal, so it can't be called again. One that only reads its
// captures can be called any number of times.

package main

struct Token {
    id: int64
}

func main() {
    let t = Token { id: 1 }
    let read = func() -> int64 { t.id }
    let a = read()
    let b = read()

    let u = Token { id: 2 }
    let take = func() -> int64 {
        let owned = u
        owned.id
    }
    let c = take()
    let d = take() //~ ERROR use of moved value: `take`
    let _ = a + b + c + d
}
