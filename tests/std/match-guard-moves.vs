// A binding that moves is a reference while its arm's guard runs, and moves
// only once the guard holds, as in Rust: an arm whose guard fails leaves the
// value to the arms after it.

package main

enum Token {
    Word(string)
    Number(string)
}

func describe(t: Token) -> string {
    match t {
        Token.Word(w) if w.len() > 3 => format("long {w}")
        Token.Word(w) if w.startsWith("a") => format("a-word {w}")
        Token.Word(w) => w
        other => match other {
            Token.Number(n) => format("number {n}")
            Token.Word(w) => w
        }
    }
}

func main() {
    println("{}", describe(Token.Word("hello".toString())))
    println("{}", describe(Token.Word("an".toString())))
    println("{}", describe(Token.Word("hi".toString())))
    println("{}", describe(Token.Number("42".toString())))
    // A `Copy` binding and a moving one, side by side.
    let pair = (3, "three".toString())
    match pair {
        (n, s) if n > 5 => println("big {n} {s}")
        (n, s) => println("small {n} {s}")
    }
}
