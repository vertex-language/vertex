/// The Vertex Standard Library (`std`).
///
/// What a program gets without asking: printing, and (as they arrive)
/// files, threads, processes, networking and the async runtime. Bare import
/// paths look in `std` first, then in `alloc` and `core`, as Rust's `std`
/// re-exports their modules.
///
/// The OS layer is POSIX on macOS, Linux and Android, and Win32 on Windows
/// (`std/sys`: the system DLLs only, no C runtime but `ucrtbase`). On
/// Windows a file descriptor is the file's or socket's handle, the reactor
/// is `WSAPoll`, and signals are console control events.
package std
