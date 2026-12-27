// I/O error types, errno helpers, and C-string utilities (`std/io`).

package io

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Copy, Send, Sync } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { From } from "core/convert"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { Error as CoreError } from "core/error"
import { fromRawParts } from "core/slice"
import { fromUtf8 } from "core/str"
import { Vec } from "alloc/vec"
import { String, ToString } from "alloc/string"
import { Box } from "alloc/boxed"
@cfg(target_os = "windows")
import { null } from "core/ptr"
@cfg(target_os = "windows")
import "std/sys"

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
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

/// Reads the current thread's OS error: `GetLastError()` on Windows.
@cfg(target_os = "windows")
public func lastErrno() -> int32 {
    sys.lastError()
}

/// Reads the current thread's OS `errno`.
@cfg(not(target_os = "windows"))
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

// The XSI `strerror_r`, which fills `buf` and returns 0. glibc's plain
// `strerror_r` is the GNU form, so Linux links the XSI one by its real name.
@cfg(not(any(target_os = "linux", target_os = "windows")))
unsafe extern "C" {
    @linkName("strerror_r")
    func strerrorR(code: c_int, buf: *mut uint8, len: uint) -> c_int
}

@cfg(target_os = "linux")
unsafe extern "C" {
    @linkName("__xpg_strerror_r")
    func strerrorR(code: c_int, buf: *mut uint8, len: uint) -> c_int
}

/// The OS's description of the Win32 or Winsock error `code`, such as "The
/// system cannot find the file specified.", from `FormatMessageW`.
@cfg(target_os = "windows")
public func osErrorString(code: int32) -> string {
    // FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS
    var buf: [uint16; 2048] = [0; 2048]
    let n = unsafe { sys.FormatMessageW(0x1000 | 0x200, null<uint8>(), code as uint32, 0, buf.asMutPtr(), 2048, null<uint8>()) }
    if n == 0 {
        var out = String.from("Unknown error ")
        out.pushStr(code.toString().asStr())
        return out
    }
    let text = sys.fromWide(unsafe { fromRawParts(buf.asPtr(), n as uint) })
    String.from(text.trimEnd())
}

/// The OS's description of `errno` value `code`, such as "No such file or directory".
@cfg(not(target_os = "windows"))
public func osErrorString(code: int32) -> string {
    var buf: [uint8; 128] = [0; 128]
    // An unknown code returns EINVAL but still fills `buf` ("Unknown error:
    // 9999" on macOS, "Unknown error 9999" on glibc), which Rust prints.
    unsafe { strerrorR(code, buf.asMutPtr(), 128) }
    if buf[0] == 0 {
        var out = String.from("Unknown error ")
        out.pushStr(code.toString().asStr())
        return out
    }
    unsafe { cStrToString(buf.asPtr()) }
}

/// Categories of I/O errors (Rust's `std::io::ErrorKind`).
///
/// Matches Rust's set, with `AddrInUse` and `AddrNotAvailable` spelled out, plus
/// `HostNotFound` and `TemporaryFailure` for name lookups. `Uncategorized` is what
/// an OS error with no better kind reports; don't match on it, since a later
/// release may give that error its own kind.
public enum ErrorKind {
    NotFound
    PermissionDenied
    ConnectionRefused
    ConnectionReset
    HostUnreachable
    NetworkUnreachable
    ConnectionAborted
    NotConnected
    AddressInUse
    AddressNotAvailable
    NetworkDown
    HostNotFound
    TemporaryFailure
    BrokenPipe
    AlreadyExists
    WouldBlock
    NotADirectory
    IsADirectory
    DirectoryNotEmpty
    ReadOnlyFilesystem
    FilesystemLoop
    StaleNetworkFileHandle
    InvalidInput
    InvalidData
    TimedOut
    WriteZero
    StorageFull
    NotSeekable
    QuotaExceeded
    FileTooLarge
    ResourceBusy
    ExecutableFileBusy
    Deadlock
    CrossesDevices
    TooManyLinks
    InvalidFilename
    ArgumentListTooLong
    Interrupted
    Unsupported
    UnexpectedEof
    OutOfMemory
    InProgress
    Other
    Uncategorized
}

implement Copy for ErrorKind {}

implement Clone for ErrorKind {
    func clone(&self) -> ErrorKind { *self }
}

implement PartialEq for ErrorKind {
    func eq(&self, other: &ErrorKind) -> bool {
        *self as uint8 == *other as uint8
    }
}

implement Eq for ErrorKind {}

implement Hash for ErrorKind {
    func hash<H: Hasher>(&self, state: &mut H) {
        state.writeUint(*self as uint)
    }
}

implement ErrorKind {
    /// The kind's description, as its `Display` prints it.
    func asStr(self) -> &static string {
        match self {
            ErrorKind.NotFound => "entity not found"
            ErrorKind.PermissionDenied => "permission denied"
            ErrorKind.ConnectionRefused => "connection refused"
            ErrorKind.ConnectionReset => "connection reset"
            ErrorKind.HostUnreachable => "host unreachable"
            ErrorKind.NetworkUnreachable => "network unreachable"
            ErrorKind.ConnectionAborted => "connection aborted"
            ErrorKind.NotConnected => "not connected"
            ErrorKind.AddressInUse => "address in use"
            ErrorKind.AddressNotAvailable => "address not available"
            ErrorKind.NetworkDown => "network down"
            ErrorKind.HostNotFound => "host not found"
            ErrorKind.TemporaryFailure => "temporary failure in name resolution"
            ErrorKind.BrokenPipe => "broken pipe"
            ErrorKind.AlreadyExists => "entity already exists"
            ErrorKind.WouldBlock => "operation would block"
            ErrorKind.NotADirectory => "not a directory"
            ErrorKind.IsADirectory => "is a directory"
            ErrorKind.DirectoryNotEmpty => "directory not empty"
            ErrorKind.ReadOnlyFilesystem => "read-only filesystem or storage medium"
            ErrorKind.FilesystemLoop => "filesystem loop or indirection limit (e.g. symlink loop)"
            ErrorKind.StaleNetworkFileHandle => "stale network file handle"
            ErrorKind.InvalidInput => "invalid input parameter"
            ErrorKind.InvalidData => "invalid data"
            ErrorKind.TimedOut => "timed out"
            ErrorKind.WriteZero => "write zero"
            ErrorKind.StorageFull => "no storage space"
            ErrorKind.NotSeekable => "seek on unseekable file"
            ErrorKind.QuotaExceeded => "quota exceeded"
            ErrorKind.FileTooLarge => "file too large"
            ErrorKind.ResourceBusy => "resource busy"
            ErrorKind.ExecutableFileBusy => "executable file busy"
            ErrorKind.Deadlock => "deadlock"
            ErrorKind.CrossesDevices => "cross-device link or rename"
            ErrorKind.TooManyLinks => "too many links"
            ErrorKind.InvalidFilename => "invalid filename"
            ErrorKind.ArgumentListTooLong => "argument list too long"
            ErrorKind.Interrupted => "operation interrupted"
            ErrorKind.Unsupported => "unsupported"
            ErrorKind.UnexpectedEof => "unexpected end of file"
            ErrorKind.OutOfMemory => "out of memory"
            ErrorKind.InProgress => "in progress"
            ErrorKind.Other => "other error"
            ErrorKind.Uncategorized => "uncategorized error"
        }
    }

    func name(self) -> &static string {
        match self {
            ErrorKind.NotFound => "NotFound"
            ErrorKind.PermissionDenied => "PermissionDenied"
            ErrorKind.ConnectionRefused => "ConnectionRefused"
            ErrorKind.ConnectionReset => "ConnectionReset"
            ErrorKind.HostUnreachable => "HostUnreachable"
            ErrorKind.NetworkUnreachable => "NetworkUnreachable"
            ErrorKind.ConnectionAborted => "ConnectionAborted"
            ErrorKind.NotConnected => "NotConnected"
            ErrorKind.AddressInUse => "AddressInUse"
            ErrorKind.AddressNotAvailable => "AddressNotAvailable"
            ErrorKind.NetworkDown => "NetworkDown"
            ErrorKind.HostNotFound => "HostNotFound"
            ErrorKind.TemporaryFailure => "TemporaryFailure"
            ErrorKind.BrokenPipe => "BrokenPipe"
            ErrorKind.AlreadyExists => "AlreadyExists"
            ErrorKind.WouldBlock => "WouldBlock"
            ErrorKind.NotADirectory => "NotADirectory"
            ErrorKind.IsADirectory => "IsADirectory"
            ErrorKind.DirectoryNotEmpty => "DirectoryNotEmpty"
            ErrorKind.ReadOnlyFilesystem => "ReadOnlyFilesystem"
            ErrorKind.FilesystemLoop => "FilesystemLoop"
            ErrorKind.StaleNetworkFileHandle => "StaleNetworkFileHandle"
            ErrorKind.InvalidInput => "InvalidInput"
            ErrorKind.InvalidData => "InvalidData"
            ErrorKind.TimedOut => "TimedOut"
            ErrorKind.WriteZero => "WriteZero"
            ErrorKind.StorageFull => "StorageFull"
            ErrorKind.NotSeekable => "NotSeekable"
            ErrorKind.QuotaExceeded => "QuotaExceeded"
            ErrorKind.FileTooLarge => "FileTooLarge"
            ErrorKind.ResourceBusy => "ResourceBusy"
            ErrorKind.ExecutableFileBusy => "ExecutableFileBusy"
            ErrorKind.Deadlock => "Deadlock"
            ErrorKind.CrossesDevices => "CrossesDevices"
            ErrorKind.TooManyLinks => "TooManyLinks"
            ErrorKind.InvalidFilename => "InvalidFilename"
            ErrorKind.ArgumentListTooLong => "ArgumentListTooLong"
            ErrorKind.Interrupted => "Interrupted"
            ErrorKind.Unsupported => "Unsupported"
            ErrorKind.UnexpectedEof => "UnexpectedEof"
            ErrorKind.OutOfMemory => "OutOfMemory"
            ErrorKind.InProgress => "InProgress"
            ErrorKind.Other => "Other"
            ErrorKind.Uncategorized => "Uncategorized"
        }
    }
}

implement Debug for ErrorKind {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr(self.name())?
    }
}

implement Display for ErrorKind {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr(self.asStr())?
    }
}

/// The kind a Win32 or Winsock error maps to, as in Rust's `decode_error_kind`.
@cfg(target_os = "windows")
func decodeErrorKind(code: int32) -> ErrorKind {
    match code {
        5 => ErrorKind.PermissionDenied // ERROR_ACCESS_DENIED
        80 | 183 => ErrorKind.AlreadyExists // ERROR_FILE_EXISTS, ERROR_ALREADY_EXISTS
        109 | 232 => ErrorKind.BrokenPipe // ERROR_BROKEN_PIPE, ERROR_NO_DATA
        2 | 3 => ErrorKind.NotFound // ERROR_FILE_NOT_FOUND, ERROR_PATH_NOT_FOUND
        123 | 161 | 206 => ErrorKind.InvalidFilename // ERROR_INVALID_NAME, ERROR_BAD_PATHNAME, ERROR_FILENAME_EXCED_RANGE
        87 => ErrorKind.InvalidInput // ERROR_INVALID_PARAMETER
        8 | 14 => ErrorKind.OutOfMemory // ERROR_NOT_ENOUGH_MEMORY, ERROR_OUTOFMEMORY
        121 | 258 | 995 | 1053 | 1121 | 1170 | 1460 | 5910 => ErrorKind.TimedOut
        120 => ErrorKind.Unsupported // ERROR_CALL_NOT_IMPLEMENTED
        1232 => ErrorKind.HostUnreachable // ERROR_HOST_UNREACHABLE
        1231 => ErrorKind.NetworkUnreachable // ERROR_NETWORK_UNREACHABLE
        267 => ErrorKind.NotADirectory // ERROR_DIRECTORY
        336 => ErrorKind.IsADirectory // ERROR_DIRECTORY_NOT_SUPPORTED
        145 => ErrorKind.DirectoryNotEmpty // ERROR_DIR_NOT_EMPTY
        19 => ErrorKind.ReadOnlyFilesystem // ERROR_WRITE_PROTECT
        33 => ErrorKind.WouldBlock // ERROR_LOCK_VIOLATION
        39 | 112 => ErrorKind.StorageFull // ERROR_HANDLE_DISK_FULL, ERROR_DISK_FULL
        132 => ErrorKind.NotSeekable // ERROR_SEEK_ON_DEVICE
        1295 => ErrorKind.QuotaExceeded // ERROR_DISK_QUOTA_EXCEEDED
        223 => ErrorKind.FileTooLarge // ERROR_FILE_TOO_LARGE
        170 => ErrorKind.ResourceBusy // ERROR_BUSY
        1131 => ErrorKind.Deadlock // ERROR_POSSIBLE_DEADLOCK
        17 => ErrorKind.CrossesDevices // ERROR_NOT_SAME_DEVICE
        1142 => ErrorKind.TooManyLinks // ERROR_TOO_MANY_LINKS
        1921 => ErrorKind.FilesystemLoop // ERROR_CANT_RESOLVE_FILENAME
        10004 => ErrorKind.Interrupted // WSAEINTR
        10013 => ErrorKind.PermissionDenied // WSAEACCES
        10022 => ErrorKind.InvalidInput // WSAEINVAL
        10035 => ErrorKind.WouldBlock // WSAEWOULDBLOCK
        10036 => ErrorKind.InProgress // WSAEINPROGRESS
        10048 => ErrorKind.AddressInUse // WSAEADDRINUSE
        10049 => ErrorKind.AddressNotAvailable // WSAEADDRNOTAVAIL
        10050 => ErrorKind.NetworkDown // WSAENETDOWN
        10051 => ErrorKind.NetworkUnreachable // WSAENETUNREACH
        10053 => ErrorKind.ConnectionAborted // WSAECONNABORTED
        10054 => ErrorKind.ConnectionReset // WSAECONNRESET
        10057 => ErrorKind.NotConnected // WSAENOTCONN
        10060 => ErrorKind.TimedOut // WSAETIMEDOUT
        10061 => ErrorKind.ConnectionRefused // WSAECONNREFUSED
        10065 => ErrorKind.HostUnreachable // WSAEHOSTUNREACH
        10069 => ErrorKind.QuotaExceeded // WSAEDQUOT
        _ => ErrorKind.Uncategorized
    }
}

/// The kind an `errno` value maps to, as in Rust's `decode_error_kind`.
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
func decodeErrorKind(code: int32) -> ErrorKind {
    match code {
        7 => ErrorKind.ArgumentListTooLong // E2BIG
        48 => ErrorKind.AddressInUse // EADDRINUSE
        49 => ErrorKind.AddressNotAvailable // EADDRNOTAVAIL
        16 => ErrorKind.ResourceBusy // EBUSY
        53 => ErrorKind.ConnectionAborted // ECONNABORTED
        61 => ErrorKind.ConnectionRefused // ECONNREFUSED
        54 => ErrorKind.ConnectionReset // ECONNRESET
        11 => ErrorKind.Deadlock // EDEADLK
        69 => ErrorKind.QuotaExceeded // EDQUOT
        17 => ErrorKind.AlreadyExists // EEXIST
        27 => ErrorKind.FileTooLarge // EFBIG
        65 => ErrorKind.HostUnreachable // EHOSTUNREACH
        4 => ErrorKind.Interrupted // EINTR
        22 => ErrorKind.InvalidInput // EINVAL
        21 => ErrorKind.IsADirectory // EISDIR
        62 => ErrorKind.FilesystemLoop // ELOOP
        2 => ErrorKind.NotFound // ENOENT
        12 => ErrorKind.OutOfMemory // ENOMEM
        28 => ErrorKind.StorageFull // ENOSPC
        78 => ErrorKind.Unsupported // ENOSYS
        31 => ErrorKind.TooManyLinks // EMLINK
        63 => ErrorKind.InvalidFilename // ENAMETOOLONG
        50 => ErrorKind.NetworkDown // ENETDOWN
        51 => ErrorKind.NetworkUnreachable // ENETUNREACH
        57 => ErrorKind.NotConnected // ENOTCONN
        20 => ErrorKind.NotADirectory // ENOTDIR
        66 => ErrorKind.DirectoryNotEmpty // ENOTEMPTY
        32 => ErrorKind.BrokenPipe // EPIPE
        30 => ErrorKind.ReadOnlyFilesystem // EROFS
        29 => ErrorKind.NotSeekable // ESPIPE
        70 => ErrorKind.StaleNetworkFileHandle // ESTALE
        60 => ErrorKind.TimedOut // ETIMEDOUT
        26 => ErrorKind.ExecutableFileBusy // ETXTBSY
        18 => ErrorKind.CrossesDevices // EXDEV
        36 => ErrorKind.InProgress // EINPROGRESS
        13 => ErrorKind.PermissionDenied // EACCES
        1 => ErrorKind.PermissionDenied // EPERM
        35 => ErrorKind.WouldBlock // EAGAIN
        _ => ErrorKind.Uncategorized
    }
}

/// The kind an `errno` value maps to, as in Rust's `decode_error_kind`.
@cfg(any(target_os = "linux", target_os = "android"))
func decodeErrorKind(code: int32) -> ErrorKind {
    match code {
        7 => ErrorKind.ArgumentListTooLong // E2BIG
        98 => ErrorKind.AddressInUse // EADDRINUSE
        99 => ErrorKind.AddressNotAvailable // EADDRNOTAVAIL
        16 => ErrorKind.ResourceBusy // EBUSY
        103 => ErrorKind.ConnectionAborted // ECONNABORTED
        111 => ErrorKind.ConnectionRefused // ECONNREFUSED
        104 => ErrorKind.ConnectionReset // ECONNRESET
        35 => ErrorKind.Deadlock // EDEADLK
        122 => ErrorKind.QuotaExceeded // EDQUOT
        17 => ErrorKind.AlreadyExists // EEXIST
        27 => ErrorKind.FileTooLarge // EFBIG
        113 => ErrorKind.HostUnreachable // EHOSTUNREACH
        4 => ErrorKind.Interrupted // EINTR
        22 => ErrorKind.InvalidInput // EINVAL
        21 => ErrorKind.IsADirectory // EISDIR
        40 => ErrorKind.FilesystemLoop // ELOOP
        2 => ErrorKind.NotFound // ENOENT
        12 => ErrorKind.OutOfMemory // ENOMEM
        28 => ErrorKind.StorageFull // ENOSPC
        38 => ErrorKind.Unsupported // ENOSYS
        31 => ErrorKind.TooManyLinks // EMLINK
        36 => ErrorKind.InvalidFilename // ENAMETOOLONG
        100 => ErrorKind.NetworkDown // ENETDOWN
        101 => ErrorKind.NetworkUnreachable // ENETUNREACH
        107 => ErrorKind.NotConnected // ENOTCONN
        20 => ErrorKind.NotADirectory // ENOTDIR
        39 => ErrorKind.DirectoryNotEmpty // ENOTEMPTY
        32 => ErrorKind.BrokenPipe // EPIPE
        30 => ErrorKind.ReadOnlyFilesystem // EROFS
        29 => ErrorKind.NotSeekable // ESPIPE
        116 => ErrorKind.StaleNetworkFileHandle // ESTALE
        110 => ErrorKind.TimedOut // ETIMEDOUT
        26 => ErrorKind.ExecutableFileBusy // ETXTBSY
        18 => ErrorKind.CrossesDevices // EXDEV
        115 => ErrorKind.InProgress // EINPROGRESS
        13 => ErrorKind.PermissionDenied // EACCES
        1 => ErrorKind.PermissionDenied // EPERM
        11 => ErrorKind.WouldBlock // EAGAIN
        _ => ErrorKind.Uncategorized
    }
}

enum Repr {
    /// An `errno` value; the kind and message are worked out when asked for.
    Os(int32)
    /// A kind with no further detail.
    Simple(ErrorKind)
    /// A kind with a fixed message, made without allocating.
    SimpleMessage(ErrorKind, &static string)
    /// A kind with an owned message.
    Custom(ErrorKind, string)
    /// A kind wrapping another error, which prints as this one.
    Wrapped(ErrorKind, Box<dyn CoreError + Send + Sync>)
}

/// The error type for I/O operations (Rust's `std::io::Error`).
///
/// It holds an OS error code, a bare `ErrorKind`, a kind with a message, or a
/// kind wrapping another error (`Error.wrap`), which it prints as and which
/// `getRef` returns.
/// `Display` prints the OS's own text for OS errors, such as
/// `No such file or directory (os error 2)`, and `Debug` prints Rust's forms:
/// `Os { code: 2, kind: NotFound, message: "No such file or directory" }`,
/// `Kind(NotFound)`, or `Custom { kind: Other, error: "..." }`.
public struct Error {
    repr: Repr
}

/// A specialized `Result` type for I/O operations.
public type Result<T> = CoreResult<T, Error>

implement Error {
    /// Creates an error of `kind` carrying `message`.
    public func new(kind: ErrorKind, message: &string) -> Error {
        Error { repr: Repr.Custom(kind, String.from(message)) }
    }

    /// Creates an error of `kind` wrapping `error`: it prints as `error`,
    /// and `getRef`, `intoInner` and downcasting get `error` back (Rust's
    /// `io::Error::new` with an error value).
    public func wrap<E: CoreError + Send + Sync + static>(kind: ErrorKind, error: E) -> Error {
        let inner: Box<dyn CoreError + Send + Sync> = Box.new(error)
        Error { repr: Repr.Wrapped(kind, inner) }
    }

    /// The error this one wraps, if it was made by `wrap`.
    public func getRef(&self) -> Option<&dyn CoreError> {
        match &self.repr {
            Repr.Wrapped(_, inner) => {
                let error: &dyn CoreError = &**inner
                Option.Some(error)
            }
            _ => Option.None
        }
    }

    /// The error this one wraps, if it was made by `wrap`, taking it out.
    public func intoInner(self) -> Option<Box<dyn CoreError + Send + Sync>> {
        match self.repr {
            Repr.Wrapped(_, inner) => Option.Some(inner)
            _ => Option.None
        }
    }

    /// Creates an error of kind `Other` carrying `message`.
    public func other(message: &string) -> Error {
        Error.new(ErrorKind.Other, message)
    }

    /// Creates an error of `kind` with a fixed message, without allocating.
    public func fromStatic(kind: ErrorKind, message: &static string) -> Error {
        Error { repr: Repr.SimpleMessage(kind, message) }
    }

    /// Creates an error from a bare `ErrorKind`; it prints as the kind's description.
    public func fromKind(kind: ErrorKind) -> Error {
        Error { repr: Repr.Simple(kind) }
    }

    /// Creates an error from a raw operating system error code (`errno`).
    public func fromRawOsError(code: int32) -> Error {
        Error { repr: Repr.Os(code) }
    }

    /// Returns the last OS error on the current thread (`errno`).
    public func lastOsError() -> Error {
        Error.fromRawOsError(lastErrno())
    }

    /// Returns the general category of this error.
    public func kind(&self) -> ErrorKind {
        match &self.repr {
            Repr.Os(code) => decodeErrorKind(*code)
            Repr.Simple(kind) => *kind
            Repr.SimpleMessage(kind, _) => *kind
            Repr.Custom(kind, _) => *kind
            Repr.Wrapped(kind, _) => *kind
        }
    }

    /// Returns the OS error code that caused this error, if any.
    public func rawOsError(&self) -> Option<int32> {
        match &self.repr {
            Repr.Os(code) => Option.Some(*code)
            _ => Option.None
        }
    }
}

implement From<ErrorKind> for Error {
    func from(kind: ErrorKind) -> Error {
        Error.fromKind(kind)
    }
}

implement Clone for Error {
    func clone(&self) -> Error {
        let repr = match &self.repr {
            Repr.Os(code) => Repr.Os(*code)
            Repr.Simple(kind) => Repr.Simple(*kind)
            Repr.SimpleMessage(kind, message) => Repr.SimpleMessage(*kind, *message)
            Repr.Custom(kind, message) => Repr.Custom(*kind, message.clone())
            // A wrapped error can't be cloned: the clone keeps its kind and
            // message.
            Repr.Wrapped(kind, inner) => Repr.Custom(*kind, inner.toString())
        }
        Error { repr }
    }
}

implement Display for Error {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match &self.repr {
            Repr.Os(code) => {
                let detail = osErrorString(*code)
                f.writeStr(detail.asStr())?;
                f.writeStr(" (os error ")?;
                Display.fmt(code, f)?;
                f.writeChar(')')?
            }
            Repr.Simple(kind) => f.writeStr(kind.asStr())?
            Repr.SimpleMessage(_, message) => f.writeStr(*message)?
            Repr.Custom(_, message) => f.writeStr(message.asStr())?
            Repr.Wrapped(_, inner) => Display.fmt(&**inner, f)?
        }
    }
}

implement Debug for Error {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match &self.repr {
            Repr.Os(code) => {
                let kind = decodeErrorKind(*code)
                let message = osErrorString(*code)
                f.debugStruct("Os").field("code", code).field("kind", &kind).field("message", &message).finish()?
            }
            Repr.Simple(kind) => f.debugTuple("Kind").field(kind).finish()?
            Repr.SimpleMessage(kind, message) => f.debugStruct("Error").field("kind", kind).field("message", message).finish()?
            Repr.Custom(kind, message) => f.debugStruct("Custom").field("kind", kind).field("error", message).finish()?
            Repr.Wrapped(kind, inner) => f.debugStruct("Custom").field("kind", kind).field("error", inner).finish()?
        }
    }
}

implement CoreError for Error {
    /// A wrapped error's own source: this error prints as the wrapped one,
    /// so the chain goes on from there (as Rust's `io::Error` does).
    func source(&self) -> Option<&dyn CoreError> {
        match &self.repr {
            Repr.Wrapped(_, inner) => inner.source()
            _ => Option.None
        }
    }
}
