// An `async func(...)` literal is a function value that returns a future:
// calling it runs nothing until the future is awaited. A written `-> T` is
// the future's output.

package main

import "task"

async func apply<F: Future<Output = int32>>(f: func(int32) -> F, x: int32) -> int32 {
    f(x).await
}

async func main() {
    let handle = task.spawn(async func() {
        println("spawned")
    }())
    handle.await

    let base = 10
    let add = async func(x: int32) -> int32 { x + base }
    let pending = add(5)
    println("before await")
    println("{}", pending.await)

    println("{}", apply(async func(x) { x * 2 }, 21).await)

    let name = String.from("vertex")
    let greet = async func(greeting: string) -> string { format("{greeting}, {name}") }
    println("{}", greet(String.from("hello")).await)
}
