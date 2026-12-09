// IP and socket addresses (Rust's `std::net` address types, spelled out).
//
// Parsing and `Display` follow Rust exactly: IPv4 is four decimal octets
// with no leading zeros, IPv6 is RFC 4291 text with an optional trailing
// IPv4 part, and IPv6 prints in RFC 5952 form (`2001:db8::1`, and
// `::ffff:192.0.2.1` for IPv4-mapped addresses).

package net

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { From } from "core/convert"
import { Debug, Display, Formatter, Write, Result as FmtResult } from "core/fmt"
import { Error as CoreError } from "core/error"
import { FromStr } from "core/str"
import { fromUtf8Unchecked } from "core/str"
import { cStringBytes } from "std/io"

unsafe extern "C" {
    @linkName("if_nametoindex")
    func ifNameToIndex(name: *const uint8) -> uint32
}

// ---------------------------------------------------------------------------
// Ipv4Address
// ---------------------------------------------------------------------------

/// An IPv4 address, such as `192.168.1.1` (Rust's `Ipv4Addr`).
@derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)
public struct Ipv4Address {
    octets: [uint8; 4]
}

implement Ipv4Address {
    /// `127.0.0.1`.
    public const LOCALHOST: Ipv4Address = Ipv4Address { octets: [127, 0, 0, 1] }
    /// `0.0.0.0`, which binds every interface.
    public const UNSPECIFIED: Ipv4Address = Ipv4Address { octets: [0, 0, 0, 0] }
    /// `255.255.255.255`.
    public const BROADCAST: Ipv4Address = Ipv4Address { octets: [255, 255, 255, 255] }

    /// The address `a.b.c.d`.
    public func new(a: uint8, b: uint8, c: uint8, d: uint8) -> Ipv4Address {
        Ipv4Address { octets: [a, b, c, d] }
    }

    /// The four bytes, most significant first.
    public func octets(&self) -> [uint8; 4] { self.octets }

    /// The address as a big-endian `uint32` (`10.0.0.1` is `0x0A000001`).
    public func toBits(&self) -> uint32 {
        ((self.octets[0] as uint32) << 24) | ((self.octets[1] as uint32) << 16) | ((self.octets[2] as uint32) << 8) | self.octets[3] as uint32
    }

    /// The address whose `toBits` is `bits`.
    public func fromBits(bits: uint32) -> Ipv4Address {
        Ipv4Address.new((bits >> 24) as uint8, (bits >> 16) as uint8, (bits >> 8) as uint8, bits as uint8)
    }

    /// `0.0.0.0`.
    public func isUnspecified(&self) -> bool { self.toBits() == 0 }

    /// `127.0.0.0/8`.
    public func isLoopback(&self) -> bool { self.octets[0] == 127 }

    /// `10.0.0.0/8`, `172.16.0.0/12` or `192.168.0.0/16` (RFC 1918).
    public func isPrivate(&self) -> bool {
        let o = self.octets
        o[0] == 10 || (o[0] == 172 && o[1] >= 16 && o[1] <= 31) || (o[0] == 192 && o[1] == 168)
    }

    /// `169.254.0.0/16` (RFC 3927).
    public func isLinkLocal(&self) -> bool { self.octets[0] == 169 && self.octets[1] == 254 }

    /// `224.0.0.0/4`.
    public func isMulticast(&self) -> bool { self.octets[0] >= 224 && self.octets[0] <= 239 }

    /// `255.255.255.255`.
    public func isBroadcast(&self) -> bool { self.toBits() == 0xFFFFFFFF }

    /// `192.0.2.0/24`, `198.51.100.0/24` or `203.0.113.0/24` (RFC 5737).
    public func isDocumentation(&self) -> bool {
        let o = self.octets
        (o[0] == 192 && o[1] == 0 && o[2] == 2) || (o[0] == 198 && o[1] == 51 && o[2] == 100) || (o[0] == 203 && o[1] == 0 && o[2] == 113)
    }

    /// `100.64.0.0/10`, shared address space for carrier-grade NAT (RFC 6598).
    public func isShared(&self) -> bool { self.octets[0] == 100 && (self.octets[1] & 0xC0) == 64 }

    /// `198.18.0.0/15`, for benchmarking (RFC 2544).
    public func isBenchmarking(&self) -> bool { self.octets[0] == 198 && (self.octets[1] & 0xFE) == 18 }

    /// `240.0.0.0/4` other than the broadcast address.
    public func isReserved(&self) -> bool { (self.octets[0] & 240) == 240 && !self.isBroadcast() }

    /// Whether the address is reachable on the public internet, by the IANA
    /// special-purpose registry (Rust's unstable `is_global`).
    public func isGlobal(&self) -> bool {
        let o = self.octets
        !(o[0] == 0
            || self.isPrivate()
            || self.isShared()
            || self.isLoopback()
            || self.isLinkLocal()
            // 192.0.0.0/24 is reserved for protocols, except .9 and .10.
            || (o[0] == 192 && o[1] == 0 && o[2] == 0 && o[3] != 9 && o[3] != 10)
            || self.isDocumentation()
            || self.isBenchmarking()
            || self.isReserved()
            || self.isBroadcast())
    }

    /// `::ffff:a.b.c.d`.
    public func toIpv6Mapped(&self) -> Ipv6Address {
        let o = self.octets
        Ipv6Address { octets: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255, o[0], o[1], o[2], o[3]] }
    }
}

implement From<[uint8; 4]> for Ipv4Address {
    func from(octets: [uint8; 4]) -> Ipv4Address { Ipv4Address { octets } }
}

implement From<uint32> for Ipv4Address {
    func from(bits: uint32) -> Ipv4Address { Ipv4Address.fromBits(bits) }
}

implement From<Ipv4Address> for uint32 {
    func from(ip: Ipv4Address) -> uint32 { ip.toBits() }
}

implement Display for Ipv4Address {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        var buf = TextBuffer.new()
        buf.pushIpv4(self)
        f.pad(buf.asStr())
    }
}

implement Debug for Ipv4Address {
    func fmt(&self, f: &mut Formatter) -> FmtResult { Display.fmt(self, f) }
}

// ---------------------------------------------------------------------------
// Ipv6Address
// ---------------------------------------------------------------------------

/// An IPv6 address, such as `2001:db8::1` (Rust's `Ipv6Addr`).
@derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)
public struct Ipv6Address {
    octets: [uint8; 16]
}

implement Ipv6Address {
    /// `::1`.
    public const LOCALHOST: Ipv6Address = Ipv6Address { octets: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1] }
    /// `::`, which binds every interface.
    public const UNSPECIFIED: Ipv6Address = Ipv6Address { octets: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] }

    /// The address with these eight 16-bit segments.
    public func new(a: uint16, b: uint16, c: uint16, d: uint16, e: uint16, f: uint16, g: uint16, h: uint16) -> Ipv6Address {
        Ipv6Address.fromSegments([a, b, c, d, e, f, g, h])
    }

    /// The address with these eight 16-bit segments.
    public func fromSegments(s: [uint16; 8]) -> Ipv6Address {
        var octets: [uint8; 16] = [0; 16]
        var i: uint = 0
        while i < 8 {
            octets[2 * i] = (s[i] >> 8) as uint8
            octets[2 * i + 1] = s[i] as uint8
            i += 1
        }
        Ipv6Address { octets }
    }

    /// The eight 16-bit segments, most significant first.
    public func segments(&self) -> [uint16; 8] {
        var s: [uint16; 8] = [0; 8]
        var i: uint = 0
        while i < 8 {
            s[i] = ((self.octets[2 * i] as uint16) << 8) | self.octets[2 * i + 1] as uint16
            i += 1
        }
        s
    }

    /// The sixteen bytes, most significant first.
    public func octets(&self) -> [uint8; 16] { self.octets }

    /// `::`.
    public func isUnspecified(&self) -> bool { self.octets == Ipv6Address.UNSPECIFIED.octets }

    /// `::1`.
    public func isLoopback(&self) -> bool { self.octets == Ipv6Address.LOCALHOST.octets }

    /// `ff00::/8`.
    public func isMulticast(&self) -> bool { self.octets[0] == 255 }

    /// `fc00::/7`, unique local addresses (RFC 4193).
    public func isUniqueLocal(&self) -> bool { (self.octets[0] & 0xFE) == 0xFC }

    /// `fe80::/10`, unicast link-local addresses.
    public func isUnicastLinkLocal(&self) -> bool { self.octets[0] == 0xFE && (self.octets[1] & 0xC0) == 0x80 }

    /// `2001:db8::/32` and `3fff::/20` (RFC 3849 and RFC 9637).
    public func isDocumentation(&self) -> bool {
        let s = self.segments()
        (s[0] == 0x2001 && s[1] == 0xDB8) || (s[0] == 0x3FFF && s[1] <= 0x0FFF)
    }

    /// `2001:2::/48`, for benchmarking (RFC 5180).
    public func isBenchmarking(&self) -> bool {
        let s = self.segments()
        s[0] == 0x2001 && s[1] == 2 && s[2] == 0
    }

    /// Whether the address is reachable on the public internet, by the IANA
    /// special-purpose registry (Rust's unstable `is_global`).
    public func isGlobal(&self) -> bool {
        let s = self.segments()
        !(self.isUnspecified()
            || self.isLoopback()
            // IPv4-mapped, ::ffff:0:0/96
            || (s[0] == 0 && s[1] == 0 && s[2] == 0 && s[3] == 0 && s[4] == 0 && s[5] == 0xFFFF)
            // IPv4-IPv6 translation, 64:ff9b:1::/48
            || (s[0] == 0x64 && s[1] == 0xFF9B && s[2] == 1)
            // Discard-only, 100::/64
            || (s[0] == 0x100 && s[1] == 0 && s[2] == 0 && s[3] == 0)
            // IETF protocol assignments, 2001::/23, minus the global ones
            || (s[0] == 0x2001 && s[1] < 0x200
                && !(Ipv6Address.isAnycastPort(s)
                    || s[1] == 3
                    || (s[1] == 4 && s[2] == 0x112)
                    || (s[1] >= 0x20 && s[1] <= 0x2F)))
            // 6to4, 2002::/16
            || s[0] == 0x2002
            // Segment routing, 5f00::/16
            || s[0] == 0x5F00
            || self.isDocumentation()
            || self.isUniqueLocal()
            || self.isUnicastLinkLocal())
    }

    // 2001:1::1 and 2001:1::2, the port-control and TURN anycast addresses.
    func isAnycastPort(s: [uint16; 8]) -> bool {
        s[0] == 0x2001 && s[1] == 1 && s[2] == 0 && s[3] == 0 && s[4] == 0 && s[5] == 0 && s[6] == 0 && (s[7] == 1 || s[7] == 2)
    }

    /// The IPv4 address in `::ffff:a.b.c.d`, or `None` for any other address.
    public func toIpv4Mapped(&self) -> Option<Ipv4Address> {
        let o = self.octets
        var i: uint = 0
        while i < 10 {
            if o[i] != 0 { return Option.None }
            i += 1
        }
        if o[10] == 255 && o[11] == 255 {
            Option.Some(Ipv4Address.new(o[12], o[13], o[14], o[15]))
        } else {
            Option.None
        }
    }
}

implement From<[uint8; 16]> for Ipv6Address {
    func from(octets: [uint8; 16]) -> Ipv6Address { Ipv6Address { octets } }
}

implement From<[uint16; 8]> for Ipv6Address {
    func from(segments: [uint16; 8]) -> Ipv6Address { Ipv6Address.fromSegments(segments) }
}

implement Display for Ipv6Address {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        var buf = TextBuffer.new()
        buf.pushIpv6(self)
        f.pad(buf.asStr())
    }
}

implement Debug for Ipv6Address {
    func fmt(&self, f: &mut Formatter) -> FmtResult { Display.fmt(self, f) }
}

// ---------------------------------------------------------------------------
// IpAddress
// ---------------------------------------------------------------------------

/// An IPv4 or IPv6 address (Rust's `IpAddr`). IPv4 addresses order before
/// IPv6 ones.
@derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)
public enum IpAddress {
    V4(Ipv4Address)
    V6(Ipv6Address)
}

implement IpAddress {
    public func isUnspecified(&self) -> bool {
        match self {
            IpAddress.V4(ip) => ip.isUnspecified()
            IpAddress.V6(ip) => ip.isUnspecified()
        }
    }

    public func isLoopback(&self) -> bool {
        match self {
            IpAddress.V4(ip) => ip.isLoopback()
            IpAddress.V6(ip) => ip.isLoopback()
        }
    }

    public func isMulticast(&self) -> bool {
        match self {
            IpAddress.V4(ip) => ip.isMulticast()
            IpAddress.V6(ip) => ip.isMulticast()
        }
    }

    /// RFC 1918 for IPv4 and unique local (`fc00::/7`) for IPv6, as Go's
    /// `IsPrivate`.
    public func isPrivate(&self) -> bool {
        match self {
            IpAddress.V4(ip) => ip.isPrivate()
            IpAddress.V6(ip) => ip.isUniqueLocal()
        }
    }

    public func isDocumentation(&self) -> bool {
        match self {
            IpAddress.V4(ip) => ip.isDocumentation()
            IpAddress.V6(ip) => ip.isDocumentation()
        }
    }

    public func isGlobal(&self) -> bool {
        match self {
            IpAddress.V4(ip) => ip.isGlobal()
            IpAddress.V6(ip) => ip.isGlobal()
        }
    }

    public func isV4(&self) -> bool {
        match self {
            IpAddress.V4(_) => true
            IpAddress.V6(_) => false
        }
    }

    public func isV6(&self) -> bool { !self.isV4() }

    /// An IPv4-mapped IPv6 address as IPv4; any other address unchanged.
    public func toCanonical(&self) -> IpAddress {
        match self {
            IpAddress.V6(ip) => match ip.toIpv4Mapped() {
                Option.Some(v4) => IpAddress.V4(v4)
                Option.None => *self
            }
            IpAddress.V4(_) => *self
        }
    }
}

implement From<Ipv4Address> for IpAddress {
    func from(ip: Ipv4Address) -> IpAddress { IpAddress.V4(ip) }
}

implement From<Ipv6Address> for IpAddress {
    func from(ip: Ipv6Address) -> IpAddress { IpAddress.V6(ip) }
}

implement From<[uint8; 4]> for IpAddress {
    func from(octets: [uint8; 4]) -> IpAddress { IpAddress.V4(Ipv4Address { octets }) }
}

implement From<[uint8; 16]> for IpAddress {
    func from(octets: [uint8; 16]) -> IpAddress { IpAddress.V6(Ipv6Address { octets }) }
}

implement From<[uint16; 8]> for IpAddress {
    func from(segments: [uint16; 8]) -> IpAddress { IpAddress.V6(Ipv6Address.fromSegments(segments)) }
}

implement Display for IpAddress {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match self {
            IpAddress.V4(ip) => Display.fmt(ip, f)
            IpAddress.V6(ip) => Display.fmt(ip, f)
        }
    }
}

implement Debug for IpAddress {
    func fmt(&self, f: &mut Formatter) -> FmtResult { Display.fmt(self, f) }
}

// ---------------------------------------------------------------------------
// Socket addresses
// ---------------------------------------------------------------------------

/// An IPv4 address and a port, such as `127.0.0.1:8080` (Rust's `SocketAddrV4`).
@derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)
public struct SocketAddressV4 {
    ip: Ipv4Address
    port: uint16
}

implement SocketAddressV4 {
    public func new(ip: Ipv4Address, port: uint16) -> SocketAddressV4 { SocketAddressV4 { ip, port } }
    public func ip(&self) -> Ipv4Address { self.ip }
    public func port(&self) -> uint16 { self.port }
    public func setIp(&mut self, ip: Ipv4Address) { self.ip = ip }
    public func setPort(&mut self, port: uint16) { self.port = port }
}

implement Display for SocketAddressV4 {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        var buf = TextBuffer.new()
        buf.pushIpv4(&self.ip)
        buf.pushByte(58) // ':'
        buf.pushDecimal(self.port as uint64)
        f.pad(buf.asStr())
    }
}

implement Debug for SocketAddressV4 {
    func fmt(&self, f: &mut Formatter) -> FmtResult { Display.fmt(self, f) }
}

/// An IPv6 address, a port, and the flow label and scope ID, such as
/// `[fe80::1%2]:8080` (Rust's `SocketAddrV6`).
@derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)
public struct SocketAddressV6 {
    ip: Ipv6Address
    port: uint16
    flowInfo: uint32
    scopeId: uint32
}

implement SocketAddressV6 {
    public func new(ip: Ipv6Address, port: uint16, flowInfo: uint32, scopeId: uint32) -> SocketAddressV6 {
        SocketAddressV6 { ip, port, flowInfo, scopeId }
    }
    public func ip(&self) -> Ipv6Address { self.ip }
    public func port(&self) -> uint16 { self.port }
    /// The IPv6 flow label (`sin6_flowinfo`).
    public func flowInfo(&self) -> uint32 { self.flowInfo }
    /// The interface index a link-local address is scoped to (`sin6_scope_id`).
    public func scopeId(&self) -> uint32 { self.scopeId }
    public func setIp(&mut self, ip: Ipv6Address) { self.ip = ip }
    public func setPort(&mut self, port: uint16) { self.port = port }
    public func setFlowInfo(&mut self, flowInfo: uint32) { self.flowInfo = flowInfo }
    public func setScopeId(&mut self, scopeId: uint32) { self.scopeId = scopeId }
}

implement Display for SocketAddressV6 {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        var buf = TextBuffer.new()
        buf.pushByte(91) // '['
        buf.pushIpv6(&self.ip)
        if self.scopeId != 0 {
            buf.pushByte(37) // '%'
            buf.pushDecimal(self.scopeId as uint64)
        }
        buf.pushByte(93) // ']'
        buf.pushByte(58) // ':'
        buf.pushDecimal(self.port as uint64)
        f.pad(buf.asStr())
    }
}

implement Debug for SocketAddressV6 {
    func fmt(&self, f: &mut Formatter) -> FmtResult { Display.fmt(self, f) }
}

/// An IP address and a port (Rust's `SocketAddr`).
@derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)
public enum SocketAddress {
    V4(SocketAddressV4)
    V6(SocketAddressV6)
}

implement SocketAddress {
    /// `ip` and `port`; an IPv6 address gets no flow label or scope.
    public func new(ip: IpAddress, port: uint16) -> SocketAddress {
        match ip {
            IpAddress.V4(a) => SocketAddress.V4(SocketAddressV4.new(a, port))
            IpAddress.V6(a) => SocketAddress.V6(SocketAddressV6.new(a, port, 0, 0))
        }
    }

    public func ip(&self) -> IpAddress {
        match self {
            SocketAddress.V4(a) => IpAddress.V4(a.ip)
            SocketAddress.V6(a) => IpAddress.V6(a.ip)
        }
    }

    public func port(&self) -> uint16 {
        match self {
            SocketAddress.V4(a) => a.port
            SocketAddress.V6(a) => a.port
        }
    }

    public func setIp(&mut self, ip: IpAddress) {
        *self = SocketAddress.new(ip, self.port())
    }

    public func setPort(&mut self, port: uint16) {
        match self {
            SocketAddress.V4(a) => a.port = port
            SocketAddress.V6(a) => a.port = port
        }
    }

    /// A copy with `port` in place of this port.
    public func withPort(&self, port: uint16) -> SocketAddress {
        var copy = *self
        copy.setPort(port)
        copy
    }

    public func isV4(&self) -> bool {
        match self {
            SocketAddress.V4(_) => true
            SocketAddress.V6(_) => false
        }
    }

    public func isV6(&self) -> bool { !self.isV4() }
}

implement From<SocketAddressV4> for SocketAddress {
    func from(a: SocketAddressV4) -> SocketAddress { SocketAddress.V4(a) }
}

implement From<SocketAddressV6> for SocketAddress {
    func from(a: SocketAddressV6) -> SocketAddress { SocketAddress.V6(a) }
}

implement From<(IpAddress, uint16)> for SocketAddress {
    func from(pair: (IpAddress, uint16)) -> SocketAddress { SocketAddress.new(pair.0, pair.1) }
}

implement Display for SocketAddress {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match self {
            SocketAddress.V4(a) => Display.fmt(a, f)
            SocketAddress.V6(a) => Display.fmt(a, f)
        }
    }
}

implement Debug for SocketAddress {
    func fmt(&self, f: &mut Formatter) -> FmtResult { Display.fmt(self, f) }
}

// ---------------------------------------------------------------------------
// Parsing
// ---------------------------------------------------------------------------

enum AddressKind {
    Ip
    Ipv4
    Ipv6
    Socket
    SocketV4
    SocketV6
    HostPort
    Prefix
}

/// The error from parsing an address (Rust's `AddrParseError`).
public struct AddressParseError {
    kind: AddressKind
}

implement AddressParseError {
    internal func of(kind: AddressKind) -> AddressParseError { AddressParseError { kind } }

    func name(&self) -> &static string {
        match self.kind {
            AddressKind.Ip => "Ip"
            AddressKind.Ipv4 => "Ipv4"
            AddressKind.Ipv6 => "Ipv6"
            AddressKind.Socket => "Socket"
            AddressKind.SocketV4 => "SocketV4"
            AddressKind.SocketV6 => "SocketV6"
            AddressKind.HostPort => "HostPort"
            AddressKind.Prefix => "Prefix"
        }
    }
}

implement Clone for AddressParseError {
    func clone(&self) -> AddressParseError { AddressParseError { kind: self.kind } }
}

implement Copy for AddressKind {}
implement Clone for AddressKind {
    func clone(&self) -> AddressKind { *self }
}

implement PartialEq for AddressParseError {
    func eq(&self, other: &AddressParseError) -> bool { self.kind as uint8 == other.kind as uint8 }
}

implement Eq for AddressParseError {}

implement Display for AddressParseError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr(match self.kind {
            AddressKind.Ip => "invalid IP address syntax"
            AddressKind.Ipv4 => "invalid IPv4 address syntax"
            AddressKind.Ipv6 => "invalid IPv6 address syntax"
            AddressKind.Socket => "invalid socket address syntax"
            AddressKind.SocketV4 => "invalid IPv4 socket address syntax"
            AddressKind.SocketV6 => "invalid IPv6 socket address syntax"
            AddressKind.HostPort => "invalid host:port syntax"
            AddressKind.Prefix => "invalid IP prefix syntax"
        })
    }
}

implement Debug for AddressParseError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("AddressParseError(")?;
        f.writeStr(self.name())?;
        f.writeStr(")")
    }
}

implement CoreError for AddressParseError {}

/// A cursor over address text (Rust's `core::net::parser::Parser`). Every
/// `read…` either consumes what it read or, on failure, nothing.
internal struct Parser<a> {
    s: &a [uint8]
    pos: uint
}

implement<a> Parser<a> {
    internal func new(s: &a string) -> Parser<a> { Parser { s: s.asBytes(), pos: 0 } }

    internal func atEnd(&self) -> bool { self.pos == self.s.len() }

    internal func peek(&self) -> Option<uint8> {
        if self.pos < self.s.len() { Option.Some(self.s[self.pos]) } else { Option.None }
    }

    /// Consumes `c` if it's next.
    internal func readByte(&mut self, c: uint8) -> bool {
        if self.pos < self.s.len() && self.s[self.pos] == c {
            self.pos += 1
            true
        } else {
            false
        }
    }

    /// A number of at most `maxDigits` digits (0 for any number, checked
    /// against `max`), as Rust's `read_number`.
    internal func readNumber(&mut self, radix: uint32, maxDigits: uint, allowZeroPrefix: bool, max: uint64) -> Option<uint64> {
        let start = self.pos
        let leadingZero = self.peek() == Option.Some(48)
        var digits: uint = 0
        var value: uint64 = 0
        while self.pos < self.s.len() {
            let d = match digitValue(self.s[self.pos], radix) {
                Option.Some(d) => d
                Option.None => break
            }
            self.pos += 1
            value = value * radix as uint64 + d as uint64
            digits += 1
            if (maxDigits != 0 && digits > maxDigits) || value > max {
                self.pos = start
                return Option.None
            }
        }
        if digits == 0 || (!allowZeroPrefix && leadingZero && digits > 1) {
            self.pos = start
            return Option.None
        }
        Option.Some(value)
    }

    internal func readIpv4(&mut self) -> Option<Ipv4Address> {
        let start = self.pos
        var octets: [uint8; 4] = [0; 4]
        var i: uint = 0
        while i < 4 {
            if i > 0 && !self.readByte(46) { // '.'
                self.pos = start
                return Option.None
            }
            match self.readNumber(10, 3, false, 255) {
                Option.Some(v) => octets[i] = v as uint8
                Option.None => {
                    self.pos = start
                    return Option.None
                }
            }
            i += 1
        }
        Option.Some(Ipv4Address { octets })
    }

    // Reads up to `limit` colon-separated groups into `groups`, ending early
    // at an IPv4 tail when two or more groups remain. Returns how many groups
    // were filled and whether an IPv4 tail ended them.
    func readGroups(&mut self, groups: &mut [uint16; 8], limit: uint) -> (uint, bool) {
        var i: uint = 0
        while i < limit {
            if i < limit - 1 {
                let save = self.pos
                if i == 0 || self.readByte(58) {
                    match self.readIpv4() {
                        Option.Some(v4) => {
                            let o = v4.octets
                            groups[i] = ((o[0] as uint16) << 8) | o[1] as uint16
                            groups[i + 1] = ((o[2] as uint16) << 8) | o[3] as uint16
                            return (i + 2, true)
                        }
                        Option.None => {}
                    }
                }
                self.pos = save
            }
            let save = self.pos
            if i > 0 && !self.readByte(58) {
                return (i, false)
            }
            match self.readNumber(16, 4, true, 0xFFFF) {
                Option.Some(g) => groups[i] = g as uint16
                Option.None => {
                    self.pos = save
                    return (i, false)
                }
            }
            i += 1
        }
        (limit, false)
    }

    internal func readIpv6(&mut self) -> Option<Ipv6Address> {
        let start = self.pos
        var head: [uint16; 8] = [0; 8]
        let (headSize, headIpv4) = self.readGroups(&mut head, 8)
        if headSize == 8 {
            return Option.Some(Ipv6Address.fromSegments(head))
        }
        // An IPv4 part may only end the address, and a short address needs `::`.
        if headIpv4 || !self.readByte(58) || !self.readByte(58) {
            self.pos = start
            return Option.None
        }
        var tail: [uint16; 8] = [0; 8]
        let limit = 8 - (headSize + 1)
        let (tailSize, _) = self.readGroups(&mut tail, limit)
        var i: uint = 0
        while i < tailSize {
            head[8 - tailSize + i] = tail[i]
            i += 1
        }
        Option.Some(Ipv6Address.fromSegments(head))
    }

    internal func readIp(&mut self) -> Option<IpAddress> {
        match self.readIpv4() {
            Option.Some(v4) => return Option.Some(IpAddress.V4(v4))
            Option.None => {}
        }
        match self.readIpv6() {
            Option.Some(v6) => Option.Some(IpAddress.V6(v6))
            Option.None => Option.None
        }
    }

    /// `:port`.
    internal func readPort(&mut self) -> Option<uint16> {
        let start = self.pos
        if !self.readByte(58) {
            return Option.None
        }
        match self.readNumber(10, 0, true, 65535) {
            Option.Some(p) => Option.Some(p as uint16)
            Option.None => {
                self.pos = start
                Option.None
            }
        }
    }

    // `%scope`: a number, or an interface name looked up with if_nametoindex.
    func readScopeId(&mut self) -> Option<uint32> {
        let start = self.pos
        if !self.readByte(37) {
            return Option.None
        }
        match self.readNumber(10, 0, true, 0xFFFFFFFF) {
            Option.Some(n) => return Option.Some(n as uint32)
            Option.None => {}
        }
        let nameStart = self.pos
        while self.pos < self.s.len() && self.s[self.pos] != 93 {
            self.pos += 1
        }
        if self.pos > nameStart {
            let name = unsafe { fromUtf8Unchecked(&self.s[nameStart..self.pos]) }
            let c = cStringBytes(name)
            let index = unsafe { ifNameToIndex(c.asPtr()) }
            if index != 0 {
                return Option.Some(index)
            }
        }
        self.pos = start
        Option.None
    }

    internal func readSocketV4(&mut self) -> Option<SocketAddressV4> {
        let start = self.pos
        let ip = match self.readIpv4() {
            Option.Some(ip) => ip
            Option.None => return Option.None
        }
        match self.readPort() {
            Option.Some(port) => Option.Some(SocketAddressV4.new(ip, port))
            Option.None => {
                self.pos = start
                Option.None
            }
        }
    }

    internal func readSocketV6(&mut self) -> Option<SocketAddressV6> {
        let start = self.pos
        if !self.readByte(91) {
            return Option.None
        }
        let ip = match self.readIpv6() {
            Option.Some(ip) => ip
            Option.None => {
                self.pos = start
                return Option.None
            }
        }
        let scope = match self.readScopeId() {
            Option.Some(s) => s
            Option.None => 0
        }
        if !self.readByte(93) {
            self.pos = start
            return Option.None
        }
        match self.readPort() {
            Option.Some(port) => Option.Some(SocketAddressV6.new(ip, port, 0, scope))
            Option.None => {
                self.pos = start
                Option.None
            }
        }
    }

    internal func readSocket(&mut self) -> Option<SocketAddress> {
        match self.readSocketV4() {
            Option.Some(a) => return Option.Some(SocketAddress.V4(a))
            Option.None => {}
        }
        match self.readSocketV6() {
            Option.Some(a) => Option.Some(SocketAddress.V6(a))
            Option.None => Option.None
        }
    }
}

func digitValue(b: uint8, radix: uint32) -> Option<uint32> {
    let d: uint32 = if b >= 48 && b <= 57 {
        (b - 48) as uint32
    } else if b >= 97 && b <= 122 {
        (b - 97) as uint32 + 10
    } else if b >= 65 && b <= 90 {
        (b - 65) as uint32 + 10
    } else {
        return Option.None
    }
    if d < radix { Option.Some(d) } else { Option.None }
}

implement FromStr for Ipv4Address {
    type Err = AddressParseError
    func fromStr(s: &string) -> CoreResult<Ipv4Address, AddressParseError> {
        var p = Parser.new(s)
        match p.readIpv4() {
            Option.Some(ip) if p.atEnd() => CoreResult.Ok(ip)
            _ => CoreResult.Err(AddressParseError.of(AddressKind.Ipv4))
        }
    }
}

implement FromStr for Ipv6Address {
    type Err = AddressParseError
    func fromStr(s: &string) -> CoreResult<Ipv6Address, AddressParseError> {
        var p = Parser.new(s)
        match p.readIpv6() {
            Option.Some(ip) if p.atEnd() => CoreResult.Ok(ip)
            _ => CoreResult.Err(AddressParseError.of(AddressKind.Ipv6))
        }
    }
}

implement FromStr for IpAddress {
    type Err = AddressParseError
    func fromStr(s: &string) -> CoreResult<IpAddress, AddressParseError> {
        var p = Parser.new(s)
        match p.readIpv4() {
            Option.Some(ip) if p.atEnd() => return CoreResult.Ok(IpAddress.V4(ip))
            _ => {}
        }
        var p = Parser.new(s)
        match p.readIpv6() {
            Option.Some(ip) if p.atEnd() => CoreResult.Ok(IpAddress.V6(ip))
            _ => CoreResult.Err(AddressParseError.of(AddressKind.Ip))
        }
    }
}

implement FromStr for SocketAddressV4 {
    type Err = AddressParseError
    func fromStr(s: &string) -> CoreResult<SocketAddressV4, AddressParseError> {
        var p = Parser.new(s)
        match p.readSocketV4() {
            Option.Some(a) if p.atEnd() => CoreResult.Ok(a)
            _ => CoreResult.Err(AddressParseError.of(AddressKind.SocketV4))
        }
    }
}

implement FromStr for SocketAddressV6 {
    type Err = AddressParseError
    func fromStr(s: &string) -> CoreResult<SocketAddressV6, AddressParseError> {
        var p = Parser.new(s)
        match p.readSocketV6() {
            Option.Some(a) if p.atEnd() => CoreResult.Ok(a)
            _ => CoreResult.Err(AddressParseError.of(AddressKind.SocketV6))
        }
    }
}

implement FromStr for SocketAddress {
    type Err = AddressParseError
    func fromStr(s: &string) -> CoreResult<SocketAddress, AddressParseError> {
        var p = Parser.new(s)
        match p.readSocketV4() {
            Option.Some(a) if p.atEnd() => return CoreResult.Ok(SocketAddress.V4(a))
            _ => {}
        }
        var p = Parser.new(s)
        match p.readSocketV6() {
            Option.Some(a) if p.atEnd() => CoreResult.Ok(SocketAddress.V6(a))
            _ => CoreResult.Err(AddressParseError.of(AddressKind.Socket))
        }
    }
}

// ---------------------------------------------------------------------------
// Formatting
// ---------------------------------------------------------------------------

/// Text built on the stack, so `Display` can pad an address as one piece
/// without allocating. The longest address text,
/// `[ffff:ffff:ffff:ffff:ffff:ffff:255.255.255.255%4294967295]:65535`, fits.
internal struct TextBuffer {
    bytes: [uint8; 72]
    len: uint
}

implement TextBuffer {
    internal func new() -> TextBuffer { TextBuffer { bytes: [0; 72], len: 0 } }

    internal func asStr(&self) -> &string {
        unsafe { fromUtf8Unchecked(&self.bytes[..self.len]) }
    }

    internal func pushByte(&mut self, b: uint8) {
        self.bytes[self.len] = b
        self.len += 1
    }

    internal func pushStr(&mut self, s: &string) {
        for b in s.asBytes().iter() {
            self.pushByte(*b)
        }
    }

    internal func pushDecimal(&mut self, v: uint64) {
        var digits: [uint8; 20] = [0; 20]
        var n: uint = 0
        var x = v
        loop {
            digits[n] = 48 + (x % 10) as uint8
            n += 1
            x = x / 10
            if x == 0 { break }
        }
        while n > 0 {
            n -= 1
            self.pushByte(digits[n])
        }
    }

    // Lowercase hex without leading zeros, as `{:x}`.
    func pushHex(&mut self, v: uint16) {
        var started = false
        var shift: int32 = 12
        while shift >= 0 {
            let d = ((v >> shift as uint32) & 15) as uint8
            if d != 0 || started || shift == 0 {
                started = true
                self.pushByte(if d < 10 { 48 + d } else { 87 + d })
            }
            shift -= 4
        }
    }

    internal func pushIpv4(&mut self, ip: &Ipv4Address) {
        var i: uint = 0
        while i < 4 {
            if i > 0 { self.pushByte(46) }
            self.pushDecimal(ip.octets[i] as uint64)
            i += 1
        }
    }

    // RFC 5952: the longest run of two or more zero segments (the first, on
    // a tie) becomes `::`, and an IPv4-mapped address ends in dotted form.
    internal func pushIpv6(&mut self, ip: &Ipv6Address) {
        match ip.toIpv4Mapped() {
            Option.Some(v4) => {
                self.pushStr("::ffff:")
                self.pushIpv4(&v4)
                return
            }
            Option.None => {}
        }
        let s = ip.segments()
        var bestStart: uint = 0
        var bestLen: uint = 0
        var curStart: uint = 0
        var curLen: uint = 0
        var i: uint = 0
        while i < 8 {
            if s[i] == 0 {
                if curLen == 0 { curStart = i }
                curLen += 1
                if curLen > bestLen {
                    bestStart = curStart
                    bestLen = curLen
                }
            } else {
                curLen = 0
            }
            i += 1
        }
        if bestLen > 1 {
            self.pushSegments(&s, 0, bestStart)
            self.pushStr("::")
            self.pushSegments(&s, bestStart + bestLen, 8)
        } else {
            self.pushSegments(&s, 0, 8)
        }
    }

    func pushSegments(&mut self, s: &[uint16; 8], from: uint, to: uint) {
        var i = from
        while i < to {
            if i > from { self.pushByte(58) }
            self.pushHex(s[i])
            i += 1
        }
    }
}

implement Write for TextBuffer {
    func writeStr(&mut self, s: &string) -> FmtResult {
        self.pushStr(s)
        CoreResult.Ok(())
    }
}
