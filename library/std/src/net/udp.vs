//! UDP sockets (Rust's `UdpSocket`).

package net

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { Duration } from "core/time"
import { Error, ErrorKind, Result } from "std/io"
import { Interest } from "std/task"

/// A UDP socket.
///
/// ```
/// let socket = UdpSocket.bindBlocking("127.0.0.1:0")?
/// socket.sendToBlocking("ping".asBytes(), "127.0.0.1:9000")?
/// ```
public struct UdpSocket {
    socket: Socket
}

// An `ip_mreq` (8 bytes) or `ipv6_mreq` (20 bytes), as bytes so no field
// is reordered.
func mreqV4(group: &Ipv4Address, interface: &Ipv4Address) -> [uint8; 8] {
    let g = group.octets()
    let i = interface.octets()
    [g[0], g[1], g[2], g[3], i[0], i[1], i[2], i[3]]
}

func mreqV6(group: &Ipv6Address, interface: uint32) -> [uint8; 20] {
    var m: [uint8; 20] = [0; 20]
    let g = group.octets()
    var k: uint = 0
    while k < 16 {
        m[k] = g[k]
        k += 1
    }
    m[16] = interface as uint8
    m[17] = (interface >> 8) as uint8
    m[18] = (interface >> 16) as uint8
    m[19] = (interface >> 24) as uint8
    m
}

func bindUdp(addr: &SocketAddress) -> Result<UdpSocket> {
    let socket = Socket.new(addr, SOCK_DGRAM)?
    socket.bind(addr)?
    CoreResult.Ok(UdpSocket { socket })
}

func noAddresses() -> Error {
    Error.fromStatic(ErrorKind.InvalidInput, "no addresses to send data to")
}

implement UdpSocket {
    /// Binds the first address `to` stands for that can be bound. Port 0
    /// picks a free port, which `localAddress` reports.
    public func bindBlocking<A: ToSocketAddresses>(to: A) -> Result<UdpSocket> {
        eachAddress(to, bindUdp)
    }

    /// `bindBlocking`, with a name looked up on the blocking pool.
    public async func bind<A: ToSocketAddresses>(to: A) -> Result<UdpSocket> {
        tryEach(&resolve(to).await?, bindUdp)
    }

    /// Sets the one peer `sendBlocking` sends to and `recvBlocking` accepts
    /// datagrams from.
    public func connectBlocking<A: ToSocketAddresses>(&self, to: A) -> Result<()> {
        eachAddress(to, func(addr: &SocketAddress) -> Result<()> { self.socket.connect(addr) })
    }

    /// `connectBlocking`, with a name looked up on the blocking pool.
    public async func connect<A: ToSocketAddresses>(&self, to: A) -> Result<()> {
        tryEach(&resolve(to).await?, func(addr: &SocketAddress) -> Result<()> { self.socket.connect(addr) })
    }

    /// Sends `buf` to the connected peer.
    public async func send(&self, buf: &[uint8]) -> Result<uint> {
        let s = &self.socket
        s.readiness()?.io(Interest.Write, func() -> Result<uint> { s.trySend(buf) }).await
    }

    /// Receives one datagram from the connected peer.
    public async func recv(&self, buf: &mut [uint8]) -> Result<uint> {
        let s = &self.socket
        s.readiness()?.io(Interest.Read, func() -> Result<uint> { s.tryRecv(buf, 0) }).await
    }

    /// Receives one datagram from the connected peer, leaving it queued.
    public async func peek(&self, buf: &mut [uint8]) -> Result<uint> {
        let s = &self.socket
        s.readiness()?.io(Interest.Read, func() -> Result<uint> { s.tryRecv(buf, MSG_PEEK) }).await
    }

    /// Sends `buf` to the first address `to` stands for.
    public async func sendTo<A: ToSocketAddresses>(&self, buf: &[uint8], to: A) -> Result<uint> {
        let addrs = resolve(to).await?
        let addr = match addrs.first() {
            Option.Some(a) => *a
            Option.None => return CoreResult.Err(noAddresses())
        }
        let s = &self.socket
        s.readiness()?.io(Interest.Write, func() -> Result<uint> { s.trySendTo(buf, &addr) }).await
    }

    /// Receives one datagram and the address it came from.
    public async func recvFrom(&self, buf: &mut [uint8]) -> Result<(uint, SocketAddress)> {
        let s = &self.socket
        s.readiness()?.io(Interest.Read, func() -> Result<(uint, SocketAddress)> { s.tryRecvFrom(buf, 0) }).await
    }

    /// Receives one datagram and its sender, leaving it queued.
    public async func peekFrom(&self, buf: &mut [uint8]) -> Result<(uint, SocketAddress)> {
        let s = &self.socket
        s.readiness()?.io(Interest.Read, func() -> Result<(uint, SocketAddress)> { s.tryRecvFrom(buf, MSG_PEEK) }).await
    }

    /// Sends `buf` to the connected peer.
    public func sendBlocking(&self, buf: &[uint8]) -> Result<uint> { self.socket.send(buf) }

    /// Receives one datagram from the connected peer. Bytes past `buf`'s
    /// length are dropped.
    public func recvBlocking(&self, buf: &mut [uint8]) -> Result<uint> { self.socket.recv(buf, 0) }

    /// Receives one datagram, leaving it queued.
    public func peekBlocking(&self, buf: &mut [uint8]) -> Result<uint> { self.socket.recv(buf, MSG_PEEK) }

    /// Sends `buf` to the first address `to` stands for.
    public func sendToBlocking<A: ToSocketAddresses>(&self, buf: &[uint8], to: A) -> Result<uint> {
        let addrs = resolveBlocking(to)?
        match addrs.first() {
            Option.Some(a) => self.socket.sendTo(buf, a)
            Option.None => CoreResult.Err(noAddresses())
        }
    }

    /// Receives one datagram and the address it came from.
    public func recvFromBlocking(&self, buf: &mut [uint8]) -> Result<(uint, SocketAddress)> { self.socket.recvFrom(buf, 0) }

    /// Receives one datagram and its sender, leaving it queued.
    public func peekFromBlocking(&self, buf: &mut [uint8]) -> Result<(uint, SocketAddress)> { self.socket.recvFrom(buf, MSG_PEEK) }

    public func localAddress(&self) -> Result<SocketAddress> { self.socket.localAddress() }

    /// The connected peer's address; `NotConnected` if there is none.
    public func remoteAddress(&self) -> Result<SocketAddress> { self.socket.remoteAddress() }

    /// `SO_BROADCAST`: whether datagrams may go to a broadcast address.
    public func setBroadcast(&self, on: bool) -> Result<()> { self.socket.setFlag(SOL_SOCKET, SO_BROADCAST, on) }
    public func broadcast(&self) -> Result<bool> { self.socket.flag(SOL_SOCKET, SO_BROADCAST) }

    public func setTtl(&self, ttl: uint32) -> Result<()> { self.socket.setOption(IPPROTO_IP, IP_TTL, ttl as c_int) }
    public func ttl(&self) -> Result<uint32> { CoreResult.Ok(self.socket.option(IPPROTO_IP, IP_TTL, 0 as c_int)? as uint32) }

    /// Joins IPv4 multicast `group` on the interface with address
    /// `interface` (`Ipv4Address.UNSPECIFIED` lets the OS pick).
    public func joinMulticastV4(&self, group: &Ipv4Address, interface: &Ipv4Address) -> Result<()> {
        self.socket.setOption(IPPROTO_IP, IP_ADD_MEMBERSHIP, mreqV4(group, interface))
    }

    public func leaveMulticastV4(&self, group: &Ipv4Address, interface: &Ipv4Address) -> Result<()> {
        self.socket.setOption(IPPROTO_IP, IP_DROP_MEMBERSHIP, mreqV4(group, interface))
    }

    /// Joins IPv6 multicast `group` on the interface with index `interface`
    /// (0 lets the OS pick).
    public func joinMulticastV6(&self, group: &Ipv6Address, interface: uint32) -> Result<()> {
        self.socket.setOption(IPPROTO_IPV6, IPV6_JOIN_GROUP, mreqV6(group, interface))
    }

    public func leaveMulticastV6(&self, group: &Ipv6Address, interface: uint32) -> Result<()> {
        self.socket.setOption(IPPROTO_IPV6, IPV6_LEAVE_GROUP, mreqV6(group, interface))
    }

    /// Whether IPv4 multicast this socket sends is looped back to it.
    public func setMulticastLoopV4(&self, on: bool) -> Result<()> { self.socket.setFlag(IPPROTO_IP, IP_MULTICAST_LOOP, on) }
    public func multicastLoopV4(&self) -> Result<bool> { self.socket.flag(IPPROTO_IP, IP_MULTICAST_LOOP) }

    /// The TTL of IPv4 multicast this socket sends (1 keeps it on the local
    /// network).
    public func setMulticastTtlV4(&self, ttl: uint32) -> Result<()> { self.socket.setOption(IPPROTO_IP, IP_MULTICAST_TTL, ttl as c_int) }
    public func multicastTtlV4(&self) -> Result<uint32> { CoreResult.Ok(self.socket.option(IPPROTO_IP, IP_MULTICAST_TTL, 0 as c_int)? as uint32) }

    /// Whether IPv6 multicast this socket sends is looped back to it.
    public func setMulticastLoopV6(&self, on: bool) -> Result<()> { self.socket.setFlag(IPPROTO_IPV6, IPV6_MULTICAST_LOOP, on) }
    public func multicastLoopV6(&self) -> Result<bool> { self.socket.flag(IPPROTO_IPV6, IPV6_MULTICAST_LOOP) }

    /// How long a receive waits before failing with `WouldBlock`; `None`
    /// waits forever. A zero duration is an `InvalidInput` error.
    public func setReadTimeout(&self, timeout: Option<Duration>) -> Result<()> { self.socket.setReadTimeout(timeout) }
    public func readTimeout(&self) -> Result<Option<Duration>> { CoreResult.Ok(self.socket.readTimeout()) }
    public func setWriteTimeout(&self, timeout: Option<Duration>) -> Result<()> { self.socket.setWriteTimeout(timeout) }
    public func writeTimeout(&self) -> Result<Option<Duration>> { CoreResult.Ok(self.socket.writeTimeout()) }

    public func setNonBlocking(&self, on: bool) -> Result<()> { self.socket.setNonBlocking(on) }
    public func takeError(&self) -> Result<Option<Error>> { self.socket.takeError() }
    public func tryClone(&self) -> Result<UdpSocket> { CoreResult.Ok(UdpSocket { socket: self.socket.tryClone()? }) }
    public func asRawFd(&self) -> c_int { self.socket.fd() }
}

implement Debug for UdpSocket {
    func fmt(&self, f: &mut Formatter) -> FmtResult { debugSocket("UdpSocket", &self.socket, false, f) }
}
