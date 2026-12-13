/// OS signal handling (`std/signal`), in both async and blocking forms.
package signal

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { Result as CoreResult } from "core/result"
import { AtomicInt32, Ordering } from "core/sync/atomic"
import { Error, ErrorKind, Result } from "std/io"
import { Readiness, Interest } from "std/task"
@cfg(target_os = "windows")
import { AtomicBool } from "core/sync/atomic"
@cfg(target_os = "windows")
import "std/sys"

const SIGHUP: c_int = 1
const SIGINT: c_int = 2
const SIGQUIT: c_int = 3
const SIGTERM: c_int = 15

@cfg(not(any(target_os = "linux", target_os = "android")))
const SIGUSR1: c_int = 30
@cfg(not(any(target_os = "linux", target_os = "android")))
const SIGUSR2: c_int = 31

@cfg(any(target_os = "linux", target_os = "android"))
const SIGUSR1: c_int = 10
@cfg(any(target_os = "linux", target_os = "android"))
const SIGUSR2: c_int = 12

const F_GETFD: c_int = 1
const F_SETFD: c_int = 2
const FD_CLOEXEC: c_int = 1
const F_GETFL: c_int = 3
const F_SETFL: c_int = 4

@cfg(not(any(target_os = "linux", target_os = "android")))
const O_NONBLOCK: c_int = 0x0004
@cfg(any(target_os = "linux", target_os = "android"))
const O_NONBLOCK: c_int = 0x0800

@cfg(not(target_os = "windows"))
const POLLIN: int16 = 1

@cfg(not(target_os = "windows"))
@repr(C)
struct PollFd {
    fd: c_int
    events: int16
    revents: int16
}

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    @linkName("signal")
    func cSignal(sig: c_int, handler: unsafe extern "C" func(c_int)) -> uint
    @linkName("pipe")
    func cPipe(fds: *mut c_int) -> c_int
    @linkName("fcntl")
    func cFcntl(fd: c_int, cmd: c_int, arg: c_int) -> c_int
    @linkName("read")
    func cRead(fd: c_int, buf: *mut uint8, count: uint) -> int
    @linkName("write")
    func cWrite(fd: c_int, buf: *const uint8, count: uint) -> int
    @linkName("close")
    func cClose(fd: c_int) -> c_int
    @linkName("poll")
    func cPoll(fds: *mut PollFd, nfds: uint, timeout: c_int) -> c_int
}

/// Process signals that can be awaited.
public enum Signal {
    /// `SIGINT` (Ctrl-C).
    Interrupt
    /// `SIGTERM` (graceful termination request).
    Terminate
    /// `SIGHUP` (hangup / reload).
    Hangup
    /// `SIGQUIT`.
    Quit
    /// `SIGUSR1`.
    User1
    /// `SIGUSR2`.
    User2
}

implement Copy for Signal {}
implement Clone for Signal {
    func clone(&self) -> Signal { *self }
}
implement PartialEq for Signal {
    func eq(&self, other: &Signal) -> bool {
        signalNumber(*self) == signalNumber(*other)
    }
}
implement Eq for Signal {}
implement Debug for Signal {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match self {
            Signal.Interrupt => f.writeStr("Signal.Interrupt")
            Signal.Terminate => f.writeStr("Signal.Terminate")
            Signal.Hangup => f.writeStr("Signal.Hangup")
            Signal.Quit => f.writeStr("Signal.Quit")
            Signal.User1 => f.writeStr("Signal.User1")
            Signal.User2 => f.writeStr("Signal.User2")
        }
    }
}

func signalNumber(sig: Signal) -> c_int {
    match sig {
        Signal.Interrupt => SIGINT
        Signal.Terminate => SIGTERM
        Signal.Hangup => SIGHUP
        Signal.Quit => SIGQUIT
        Signal.User1 => SIGUSR1
        Signal.User2 => SIGUSR2
    }
}

// Per-signal self-pipe fds (write ends are read by the async-signal-safe C handler).
static WRITE_INT: AtomicInt32 = AtomicInt32.new(-1)
static READ_INT: AtomicInt32 = AtomicInt32.new(-1)
static WRITE_TERM: AtomicInt32 = AtomicInt32.new(-1)
static READ_TERM: AtomicInt32 = AtomicInt32.new(-1)
static WRITE_HUP: AtomicInt32 = AtomicInt32.new(-1)
static READ_HUP: AtomicInt32 = AtomicInt32.new(-1)
static WRITE_QUIT: AtomicInt32 = AtomicInt32.new(-1)
static READ_QUIT: AtomicInt32 = AtomicInt32.new(-1)
static WRITE_USR1: AtomicInt32 = AtomicInt32.new(-1)
static READ_USR1: AtomicInt32 = AtomicInt32.new(-1)
static WRITE_USR2: AtomicInt32 = AtomicInt32.new(-1)
static READ_USR2: AtomicInt32 = AtomicInt32.new(-1)

func writeSlotForNumber(sig: c_int) -> Option<&static AtomicInt32> {
    if sig == SIGINT { Option.Some(&WRITE_INT) }
    else if sig == SIGTERM { Option.Some(&WRITE_TERM) }
    else if sig == SIGHUP { Option.Some(&WRITE_HUP) }
    else if sig == SIGQUIT { Option.Some(&WRITE_QUIT) }
    else if sig == SIGUSR1 { Option.Some(&WRITE_USR1) }
    else if sig == SIGUSR2 { Option.Some(&WRITE_USR2) }
    else { Option.None }
}

func slotsFor(sig: Signal) -> (&static AtomicInt32, &static AtomicInt32) {
    match sig {
        Signal.Interrupt => (&READ_INT, &WRITE_INT)
        Signal.Terminate => (&READ_TERM, &WRITE_TERM)
        Signal.Hangup => (&READ_HUP, &WRITE_HUP)
        Signal.Quit => (&READ_QUIT, &WRITE_QUIT)
        Signal.User1 => (&READ_USR1, &WRITE_USR1)
        Signal.User2 => (&READ_USR2, &WRITE_USR2)
    }
}

/// Async-signal-safe handler: writes a single byte into the signal's self-pipe.
@cfg(not(target_os = "windows"))
unsafe extern "C" func signalHandler(sig: c_int) {
    if let Option.Some(slot) = writeSlotForNumber(sig) {
        let wfd = slot.load(Ordering.Relaxed)
        if wfd >= 0 {
            let b: [uint8; 1] = [1]
            let _ = unsafe { cWrite(wfd as c_int, b.asPtr(), 1) }
        }
    }
}

@cfg(not(target_os = "windows"))
func configurePipeFd(fd: c_int) {
    let fdFlags = unsafe { cFcntl(fd, F_GETFD, 0) }
    if fdFlags >= 0 {
        let _ = unsafe { cFcntl(fd, F_SETFD, fdFlags | FD_CLOEXEC) }
    }
    let flFlags = unsafe { cFcntl(fd, F_GETFL, 0) }
    if flFlags >= 0 {
        let _ = unsafe { cFcntl(fd, F_SETFL, flFlags | O_NONBLOCK) }
    }
}

func ensureInstalled(sig: Signal) -> Result<c_int> {
    let (readSlot, writeSlot) = slotsFor(sig)
    let existing = readSlot.load(Ordering.Acquire)
    if existing >= 0 {
        return CoreResult.Ok(existing as c_int)
    }
    let fds = makeChannel()?
    match writeSlot.compareExchange(-1, fds[1] as int32, Ordering.AcqRel, Ordering.Acquire) {
        CoreResult.Ok(_) => {
            readSlot.store(fds[0] as int32, Ordering.Release)
            installHandler(sig)?
            CoreResult.Ok(fds[0])
        }
        CoreResult.Err(_) => {
            // Another thread won the race; close our extra pipe and wait for readSlot.
            closeChannel(fds)
            loop {
                let r = readSlot.load(Ordering.Acquire)
                if r >= 0 {
                    return CoreResult.Ok(r as c_int)
                }
            }
        }
    }
}

/// Waits asynchronously for the next delivery of `sig`.
public async func on(sig: Signal) -> Result<()> {
    let rfd = ensureInstalled(sig)?
    let ready = Readiness.register(rfd)?
    ready.io(Interest.Read, func() -> Result<()> {
        var b: [uint8; 1] = [0]
        let n = unsafe { cRead(rfd, b.asMutPtr(), 1) }
        if n > 0 {
            CoreResult.Ok(())
        } else if n == 0 {
            CoreResult.Err(Error.fromKind(ErrorKind.UnexpectedEof))
        } else {
            CoreResult.Err(Error.lastOsError())
        }
    }).await
}

/// Blocks the current thread until the next delivery of `sig`.
public func onBlocking(sig: Signal) -> Result<()> {
    let rfd = ensureInstalled(sig)?
    var b: [uint8; 1] = [0]
    loop {
        let n = unsafe { cRead(rfd, b.asMutPtr(), 1) }
        if n > 0 {
            return CoreResult.Ok(())
        }
        let err = Error.lastOsError()
        if err.kind() != ErrorKind.WouldBlock && err.kind() != ErrorKind.Interrupted {
            return CoreResult.Err(err)
        }
        let prc = waitReadable(rfd)
        if prc < 0 {
            let pe = Error.lastOsError()
            if pe.kind() != ErrorKind.Interrupted {
                return CoreResult.Err(pe)
            }
        }
    }
}

/// Waits asynchronously for `SIGINT` (Ctrl-C).
public async func ctrlC() -> Result<()> {
    on(Signal.Interrupt).await
}

/// Blocks the current thread until `SIGINT` (Ctrl-C) is delivered.
public func ctrlCBlocking() -> Result<()> {
    onBlocking(Signal.Interrupt)
}

// ---------------------------------------------------------------------------
// Each signal's channel: a self-pipe, or on Windows a loopback UDP socket
// connected to itself (one descriptor for both ends), which the reactor can
// watch.
// ---------------------------------------------------------------------------

@cfg(not(target_os = "windows"))
func makeChannel() -> Result<[c_int; 2]> {
    var fds: [c_int; 2] = [-1, -1]
    if unsafe { cPipe(fds.asMutPtr()) } < 0 {
        return CoreResult.Err(Error.lastOsError())
    }
    configurePipeFd(fds[0])
    configurePipeFd(fds[1])
    CoreResult.Ok(fds)
}

@cfg(not(target_os = "windows"))
func closeChannel(fds: [c_int; 2]) {
    let _ = unsafe { cClose(fds[0]) }
    let _ = unsafe { cClose(fds[1]) }
}

@cfg(not(target_os = "windows"))
func installHandler(sig: Signal) -> Result<()> {
    let prev = unsafe { cSignal(signalNumber(sig), signalHandler) }
    // SIG_ERR is (void*)-1.
    if prev == uint.MAX {
        return CoreResult.Err(Error.lastOsError())
    }
    CoreResult.Ok(())
}

@cfg(not(target_os = "windows"))
func waitReadable(fd: c_int) -> c_int {
    var pfd = PollFd { fd, events: POLLIN, revents: 0 }
    unsafe { cPoll(&mut pfd as *mut PollFd, 1, -1) }
}

// Windows has console control events, not signals: Ctrl+C is `Interrupt`,
// Ctrl+Break `Quit`, and closing the console (or logging off, or shutting
// down) `Hangup`. `Terminate`, `User1` and `User2` are unsupported.

@cfg(target_os = "windows")
const SIGBREAK: c_int = 21
@cfg(target_os = "windows")
static HANDLER_SET: AtomicBool = AtomicBool.new(false)

@cfg(target_os = "windows")
func makeChannel() -> Result<[c_int; 2]> {
    sys.wsaInit()
    // AF_INET, SOCK_DGRAM, IPPROTO_UDP
    let sock = unsafe { sys.socket(2, 2, 17) }
    if sock == sys.INVALID_SOCKET {
        return CoreResult.Err(Error.lastOsError())
    }
    var addr: [uint8; 16] = [2, 0, 0, 0, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0]
    var len: c_int = 16
    var on: uint32 = 1
    let ok = unsafe { sys.bind(sock, addr.asPtr(), 16) } == 0
        && unsafe { sys.getsockname(sock, addr.asMutPtr(), &mut len as *mut c_int) } == 0
        && unsafe { sys.connect(sock, addr.asPtr(), 16) } == 0
        && unsafe { sys.ioctlsocket(sock, sys.FIONBIO, &mut on as *mut uint32) } == 0
    if !ok {
        let e = Error.lastOsError()
        let _ = unsafe { sys.closesocket(sock) }
        return CoreResult.Err(e)
    }
    CoreResult.Ok([sock as c_int, sock as c_int])
}

@cfg(target_os = "windows")
func closeChannel(fds: [c_int; 2]) {
    let _ = unsafe { sys.closesocket(fds[0] as uint64) }
}

@cfg(target_os = "windows")
func installHandler(sig: Signal) -> Result<()> {
    match sig {
        Signal.Interrupt | Signal.Quit | Signal.Hangup => {}
        _ => return CoreResult.Err(Error.fromStatic(ErrorKind.Unsupported, "Windows has no such signal"))
    }
    if !HANDLER_SET.swap(true, Ordering.AcqRel) {
        if unsafe { sys.SetConsoleCtrlHandler(consoleHandler, 1) } == 0 {
            return CoreResult.Err(Error.lastOsError())
        }
    }
    CoreResult.Ok(())
}

/// Runs on a thread Windows starts for the event: passes it to whoever
/// waits for it. An event nobody listens for gets Windows' default (the
/// process exits).
@cfg(target_os = "windows")
unsafe extern "C" func consoleHandler(event: uint32) -> c_int {
    let sig = match event {
        0 => SIGINT // CTRL_C_EVENT
        1 => SIGBREAK // CTRL_BREAK_EVENT
        _ => SIGHUP // CTRL_CLOSE_EVENT, CTRL_LOGOFF_EVENT, CTRL_SHUTDOWN_EVENT
    }
    let slot = if sig == SIGINT { &WRITE_INT } else if sig == SIGBREAK { &WRITE_QUIT } else { &WRITE_HUP }
    let fd = slot.load(Ordering.Acquire)
    if fd < 0 {
        return 0
    }
    let b: [uint8; 1] = [1]
    let _ = unsafe { sys.send(fd as uint64, b.asPtr(), 1, 0) }
    1
}

@cfg(target_os = "windows")
unsafe func cRead(fd: c_int, buf: *mut uint8, count: uint) -> int {
    unsafe { sys.recv(fd as uint64, buf, count as c_int, 0) as int }
}

@cfg(target_os = "windows")
func waitReadable(fd: c_int) -> c_int {
    // WSAPOLLFD: the socket, then POLLRDNORM.
    var pfd: [uint64; 2] = [fd as uint64, 0x100]
    unsafe { sys.WSAPoll(pfd.asMutPtr() as *mut uint8, 1, -1) }
}
