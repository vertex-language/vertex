package main

import "thread"
import { Arc, Mutex } from "sync"

func main() {
    let total = Arc.new(Mutex.new(0))
    var handles = vec[]
    for _ in 0..4 {
        let total = total.clone()
        handles.push(thread.spawn(func() {
            for _ in 0..25 {
                *total.lock() += 1
            }
        }))
    }
    for h in handles {
        h.join().unwrap()
    }
    println("{}", *total.lock()) // 100
}
