/// Inspection and manipulation of the process's environment (`std/env`).
package env

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { null } from "core/ptr"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"
import { Error, Result, cStringBytes, cStrToString } from "std/io"
import { readBytesBlocking, canonicalizeBlocking, readLinkBlocking } from "std/fs"
import { Path } from "std/path"
@cfg(target_os = "windows")
import { fromRawParts } from "core/slice"
@cfg(target_os = "windows")
import "std/sys"

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func getenv(name: *const uint8) -> *const uint8
    func setenv(name: *const uint8, value: *const uint8, overwrite: c_int) -> c_int
    func unsetenv(name: *const uint8) -> c_int
    func getcwd(buf: *mut uint8, size: uint) -> *mut uint8
    func chdir(path: *const uint8) -> c_int
}

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
unsafe extern "C" {
    func _NSGetArgc() -> *mut c_int
    func _NSGetArgv() -> *mut *mut *mut uint8
    func _NSGetEnviron() -> *mut *mut *mut uint8
    func _NSGetExecutablePath(buf: *mut uint8, bufsize: *mut uint32) -> c_int
}

/// Returns the command-line arguments passed to this process.
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
public func args() -> Vec<string> {
    var out: Vec<string> = Vec.new()
    let argcPtr = unsafe { _NSGetArgc() }
    let argvPtr = unsafe { _NSGetArgv() }
    if argcPtr.isNull() || argvPtr.isNull() {
        return out
    }
    let argc = unsafe { *argcPtr }
    let argv = unsafe { *argvPtr }
    if argv.isNull() || argc <= 0 {
        return out
    }
    var i: uint = 0
    let n = argc as uint
    while i < n {
        let argPtr = unsafe { *argv.add(i) }
        if !argPtr.isNull() {
            out.push(unsafe { cStrToString(argPtr as *const uint8) })
        }
        i += 1
    }
    out
}

/// Returns the command-line arguments passed to this process.
@cfg(any(target_os = "linux", target_os = "android"))
public func args() -> Vec<string> {
    var out: Vec<string> = Vec.new()
    match readBytesBlocking("/proc/self/cmdline") {
        CoreResult.Ok(bytes) => {
            var cur = String.new()
            var i: uint = 0
            while i < bytes.len() {
                if bytes[i] == 0 {
                    out.push(cur)
                    cur = String.new()
                } else {
                    cur.push(bytes[i] as char)
                }
                i += 1
            }
            if !cur.isEmpty() {
                out.push(cur)
            }
        }
        CoreResult.Err(_) => {}
    }
    out
}

/// Fetches the environment variable `key` from the current process.
@cfg(not(target_os = "windows"))
public func get(key: &string) -> Option<string> {
    let ckey = cStringBytes(key)
    let val = unsafe { getenv(ckey.asPtr()) }
    if val.isNull() {
        Option.None
    } else {
        Option.Some(unsafe { cStrToString(val) })
    }
}

/// Sets the environment variable `key` to `value` for the current process.
@cfg(not(target_os = "windows"))
public func set(key: &string, value: &string) {
    let ckey = cStringBytes(key)
    let cval = cStringBytes(value)
    let _ = unsafe { setenv(ckey.asPtr(), cval.asPtr(), 1) }
}

/// Removes the environment variable `key` from the current process.
@cfg(not(target_os = "windows"))
public func remove(key: &string) {
    let ckey = cStringBytes(key)
    let _ = unsafe { unsetenv(ckey.asPtr()) }
}

/// Returns all `(key, value)` environment variables of the current process.
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
public func vars() -> Vec<(string, string)> {
    var out: Vec<(string, string)> = Vec.new()
    let envPtr = unsafe { _NSGetEnviron() }
    if envPtr.isNull() {
        return out
    }
    let envp = unsafe { *envPtr }
    if envp.isNull() {
        return out
    }
    var i: uint = 0
    loop {
        let entryPtr = unsafe { *envp.add(i) }
        if entryPtr.isNull() {
            break
        }
        let entry = unsafe { cStrToString(entryPtr as *const uint8) }
        let s = entry.asStr()
        match s.find("=") {
            Option.Some(eqIdx) => {
                let k = String.from(&s[..eqIdx])
                let v = String.from(&s[eqIdx + 1..])
                out.push((k, v))
            }
            Option.None => {}
        }
        i += 1
    }
    out
}

/// Returns the current working directory as a `Path`.
@cfg(not(target_os = "windows"))
public func currentDir() -> Result<Path> {
    var cap: uint = 1024
    loop {
        var buf: Vec<uint8> = Vec.withCapacity(cap)
        var i: uint = 0
        while i < cap {
            buf.push(0)
            i += 1
        }
        let res = unsafe { getcwd(buf.asMutPtr(), cap) }
        if !res.isNull() {
            let s = unsafe { cStrToString(buf.asPtr()) }
            return CoreResult.Ok(Path.fromString(s))
        }
        let err = Error.lastOsError()
        // ERANGE = 34 on macOS & Linux
        match err.rawOsError() {
            Option.Some(34) => {
                cap *= 2
                if cap > 65536 {
                    return CoreResult.Err(err)
                }
            }
            _ => return CoreResult.Err(err)
        }
    }
}

/// Changes the current working directory to `path`.
@cfg(not(target_os = "windows"))
public func setCurrentDir(path: &string) -> Result<()> {
    let cpath = cStringBytes(path)
    if unsafe { chdir(cpath.asPtr()) } < 0 {
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(())
    }
}

/// Returns the path of a temporary directory.
@cfg(not(target_os = "windows"))
public func tempDir() -> Path {
    match get("TMPDIR") {
        Option.Some(p) => {
            if !p.isEmpty() {
                Path.fromString(p)
            } else {
                Path.from("/tmp")
            }
        }
        Option.None => Path.from("/tmp")
    }
}

/// Returns the current user's home directory, if known.
@cfg(not(target_os = "windows"))
public func homeDir() -> Option<Path> {
    match get("HOME") {
        Option.Some(p) => Option.Some(Path.fromString(p))
        Option.None => Option.None
    }
}

/// Returns the full filesystem path of the current running executable.
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
public func currentExe() -> Result<Path> {
    var size: uint32 = 1024
    var buf: Vec<uint8> = Vec.withCapacity(size as uint)
    var i: uint = 0
    while i < size as uint {
        buf.push(0)
        i += 1
    }
    var rc = unsafe { _NSGetExecutablePath(buf.asMutPtr(), &mut size as *mut uint32) }
    if rc != 0 {
        let needed = size as uint
        buf = Vec.withCapacity(needed)
        var j: uint = 0
        while j < needed {
            buf.push(0)
            j += 1
        }
        rc = unsafe { _NSGetExecutablePath(buf.asMutPtr(), &mut size as *mut uint32) }
        if rc != 0 {
            return CoreResult.Err(Error.lastOsError())
        }
    }
    let raw = unsafe { cStrToString(buf.asPtr()) }
    match canonicalizeBlocking(raw.asStr()) {
        CoreResult.Ok(p) => CoreResult.Ok(p)
        CoreResult.Err(_) => CoreResult.Ok(Path.fromString(raw))
    }
}

/// Returns the full filesystem path of the current running executable.
@cfg(any(target_os = "linux", target_os = "android"))
public func currentExe() -> Result<Path> {
    readLinkBlocking("/proc/self/exe")
}

/// Returns the target operating system name (`"macos"`, `"linux"`, …).
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
public func os() -> &static string { "macos" }

@cfg(any(target_os = "linux", target_os = "android"))
public func os() -> &static string { "linux" }

/// Returns the target CPU architecture name (`"aarch64"`, `"x86_64"`, …).
@cfg(target_arch = "aarch64")
public func arch() -> &static string { "aarch64" }

@cfg(target_arch = "x86_64")
public func arch() -> &static string { "x86_64" }

// ---------------------------------------------------------------------------
// Windows
// ---------------------------------------------------------------------------

/// Returns the command-line arguments passed to this process, split from
/// `GetCommandLineW` by the C runtime's rules: whitespace separates
/// arguments, `"` quotes, `\` escapes a `"` (2n backslashes before a quote
/// are n, 2n+1 are n and a literal quote), and `""` inside quotes is a `"`.
/// The program name (the first) is split more simply: up to the closing
/// quote if it starts with one, otherwise up to whitespace.
@cfg(target_os = "windows")
public func args() -> Vec<string> {
    var out: Vec<string> = Vec.new()
    let line = unsafe { sys.GetCommandLineW() }
    if line.isNull() {
        return out
    }
    var units: Vec<uint16> = Vec.new()
    var n: uint = 0
    while unsafe { *line.add(n) } != 0 {
        units.push(unsafe { *line.add(n) })
        n += 1
    }
    let space = func(c: uint16) -> bool { c == 0x20 || c == 0x09 }
    var i: uint = 0
    // The program name.
    var cur: Vec<uint16> = Vec.new()
    if i < n && units[i] == 0x22 {
        i += 1
        while i < n && units[i] != 0x22 {
            cur.push(units[i])
            i += 1
        }
        i += 1
    } else {
        while i < n && !space(units[i]) {
            cur.push(units[i])
            i += 1
        }
    }
    out.push(sys.fromWide(cur.asSlice()))
    // The arguments.
    loop {
        while i < n && space(units[i]) {
            i += 1
        }
        if i >= n {
            break
        }
        var arg: Vec<uint16> = Vec.new()
        var quoted = false
        while i < n {
            let c = units[i]
            if c == 0x5C {
                var slashes: uint = 0
                while i < n && units[i] == 0x5C {
                    slashes += 1
                    i += 1
                }
                if i < n && units[i] == 0x22 {
                    var k: uint = 0
                    while k < slashes / 2 {
                        arg.push(0x5C)
                        k += 1
                    }
                    if slashes % 2 == 1 {
                        arg.push(0x22)
                        i += 1
                    }
                } else {
                    var k: uint = 0
                    while k < slashes {
                        arg.push(0x5C)
                        k += 1
                    }
                }
            } else if c == 0x22 {
                if quoted && i + 1 < n && units[i + 1] == 0x22 {
                    arg.push(0x22)
                    i += 2
                } else {
                    quoted = !quoted
                    i += 1
                }
            } else if !quoted && space(c) {
                break
            } else {
                arg.push(c)
                i += 1
            }
        }
        out.push(sys.fromWide(arg.asSlice()))
    }
    out
}

/// Fetches the environment variable `key` from the current process.
@cfg(target_os = "windows")
public func get(key: &string) -> Option<string> {
    let name = sys.toWide(key)
    match sys.fillWide(func(buf: *mut uint16, size: uint32) -> uint32 {
        unsafe { sys.GetEnvironmentVariableW(name.asPtr(), buf, size) }
    }) {
        Option.Some(v) => Option.Some(sys.fromWide(v.asSlice()))
        Option.None => Option.None
    }
}

/// Sets the environment variable `key` to `value` for the current process.
@cfg(target_os = "windows")
public func set(key: &string, value: &string) {
    let name = sys.toWide(key)
    let val = sys.toWide(value)
    let _ = unsafe { sys.SetEnvironmentVariableW(name.asPtr(), val.asPtr()) }
}

/// Removes the environment variable `key` from the current process.
@cfg(target_os = "windows")
public func remove(key: &string) {
    let name = sys.toWide(key)
    let _ = unsafe { sys.SetEnvironmentVariableW(name.asPtr(), null<uint16>()) }
}

/// Returns all `(key, value)` environment variables of the current process.
/// Windows keeps a few for its own use whose names start with `=` (the
/// current directory of each drive, `=C:`); they are left out.
@cfg(target_os = "windows")
public func vars() -> Vec<(string, string)> {
    var out: Vec<(string, string)> = Vec.new()
    let block = unsafe { sys.GetEnvironmentStringsW() }
    if block.isNull() {
        return out
    }
    var p = block as *const uint16
    loop {
        var len: uint = 0
        while unsafe { *p.add(len) } != 0 {
            len += 1
        }
        if len == 0 {
            break
        }
        let entry = sys.fromWide(unsafe { fromRawParts(p, len) })
        let s = entry.asStr()
        // `=` at 0 is part of a hidden variable's name; look past it.
        match s[1..].find("=") {
            Option.Some(at) => {
                if !s.startsWith("=") {
                    out.push((String.from(&s[..at + 1]), String.from(&s[at + 2..])))
                }
            }
            Option.None => {}
        }
        p = unsafe { p.add(len + 1) }
    }
    let _ = unsafe { sys.FreeEnvironmentStringsW(block) }
    out
}

/// Returns the current working directory as a `Path`.
@cfg(target_os = "windows")
public func currentDir() -> Result<Path> {
    match sys.fillWide(func(buf: *mut uint16, size: uint32) -> uint32 {
        unsafe { sys.GetCurrentDirectoryW(size, buf) }
    }) {
        Option.Some(v) => CoreResult.Ok(Path.fromString(sys.fromWide(v.asSlice())))
        Option.None => CoreResult.Err(Error.lastOsError())
    }
}

/// Changes the current working directory to `path`.
@cfg(target_os = "windows")
public func setCurrentDir(path: &string) -> Result<()> {
    let wide = sys.toWide(path)
    if unsafe { sys.SetCurrentDirectoryW(wide.asPtr()) } == 0 {
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(())
    }
}

/// Returns the path of a temporary directory: `GetTempPathW`'s, which is
/// `TMP`, `TEMP` or `USERPROFILE`, else the Windows directory, without the
/// trailing `\`.
@cfg(target_os = "windows")
public func tempDir() -> Path {
    match sys.fillWide(func(buf: *mut uint16, size: uint32) -> uint32 {
        unsafe { sys.GetTempPathW(size, buf) }
    }) {
        Option.Some(v) => {
            var s = sys.fromWide(v.asSlice())
            if s.len() > 3 && s.endsWith("\\") {
                let _ = s.pop()
            }
            Path.fromString(s)
        }
        Option.None => Path.from("C:\\Windows\\Temp")
    }
}

/// Returns the current user's home directory, if known: `USERPROFILE`.
@cfg(target_os = "windows")
public func homeDir() -> Option<Path> {
    match get("USERPROFILE") {
        Option.Some(p) => Option.Some(Path.fromString(p))
        Option.None => Option.None
    }
}

/// Returns the full filesystem path of the current running executable.
@cfg(target_os = "windows")
public func currentExe() -> Result<Path> {
    match sys.fillWide(func(buf: *mut uint16, size: uint32) -> uint32 {
        // Truncates (and returns `size`) when the buffer is too small.
        unsafe { sys.GetModuleFileNameW(0, buf, size) }
    }) {
        Option.Some(v) => CoreResult.Ok(Path.fromString(sys.fromWide(v.asSlice())))
        Option.None => CoreResult.Err(Error.lastOsError())
    }
}

@cfg(target_os = "windows")
public func os() -> &static string { "windows" }
