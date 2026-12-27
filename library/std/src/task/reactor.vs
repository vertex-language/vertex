// The I/O reactor behind async sockets: idle executor workers drive kqueue
// (macOS), epoll (Linux, Android) or WSAPoll (Windows) directly under a single driver token,
// waking ready tasks onto their own local queues with zero `io-driver` thread
// hop, zero global fd-table lock, and zero per-wait heap allocations.
//
// `Readiness` is the public face (tokio's `AsyncFd`): register a
// non-blocking descriptor, then run an operation through `io` or `pollIo`,
// which retry it whenever the reactor says it may no longer block.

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
import { UnsafeCell } from "core/cell"
import { AtomicUint, Ordering } from "core/sync/atomic"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { Box } from "alloc/boxed"
import { replace } from "core/mem"
import { Vec } from "alloc/vec"
import { Arc } from "alloc/sync"
import { Mutex as SyncMutex } from "std/sync"
import { yieldNow as threadYield } from "std/thread"
import { Error, ErrorKind, Result } from "std/io"
@cfg(target_os = "windows")
import "std/sys"

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func close(fd: c_int) -> c_int
}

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

// Sentinel token placed in kqueue udata / epoll data for cross-thread wakeups.
// Real `Arc<IoEntry>` pointers are aligned and >= 0x1000, so 1 never collides.
const WAKE_TOKEN: uint64 = 1

func bit(interest: Interest) -> uint {
    match interest {
        Interest.Read => READABLE
        Interest.Write => WRITABLE
    }
}

// ---------------------------------------------------------------------------
// Lock-free-fast-path WakerSlot (0 mutexes, 0 Vec mallocs in the 1-waiter case)
// ---------------------------------------------------------------------------

const SLOT_LOCKED: uint = 1
const SLOT_NONEMPTY: uint = 2

struct WakerSlot {
    /// Bit 0: short spinlock (held for ~3 instructions).
    /// Bit 1: non-empty flag so `wakeAll` returns in one load when idle.
    state: AtomicUint
    first: UnsafeCell<Option<Waker>>
    extra: UnsafeCell<Vec<Waker>>
}

unsafe implement Send for WakerSlot {}
unsafe implement Sync for WakerSlot {}

implement WakerSlot {
    func new() -> WakerSlot {
        WakerSlot {
            state: AtomicUint.new(0),
            first: UnsafeCell.new(Option.None),
            extra: UnsafeCell.new(Vec.new()),
        }
    }

    func acquire(&self) {
        var spins: uint = 0
        loop {
            let s = self.state.load(Ordering.Relaxed)
            if (s & SLOT_LOCKED) == 0 {
                if self.state.compareExchange(s, s | SLOT_LOCKED, Ordering.Acquire, Ordering.Relaxed).isOk() {
                    return
                }
            } else {
                spins += 1
                if spins > 32 {
                    threadYield()
                    spins = 0
                }
            }
        }
    }

    func wait(&self, w: &Waker) {
        self.acquire()
        let firstRef = unsafe { &mut *self.first.get() }
        match firstRef {
            Option.None => {
                *firstRef = Option.Some(Clone.clone(w))
            }
            Option.Some(existing) => {
                if !existing.willWake(w) {
                    let extraRef = unsafe { &mut *self.extra.get() }
                    var dup = false
                    for held in extraRef.iter() {
                        if held.willWake(w) {
                            dup = true
                            break
                        }
                    }
                    if !dup {
                        extraRef.push(Clone.clone(w))
                    }
                }
            }
        }
        self.state.store(SLOT_NONEMPTY, Ordering.Release)
    }

    func wakeAll(&self) {
        if (self.state.load(Ordering.Acquire) & SLOT_NONEMPTY) == 0 {
            return
        }
        self.acquire()
        let first = unsafe { (*self.first.get()).take() }
        let extraRef = unsafe { &mut *self.extra.get() }
        let extra = if extraRef.isEmpty() {
            Vec.new()
        } else {
            replace(extraRef, Vec.new())
        }
        self.state.store(0, Ordering.Release)

        match first {
            Option.Some(w) => w.wake()
            Option.None => {}
        }
        for w in extra {
            w.wake()
        }
    }
}

// ---------------------------------------------------------------------------
// IoEntry & Reactor
// ---------------------------------------------------------------------------

/// One registered descriptor.
struct IoEntry {
    fd: c_int
    /// `READABLE | WRITABLE` bits plus a tick, bumped on every event.
    state: AtomicUint
    /// Set to 1 once `Readiness` begins dropping so stale events are ignored.
    closed: AtomicUint
    /// macOS lazy EVFILT_WRITE registration flag (0 = not yet registered, 1 = registered).
    writeReg: AtomicUint
    readWakers: WakerSlot
    writeWakers: WakerSlot
}

unsafe implement Send for IoEntry {}
unsafe implement Sync for IoEntry {}

implement IoEntry {
    // Marks `bits` ready and wakes whoever waits for them.
    func setReady(&self, bits: uint) {
        if self.closed.load(Ordering.Acquire) != 0 {
            return
        }
        loop {
            let s = self.state.load(Ordering.Acquire)
            let next = (s + TICK) | bits
            if self.state.compareExchange(s, next, Ordering.AcqRel, Ordering.Acquire).isOk() {
                break
            }
        }
        if (bits & READABLE) != 0 {
            self.readWakers.wakeAll()
        }
        if (bits & WRITABLE) != 0 {
            self.writeWakers.wakeAll()
        }
    }

    func wait(&self, interest: Interest, w: &Waker) {
        match interest {
            Interest.Read => self.readWakers.wait(w)
            Interest.Write => self.writeWakers.wait(w)
        }
    }
}

struct Reactor {
    /// OS-specific poller (`kqueue` on macOS/BSD; `io_uring` with automatic
    /// `epoll` fallback on Linux/Android).
    backend: PlatformBackend
    /// 1 while a worker thread is blocked waiting for kernel events.
    sleeping: AtomicUint
    /// Fast-path flag indicating `incomingDrops` has deferred `IoEntry` refs.
    hasDrops: AtomicUint
    /// Reactor-owned `Arc<IoEntry>` raw pointers dropped safely before the
    /// next wait call (after `removeFd` has completed).
    incomingDrops: SyncMutex<Vec<uint>>
}

unsafe implement Send for Reactor {}
unsafe implement Sync for Reactor {}

implement Drop for Reactor {
    func drop(&mut self) {
        drainDeferredDrops(self)
    }
}

implement Reactor {
    /// Creates an isolated per-thread reactor (`kqueue` / `io_uring` / `epoll`)
    /// for `task.runLocal`.
    func newLocal() -> Arc<Reactor> {
        let backend = match PlatformBackend.new() {
            Option.Some(b) => b
            Option.None => {
                let e = Error.lastOsError()
                panic("failed to create local I/O reactor: {e}")
            }
        }
        Arc.new(Reactor {
            backend,
            sleeping: AtomicUint.new(0),
            hasDrops: AtomicUint.new(0),
            incomingDrops: SyncMutex.new(Vec.new()),
        })
    }
}

const UNINIT: uint = 0
const STARTING: uint = 1
const READY: uint = 2

static REACTOR_STATE: AtomicUint = AtomicUint.new(0)
static REACTOR_PTR: AtomicUint = AtomicUint.new(0)

/// This thread's dedicated local reactor (`Arc<Reactor>` raw pointer) while
/// inside `task.runLocal`, or `0` to use the process-wide reactor.
@threadLocal
static var LOCAL_REACTOR: uint = 0

func enterLocalReactor(r: &Arc<Reactor>) -> uint {
    let prev = unsafe { LOCAL_REACTOR }
    unsafe { LOCAL_REACTOR = Arc.intoRawOpaque(Clone.clone(r)) as uint }
    prev
}

func leaveLocalReactor(prev: uint) {
    let mine = unsafe { LOCAL_REACTOR }
    unsafe { LOCAL_REACTOR = prev }
    if mine != 0 {
        let _arc: Arc<Reactor> = unsafe { Arc.fromRawOpaque(mine as *const ()) }
    }
}

func reactorStarted() -> bool {
    REACTOR_STATE.load(Ordering.Acquire) == READY
}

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
            let backend = match PlatformBackend.new() {
                Option.Some(b) => b
                Option.None => {
                    let e = Error.lastOsError()
                    panic("failed to create the I/O reactor: {e}")
                }
            }
            let r = Box.new(Reactor {
                backend,
                sleeping: AtomicUint.new(0),
                hasDrops: AtomicUint.new(0),
                incomingDrops: SyncMutex.new(Vec.new()),
            })
            REACTOR_PTR.store(Box.intoRaw(r) as uint, Ordering.Release)
            REACTOR_STATE.store(READY, Ordering.Release)
            // Ensure executor workers are running so an idle worker picks up
            // `driverLock` even if the caller only uses `blockOn` without `spawn`.
            let _ = runtime()
            notifyDriverReady()
        }
        CoreResult.Err(_) => {
            while REACTOR_STATE.load(Ordering.Acquire) != READY {
                threadYield()
            }
        }
    }
}

/// Wakes a specific reactor (global or thread-local) if its driver thread is
/// currently blocked waiting for kernel events.
func wakeSpecificReactor(r: &Reactor) {
    if r.sleeping.load(Ordering.SeqCst) != 0 {
        if r.sleeping.compareExchange(1, 0, Ordering.AcqRel, Ordering.Relaxed).isOk() {
            r.backend.triggerWake()
        }
    }
}

/// Wakes a worker currently blocked inside the process-wide reactor.
func wakeReactor() {
    if REACTOR_STATE.load(Ordering.Acquire) != READY {
        return
    }
    let r = unsafe { &*(REACTOR_PTR.load(Ordering.Acquire) as *const Reactor) }
    wakeSpecificReactor(r)
}

/// Drives one blocking iteration of a thread-local reactor inside `task.runLocal`.
func pollLocalReactor(r: &Reactor, local: &LocalExecutor, rootNotified: &AtomicUint) {
    drainDeferredDrops(r)
    r.sleeping.store(1, Ordering.SeqCst)
    if rootNotified.load(Ordering.SeqCst) != 0 || local.hasWork() {
        r.sleeping.store(0, Ordering.Release)
        return
    }

    let _ = r.backend.waitAndDispatch(true, &r.sleeping)
}

/// Releases deferred reactor-owned `Arc<IoEntry>` references whose fds were
/// already removed from the poller before the next wait call.
func drainDeferredDrops(r: &Reactor) {
    if r.hasDrops.load(Ordering.Acquire) == 0 {
        return
    }
    let batch = {
        var list = r.incomingDrops.lock()
        r.hasDrops.store(0, Ordering.Release)
        if list.isEmpty() {
            return
        }
        replace(&mut *list, Vec.new())
    }
    for raw in batch {
        let _entry: Arc<IoEntry> = unsafe { Arc.fromRawOpaque(raw as *const ()) }
    }
}

/// Drives one batch of reactor events. Must ONLY be called by the worker
/// holding `Runtime.driverLock`.
///
/// When `block` is true, re-checks `hasPendingRuntimeWork()` after arming
/// `sleeping` so a concurrent spawn/wake can never be lost.
func pollReactor(block: bool) -> uint {
    if REACTOR_STATE.load(Ordering.Acquire) != READY {
        return 0
    }
    let r = unsafe { &*(REACTOR_PTR.load(Ordering.Acquire) as *const Reactor) }
    drainDeferredDrops(r)

    var shouldBlock = block
    if shouldBlock {
        r.sleeping.store(1, Ordering.SeqCst)
        if hasPendingRuntimeWork() {
            r.sleeping.store(0, Ordering.Release)
            shouldBlock = false
        }
    }

    r.backend.waitAndDispatch(shouldBlock, &r.sleeping)
}

// ---------------------------------------------------------------------------
// kqueue (macOS)
// ---------------------------------------------------------------------------

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
unsafe extern "C" {
    func kqueue() -> c_int
    func kevent(kq: c_int, changes: *const uint8, nChanges: c_int, events: *mut uint8, nEvents: c_int, timeout: *const uint8) -> c_int
    func fcntl(fd: c_int, cmd: c_int, ...) -> c_int
}

// `struct kevent`: ident (8), filter (int16), flags (uint16), fflags
// (uint32), data (8), udata (8): 32 bytes.
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
const KEVENT_SIZE: uint = 32
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
const EVFILT_READ: int16 = -1
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
const EVFILT_WRITE: int16 = -2
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
const EVFILT_USER: int16 = -10
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
const EV_ADD: uint16 = 0x1
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
const EV_DELETE: uint16 = 0x2
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
const EV_CLEAR: uint16 = 0x20
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
const EV_ERROR: uint16 = 0x4000
@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
const NOTE_TRIGGER: uint32 = 0x01000000

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
func writeU64Le(buf: &mut [uint8], at: uint, val: uint64) {
    var k: uint = 0
    while k < 8 {
        buf[at + k] = (val >> (8 * k as uint64)) as uint8
        k += 1
    }
}

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
func readU64Le(buf: &[uint8], at: uint) -> uint64 {
    var v: uint64 = 0
    var k: uint = 0
    while k < 8 {
        v = v | ((buf[at + k] as uint64) << (8 * k as uint64))
        k += 1
    }
    v
}

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
func putKevent(buf: &mut [uint8], at: uint, ident: uint64, filter: int16, flags: uint16, fflags: uint32, udata: uint64) {
    var k: uint = 0
    while k < 32 {
        buf[at + k] = 0
        k += 1
    }
    writeU64Le(buf, at, ident)
    buf[at + 8] = filter as uint8
    buf[at + 9] = ((filter as uint16) >> 8) as uint8
    buf[at + 10] = flags as uint8
    buf[at + 11] = (flags >> 8) as uint8
    buf[at + 12] = fflags as uint8
    buf[at + 13] = (fflags >> 8) as uint8
    buf[at + 14] = (fflags >> 16) as uint8
    buf[at + 15] = (fflags >> 24) as uint8
    writeU64Le(buf, at + 24, udata)
}

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
struct PlatformBackend {
    poller: c_int
}

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
implement Drop for PlatformBackend {
    func drop(&mut self) {
        if self.poller >= 0 {
            let _ = unsafe { close(self.poller) }
        }
    }
}

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
implement PlatformBackend {
    func new() -> Option<PlatformBackend> {
        let kq = unsafe { kqueue() }
        if kq < 0 {
            return Option.None
        }
        unsafe { fcntl(kq, 2, 1) } // F_SETFD, FD_CLOEXEC
        var ch: [uint8; 32] = [0; 32]
        putKevent(&mut ch, 0, WAKE_TOKEN, EVFILT_USER, EV_ADD | EV_CLEAR, 0, WAKE_TOKEN)
        let _ = unsafe { kevent(kq, ch.asPtr(), 1, 0 as *mut uint8, 0, 0 as *const uint8) }
        Option.Some(PlatformBackend { poller: kq })
    }

    func needsWakeOnAdd(&self) -> bool { false }

    func addFd(&self, fd: c_int, token: uint64) -> c_int {
        var ch: [uint8; 32] = [0; 32]
        putKevent(&mut ch, 0, fd as uint64, EVFILT_READ, EV_ADD | EV_CLEAR, 0, token)
        unsafe { kevent(self.poller, ch.asPtr(), 1, 0 as *mut uint8, 0, 0 as *const uint8) }
    }

    func addWriteFd(&self, fd: c_int, token: uint64) {
        var ch: [uint8; 32] = [0; 32]
        putKevent(&mut ch, 0, fd as uint64, EVFILT_WRITE, EV_ADD | EV_CLEAR, 0, token)
        let _ = unsafe { kevent(self.poller, ch.asPtr(), 1, 0 as *mut uint8, 0, 0 as *const uint8) }
    }

    func removeFd(&self, fd: c_int, _token: uint64, hasWrite: bool) {
        if hasWrite {
            var ch: [uint8; 64] = [0; 64]
            putKevent(&mut ch, 0, fd as uint64, EVFILT_READ, EV_DELETE, 0, 0)
            putKevent(&mut ch, 32, fd as uint64, EVFILT_WRITE, EV_DELETE, 0, 0)
            let _ = unsafe { kevent(self.poller, ch.asPtr(), 2, 0 as *mut uint8, 0, 0 as *const uint8) }
        } else {
            var ch: [uint8; 32] = [0; 32]
            putKevent(&mut ch, 0, fd as uint64, EVFILT_READ, EV_DELETE, 0, 0)
            let _ = unsafe { kevent(self.poller, ch.asPtr(), 1, 0 as *mut uint8, 0, 0 as *const uint8) }
        }
    }

    func triggerWake(&self) {
        var ch: [uint8; 32] = [0; 32]
        putKevent(&mut ch, 0, WAKE_TOKEN, EVFILT_USER, 0, NOTE_TRIGGER, WAKE_TOKEN)
        let _ = unsafe { kevent(self.poller, ch.asPtr(), 1, 0 as *mut uint8, 0, 0 as *const uint8) }
    }

    func waitAndDispatch(&self, block: bool, sleeping: &AtomicUint) -> uint {
        var events: [uint8; 4096] = [0; 4096]
        let n = waitEvents(self.poller, &mut events, block)
        if block {
            sleeping.store(0, Ordering.Release)
        }
        if n < 0 {
            let e = Error.lastOsError()
            if e.kind() != ErrorKind.Interrupted {
                panic("the I/O reactor failed: {e}")
            }
            return 0
        }
        var dispatched: uint = 0
        var i: uint = 0
        while i < n as uint {
            let (token, bits) = decodeEvent(&events, i)
            if token != WAKE_TOKEN && token != 0 && bits != 0 {
                let entry = unsafe { &*(token as uint as *const IoEntry) }
                entry.setReady(bits)
                dispatched += 1
            }
            i += 1
        }
        dispatched
    }
}

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
func waitEvents(poller: c_int, events: &mut [uint8; 4096], block: bool) -> c_int {
    if block {
        unsafe { kevent(poller, 0 as *const uint8, 0, events.asMutPtr(), (4096 / KEVENT_SIZE) as c_int, 0 as *const uint8) }
    } else {
        var zeroTs: [int64; 2] = [0, 0]
        unsafe { kevent(poller, 0 as *const uint8, 0, events.asMutPtr(), (4096 / KEVENT_SIZE) as c_int, zeroTs.asPtr() as *const uint8) }
    }
}

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
func decodeEvent(events: &[uint8; 4096], i: uint) -> (uint64, uint) {
    let at = i * KEVENT_SIZE
    let filter = ((events[at + 8] as uint16) | ((events[at + 9] as uint16) << 8)) as int16
    let flags = (events[at + 10] as uint16) | ((events[at + 11] as uint16) << 8)
    let token = readU64Le(events, at + 24)
    if filter == EVFILT_USER {
        return (WAKE_TOKEN, 0)
    }
    let bits = if (flags & EV_ERROR) != 0 {
        READABLE | WRITABLE
    } else if filter == EVFILT_READ {
        READABLE
    } else if filter == EVFILT_WRITE {
        WRITABLE
    } else {
        0
    }
    (token, bits)
}

/// After a task starts waiting on a descriptor. Windows' poller watches
/// only descriptors with waiters, so one blocked in `WSAPoll` is woken to
/// watch this one too; kqueue and epoll already watch every descriptor.
@cfg(not(target_os = "windows"))
func waiterAdded(r: &Reactor) {}

@cfg(target_os = "windows")
func waiterAdded(r: &Reactor) {
    wakeSpecificReactor(r)
}

// ---------------------------------------------------------------------------
// WSAPoll (Windows)
// ---------------------------------------------------------------------------
//
// WSAPoll is level-triggered, so each wait polls only the registered sockets
// that have a task waiting (a waker in their slot), for the ways they wait;
// waking a task empties its slot, so a socket that stays ready isn't
// reported again until a task waits on it again: kqueue's `EV_CLEAR` and
// epoll's `EPOLLET`, near enough. A wakeup is a byte sent to a loopback UDP
// socket in the poll set.

@cfg(target_os = "windows")
const POLLRDNORM: int16 = 0x100
@cfg(target_os = "windows")
const POLLWRNORM: int16 = 0x10
@cfg(target_os = "windows")
const POLLERR: int16 = 0x1
@cfg(target_os = "windows")
const POLLHUP: int16 = 0x2
@cfg(target_os = "windows")
const POLLNVAL: int16 = 0x4
@cfg(target_os = "windows")
const WSAENOTSOCK: int32 = 10038

/// `WSAPOLLFD`.
@cfg(target_os = "windows")
@repr(C)
struct PollFd {
    fd: uint64
    events: int16
    revents: int16
}

@cfg(target_os = "windows")
struct PlatformBackend {
    /// The registered sockets and their entries' tokens.
    sockets: SyncMutex<Vec<(c_int, uint64)>>
    /// The wakeup socket: UDP, non-blocking, connected to itself.
    wakeSock: uint64
}

@cfg(target_os = "windows")
implement Drop for PlatformBackend {
    func drop(&mut self) {
        let _ = unsafe { sys.closesocket(self.wakeSock) }
    }
}

@cfg(target_os = "windows")
implement PlatformBackend {
    func new() -> Option<PlatformBackend> {
        sys.wsaInit()
        // AF_INET, SOCK_DGRAM, IPPROTO_UDP
        let sock = unsafe { sys.socket(2, 2, 17) }
        if sock == sys.INVALID_SOCKET {
            return Option.None
        }
        // 127.0.0.1, any port; then connect to wherever that is.
        var addr: [uint8; 16] = [2, 0, 0, 0, 127, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0]
        var len: c_int = 16
        var nonblocking: uint32 = 1
        let ok = unsafe { sys.bind(sock, addr.asPtr(), 16) } == 0
            && unsafe { sys.getsockname(sock, addr.asMutPtr(), &mut len as *mut c_int) } == 0
            && unsafe { sys.connect(sock, addr.asPtr(), 16) } == 0
            && unsafe { sys.ioctlsocket(sock, sys.FIONBIO, &mut nonblocking as *mut uint32) } == 0
        if !ok {
            let _ = unsafe { sys.closesocket(sock) }
            return Option.None
        }
        Option.Some(PlatformBackend { sockets: SyncMutex.new(Vec.new()), wakeSock: sock })
    }

    func needsWakeOnAdd(&self) -> bool { false }

    func addFd(&self, fd: c_int, token: uint64) -> c_int {
        self.sockets.lock().push((fd, token))
        0
    }

    func addWriteFd(&self, _fd: c_int, _token: uint64) {}

    func removeFd(&self, fd: c_int, token: uint64, _hasWrite: bool) {
        var list = self.sockets.lock()
        var i: uint = 0
        while i < list.len() {
            if list[i].1 == token {
                let _ = list.swapRemove(i)
                return
            }
            i += 1
        }
    }

    func triggerWake(&self) {
        let b: [uint8; 1] = [1]
        let _ = unsafe { sys.send(self.wakeSock, b.asPtr(), 1, 0) }
    }

    func waitAndDispatch(&self, block: bool, sleeping: &AtomicUint) -> uint {
        var fds: Vec<PollFd> = Vec.new()
        var tokens: Vec<uint64> = Vec.new()
        fds.push(PollFd { fd: self.wakeSock, events: POLLRDNORM, revents: 0 })
        tokens.push(WAKE_TOKEN)
        {
            let list = self.sockets.lock()
            for (fd, token) in list.iter() {
                // The entry stays alive until the next wait: a removed
                // one's reference is dropped only then.
                let entry = unsafe { &*(*token as uint as *const IoEntry) }
                var events: int16 = 0
                if (entry.readWakers.state.load(Ordering.Acquire) & SLOT_NONEMPTY) != 0 {
                    events = events | POLLRDNORM
                }
                if (entry.writeWakers.state.load(Ordering.Acquire) & SLOT_NONEMPTY) != 0 {
                    events = events | POLLWRNORM
                }
                if events != 0 {
                    fds.push(PollFd { fd: *fd as uint64, events, revents: 0 })
                    tokens.push(*token)
                }
            }
        }
        let n = unsafe { sys.WSAPoll(fds.asMutPtr() as *mut uint8, fds.len() as uint32, if block { -1 } else { 0 }) }
        if block {
            sleeping.store(0, Ordering.Release)
        }
        if n < 0 {
            let e = Error.lastOsError()
            // Another thread can deregister and close a socket in this
            // snapshot after the list lock is released; WSAPoll then fails
            // the whole set with WSAENOTSOCK (10038), where kqueue and epoll
            // just drop a closed descriptor. The socket is already out of
            // `sockets`, so the next wait polls a fresh snapshot without it.
            let retry = match e.rawOsError() {
                Option.Some(code) => code == WSAENOTSOCK
                Option.None => false
            }
            if !retry && e.kind() != ErrorKind.Interrupted {
                panic("the I/O reactor failed: {e}")
            }
            return 0
        }
        var dispatched: uint = 0
        var i: uint = 0
        while i < fds.len() {
            let rev = fds[i].revents
            if rev != 0 {
                if tokens[i] == WAKE_TOKEN {
                    var buf: [uint8; 64] = [0; 64]
                    while unsafe { sys.recv(self.wakeSock, buf.asMutPtr(), 64, 0) } > 0 {}
                } else {
                    var bits: uint = 0
                    if (rev & (POLLRDNORM | POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        bits = bits | READABLE
                    }
                    if (rev & (POLLWRNORM | POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        bits = bits | WRITABLE
                    }
                    let entry = unsafe { &*(tokens[i] as uint as *const IoEntry) }
                    entry.setReady(bits)
                    dispatched += 1
                }
            }
            i += 1
        }
        dispatched
    }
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
    func eventfd(initval: uint32, flags: c_int) -> c_int
    func read(fd: c_int, buf: *mut uint8, count: uint) -> int
    func write(fd: c_int, buf: *const uint8, count: uint) -> int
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
struct PlatformBackend {
    epollFd: c_int
    wakeFd: c_int
    uring: Option<UringPoller>
}

@cfg(any(target_os = "linux", target_os = "android"))
implement Drop for PlatformBackend {
    func drop(&mut self) {
        if self.epollFd >= 0 {
            let _ = unsafe { close(self.epollFd) }
        }
        if self.wakeFd >= 0 {
            let _ = unsafe { close(self.wakeFd) }
        }
    }
}

@cfg(any(target_os = "linux", target_os = "android"))
implement PlatformBackend {
    /// Prefers `io_uring` (batched multishot poll) and silently falls back to
    /// `epoll` when `io_uring_setup` is unavailable or blocked by seccomp.
    func new() -> Option<PlatformBackend> {
        let wfd = unsafe { eventfd(0, 0x80800) } // EFD_CLOEXEC | EFD_NONBLOCK
        match UringPoller.tryNew(wfd) {
            Option.Some(u) => {
                return Option.Some(PlatformBackend {
                    epollFd: -1,
                    wakeFd: wfd,
                    uring: Option.Some(u),
                })
            }
            Option.None => {}
        }
        let epfd = unsafe { epollCreate1(0x80000) } // EPOLL_CLOEXEC
        if epfd < 0 {
            if wfd >= 0 {
                let _ = unsafe { close(wfd) }
            }
            return Option.None
        }
        if wfd >= 0 {
            var ev: [uint8; 16] = [0; 16]
            let events = EPOLLIN | EPOLLET
            var k: uint = 0
            while k < 4 {
                ev[k] = (events >> (8 * k as uint32)) as uint8
                k += 1
            }
            k = 0
            while k < 8 {
                ev[EPOLL_DATA + k] = (WAKE_TOKEN >> (8 * k as uint64)) as uint8
                k += 1
            }
            let _ = unsafe { epollCtl(epfd, 1, wfd, ev.asMutPtr()) }
        }
        Option.Some(PlatformBackend {
            epollFd: epfd,
            wakeFd: wfd,
            uring: Option.None,
        })
    }

    func needsWakeOnAdd(&self) -> bool { self.uring.isSome() }

    func addFd(&self, fd: c_int, token: uint64) -> c_int {
        match &self.uring {
            Option.Some(u) => u.submitPollAdd(fd, token, EPOLLIN | EPOLLOUT | EPOLLRDHUP)
            Option.None => {
                var ev: [uint8; 16] = [0; 16]
                let events = EPOLLIN | EPOLLOUT | EPOLLRDHUP | EPOLLET
                var k: uint = 0
                while k < 4 {
                    ev[k] = (events >> (8 * k as uint32)) as uint8
                    k += 1
                }
                k = 0
                while k < 8 {
                    ev[EPOLL_DATA + k] = (token >> (8 * k as uint64)) as uint8
                    k += 1
                }
                unsafe { epollCtl(self.epollFd, 1, fd, ev.asMutPtr()) } // EPOLL_CTL_ADD
            }
        }
    }

    func addWriteFd(&self, _fd: c_int, _token: uint64) {}

    func removeFd(&self, fd: c_int, token: uint64, _hasWrite: bool) {
        match &self.uring {
            Option.Some(u) => u.submitPollRemove(token)
            Option.None => {
                var ev: [uint8; 16] = [0; 16]
                let _ = unsafe { epollCtl(self.epollFd, 2, fd, ev.asMutPtr()) } // EPOLL_CTL_DEL
            }
        }
    }

    func triggerWake(&self) {
        if self.wakeFd >= 0 {
            let one: uint64 = 1
            let _ = unsafe { write(self.wakeFd, &one as *const uint64 as *const uint8, 8) }
        }
    }

    func waitAndDispatch(&self, block: bool, sleeping: &AtomicUint) -> uint {
        match &self.uring {
            Option.Some(u) => {
                let dispatched = u.waitAndDispatch(self.wakeFd, block)
                if block {
                    sleeping.store(0, Ordering.Release)
                }
                dispatched
            }
            Option.None => {
                var events: [uint8; 4096] = [0; 4096]
                let n = waitEvents(self.epollFd, &mut events, block)
                if block {
                    sleeping.store(0, Ordering.Release)
                }
                if n < 0 {
                    let e = Error.lastOsError()
                    if e.kind() != ErrorKind.Interrupted {
                        panic("the I/O reactor failed: {e}")
                    }
                    return 0
                }
                var dispatched: uint = 0
                var i: uint = 0
                while i < n as uint {
                    let (token, bits) = decodeEvent(&events, i)
                    if token == WAKE_TOKEN {
                        drainWake(self.wakeFd)
                    } else if token != 0 && bits != 0 {
                        let entry = unsafe { &*(token as uint as *const IoEntry) }
                        entry.setReady(bits)
                        dispatched += 1
                    }
                    i += 1
                }
                dispatched
            }
        }
    }
}

@cfg(any(target_os = "linux", target_os = "android"))
func drainWake(wakeFd: c_int) {
    if wakeFd >= 0 {
        var val: uint64 = 0
        let _ = unsafe { read(wakeFd, &mut val as *mut uint64 as *mut uint8, 8) }
    }
}

@cfg(any(target_os = "linux", target_os = "android"))
func waitEvents(poller: c_int, events: &mut [uint8; 4096], block: bool) -> c_int {
    let timeoutMs: c_int = if block { -1 } else { 0 }
    unsafe { epollWait(poller, events.asMutPtr(), (4096 / EPOLL_EVENT_SIZE) as c_int, timeoutMs) }
}

@cfg(any(target_os = "linux", target_os = "android"))
func decodeEvent(events: &[uint8; 4096], i: uint) -> (uint64, uint) {
    let at = i * EPOLL_EVENT_SIZE
    let flags = (events[at] as uint32) | ((events[at + 1] as uint32) << 8) | ((events[at + 2] as uint32) << 16) | ((events[at + 3] as uint32) << 24)
    let d = at + EPOLL_DATA
    var token: uint64 = 0
    var k: uint = 0
    while k < 8 {
        token = token | ((events[d + k] as uint64) << (8 * k as uint64))
        k += 1
    }
    var bits: uint = 0
    if (flags & (EPOLLIN | EPOLLRDHUP | EPOLLHUP | EPOLLERR)) != 0 { bits = bits | READABLE }
    if (flags & (EPOLLOUT | EPOLLHUP | EPOLLERR)) != 0 { bits = bits | WRITABLE }
    (token, bits)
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
/// let n = ready.io(Interest.Read, func() -> (uint, error<io.Error>) { readSome(fd, &mut buf)? }).await?
/// ```
public struct Readiness {
    entry: Arc<IoEntry>
    /// Reactor-owned raw `Arc<IoEntry>` pointer placed in `udata` / `epoll.data`.
    reactorRaw: uint
    /// Thread-local reactor this descriptor belongs to (`None` = process-wide).
    localReactor: Option<Arc<Reactor>>
}

implement Readiness {
    /// Registers `fd`, which must be in non-blocking mode, on the current
    /// thread-local reactor (when inside `task.runLocal`) or on std's
    /// process-wide reactor.
    public func register(fd: c_int) -> (Readiness, error<Error>) {
        let localPtr = unsafe { LOCAL_REACTOR }
        let localReactor: Option<Arc<Reactor>> = if localPtr != 0 {
            unsafe { Arc<Reactor>.incrementStrongOpaque(localPtr as *const ()) }
            Option.Some(unsafe { Arc.fromRawOpaque(localPtr as *const ()) })
        } else {
            Option.None
        }
        let entry = Arc.new(IoEntry {
            fd,
            // Assume ready: the first attempt finds out.
            state: AtomicUint.new(READABLE | WRITABLE),
            closed: AtomicUint.new(0),
            writeReg: AtomicUint.new(0),
            readWakers: WakerSlot.new(),
            writeWakers: WakerSlot.new(),
        })
        let reactorRaw = Arc.intoRawOpaque(Clone.clone(&entry)) as uint
        let addRc = match &localReactor {
            Option.Some(r) => {
                let rc = r.backend.addFd(fd, reactorRaw as uint64)
                if rc >= 0 && r.backend.needsWakeOnAdd() {
                    wakeSpecificReactor(&**r)
                }
                rc
            }
            Option.None => {
                let r = reactor()
                let rc = r.backend.addFd(fd, reactorRaw as uint64)
                if rc >= 0 && r.backend.needsWakeOnAdd() {
                    wakeSpecificReactor(r)
                }
                rc
            }
        }
        if addRc < 0 {
            let e = Error.lastOsError()
            let _reclaim: Arc<IoEntry> = unsafe { Arc.fromRawOpaque(reactorRaw as *const ()) }
            return (nil, e)
        }
        Readiness { entry, reactorRaw, localReactor }
    }

    func owner(&self) -> &Reactor {
        match &self.localReactor {
            Option.Some(r) => &**r
            Option.None => reactor()
        }
    }

    /// The registered descriptor.
    public func fd(&self) -> c_int { self.entry.fd }

    /// Runs `op` until it doesn't fail with `WouldBlock`, waiting for
    /// `interest` between attempts. `Pending` means the reactor will wake
    /// this task when `op` may succeed.
    public func pollIo<T, F: FnMut() -> (T, error<Error>)>(&self, interest: Interest, cx: &mut Context, var op: F) -> Poll<Result<T>> {
        let want = bit(interest)
        let e = &self.entry
        loop {
            let s = e.state.load(Ordering.Acquire)
            if (s & want) == 0 {
                if interest == Interest.Write && e.writeReg.load(Ordering.Acquire) == 0 {
                    if e.writeReg.compareExchange(0, 1, Ordering.AcqRel, Ordering.Acquire).isOk() {
                        self.owner().backend.addWriteFd(e.fd, self.reactorRaw as uint64)
                    }
                }
                e.wait(interest, cx.waker())
                waiterAdded(self.owner())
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
    public func io<a, T, F: FnMut() -> (T, error<Error>)>(&a self, interest: Interest, op: F) -> IoFuture<a, T, F> {
        IoFuture { readiness: self, interest, op }
    }
}

implement Drop for Readiness {
    func drop(&mut self) {
        let r = self.owner()
        self.entry.closed.store(1, Ordering.Release)
        let hasWrite = self.entry.writeReg.load(Ordering.Acquire) != 0
        r.backend.removeFd(self.entry.fd, self.reactorRaw as uint64, hasWrite)
        {
            var drops = r.incomingDrops.lock()
            drops.push(self.reactorRaw)
            r.hasDrops.store(1, Ordering.Release)
        }
    }
}

implement Debug for Readiness {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        let fd = self.entry.fd
        f.debugStruct("Readiness").field("fd", &fd).finish()?
    }
}

/// The future from `Readiness.io`.
public struct IoFuture<a, T, F> {
    readiness: &a Readiness
    interest: Interest
    op: F
}

implement<a, T, F> Unpin for IoFuture<a, T, F> {}

implement<a, T, F: FnMut() -> (T, error<Error>)> Future for IoFuture<a, T, F> {
    type Output = Result<T>

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<Result<T>> {
        let this = unsafe { self.getUncheckedMut() }
        let op = &mut this.op
        this.readiness.pollIo(this.interest, cx, func() -> (T, error<Error>) { op()? })
    }
}
