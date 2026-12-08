//! The socket layer under `net`: BSD socket calls, per-OS constants, and
//! `sockaddr` conversion. POSIX only (macOS, Linux, Android).

package net

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Drop } from "core/ops"
import { sizeOf } from "core/mem"
import { Duration } from "core/time"
import { Error, ErrorKind, Result } from "std/io"
import { Instant } from "std/time"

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
}

@cfg(not(any(target_os = "linux", target_os = "android")))
package const AF_INET: c_int = 2
@cfg(any(target_os = "linux", target_os = "android"))
package const AF_INET: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "android")))
package const AF_INET6: c_int = 30
@cfg(any(target_os = "linux", target_os = "android"))
package const AF_INET6: c_int = 10
@cfg(not(any(target_os = "linux", target_os = "android")))
package const SOCK_STREAM: c_int = 1
@cfg(any(target_os = "linux", target_os = "android"))
package const SOCK_STREAM: c_int = 1
@cfg(not(any(target_os = "linux", target_os = "android")))
package const SOCK_DGRAM: c_int = 2
@cfg(any(target_os = "linux", target_os = "android"))
package const SOCK_DGRAM: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "android")))
package const SOCK_CLOEXEC: c_int = 0
@cfg(any(target_os = "linux", target_os = "android"))
package const SOCK_CLOEXEC: c_int = 524288
@cfg(not(any(target_os = "linux", target_os = "android")))
package const SOL_SOCKET: c_int = 65535
@cfg(any(target_os = "linux", target_os = "android"))
package const SOL_SOCKET: c_int = 1
@cfg(not(any(target_os = "linux", target_os = "android")))
package const SO_REUSEADDR: c_int = 4
@cfg(any(target_os = "linux", target_os = "android"))
package const SO_REUSEADDR: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "android")))
package const SO_KEEPALIVE: c_int = 8
@cfg(any(target_os = "linux", target_os = "android"))
package const SO_KEEPALIVE: c_int = 9
@cfg(not(any(target_os = "linux", target_os = "android")))
package const SO_BROADCAST: c_int = 32
@cfg(any(target_os = "linux", target_os = "android"))
package const SO_BROADCAST: c_int = 6
@cfg(not(any(target_os = "linux", target_os = "android")))
package const SO_LINGER: c_int = 4224
@cfg(any(target_os = "linux", target_os = "android"))
package const SO_LINGER: c_int = 13
@cfg(not(any(target_os = "linux", target_os = "android")))
package const SO_ERROR: c_int = 4103
@cfg(any(target_os = "linux", target_os = "android"))
package const SO_ERROR: c_int = 4
@cfg(not(any(target_os = "linux", target_os = "android")))
package const SO_RCVTIMEO: c_int = 4102
@cfg(any(target_os = "linux", target_os = "android"))
package const SO_RCVTIMEO: c_int = 20
@cfg(not(any(target_os = "linux", target_os = "android")))
package const SO_SNDTIMEO: c_int = 4101
@cfg(any(target_os = "linux", target_os = "android"))
package const SO_SNDTIMEO: c_int = 21
@cfg(not(any(target_os = "linux", target_os = "android")))
package const SO_NOSIGPIPE: c_int = 4130
@cfg(any(target_os = "linux", target_os = "android"))
package const SO_NOSIGPIPE: c_int = 0
@cfg(not(any(target_os = "linux", target_os = "android")))
package const IPPROTO_IP: c_int = 0
@cfg(any(target_os = "linux", target_os = "android"))
package const IPPROTO_IP: c_int = 0
@cfg(not(any(target_os = "linux", target_os = "android")))
package const IPPROTO_TCP: c_int = 6
@cfg(any(target_os = "linux", target_os = "android"))
package const IPPROTO_TCP: c_int = 6
@cfg(not(any(target_os = "linux", target_os = "android")))
package const IPPROTO_IPV6: c_int = 41
@cfg(any(target_os = "linux", target_os = "android"))
package const IPPROTO_IPV6: c_int = 41
@cfg(not(any(target_os = "linux", target_os = "android")))
package const TCP_NODELAY: c_int = 1
@cfg(any(target_os = "linux", target_os = "android"))
package const TCP_NODELAY: c_int = 1
@cfg(not(any(target_os = "linux", target_os = "android")))
package const TCP_KEEPIDLE: c_int = 16
@cfg(any(target_os = "linux", target_os = "android"))
package const TCP_KEEPIDLE: c_int = 4
@cfg(not(any(target_os = "linux", target_os = "android")))
package const TCP_KEEPINTVL: c_int = 257
@cfg(any(target_os = "linux", target_os = "android"))
package const TCP_KEEPINTVL: c_int = 5
@cfg(not(any(target_os = "linux", target_os = "android")))
package const TCP_KEEPCNT: c_int = 258
@cfg(any(target_os = "linux", target_os = "android"))
package const TCP_KEEPCNT: c_int = 6
@cfg(not(any(target_os = "linux", target_os = "android")))
package const IP_TTL: c_int = 4
@cfg(any(target_os = "linux", target_os = "android"))
package const IP_TTL: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "android")))
package const IP_MULTICAST_TTL: c_int = 10
@cfg(any(target_os = "linux", target_os = "android"))
package const IP_MULTICAST_TTL: c_int = 33
@cfg(not(any(target_os = "linux", target_os = "android")))
package const IP_MULTICAST_LOOP: c_int = 11
@cfg(any(target_os = "linux", target_os = "android"))
package const IP_MULTICAST_LOOP: c_int = 34
@cfg(not(any(target_os = "linux", target_os = "android")))
package const IP_ADD_MEMBERSHIP: c_int = 12
@cfg(any(target_os = "linux", target_os = "android"))
package const IP_ADD_MEMBERSHIP: c_int = 35
@cfg(not(any(target_os = "linux", target_os = "android")))
package const IP_DROP_MEMBERSHIP: c_int = 13
@cfg(any(target_os = "linux", target_os = "android"))
package const IP_DROP_MEMBERSHIP: c_int = 36
@cfg(not(any(target_os = "linux", target_os = "android")))
package const IPV6_UNICAST_HOPS: c_int = 4
@cfg(any(target_os = "linux", target_os = "android"))
package const IPV6_UNICAST_HOPS: c_int = 16
@cfg(not(any(target_os = "linux", target_os = "android")))
package const IPV6_MULTICAST_LOOP: c_int = 11
@cfg(any(target_os = "linux", target_os = "android"))
package const IPV6_MULTICAST_LOOP: c_int = 19
@cfg(not(any(target_os = "linux", target_os = "android")))
package const IPV6_JOIN_GROUP: c_int = 12
@cfg(any(target_os = "linux", target_os = "android"))
package const IPV6_JOIN_GROUP: c_int = 20
@cfg(not(any(target_os = "linux", target_os = "android")))
package const IPV6_LEAVE_GROUP: c_int = 13
@cfg(any(target_os = "linux", target_os = "android"))
package const IPV6_LEAVE_GROUP: c_int = 21
@cfg(not(any(target_os = "linux", target_os = "android")))
package const IPV6_V6ONLY: c_int = 27
@cfg(any(target_os = "linux", target_os = "android"))
package const IPV6_V6ONLY: c_int = 26
@cfg(not(any(target_os = "linux", target_os = "android")))
package const MSG_PEEK: c_int = 2
@cfg(any(target_os = "linux", target_os = "android"))
package const MSG_PEEK: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "android")))
package const MSG_NOSIGNAL: c_int = 0
@cfg(any(target_os = "linux", target_os = "android"))
package const MSG_NOSIGNAL: c_int = 16384
@cfg(not(any(target_os = "linux", target_os = "android")))
package const F_SETFD: c_int = 2
@cfg(any(target_os = "linux", target_os = "android"))
package const F_SETFD: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "android")))
package const F_GETFL: c_int = 3
@cfg(any(target_os = "linux", target_os = "android"))
package const F_GETFL: c_int = 3
@cfg(not(any(target_os = "linux", target_os = "android")))
package const F_SETFL: c_int = 4
@cfg(any(target_os = "linux", target_os = "android"))
package const F_SETFL: c_int = 4
@cfg(not(any(target_os = "linux", target_os = "android")))
package const F_DUPFD_CLOEXEC: c_int = 67
@cfg(any(target_os = "linux", target_os = "android"))
package const F_DUPFD_CLOEXEC: c_int = 1030
@cfg(not(any(target_os = "linux", target_os = "android")))
package const FD_CLOEXEC: c_int = 1
@cfg(any(target_os = "linux", target_os = "android"))
package const FD_CLOEXEC: c_int = 1
@cfg(not(any(target_os = "linux", target_os = "android")))
package const O_NONBLOCK: c_int = 4
@cfg(any(target_os = "linux", target_os = "android"))
package const O_NONBLOCK: c_int = 2048
@cfg(not(any(target_os = "linux", target_os = "android")))
package const EINTR: int32 = 4
@cfg(any(target_os = "linux", target_os = "android"))
package const EINTR: int32 = 4
@cfg(not(any(target_os = "linux", target_os = "android")))
package const EINPROGRESS: int32 = 36
@cfg(any(target_os = "linux", target_os = "android"))
package const EINPROGRESS: int32 = 115
@cfg(not(any(target_os = "linux", target_os = "android")))
package const EISCONN: int32 = 56
@cfg(any(target_os = "linux", target_os = "android"))
package const EISCONN: int32 = 106
@cfg(not(any(target_os = "linux", target_os = "android")))
package const POLLIN: int16 = 1
@cfg(any(target_os = "linux", target_os = "android"))
package const POLLIN: int16 = 1
@cfg(not(any(target_os = "linux", target_os = "android")))
package const POLLOUT: int16 = 4
@cfg(any(target_os = "linux", target_os = "android"))
package const POLLOUT: int16 = 4
@cfg(not(any(target_os = "linux", target_os = "android")))
package const POLLERR: int16 = 8
@cfg(any(target_os = "linux", target_os = "android"))
package const POLLERR: int16 = 8
@cfg(not(any(target_os = "linux", target_os = "android")))
package const POLLHUP: int16 = 16
@cfg(any(target_os = "linux", target_os = "android"))
package const POLLHUP: int16 = 16

/// One `struct pollfd`.
package struct PollFd {
    fd: c_int
    events: int16
    revents: int16
}

/// A `sockaddr_storage`: room for any address the OS returns.
package struct RawAddress {
    bytes: [uint8; 128]
    len: uint32
}

implement RawAddress {
    package func empty() -> RawAddress { RawAddress { bytes: [0; 128], len: 128 } }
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
@cfg(not(any(target_os = "linux", target_os = "android")))
func putFamily(b: &mut [uint8; 128], len: uint32, family: c_int) {
    b[0] = len as uint8
    b[1] = family as uint8
}

@cfg(any(target_os = "linux", target_os = "android"))
func putFamily(b: &mut [uint8; 128], len: uint32, family: c_int) {
    b[0] = family as uint8
    b[1] = (family >> 8) as uint8
}

@cfg(not(any(target_os = "linux", target_os = "android")))
func getFamily(b: &[uint8; 128]) -> c_int { b[1] as c_int }

@cfg(any(target_os = "linux", target_os = "android"))
func getFamily(b: &[uint8; 128]) -> c_int { (b[0] as c_int) | ((b[1] as c_int) << 8) }

/// `addr` as a `sockaddr_in` or `sockaddr_in6`.
package func encodeAddress(addr: &SocketAddress) -> RawAddress {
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
package func decodeAddress(raw: &RawAddress) -> Result<SocketAddress> {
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

/// An open socket, closed on drop.
package struct Socket {
    fd: c_int
}

implement Drop for Socket {
    func drop(&mut self) {
        if self.fd >= 0 {
            let _ = unsafe { close(self.fd) }
            self.fd = -1
        }
    }
}

// Close-on-exec, and on Darwin no SIGPIPE from writes to a closed peer
// (Linux passes MSG_NOSIGNAL to each send instead).
@cfg(not(any(target_os = "linux", target_os = "android")))
func prepare(fd: c_int) -> Result<()> {
    check(unsafe { fcntl(fd, F_SETFD, FD_CLOEXEC) })?;
    let one: c_int = 1
    check(unsafe { setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one as *const c_int as *const uint8, 4) })?;
    CoreResult.Ok(())
}

@cfg(any(target_os = "linux", target_os = "android"))
func prepare(fd: c_int) -> Result<()> { CoreResult.Ok(()) }

@cfg(not(any(target_os = "linux", target_os = "android")))
func acceptRaw(fd: c_int, raw: &mut RawAddress) -> c_int {
    unsafe { accept(fd, raw.bytes.asMutPtr(), &mut raw.len) }
}

@cfg(any(target_os = "linux", target_os = "android"))
unsafe extern "C" {
    func accept4(fd: c_int, address: *mut uint8, len: *mut uint32, flags: c_int) -> c_int
}

@cfg(any(target_os = "linux", target_os = "android"))
func acceptRaw(fd: c_int, raw: &mut RawAddress) -> c_int {
    unsafe { accept4(fd, raw.bytes.asMutPtr(), &mut raw.len, SOCK_CLOEXEC) }
}

/// Timeouts must be positive, as in Rust.
package func zeroTimeout() -> Error {
    Error.fromStatic(ErrorKind.InvalidInput, "cannot set a 0 duration timeout")
}

implement Socket {
    /// A new socket of `ty` (`SOCK_STREAM` or `SOCK_DGRAM`) for `addr`'s family.
    package func new(addr: &SocketAddress, ty: c_int) -> Result<Socket> {
        let fd = check(unsafe { socket(family(addr), ty | SOCK_CLOEXEC, 0) })?
        let s = Socket { fd }
        prepare(fd)?
        CoreResult.Ok(s)
    }

    package func fd(&self) -> c_int { self.fd }

    package func intoFd(self) -> c_int {
        let fd = self.fd
        var me = self
        me.fd = -1
        fd
    }

    package func bind(&self, addr: &SocketAddress) -> Result<()> {
        let raw = encodeAddress(addr)
        check(unsafe { bind(self.fd, raw.bytes.asPtr(), raw.len) })?;
        CoreResult.Ok(())
    }

    package func listen(&self, backlog: c_int) -> Result<()> {
        check(unsafe { listen(self.fd, backlog) })?;
        CoreResult.Ok(())
    }

    /// `connect`, retried on `EINTR`; a retry that finds the socket already
    /// connected succeeds.
    package func connect(&self, addr: &SocketAddress) -> Result<()> {
        let raw = encodeAddress(addr)
        loop {
            if unsafe { connect(self.fd, raw.bytes.asPtr(), raw.len) } == 0 {
                return CoreResult.Ok(())
            }
            let e = Error.lastOsError()
            match e.rawOsError() {
                Option.Some(c) if c == EINTR => continue
                Option.Some(c) if c == EISCONN => return CoreResult.Ok(())
                _ => return CoreResult.Err(e)
            }
        }
    }

    /// A non-blocking `connect`, then `poll` until it finishes or `timeout`
    /// passes (Rust's `connect_timeout`).
    package func connectTimeout(&self, addr: &SocketAddress, timeout: Duration) -> Result<()> {
        if timeout.isZero() {
            return CoreResult.Err(zeroTimeout())
        }
        self.setNonBlocking(true)?
        let raw = encodeAddress(addr)
        let rc = unsafe { connect(self.fd, raw.bytes.asPtr(), raw.len) }
        let result = if rc == 0 {
            CoreResult.Ok(())
        } else {
            let e = Error.lastOsError()
            if e.rawOsError() == Option.Some(EINPROGRESS) {
                self.waitConnected(timeout)
            } else {
                CoreResult.Err(e)
            }
        }
        self.setNonBlocking(false)?
        result
    }

    func waitConnected(&self, timeout: Duration) -> Result<()> {
        let start = Instant.now()
        var pfd = PollFd { fd: self.fd, events: POLLOUT, revents: 0 }
        loop {
            let elapsed = start.elapsed()
            if elapsed >= timeout {
                return CoreResult.Err(Error.fromStatic(ErrorKind.TimedOut, "connection timed out"))
            }
            let left = timeout.saturatingSub(elapsed)
            var ms = left.asMillis()
            if ms == 0 { ms = 1 }
            if ms > 0x7FFFFFFF { ms = 0x7FFFFFFF }
            let n = unsafe { poll(&mut pfd, 1, ms as c_int) }
            if n < 0 {
                let e = Error.lastOsError()
                if e.kind() != ErrorKind.Interrupted {
                    return CoreResult.Err(e)
                }
            } else if n > 0 {
                // Linux reports a failed connect as POLLERR or POLLHUP, macOS
                // as POLLOUT; SO_ERROR says which it was on both.
                match self.takeError()? {
                    Option.Some(e) => return CoreResult.Err(e)
                    Option.None => {}
                }
                if (pfd.revents & (POLLHUP | POLLERR)) != 0 {
                    return CoreResult.Err(Error.fromStatic(ErrorKind.Uncategorized, "no error set after POLLHUP"))
                }
                return CoreResult.Ok(())
            }
        }
    }

    /// `accept`, retried on `EINTR`.
    package func accept(&self) -> Result<(Socket, SocketAddress)> {
        loop {
            var raw = RawAddress.empty()
            let fd = acceptRaw(self.fd, &mut raw)
            if fd >= 0 {
                let s = Socket { fd }
                prepare(fd)?
                let addr = decodeAddress(&raw)?
                return CoreResult.Ok((s, addr))
            }
            let e = Error.lastOsError()
            if e.kind() != ErrorKind.Interrupted {
                return CoreResult.Err(e)
            }
        }
    }

    package func recv(&self, buf: &mut [uint8], flags: c_int) -> Result<uint> {
        checkSize(unsafe { recv(self.fd, buf.asMutPtr(), buf.len(), flags) })
    }

    package func recvFrom(&self, buf: &mut [uint8], flags: c_int) -> Result<(uint, SocketAddress)> {
        var raw = RawAddress.empty()
        let n = checkSize(unsafe { recvfrom(self.fd, buf.asMutPtr(), buf.len(), flags, raw.bytes.asMutPtr(), &mut raw.len) })?
        CoreResult.Ok((n, decodeAddress(&raw)?))
    }

    package func send(&self, buf: &[uint8]) -> Result<uint> {
        checkSize(unsafe { send(self.fd, buf.asPtr(), buf.len(), MSG_NOSIGNAL) })
    }

    package func sendTo(&self, buf: &[uint8], addr: &SocketAddress) -> Result<uint> {
        let raw = encodeAddress(addr)
        checkSize(unsafe { sendto(self.fd, buf.asPtr(), buf.len(), MSG_NOSIGNAL, raw.bytes.asPtr(), raw.len) })
    }

    package func shutdown(&self, how: c_int) -> Result<()> {
        check(unsafe { shutdown(self.fd, how) })?;
        CoreResult.Ok(())
    }

    package func localAddress(&self) -> Result<SocketAddress> {
        var raw = RawAddress.empty()
        check(unsafe { getsockname(self.fd, raw.bytes.asMutPtr(), &mut raw.len) })?;
        decodeAddress(&raw)
    }

    package func remoteAddress(&self) -> Result<SocketAddress> {
        var raw = RawAddress.empty()
        check(unsafe { getpeername(self.fd, raw.bytes.asMutPtr(), &mut raw.len) })?;
        decodeAddress(&raw)
    }

    package func setOption<T>(&self, level: c_int, name: c_int, value: T) -> Result<()> {
        let p = &value as *const T as *const uint8
        check(unsafe { setsockopt(self.fd, level, name, p, sizeOf<T>() as uint32) })?;
        CoreResult.Ok(())
    }

    package func option<T>(&self, level: c_int, name: c_int, initial: T) -> Result<T> {
        var value = initial
        var len = sizeOf<T>() as uint32
        let p = &mut value as *mut T as *mut uint8
        check(unsafe { getsockopt(self.fd, level, name, p, &mut len) })?;
        CoreResult.Ok(value)
    }

    package func setFlag(&self, level: c_int, name: c_int, on: bool) -> Result<()> {
        self.setOption(level, name, if on { 1 as c_int } else { 0 as c_int })
    }

    package func flag(&self, level: c_int, name: c_int) -> Result<bool> {
        CoreResult.Ok(self.option(level, name, 0 as c_int)? != 0)
    }

    /// `SO_RCVTIMEO` or `SO_SNDTIMEO`; `None` waits forever.
    package func setTimeout(&self, timeout: Option<Duration>, name: c_int) -> Result<()> {
        let tv = match timeout {
            Option.Some(d) => {
                if d.isZero() {
                    return CoreResult.Err(zeroTimeout())
                }
                var secs = d.asSecs() as int64
                var micros = d.subsecMicros() as int64
                // Round up so a tiny timeout isn't zero, which means forever.
                if secs == 0 && micros == 0 { micros = 1 }
                if secs < 0 { secs = 0x7FFFFFFFFFFFFFFF }
                TimeVal { secs, micros }
            }
            Option.None => TimeVal { secs: 0, micros: 0 }
        }
        self.setOption(SOL_SOCKET, name, tv)
    }

    package func timeout(&self, name: c_int) -> Result<Option<Duration>> {
        let tv = self.option(SOL_SOCKET, name, TimeVal { secs: 0, micros: 0 })?
        if tv.secs == 0 && tv.micros == 0 {
            CoreResult.Ok(Option.None)
        } else {
            // Darwin's `tv_usec` is 32 bits followed by padding.
            let micros = (tv.micros & 0xFFFFFFFF) as uint32
            CoreResult.Ok(Option.Some(Duration.new(tv.secs as uint64, micros * 1000)))
        }
    }

    package func setNonBlocking(&self, on: bool) -> Result<()> {
        let flags = check(unsafe { fcntl(self.fd, F_GETFL) })?
        let next = if on { flags | O_NONBLOCK } else { flags & !O_NONBLOCK }
        if next != flags {
            check(unsafe { fcntl(self.fd, F_SETFL, next) })?;
        }
        CoreResult.Ok(())
    }

    /// The pending `SO_ERROR`, which reading clears.
    package func takeError(&self) -> Result<Option<Error>> {
        let code = self.option(SOL_SOCKET, SO_ERROR, 0 as c_int)?
        if code == 0 {
            CoreResult.Ok(Option.None)
        } else {
            CoreResult.Ok(Option.Some(Error.fromRawOsError(code)))
        }
    }

    /// A second handle to the same socket, close-on-exec.
    package func tryClone(&self) -> Result<Socket> {
        let fd = check(unsafe { fcntl(self.fd, F_DUPFD_CLOEXEC, 0) })?
        CoreResult.Ok(Socket { fd })
    }
}

/// A `struct timeval`. Darwin's `tv_usec` is an `int32` followed by four
/// bytes of padding, so on little-endian targets one `int64` covers both.
package struct TimeVal {
    secs: int64
    micros: int64
}

/// A `struct linger`.
package struct Linger {
    onOff: c_int
    seconds: c_int
}
