//@ check-pass
// Calling a `*Blocking` function or method directly inside an `async` context
// triggers the `blockingInAsync` warning, unless wrapped in a synchronous
// closure (such as `task.spawnBlocking`) or silenced with `@allow(blockingInAsync)`.

package main

import "fs"
import "task"

async func badAsync() {
    let _ = fs.readTextBlocking("x.txt") //~ WARN blocking call
    let _ = task.spawnBlocking(func() {
        let _ = fs.readTextBlocking("x.txt")
    }).await
}

@allow(blockingInAsync)
async func allowedAsync() {
    let _ = fs.readTextBlocking("x.txt")
}

func syncCaller() {
    let _ = fs.readTextBlocking("x.txt")
    let _ = async {
        let _ = fs.readTextBlocking("x.txt") //~ WARN blocking call
    }
}

func main() {}
