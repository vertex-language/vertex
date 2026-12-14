// A library's operator impl with a primitive on the left (`2.0 * &v`,
// `3 << amount`): the built-in operators cover only a number and the same
// number, so the rest go to impls, as Rust's do.
package main

import { Mul, Sub, Shl } from "ops"

struct Vec2 {
    x: float32
    y: float32
}

implement<a> Mul<&a Vec2> for float32 {
    type Output = Vec2
    func mul(self, v: &a Vec2) -> Vec2 { Vec2 { x: self * v.x, y: self * v.y } }
}

implement Sub<Vec2> for float32 {
    type Output = Vec2
    func sub(self, v: Vec2) -> Vec2 { Vec2 { x: self - v.x, y: self - v.y } }
}

struct Amount {
    bits: uint32
}

implement Shl<Amount> for uint64 {
    type Output = uint64
    func shl(self, a: Amount) -> uint64 { self << a.bits }
}

func main() {
    let v = Vec2 { x: 1.5, y: -2.0 }
    let w = 2.0 * &v
    println("{} {}", w.x, w.y)
    let k: float32 = 10.0
    let d = k - w
    println("{} {}", d.x, d.y)
    println("{}", 3u64 << Amount { bits: 4 })
    // The built-in operators still apply to numbers.
    println("{} {}", 2.0f32 * 4.0, 7 - 2)
}
