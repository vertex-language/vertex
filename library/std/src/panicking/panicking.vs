//! What happens when the program panics (Rust's `std::panicking`).
//!
//! The handler prints `thread 'main' panicked at file:line:column:` and the
//! message to the standard error stream (`'<unnamed>'` for a thread spawned
//! without a name), then exits with status 101, which is what a Rust
//! program's panic in `main` exits with.
//!
//! Vertex doesn't unwind yet, so nothing is dropped on the way out, and a
//! panic on any thread ends the whole process. In Rust only that thread
//! ends, and `join` returns the panic as an error.

package panicking

import { PanicInfo } from "core/panic"
import { Option } from "core/option"
import { current } from "std/thread"

unsafe extern "C" {
    func exit(status: c_int) -> never
    func abort() -> never
}

/// Whether a panic is being handled: a panic inside the handler (while
/// printing, say) aborts instead of printing again.
static var PANICKING: bool = false

@panicHandler
func beginPanicHandler(info: &PanicInfo) -> never {
    unsafe {
        if PANICKING {
            eprintln("thread panicked while processing panic. aborting.")
            abort()
        }
        PANICKING = true
    }
    let thread = current()
    let name = match thread.name() {
        Option.Some(n) => n
        Option.None => "<unnamed>"
    }
    eprintln("thread '{name}' {info}")
    unsafe { exit(101) }
}
