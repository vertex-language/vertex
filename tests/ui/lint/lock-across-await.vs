//@ check-pass
// Holding a blocking `sync.MutexGuard` across `.await` triggers the
// `lockAcrossAwait` warning. Dropping it before `.await`, using `task.Mutex`,
// or annotating with `@allow(lockAcrossAwait)` does not warn.

package main

import "sync"
import "task"

async func badLock(m: &sync.Mutex<int32>) {
    var g = m.lock()
    task.yieldNow().await //~ WARN blocking lock guard
    *g += 1
}

async func goodDropBeforeAwait(m: &sync.Mutex<int32>) {
    {
        var g = m.lock()
        *g += 1
    }
    task.yieldNow().await
}

async func goodAsyncMutex(m: &task.Mutex<int32>) {
    var g = m.lock().await
    task.yieldNow().await
    *g += 1
}

@allow(lockAcrossAwait)
async func allowedLock(m: &sync.Mutex<int32>) {
    var g = m.lock()
    task.yieldNow().await
    *g += 1
}

func main() {}
