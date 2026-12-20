//@ check-pass
//@ compile-flags: -Z unpretty=ast
// Where `raises`, `raise` and `try … except` can be written.

package main

func typed(a: int) raises E -> int { a }
func void(a: int) raises E { }
async func waits() raises E -> int { 1 }
func bound<F: Fn(int) raises E -> int, G: FnMut() raises E>(f: F, g: G) where F: Send { }
// `raises` belongs to the parameter list right before it.
func callback(cb: func(int) raises A -> B) raises C -> D { cb(1)? }
func pointer(f: unsafe extern "C" func(int) raises E) { }
// A function type as the error type.
func parens() raises (func(int) -> int) -> int { 1 }

trait Store {
    func get(&self, k: int) raises E -> int
    func put(&self, k: int) raises E
}

struct Button {
    onClick: func(uint32) raises E
    label: string
}

// `raises` and `except` can start a line.
func lines(
    a: int,
)
    raises E
    -> int
{
    try {
        a
    }
    except err {
        0
    }
}

func expressions(a: int) raises E -> int {
    let f = func(x: int) raises E -> int { x }
    let g = func(x) raises E { x }
    let h = async func() raises E { }
    if a == 0 { raise E.Zero }
    let b = f(a).unwrapOrElse(func(_) { raise E.Zero })
    raise a?
    let c = try { f(1)? } except { 2 }
    let d = 1 + try raises E { f(1)? } except err { g(2)? }
    try { f(1)? } except { }
    try { try { f(1)? } except e { raise e } } except e { 1 }
    match a { 0 => raise E.Zero; _ => a }
}
