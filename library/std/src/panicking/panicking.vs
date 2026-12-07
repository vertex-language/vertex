//! What happens when the program panics (Rust's `std::panicking`).
//!
//! The handler prints `thread 'main' panicked at file:line:column:` and the
//! message to the standard error stream, then exits with status 101, which
//! is what a Rust program's panic in `main` exits with. Vertex doesn't
//! unwind yet, so nothing is dropped on the way out, and there are no
//! threads yet, so the thread is always `main`.

package panicking

import { PanicInfo } from "core/panic"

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
    eprintln("thread 'main' {info}")
    unsafe { exit(101) }
}
