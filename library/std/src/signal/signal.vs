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

const POLLIN: int16 = 1

@repr(C)
struct PollFd {
    fd: c_int
    events: int16
    revents: int16
}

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
unsafe extern "C" func signalHandler(sig: c_int) {
    if let Option.Some(slot) = writeSlotForNumber(sig) {
        let wfd = slot.load(Ordering.Relaxed)
        if wfd >= 0 {
            let b: [uint8; 1] = [1]
            let _ = unsafe { cWrite(wfd as c_int, b.asPtr(), 1) }
        }
    }
}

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
    var fds: [c_int; 2] = [-1, -1]
    if unsafe { cPipe(fds.asMutPtr()) } < 0 {
        return CoreResult.Err(Error.lastOsError())
    }
    configurePipeFd(fds[0])
    configurePipeFd(fds[1])
    match writeSlot.compareExchange(-1, fds[1] as int32, Ordering.AcqRel, Ordering.Acquire) {
        CoreResult.Ok(_) => {
            readSlot.store(fds[0] as int32, Ordering.Release)
            let prev = unsafe { cSignal(signalNumber(sig), signalHandler) }
            // SIG_ERR is (void*)-1.
            if prev == uint.MAX {
                return CoreResult.Err(Error.lastOsError())
            }
            CoreResult.Ok(fds[0])
        }
        CoreResult.Err(_) => {
            // Another thread won the race; close our extra pipe and wait for readSlot.
            let _ = unsafe { cClose(fds[0]) }
            let _ = unsafe { cClose(fds[1]) }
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
        var pfd = PollFd { fd: rfd, events: POLLIN, revents: 0 }
        let prc = unsafe { cPoll(&mut pfd as *mut PollFd, 1, -1) }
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
