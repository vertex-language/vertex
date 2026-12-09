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

unsafe extern "C" {
    func getenv(name: *const uint8) -> *const uint8
    func setenv(name: *const uint8, value: *const uint8, overwrite: c_int) -> c_int
    func unsetenv(name: *const uint8) -> c_int
    func getcwd(buf: *mut uint8, size: uint) -> *mut uint8
    func chdir(path: *const uint8) -> c_int
}

@cfg(not(any(target_os = "linux", target_os = "android")))
unsafe extern "C" {
    func _NSGetArgc() -> *mut c_int
    func _NSGetArgv() -> *mut *mut *mut uint8
    func _NSGetEnviron() -> *mut *mut *mut uint8
    func _NSGetExecutablePath(buf: *mut uint8, bufsize: *mut uint32) -> c_int
}

/// Returns the command-line arguments passed to this process.
@cfg(not(any(target_os = "linux", target_os = "android")))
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
public func set(key: &string, value: &string) {
    let ckey = cStringBytes(key)
    let cval = cStringBytes(value)
    let _ = unsafe { setenv(ckey.asPtr(), cval.asPtr(), 1) }
}

/// Removes the environment variable `key` from the current process.
public func remove(key: &string) {
    let ckey = cStringBytes(key)
    let _ = unsafe { unsetenv(ckey.asPtr()) }
}

/// Returns all `(key, value)` environment variables of the current process.
@cfg(not(any(target_os = "linux", target_os = "android")))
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
public func setCurrentDir(path: &string) -> Result<()> {
    let cpath = cStringBytes(path)
    if unsafe { chdir(cpath.asPtr()) } < 0 {
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(())
    }
}

/// Returns the path of a temporary directory.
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
public func homeDir() -> Option<Path> {
    match get("HOME") {
        Option.Some(p) => Option.Some(Path.fromString(p))
        Option.None => Option.None
    }
}

/// Returns the full filesystem path of the current running executable.
@cfg(not(any(target_os = "linux", target_os = "android")))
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
@cfg(not(any(target_os = "linux", target_os = "android")))
public func os() -> &static string { "macos" }

@cfg(any(target_os = "linux", target_os = "android"))
public func os() -> &static string { "linux" }

/// Returns the target CPU architecture name (`"aarch64"`, `"x86_64"`, …).
@cfg(target_arch = "aarch64")
public func arch() -> &static string { "aarch64" }

@cfg(target_arch = "x86_64")
public func arch() -> &static string { "x86_64" }
