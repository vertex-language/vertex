// Name lookup: `getaddrinfo`, `getnameinfo` and `gethostname`.

package net

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { FromStr } from "core/str"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"
import { Error, ErrorKind, Result, cStringBytes, cStrToString } from "std/io"
import { spawnBlocking } from "std/task"
@cfg(target_os = "windows")
import { osErrorString } from "std/io"
@cfg(target_os = "windows")
import "std/sys"

unsafe extern "C" {
    func getaddrinfo(node: *const uint8, service: *const uint8, hints: *const uint8, res: *mut *mut uint8) -> c_int
    func freeaddrinfo(res: *mut uint8)
    func getnameinfo(address: *const uint8, len: uint32, host: *mut uint8, hostLen: uint32, service: *mut uint8, serviceLen: uint32, flags: c_int) -> c_int
}

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    @linkName("gai_strerror")
    func gaiStrerror(code: c_int) -> *const uint8
    func gethostname(name: *mut uint8, len: uint) -> c_int
}

/// The resolver's message for `code`. Windows' codes are Winsock errors,
/// described as any other.
@cfg(not(target_os = "windows"))
func lookupMessage(code: c_int) -> string {
    unsafe { cStrToString(gaiStrerror(code)) }
}

@cfg(target_os = "windows")
func lookupMessage(code: c_int) -> string {
    osErrorString(code)
}

@cfg(target_os = "windows")
unsafe func gethostname(name: *mut uint8, len: uint) -> c_int {
    netInit()
    unsafe { sys.gethostname(name, if len > 0x7FFF_FFFF { 0x7FFF_FFFF } else { len as c_int }) }
}

// `struct addrinfo` on 64-bit targets: four `int`s, `ai_addrlen`, then
// three pointers. Darwin puts `ai_canonname` before `ai_addr`; Linux after.
const ADDRINFO_SIZE: uint = 48
const AI_SOCKTYPE: uint = 8
const AI_ADDRLEN: uint = 16
const AI_NEXT: uint = 40

@cfg(not(any(target_os = "linux", target_os = "android")))
const AI_ADDR: uint = 32
@cfg(any(target_os = "linux", target_os = "android"))
const AI_ADDR: uint = 24

// glibc's EAI_* codes are negative; Darwin's and bionic's are positive;
// Windows' are Winsock errors, and it has no EAI_SYSTEM.
@cfg(not(any(target_os = "linux", target_os = "windows")))
const EAI_AGAIN: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "windows")))
const EAI_NODATA: c_int = 7
@cfg(not(any(target_os = "linux", target_os = "windows")))
const EAI_NONAME: c_int = 8
@cfg(not(any(target_os = "linux", target_os = "windows")))
const EAI_SYSTEM: c_int = 11

@cfg(target_os = "windows")
const EAI_AGAIN: c_int = 11002
@cfg(target_os = "windows")
const EAI_NODATA: c_int = 11004
@cfg(target_os = "windows")
const EAI_NONAME: c_int = 11001
@cfg(target_os = "windows")
const EAI_SYSTEM: c_int = -1

@cfg(target_os = "linux")
const EAI_AGAIN: c_int = -3
@cfg(target_os = "linux")
const EAI_NODATA: c_int = -5
@cfg(target_os = "linux")
const EAI_NONAME: c_int = -2
@cfg(target_os = "linux")
const EAI_SYSTEM: c_int = -11

@cfg(not(any(target_os = "linux", target_os = "android")))
const NI_NAMEREQD: c_int = 4
@cfg(any(target_os = "linux", target_os = "android"))
const NI_NAMEREQD: c_int = 8

// An error from getaddrinfo or getnameinfo. Rust reports these as a
// generic error with the resolver's message; the kind here also says
// whether the name doesn't exist or the lookup may succeed later.
func lookupError(code: c_int) -> Error {
    if code == EAI_SYSTEM {
        return Error.lastOsError()
    }
    let kind = if code == EAI_NONAME || code == EAI_NODATA {
        ErrorKind.HostNotFound
    } else if code == EAI_AGAIN {
        ErrorKind.TemporaryFailure
    } else {
        ErrorKind.Uncategorized
    }
    var message = String.from("failed to lookup address information: ")
    message.pushStr(lookupMessage(code).asStr())
    Error.new(kind, message.asStr())
}

/// The addresses `host` names, in the order the OS prefers. An IP address
/// in text form is returned as it is, without asking the resolver.
public func lookupBlocking(host: &string) -> Result<Vec<IpAddress>> {
    netInit()
    match host.parse<IpAddress>() {
        CoreResult.Ok(ip) => {
            var one = Vec.new()
            one.push(ip)
            return CoreResult.Ok(one)
        }
        CoreResult.Err(_) => {}
    }
    let node = cStringBytes(host)
    var hints: [uint8; 48] = [0; 48]
    hints[AI_SOCKTYPE] = SOCK_STREAM as uint8
    var res: *mut uint8 = 0 as *mut uint8
    let rc = unsafe { getaddrinfo(node.asPtr(), 0 as *const uint8, hints.asPtr(), &mut res) }
    if rc != 0 {
        return CoreResult.Err(lookupError(rc))
    }
    var out: Vec<IpAddress> = Vec.new()
    var p = res as *const uint8
    while !p.isNull() {
        let len = unsafe { *(p.add(AI_ADDRLEN) as *const uint32) }
        let addr = unsafe { *(p.add(AI_ADDR) as *const *const uint8) }
        if !addr.isNull() && len as uint <= 128 {
            var raw = RawAddress { bytes: [0; 128], len }
            var i: uint = 0
            while i < len as uint {
                raw.bytes[i] = unsafe { *addr.add(i) }
                i += 1
            }
            match decodeAddress(&raw) {
                CoreResult.Ok(a) => {
                    let ip = a.ip()
                    if !out.contains(&ip) {
                        out.push(ip)
                    }
                }
                CoreResult.Err(_) => {}
            }
        }
        p = unsafe { *(p.add(AI_NEXT) as *const *const uint8) }
    }
    unsafe { freeaddrinfo(res) }
    CoreResult.Ok(out)
}

/// The addresses `host` names, looked up on the blocking pool.
public async func lookup(host: &string) -> Result<Vec<IpAddress>> {
    let owned = String.from(host)
    spawnBlocking(func() -> Result<Vec<IpAddress>> { lookupBlocking(owned.asStr()) }).await
}

/// The name `ip` belongs to (a reverse lookup with `getnameinfo`). An
/// address with no name is an error of kind `HostNotFound`.
public func lookupNameBlocking(ip: IpAddress) -> Result<string> {
    netInit()
    let raw = encodeAddress(&SocketAddress.new(ip, 0))
    var host: [uint8; 1025] = [0; 1025]
    let rc = unsafe { getnameinfo(raw.bytes.asPtr(), raw.len, host.asMutPtr(), 1025, 0 as *mut uint8, 0, NI_NAMEREQD) }
    if rc != 0 {
        return CoreResult.Err(lookupError(rc))
    }
    CoreResult.Ok(unsafe { cStrToString(host.asPtr()) })
}

/// The name `ip` belongs to, looked up on the blocking pool.
public async func lookupName(ip: IpAddress) -> Result<string> {
    spawnBlocking(func() -> Result<string> { lookupNameBlocking(ip) }).await
}

/// This machine's host name (`gethostname`).
public func hostname() -> Result<string> {
    var buf: [uint8; 256] = [0; 256]
    if unsafe { gethostname(buf.asMutPtr(), 255) } != 0 {
        return CoreResult.Err(Error.lastOsError())
    }
    CoreResult.Ok(unsafe { cStrToString(buf.asPtr()) })
}
