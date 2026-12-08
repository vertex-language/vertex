package main

import "task"
import "time"
import { Duration, Instant } from "time"

async func brew(drink: &static string, ms: uint64) -> &static string {
    time.sleep(Duration.fromMillis(ms)).await
    drink
}

async func main() {
    let start = Instant.now()
    let (a, b) = task.join(brew("tea", 300), brew("coffee", 200)).await
    println("{a} and {b} in {}ms", start.elapsed().asMillis()) // 300ms, not 500
}
