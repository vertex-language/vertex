// `host:port` text and the `ToSocketAddresses` trait that `connect`,
// `bind` and `sendTo` accept.

package net

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { FnMut } from "core/ops"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { FromStr, fromUtf8Unchecked } from "core/str"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"
import { Error, ErrorKind, Result } from "std/io"

/// The host half of a `HostPort`: an IP address or a name to look up.
/// An empty name means every interface to `bind` and this machine to
/// `connect`, as in Go.
@derive(Clone, PartialEq, Eq, Hash, Debug)
public enum Host {
    Ip(IpAddress)
    Name(string)
}

implement Display for Host {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match self {
            Host.Ip(ip) => Display.fmt(ip, f)
            Host.Name(name) => f.writeStr(name.asStr())
        }
    }
}

/// A host and a port, parsed from `"example.com:443"`, `"10.0.0.1:80"`,
/// `"[::1]:443"` or `":8080"` (Go's `SplitHostPort` and `JoinHostPort`, as
/// a type). `Display` writes it back, with brackets around IPv6 addresses.
@derive(Clone, PartialEq, Eq, Hash)
public struct HostPort {
    host: Host
    port: uint16
}

implement HostPort {
    public func new(host: Host, port: uint16) -> HostPort { HostPort { host, port } }
    public func host(&self) -> &Host { &self.host }
    public func port(&self) -> uint16 { self.port }
}

implement Display for HostPort {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match &self.host {
            Host.Ip(IpAddress.V6(ip)) => {
                f.writeStr("[")?;
                Display.fmt(ip, f)?;
                f.writeStr("]")?;
            }
            host => Display.fmt(host, f)?
        }
        f.writeStr(":")?;
        Display.fmt(&self.port, f)
    }
}

implement Debug for HostPort {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("\"")?;
        Display.fmt(self, f)?;
        f.writeStr("\"")
    }
}

func hostPortError() -> AddressParseError { AddressParseError.of(AddressKind.HostPort) }

// A host name may hold anything but whitespace, controls, brackets, `/`,
// `@` and `:`; the resolver decides the rest.
func validName(name: &[uint8]) -> bool {
    for b in name.iter() {
        let c = *b
        if c <= 32 || c == 127 || c == 91 || c == 93 || c == 47 || c == 64 || c == 58 {
            return false
        }
    }
    true
}

implement FromStr for HostPort {
    type Err = AddressParseError
    func fromStr(s: &string) -> CoreResult<HostPort, AddressParseError> {
        let bytes = s.asBytes()
        // `[v6]:port`
        if bytes.len() > 0 && bytes[0] == 91 {
            var p = Parser.new(s)
            p.readByte(91)
            let ip = match p.readIpv6() {
                Option.Some(ip) => ip
                Option.None => return CoreResult.Err(hostPortError())
            }
            if !p.readByte(93) {
                return CoreResult.Err(hostPortError())
            }
            return match p.readPort() {
                Option.Some(port) if p.atEnd() => CoreResult.Ok(HostPort { host: Host.Ip(IpAddress.V6(ip)), port })
                _ => CoreResult.Err(hostPortError())
            }
        }
        // `host:port`, split at the only colon.
        var colon = bytes.len()
        var i: uint = 0
        while i < bytes.len() {
            if bytes[i] == 58 {
                if colon != bytes.len() {
                    return CoreResult.Err(hostPortError())
                }
                colon = i
            }
            i += 1
        }
        if colon == bytes.len() {
            return CoreResult.Err(hostPortError())
        }
        let hostText = unsafe { fromUtf8Unchecked(&bytes[..colon]) }
        var p = Parser.new(unsafe { fromUtf8Unchecked(&bytes[colon..]) })
        let port = match p.readPort() {
            Option.Some(port) if p.atEnd() => port
            _ => return CoreResult.Err(hostPortError())
        }
        let host = match hostText.parse<Ipv4Address>() {
            CoreResult.Ok(ip) => Host.Ip(IpAddress.V4(ip))
            CoreResult.Err(_) => {
                if !validName(hostText.asBytes()) {
                    return CoreResult.Err(hostPortError())
                }
                Host.Name(String.from(hostText))
            }
        }
        CoreResult.Ok(HostPort { host, port })
    }
}

/// What a `ToSocketAddresses` value stands for: addresses ready to use, or
/// a name and port still to be looked up.
@derive(Clone, Debug)
public enum Endpoints {
    Ready(Vec<SocketAddress>)
    Unresolved(HostPort)
}

/// What `connect`, `bind` and `sendTo` accept (Rust's `ToSocketAddrs`).
///
/// Unlike Rust's, it never looks a name up itself: it says which addresses
/// are ready and which name is left, so an async `connect` can look the
/// name up on the blocking pool. `resolveBlocking` does both.
public trait ToSocketAddresses {
    func endpoints(&self) -> Result<Endpoints>
}

func ready(addr: SocketAddress) -> Result<Endpoints> {
    var v = Vec.new()
    v.push(addr)
    CoreResult.Ok(Endpoints.Ready(v))
}

implement ToSocketAddresses for SocketAddress {
    func endpoints(&self) -> Result<Endpoints> { ready(*self) }
}

implement ToSocketAddresses for SocketAddressV4 {
    func endpoints(&self) -> Result<Endpoints> { ready(SocketAddress.V4(*self)) }
}

implement ToSocketAddresses for SocketAddressV6 {
    func endpoints(&self) -> Result<Endpoints> { ready(SocketAddress.V6(*self)) }
}

implement ToSocketAddresses for (IpAddress, uint16) {
    func endpoints(&self) -> Result<Endpoints> { ready(SocketAddress.new(self.0, self.1)) }
}

implement ToSocketAddresses for (Ipv4Address, uint16) {
    func endpoints(&self) -> Result<Endpoints> { ready(SocketAddress.new(IpAddress.V4(self.0), self.1)) }
}

implement ToSocketAddresses for (Ipv6Address, uint16) {
    func endpoints(&self) -> Result<Endpoints> { ready(SocketAddress.new(IpAddress.V6(self.0), self.1)) }
}

implement<a> ToSocketAddresses for &a [SocketAddress] {
    func endpoints(&self) -> Result<Endpoints> {
        var v = Vec.new()
        v.extendFromSlice(*self)
        CoreResult.Ok(Endpoints.Ready(v))
    }
}

implement ToSocketAddresses for HostPort {
    func endpoints(&self) -> Result<Endpoints> {
        match &self.host {
            Host.Ip(ip) => ready(SocketAddress.new(*ip, self.port))
            // `:port`: the IPv6 wildcard first, which is dual-stack on
            // macOS and Linux, then IPv4's for hosts without IPv6.
            Host.Name(name) if name.isEmpty() => {
                var v = Vec.new()
                v.push(SocketAddress.new(IpAddress.V6(Ipv6Address.UNSPECIFIED), self.port))
                v.push(SocketAddress.new(IpAddress.V4(Ipv4Address.UNSPECIFIED), self.port))
                CoreResult.Ok(Endpoints.Ready(v))
            }
            Host.Name(_) => CoreResult.Ok(Endpoints.Unresolved(self.clone()))
        }
    }
}

implement<a> ToSocketAddresses for &a HostPort {
    func endpoints(&self) -> Result<Endpoints> { HostPort.endpoints(*self) }
}

/// `"host:port"`, `"[v6%scope]:port"` or `":port"`. Text that isn't one is an
/// `InvalidInput` error, as Rust's.
implement<a> ToSocketAddresses for &a string {
    func endpoints(&self) -> Result<Endpoints> {
        // A socket address keeps an IPv6 scope that a HostPort would drop.
        match self.parse<SocketAddress>() {
            CoreResult.Ok(a) => return ready(a)
            CoreResult.Err(_) => {}
        }
        match self.parse<HostPort>() {
            CoreResult.Ok(hp) => hp.endpoints()
            CoreResult.Err(_) => CoreResult.Err(Error.fromStatic(ErrorKind.InvalidInput, "invalid socket address"))
        }
    }
}

implement ToSocketAddresses for String {
    func endpoints(&self) -> Result<Endpoints> {
        let s: &string = self.asStr()
        s.endpoints()
    }
}

implement<a> ToSocketAddresses for (&a string, uint16) {
    func endpoints(&self) -> Result<Endpoints> {
        match self.0.parse<IpAddress>() {
            CoreResult.Ok(ip) => ready(SocketAddress.new(ip, self.1))
            CoreResult.Err(_) => HostPort { host: Host.Name(String.from(self.0)), port: self.1 }.endpoints()
        }
    }
}

/// The addresses `to` stands for, looking a name up if it holds one.
public func resolveBlocking<A: ToSocketAddresses>(to: A) -> Result<Vec<SocketAddress>> {
    match to.endpoints()? {
        Endpoints.Ready(v) => CoreResult.Ok(v)
        Endpoints.Unresolved(hp) => {
            let name = match &hp.host {
                Host.Name(name) => name.clone()
                Host.Ip(ip) => {
                    var one = Vec.new()
                    one.push(SocketAddress.new(*ip, hp.port))
                    return CoreResult.Ok(one)
                }
            }
            var out = Vec.new()
            for ip in lookupBlocking(name.asStr())?.iter() {
                out.push(SocketAddress.new(*ip, hp.port))
            }
            CoreResult.Ok(out)
        }
    }
}

/// The addresses `to` stands for, looking a name up on the blocking pool
/// if it holds one.
public async func resolve<A: ToSocketAddresses>(to: A) -> Result<Vec<SocketAddress>> {
    match to.endpoints()? {
        Endpoints.Ready(v) => CoreResult.Ok(v)
        Endpoints.Unresolved(hp) => {
            let name = match &hp.host {
                Host.Name(name) => name.clone()
                Host.Ip(ip) => {
                    var one = Vec.new()
                    one.push(SocketAddress.new(*ip, hp.port))
                    return CoreResult.Ok(one)
                }
            }
            var out = Vec.new()
            for ip in lookup(name.asStr()).await?.iter() {
                out.push(SocketAddress.new(*ip, hp.port))
            }
            CoreResult.Ok(out)
        }
    }
}

/// Runs `f` on each address in turn until one succeeds, returning the
/// last error if none does (Rust's `each_addr`).
internal func eachAddress<A: ToSocketAddresses, T, F: for<a> FnMut(&a SocketAddress) -> Result<T>>(to: A, f: F) -> Result<T> {
    let addrs = resolveBlocking(to)?
    tryEach(&addrs, f)
}

/// `eachAddress` over addresses already resolved.
internal func tryEach<T, F: for<a> FnMut(&a SocketAddress) -> Result<T>>(addrs: &Vec<SocketAddress>, var f: F) -> Result<T> {
    var last = Error.fromStatic(ErrorKind.InvalidInput, "could not resolve to any addresses")
    for a in addrs.iter() {
        match f(a) {
            CoreResult.Ok(v) => return CoreResult.Ok(v)
            CoreResult.Err(e) => last = e
        }
    }
    CoreResult.Err(last)
}
