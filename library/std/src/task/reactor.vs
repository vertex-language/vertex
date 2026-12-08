//! The I/O reactor behind async sockets: one `io-driver` thread waits in
//! kqueue (macOS) or epoll (Linux, Android) and wakes the task waiting on a
//! file descriptor when it becomes readable or writable. It runs beside the
//! worker pool, as the timer thread does, so a waiting socket costs a table
//! entry rather than a thread.
//!
//! `Readiness` is the public face (tokio's `AsyncFd`): register a
//! non-blocking descriptor, then run an operation through `io` or `pollIo`,
//! which retry it whenever the reactor says it may no longer block.

package task

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Send, Sync, Unpin } from "core/marker"
import { Clone } from "core/clone"
import { Copy } from "core/marker"
import { PartialEq, Eq } from "core/cmp"
import { Drop, FnMut } from "core/ops"
import { Pin } from "core/pin"
import { Future } from "core/future"
import { Poll, Context, Waker } from "core/task"
import { AtomicUint, Ordering } from "core/sync/atomic"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { Box } from "alloc/boxed"
import { replace } from "core/mem"
import { Vec } from "alloc/vec"
import { Arc } from "alloc/sync"
import { Mutex } from "std/sync"
import { spawnNamed, yieldNow as threadYield } from "std/thread"
import { Error, ErrorKind, Result } from "std/io"

/// Which way an operation waits: for the descriptor to be readable or
/// writable.
@derive(Clone, Copy, PartialEq, Eq, Debug)
public enum Interest {
    Read
    Write
}

// Readiness bits, below a tick that counts the reactor's events.
const READABLE: uint = 1
const WRITABLE: uint = 2
const TICK: uint = 4

func bit(interest: Interest) -> uint {
    match interest {
        Interest.Read => READABLE
        Interest.Write => WRITABLE
    }
}

/// One registered descriptor.
struct IoEntry {
    fd: c_int
    /// `READABLE | WRITABLE` bits plus a tick, bumped on every event.
    state: AtomicUint
    /// The tasks waiting for each direction; an event wakes them all.
    readWakers: Mutex<Vec<Waker>>
    writeWakers: Mutex<Vec<Waker>>
}

unsafe implement Send for IoEntry {}
unsafe implement Sync for IoEntry {}

implement IoEntry {
    // Marks `bits` ready and wakes whoever waits for them.
    func setReady(&self, bits: uint) {
        loop {
            let s = self.state.load(Ordering.Acquire)
            let next = (s + TICK) | bits
            if self.state.compareExchange(s, next, Ordering.AcqRel, Ordering.Acquire).isOk() {
                break
            }
        }
        if (bits & READABLE) != 0 {
            wakeAll(&self.readWakers)
        }
        if (bits & WRITABLE) != 0 {
            wakeAll(&self.writeWakers)
        }
    }

    func wakers(&self, interest: Interest) -> &Mutex<Vec<Waker>> {
        match interest {
            Interest.Read => &self.readWakers
            Interest.Write => &self.writeWakers
        }
    }

    // Adds `w` to the waiters for `interest`, once.
    func wait(&self, interest: Interest, w: &Waker) {
        var list = self.wakers(interest).lock()
        for held in list.iter() {
            if held.willWake(w) {
                return
            }
        }
        list.push(Clone.clone(w))
    }
}

// Wakes outside the lock, as a woken task may poll at once.
func wakeAll(wakers: &Mutex<Vec<Waker>>) {
    let woken = {
        var list = wakers.lock()
        if list.isEmpty() {
            return
        }
        replace(&mut *list, Vec.new())
    }
    for w in woken {
        w.wake()
    }
}

struct Reactor {
    /// The kqueue or epoll descriptor.
    poller: c_int
    /// Entries by descriptor number.
    entries: Mutex<Vec<Option<Arc<IoEntry>>>>
}

const UNINIT: uint = 0
const STARTING: uint = 1
const READY: uint = 2

static REACTOR_STATE: AtomicUint = AtomicUint.new(0)
static REACTOR_PTR: AtomicUint = AtomicUint.new(0)

/// The process-wide reactor, started on first use.
func reactor() -> &static Reactor {
    if REACTOR_STATE.load(Ordering.Acquire) != READY {
        startReactor()
    }
    unsafe { &*(REACTOR_PTR.load(Ordering.Acquire) as *const Reactor) }
}

func startReactor() {
    match REACTOR_STATE.compareExchange(UNINIT, STARTING, Ordering.AcqRel, Ordering.Acquire) {
        CoreResult.Ok(_) => {
            let poller = newPoller()
            if poller < 0 {
                let e = Error.lastOsError()
                panic("failed to create the I/O reactor: {e}")
            }
            let r = Box.new(Reactor { poller, entries: Mutex.new(Vec.new()) })
            REACTOR_PTR.store(Box.intoRaw(r) as uint, Ordering.Release)
            REACTOR_STATE.store(READY, Ordering.Release)
            spawnNamed("io-driver", func() { runReactor() })
        }
        CoreResult.Err(_) => {
            while REACTOR_STATE.load(Ordering.Acquire) != READY {
                threadYield()
            }
        }
    }
}

// Wakes the entry for `fd`, if it's still registered.
func dispatch(r: &Reactor, fd: c_int, bits: uint) {
    let entry = {
        let table = r.entries.lock()
        let i = fd as uint
        if fd >= 0 && i < table.len() {
            match &table[i] {
                Option.Some(e) => Option.Some(Clone.clone(e))
                Option.None => Option.None
            }
        } else {
            Option.None
        }
    }
    match entry {
        Option.Some(e) => e.setReady(bits)
        Option.None => {}
    }
}

func runReactor() {
    let r = reactor()
    var events: [uint8; 4096] = [0; 4096]
    loop {
        let n = waitEvents(r.poller, &mut events)
        if n < 0 {
            let e = Error.lastOsError()
            if e.kind() != ErrorKind.Interrupted {
                panic("the I/O reactor failed: {e}")
            }
            continue
        }
        var i: uint = 0
        while i < n as uint {
            let (fd, bits) = decodeEvent(&events, i)
            dispatch(r, fd, bits)
            i += 1
        }
    }
}

// ---------------------------------------------------------------------------
// kqueue (macOS)
// ---------------------------------------------------------------------------

@cfg(not(any(target_os = "linux", target_os = "android")))
unsafe extern "C" {
    func kqueue() -> c_int
    func kevent(kq: c_int, changes: *const uint8, nChanges: c_int, events: *mut uint8, nEvents: c_int, timeout: *const uint8) -> c_int
    func fcntl(fd: c_int, cmd: c_int, ...) -> c_int
}

// `struct kevent`: ident (8), filter (int16), flags (uint16), fflags
// (uint32), data (8), udata (8): 32 bytes.
@cfg(not(any(target_os = "linux", target_os = "android")))
const KEVENT_SIZE: uint = 32
@cfg(not(any(target_os = "linux", target_os = "android")))
const EVFILT_READ: int16 = -1
@cfg(not(any(target_os = "linux", target_os = "android")))
const EVFILT_WRITE: int16 = -2
@cfg(not(any(target_os = "linux", target_os = "android")))
const EV_ADD: uint16 = 0x1
@cfg(not(any(target_os = "linux", target_os = "android")))
const EV_DELETE: uint16 = 0x2
@cfg(not(any(target_os = "linux", target_os = "android")))
const EV_CLEAR: uint16 = 0x20
@cfg(not(any(target_os = "linux", target_os = "android")))
const EV_ERROR: uint16 = 0x4000

@cfg(not(any(target_os = "linux", target_os = "android")))
func putKevent(buf: &mut [uint8; 64], at: uint, fd: c_int, filter: int16, flags: uint16) {
    var k: uint = 0
    while k < 32 {
        buf[at + k] = 0
        k += 1
    }
    let ident = fd as uint64
    k = 0
    while k < 8 {
        buf[at + k] = (ident >> (8 * k as uint64)) as uint8
        k += 1
    }
    buf[at + 8] = filter as uint8
    buf[at + 9] = ((filter as uint16) >> 8) as uint8
    buf[at + 10] = flags as uint8
    buf[at + 11] = (flags >> 8) as uint8
}

@cfg(not(any(target_os = "linux", target_os = "android")))
func newPoller() -> c_int {
    let kq = unsafe { kqueue() }
    if kq >= 0 {
        unsafe { fcntl(kq, 2, 1) } // F_SETFD, FD_CLOEXEC
    }
    kq
}

// Both filters, edge-triggered (EV_CLEAR), for the life of the entry.
@cfg(not(any(target_os = "linux", target_os = "android")))
func addFd(poller: c_int, fd: c_int) -> c_int {
    var changes: [uint8; 64] = [0; 64]
    putKevent(&mut changes, 0, fd, EVFILT_READ, EV_ADD | EV_CLEAR)
    putKevent(&mut changes, 32, fd, EVFILT_WRITE, EV_ADD | EV_CLEAR)
    unsafe { kevent(poller, changes.asPtr(), 2, 0 as *mut uint8, 0, 0 as *const uint8) }
}

@cfg(not(any(target_os = "linux", target_os = "android")))
func removeFd(poller: c_int, fd: c_int) {
    var changes: [uint8; 64] = [0; 64]
    putKevent(&mut changes, 0, fd, EVFILT_READ, EV_DELETE)
    putKevent(&mut changes, 32, fd, EVFILT_WRITE, EV_DELETE)
    unsafe { kevent(poller, changes.asPtr(), 2, 0 as *mut uint8, 0, 0 as *const uint8) }
}

@cfg(not(any(target_os = "linux", target_os = "android")))
func waitEvents(poller: c_int, events: &mut [uint8; 4096]) -> c_int {
    unsafe { kevent(poller, 0 as *const uint8, 0, events.asMutPtr(), (4096 / KEVENT_SIZE) as c_int, 0 as *const uint8) }
}

@cfg(not(any(target_os = "linux", target_os = "android")))
func decodeEvent(events: &[uint8; 4096], i: uint) -> (c_int, uint) {
    let at = i * KEVENT_SIZE
    let fd = (events[at] as c_int) | ((events[at + 1] as c_int) << 8) | ((events[at + 2] as c_int) << 16) | ((events[at + 3] as c_int) << 24)
    let filter = ((events[at + 8] as uint16) | ((events[at + 9] as uint16) << 8)) as int16
    let flags = (events[at + 10] as uint16) | ((events[at + 11] as uint16) << 8)
    let bits = if (flags & EV_ERROR) != 0 {
        READABLE | WRITABLE
    } else if filter == EVFILT_READ {
        READABLE
    } else if filter == EVFILT_WRITE {
        WRITABLE
    } else {
        0
    }
    (fd, bits)
}

// ---------------------------------------------------------------------------
// epoll (Linux, Android)
// ---------------------------------------------------------------------------

@cfg(any(target_os = "linux", target_os = "android"))
unsafe extern "C" {
    @linkName("epoll_create1")
    func epollCreate1(flags: c_int) -> c_int
    @linkName("epoll_ctl")
    func epollCtl(epfd: c_int, op: c_int, fd: c_int, event: *mut uint8) -> c_int
    @linkName("epoll_wait")
    func epollWait(epfd: c_int, events: *mut uint8, maxEvents: c_int, timeoutMs: c_int) -> c_int
}

@cfg(any(target_os = "linux", target_os = "android"))
const EPOLLIN: uint32 = 0x1
@cfg(any(target_os = "linux", target_os = "android"))
const EPOLLOUT: uint32 = 0x4
@cfg(any(target_os = "linux", target_os = "android"))
const EPOLLERR: uint32 = 0x8
@cfg(any(target_os = "linux", target_os = "android"))
const EPOLLHUP: uint32 = 0x10
@cfg(any(target_os = "linux", target_os = "android"))
const EPOLLRDHUP: uint32 = 0x2000
@cfg(any(target_os = "linux", target_os = "android"))
const EPOLLET: uint32 = 0x80000000

// `struct epoll_event` is packed on x86_64 (12 bytes, data at 4) and
// naturally aligned elsewhere (16 bytes, data at 8).
@cfg(all(any(target_os = "linux", target_os = "android"), target_arch = "x86_64"))
const EPOLL_EVENT_SIZE: uint = 12
@cfg(all(any(target_os = "linux", target_os = "android"), target_arch = "x86_64"))
const EPOLL_DATA: uint = 4
@cfg(all(any(target_os = "linux", target_os = "android"), not(target_arch = "x86_64")))
const EPOLL_EVENT_SIZE: uint = 16
@cfg(all(any(target_os = "linux", target_os = "android"), not(target_arch = "x86_64")))
const EPOLL_DATA: uint = 8

@cfg(any(target_os = "linux", target_os = "android"))
func newPoller() -> c_int {
    unsafe { epollCreate1(0x80000) } // EPOLL_CLOEXEC
}

@cfg(any(target_os = "linux", target_os = "android"))
func addFd(poller: c_int, fd: c_int) -> c_int {
    var ev: [uint8; 16] = [0; 16]
    let events = EPOLLIN | EPOLLOUT | EPOLLRDHUP | EPOLLET
    var k: uint = 0
    while k < 4 {
        ev[k] = (events >> (8 * k as uint32)) as uint8
        ev[EPOLL_DATA + k] = ((fd as uint32) >> (8 * k as uint32)) as uint8
        k += 1
    }
    unsafe { epollCtl(poller, 1, fd, ev.asMutPtr()) } // EPOLL_CTL_ADD
}

@cfg(any(target_os = "linux", target_os = "android"))
func removeFd(poller: c_int, fd: c_int) {
    var ev: [uint8; 16] = [0; 16]
    unsafe { epollCtl(poller, 2, fd, ev.asMutPtr()) } // EPOLL_CTL_DEL
}

@cfg(any(target_os = "linux", target_os = "android"))
func waitEvents(poller: c_int, events: &mut [uint8; 4096]) -> c_int {
    unsafe { epollWait(poller, events.asMutPtr(), (4096 / EPOLL_EVENT_SIZE) as c_int, -1) }
}

@cfg(any(target_os = "linux", target_os = "android"))
func decodeEvent(events: &[uint8; 4096], i: uint) -> (c_int, uint) {
    let at = i * EPOLL_EVENT_SIZE
    let flags = (events[at] as uint32) | ((events[at + 1] as uint32) << 8) | ((events[at + 2] as uint32) << 16) | ((events[at + 3] as uint32) << 24)
    let d = at + EPOLL_DATA
    let fd = (events[d] as c_int) | ((events[d + 1] as c_int) << 8) | ((events[d + 2] as c_int) << 16) | ((events[d + 3] as c_int) << 24)
    var bits: uint = 0
    if (flags & (EPOLLIN | EPOLLRDHUP | EPOLLHUP | EPOLLERR)) != 0 { bits = bits | READABLE }
    if (flags & (EPOLLOUT | EPOLLHUP | EPOLLERR)) != 0 { bits = bits | WRITABLE }
    (fd, bits)
}

// ---------------------------------------------------------------------------
// Readiness
// ---------------------------------------------------------------------------

/// A non-blocking file descriptor registered with std's reactor (tokio's
/// `AsyncFd`). It doesn't own the descriptor: drop the `Readiness` before
/// closing it.
///
/// ```
/// let ready = Readiness.register(fd)?
/// let n = ready.io(Interest.Read, func() -> io.Result<uint> { readSome(fd, &mut buf) }).await?
/// ```
public struct Readiness {
    entry: Arc<IoEntry>
}

implement Readiness {
    /// Registers `fd`, which must be in non-blocking mode.
    public func register(fd: c_int) -> Result<Readiness> {
        let r = reactor()
        let entry = Arc.new(IoEntry {
            fd,
            // Assume ready: the first attempt finds out.
            state: AtomicUint.new(READABLE | WRITABLE),
            readWakers: Mutex.new(Vec.new()),
            writeWakers: Mutex.new(Vec.new()),
        })
        {
            var table = r.entries.lock()
            let i = fd as uint
            while table.len() <= i {
                table.push(Option.None)
            }
            table[i] = Option.Some(Clone.clone(&entry))
        }
        if addFd(r.poller, fd) < 0 {
            let e = Error.lastOsError()
            r.entries.lock()[fd as uint] = Option.None
            return CoreResult.Err(e)
        }
        CoreResult.Ok(Readiness { entry })
    }

    /// The registered descriptor.
    public func fd(&self) -> c_int { self.entry.fd }

    /// Runs `op` until it doesn't fail with `WouldBlock`, waiting for
    /// `interest` between attempts. `Pending` means the reactor will wake
    /// this task when `op` may succeed.
    public func pollIo<T, F: FnMut() -> Result<T>>(&self, interest: Interest, cx: &mut Context, var op: F) -> Poll<Result<T>> {
        let want = bit(interest)
        let e = &self.entry
        loop {
            let s = e.state.load(Ordering.Acquire)
            if (s & want) == 0 {
                e.wait(interest, cx.waker())
                // An event between the load and storing the waker would
                // have found no waker: look again.
                if (e.state.load(Ordering.Acquire) & want) == 0 {
                    return Poll.Pending
                }
                continue
            }
            match op() {
                CoreResult.Err(err) if err.kind() == ErrorKind.WouldBlock => {
                    // Not ready after all. Clear the bit unless an event
                    // arrived meanwhile (the tick moved), then wait.
                    let _ = e.state.compareExchange(s, s & !want, Ordering.AcqRel, Ordering.Acquire)
                }
                result => return Poll.Ready(result)
            }
        }
    }

    /// `pollIo` as a future: `ready.io(Interest.Read, op).await`.
    public func io<a, T, F: FnMut() -> Result<T>>(&a self, interest: Interest, op: F) -> IoFuture<a, T, F> {
        IoFuture { readiness: self, interest, op }
    }
}

implement Drop for Readiness {
    func drop(&mut self) {
        let r = reactor()
        let fd = self.entry.fd
        removeFd(r.poller, fd)
        var table = r.entries.lock()
        let i = fd as uint
        if i < table.len() {
            let mine = match &table[i] {
                Option.Some(e) => Arc.ptrEq(e, &self.entry)
                Option.None => false
            }
            if mine {
                table[i] = Option.None
            }
        }
    }
}

implement Debug for Readiness {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        let fd = self.entry.fd
        f.debugStruct("Readiness").field("fd", &fd).finish()
    }
}

/// The future from `Readiness.io`.
public struct IoFuture<a, T, F> {
    readiness: &a Readiness
    interest: Interest
    op: F
}

implement<a, T, F> Unpin for IoFuture<a, T, F> {}

implement<a, T, F: FnMut() -> Result<T>> Future for IoFuture<a, T, F> {
    type Output = Result<T>

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<Result<T>> {
        let this = unsafe { self.getUncheckedMut() }
        let op = &mut this.op
        this.readiness.pollIo(this.interest, cx, func() -> Result<T> { op() })
    }
}
