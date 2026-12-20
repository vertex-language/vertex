//@ compile-flags: -Z parse-only
// Forms from Python, Mojo, Swift and Rust that Vertex doesn't have: each
// error says what to write instead.

package main

func bareRaises() raises { } //~ ERROR `raises` needs the type of the error

func bareRaisesArrow() raises -> int { 1 } //~ ERROR `raises` needs the type of the error

func swapped() -> int raises E { 1 } //~ ERROR `raises` goes before the `->`

func functionError() raises func(int) -> int { 1 } //~ ERROR a function type used as an error type needs parentheses

func bareRaise() raises E {
    try { f()? } except err {
        raise //~ ERROR `raise` needs an error
    }
}

func raiseFrom() raises E {
    raise a from b //~ ERROR `raise` has no `from`
}

func exceptAs() {
    try { f()? } except E as err { } //~ ERROR `except` can't filter errors by type
}

func exceptType() {
    try { f()? } except ConfigError { } //~ ERROR `except` can't filter errors by type
}

func exceptUnderscore() {
    try { f()? } except _ { } //~ ERROR expected a name or `{`, found keyword `_`
}

func severalExcepts() {
    try { f()? } except a { } except b { } //~ ERROR a `try` has exactly one `except`
}

func tryElse() {
    try { f()? } except { } else { } //~ ERROR a `try` has no `else`
}

func tryFinally() {
    try { f()? } except { } finally { } //~ ERROR a `try` has no `finally`
}

func tryWithoutExcept() {
    try { f()? } //~ ERROR a `try` needs an `except`
}

func trySwift() {
    let a = try f() //~ ERROR Vertex has no `try` before an expression
    let b = try? f() //~ ERROR Vertex has no `try?`
    let c = try! f() //~ ERROR Vertex has no `try!`
}

kernel func saxpy(a: float32) raises E { } //~ ERROR a `kernel func` can't have `raises`
