// `?` on a `Result` whose error (or value) can't exist.

package main

import { Infallible } from "convert"
func widen(x: int8) -> (int, error<Infallible>) { x.tryInto()? }
func unwraps(x: Result<int, never>) -> (int, error<string>) { x.unwrapOrElse(func(e) { e }) + 1 }
enum Fail { A(int, string); B { x: Infallible; y: int } }
func odd(r: Result<(int, int), Fail>) -> (int, error<Fail>) { let (a, b) = r?; a + b }
func main() {
    println("{:?}", widen(3))
    println("{:?}", unwraps(Ok(1)))
    println("{}", odd(Ok((1, 2))).unwrapOr(0))
    println("{}", odd(Err(Fail.A(4, "x".toString()))).unwrapOr(-1))
    let s: string = "abc".parse<string>().unwrap()
    println("{s}")
}
