// TCP streams and listeners (Rust's `TcpStream` and `TcpListener`).

package net

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Iterator } from "core/iter"
import { AsyncIterator } from "core/async_iter"
import { Drop } from "core/ops"
import { drop } from "core/mem"
import { Error as CoreError } from "core/error"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { Duration } from "core/time"
import { Error, ErrorKind, Result, BlockingReader, BlockingWriter, Reader, Writer, Slice, READ_CHUNK } from "std/io"
import { ByteBuffer } from "std/bytes"
import { Pin } from "core/pin"
import { Future } from "core/future"
import { Poll, Context } from "core/task"
import { Unpin } from "core/marker"
import { Vec } from "alloc/vec"
import { Arc } from "alloc/sync"
import { Interest, timeout as taskTimeout } from "std/task"
import { Sleep, sleep } from "std/time"

/// Which halves of a connection `shutdown` closes.
@derive(Clone, Copy, PartialEq, Eq, Debug)
public enum Shutdown {
    /// No more reads; later reads return 0 bytes.
    Read
    /// No more writes; the peer reads end-of-file.
    Write
    Both
}

func shutdownHow(how: Shutdown) -> c_int {
    match how {
        Shutdown.Read => 0
        Shutdown.Write => 1
        Shutdown.Both => 2
    }
}

/// TCP keep-alive settings (Go's `KeepAliveConfig`). A setting left as
/// `None` keeps the OS default.
///
/// ```
/// stream.setKeepAlive(Some(KeepAlive.new().withIdle(Duration.fromSecs(30))))?
/// ```
@derive(Clone, Copy, PartialEq, Eq, Debug)
public struct KeepAlive {
    idle: Option<Duration>
    interval: Option<Duration>
    count: Option<uint32>
}

implement KeepAlive {
    /// Keep-alive on, with the OS's timings.
    public func new() -> KeepAlive {
        KeepAlive { idle: Option.None, interval: Option.None, count: Option.None }
    }

    /// How long the connection is idle before the first probe.
    public func withIdle(self, idle: Duration) -> KeepAlive {
        KeepAlive { idle: Option.Some(idle), interval: self.interval, count: self.count }
    }

    /// The time between unanswered probes.
    public func withInterval(self, interval: Duration) -> KeepAlive {
        KeepAlive { idle: self.idle, interval: Option.Some(interval), count: self.count }
    }

    /// How many unanswered probes close the connection.
    public func withCount(self, count: uint32) -> KeepAlive {
        KeepAlive { idle: self.idle, interval: self.interval, count: Option.Some(count) }
    }

    public func idle(&self) -> Option<Duration> { self.idle }
    public func interval(&self) -> Option<Duration> { self.interval }
    public func count(&self) -> Option<uint32> { self.count }
}

func seconds(d: Duration) -> c_int {
    let s = d.asSecs()
    if s == 0 { 1 } else if s > 0x7FFFFFFF { 0x7FFFFFFF } else { s as c_int }
}

/// A TCP connection.
///
/// ```
/// var stream = TcpStream.connectBlocking("example.com:80")?
/// stream.writeAllBlocking("GET / HTTP/1.0\r\n\r\n".asBytes())?
/// ```
public struct TcpStream {
    socket: Socket
}

implement TcpStream {
    /// Connects to the first address `to` stands for that accepts,
    /// looking a name up first if it holds one.
    public func connectBlocking<A: ToSocketAddresses>(to: A) -> (TcpStream, error<Error>) {
        eachAddress(to, func(addr: &SocketAddress) -> (TcpStream, error<Error>) {
            let socket = Socket.new(addr, SOCK_STREAM)?
            socket.connect(addr)?
            TcpStream { socket }
        })?
    }

    /// Connects to `addr`, failing with `TimedOut` after `timeout`. A zero
    /// timeout is an `InvalidInput` error.
    public func connectTimeoutBlocking(addr: &SocketAddress, timeout: Duration) -> (TcpStream, error<Error>) {
        let socket = Socket.new(addr, SOCK_STREAM)?
        socket.connectTimeout(addr, timeout)?
        TcpStream { socket }
    }

    /// Connects to an address `to` stands for, looking a name up on the
    /// blocking pool first. Several addresses are raced (RFC 8305): IPv6
    /// and IPv4 take turns, a new attempt starts every 250 ms or as soon as
    /// one fails, and the first to connect wins.
    ///
    /// ```
    /// let stream = TcpStream.connect("example.com:80").await?
    /// ```
    public async func connect<A: ToSocketAddresses>(to: A) -> (TcpStream, error<Error>) {
        let addrs = resolve(to).await?
        ConnectRace.new(addrs).await?
    }

    /// Connects to an address `to` stands for, failing with `TimedOut` if it
    /// hasn't connected within `timeout`. A zero duration is an `InvalidInput`
    /// error.
    public async func connectTimeout<A: ToSocketAddresses>(to: A, timeout: Duration) -> (TcpStream, error<Error>) {
        if timeout.isZero() {
            return (nil, Error.fromStatic(ErrorKind.InvalidInput, "cannot set a 0 duration timeout"))
        }
        match taskTimeout(timeout, TcpStream.connect(to)).await {
            CoreResult.Ok(r) => r?
            CoreResult.Err(_) => return (nil, Error.fromKind(ErrorKind.TimedOut))
        }
    }

    /// Reads some bytes, waiting until there are some; 0 means the peer
    /// closed its side.
    public async func read(&self, buf: &mut [uint8]) -> (uint, error<Error>) {
        self.socket.recvAsync(buf, 0).await?
    }

    /// Reads exactly `buf.len()` bytes; end-of-file first is an
    /// `UnexpectedEof` error.
    public async func readExact(&self, buf: &mut [uint8]) -> error<Error> {
        var done: uint = 0
        while done < buf.len() {
            let n = self.read(&mut buf[done..]).await?
            if n == 0 {
                return Error.fromStatic(ErrorKind.UnexpectedEof, "failed to fill whole buffer")
            }
            done += n
        }
    }

    /// Reads without taking the bytes out of the receive queue.
    public async func peek(&self, buf: &mut [uint8]) -> (uint, error<Error>) {
        self.socket.recvAsync(buf, MSG_PEEK).await?
    }

    /// Writes some of `buf`, waiting until the send buffer has room.
    public async func write(&self, buf: &[uint8]) -> (uint, error<Error>) {
        self.socket.sendAsync(buf).await?
    }

    /// Writes from several buffers in one `writev`.
    public async func writeVectored(&self, bufs: &[Slice]) -> (uint, error<Error>) {
        self.socket.writevAsync(bufs).await?
    }

    /// Writes all of `buf`.
    public async func writeAll(&self, buf: &[uint8]) -> error<Error> {
        var done: uint = 0
        while done < buf.len() {
            let n = self.write(&buf[done..]).await?
            if n == 0 {
                return Error.fromStatic(ErrorKind.WriteZero, "failed to write whole buffer")
            }
            done += n
        }
    }

    /// Reads without taking the bytes out of the receive queue.
    public func peekBlocking(&self, buf: &mut [uint8]) -> (uint, error<Error>) {
        self.socket.recv(buf, MSG_PEEK)?
    }

    /// Closes the read half, the write half, or both.
    public func shutdown(&self, how: Shutdown) -> error<Error> {
        self.socket.shutdown(shutdownHow(how))?
    }

    public func localAddress(&self) -> (SocketAddress, error<Error>) { self.socket.localAddress()? }

    /// The address of the other end.
    public func remoteAddress(&self) -> (SocketAddress, error<Error>) { self.socket.remoteAddress()? }

    /// `TCP_NODELAY`: send small writes at once instead of batching them
    /// (Nagle's algorithm).
    public func setNoDelay(&self, on: bool) -> error<Error> { self.socket.setFlag(IPPROTO_TCP, TCP_NODELAY, on)? }
    public func noDelay(&self) -> (bool, error<Error>) { self.socket.flag(IPPROTO_TCP, TCP_NODELAY)? }

    /// `IP_TTL`, the hop limit on outgoing packets.
    public func setTtl(&self, ttl: uint32) -> error<Error> { self.socket.setOption(IPPROTO_IP, IP_TTL, ttl as c_int)? }
    public func ttl(&self) -> (uint32, error<Error>) { self.socket.option(IPPROTO_IP, IP_TTL, 0 as c_int)? as uint32 }

    /// `SO_LINGER`: with `Some(d)`, closing waits up to `d` for unsent data,
    /// then resets the connection.
    public func setLinger(&self, linger: Option<Duration>) -> error<Error> {
        let l = match linger {
            Option.Some(d) => Linger.new(true, d.asSecs())
            Option.None => Linger.new(false, 0)
        }
        self.socket.setOption(SOL_SOCKET, SO_LINGER, l)?
    }

    public func linger(&self) -> (Option<Duration>, error<Error>) {
        let l = self.socket.option(SOL_SOCKET, SO_LINGER, Linger.new(false, 0))?
        if !l.isOn() {
            Option.None
        } else {
            Option.Some(Duration.fromSecs(l.secs()))
        }
    }

    /// Turns TCP keep-alive on with `config`'s timings, or off with `None`.
    public func setKeepAlive(&self, config: Option<KeepAlive>) -> error<Error> {
        match config {
            Option.None => self.socket.setFlag(SOL_SOCKET, SO_KEEPALIVE, false)?
            Option.Some(k) => {
                self.socket.setFlag(SOL_SOCKET, SO_KEEPALIVE, true)?
                match k.idle {
                    Option.Some(d) => self.socket.setOption(IPPROTO_TCP, TCP_KEEPIDLE, seconds(d))?
                    Option.None => {}
                }
                match k.interval {
                    Option.Some(d) => self.socket.setOption(IPPROTO_TCP, TCP_KEEPINTVL, seconds(d))?
                    Option.None => {}
                }
                match k.count {
                    Option.Some(n) => self.socket.setOption(IPPROTO_TCP, TCP_KEEPCNT, n as c_int)?
                    Option.None => {}
                }
            }
        }
    }

    /// Whether keep-alive is on.
    public func keepAlive(&self) -> (bool, error<Error>) { self.socket.flag(SOL_SOCKET, SO_KEEPALIVE)? }

    /// How long a read waits before failing with `WouldBlock`; `None` waits
    /// forever. A zero duration is an `InvalidInput` error.
    public func setReadTimeout(&self, timeout: Option<Duration>) -> error<Error> { self.socket.setReadTimeout(timeout)? }
    public func readTimeout(&self) -> (Option<Duration>, error<Error>) { self.socket.readTimeout() }

    /// How long a write waits before failing with `WouldBlock`; `None` waits
    /// forever. A zero duration is an `InvalidInput` error.
    public func setWriteTimeout(&self, timeout: Option<Duration>) -> error<Error> { self.socket.setWriteTimeout(timeout)? }
    public func writeTimeout(&self) -> (Option<Duration>, error<Error>) { self.socket.writeTimeout() }

    /// In non-blocking mode, a read or write that would wait fails with
    /// `WouldBlock` instead.
    public func setNonBlocking(&self, on: bool) -> error<Error> { self.socket.setNonBlocking(on)? }

    /// Takes the socket's pending error (`SO_ERROR`), if any.
    public func takeError(&self) -> (Option<Error>, error<Error>) { self.socket.takeError()? }

    /// A second handle to the same connection.
    public func tryClone(&self) -> (TcpStream, error<Error>) { TcpStream { socket: self.socket.tryClone()? } }

    /// Splits the stream into borrowed reading and writing halves that can be
    /// used concurrently in the same task (tokio's `split`). Dropping the
    /// write half does not shut down the connection.
    public func split<a>(&a mut self) -> (ReadHalf<a>, WriteHalf<a>) {
        (ReadHalf { stream: self }, WriteHalf { stream: self })
    }

    /// Splits the stream into owned reading and writing halves that can move
    /// to different tasks (tokio's `into_split`). Dropping the write half
    /// shuts down writing unless it is reunited or forgotten.
    public func intoSplit(self) -> (OwnedReadHalf, OwnedWriteHalf) {
        let shared = Arc.new(self)
        (
            OwnedReadHalf { stream: shared.clone() },
            OwnedWriteHalf { stream: shared, shutdownOnDrop: true },
        )
    }

    /// The file descriptor, still owned by the stream.
    public func asRawFd(&self) -> c_int { self.socket.fd() }
}

// The async traits, for `TcpStream` and (as Rust does for `Read`) for
// `&TcpStream`, so tasks sharing a stream can each read or write it.

implement Reader for TcpStream {
    async func read(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) { self.socket.recvAsync(buf, 0).await? }

    // `recv` only writes, so it fills the spare capacity without zeroing.
    async func readBuf(&mut self, buf: &mut ByteBuffer) -> (uint, error<Error>) {
        if buf.spareCapacity() == 0 {
            buf.reserve(READ_CHUNK)
        }
        let n = self.socket.recvAsync(unsafe { buf.spareCapacityMut() }, 0).await?
        unsafe { buf.advanceMut(n) }
        n
    }
}

implement Writer for TcpStream {
    async func write(&mut self, buf: &[uint8]) -> (uint, error<Error>) { self.socket.sendAsync(buf).await? }
    async func writeVectored(&mut self, bufs: &[Slice]) -> (uint, error<Error>) { self.socket.writevAsync(bufs).await? }
    async func flush(&mut self) -> error<Error> {}
    async func close(&mut self) -> error<Error> { self.socket.shutdown(shutdownHow(Shutdown.Write))? }
}

implement<a> Reader for &a TcpStream {
    async func read(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) { self.socket.recvAsync(buf, 0).await? }

    async func readBuf(&mut self, buf: &mut ByteBuffer) -> (uint, error<Error>) {
        if buf.spareCapacity() == 0 {
            buf.reserve(READ_CHUNK)
        }
        let n = self.socket.recvAsync(unsafe { buf.spareCapacityMut() }, 0).await?
        unsafe { buf.advanceMut(n) }
        n
    }
}

implement<a> Writer for &a TcpStream {
    async func write(&mut self, buf: &[uint8]) -> (uint, error<Error>) { self.socket.sendAsync(buf).await? }
    async func writeVectored(&mut self, bufs: &[Slice]) -> (uint, error<Error>) { self.socket.writevAsync(bufs).await? }
    async func flush(&mut self) -> error<Error> {}
    async func close(&mut self) -> error<Error> { self.socket.shutdown(shutdownHow(Shutdown.Write))? }
}

implement BlockingReader for TcpStream {
    func readBlocking(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) { self.socket.recv(buf, 0)? }
}

implement BlockingWriter for TcpStream {
    func writeBlocking(&mut self, buf: &[uint8]) -> (uint, error<Error>) { self.socket.send(buf)? }
    func flushBlocking(&mut self) -> error<Error> {}
}

func debugSocket(name: &string, socket: &Socket, remote: bool, f: &mut Formatter) -> error<FmtError> {
    var d = f.debugStruct(name)
    match socket.localAddress() {
        CoreResult.Ok(a) => { let _ = d.field("localAddress", &a) }
        CoreResult.Err(_) => {}
    }
    if remote {
        match socket.remoteAddress() {
            CoreResult.Ok(a) => { let _ = d.field("remoteAddress", &a) }
            CoreResult.Err(_) => {}
        }
    }
    let fd = socket.fd()
    d.field("fd", &fd).finish()?
}

implement Debug for TcpStream {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { debugSocket("TcpStream", &self.socket, true, f)? }
}

/// The borrowed reading half from `TcpStream.split`.
public struct ReadHalf<a> {
    stream: &a TcpStream
}

/// The borrowed writing half from `TcpStream.split`.
public struct WriteHalf<a> {
    stream: &a TcpStream
}

implement<a> ReadHalf<a> {
    /// Reads without taking the bytes out of the receive queue.
    public async func peek(&self, buf: &mut [uint8]) -> (uint, error<Error>) { self.stream.peek(buf).await? }
    public func localAddress(&self) -> (SocketAddress, error<Error>) { self.stream.localAddress()? }
    public func remoteAddress(&self) -> (SocketAddress, error<Error>) { self.stream.remoteAddress()? }
}

implement<a> WriteHalf<a> {
    public func localAddress(&self) -> (SocketAddress, error<Error>) { self.stream.localAddress()? }
    public func remoteAddress(&self) -> (SocketAddress, error<Error>) { self.stream.remoteAddress()? }
}

implement<a> Reader for ReadHalf<a> {
    async func read(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) { self.stream.socket.recvAsync(buf, 0).await? }

    async func readBuf(&mut self, buf: &mut ByteBuffer) -> (uint, error<Error>) {
        if buf.spareCapacity() == 0 {
            buf.reserve(READ_CHUNK)
        }
        let n = self.stream.socket.recvAsync(unsafe { buf.spareCapacityMut() }, 0).await?
        unsafe { buf.advanceMut(n) }
        n
    }
}

implement<a> Writer for WriteHalf<a> {
    async func write(&mut self, buf: &[uint8]) -> (uint, error<Error>) { self.stream.socket.sendAsync(buf).await? }
    async func writeVectored(&mut self, bufs: &[Slice]) -> (uint, error<Error>) { self.stream.socket.writevAsync(bufs).await? }
    async func flush(&mut self) -> error<Error> {}
    async func close(&mut self) -> error<Error> { self.stream.socket.shutdown(shutdownHow(Shutdown.Write))? }
}

implement<a> Debug for ReadHalf<a> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { debugSocket("ReadHalf", &self.stream.socket, true, f)? }
}

implement<a> Debug for WriteHalf<a> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { debugSocket("WriteHalf", &self.stream.socket, true, f)? }
}

/// Returned by `reunite` when the two halves did not come from the same
/// `TcpStream`. Both halves are returned inside the error so neither is lost.
public struct ReuniteError {
    public read: OwnedReadHalf
    public write: OwnedWriteHalf
}

implement Display for ReuniteError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("tried to reunite halves that are not from the same socket")?
    }
}

implement Debug for ReuniteError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.debugStruct("ReuniteError")
            .field("read", &self.read)
            .field("write", &self.write)
            .finish()?
    }
}

implement CoreError for ReuniteError {}

/// The owned reading half from `TcpStream.intoSplit`.
public struct OwnedReadHalf {
    stream: Arc<TcpStream>
}

/// The owned writing half from `TcpStream.intoSplit`. Dropping it shuts down
/// writing (`Shutdown.Write`) unless it is reunited or `forget`ten.
public struct OwnedWriteHalf {
    stream: Arc<TcpStream>
    shutdownOnDrop: bool
}

func reuniteHalves(read: OwnedReadHalf, var write: OwnedWriteHalf) -> (TcpStream, error<ReuniteError>) {
    if !Arc.ptrEq(&read.stream, &write.stream) {
        return (nil, ReuniteError { read, write })
    }
    write.shutdownOnDrop = false
    drop(write)
    match Arc.tryUnwrap(read.stream) {
        CoreResult.Ok(s) => s
        CoreResult.Err(_) => panic("TcpStream split halves still referenced")
    }
}

implement OwnedReadHalf {
    /// Reads without taking the bytes out of the receive queue.
    public async func peek(&self, buf: &mut [uint8]) -> (uint, error<Error>) { self.stream.peek(buf).await? }
    public func localAddress(&self) -> (SocketAddress, error<Error>) { self.stream.localAddress()? }
    public func remoteAddress(&self) -> (SocketAddress, error<Error>) { self.stream.remoteAddress()? }

    /// Puts the two halves back into the original `TcpStream`. Fails with
    /// `ReuniteError` if they came from different streams.
    public func reunite(self, write: OwnedWriteHalf) -> (TcpStream, error<ReuniteError>) {
        reuniteHalves(self, write)?
    }
}

implement OwnedWriteHalf {
    public func localAddress(&self) -> (SocketAddress, error<Error>) { self.stream.localAddress()? }
    public func remoteAddress(&self) -> (SocketAddress, error<Error>) { self.stream.remoteAddress()? }

    /// Drops this half without shutting down writing on the socket.
    public func forget(var self) {
        self.shutdownOnDrop = false
    }

    /// Puts the two halves back into the original `TcpStream`. Fails with
    /// `ReuniteError` if they came from different streams.
    public func reunite(self, read: OwnedReadHalf) -> (TcpStream, error<ReuniteError>) {
        reuniteHalves(read, self)?
    }
}

implement Drop for OwnedWriteHalf {
    func drop(&mut self) {
        if self.shutdownOnDrop {
            let _ = self.stream.shutdown(Shutdown.Write)
        }
    }
}

implement Reader for OwnedReadHalf {
    async func read(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) { self.stream.socket.recvAsync(buf, 0).await? }

    async func readBuf(&mut self, buf: &mut ByteBuffer) -> (uint, error<Error>) {
        if buf.spareCapacity() == 0 {
            buf.reserve(READ_CHUNK)
        }
        let n = self.stream.socket.recvAsync(unsafe { buf.spareCapacityMut() }, 0).await?
        unsafe { buf.advanceMut(n) }
        n
    }
}

implement Writer for OwnedWriteHalf {
    async func write(&mut self, buf: &[uint8]) -> (uint, error<Error>) { self.stream.socket.sendAsync(buf).await? }
    async func writeVectored(&mut self, bufs: &[Slice]) -> (uint, error<Error>) { self.stream.socket.writevAsync(bufs).await? }
    async func flush(&mut self) -> error<Error> {}
    async func close(&mut self) -> error<Error> {
        self.shutdownOnDrop = false
        self.stream.socket.shutdown(shutdownHow(Shutdown.Write))?
    }
}

implement Debug for OwnedReadHalf {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { debugSocket("OwnedReadHalf", &self.stream.socket, true, f)? }
}

implement Debug for OwnedWriteHalf {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { debugSocket("OwnedWriteHalf", &self.stream.socket, true, f)? }
}

/// A TCP socket that accepts connections.
///
/// ```
/// let listener = TcpListener.bindBlocking(":8080")?
/// for stream in listener.incomingBlocking() {
///     handle(stream?)
/// }
/// ```
public struct TcpListener {
    socket: Socket
}

// The listen backlog. Linux takes -1 as "the system maximum"; elsewhere 4096
// (clamped by the kernel to `kern.ipc.somaxconn` on macOS/BSD).
@cfg(any(target_os = "linux", target_os = "android"))
const BACKLOG: c_int = -1
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
const BACKLOG: c_int = 4096
/// `SOMAXCONN`: the provider's maximum.
@cfg(target_os = "windows")
const BACKLOG: c_int = 0x7FFF_FFFF

func listenOn(addr: &SocketAddress) -> (TcpListener, error<Error>) {
    let socket = Socket.new(addr, SOCK_STREAM)?
    reuseAddress(&socket)?
    socket.bind(addr)?
    socket.listen(BACKLOG)?
    TcpListener { socket }
}

/// So a restarted server can bind while old connections linger in
/// TIME_WAIT. Not on Windows, where `SO_REUSEADDR` would let another socket
/// take over the port (Windows lets a server rebind anyway), as in Rust.
@cfg(not(target_os = "windows"))
func reuseAddress(socket: &Socket) -> error<Error> {
    socket.setFlag(SOL_SOCKET, SO_REUSEADDR, true)?
}

@cfg(target_os = "windows")
func reuseAddress(socket: &Socket) -> error<Error> {}

func listenReusePortOn(addr: &SocketAddress) -> (TcpListener, error<Error>) {
    let socket = Socket.new(addr, SOCK_STREAM)?
    socket.setFlag(SOL_SOCKET, SO_REUSEADDR, true)?
    socket.setFlag(SOL_SOCKET, SO_REUSEPORT, true)?
    socket.bind(addr)?
    socket.listen(BACKLOG)?
    TcpListener { socket }
}

implement TcpListener {
    /// Listens on the first address `to` stands for that can be bound.
    /// `":port"` binds every interface; port 0 picks a free port, which
    /// `localAddress` reports.
    public func bindBlocking<A: ToSocketAddresses>(to: A) -> (TcpListener, error<Error>) {
        eachAddress(to, listenOn)?
    }

    /// Like `bindBlocking`, setting `SO_REUSEPORT` before `bind` so multiple
    /// listeners (e.g. thread-per-core workers on Linux) can share one port.
    public func bindReusePortBlocking<A: ToSocketAddresses>(to: A) -> (TcpListener, error<Error>) {
        eachAddress(to, listenReusePortOn)?
    }

    /// `bindBlocking`, with a name looked up on the blocking pool.
    ///
    /// ```
    /// let listener = TcpListener.bind("127.0.0.1:8080").await?
    /// loop {
    ///     let (stream, peer) = listener.accept().await?
    ///     task.spawn(serve(stream))
    /// }
    /// ```
    public async func bind<A: ToSocketAddresses>(to: A) -> (TcpListener, error<Error>) {
        tryEach(&resolve(to).await?, listenOn)?
    }

    /// Async counterpart to `bindReusePortBlocking`.
    public async func bindReusePort<A: ToSocketAddresses>(to: A) -> (TcpListener, error<Error>) {
        tryEach(&resolve(to).await?, listenReusePortOn)?
    }

    /// Waits for a connection; returns it and the peer's address.
    public func acceptBlocking(&self) -> (TcpStream, SocketAddress, error<Error>) {
        let (socket, addr) = self.socket.accept()?
        (TcpStream { socket }, addr)
    }

    /// Waits for a connection without blocking the thread.
    public async func accept(&self) -> (TcpStream, SocketAddress, error<Error>) {
        let s = &self.socket
        let (socket, addr) = s.readiness()?.io(Interest.Read, func() -> (Socket, SocketAddress, error<Error>) { s.tryAccept()? }).await?
        (TcpStream { socket }, addr)
    }

    /// Polls for an incoming connection, registering `cx`'s waker if none is
    /// waiting yet.
    public func pollAccept(&self, cx: &mut Context) -> Poll<Result<(TcpStream, SocketAddress)>> {
        let s = &self.socket
        match s.readiness() {
            CoreResult.Ok(r) => match r.pollIo(Interest.Read, cx, func() -> (Socket, SocketAddress, error<Error>) { s.tryAccept()? }) {
                Poll.Ready(CoreResult.Ok((socket, addr))) => Poll.Ready(CoreResult.Ok((TcpStream { socket }, addr)))
                Poll.Ready(CoreResult.Err(e)) => Poll.Ready(CoreResult.Err(e))
                Poll.Pending => Poll.Pending
            }
            CoreResult.Err(e) => Poll.Ready(CoreResult.Err(e))
        }
    }

    /// An async stream of accepted connections (`AsyncIterator` plus `next().await`).
    public func incoming<a>(&a self) -> Incoming<a> { Incoming { listener: self } }

    /// Accepted connections, forever (Rust's `incoming`).
    public func incomingBlocking<a>(&a self) -> IncomingBlocking<a> { IncomingBlocking { listener: self } }

    public func localAddress(&self) -> (SocketAddress, error<Error>) { self.socket.localAddress()? }

    public func setTtl(&self, ttl: uint32) -> error<Error> { self.socket.setOption(IPPROTO_IP, IP_TTL, ttl as c_int)? }
    public func ttl(&self) -> (uint32, error<Error>) { self.socket.option(IPPROTO_IP, IP_TTL, 0 as c_int)? as uint32 }

    /// In non-blocking mode, `acceptBlocking` with nothing waiting fails with
    /// `WouldBlock`.
    public func setNonBlocking(&self, on: bool) -> error<Error> { self.socket.setNonBlocking(on)? }
    public func takeError(&self) -> (Option<Error>, error<Error>) { self.socket.takeError()? }
    public func tryClone(&self) -> (TcpListener, error<Error>) { TcpListener { socket: self.socket.tryClone()? } }
    public func asRawFd(&self) -> c_int { self.socket.fd() }
}

implement Listener for TcpListener {
    type Stream = TcpStream
    type Address = SocketAddress

    async func accept(&self) -> (TcpStream, SocketAddress, error<Error>) { TcpListener.accept(self).await? }
    func localAddress(&self) -> (SocketAddress, error<Error>) { TcpListener.localAddress(self)? }
}

implement Debug for TcpListener {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { debugSocket("TcpListener", &self.socket, false, f)? }
}

/// The async stream from `TcpListener.incoming`. It never ends; each item is
/// the next accepted connection or the error accepting it.
public struct Incoming<a> {
    listener: &a TcpListener
}

implement<a> Unpin for Incoming<a> {}

implement<a> Incoming<a> {
    /// Waits for the next accepted connection. Always returns `Some`.
    public async func next(&mut self) -> Option<Result<TcpStream>> {
        Option.Some(match self.listener.accept().await {
            CoreResult.Ok((s, _)) => CoreResult.Ok(s)
            CoreResult.Err(e) => CoreResult.Err(e)
        })
    }
}

implement<a> AsyncIterator for Incoming<a> {
    type Item = Result<TcpStream>

    func pollNext(self: Pin<&mut Self>, cx: &mut Context) -> Poll<Option<Result<TcpStream>>> {
        let this = unsafe { self.getUncheckedMut() }
        match this.listener.pollAccept(cx) {
            Poll.Ready(CoreResult.Ok((s, _))) => Poll.Ready(Option.Some(CoreResult.Ok(s)))
            Poll.Ready(CoreResult.Err(e)) => Poll.Ready(Option.Some(CoreResult.Err(e)))
            Poll.Pending => Poll.Pending
        }
    }
}

implement<a> Debug for Incoming<a> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.debugStruct("Incoming").field("listener", &self.listener).finish()?
    }
}

/// The iterator from `TcpListener.incomingBlocking`. It never ends; each
/// item is the next connection or the error accepting it.
public struct IncomingBlocking<a> {
    listener: &a TcpListener
}

implement<a> Iterator for IncomingBlocking<a> {
    type Item = Result<TcpStream>
    func next(&mut self) -> Option<Result<TcpStream>> {
        Option.Some(match self.listener.acceptBlocking() {
            CoreResult.Ok((s, _)) => CoreResult.Ok(s)
            CoreResult.Err(e) => CoreResult.Err(e)
        })
    }
}

// RFC 8305's connection attempt delay.
const ATTEMPT_DELAY_MS: uint64 = 250

/// The connect race behind `TcpStream.connect`.
struct ConnectRace {
    /// Addresses not yet tried, in the order to try them.
    addrs: Vec<SocketAddress>
    next: uint
    /// Connects in flight.
    attempts: Vec<Socket>
    /// When the next attempt starts if none has finished.
    delay: Option<Sleep>
    last: Option<Error>
}

implement Unpin for ConnectRace {}

implement ConnectRace {
    func new(addrs: Vec<SocketAddress>) -> ConnectRace {
        ConnectRace { addrs: interleave(addrs), next: 0, attempts: Vec.new(), delay: Option.None, last: Option.None }
    }

    // Starts the next address; `Some` if it connected at once.
    func start(&mut self) -> Option<Socket> {
        while self.next < self.addrs.len() {
            let addr = self.addrs[self.next]
            self.next += 1
            match Socket.new(&addr, SOCK_STREAM) {
                CoreResult.Ok(socket) => match socket.startConnect(&addr) {
                    CoreResult.Ok(true) => return Option.Some(socket)
                    CoreResult.Ok(false) => {
                        self.attempts.push(socket)
                        self.delay = Option.Some(sleep(Duration.fromMillis(ATTEMPT_DELAY_MS)))
                        return Option.None
                    }
                    CoreResult.Err(e) => self.last = Option.Some(e)
                }
                CoreResult.Err(e) => self.last = Option.Some(e)
            }
        }
        Option.None
    }
}

implement Future for ConnectRace {
    type Output = Result<TcpStream>

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<Result<TcpStream>> {
        let this = unsafe { self.getUncheckedMut() }
        loop {
            if this.attempts.isEmpty() {
                if this.next >= this.addrs.len() {
                    return Poll.Ready(CoreResult.Err(match this.last.take() {
                        Option.Some(e) => e
                        Option.None => Error.fromStatic(ErrorKind.InvalidInput, "could not resolve to any addresses")
                    }))
                }
                match this.start() {
                    Option.Some(socket) => return Poll.Ready(CoreResult.Ok(TcpStream { socket }))
                    Option.None => continue
                }
            }
            // Poll every attempt in flight; the first to finish wins.
            var i: uint = 0
            while i < this.attempts.len() {
                let s = &this.attempts[i]
                let polled = match s.readiness() {
                    CoreResult.Ok(r) => r.pollIo(Interest.Write, cx, func() -> error<Error> { s.connectResult()? })
                    CoreResult.Err(e) => Poll.Ready(CoreResult.Err(e))
                }
                match polled {
                    Poll.Ready(CoreResult.Ok(())) => {
                        let socket = this.attempts.swapRemove(i)
                        return Poll.Ready(CoreResult.Ok(TcpStream { socket }))
                    }
                    Poll.Ready(CoreResult.Err(e)) => {
                        let _failed = this.attempts.swapRemove(i)
                        this.last = Option.Some(e)
                    }
                    Poll.Pending => i += 1
                }
            }
            if this.next >= this.addrs.len() {
                if this.attempts.isEmpty() {
                    continue
                }
                return Poll.Pending
            }
            if this.attempts.isEmpty() {
                // A failure starts the next address at once.
                continue
            }
            let fired = match &mut this.delay {
                Option.Some(d) => Pin.new(d).poll(cx).isReady()
                Option.None => true
            }
            if !fired {
                return Poll.Pending
            }
            match this.start() {
                Option.Some(socket) => return Poll.Ready(CoreResult.Ok(TcpStream { socket }))
                Option.None => {}
            }
        }
    }
}

// Alternates address families, starting with the first address's
// (RFC 8305 section 4).
func interleave(addrs: Vec<SocketAddress>) -> Vec<SocketAddress> {
    if addrs.len() < 3 {
        return addrs
    }
    let firstV6 = addrs[0].isV6()
    var same = Vec.new()
    var other = Vec.new()
    for a in addrs.iter() {
        if a.isV6() == firstV6 { same.push(*a) } else { other.push(*a) }
    }
    var out = Vec.withCapacity(addrs.len())
    var i: uint = 0
    while i < same.len() || i < other.len() {
        if i < same.len() { out.push(same[i]) }
        if i < other.len() { out.push(other[i]) }
        i += 1
    }
    out
}
