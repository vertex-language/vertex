// Blocking I/O traits, standard streams, and buffered readers/writers (`std/io`).

package io

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Drop } from "core/ops"
import { Iterator } from "core/iter"
import { fromRawParts, fromRawPartsMut } from "core/slice"
import { fromUtf8 } from "core/str"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"
@cfg(target_os = "windows")
import { nullMut } from "core/ptr"
@cfg(target_os = "windows")
import "std/sys"

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func read(fd: c_int, buf: *mut uint8, count: uint) -> int
    func isatty(fd: c_int) -> c_int
}

/// Reads up to `count` bytes, as POSIX `read` (see `write` in io.vs for
/// what `fd` is on Windows): the count read, 0 at the end, or -1. A console
/// is read as UTF-16 and returned as UTF-8; a closed pipe is the end.
@cfg(target_os = "windows")
internal unsafe func read(fd: c_int, buf: *mut uint8, count: uint) -> int {
    let h = sys.fdHandle(fd)
    if h == 0 || h == sys.INVALID_HANDLE_VALUE {
        return 0
    }
    if sys.isConsole(h) {
        return unsafe { sys.readConsole(h, buf, count) }
    }
    let chunk: uint32 = if count > 0x4000_0000 { 0x4000_0000 } else { count as uint32 }
    var got: uint32 = 0
    if unsafe { sys.ReadFile(h, buf, chunk, &mut got as *mut uint32, nullMut<uint8>()) } == 0 {
        let e = unsafe { sys.GetLastError() }
        if e == sys.ERROR_BROKEN_PIPE || e == sys.ERROR_HANDLE_EOF {
            return 0
        }
        return -1
    }
    got as int
}

/// Whether `fd` is a console, as POSIX `isatty`.
@cfg(target_os = "windows")
internal unsafe func isatty(fd: c_int) -> c_int {
    if sys.isConsole(sys.fdHandle(fd)) { 1 } else { 0 }
}

/// Blocking byte reader (Rust's `std::io::Read`, `Blocking` suffix per Vertex convention).
public trait BlockingReader {
    /// Pulls some bytes from this source into `buf`, returning how many bytes were read.
    /// Returns `Ok(0)` on EOF.
    func readBlocking(&mut self, buf: &mut [uint8]) -> Result<uint>

    /// Reads all bytes until EOF, appending them to `out`.
    func readToEndBlocking(&mut self, out: &mut Vec<uint8>) -> Result<uint> {
        var total: uint = 0
        var chunk: [uint8; 4096] = [0; 4096]
        loop {
            match self.readBlocking(&mut chunk) {
                CoreResult.Ok(0) => return CoreResult.Ok(total)
                CoreResult.Ok(n) => {
                    var i: uint = 0
                    while i < n {
                        out.push(chunk[i])
                        i += 1
                    }
                    total += n
                }
                CoreResult.Err(e) => {
                    if e.kind() == ErrorKind.Interrupted {
                        continue
                    }
                    return CoreResult.Err(e)
                }
            }
        }
    }

    /// Reads all bytes until EOF and appends them as UTF-8 to `out`.
    func readToStringBlocking(&mut self, out: &mut string) -> Result<uint> {
        var bytes: Vec<uint8> = Vec.new()
        let n = self.readToEndBlocking(&mut bytes)?
        match fromUtf8(bytes.asSlice()) {
            CoreResult.Ok(s) => {
                out.pushStr(s)
                CoreResult.Ok(n)
            }
            CoreResult.Err(_) => CoreResult.Err(Error.fromStatic(ErrorKind.InvalidData, "stream did not contain valid UTF-8"))
        }
    }

    /// Reads the exact number of bytes required to fill `buf`.
    func readExactBlocking(&mut self, buf: &mut [uint8]) -> Result<()> {
        var offset: uint = 0
        let total = buf.len()
        while offset < total {
            let rem = unsafe { fromRawPartsMut(buf.asMutPtr().add(offset), total - offset) }
            match self.readBlocking(rem) {
                CoreResult.Ok(0) => return CoreResult.Err(Error.fromStatic(ErrorKind.UnexpectedEof, "failed to fill whole buffer"))
                CoreResult.Ok(n) => { offset += n }
                CoreResult.Err(e) => {
                    if e.kind() == ErrorKind.Interrupted {
                        continue
                    }
                    return CoreResult.Err(e)
                }
            }
        }
        CoreResult.Ok(())
    }
}

/// Blocking byte writer (Rust's `std::io::Write`, `Blocking` suffix per Vertex convention).
public trait BlockingWriter {
    /// Writes a buffer into this writer, returning how many bytes were written.
    func writeBlocking(&mut self, buf: &[uint8]) -> Result<uint>

    /// Flushes this output stream, ensuring all intermediately buffered contents reach their destination.
    func flushBlocking(&mut self) -> Result<()>

    /// Attempts to write an entire buffer into this writer.
    func writeAllBlocking(&mut self, buf: &[uint8]) -> Result<()> {
        var offset: uint = 0
        let total = buf.len()
        while offset < total {
            let rem = unsafe { fromRawParts(buf.asPtr().add(offset), total - offset) }
            match self.writeBlocking(rem) {
                CoreResult.Ok(0) => return CoreResult.Err(Error.fromStatic(ErrorKind.WriteZero, "failed to write whole buffer"))
                CoreResult.Ok(n) => { offset += n }
                CoreResult.Err(e) => {
                    if e.kind() == ErrorKind.Interrupted {
                        continue
                    }
                    return CoreResult.Err(e)
                }
            }
        }
        CoreResult.Ok(())
    }
}

implement<a, R: BlockingReader + ?Sized> BlockingReader for &a mut R {
    func readBlocking(&mut self, buf: &mut [uint8]) -> Result<uint> { (**self).readBlocking(buf) }
}

implement<a, W: BlockingWriter + ?Sized> BlockingWriter for &a mut W {
    func writeBlocking(&mut self, buf: &[uint8]) -> Result<uint> { (**self).writeBlocking(buf) }
    func flushBlocking(&mut self) -> Result<()> { (**self).flushBlocking() }
    func writeAllBlocking(&mut self, buf: &[uint8]) -> Result<()> { (**self).writeAllBlocking(buf) }
}

/// Reading a byte slice takes bytes off its front (Rust's `Read for &[u8]`).
implement<a> BlockingReader for &a [uint8] {
    func readBlocking(&mut self, buf: &mut [uint8]) -> Result<uint> {
        let n = if buf.len() < self.len() { buf.len() } else { self.len() }
        buf[..n].copyFromSlice(&self[..n])
        *self = &self[n..]
        CoreResult.Ok(n)
    }
}

/// Writing to a `Vec` appends to it (Rust's `Write for Vec<u8>`).
implement BlockingWriter for Vec<uint8> {
    func writeBlocking(&mut self, buf: &[uint8]) -> Result<uint> {
        self.extendFromSlice(buf)
        CoreResult.Ok(buf.len())
    }

    func flushBlocking(&mut self) -> Result<()> { CoreResult.Ok(()) }

    func writeAllBlocking(&mut self, buf: &[uint8]) -> Result<()> {
        self.extendFromSlice(buf)
        CoreResult.Ok(())
    }
}

/// Copies the entire contents of `reader` into `writer`.
public func copyBlocking<R: BlockingReader, W: BlockingWriter>(reader: &mut R, writer: &mut W) -> Result<uint64> {
    var total: uint64 = 0
    var buf: [uint8; 8192] = [0; 8192]
    loop {
        match reader.readBlocking(&mut buf) {
            CoreResult.Ok(0) => return CoreResult.Ok(total)
            CoreResult.Ok(n) => {
                let slice = unsafe { fromRawParts(buf.asPtr(), n) }
                writer.writeAllBlocking(slice)?
                total += n as uint64
            }
            CoreResult.Err(e) => {
                if e.kind() == ErrorKind.Interrupted {
                    continue
                }
                return CoreResult.Err(e)
            }
        }
    }
}

/// Handle to the standard input stream of the current process.
public struct Stdin

/// Returns a handle to standard input.
public func stdin() -> Stdin { Stdin }

implement Stdin {
    /// Returns `true` if standard input is connected to a terminal / TTY.
    public func isTerminal(&self) -> bool {
        unsafe { isatty(0) != 0 }
    }
}

implement BlockingReader for Stdin {
    func readBlocking(&mut self, buf: &mut [uint8]) -> Result<uint> {
        let n = unsafe { read(0, buf.asMutPtr(), buf.len()) }
        if n < 0 {
            CoreResult.Err(Error.lastOsError())
        } else {
            CoreResult.Ok(n as uint)
        }
    }
}

/// Handle to the standard output stream of the current process.
public struct Stdout

/// Returns a handle to standard output.
public func stdout() -> Stdout { Stdout }

implement Stdout {
    /// Returns `true` if standard output is connected to a terminal / TTY.
    public func isTerminal(&self) -> bool {
        unsafe { isatty(1) != 0 }
    }
}

implement BlockingWriter for Stdout {
    func writeBlocking(&mut self, buf: &[uint8]) -> Result<uint> {
        let n = unsafe { write(1, buf.asPtr(), buf.len()) }
        if n < 0 {
            CoreResult.Err(Error.lastOsError())
        } else {
            CoreResult.Ok(n as uint)
        }
    }

    func flushBlocking(&mut self) -> Result<()> { CoreResult.Ok(()) }
}

/// Handle to the standard error stream of the current process.
public struct Stderr

/// Returns a handle to standard error.
public func stderr() -> Stderr { Stderr }

implement Stderr {
    /// Returns `true` if standard error is connected to a terminal / TTY.
    public func isTerminal(&self) -> bool {
        unsafe { isatty(2) != 0 }
    }
}

implement BlockingWriter for Stderr {
    func writeBlocking(&mut self, buf: &[uint8]) -> Result<uint> {
        let n = unsafe { write(2, buf.asPtr(), buf.len()) }
        if n < 0 {
            CoreResult.Err(Error.lastOsError())
        } else {
            CoreResult.Ok(n as uint)
        }
    }

    func flushBlocking(&mut self) -> Result<()> { CoreResult.Ok(()) }
}

/// Adds buffering to any `BlockingReader`.
public struct BufReader<R> {
    inner: R
    buf: Vec<uint8>
    pos: uint
    filled: uint
}

implement<R> BufReader<R> {
    /// Creates a new `BufReader` with the default 8 KiB buffer capacity.
    public func new(inner: R) -> BufReader<R> {
        BufReader.withCapacity(8192, inner)
    }

    /// Creates a new `BufReader` with the specified buffer capacity.
    public func withCapacity(capacity: uint, inner: R) -> BufReader<R> {
        let cap = if capacity == 0 { 1 } else { capacity }
        var buf: Vec<uint8> = Vec.withCapacity(cap)
        var i: uint = 0
        while i < cap {
            buf.push(0)
            i += 1
        }
        BufReader { inner, buf, pos: 0, filled: 0 }
    }

    public func getRef(&self) -> &R { &self.inner }
    public func getMut(&mut self) -> &mut R { &mut self.inner }
    public func intoInner(self) -> R { self.inner }
}

implement<R: BlockingReader> BufReader<R> {
    func fillBuf(&mut self) -> Result<uint> {
        if self.pos >= self.filled {
            self.pos = 0
            self.filled = 0
            let n = self.inner.readBlocking(self.buf.asMutSlice())?
            self.filled = n
        }
        CoreResult.Ok(self.filled - self.pos)
    }

    /// Reads bytes until a newline (`0xA`) or EOF is reached, appending them to `out`.
    public func readLineBlocking(&mut self, out: &mut string) -> Result<uint> {
        var bytes: Vec<uint8> = Vec.new()
        loop {
            let avail = self.fillBuf()?
            if avail == 0 {
                break
            }
            var foundNewline = false
            while self.pos < self.filled {
                let b = self.buf[self.pos]
                self.pos += 1
                bytes.push(b)
                if b == 10 {
                    foundNewline = true
                    break
                }
            }
            if foundNewline {
                break
            }
        }
        let n = bytes.len()
        match fromUtf8(bytes.asSlice()) {
            CoreResult.Ok(s) => {
                out.pushStr(s)
                CoreResult.Ok(n)
            }
            CoreResult.Err(_) => CoreResult.Err(Error.fromStatic(ErrorKind.InvalidData, "stream did not contain valid UTF-8"))
        }
    }

    /// Returns an iterator over the lines of this buffered reader (without trailing `\n` or `\r\n`).
    public func linesBlocking(self) -> BufLines<R> {
        BufLines { reader: self }
    }
}

implement<R: BlockingReader> BlockingReader for BufReader<R> {
    func readBlocking(&mut self, out: &mut [uint8]) -> Result<uint> {
        if out.len() == 0 {
            return CoreResult.Ok(0)
        }
        let avail = self.fillBuf()?
        if avail == 0 {
            return CoreResult.Ok(0)
        }
        let n = if avail < out.len() { avail } else { out.len() }
        var i: uint = 0
        while i < n {
            out[i] = self.buf[self.pos + i]
            i += 1
        }
        self.pos += n
        CoreResult.Ok(n)
    }
}

/// Iterator over lines of a `BufReader`.
public struct BufLines<R> {
    reader: BufReader<R>
}

implement<R: BlockingReader> Iterator for BufLines<R> {
    type Item = Result<string>

    func next(&mut self) -> Option<Result<string>> {
        var line = String.new()
        match self.reader.readLineBlocking(&mut line) {
            CoreResult.Ok(0) => Option.None
            CoreResult.Ok(_) => {
                if line.asStr().endsWith("\n") {
                    let _ = line.pop()
                    if line.asStr().endsWith("\r") {
                        let _ = line.pop()
                    }
                }
                Option.Some(CoreResult.Ok(line))
            }
            CoreResult.Err(e) => Option.Some(CoreResult.Err(e))
        }
    }
}

/// Adds buffering to any `BlockingWriter`.
public struct BufWriter<W: BlockingWriter> {
    inner: W
    buf: Vec<uint8>
    cap: uint
}

implement<W: BlockingWriter> BufWriter<W> {
    /// Creates a new `BufWriter` with the default 8 KiB buffer capacity.
    public func new(inner: W) -> BufWriter<W> {
        BufWriter.withCapacity(8192, inner)
    }

    /// Creates a new `BufWriter` with the specified buffer capacity.
    public func withCapacity(capacity: uint, inner: W) -> BufWriter<W> {
        let cap = if capacity == 0 { 1 } else { capacity }
        BufWriter { inner, buf: Vec.withCapacity(cap), cap }
    }

    public func getRef(&self) -> &W { &self.inner }
    public func getMut(&mut self) -> &mut W { &mut self.inner }

    func flushBuf(&mut self) -> Result<()> {
        if self.buf.len() > 0 {
            let res = self.inner.writeAllBlocking(self.buf.asSlice())
            self.buf.clear()
            res
        } else {
            CoreResult.Ok(())
        }
    }
}

implement<W: BlockingWriter> BlockingWriter for BufWriter<W> {
    func writeBlocking(&mut self, bytes: &[uint8]) -> Result<uint> {
        if self.buf.len() + bytes.len() > self.cap {
            self.flushBuf()?
        }
        if bytes.len() >= self.cap {
            self.inner.writeBlocking(bytes)
        } else {
            self.buf.extendFromSlice(bytes)
            CoreResult.Ok(bytes.len())
        }
    }

    func flushBlocking(&mut self) -> Result<()> {
        self.flushBuf()?;
        self.inner.flushBlocking()
    }
}

implement<W: BlockingWriter> Drop for BufWriter<W> {
    func drop(&mut self) {
        let _ = self.flushBuf()
    }
}
