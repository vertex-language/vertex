//! IP prefixes such as `10.0.0.0/8` (Go's `netip.Prefix`, the `ipnet`
//! crate's `IpNet`).

package net

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { Error as CoreError } from "core/error"
import { FromStr } from "core/str"

/// An IP address and a prefix length: the network `address/length`.
///
/// The address keeps any host bits it was given, as Go's does
/// (`10.1.2.3/8` stays `10.1.2.3/8`); `masked` clears them.
@derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)
public struct IpPrefix {
    address: IpAddress
    length: uint8
}

/// A prefix length longer than the address (more than 32 for IPv4, 128
/// for IPv6).
@derive(Clone, Copy, PartialEq, Eq)
public struct PrefixLengthError {}

implement Display for PrefixLengthError {
    func fmt(&self, f: &mut Formatter) -> FmtResult { f.writeStr("invalid IP prefix length") }
}

implement Debug for PrefixLengthError {
    func fmt(&self, f: &mut Formatter) -> FmtResult { f.writeStr("PrefixLengthError") }
}

implement CoreError for PrefixLengthError {}

func maxLength(ip: &IpAddress) -> uint8 {
    match ip {
        IpAddress.V4(_) => 32
        IpAddress.V6(_) => 128
    }
}

// Clears every bit of `bytes` after the first `length`.
func maskBytes(bytes: &mut [uint8], length: uint8) {
    var i: uint = 0
    while i < bytes.len() {
        let bit = (i * 8) as uint32
        let keep = length as uint32
        if keep <= bit {
            bytes[i] = 0
        } else if keep < bit + 8 {
            bytes[i] = bytes[i] & (0xFF << (8 - (keep - bit))) as uint8
        }
        i += 1
    }
}

// `ip` with every bit after the first `length` cleared.
func maskAddress(ip: IpAddress, length: uint8) -> IpAddress {
    match ip {
        IpAddress.V4(a) => {
            var o = a.octets()
            maskBytes(&mut o, length)
            IpAddress.V4(Ipv4Address.from(o))
        }
        IpAddress.V6(a) => {
            var o = a.octets()
            maskBytes(&mut o, length)
            IpAddress.V6(Ipv6Address.from(o))
        }
    }
}

implement IpPrefix {
    /// The prefix `address/length`, or an error when `length` is longer
    /// than the address.
    public func new(address: IpAddress, length: uint8) -> CoreResult<IpPrefix, PrefixLengthError> {
        if length > maxLength(&address) {
            CoreResult.Err(PrefixLengthError {})
        } else {
            CoreResult.Ok(IpPrefix { address, length })
        }
    }

    /// The address, host bits included.
    public func address(&self) -> IpAddress { self.address }

    /// The number of leading bits that name the network.
    public func length(&self) -> uint8 { self.length }

    /// The prefix with its host bits cleared (`10.1.2.3/8` is `10.0.0.0/8`).
    public func masked(&self) -> IpPrefix {
        IpPrefix { address: maskAddress(self.address, self.length), length: self.length }
    }

    /// The mask as an address: `255.255.255.0` for `/24`.
    public func netmask(&self) -> IpAddress {
        match self.address {
            IpAddress.V4(_) => maskAddress(IpAddress.V4(Ipv4Address.BROADCAST), self.length)
            IpAddress.V6(_) => maskAddress(IpAddress.V6(Ipv6Address.from([0xFFFF as uint16; 8])), self.length)
        }
    }

    /// Whether `ip` is in this network. An IPv4 address is never in an IPv6
    /// prefix, nor the reverse; use `toCanonical` for IPv4-mapped addresses.
    public func contains(&self, ip: &IpAddress) -> bool {
        if self.address.isV4() != ip.isV4() {
            return false
        }
        maskAddress(*ip, self.length) == maskAddress(self.address, self.length)
    }

    /// Whether the two networks share any address.
    public func overlaps(&self, other: &IpPrefix) -> bool {
        if self.address.isV4() != other.address.isV4() {
            return false
        }
        let shorter = if self.length < other.length { self.length } else { other.length }
        maskAddress(self.address, shorter) == maskAddress(other.address, shorter)
    }
}

implement Display for IpPrefix {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        var buf = TextBuffer.new()
        match self.address {
            IpAddress.V4(a) => buf.pushIpv4(&a)
            IpAddress.V6(a) => buf.pushIpv6(&a)
        }
        buf.pushByte(47) // '/'
        buf.pushDecimal(self.length as uint64)
        f.pad(buf.asStr())
    }
}

implement Debug for IpPrefix {
    func fmt(&self, f: &mut Formatter) -> FmtResult { Display.fmt(self, f) }
}

implement FromStr for IpPrefix {
    type Err = AddressParseError
    /// `address/length`, with a decimal length and no leading zeros.
    func fromStr(s: &string) -> CoreResult<IpPrefix, AddressParseError> {
        var p = Parser.new(s)
        let fail = CoreResult.Err(AddressParseError.of(AddressKind.Prefix))
        let address = match p.readIp() {
            Option.Some(ip) => ip
            Option.None => return fail
        }
        if !p.readByte(47) {
            return fail
        }
        let length = match p.readNumber(10, 3, false, maxLength(&address) as uint64) {
            Option.Some(n) => n as uint8
            Option.None => return fail
        }
        if !p.atEnd() {
            return fail
        }
        CoreResult.Ok(IpPrefix { address, length })
    }
}
