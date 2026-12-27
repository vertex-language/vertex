// The async byte stream traits, `Reader` and `Writer` (tokio's `AsyncRead`
// and `AsyncWrite`, Go's `io.Reader` and `io.Writer`), their adapters, and
// `copy`. `BlockingReader` and `BlockingWriter` are the blocking forms.

package io

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Sized } from "core/marker"
import { fromUtf8 } from "core/str"
import { Vec } from "alloc/vec"
import { Box } from "alloc/boxed"
import { Bytes, ByteBuffer } from "std/bytes"
import { writeBytes } from "core/ptr"
import { String } from "alloc/string"
import { spawnBlocking } from "std/task"

/// An async source of bytes.
///
/// ```
/// var buf: [uint8; 1024] = [0; 1024]
/// let n = stream.read(&mut buf).await?   // 0 at end of stream
/// ```
public trait Reader {
    /// Reads some bytes into `buf`, waiting until at least one is available,
    /// and returns how many. 0 means the end of the stream (or an empty
    /// `buf`).
    async func read(&mut self, buf: &mut [uint8]) -> (uint, error<Error>)

    /// Fills `buf` completely. Reaching the end first is an `UnexpectedEof`
    /// error, and what was read by then is lost.
    async func readExact(&mut self, buf: &mut [uint8]) -> error<Error> {
        var done: uint = 0
        while done < buf.len() {
            match self.read(&mut buf[done..]).await {
                CoreResult.Ok(0) => return Error.fromStatic(ErrorKind.UnexpectedEof, "failed to fill whole buffer")
                CoreResult.Ok(n) => done += n
                CoreResult.Err(e) if e.kind() == ErrorKind.Interrupted => {}
                CoreResult.Err(e) => return e
            }
        }
    }

    /// Reads to the end of the stream, appending to `out`, and returns how
    /// many bytes it appended.
    async func readToEnd(&mut self, out: &mut Vec<uint8>) -> (uint, error<Error>) {
        var chunk: [uint8; 4096] = [0; 4096]
        var total: uint = 0
        loop {
            match self.read(&mut chunk).await {
                CoreResult.Ok(0) => return total
                CoreResult.Ok(n) => {
                    out.extendFromSlice(&chunk[..n])
                    total += n
                }
                CoreResult.Err(e) if e.kind() == ErrorKind.Interrupted => {}
                CoreResult.Err(e) => return (nil, e)
            }
        }
    }

    /// Reads to the end of the stream as UTF-8 text, appending to `out`.
    /// Text that isn't UTF-8 is an `InvalidData` error, and `out` is left
    /// as it was.
    async func readText(&mut self, out: &mut string) -> (uint, error<Error>) {
        var bytes: Vec<uint8> = Vec.new()
        let n = self.readToEnd(&mut bytes).await?
        match fromUtf8(bytes.asSlice()) {
            CoreResult.Ok(s) => {
                out.pushStr(s)
                n
            }
            CoreResult.Err(_) => return (nil, Error.fromStatic(ErrorKind.InvalidData, "stream did not contain valid UTF-8"))
        }
    }

    /// Reads some bytes onto the end of `buf` and returns how many (tokio's
    /// `read_buf`). A full `buf` grows first. 0 means the end of the stream.
    async func readBuf(&mut self, buf: &mut ByteBuffer) -> (uint, error<Error>) {
        if buf.spareCapacity() == 0 {
            buf.reserve(READ_CHUNK)
        }
        // `read` gets initialized bytes: zero (at most) one chunk of the
        // spare capacity. Sockets read straight into it instead.
        var n = buf.spareCapacity()
        if n > MAX_ZEROED {
            n = MAX_ZEROED
        }
        let spare = unsafe { buf.spareCapacityMut() }
        unsafe { writeBytes(spare.asMutPtr(), 0, n) }
        let got = self.read(&mut spare[..n]).await?
        unsafe { buf.advanceMut(got) }
        got
    }

    /// A reader that stops after `limit` bytes.
    func take(self, limit: uint64) -> Take<Self> where Self: Sized {
        Take { inner: self, limit }
    }

    /// A reader that reads all of this one, then all of `next`.
    func chain<R: Reader>(self, next: R) -> Chain<Self, R> where Self: Sized {
        Chain { first: self, second: next, firstDone: false }
    }
}

/// What `readBuf` reserves when the buffer is full.
internal const READ_CHUNK: uint = 8192

/// The most spare capacity the default `readBuf` zeroes per call.
const MAX_ZEROED: uint = 65536

/// One buffer of a vectored write (Rust's `IoSlice`). It has the layout of
/// the OS's `iovec`, so a slice of them goes straight to `writev`.
public struct Slice<a> {
    bytes: &a [uint8]
}

implement<a> Slice<a> {
    public func new(bytes: &a [uint8]) -> Slice<a> { Slice { bytes } }
    public func asBytes(&self) -> &a [uint8] { self.bytes }
    public func len(&self) -> uint { self.bytes.len() }
    public func isEmpty(&self) -> bool { self.bytes.len() == 0 }
}

/// An async sink for bytes.
///
/// ```
/// stream.writeAll("hello".asBytes()).await?
/// stream.close().await?   // flush, then end the stream (TCP: FIN)
/// ```
public trait Writer {
    /// Writes some of `buf`, waiting until there's room, and returns how
    /// many bytes it took.
    async func write(&mut self, buf: &[uint8]) -> (uint, error<Error>)

    /// Writes from several buffers in one call where the OS allows (as
    /// `writev`), returning how many bytes it took across them. By default
    /// it writes the first non-empty buffer.
    async func writeVectored(&mut self, bufs: &[Slice]) -> (uint, error<Error>) {
        for b in bufs.iter() {
            if !b.isEmpty() {
                return self.write(b.asBytes()).await?
            }
        }
        0
    }

    /// Sends anything buffered on to its destination.
    async func flush(&mut self) -> error<Error>

    /// Flushes, then ends the stream: a TCP stream sends FIN
    /// (`shutdown(Write)`), and TLS sends `close_notify`. Writing after
    /// `close` is an error. Dropping a writer doesn't close it this way,
    /// since `drop` can't wait.
    async func close(&mut self) -> error<Error>

    /// Writes all of `buf`.
    async func writeAll(&mut self, buf: &[uint8]) -> error<Error> {
        var done: uint = 0
        while done < buf.len() {
            match self.write(&buf[done..]).await {
                CoreResult.Ok(0) => return Error.fromStatic(ErrorKind.WriteZero, "failed to write whole buffer")
                CoreResult.Ok(n) => done += n
                CoreResult.Err(e) if e.kind() == ErrorKind.Interrupted => {}
                CoreResult.Err(e) => return e
            }
        }
    }

    /// Writes all of `text` as UTF-8.
    async func writeText(&mut self, text: &string) -> error<Error> {
        self.writeAll(text.asBytes()).await?
    }
}

/// Copies `reader` to `writer` until the reader ends, and returns how many
/// bytes it copied. It doesn't flush or close `writer`.
public async func copy<R: Reader + ?Sized, W: Writer + ?Sized>(reader: &mut R, writer: &mut W) -> (uint64, error<Error>) {
    var buf: [uint8; 8192] = [0; 8192]
    var total: uint64 = 0
    loop {
        match reader.read(&mut buf).await {
            CoreResult.Ok(0) => return total
            CoreResult.Ok(n) => {
                writer.writeAll(&buf[..n]).await?
                total += n as uint64
            }
            CoreResult.Err(e) if e.kind() == ErrorKind.Interrupted => {}
            CoreResult.Err(e) => return (nil, e)
        }
    }
}

/// The reader from `Reader.take`.
public struct Take<R> {
    inner: R
    limit: uint64
}

implement<R> Take<R> {
    /// How many more bytes it will read.
    public func limit(&self) -> uint64 { self.limit }
    public func setLimit(&mut self, limit: uint64) { self.limit = limit }
    public func intoInner(self) -> R { self.inner }
    public func getRef(&self) -> &R { &self.inner }
    public func getMut(&mut self) -> &mut R { &mut self.inner }
}

implement<R: Reader> Reader for Take<R> {
    async func read(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) {
        if self.limit == 0 {
            return 0
        }
        let max = if (buf.len() as uint64) < self.limit { buf.len() } else { self.limit as uint }
        let n = self.inner.read(&mut buf[..max]).await?
        self.limit -= n as uint64
        n
    }
}

/// The reader from `Reader.chain`.
public struct Chain<A, B> {
    first: A
    second: B
    firstDone: bool
}

implement<A, B> Chain<A, B> {
    public func intoInner(self) -> (A, B) { (self.first, self.second) }
    public func getRef(&self) -> (&A, &B) { (&self.first, &self.second) }
}

implement<A: Reader, B: Reader> Reader for Chain<A, B> {
    async func read(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) {
        if !self.firstDone {
            let n = self.first.read(buf).await?
            if n > 0 || buf.len() == 0 {
                return n
            }
            self.firstDone = true
        }
        self.second.read(buf).await?
    }
}

// A reference or box to a reader or writer is one too, so
// `Box<dyn Reader>` goes wherever a `Reader` does.

implement<a, R: Reader + ?Sized> Reader for &a mut R {
    async func read(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) { (**self).read(buf).await? }
}

implement<R: Reader + ?Sized> Reader for Box<R> {
    async func read(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) { (**self).read(buf).await? }
}

implement<a, W: Writer + ?Sized> Writer for &a mut W {
    async func write(&mut self, buf: &[uint8]) -> (uint, error<Error>) { (**self).write(buf).await? }
    async func writeVectored(&mut self, bufs: &[Slice]) -> (uint, error<Error>) { (**self).writeVectored(bufs).await? }
    async func flush(&mut self) -> error<Error> { (**self).flush().await? }
    async func close(&mut self) -> error<Error> { (**self).close().await? }
}

implement<W: Writer + ?Sized> Writer for Box<W> {
    async func write(&mut self, buf: &[uint8]) -> (uint, error<Error>) { (**self).write(buf).await? }
    async func writeVectored(&mut self, bufs: &[Slice]) -> (uint, error<Error>) { (**self).writeVectored(bufs).await? }
    async func flush(&mut self) -> error<Error> { (**self).flush().await? }
    async func close(&mut self) -> error<Error> { (**self).close().await? }
}

/// Reading a byte slice takes bytes off its front (Rust's `Read for &[u8]`).
implement<a> Reader for &a [uint8] {
    async func read(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) {
        let n = if buf.len() < self.len() { buf.len() } else { self.len() }
        buf[..n].copyFromSlice(&self[..n])
        *self = &self[n..]
        n
    }
}

/// Writing to a `Vec` appends to it.
implement Writer for Vec<uint8> {
    async func write(&mut self, buf: &[uint8]) -> (uint, error<Error>) {
        self.extendFromSlice(buf)
        buf.len()
    }

    async func writeVectored(&mut self, bufs: &[Slice]) -> (uint, error<Error>) {
        var n: uint = 0
        for b in bufs.iter() {
            self.extendFromSlice(b.asBytes())
            n += b.len()
        }
        n
    }

    async func flush(&mut self) -> error<Error> {}
    async func close(&mut self) -> error<Error> {}
}

/// Reading `Bytes` takes bytes off its front.
implement Reader for Bytes {
    async func read(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) {
        let n = if buf.len() < self.len() { buf.len() } else { self.len() }
        buf[..n].copyFromSlice(&self.asSlice()[..n])
        self.advance(n)
        n
    }
}

/// Writing to a `ByteBuffer` appends to it.
implement Writer for ByteBuffer {
    async func write(&mut self, buf: &[uint8]) -> (uint, error<Error>) {
        self.extendFromSlice(buf)
        buf.len()
    }

    async func writeVectored(&mut self, bufs: &[Slice]) -> (uint, error<Error>) {
        var n: uint = 0
        for b in bufs.iter() {
            self.extendFromSlice(b.asBytes())
            n += b.len()
        }
        n
    }

    async func flush(&mut self) -> error<Error> {}
    async func close(&mut self) -> error<Error> {}
}

// The standard streams may be files or terminals, which the reactor can't
// wait on, so their async forms run on the blocking pool (as tokio's do),
// copying through an owned buffer.

func readFd(fd: c_int, len: uint) -> (Vec<uint8>, error<Error>) {
    var v: Vec<uint8> = Vec.withCapacity(len)
    v.resize(len, 0)
    loop {
        let n = unsafe { read(fd, v.asMutPtr(), len) }
        if n >= 0 {
            v.truncate(n as uint)
            return v
        }
        let e = Error.lastOsError()
        if e.kind() != ErrorKind.Interrupted {
            return (nil, e)
        }
    }
}

func writeFd(fd: c_int, bytes: Vec<uint8>) -> (uint, error<Error>) {
    if writeAll(fd, bytes.asSlice()) {
        bytes.len()
    } else {
        return (nil, Error.lastOsError())
    }
}

implement Reader for Stdin {
    async func read(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) {
        let len = buf.len()
        let data = spawnBlocking(func() -> (Vec<uint8>, error<Error>) { readFd(0, len)? }).await?
        buf[..data.len()].copyFromSlice(data.asSlice())
        data.len()
    }
}

async func writeStd(fd: c_int, buf: &[uint8]) -> (uint, error<Error>) {
    var owned: Vec<uint8> = Vec.withCapacity(buf.len())
    owned.extendFromSlice(buf)
    spawnBlocking(func() -> (uint, error<Error>) { writeFd(fd, owned)? }).await?
}

implement Writer for Stdout {
    async func write(&mut self, buf: &[uint8]) -> (uint, error<Error>) { writeStd(1, buf).await? }
    async func flush(&mut self) -> error<Error> {}
    async func close(&mut self) -> error<Error> {}
}

implement Writer for Stderr {
    async func write(&mut self, buf: &[uint8]) -> (uint, error<Error>) { writeStd(2, buf).await? }
    async func flush(&mut self) -> error<Error> {}
    async func close(&mut self) -> error<Error> {}
}
