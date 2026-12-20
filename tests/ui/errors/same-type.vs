//@ check-pass
// `raises E -> T` is `-> Result<T, E>`, wherever either is written.

package main

import "io"

type Outcome<T> = Result<T, io.Error>

trait Store {
    func get(&self, k: int) raises string -> int
    func put(&self, k: int) -> Result<(), string>
}

struct Mem

implement Store for Mem {
    func get(&self, k: int) -> Result<int, string> { Ok(k) }
    func put(&self, k: int) raises string { if k < 0 { raise "negative".toString() } }
}

func alias() -> Outcome<int> { Ok(1) }
func viaAlias() raises io.Error -> int { alias()? }

func takes(f: func(int) raises string -> int) raises string -> int { f(1)? }
func takesV1(f: func(int) -> Result<int, string>) raises string -> int { f(1)? }
func bound<F: Fn(int) raises string>(f: F) -> Result<(), string> { f(1) }
func one(n: int) raises string -> int { n }
func nothing(n: int) raises string { }

func uses() raises string {
    takes(one)?
    takesV1(one)?
    bound(nothing)?
    // A literal without `raises` doesn't wrap.
    takes(func(n) { Ok(n) })?
    takes(func(n) raises string { n })?
    let r: Result<int, string> = one(1)
    let nested: Result<Result<int, io.Error>, string> = twice()
}

// Wraps exactly once, whatever the body's type.
func twice() raises string -> Result<int, io.Error> { alias() }
func maybe(b: bool) raises string -> Option<int> {
    if b { return None }
    Some(1)
}
// `raise` is allowed wherever `?` on a `Result` is.
func v1(n: int) -> Result<int, string> {
    if n == 0 { raise "zero".toString() }
    Ok(n)
}
