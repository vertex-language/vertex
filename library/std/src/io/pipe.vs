//! In-memory streams: `pipe` (one way) and `duplex` (both ways), tokio's
//! `simplex` and `duplex`, plus `copyBidirectional`.

package io

import { Result as CoreResult } from "core/result"
import { Poll, Context, Waker } from "core/task"
import { pollFn, tryJoin2 } from "core/future"
import { min } from "core/cmp"
import { replace } from "core/mem"
import { Drop } from "core/ops"
import { Vec } from "alloc/vec"
import { Arc } from "alloc/sync"
import { Mutex } from "std/sync"
import { ByteBuffer } from "std/bytes"

/// The buffer between a pipe's two ends, and who's waiting on it.
struct Pipe {
    buf: ByteBuffer
    max: uint
    readers: Vec<Waker>
    writers: Vec<Waker>
    /// The writing end closed or dropped: reads end once `buf` is empty.
    writeClosed: bool
    /// The reading end dropped: writes fail.
    readClosed: bool
}

func newPipe(maxBufSize: uint) -> Arc<Mutex<Pipe>> {
    if maxBufSize == 0 {
        panic("a pipe's maxBufSize must be greater than 0")
    }
    Arc.new(Mutex.new(Pipe {
        buf: ByteBuffer.new(),
        max: maxBufSize,
        readers: Vec.new(),
        writers: Vec.new(),
        writeClosed: false,
        readClosed: false,
    }))
}

func park(list: &mut Vec<Waker>, cx: &mut Context) {
    for w in list.iter() {
        if w.willWake(cx.waker()) {
            return
        }
    }
    list.push(cx.waker().clone())
}

func wakeAll(list: &mut Vec<Waker>) {
    let waiting = replace(list, Vec.new())
    for w in waiting {
        w.wake()
    }
}

func pollRead(pipe: &Mutex<Pipe>, cx: &mut Context, out: &mut [uint8]) -> Poll<Result<uint>> {
    var p = pipe.lock()
    if out.len() == 0 {
        return Poll.Ready(CoreResult.Ok(0))
    }
    let have = p.buf.len()
    if have > 0 {
        let n = min(have, out.len())
        out[..n].copyFromSlice(&p.buf[..n])
        p.buf.advance(n)
        wakeAll(&mut p.writers)
        return Poll.Ready(CoreResult.Ok(n))
    }
    if p.writeClosed {
        return Poll.Ready(CoreResult.Ok(0))
    }
    park(&mut p.readers, cx)
    Poll.Pending
}

func pollWrite(pipe: &Mutex<Pipe>, cx: &mut Context, data: &[uint8]) -> Poll<Result<uint>> {
    var p = pipe.lock()
    if p.readClosed || p.writeClosed {
        return Poll.Ready(CoreResult.Err(Error.fromKind(ErrorKind.BrokenPipe)))
    }
    if data.len() == 0 {
        return Poll.Ready(CoreResult.Ok(0))
    }
    let room = p.max - p.buf.len()
    if room == 0 {
        park(&mut p.writers, cx)
        return Poll.Pending
    }
    let n = min(room, data.len())
    p.buf.extendFromSlice(&data[..n])
    wakeAll(&mut p.readers)
    Poll.Ready(CoreResult.Ok(n))
}

func closeWrite(pipe: &Mutex<Pipe>) {
    var p = pipe.lock()
    p.writeClosed = true
    wakeAll(&mut p.readers)
    wakeAll(&mut p.writers)
}

func closeRead(pipe: &Mutex<Pipe>) {
    var p = pipe.lock()
    p.readClosed = true
    p.buf.clear()
    wakeAll(&mut p.writers)
}

async func readPipe(pipe: &Mutex<Pipe>, buf: &mut [uint8]) -> Result<uint> {
    pollFn(func(cx: &mut Context) -> Poll<Result<uint>> { pollRead(pipe, cx, buf) }).await
}

async func writePipe(pipe: &Mutex<Pipe>, buf: &[uint8]) -> Result<uint> {
    pollFn(func(cx: &mut Context) -> Poll<Result<uint>> { pollWrite(pipe, cx, buf) }).await
}

/// A one-way in-memory stream: what's written to the `PipeWriter` is read
/// from the `PipeReader` (tokio's `simplex`, Go's `io.Pipe`). Up to
/// `maxBufSize` bytes wait in between; past that, `write` waits for a read.
///
/// When the writer closes or drops, reads return what's left, then 0. When
/// the reader drops, writes fail with `BrokenPipe`.
///
/// ```
/// let (r, w) = io.pipe(64 * 1024)
/// ```
public func pipe(maxBufSize: uint) -> (PipeReader, PipeWriter) {
    let p = newPipe(maxBufSize)
    (PipeReader { pipe: p.clone() }, PipeWriter { pipe: p })
}

/// The reading end of a `pipe`.
public struct PipeReader {
    pipe: Arc<Mutex<Pipe>>
}

/// The writing end of a `pipe`.
public struct PipeWriter {
    pipe: Arc<Mutex<Pipe>>
}

implement Drop for PipeReader {
    func drop(&mut self) { closeRead(&*self.pipe) }
}

implement Drop for PipeWriter {
    func drop(&mut self) { closeWrite(&*self.pipe) }
}

implement Reader for PipeReader {
    async func read(&mut self, buf: &mut [uint8]) -> Result<uint> { readPipe(&*self.pipe, buf).await }
}

implement Writer for PipeWriter {
    async func write(&mut self, buf: &[uint8]) -> Result<uint> { writePipe(&*self.pipe, buf).await }
    async func flush(&mut self) -> Result<()> { CoreResult.Ok(()) }

    /// Ends the stream: the reader gets 0 once it has read what's buffered.
    async func close(&mut self) -> Result<()> {
        closeWrite(&*self.pipe)
        CoreResult.Ok(())
    }
}

/// A two-way in-memory stream, as from `duplex`: each end reads what the
/// other writes. It stands in for a socket in tests.
public struct DuplexStream {
    reader: PipeReader
    writer: PipeWriter
}

/// A connected pair of `DuplexStream`s, each direction buffering up to
/// `maxBufSize` bytes (tokio's `duplex`). Closing one end's writing side
/// ends what the other reads; dropping an end closes both directions.
///
/// ```
/// let (client, server) = io.duplex(64 * 1024)
/// ```
public func duplex(maxBufSize: uint) -> (DuplexStream, DuplexStream) {
    let (r1, w1) = pipe(maxBufSize)
    let (r2, w2) = pipe(maxBufSize)
    (DuplexStream { reader: r1, writer: w2 }, DuplexStream { reader: r2, writer: w1 })
}

implement DuplexStream {
    /// The two directions as separate halves, which can go to different
    /// tasks.
    public func intoSplit(self) -> (PipeReader, PipeWriter) {
        (self.reader, self.writer)
    }
}

implement Reader for DuplexStream {
    async func read(&mut self, buf: &mut [uint8]) -> Result<uint> { readPipe(&*self.reader.pipe, buf).await }
}

implement Writer for DuplexStream {
    async func write(&mut self, buf: &[uint8]) -> Result<uint> { writePipe(&*self.writer.pipe, buf).await }
    async func flush(&mut self) -> Result<()> { CoreResult.Ok(()) }
    async func close(&mut self) -> Result<()> {
        closeWrite(&*self.writer.pipe)
        CoreResult.Ok(())
    }
}

// `&DuplexStream` reads and writes too, so one task can do both at once
// (as `copyBidirectional` does).

implement<a> Reader for &a DuplexStream {
    async func read(&mut self, buf: &mut [uint8]) -> Result<uint> { readPipe(&*self.reader.pipe, buf).await }
}

implement<a> Writer for &a DuplexStream {
    async func write(&mut self, buf: &[uint8]) -> Result<uint> { writePipe(&*self.writer.pipe, buf).await }
    async func flush(&mut self) -> Result<()> { CoreResult.Ok(()) }
    async func close(&mut self) -> Result<()> {
        closeWrite(&*self.writer.pipe)
        CoreResult.Ok(())
    }
}

/// Copies `a` to `b` and `b` to `a` at the same time until both have
/// ended, and returns how many bytes went each way (tokio's
/// `copy_bidirectional`). When one side's stream ends, it closes the
/// other's writing side, passing the end on. The first error stops both.
///
/// It takes the streams by shared reference, since it reads and writes
/// each at once: `&TcpStream` and `&DuplexStream` are readers and writers.
///
/// ```
/// let (up, down) = io.copyBidirectional(&client, &upstream).await?
/// ```
public async func copyBidirectional<a, A, B>(a: &a A, b: &a B) -> Result<(uint64, uint64)>
    where &a A: Reader + Writer, &a B: Reader + Writer
{
    var aRead = a
    var aWrite = a
    var bRead = b
    var bWrite = b
    tryJoin2(oneWay(&mut aRead, &mut bWrite), oneWay(&mut bRead, &mut aWrite)).await
}

async func oneWay<R: Reader, W: Writer>(r: &mut R, w: &mut W) -> Result<uint64> {
    let n = copy(r, w).await?
    w.close().await?
    CoreResult.Ok(n)
}
