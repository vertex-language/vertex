/// The program's start (`std/rt`, Rust's `std::rt`): what runs around
/// `main`. The compiler's C `main` calls `langStart`, or `langStartAsync`
/// for an `async func main`.
package rt

import { Future } from "core/future"
import { Termination } from "std/process"
import { blockOn, setWorkerThreads } from "std/task"
@cfg(target_os = "windows")
import { null } from "core/ptr"
@cfg(target_os = "windows")
import "std/sys"
@cfg(target_os = "windows")
import { markMainThread } from "std/thread"

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func signal(sig: c_int, handler: uint) -> uint
}

/// `SIGPIPE` is 13 on Linux, Android and macOS.
@cfg(not(target_os = "windows"))
const SIGPIPE: c_int = 13
/// `SIG_IGN`.
@cfg(not(target_os = "windows"))
const SIG_IGN: uint = 1

/// Before `main`: a write to a closed pipe or socket fails with
/// `BrokenPipe` instead of killing the process, as in Rust.
@cfg(not(target_os = "windows"))
func init() {
    let _ = unsafe { signal(SIGPIPE, SIG_IGN) }
}

/// Before `main`: nothing on Windows, where a closed pipe is an error, not
/// a signal.
@cfg(target_os = "windows")
func init() {}

// Windows starts a program at its image's entry point, with no arguments,
// and the process ends when the entry point calls `ExitProcess`. This is
// that entry point, as the C runtime's `mainCRTStartup` is in programs
// linked with it: it runs the program's `main` (which calls the `start`
// lang item) and exits with what it returns. Arguments come from
// `GetCommandLineW` (`env.args()`), not `argc` and `argv`.
@cfg(target_os = "windows")
unsafe extern "C" {
    @linkName("main")
    func programMain(argc: c_int, argv: *const *const uint8) -> c_int
}

@cfg(target_os = "windows")
@unsafe(exportName = "mainCRTStartup")
public unsafe extern "C" func windowsStart() -> uint32 {
    markMainThread()
    let code = unsafe { programMain(0, null<*const uint8>()) }
    unsafe { sys.ExitProcess(code as uint32) }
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
