//! I/O error types, errno helpers, and C-string utilities (`std/io`).

package io

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { fromRawParts } from "core/slice"
import { fromUtf8 } from "core/str"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"

@cfg(not(any(target_os = "linux", target_os = "android")))
unsafe extern "C" {
    @linkName("__error")
    func errnoLocation() -> *mut c_int
}

@cfg(target_os = "linux")
unsafe extern "C" {
    @linkName("__errno_location")
    func errnoLocation() -> *mut c_int
}

@cfg(target_os = "android")
unsafe extern "C" {
    @linkName("__errno")
    func errnoLocation() -> *mut c_int
}

/// Reads the current thread's OS `errno`.
public func lastErrno() -> int32 {
    let p = unsafe { errnoLocation() }
    if p.isNull() {
        0
    } else {
        unsafe { *p }
    }
}

/// Builds a NUL-terminated byte buffer from a Vertex string slice for C FFI.
public func cStringBytes(s: &string) -> Vec<uint8> {
    let bytes = s.asBytes()
    var out: Vec<uint8> = Vec.withCapacity(bytes.len() + 1)
    out.extendFromSlice(bytes)
    out.push(0)
    out
}

/// Copies a NUL-terminated C string into an owned Vertex `string`.
/// Invalid UTF-8 bytes are replaced with `?`.
public unsafe func cStrToString(ptr: *const uint8) -> string {
    if ptr.isNull() {
        return String.new()
    }
    var len: uint = 0
    while unsafe { *ptr.add(len) } != 0 {
        len += 1
    }
    let slice = unsafe { fromRawParts(ptr, len) }
    match fromUtf8(slice) {
        CoreResult.Ok(s) => String.from(s)
        CoreResult.Err(_) => {
            var out = String.withCapacity(len)
            var i: uint = 0
            while i < len {
                let b = slice[i]
                if b < 128 {
                    out.push(b as char)
                } else {
                    out.push('?')
                }
                i += 1
            }
            out
        }
    }
}

/// Categories of I/O errors (Rust's `std::io::ErrorKind`).
public enum ErrorKind {
    NotFound
    PermissionDenied
    AlreadyExists
    WouldBlock
    InvalidInput
    InvalidData
    TimedOut
    Interrupted
    UnexpectedEof
    BrokenPipe
    Other
}

implement Copy for ErrorKind {}

implement Clone for ErrorKind {
    func clone(&self) -> ErrorKind { *self }
}

implement PartialEq for ErrorKind {
    func eq(&self, other: &ErrorKind) -> bool {
        match (*self, *other) {
            (ErrorKind.NotFound, ErrorKind.NotFound) => true
            (ErrorKind.PermissionDenied, ErrorKind.PermissionDenied) => true
            (ErrorKind.AlreadyExists, ErrorKind.AlreadyExists) => true
            (ErrorKind.WouldBlock, ErrorKind.WouldBlock) => true
            (ErrorKind.InvalidInput, ErrorKind.InvalidInput) => true
            (ErrorKind.InvalidData, ErrorKind.InvalidData) => true
            (ErrorKind.TimedOut, ErrorKind.TimedOut) => true
            (ErrorKind.Interrupted, ErrorKind.Interrupted) => true
            (ErrorKind.UnexpectedEof, ErrorKind.UnexpectedEof) => true
            (ErrorKind.BrokenPipe, ErrorKind.BrokenPipe) => true
            (ErrorKind.Other, ErrorKind.Other) => true
            _ => false
        }
    }
}

implement Eq for ErrorKind {}

implement Debug for ErrorKind {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match *self {
            ErrorKind.NotFound => f.writeStr("NotFound")
            ErrorKind.PermissionDenied => f.writeStr("PermissionDenied")
            ErrorKind.AlreadyExists => f.writeStr("AlreadyExists")
            ErrorKind.WouldBlock => f.writeStr("WouldBlock")
            ErrorKind.InvalidInput => f.writeStr("InvalidInput")
            ErrorKind.InvalidData => f.writeStr("InvalidData")
            ErrorKind.TimedOut => f.writeStr("TimedOut")
            ErrorKind.Interrupted => f.writeStr("Interrupted")
            ErrorKind.UnexpectedEof => f.writeStr("UnexpectedEof")
            ErrorKind.BrokenPipe => f.writeStr("BrokenPipe")
            ErrorKind.Other => f.writeStr("Other")
        }
    }
}

@cfg(not(any(target_os = "linux", target_os = "android")))
func errnoToKind(code: int32) -> ErrorKind {
    match code {
        2 => ErrorKind.NotFound
        4 => ErrorKind.Interrupted
        13 | 1 => ErrorKind.PermissionDenied
        17 => ErrorKind.AlreadyExists
        22 => ErrorKind.InvalidInput
        32 => ErrorKind.BrokenPipe
        35 => ErrorKind.WouldBlock
        60 => ErrorKind.TimedOut
        _ => ErrorKind.Other
    }
}

@cfg(any(target_os = "linux", target_os = "android"))
func errnoToKind(code: int32) -> ErrorKind {
    match code {
        2 => ErrorKind.NotFound
        4 => ErrorKind.Interrupted
        13 | 1 => ErrorKind.PermissionDenied
        17 => ErrorKind.AlreadyExists
        22 => ErrorKind.InvalidInput
        32 => ErrorKind.BrokenPipe
        11 => ErrorKind.WouldBlock
        110 => ErrorKind.TimedOut
        _ => ErrorKind.Other
    }
}

func kindMessage(kind: ErrorKind) -> &static string {
    match kind {
        ErrorKind.NotFound => "entity not found"
        ErrorKind.PermissionDenied => "permission denied"
        ErrorKind.AlreadyExists => "entity already exists"
        ErrorKind.WouldBlock => "operation would block"
        ErrorKind.InvalidInput => "invalid input parameter"
        ErrorKind.InvalidData => "invalid data"
        ErrorKind.TimedOut => "timed out"
        ErrorKind.Interrupted => "operation interrupted"
        ErrorKind.UnexpectedEof => "unexpected end of file"
        ErrorKind.BrokenPipe => "broken pipe"
        ErrorKind.Other => "I/O error"
    }
}

/// The error type for I/O operations (Rust's `std::io::Error`).
public struct Error {
    kind: ErrorKind
    osCode: Option<int32>
    msg: string
}

/// A specialized `Result` type for I/O operations.
public type Result<T> = CoreResult<T, Error>

implement Error {
    /// Creates a new I/O error from a known kind and custom message.
    public func new(kind: ErrorKind, message: &string) -> Error {
        Error {
            kind,
            osCode: Option.None,
            msg: String.from(message),
        }
    }

    /// Creates a new I/O error from an `ErrorKind`.
    public func fromKind(kind: ErrorKind) -> Error {
        Error {
            kind,
            osCode: Option.None,
            msg: String.from(kindMessage(kind)),
        }
    }

    /// Creates an I/O error from a raw operating system error code (`errno`).
    public func fromRawOsError(code: int32) -> Error {
        let k = errnoToKind(code)
        Error {
            kind: k,
            osCode: Option.Some(code),
            msg: String.from(kindMessage(k)),
        }
    }

    /// Returns an error representing the last OS error on the current thread.
    public func lastOsError() -> Error {
        Error.fromRawOsError(lastErrno())
    }

    /// Returns the general category of this error.
    public func kind(&self) -> ErrorKind {
        self.kind
    }

    /// Returns the OS error code that caused this error, if any.
    public func rawOsError(&self) -> Option<int32> {
        self.osCode
    }

    /// Returns the human-readable description of this error.
    public func message(&self) -> &string {
        self.msg.asStr()
    }
}

implement Clone for Error {
    func clone(&self) -> Error {
        Error {
            kind: self.kind,
            osCode: self.osCode,
            msg: self.msg.clone(),
        }
    }
}

implement PartialEq for Error {
    func eq(&self, other: &Error) -> bool {
        self.kind == other.kind && self.osCode == other.osCode && self.msg == other.msg
    }
}

implement Eq for Error {}

implement Display for Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr(self.msg.asStr())?;
        match self.osCode {
            Option.Some(code) => {
                f.writeStr(" (os error ")?;
                Display.fmt(&code, f)?;
                f.writeChar(')')
            }
            Option.None => CoreResult.Ok(())
        }
    }
}

implement Debug for Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("Error { kind: ")?;
        Debug.fmt(&self.kind, f)?;
        f.writeStr(", message: ")?;
        Debug.fmt(&self.msg, f)?;
        match self.osCode {
            Option.Some(code) => {
                f.writeStr(", osCode: ")?;
                Display.fmt(&code, f)?;
            }
            Option.None => {}
        }
        f.writeStr(" }")
    }
}
