//@ check-pass
//@ compile-flags: -Z unpretty=ast
// Where `error`, `nil` and `if err != nil` can be written.

package main

import "error"

func typed(a: int) -> (int, error<E>) { a }
func any(a: int) -> (int, error) { a }
func several(a: int) -> (int, string, error) { (a, "a") }
func trailing() -> (int, error<E>,) { 1 }
func void(a: int) -> error { }
func voidTyped(a: int) -> error<a.b.E> { }
async func waits() -> (int, error) { 1 }
func bound<F: Fn(int) -> (int, error<E>), G: FnMut() -> error>(f: F, g: G) where F: Send { }
func callback(cb: func(int) -> (B, error<A>)) -> (D, error<C>) { cb(1)? }
func pointer(f: unsafe extern "C" func(int) -> error<E>) { }
func functionError() -> (int, error<func(int) -> int>) { 1 }
func nested(v: Vec<(int, error)>, o: Option<error>) -> (Vec<Vec<(int, error<E>)>>, error) { v }

// A package and its items can still be called `error`.
func inPackage(e: error.AnyError) -> (int, error<error.AnyError>) { 1 }

trait Store {
    func get(&self, k: int) -> (int, error<E>)
    func put(&self, k: int) -> error
}

struct Button {
    onClick: func(uint32) -> error<E>
    error: string
}

func expressions(a: int) -> (int, error) {
    let f = func(x: int) -> (int, error) { x }
    let g = func(x) -> (_, error<E>) { x }
    let h = async func() -> error { }
    if a == 0 { return (nil, E.Zero) }
    let (x, err) = f(1)
    if err != nil {
        return (nil, error("no {a}: {}", err))
    }
    let err: Outcome = h(x)
    if err != nil { log.error("{err}") } else { x }
    let error = 1
    match a { 0 => return (nil, E.Zero); _ => error }
}
