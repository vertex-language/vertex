// The socket layer under `net`: BSD socket calls, per-OS constants, and
// `sockaddr` conversion: BSD sockets on macOS, Linux and Android, Winsock
// on Windows (where a socket is a 64-bit `SOCKET`, kept in the `c_int` the
// rest of `net` passes around: its value always fits).

package net

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Drop } from "core/ops"
import { sizeOf } from "core/mem"
import { Duration } from "core/time"
import { Error, ErrorKind, Result, Slice } from "std/io"
import { Instant } from "std/time"
import { AtomicUint, Ordering } from "core/sync/atomic"
import { FnMut } from "core/ops"
import { Box } from "alloc/boxed"
import { Readiness, Interest } from "std/task"
import { yieldNow } from "std/thread"
@cfg(target_os = "windows")
import { null } from "core/ptr"
@cfg(target_os = "windows")
import { Vec } from "alloc/vec"
@cfg(target_os = "windows")
import "std/sys"

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func socket(domain: c_int, ty: c_int, protocol: c_int) -> c_int
    func bind(fd: c_int, address: *const uint8, len: uint32) -> c_int
    func listen(fd: c_int, backlog: c_int) -> c_int
    func accept(fd: c_int, address: *mut uint8, len: *mut uint32) -> c_int
    func connect(fd: c_int, address: *const uint8, len: uint32) -> c_int
    func send(fd: c_int, buf: *const uint8, len: uint, flags: c_int) -> int
    func recv(fd: c_int, buf: *mut uint8, len: uint, flags: c_int) -> int
    func sendto(fd: c_int, buf: *const uint8, len: uint, flags: c_int, address: *const uint8, alen: uint32) -> int
    func recvfrom(fd: c_int, buf: *mut uint8, len: uint, flags: c_int, address: *mut uint8, alen: *mut uint32) -> int
    func shutdown(fd: c_int, how: c_int) -> c_int
    func getsockname(fd: c_int, address: *mut uint8, len: *mut uint32) -> c_int
    func getpeername(fd: c_int, address: *mut uint8, len: *mut uint32) -> c_int
    func setsockopt(fd: c_int, level: c_int, name: c_int, value: *const uint8, len: uint32) -> c_int
    func getsockopt(fd: c_int, level: c_int, name: c_int, value: *mut uint8, len: *mut uint32) -> c_int
    func close(fd: c_int) -> c_int
    func fcntl(fd: c_int, cmd: c_int, ...) -> c_int
    func poll(fds: *mut PollFd, count: uint, timeoutMs: c_int) -> c_int
    func writev(fd: c_int, iov: *const Slice, count: c_int) -> int
}

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const AF_INET: c_int = 2
@cfg(any(target_os = "linux", target_os = "android"))
internal const AF_INET: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const AF_INET6: c_int = 30
@cfg(any(target_os = "linux", target_os = "android"))
internal const AF_INET6: c_int = 10
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SOCK_STREAM: c_int = 1
@cfg(any(target_os = "linux", target_os = "android"))
internal const SOCK_STREAM: c_int = 1
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SOCK_DGRAM: c_int = 2
@cfg(any(target_os = "linux", target_os = "android"))
internal const SOCK_DGRAM: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SOCK_CLOEXEC: c_int = 0
@cfg(any(target_os = "linux", target_os = "android"))
internal const SOCK_CLOEXEC: c_int = 524288
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SOL_SOCKET: c_int = 65535
@cfg(any(target_os = "linux", target_os = "android"))
internal const SOL_SOCKET: c_int = 1
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SO_REUSEADDR: c_int = 4
@cfg(any(target_os = "linux", target_os = "android"))
internal const SO_REUSEADDR: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SO_REUSEPORT: c_int = 512
@cfg(any(target_os = "linux", target_os = "android"))
internal const SO_REUSEPORT: c_int = 15
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SO_KEEPALIVE: c_int = 8
@cfg(any(target_os = "linux", target_os = "android"))
internal const SO_KEEPALIVE: c_int = 9
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SO_BROADCAST: c_int = 32
@cfg(any(target_os = "linux", target_os = "android"))
internal const SO_BROADCAST: c_int = 6
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SO_LINGER: c_int = 4224
@cfg(any(target_os = "linux", target_os = "android"))
internal const SO_LINGER: c_int = 13
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SO_ERROR: c_int = 4103
@cfg(any(target_os = "linux", target_os = "android"))
internal const SO_ERROR: c_int = 4
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SO_RCVTIMEO: c_int = 4102
@cfg(any(target_os = "linux", target_os = "android"))
internal const SO_RCVTIMEO: c_int = 20
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SO_SNDTIMEO: c_int = 4101
@cfg(any(target_os = "linux", target_os = "android"))
internal const SO_SNDTIMEO: c_int = 21
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SO_NOSIGPIPE: c_int = 4130
@cfg(any(target_os = "linux", target_os = "android"))
internal const SO_NOSIGPIPE: c_int = 0
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const IPPROTO_IP: c_int = 0
@cfg(any(target_os = "linux", target_os = "android"))
internal const IPPROTO_IP: c_int = 0
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const IPPROTO_TCP: c_int = 6
@cfg(any(target_os = "linux", target_os = "android"))
internal const IPPROTO_TCP: c_int = 6
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const IPPROTO_IPV6: c_int = 41
@cfg(any(target_os = "linux", target_os = "android"))
internal const IPPROTO_IPV6: c_int = 41
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const TCP_NODELAY: c_int = 1
@cfg(any(target_os = "linux", target_os = "android"))
internal const TCP_NODELAY: c_int = 1
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const TCP_KEEPIDLE: c_int = 16
@cfg(any(target_os = "linux", target_os = "android"))
internal const TCP_KEEPIDLE: c_int = 4
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const TCP_KEEPINTVL: c_int = 257
@cfg(any(target_os = "linux", target_os = "android"))
internal const TCP_KEEPINTVL: c_int = 5
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const TCP_KEEPCNT: c_int = 258
@cfg(any(target_os = "linux", target_os = "android"))
internal const TCP_KEEPCNT: c_int = 6
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const IP_TTL: c_int = 4
@cfg(any(target_os = "linux", target_os = "android"))
internal const IP_TTL: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const IP_MULTICAST_TTL: c_int = 10
@cfg(any(target_os = "linux", target_os = "android"))
internal const IP_MULTICAST_TTL: c_int = 33
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const IP_MULTICAST_LOOP: c_int = 11
@cfg(any(target_os = "linux", target_os = "android"))
internal const IP_MULTICAST_LOOP: c_int = 34
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const IP_ADD_MEMBERSHIP: c_int = 12
@cfg(any(target_os = "linux", target_os = "android"))
internal const IP_ADD_MEMBERSHIP: c_int = 35
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const IP_DROP_MEMBERSHIP: c_int = 13
@cfg(any(target_os = "linux", target_os = "android"))
internal const IP_DROP_MEMBERSHIP: c_int = 36
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const IPV6_UNICAST_HOPS: c_int = 4
@cfg(any(target_os = "linux", target_os = "android"))
internal const IPV6_UNICAST_HOPS: c_int = 16
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const IPV6_MULTICAST_LOOP: c_int = 11
@cfg(any(target_os = "linux", target_os = "android"))
internal const IPV6_MULTICAST_LOOP: c_int = 19
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const IPV6_JOIN_GROUP: c_int = 12
@cfg(any(target_os = "linux", target_os = "android"))
internal const IPV6_JOIN_GROUP: c_int = 20
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const IPV6_LEAVE_GROUP: c_int = 13
@cfg(any(target_os = "linux", target_os = "android"))
internal const IPV6_LEAVE_GROUP: c_int = 21
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const IPV6_V6ONLY: c_int = 27
@cfg(any(target_os = "linux", target_os = "android"))
internal const IPV6_V6ONLY: c_int = 26
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const MSG_PEEK: c_int = 2
@cfg(any(target_os = "linux", target_os = "android"))
internal const MSG_PEEK: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const MSG_NOSIGNAL: c_int = 0
@cfg(any(target_os = "linux", target_os = "android"))
internal const MSG_NOSIGNAL: c_int = 16384
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const F_SETFD: c_int = 2
@cfg(any(target_os = "linux", target_os = "android"))
internal const F_SETFD: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const F_GETFL: c_int = 3
@cfg(any(target_os = "linux", target_os = "android"))
internal const F_GETFL: c_int = 3
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const F_SETFL: c_int = 4
@cfg(any(target_os = "linux", target_os = "android"))
internal const F_SETFL: c_int = 4
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const F_DUPFD_CLOEXEC: c_int = 67
@cfg(any(target_os = "linux", target_os = "android"))
internal const F_DUPFD_CLOEXEC: c_int = 1030
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const FD_CLOEXEC: c_int = 1
@cfg(any(target_os = "linux", target_os = "android"))
internal const FD_CLOEXEC: c_int = 1
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const O_NONBLOCK: c_int = 4
@cfg(any(target_os = "linux", target_os = "android"))
internal const O_NONBLOCK: c_int = 2048
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const EINTR: int32 = 4
@cfg(any(target_os = "linux", target_os = "android"))
internal const EINTR: int32 = 4
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const EINPROGRESS: int32 = 36
@cfg(any(target_os = "linux", target_os = "android"))
internal const EINPROGRESS: int32 = 115
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const EISCONN: int32 = 56
@cfg(any(target_os = "linux", target_os = "android"))
internal const EISCONN: int32 = 106
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const POLLIN: int16 = 1
@cfg(any(target_os = "linux", target_os = "android"))
internal const POLLIN: int16 = 1
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const POLLOUT: int16 = 4
@cfg(any(target_os = "linux", target_os = "android"))
internal const POLLOUT: int16 = 4
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const POLLERR: int16 = 8
@cfg(any(target_os = "linux", target_os = "android"))
internal const POLLERR: int16 = 8
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const POLLHUP: int16 = 16
@cfg(any(target_os = "linux", target_os = "android"))
internal const POLLHUP: int16 = 16

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const SOCK_NONBLOCK: c_int = 0
@cfg(any(target_os = "linux", target_os = "android"))
internal const SOCK_NONBLOCK: c_int = 0x800
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
internal const EAGAIN: int32 = 35
@cfg(any(target_os = "linux", target_os = "android"))
internal const EAGAIN: int32 = 11

/// One `struct pollfd` (`WSAPOLLFD` on Windows, whose socket is 64 bits).
@cfg(not(target_os = "windows"))
internal struct PollFd {
    fd: c_int
    events: int16
    revents: int16
}

@cfg(target_os = "windows")
internal struct PollFd {
    fd: uint64
    events: int16
    revents: int16
}

/// A `sockaddr_storage`: room for any address the OS returns.
internal struct RawAddress {
    bytes: [uint8; 128]
    len: uint32
}

implement RawAddress {
    internal func empty() -> RawAddress { RawAddress { bytes: [0; 128], len: 128 } }
}

func putUint16Be(b: &mut [uint8; 128], at: uint, v: uint16) {
    b[at] = (v >> 8) as uint8
    b[at + 1] = v as uint8
}

func putUint32Le(b: &mut [uint8; 128], at: uint, v: uint32) {
    b[at] = v as uint8
    b[at + 1] = (v >> 8) as uint8
    b[at + 2] = (v >> 16) as uint8
    b[at + 3] = (v >> 24) as uint8
}

func getUint16Be(b: &[uint8; 128], at: uint) -> uint16 {
    ((b[at] as uint16) << 8) | b[at + 1] as uint16
}

func getUint32Le(b: &[uint8; 128], at: uint) -> uint32 {
    (b[at] as uint32) | ((b[at + 1] as uint32) << 8) | ((b[at + 2] as uint32) << 16) | ((b[at + 3] as uint32) << 24)
}

// The family field: Darwin's `sockaddr` starts with a length byte and a
// one-byte family; Linux's starts with a two-byte family.
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
func putFamily(b: &mut [uint8; 128], len: uint32, family: c_int) {
    b[0] = len as uint8
    b[1] = family as uint8
}

@cfg(any(target_os = "linux", target_os = "android", target_os = "windows"))
func putFamily(b: &mut [uint8; 128], len: uint32, family: c_int) {
    b[0] = family as uint8
    b[1] = (family >> 8) as uint8
}

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
func getFamily(b: &[uint8; 128]) -> c_int { b[1] as c_int }

@cfg(any(target_os = "linux", target_os = "android", target_os = "windows"))
func getFamily(b: &[uint8; 128]) -> c_int { (b[0] as c_int) | ((b[1] as c_int) << 8) }

/// `addr` as a `sockaddr_in` or `sockaddr_in6`.
internal func encodeAddress(addr: &SocketAddress) -> RawAddress {
    var raw = RawAddress { bytes: [0; 128], len: 0 }
    match addr {
        SocketAddress.V4(a) => {
            raw.len = 16
            putFamily(&mut raw.bytes, 16, AF_INET)
            putUint16Be(&mut raw.bytes, 2, a.port())
            let o = a.ip().octets()
            var i: uint = 0
            while i < 4 {
                raw.bytes[4 + i] = o[i]
                i += 1
            }
        }
        SocketAddress.V6(a) => {
            raw.len = 28
            putFamily(&mut raw.bytes, 28, AF_INET6)
            putUint16Be(&mut raw.bytes, 2, a.port())
            putUint32Le(&mut raw.bytes, 4, a.flowInfo())
            let o = a.ip().octets()
            var i: uint = 0
            while i < 16 {
                raw.bytes[8 + i] = o[i]
                i += 1
            }
            putUint32Le(&mut raw.bytes, 24, a.scopeId())
        }
    }
    raw
}

/// The address in a `sockaddr` the OS filled in.
internal func decodeAddress(raw: &RawAddress) -> Result<SocketAddress> {
    let b = &raw.bytes
    let family = getFamily(b)
    if family == AF_INET && raw.len >= 16 {
        let ip = Ipv4Address.new(b[4], b[5], b[6], b[7])
        CoreResult.Ok(SocketAddress.V4(SocketAddressV4.new(ip, getUint16Be(b, 2))))
    } else if family == AF_INET6 && raw.len >= 28 {
        var o: [uint8; 16] = [0; 16]
        var i: uint = 0
        while i < 16 {
            o[i] = b[8 + i]
            i += 1
        }
        let ip = Ipv6Address.from(o)
        CoreResult.Ok(SocketAddress.V6(SocketAddressV6.new(ip, getUint16Be(b, 2), getUint32Le(b, 4), getUint32Le(b, 24))))
    } else {
        CoreResult.Err(Error.fromStatic(ErrorKind.InvalidInput, "invalid argument"))
    }
}

func family(addr: &SocketAddress) -> c_int {
    match addr {
        SocketAddress.V4(_) => AF_INET
        SocketAddress.V6(_) => AF_INET6
    }
}

func check(rc: c_int) -> Result<c_int> {
    if rc < 0 { CoreResult.Err(Error.lastOsError()) } else { CoreResult.Ok(rc) }
}

func checkSize(rc: int) -> Result<uint> {
    if rc < 0 { CoreResult.Err(Error.lastOsError()) } else { CoreResult.Ok(rc as uint) }
}

func isWouldBlock(r: &Result<uint>) -> bool {
    match r {
        CoreResult.Err(e) => e.kind() == ErrorKind.WouldBlock
        CoreResult.Ok(_) => false
    }
}

/// Waits until `fd` has one of `events`, or `timeout` passes (`false`).
internal func waitFd(fd: c_int, events: int16, timeout: Option<Duration>) -> Result<bool> {
    let start = Instant.now()
    var pfd = PollFd { fd: pollTarget(fd), events, revents: 0 }
    loop {
        let ms: c_int = match timeout {
            Option.None => -1
            Option.Some(t) => {
                let elapsed = start.elapsed()
                if elapsed >= t {
                    return CoreResult.Ok(false)
                }
                var left = t.saturatingSub(elapsed).asMillis()
                // Round up, so a sub-millisecond wait isn't a busy loop.
                if left * 1000000 < t.saturatingSub(elapsed).asNanos() { left += 1 }
                if left > 0x7FFFFFFF { 0x7FFFFFFF } else { left as c_int }
            }
        }
        let n = unsafe { poll(&mut pfd, 1, ms) }
        if n > 0 {
            return CoreResult.Ok(true)
        }
        if n < 0 {
            let e = Error.lastOsError()
            if e.kind() != ErrorKind.Interrupted {
                return CoreResult.Err(e)
            }
        }
    }
}

/// An open socket, closed on drop. The descriptor is always non-blocking:
/// the `…Blocking` calls wait in `poll(2)` and the async ones in the
/// reactor, which it joins on its first async call.
internal struct Socket {
    fd: c_int
    /// `setNonBlocking(true)`: blocking calls fail with `WouldBlock`
    /// instead of waiting.
    userNonBlocking: AtomicUint
    /// Read and write timeouts in nanoseconds; 0 for none.
    readTimeout: AtomicUint
    writeTimeout: AtomicUint
    /// 0, REGISTERING, or a `Box<Readiness>` pointer.
    readiness: AtomicUint
}

const REGISTERING: uint = 1

implement Drop for Socket {
    func drop(&mut self) {
        let p = self.readiness.load(Ordering.Acquire)
        if p > REGISTERING {
            // Leave the reactor before the descriptor number can be reused.
            let _r = unsafe { Box.fromRaw(p as *mut Readiness) }
        }
        if self.fd >= 0 {
            let _ = unsafe { close(self.fd) }
            self.fd = -1
        }
    }
}

// Close-on-exec and non-blocking, and on Darwin no SIGPIPE from writes to
// a closed peer (Linux passes MSG_NOSIGNAL to each send instead).
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
func prepare(fd: c_int) -> Result<()> {
    check(unsafe { fcntl(fd, F_SETFD, FD_CLOEXEC) })?;
    let flags = check(unsafe { fcntl(fd, F_GETFL) })?
    check(unsafe { fcntl(fd, F_SETFL, flags | O_NONBLOCK) })?;
    let one: c_int = 1
    check(unsafe { setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one as *const c_int as *const uint8, 4) })?;
    CoreResult.Ok(())
}

// `socket` and `accept4` already set both flags.
@cfg(any(target_os = "linux", target_os = "android"))
func prepare(fd: c_int) -> Result<()> { CoreResult.Ok(()) }

// Non-blocking, and not inherited by child processes. Windows has no
// SIGPIPE to turn off.
@cfg(target_os = "windows")
func prepare(fd: c_int) -> Result<()> {
    var on: uint32 = 1
    check(unsafe { sys.ioctlsocket(fd as uint64, sys.FIONBIO, &mut on as *mut uint32) })?;
    // HANDLE_FLAG_INHERIT
    let _ = unsafe { sys.SetHandleInformation(fd as sys.Handle, 1, 0) }
    CoreResult.Ok(())
}

@cfg(target_os = "windows")
func acceptRaw(fd: c_int, raw: &mut RawAddress) -> c_int {
    var len = raw.len as c_int
    let s = unsafe { sys.accept(fd as uint64, raw.bytes.asMutPtr(), &mut len as *mut c_int) }
    raw.len = len as uint32
    s as c_int
}

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
func acceptRaw(fd: c_int, raw: &mut RawAddress) -> c_int {
    unsafe { accept(fd, raw.bytes.asMutPtr(), &mut raw.len) }
}

@cfg(any(target_os = "linux", target_os = "android"))
unsafe extern "C" {
    func accept4(fd: c_int, address: *mut uint8, len: *mut uint32, flags: c_int) -> c_int
}

@cfg(any(target_os = "linux", target_os = "android"))
func acceptRaw(fd: c_int, raw: &mut RawAddress) -> c_int {
    unsafe { accept4(fd, raw.bytes.asMutPtr(), &mut raw.len, SOCK_CLOEXEC | SOCK_NONBLOCK) }
}

/// Timeouts must be positive, as in Rust.
internal func zeroTimeout() -> Error {
    Error.fromStatic(ErrorKind.InvalidInput, "cannot set a 0 duration timeout")
}

func durationNanos(d: Duration) -> uint {
    let n = d.asNanos()
    if n > 0xFFFFFFFFFFFFFFFF { 0xFFFFFFFFFFFFFFFF } else { n as uint }
}

func nanosDuration(n: uint) -> Option<Duration> {
    if n == 0 { Option.None } else { Option.Some(Duration.fromNanos(n as uint64)) }
}

implement Socket {
    func wrap(fd: c_int) -> Socket {
        Socket {
            fd,
            userNonBlocking: AtomicUint.new(0),
            readTimeout: AtomicUint.new(0),
            writeTimeout: AtomicUint.new(0),
            readiness: AtomicUint.new(0),
        }
    }

    /// A new socket of `ty` (`SOCK_STREAM` or `SOCK_DGRAM`) for `addr`'s family.
    internal func new(addr: &SocketAddress, ty: c_int) -> Result<Socket> {
        netInit()
        let fd = check(unsafe { socket(family(addr), ty | SOCK_CLOEXEC | SOCK_NONBLOCK, 0) })?
        let s = Socket.wrap(fd)
        prepare(fd)?;
        CoreResult.Ok(s)
    }

    internal func fd(&self) -> c_int { self.fd }

    /// This socket's reactor registration, made on first use.
    internal func readiness(&self) -> Result<&Readiness> {
        loop {
            let p = self.readiness.load(Ordering.Acquire)
            if p > REGISTERING {
                return CoreResult.Ok(unsafe { &*(p as *const Readiness) })
            }
            if p == REGISTERING {
                yieldNow()
                continue
            }
            if self.readiness.compareExchange(0, REGISTERING, Ordering.AcqRel, Ordering.Acquire).isOk() {
                match Readiness.register(self.fd) {
                    CoreResult.Ok(r) => {
                        let raw = Box.intoRaw(Box.new(r)) as uint
                        self.readiness.store(raw, Ordering.Release)
                    }
                    CoreResult.Err(e) => {
                        self.readiness.store(0, Ordering.Release)
                        return CoreResult.Err(e)
                    }
                }
            }
        }
    }

    // Runs `op` until it doesn't fail with `WouldBlock`, waiting in
    // `poll(2)` for `events` up to `timeout` between tries. Rust's blocking
    // semantics: a timeout fails with `WouldBlock` (EAGAIN), and in
    // non-blocking mode the first `WouldBlock` is returned as it is.
    func blocking<T, F: FnMut() -> Result<T>>(&self, events: int16, timeoutNanos: uint, var op: F) -> Result<T> {
        let timeout = nanosDuration(timeoutNanos)
        loop {
            match op() {
                CoreResult.Err(e) if e.kind() == ErrorKind.WouldBlock => {
                    if self.userNonBlocking.load(Ordering.Relaxed) != 0 {
                        return CoreResult.Err(e)
                    }
                    if !waitFd(self.fd, events, timeout)? {
                        return CoreResult.Err(Error.fromRawOsError(EAGAIN))
                    }
                }
                result => return result
            }
        }
    }

    internal func bind(&self, addr: &SocketAddress) -> Result<()> {
        let raw = encodeAddress(addr)
        check(unsafe { bind(self.fd, raw.bytes.asPtr(), raw.len) })?;
        CoreResult.Ok(())
    }

    internal func listen(&self, backlog: c_int) -> Result<()> {
        check(unsafe { listen(self.fd, backlog) })?;
        CoreResult.Ok(())
    }

    /// Starts a connect: `Ok(true)` if it finished at once, `Ok(false)` if
    /// it's in progress, retrying on `EINTR`.
    internal func startConnect(&self, addr: &SocketAddress) -> Result<bool> {
        let raw = encodeAddress(addr)
        loop {
            if unsafe { connect(self.fd, raw.bytes.asPtr(), raw.len) } == 0 {
                return CoreResult.Ok(true)
            }
            let e = Error.lastOsError()
            match e.rawOsError() {
                Option.Some(c) if c == EINTR => continue
                Option.Some(c) if c == EINPROGRESS => return CoreResult.Ok(false)
                Option.Some(c) if c == EISCONN => return CoreResult.Ok(true)
                _ => return CoreResult.Err(e)
            }
        }
    }

    /// Whether an in-progress connect has finished: `Ok(())` once it has,
    /// `WouldBlock` while it hasn't, or the error it failed with.
    internal func connectResult(&self) -> Result<()> {
        match self.takeError()? {
            Option.Some(e) => return CoreResult.Err(e)
            Option.None => {}
        }
        if isConnected(self)? {
            return CoreResult.Ok(())
        }
        let e = Error.lastOsError()
        // The connect may have failed since `SO_ERROR` was read: Darwin
        // then fails `getpeername` with `EINVAL`, so look again.
        match self.takeError()? {
            Option.Some(failed) => return CoreResult.Err(failed)
            Option.None => {}
        }
        if e.kind() == ErrorKind.NotConnected {
            CoreResult.Err(Error.fromRawOsError(EAGAIN))
        } else {
            CoreResult.Err(e)
        }
    }

    /// `connect`, waiting for it to finish (Rust's blocking `connect`).
    internal func connect(&self, addr: &SocketAddress) -> Result<()> {
        if self.startConnect(addr)? {
            return CoreResult.Ok(())
        }
        self.finishConnect(Option.None)
    }

    /// `connect`, failing with `TimedOut` after `timeout` (Rust's
    /// `connect_timeout`). A zero timeout is an `InvalidInput` error.
    internal func connectTimeout(&self, addr: &SocketAddress, timeout: Duration) -> Result<()> {
        if timeout.isZero() {
            return CoreResult.Err(zeroTimeout())
        }
        if self.startConnect(addr)? {
            return CoreResult.Ok(())
        }
        self.finishConnect(Option.Some(timeout))
    }

    func finishConnect(&self, timeout: Option<Duration>) -> Result<()> {
        let start = Instant.now()
        loop {
            let left = match timeout {
                Option.Some(t) => {
                    let elapsed = start.elapsed()
                    if elapsed >= t {
                        return CoreResult.Err(Error.fromStatic(ErrorKind.TimedOut, "connection timed out"))
                    }
                    Option.Some(t.saturatingSub(elapsed))
                }
                Option.None => Option.None
            }
            // Linux reports a failed connect as POLLERR or POLLHUP, macOS
            // as POLLOUT; SO_ERROR says which it was on both.
            if waitFd(self.fd, POLLOUT, left)? {
                match self.connectResult() {
                    CoreResult.Err(e) if e.kind() == ErrorKind.WouldBlock => {}
                    result => return result
                }
            }
        }
    }

    /// One `accept` attempt, retried on `EINTR`; `WouldBlock` if nothing waits.
    internal func tryAccept(&self) -> Result<(Socket, SocketAddress)> {
        loop {
            var raw = RawAddress.empty()
            let fd = acceptRaw(self.fd, &mut raw)
            if fd >= 0 {
                let s = Socket.wrap(fd)
                prepare(fd)?;
                let addr = decodeAddress(&raw)?
                return CoreResult.Ok((s, addr))
            }
            let e = Error.lastOsError()
            if e.kind() != ErrorKind.Interrupted {
                return CoreResult.Err(e)
            }
        }
    }

    internal func accept(&self) -> Result<(Socket, SocketAddress)> {
        self.blocking(POLLIN, 0, func() -> Result<(Socket, SocketAddress)> { self.tryAccept() })
    }

    internal func tryRecv(&self, buf: &mut [uint8], flags: c_int) -> Result<uint> {
        checkSize(unsafe { recv(self.fd, buf.asMutPtr(), buf.len(), flags) })
    }

    internal func tryRecvFrom(&self, buf: &mut [uint8], flags: c_int) -> Result<(uint, SocketAddress)> {
        var raw = RawAddress.empty()
        let n = checkSize(unsafe { recvfrom(self.fd, buf.asMutPtr(), buf.len(), flags, raw.bytes.asMutPtr(), &mut raw.len) })?
        CoreResult.Ok((n, decodeAddress(&raw)?))
    }

    internal func trySend(&self, buf: &[uint8]) -> Result<uint> {
        checkSize(unsafe { send(self.fd, buf.asPtr(), buf.len(), MSG_NOSIGNAL) })
    }

    internal func trySendTo(&self, buf: &[uint8], addr: &SocketAddress) -> Result<uint> {
        let raw = encodeAddress(addr)
        checkSize(unsafe { sendto(self.fd, buf.asPtr(), buf.len(), MSG_NOSIGNAL, raw.bytes.asPtr(), raw.len) })
    }

    /// Up to `IOV_MAX` buffers in one `writev`. `io.Slice` has `iovec`'s
    /// layout; the process ignores `SIGPIPE`, so a closed peer is `EPIPE`.
    internal func tryWritev(&self, bufs: &[Slice]) -> Result<uint> {
        let count = if bufs.len() > 1024 { 1024 } else { bufs.len() }
        checkSize(unsafe { writev(self.fd, bufs.asPtr(), count as c_int) })
    }

    // The async forms, waiting in the reactor.

    internal async func recvAsync(&self, buf: &mut [uint8], flags: c_int) -> Result<uint> {
        self.readiness()?.io(Interest.Read, func() -> Result<uint> { self.tryRecv(buf, flags) }).await
    }

    internal async func sendAsync(&self, buf: &[uint8]) -> Result<uint> {
        self.readiness()?.io(Interest.Write, func() -> Result<uint> { self.trySend(buf) }).await
    }

    internal async func writevAsync(&self, bufs: &[Slice]) -> Result<uint> {
        self.readiness()?.io(Interest.Write, func() -> Result<uint> { self.tryWritev(bufs) }).await
    }

    internal func recv(&self, buf: &mut [uint8], flags: c_int) -> Result<uint> {
        let t = self.readTimeout.load(Ordering.Relaxed)
        self.blocking(POLLIN, t, func() -> Result<uint> { self.tryRecv(buf, flags) })
    }

    internal func recvFrom(&self, buf: &mut [uint8], flags: c_int) -> Result<(uint, SocketAddress)> {
        let t = self.readTimeout.load(Ordering.Relaxed)
        self.blocking(POLLIN, t, func() -> Result<(uint, SocketAddress)> { self.tryRecvFrom(buf, flags) })
    }

    internal func send(&self, buf: &[uint8]) -> Result<uint> {
        let t = self.writeTimeout.load(Ordering.Relaxed)
        self.blocking(POLLOUT, t, func() -> Result<uint> { self.trySend(buf) })
    }

    internal func sendTo(&self, buf: &[uint8], addr: &SocketAddress) -> Result<uint> {
        let t = self.writeTimeout.load(Ordering.Relaxed)
        self.blocking(POLLOUT, t, func() -> Result<uint> { self.trySendTo(buf, addr) })
    }

    internal func shutdown(&self, how: c_int) -> Result<()> {
        check(unsafe { shutdown(self.fd, how) })?;
        CoreResult.Ok(())
    }

    internal func localAddress(&self) -> Result<SocketAddress> {
        var raw = RawAddress.empty()
        check(unsafe { getsockname(self.fd, raw.bytes.asMutPtr(), &mut raw.len) })?;
        decodeAddress(&raw)
    }

    internal func remoteAddress(&self) -> Result<SocketAddress> {
        var raw = RawAddress.empty()
        check(unsafe { getpeername(self.fd, raw.bytes.asMutPtr(), &mut raw.len) })?;
        decodeAddress(&raw)
    }

    internal func setOption<T>(&self, level: c_int, name: c_int, value: T) -> Result<()> {
        let p = &value as *const T as *const uint8
        check(unsafe { setsockopt(self.fd, level, name, p, sizeOf<T>() as uint32) })?;
        CoreResult.Ok(())
    }

    internal func option<T>(&self, level: c_int, name: c_int, initial: T) -> Result<T> {
        var value = initial
        var len = sizeOf<T>() as uint32
        let p = &mut value as *mut T as *mut uint8
        check(unsafe { getsockopt(self.fd, level, name, p, &mut len) })?;
        CoreResult.Ok(value)
    }

    internal func setFlag(&self, level: c_int, name: c_int, on: bool) -> Result<()> {
        self.setOption(level, name, if on { 1 as c_int } else { 0 as c_int })
    }

    internal func flag(&self, level: c_int, name: c_int) -> Result<bool> {
        CoreResult.Ok(self.option(level, name, 0 as c_int)? != 0)
    }

    /// How long blocking reads wait; `None` waits forever.
    internal func setReadTimeout(&self, timeout: Option<Duration>) -> Result<()> {
        self.readTimeout.store(timeoutNanos(timeout)?, Ordering.Relaxed)
        CoreResult.Ok(())
    }

    internal func setWriteTimeout(&self, timeout: Option<Duration>) -> Result<()> {
        self.writeTimeout.store(timeoutNanos(timeout)?, Ordering.Relaxed)
        CoreResult.Ok(())
    }

    internal func readTimeout(&self) -> Option<Duration> { nanosDuration(self.readTimeout.load(Ordering.Relaxed)) }
    internal func writeTimeout(&self) -> Option<Duration> { nanosDuration(self.writeTimeout.load(Ordering.Relaxed)) }

    /// Rust's `set_nonblocking` for the blocking calls; async calls never
    /// block either way.
    internal func setNonBlocking(&self, on: bool) -> Result<()> {
        self.userNonBlocking.store(if on { 1 } else { 0 }, Ordering.Relaxed)
        CoreResult.Ok(())
    }

    /// The pending `SO_ERROR`, which reading clears.
    internal func takeError(&self) -> Result<Option<Error>> {
        let code = self.option(SOL_SOCKET, SO_ERROR, 0 as c_int)?
        if code == 0 {
            CoreResult.Ok(Option.None)
        } else {
            CoreResult.Ok(Option.Some(Error.fromRawOsError(code)))
        }
    }

    /// A second handle to the same socket, close-on-exec, with the same
    /// timeouts and mode.
    internal func tryClone(&self) -> Result<Socket> {
        let fd = dupSocket(self.fd)?
        let s = Socket.wrap(fd)
        s.userNonBlocking.store(self.userNonBlocking.load(Ordering.Relaxed), Ordering.Relaxed)
        s.readTimeout.store(self.readTimeout.load(Ordering.Relaxed), Ordering.Relaxed)
        s.writeTimeout.store(self.writeTimeout.load(Ordering.Relaxed), Ordering.Relaxed)
        CoreResult.Ok(s)
    }
}

func timeoutNanos(timeout: Option<Duration>) -> Result<uint> {
    match timeout {
        Option.Some(d) => {
            if d.isZero() {
                return CoreResult.Err(zeroTimeout())
            }
            CoreResult.Ok(durationNanos(d))
        }
        Option.None => CoreResult.Ok(0)
    }
}

/// A `struct linger`: two `int`s, or on Windows two `u_short`s.
@cfg(not(target_os = "windows"))
internal struct Linger {
    onOff: c_int
    seconds: c_int
}

@cfg(target_os = "windows")
internal struct Linger {
    onOff: uint16
    seconds: uint16
}

implement Linger {
    @cfg(not(target_os = "windows"))
    internal func new(on: bool, secs: uint64) -> Linger {
        Linger { onOff: if on { 1 } else { 0 }, seconds: if secs > 0x7FFF_FFFF { 0x7FFF_FFFF } else { secs as c_int } }
    }

    @cfg(target_os = "windows")
    internal func new(on: bool, secs: uint64) -> Linger {
        Linger { onOff: if on { 1 } else { 0 }, seconds: if secs > 0xFFFF { 0xFFFF } else { secs as uint16 } }
    }

    internal func isOn(&self) -> bool { self.onOff != 0 }

    internal func secs(&self) -> uint64 { self.seconds as uint64 }
}

/// `fd` as `PollFd` holds it.
@cfg(not(target_os = "windows"))
func pollTarget(fd: c_int) -> c_int { fd }
@cfg(target_os = "windows")
func pollTarget(fd: c_int) -> uint64 { fd as uint64 }

/// Before the first socket: Winsock must be started on Windows.
@cfg(not(target_os = "windows"))
internal func netInit() {}

@cfg(target_os = "windows")
internal func netInit() {
    sys.wsaInit()
}

/// A second descriptor for the socket `fd`, close-on-exec.
@cfg(not(target_os = "windows"))
func dupSocket(fd: c_int) -> Result<c_int> {
    check(unsafe { fcntl(fd, F_DUPFD_CLOEXEC, 0) })
}

/// Windows: the socket's protocol info, then a socket made from it, not
/// inherited, non-blocking (as Rust's `try_clone`).
@cfg(target_os = "windows")
func dupSocket(fd: c_int) -> Result<c_int> {
    // WSAPROTOCOL_INFOW
    var info: [uint8; 628] = [0; 628]
    check(unsafe { sys.WSADuplicateSocketW(fd as uint64, sys.GetCurrentProcessId(), info.asMutPtr()) })?;
    // FROM_PROTOCOL_INFO; WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT
    let s = unsafe { sys.WSASocketW(-1, -1, -1, info.asPtr(), 0, 0x81) }
    let fd2 = check(s as c_int)?
    var on: uint32 = 1
    if unsafe { sys.ioctlsocket(s, sys.FIONBIO, &mut on as *mut uint32) } != 0 {
        let e = Error.lastOsError()
        let _ = unsafe { sys.closesocket(s) }
        return CoreResult.Err(e)
    }
    CoreResult.Ok(fd2)
}

// ---------------------------------------------------------------------------
// Windows: the BSD calls on Winsock
// ---------------------------------------------------------------------------

@cfg(target_os = "windows")
unsafe func socket(domain: c_int, ty: c_int, protocol: c_int) -> c_int {
    unsafe { sys.socket(domain, ty, protocol) as c_int }
}
@cfg(target_os = "windows")
unsafe func bind(fd: c_int, address: *const uint8, len: uint32) -> c_int {
    unsafe { sys.bind(fd as uint64, address, len as c_int) }
}
@cfg(target_os = "windows")
unsafe func listen(fd: c_int, backlog: c_int) -> c_int {
    unsafe { sys.listen(fd as uint64, backlog) }
}
@cfg(target_os = "windows")
unsafe func connect(fd: c_int, address: *const uint8, len: uint32) -> c_int {
    unsafe { sys.connect(fd as uint64, address, len as c_int) }
}
@cfg(target_os = "windows")
func clampLen(len: uint) -> c_int {
    if len > 0x7FFF_FFFF { 0x7FFF_FFFF } else { len as c_int }
}
@cfg(target_os = "windows")
unsafe func send(fd: c_int, buf: *const uint8, len: uint, flags: c_int) -> int {
    unsafe { sys.send(fd as uint64, buf, clampLen(len), flags) as int }
}
@cfg(target_os = "windows")
unsafe func recv(fd: c_int, buf: *mut uint8, len: uint, flags: c_int) -> int {
    unsafe { sys.recv(fd as uint64, buf, clampLen(len), flags) as int }
}
@cfg(target_os = "windows")
unsafe func sendto(fd: c_int, buf: *const uint8, len: uint, flags: c_int, address: *const uint8, alen: uint32) -> int {
    unsafe { sys.sendto(fd as uint64, buf, clampLen(len), flags, address, alen as c_int) as int }
}
@cfg(target_os = "windows")
unsafe func recvfrom(fd: c_int, buf: *mut uint8, len: uint, flags: c_int, address: *mut uint8, alen: *mut uint32) -> int {
    var l = unsafe { *alen } as c_int
    let n = unsafe { sys.recvfrom(fd as uint64, buf, clampLen(len), flags, address, &mut l as *mut c_int) }
    unsafe { *alen = l as uint32 }
    n as int
}
@cfg(target_os = "windows")
unsafe func shutdown(fd: c_int, how: c_int) -> c_int {
    unsafe { sys.shutdown(fd as uint64, how) }
}
@cfg(target_os = "windows")
unsafe func getsockname(fd: c_int, address: *mut uint8, len: *mut uint32) -> c_int {
    var l = unsafe { *len } as c_int
    let rc = unsafe { sys.getsockname(fd as uint64, address, &mut l as *mut c_int) }
    unsafe { *len = l as uint32 }
    rc
}
@cfg(target_os = "windows")
unsafe func getpeername(fd: c_int, address: *mut uint8, len: *mut uint32) -> c_int {
    var l = unsafe { *len } as c_int
    let rc = unsafe { sys.getpeername(fd as uint64, address, &mut l as *mut c_int) }
    unsafe { *len = l as uint32 }
    rc
}
@cfg(target_os = "windows")
unsafe func setsockopt(fd: c_int, level: c_int, name: c_int, value: *const uint8, len: uint32) -> c_int {
    unsafe { sys.setsockopt(fd as uint64, level, name, value, len as c_int) }
}
@cfg(target_os = "windows")
unsafe func getsockopt(fd: c_int, level: c_int, name: c_int, value: *mut uint8, len: *mut uint32) -> c_int {
    var l = unsafe { *len } as c_int
    let rc = unsafe { sys.getsockopt(fd as uint64, level, name, value, &mut l as *mut c_int) }
    unsafe { *len = l as uint32 }
    rc
}
@cfg(target_os = "windows")
unsafe func close(fd: c_int) -> c_int {
    unsafe { sys.closesocket(fd as uint64) }
}
@cfg(target_os = "windows")
unsafe func poll(fds: *mut PollFd, count: uint, timeoutMs: c_int) -> c_int {
    unsafe { sys.WSAPoll(fds as *mut uint8, count as uint32, timeoutMs) }
}

/// `WSABUF`.
@cfg(target_os = "windows")
@repr(C)
struct WsaBuf {
    len: uint32
    buf: *const uint8
}

@cfg(target_os = "windows")
unsafe func writev(fd: c_int, iov: *const Slice, count: c_int) -> int {
    var bufs: Vec<WsaBuf> = Vec.withCapacity(count as uint)
    var i: uint = 0
    while i < count as uint {
        let b = unsafe { (*iov.add(i)).bytes }
        bufs.push(WsaBuf { len: if b.len() > 0xFFFF_FFFF { 0xFFFF_FFFF } else { b.len() as uint32 }, buf: b.asPtr() })
        i += 1
    }
    var sent: uint32 = 0
    if unsafe { sys.WSASend(fd as uint64, bufs.asPtr() as *const uint8, count as uint32, &mut sent as *mut uint32, 0, null<uint8>(), null<uint8>()) } != 0 {
        return -1
    }
    sent as int
}

// Windows' option names and error codes (Winsock's WSAE…).
@cfg(target_os = "windows")
internal const AF_INET: c_int = 2
@cfg(target_os = "windows")
internal const AF_INET6: c_int = 23
@cfg(target_os = "windows")
internal const SOCK_STREAM: c_int = 1
@cfg(target_os = "windows")
internal const SOCK_DGRAM: c_int = 2
@cfg(target_os = "windows")
internal const SOCK_CLOEXEC: c_int = 0
@cfg(target_os = "windows")
internal const SOCK_NONBLOCK: c_int = 0
@cfg(target_os = "windows")
internal const SOL_SOCKET: c_int = 0xFFFF
@cfg(target_os = "windows")
internal const SO_REUSEADDR: c_int = 4
/// Windows has no `SO_REUSEPORT`; `SO_REUSEADDR` lets sockets share a port.
@cfg(target_os = "windows")
internal const SO_REUSEPORT: c_int = 4
@cfg(target_os = "windows")
internal const SO_KEEPALIVE: c_int = 8
@cfg(target_os = "windows")
internal const SO_BROADCAST: c_int = 0x20
@cfg(target_os = "windows")
internal const SO_LINGER: c_int = 0x80
@cfg(target_os = "windows")
internal const SO_ERROR: c_int = 0x1007
@cfg(target_os = "windows")
internal const SO_RCVTIMEO: c_int = 0x1006
@cfg(target_os = "windows")
internal const SO_SNDTIMEO: c_int = 0x1005
@cfg(target_os = "windows")
internal const SO_NOSIGPIPE: c_int = 0
@cfg(target_os = "windows")
internal const IPPROTO_IP: c_int = 0
@cfg(target_os = "windows")
internal const IPPROTO_TCP: c_int = 6
@cfg(target_os = "windows")
internal const IPPROTO_IPV6: c_int = 41
@cfg(target_os = "windows")
internal const TCP_NODELAY: c_int = 1
@cfg(target_os = "windows")
internal const TCP_KEEPIDLE: c_int = 3
@cfg(target_os = "windows")
internal const TCP_KEEPINTVL: c_int = 17
@cfg(target_os = "windows")
internal const TCP_KEEPCNT: c_int = 16
@cfg(target_os = "windows")
internal const IP_TTL: c_int = 4
@cfg(target_os = "windows")
internal const IP_MULTICAST_TTL: c_int = 10
@cfg(target_os = "windows")
internal const IP_MULTICAST_LOOP: c_int = 11
@cfg(target_os = "windows")
internal const IP_ADD_MEMBERSHIP: c_int = 12
@cfg(target_os = "windows")
internal const IP_DROP_MEMBERSHIP: c_int = 13
@cfg(target_os = "windows")
internal const IPV6_UNICAST_HOPS: c_int = 4
@cfg(target_os = "windows")
internal const IPV6_MULTICAST_LOOP: c_int = 11
@cfg(target_os = "windows")
internal const IPV6_JOIN_GROUP: c_int = 12
@cfg(target_os = "windows")
internal const IPV6_LEAVE_GROUP: c_int = 13
@cfg(target_os = "windows")
internal const IPV6_V6ONLY: c_int = 27
@cfg(target_os = "windows")
internal const MSG_PEEK: c_int = 2
@cfg(target_os = "windows")
internal const MSG_NOSIGNAL: c_int = 0
@cfg(target_os = "windows")
internal const EINTR: int32 = 10004
/// A non-blocking `connect` in progress: `WSAEWOULDBLOCK` on Windows.
@cfg(target_os = "windows")
internal const EINPROGRESS: int32 = 10035
@cfg(target_os = "windows")
internal const EISCONN: int32 = 10056
@cfg(target_os = "windows")
internal const EAGAIN: int32 = 10035
@cfg(target_os = "windows")
internal const POLLIN: int16 = 0x100
@cfg(target_os = "windows")
internal const POLLOUT: int16 = 0x10
@cfg(target_os = "windows")
internal const POLLERR: int16 = 0x1
@cfg(target_os = "windows")
internal const POLLHUP: int16 = 0x2

/// Whether a connect has finished: `getpeername` works only then (and
/// fails with `ENOTCONN` before, which the caller reads).
@cfg(not(target_os = "windows"))
func isConnected(socket: &Socket) -> Result<bool> {
    var raw = RawAddress.empty()
    CoreResult.Ok(unsafe { getpeername(socket.fd, raw.bytes.asMutPtr(), &mut raw.len) } == 0)
}

/// Windows answers `getpeername` while the connect is still in progress
/// (and retries a refused one for about two seconds), so ask
/// `SO_CONNECT_TIME`: the seconds connected, or all ones until it is. Not
/// yet connected sets `WSAENOTCONN` as the last error, as `getpeername`
/// would.
@cfg(target_os = "windows")
func isConnected(socket: &Socket) -> Result<bool> {
    // SO_CONNECT_TIME
    let secs = socket.option(SOL_SOCKET, 0x700C, 0 as uint32)?
    if secs != 0xFFFF_FFFF {
        return CoreResult.Ok(true)
    }
    unsafe { sys.SetLastError(10057) }
    CoreResult.Ok(false)
}
