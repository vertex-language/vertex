/// Input and output (`io`): for now, the standard output and error streams
/// that `print`, `println`, `eprint` and `eprintln` write to.
package io

import { FormatArguments, Write, Error as FmtError, Result as FmtResult, write as fmtWrite } from "core/fmt"
import { fromRawParts } from "core/slice"
import { fromUtf8Unchecked } from "core/str"
@cfg(target_os = "windows")
import { nullMut } from "core/ptr"
@cfg(target_os = "windows")
import "std/sys"

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func write(fd: c_int, buf: *const uint8, count: uint) -> int
}

// Windows has no file descriptors: `std` keeps passing an `int`, which is
// 0, 1 or 2 for the standard streams and otherwise a `HANDLE` (whose value
// always fits in 32 bits). These are `write`, `read` and `isatty` on them.

/// Writes up to `count` bytes, as POSIX `write`: the count written, or -1
/// with the error in `GetLastError`. A console gets UTF-16 through
/// `WriteConsoleW`, so text shows whatever the console's code page.
@cfg(target_os = "windows")
internal unsafe func write(fd: c_int, buf: *const uint8, count: uint) -> int {
    let h = sys.fdHandle(fd)
    if h == 0 || h == sys.INVALID_HANDLE_VALUE {
        // No console and no redirection (a GUI program): nowhere to write,
        // and nothing lost.
        return count as int
    }
    if sys.isConsole(h) {
        return if sys.writeConsole(h, unsafe { fromRawParts(buf, count) }) { count as int } else { -1 }
    }
    let chunk: uint32 = if count > 0x4000_0000 { 0x4000_0000 } else { count as uint32 }
    var written: uint32 = 0
    if unsafe { sys.WriteFile(h, buf, chunk, &mut written as *mut uint32, nullMut<uint8>()) } == 0 {
        return -1
    }
    written as int
}

/// Writes all of `bytes` to the file descriptor `fd`.
func writeAll(fd: c_int, bytes: &[uint8]) -> bool {
    var p = bytes.asPtr()
    var left = bytes.len()
    while left > 0 {
        let n = unsafe { write(fd, p, left) }
        if n <= 0 {
            return false
        }
        p = unsafe { p.add(n as uint) }
        left -= n as uint
    }
    true
}

/// A stream writer that collects one `print` call's text and writes it in
/// as few system calls as it can (Rust's stdout is line-buffered).
struct StreamWriter {
    fd: c_int
    buf: [uint8; 1024]
    len: uint
    failed: bool
}

implement StreamWriter {
    func new(fd: c_int) -> StreamWriter {
        StreamWriter { fd, buf: [0; 1024], len: 0, failed: false }
    }

    func flush(&mut self) {
        if self.len > 0 {
            let pending = unsafe { fromRawParts(self.buf.asPtr(), self.len) }
            if !writeAll(self.fd, pending) {
                self.failed = true
            }
            self.len = 0
        }
    }
}

implement Write for StreamWriter {
    func writeStr(&mut self, s: &string) -> FmtResult {
        let bytes = s.asBytes()
        if self.len + bytes.len() > 1024 {
            self.flush()
        }
        if bytes.len() > 1024 {
            if !writeAll(self.fd, bytes) {
                self.failed = true
            }
        } else {
            var i: uint = 0
            while i < bytes.len() {
                self.buf[self.len + i] = bytes[i]
                i += 1
            }
            self.len += bytes.len()
        }
        if self.failed { Err(FmtError) } else { Ok(()) }
    }
}

func printTo(fd: c_int, args: FormatArguments, label: &string) {
    var out = StreamWriter.new(fd)
    let r = fmtWrite(&mut out, args)
    out.flush()
    if r.isErr() || out.failed {
        // Read errno before anything else can change it.
        let e = Error.lastOsError()
        panic("failed printing to {label}: {e}")
    }
}

/// `print` and `println` (Rust's `std::io::_print`).
@lang("print")
public func printArgs(args: FormatArguments) {
    printTo(1, args, "stdout")
}

/// `eprint` and `eprintln` (Rust's `std::io::_eprint`).
@lang("eprint")
public func eprintArgs(args: FormatArguments) {
    printTo(2, args, "stderr")
}
