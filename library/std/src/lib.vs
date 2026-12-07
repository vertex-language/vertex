//! The Vertex Standard Library (`std`).
//!
//! What a program gets without asking: printing, and (as they arrive)
//! files, threads, processes, networking and the async runtime. Bare import
//! paths look in `std` first, then in `alloc` and `core`, as Rust's `std`
//! re-exports their modules.
//!
//! The OS layer is POSIX (macOS, Linux, Android). Windows has none yet: its
//! builds take the Darwin constants so code still compiles, but `fs`,
//! `thread`, `sync` and `time` won't link or run there until a Windows
//! layer exists.

package std
