/// The program's start (`std/rt`, Rust's `std::rt`): what runs around
/// `main`. The compiler's C `main` calls `langStart`, or `langStartAsync`
/// for an `async func main`.
package rt

import { Future } from "core/future"
import { Termination } from "std/process"
import { blockOn, setWorkerThreads } from "std/task"

unsafe extern "C" {
    func signal(sig: c_int, handler: uint) -> uint
}

/// `SIGPIPE` is 13 on Linux, Android and macOS.
const SIGPIPE: c_int = 13
/// `SIG_IGN`.
const SIG_IGN: uint = 1

/// Before `main`: a write to a closed pipe or socket fails with
/// `BrokenPipe` instead of killing the process, as in Rust.
func init() {
    let _ = unsafe { signal(SIGPIPE, SIG_IGN) }
}

@lang("start")
func langStart<T: Termination>(main: unsafe func() -> T, argc: int, argv: *const *const uint8) -> int {
    init()
    let result = unsafe { main() }
    result.report().toInt32() as int
}

@lang("startAsync")
func langStartAsync<F: Future>(main: unsafe func() -> F, argc: int, argv: *const *const uint8) -> int where F.Output: Termination {
    init()
    let result = blockOn(unsafe { main() })
    result.report().toInt32() as int
}

@lang("startAsyncThreads")
func langStartAsyncThreads<F: Future>(main: unsafe func() -> F, argc: int, argv: *const *const uint8, threads: uint) -> int where F.Output: Termination {
    init()
    setWorkerThreads(threads)
    let result = blockOn(unsafe { main() })
    result.report().toInt32() as int
}
