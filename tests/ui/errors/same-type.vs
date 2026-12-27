//@ check-pass
// `(T, error<E>)` is `Result<T, E>`, wherever either is written, and `error`
// is `AnyError`.

package main

import "io"
import { AnyError } from "error"

type Outcome<T> = Result<T, io.Error>

trait Store {
    func get(&self, k: int) -> (int, error<string>)
    func put(&self, k: int) -> Result<(), string>
}

struct Mem

implement Store for Mem {
    func get(&self, k: int) -> Result<int, string> { Ok(k) }
    func put(&self, k: int) -> error<string> { if k < 0 { return "negative".toString() } }
}

func alias() -> Outcome<int> { Ok(1) }
func viaAlias() -> (int, error<io.Error>) { alias()? }

func takes(f: func(int) -> (int, error<string>)) -> (int, error<string>) { f(1)? }
func takesResult(f: func(int) -> Result<int, string>) -> (int, error<string>) { f(1)? }
func bound<F: Fn(int) -> error<string>>(f: F) -> Result<(), string> { f(1) }
func one(n: int) -> (int, error<string>) { n }
func nothing(n: int) -> error<string> { }

func uses() -> error<string> {
    takes(one)?
    takesResult(one)?
    bound(nothing)?
    // A literal that doesn't say it returns an `error` doesn't wrap.
    takes(func(n) { Ok(n) })?
    takes(func(n) -> (int, error<string>) { n })?
    takes(func(n) -> (_, error<string>) { n })?
    let r: Result<int, string> = one(1)
    let same: (int, error<string>) = one(1)
    let list: Vec<(int, error<string>)> = vec[one(1), r, same]
    let nested: Result<Result<int, io.Error>, string> = twice()
}

struct Last {
    error: Option<error>
    outcome: (int, error)
}

func any(e: AnyError) -> error { return e }
func anyBack(e: Option<error>) -> Option<AnyError> { e }
func store() -> Last { Last { error: None, outcome: Ok(1) } }

// Wraps exactly once, whatever the body's type.
func twice() -> ((int, error<io.Error>), error<string>) { alias() }
func maybe(b: bool) -> (Option<int>, error<string>) {
    if b { return None }
    Some(1)
}
