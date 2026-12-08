// An `async` block borrows what it captures unless it escapes: one passed
// to `task.spawn` (a `static` future) owns its captures, so two can't both
// take the same value. Async bodies are borrow-checked like any other.

package main

import "task"

struct Token {
    id: int64
}

async func main() {
    // Borrowed: both blocks read `t`, and `t` is still usable after.
    let t = Token { id: 1 }
    let (a, b) = task.join(async { t.id }, async { t.id + 1 }).await
    println("{a} {b} {}", t.id)

    // Owned: the first spawn takes `u`.
    let u = Token { id: 2 }
    let first = task.spawn(async { u.id })
    let second = task.spawn(async { u.id }) //~ ERROR use of moved value: `u`
    println("{} {}", first.await, second.await)
}
