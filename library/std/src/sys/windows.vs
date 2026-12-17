// The Windows layer under `std`: the Win32 functions `std` calls, the types
// and constants they take, and conversions between UTF-8 and the UTF-16
// Windows uses for text.
//
// Everything here is `internal`: other `std` packages use it, programs
// don't. Functions come from the DLLs every Windows 10 and later system
// has (`kernel32`, `kernelbase`, `ucrtbase`, `ws2_32`, `bcryptprimitives`),
// so a Windows program links against nothing else.

package sys

@cfg(target_os = "windows")
import { Option } from "core/option"
@cfg(target_os = "windows")
import { FnMut } from "core/ops"
@cfg(target_os = "windows")
import { fromRawParts } from "core/slice"
@cfg(target_os = "windows")
import { nullMut } from "core/ptr"
@cfg(target_os = "windows")
import { Vec } from "alloc/vec"
@cfg(target_os = "windows")
import { String } from "alloc/string"
@cfg(target_os = "windows")
import { AtomicUint, Ordering } from "core/sync/atomic"

@cfg(target_os = "windows")
internal type Handle = int
@cfg(target_os = "windows")
internal type Bool = c_int

@cfg(target_os = "windows")
internal const INVALID_HANDLE_VALUE: Handle = -1
@cfg(target_os = "windows")
internal const INFINITE: uint32 = 0xFFFF_FFFF
@cfg(target_os = "windows")
internal const STD_INPUT_HANDLE: uint32 = 0xFFFF_FFF6   // -10
@cfg(target_os = "windows")
internal const STD_OUTPUT_HANDLE: uint32 = 0xFFFF_FFF5  // -11
@cfg(target_os = "windows")
internal const STD_ERROR_HANDLE: uint32 = 0xFFFF_FFF4   // -12

// Win32 error codes `std` checks for.
@cfg(target_os = "windows")
internal const ERROR_FILE_NOT_FOUND: uint32 = 2
@cfg(target_os = "windows")
internal const ERROR_ACCESS_DENIED: uint32 = 5
@cfg(target_os = "windows")
internal const ERROR_INVALID_HANDLE: uint32 = 6
@cfg(target_os = "windows")
internal const ERROR_NO_MORE_FILES: uint32 = 18
@cfg(target_os = "windows")
internal const ERROR_HANDLE_EOF: uint32 = 38
@cfg(target_os = "windows")
internal const ERROR_BROKEN_PIPE: uint32 = 109
@cfg(target_os = "windows")
internal const ERROR_INSUFFICIENT_BUFFER: uint32 = 122
@cfg(target_os = "windows")
internal const ERROR_ALREADY_EXISTS: uint32 = 183
@cfg(target_os = "windows")
internal const ERROR_ENVVAR_NOT_FOUND: uint32 = 203
@cfg(target_os = "windows")
internal const ERROR_NO_DATA: uint32 = 232
@cfg(target_os = "windows")
internal const ERROR_OPERATION_ABORTED: uint32 = 995
@cfg(target_os = "windows")
internal const ERROR_IO_PENDING: uint32 = 997
@cfg(target_os = "windows")
internal const ERROR_TIMEOUT: uint32 = 1460
@cfg(target_os = "windows")
internal const WAIT_OBJECT_0: uint32 = 0
@cfg(target_os = "windows")
internal const WAIT_TIMEOUT: uint32 = 258

@cfg(target_os = "windows")
unsafe extern "C" {
    // Errors
    internal func GetLastError() -> uint32
    internal func SetLastError(code: uint32)
    internal func FormatMessageW(flags: uint32, source: *const uint8, messageId: uint32, languageId: uint32, buffer: *mut uint16, size: uint32, args: *const uint8) -> uint32

    // The process
    internal func ExitProcess(code: uint32) -> never
    internal func GetCommandLineW() -> *const uint16
    internal func GetCurrentProcess() -> Handle
    internal func GetCurrentProcessId() -> uint32
    internal func GetModuleFileNameW(module: Handle, buf: *mut uint16, size: uint32) -> uint32
    internal func CreateProcessW(app: *const uint16, cmdline: *mut uint16, procAttrs: *const uint8, threadAttrs: *const uint8, inherit: Bool, flags: uint32, env: *const uint8, cwd: *const uint16, startup: *const uint8, info: *mut uint8) -> Bool
    internal func GetExitCodeProcess(process: Handle, code: *mut uint32) -> Bool
    internal func TerminateProcess(process: Handle, code: uint32) -> Bool
    internal func CreatePipe(read: *mut Handle, write: *mut Handle, attrs: *const uint8, size: uint32) -> Bool

    // Handles and the console
    internal func GetStdHandle(which: uint32) -> Handle
    internal func CloseHandle(h: Handle) -> Bool
    internal func GetFileType(h: Handle) -> uint32
    internal func WriteFile(h: Handle, buf: *const uint8, len: uint32, written: *mut uint32, overlapped: *mut uint8) -> Bool
    internal func ReadFile(h: Handle, buf: *mut uint8, len: uint32, read: *mut uint32, overlapped: *mut uint8) -> Bool
    internal func CreateFileMappingW(
        file: Handle,
        attrs: *const uint8,
        protect: uint32,
        maxSizeHigh: uint32,
        maxSizeLow: uint32,
        name: *const uint16,
    ) -> Handle
    internal func MapViewOfFile(
        mapping: Handle,
        access: uint32,
        offsetHigh: uint32,
        offsetLow: uint32,
        bytesToMap: uint,
    ) -> *mut uint8
    internal func UnmapViewOfFile(baseAddr: *const uint8) -> Bool
    internal func GetConsoleMode(h: Handle, mode: *mut uint32) -> Bool
    internal func SetConsoleCtrlHandler(handler: unsafe extern "C" func(uint32) -> c_int, add: Bool) -> Bool
    internal func WriteConsoleW(h: Handle, buf: *const uint16, len: uint32, written: *mut uint32, reserved: *mut uint8) -> Bool
    internal func ReadConsoleW(h: Handle, buf: *mut uint16, len: uint32, read: *mut uint32, control: *mut uint8) -> Bool

    // Locks and condition variables (slim reader/writer locks: pointer-sized, zero is unlocked)
    internal func AcquireSRWLockExclusive(lock: *mut uint8)
    internal func ReleaseSRWLockExclusive(lock: *mut uint8)
    internal func TryAcquireSRWLockExclusive(lock: *mut uint8) -> uint8
    internal func AcquireSRWLockShared(lock: *mut uint8)
    internal func ReleaseSRWLockShared(lock: *mut uint8)
    internal func TryAcquireSRWLockShared(lock: *mut uint8) -> uint8
    internal func SleepConditionVariableSRW(cond: *mut uint8, lock: *mut uint8, ms: uint32, flags: uint32) -> Bool
    internal func WakeConditionVariable(cond: *mut uint8)
    internal func WakeAllConditionVariable(cond: *mut uint8)

    // Waiting on an address (futex), from kernelbase
    internal func WaitOnAddress(address: *const uint8, compare: *const uint8, size: uint, ms: uint32) -> Bool
    internal func WakeByAddressSingle(address: *const uint8)
    internal func WakeByAddressAll(address: *const uint8)

    // Threads
    internal func CreateThread(attrs: *const uint8, stackSize: uint, start: unsafe extern "C" func(*mut uint8) -> uint32, param: *mut uint8, flags: uint32, threadId: *mut uint32) -> Handle
    internal func WaitForSingleObject(h: Handle, ms: uint32) -> uint32
    internal func SwitchToThread() -> Bool
    internal func Sleep(ms: uint32)
    internal func GetCurrentThread() -> Handle
    internal func GetCurrentThreadId() -> uint32
    internal func SetThreadDescription(thread: Handle, name: *const uint16) -> int32
    internal func GetActiveProcessorCount(group: uint16) -> uint32

    // Fiber-local storage: per-thread slots with a destructor run at thread exit
    internal func FlsAlloc(callback: unsafe extern "C" func(*mut uint8)) -> uint32
    internal func FlsSetValue(index: uint32, value: *mut uint8) -> Bool
    internal func FlsGetValue(index: uint32) -> *mut uint8

    // Time
    internal func QueryPerformanceCounter(count: *mut int64) -> Bool
    internal func QueryPerformanceFrequency(freq: *mut int64) -> Bool
    internal func GetSystemTimePreciseAsFileTime(time: *mut uint64)
    internal func CreateWaitableTimerExW(attrs: *const uint8, name: *const uint16, flags: uint32, access: uint32) -> Handle
    internal func SetWaitableTimer(timer: Handle, due: *const int64, period: int32, completion: *const uint8, arg: *const uint8, resume: Bool) -> Bool

    // The environment
    internal func GetEnvironmentVariableW(name: *const uint16, buf: *mut uint16, size: uint32) -> uint32
    internal func SetEnvironmentVariableW(name: *const uint16, value: *const uint16) -> Bool
    internal func GetEnvironmentStringsW() -> *mut uint16
    internal func FreeEnvironmentStringsW(block: *mut uint16) -> Bool
    internal func GetCurrentDirectoryW(size: uint32, buf: *mut uint16) -> uint32
    internal func SetCurrentDirectoryW(path: *const uint16) -> Bool
    internal func GetTempPathW(size: uint32, buf: *mut uint16) -> uint32

    // Files
    internal func GetFileAttributesW(path: *const uint16) -> uint32
    internal func CreateFileW(path: *const uint16, access: uint32, share: uint32, security: *const uint8, disposition: uint32, flags: uint32, template: Handle) -> Handle
    internal func FlushFileBuffers(h: Handle) -> Bool
    internal func SetFilePointerEx(h: Handle, distance: int64, newPos: *mut int64, method: uint32) -> Bool
    internal func SetFileInformationByHandle(h: Handle, infoClass: c_int, info: *const uint8, size: uint32) -> Bool
    internal func GetFileInformationByHandle(h: Handle, info: *mut uint8) -> Bool
    internal func CreateDirectoryW(path: *const uint16, security: *const uint8) -> Bool
    internal func DeleteFileW(path: *const uint16) -> Bool
    internal func RemoveDirectoryW(path: *const uint16) -> Bool
    internal func MoveFileExW(from: *const uint16, to: *const uint16, flags: uint32) -> Bool
    internal func CreateSymbolicLinkW(link: *const uint16, target: *const uint16, flags: uint32) -> uint8
    internal func DeviceIoControl(h: Handle, code: uint32, inBuf: *const uint8, inSize: uint32, outBuf: *mut uint8, outSize: uint32, returned: *mut uint32, overlapped: *const uint8) -> Bool
    internal func GetFinalPathNameByHandleW(h: Handle, buf: *mut uint16, size: uint32, flags: uint32) -> uint32
    internal func FindFirstFileW(pattern: *const uint16, data: *mut uint8) -> Handle
    internal func FindNextFileW(h: Handle, data: *mut uint8) -> Bool
    internal func FindClose(h: Handle) -> Bool
    internal func LockFileEx(h: Handle, flags: uint32, reserved: uint32, nLow: uint32, nHigh: uint32, overlapped: *mut uint8) -> Bool
    internal func UnlockFileEx(h: Handle, reserved: uint32, nLow: uint32, nHigh: uint32, overlapped: *mut uint8) -> Bool

    // Winsock (ws2_32)
    internal func WSAStartup(version: uint16, data: *mut uint8) -> c_int
    internal func socket(af: c_int, kind: c_int, protocol: c_int) -> uint64
    internal func closesocket(s: uint64) -> c_int
    internal func bind(s: uint64, addr: *const uint8, len: c_int) -> c_int
    internal func connect(s: uint64, addr: *const uint8, len: c_int) -> c_int
    internal func getsockname(s: uint64, addr: *mut uint8, len: *mut c_int) -> c_int
    internal func ioctlsocket(s: uint64, cmd: int32, arg: *mut uint32) -> c_int
    internal func send(s: uint64, buf: *const uint8, len: c_int, flags: c_int) -> c_int
    internal func recv(s: uint64, buf: *mut uint8, len: c_int, flags: c_int) -> c_int
    internal func WSAPoll(fds: *mut uint8, n: uint32, timeoutMs: c_int) -> c_int
    internal func listen(s: uint64, backlog: c_int) -> c_int
    internal func accept(s: uint64, addr: *mut uint8, len: *mut c_int) -> uint64
    internal func sendto(s: uint64, buf: *const uint8, len: c_int, flags: c_int, addr: *const uint8, alen: c_int) -> c_int
    internal func recvfrom(s: uint64, buf: *mut uint8, len: c_int, flags: c_int, addr: *mut uint8, alen: *mut c_int) -> c_int
    internal func shutdown(s: uint64, how: c_int) -> c_int
    internal func getpeername(s: uint64, addr: *mut uint8, len: *mut c_int) -> c_int
    internal func setsockopt(s: uint64, level: c_int, name: c_int, value: *const uint8, len: c_int) -> c_int
    internal func getsockopt(s: uint64, level: c_int, name: c_int, value: *mut uint8, len: *mut c_int) -> c_int
    internal func gethostname(name: *mut uint8, len: c_int) -> c_int
    internal func WSASend(s: uint64, bufs: *const uint8, count: uint32, sent: *mut uint32, flags: uint32, overlapped: *const uint8, completion: *const uint8) -> c_int
    internal func WSADuplicateSocketW(s: uint64, pid: uint32, info: *mut uint8) -> c_int
    internal func WSASocketW(af: c_int, kind: c_int, protocol: c_int, info: *const uint8, group: uint32, flags: uint32) -> uint64
    internal func SetHandleInformation(h: Handle, mask: uint32, flags: uint32) -> Bool

    // Random bytes, from bcryptprimitives: never fails
    internal func ProcessPrng(buf: *mut uint8, len: uint) -> Bool
}

/// The calling thread's last Win32 error.
@cfg(target_os = "windows")
internal func lastError() -> int32 {
    unsafe { GetLastError() as int32 }
}

/// `s` as UTF-16, NUL-terminated, for a Win32 `LPCWSTR`.
@cfg(target_os = "windows")
internal func toWide(s: &string) -> Vec<uint16> {
    var out: Vec<uint16> = Vec.withCapacity(s.len() + 1)
    for unit in s.encodeUtf16() {
        out.push(unit)
    }
    out.push(0)
    out
}

/// UTF-16 as UTF-8, with lone surrogates replaced (`U+FFFD`).
@cfg(target_os = "windows")
internal func fromWide(units: &[uint16]) -> string {
    String.fromUtf16Lossy(units)
}

/// A NUL-terminated UTF-16 string as UTF-8.
@cfg(target_os = "windows")
internal unsafe func fromWidePtr(p: *const uint16) -> string {
    if p.isNull() {
        return String.new()
    }
    var n: uint = 0
    while unsafe { *p.add(n) } != 0 {
        n += 1
    }
    fromWide(unsafe { fromRawParts(p, n) })
}

/// Calls `f` with a buffer until it fits, as Win32 functions that return
/// the length they need do: `f(buf, size)` returns the length written
/// (without the NUL), the size needed if `size` was too small, or 0 on
/// failure (`None`).
@cfg(target_os = "windows")
internal func fillWide<F: FnMut(*mut uint16, uint32) -> uint32>(var f: F) -> Option<Vec<uint16>> {
    var size: uint32 = 260
    loop {
        var buf: Vec<uint16> = Vec.withCapacity(size as uint)
        buf.resize(size as uint, 0)
        unsafe { SetLastError(0) }
        let n = f(buf.asMutPtr(), size)
        if n == 0 && unsafe { GetLastError() } != 0 {
            return Option.None
        }
        if n < size {
            buf.truncate(n as uint)
            return Option.Some(buf)
        }
        size = n + 1
    }
}

/// `ms` for a Win32 timeout: whole milliseconds rounded up, below `INFINITE`.
@cfg(target_os = "windows")
internal func timeoutMs(nanos: uint128) -> uint32 {
    let ms = (nanos + 999_999) / 1_000_000
    if ms >= (INFINITE as uint128) { INFINITE - 1 } else { ms as uint32 }
}

/// Bytes of a UTF-8 character that the last `writeConsole` on this thread
/// cut off, kept for the next call.
@cfg(target_os = "windows")
@threadLocal
static var CONSOLE_PENDING: [uint8; 4] = [0; 4]
@cfg(target_os = "windows")
@threadLocal
static var CONSOLE_PENDING_LEN: uint = 0

/// Writes UTF-8 `bytes` to the console `h` as UTF-16. A character split at
/// the end waits for the rest in the next call; invalid bytes print as
/// `U+FFFD`.
@cfg(target_os = "windows")
internal func writeConsole(h: Handle, bytes: &[uint8]) -> bool {
    var all: Vec<uint8> = Vec.withCapacity(bytes.len() + 4)
    let pending = unsafe { CONSOLE_PENDING_LEN }
    var i: uint = 0
    while i < pending {
        all.push(unsafe { CONSOLE_PENDING[i] })
        i += 1
    }
    all.extendFromSlice(bytes)
    // Hold back an incomplete character at the end.
    var keep: uint = 0
    var back: uint = 1
    while back <= 3 && back <= all.len() {
        let b = all[all.len() - back]
        if b & 0xC0 == 0x80 {
            back += 1
            continue
        }
        let need: uint = if b >= 0xF0 { 4 } else if b >= 0xE0 { 3 } else if b >= 0xC0 { 2 } else { 1 }
        if need > back {
            keep = back
        }
        break
    }
    let cut = all.len() - keep
    i = 0
    while i < keep {
        unsafe { CONSOLE_PENDING[i] = all[cut + i] }
        i += 1
    }
    unsafe { CONSOLE_PENDING_LEN = keep }
    let text = String.fromUtf8Lossy(&all[..cut])
    var wide: Vec<uint16> = Vec.withCapacity(cut)
    for unit in text.encodeUtf16() {
        wide.push(unit)
    }
    var p = wide.asPtr()
    var left = wide.len()
    while left > 0 {
        let chunk: uint32 = if left > 8192 { 8192 } else { left as uint32 }
        var written: uint32 = 0
        if unsafe { WriteConsoleW(h, p, chunk, &mut written as *mut uint32, nullMut<uint8>()) } == 0 {
            return false
        }
        p = unsafe { p.add(written as uint) }
        left -= written as uint
    }
    true
}

/// The handle behind a `std` file descriptor: the standard streams for 0,
/// 1 and 2, otherwise the handle itself.
@cfg(target_os = "windows")
internal func fdHandle(fd: c_int) -> Handle {
    match fd {
        0 => unsafe { GetStdHandle(STD_INPUT_HANDLE) }
        1 => unsafe { GetStdHandle(STD_OUTPUT_HANDLE) }
        2 => unsafe { GetStdHandle(STD_ERROR_HANDLE) }
        _ => fd as Handle
    }
}

/// Whether `h` is a console (not a file or pipe).
@cfg(target_os = "windows")
internal func isConsole(h: Handle) -> bool {
    var mode: uint32 = 0
    h != 0 && h != INVALID_HANDLE_VALUE && unsafe { GetConsoleMode(h, &mut mode as *mut uint32) } != 0
}

/// UTF-8 read from the console but not yet returned, because the caller's
/// buffer was full.
@cfg(target_os = "windows")
@threadLocal
static var CONSOLE_READ_BUF: [uint8; 4096] = [0; 4096]
@cfg(target_os = "windows")
@threadLocal
static var CONSOLE_READ_POS: uint = 0
@cfg(target_os = "windows")
@threadLocal
static var CONSOLE_READ_LEN: uint = 0

/// Reads from the console `h` as UTF-16 and returns up to `count` bytes of
/// it as UTF-8. Ctrl+Z at the start of a line is the end, as in `cmd`.
@cfg(target_os = "windows")
internal unsafe func readConsole(h: Handle, buf: *mut uint8, count: uint) -> int {
    if unsafe { CONSOLE_READ_POS == CONSOLE_READ_LEN } {
        var wide: [uint16; 1024] = [0; 1024]
        var got: uint32 = 0
        if unsafe { ReadConsoleW(h, wide.asMutPtr(), 1024, &mut got as *mut uint32, nullMut<uint8>()) } == 0 {
            return -1
        }
        if got == 0 || wide[0] == 0x1A {
            return 0
        }
        // A high surrogate at the end waits for its pair.
        if wide[(got - 1) as uint] >= 0xD800 && wide[(got - 1) as uint] < 0xDC00 {
            var more: uint32 = 0
            if unsafe { ReadConsoleW(h, wide.asMutPtr().add(got as uint), 1, &mut more as *mut uint32, nullMut<uint8>()) } != 0 {
                got += more
            }
        }
        let text = fromWide(unsafe { fromRawParts(wide.asPtr(), got as uint) })
        let bytes = text.asBytes()
        var i: uint = 0
        while i < bytes.len() && i < 4096 {
            unsafe { CONSOLE_READ_BUF[i] = bytes[i] }
            i += 1
        }
        unsafe {
            CONSOLE_READ_POS = 0
            CONSOLE_READ_LEN = i
        }
    }
    var n: uint = 0
    while n < count && unsafe { CONSOLE_READ_POS < CONSOLE_READ_LEN } {
        unsafe {
            *buf.add(n) = CONSOLE_READ_BUF[CONSOLE_READ_POS]
            CONSOLE_READ_POS += 1
        }
        n += 1
    }
    n as int
}

@cfg(target_os = "windows")
internal const INVALID_SOCKET: uint64 = 0xFFFF_FFFF_FFFF_FFFF
/// `FIONBIO`: makes a socket non-blocking (or blocking).
@cfg(target_os = "windows")
internal const FIONBIO: int32 = -2147195266 // 0x8004667E

@cfg(target_os = "windows")
static WSA_STATE: AtomicUint = AtomicUint.new(0)

/// Starts Winsock 2.2 once, before the first socket.
@cfg(target_os = "windows")
internal func wsaInit() {
    if WSA_STATE.load(Ordering.Acquire) == 2 {
        return
    }
    if WSA_STATE.compareExchange(0, 1, Ordering.AcqRel, Ordering.Acquire).isOk() {
        var data: [uint8; 512] = [0; 512]
        let _ = unsafe { WSAStartup(0x0202, data.asMutPtr()) }
        WSA_STATE.store(2, Ordering.Release)
    } else {
        while WSA_STATE.load(Ordering.Acquire) != 2 {
            let _ = unsafe { SwitchToThread() }
        }
    }
}
