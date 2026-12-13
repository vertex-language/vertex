/// Native OS threads (`std/thread`).
package thread

import { Option } from "core/option"
import { Result } from "core/result"
import { Copy, Send, Sync } from "core/marker"
import { PartialEq, Eq } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Clone } from "core/clone"
import { Drop, FnOnce } from "core/ops"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { null, nullMut } from "core/ptr"
import { UnsafeCell } from "core/cell"
import { AtomicBool, AtomicUint, Ordering } from "core/sync/atomic"
import { Duration } from "core/time"
import { Box } from "alloc/boxed"
import { String } from "alloc/string"
import { Vec } from "alloc/vec"
import { Arc } from "alloc/sync"
import { Error as IoError, Result as IoResult } from "std/io"
import { Mutex, Condition } from "std/sync"
import { sleepBlocking } from "std/time"
@cfg(target_os = "windows")
import "std/sys"

@cfg(not(any(target_os = "linux", target_os = "android")))
const SC_NPROCESSORS_ONLN: c_int = 58
@cfg(any(target_os = "linux", target_os = "android"))
const SC_NPROCESSORS_ONLN: c_int = 84

/// Room for a `pthread_attr_t` (64 bytes on macOS and 64-bit Linux).
@repr(C)
struct PthreadAttr {
    words: [uint64; 16]
}

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
unsafe extern "C" {
    func pthread_setname_np(name: *const uint8) -> c_int
}
@cfg(any(target_os = "linux", target_os = "android"))
unsafe extern "C" {
    @linkName("pthread_setname_np")
    func pthread_setname_np_linux(thread: uint64, name: *const uint8) -> c_int
    func pthread_self() -> uint64
}

/// The longest OS thread name, not counting the NUL: Linux allows 15 bytes,
/// macOS 63.
@cfg(not(any(target_os = "linux", target_os = "android")))
const OS_NAME_MAX: uint = 63
@cfg(any(target_os = "linux", target_os = "android"))
const OS_NAME_MAX: uint = 15

/// Names the calling thread for debuggers and tools.
@cfg(target_os = "windows")
func setOsThreadName(name: &string) {
    let wide = sys.toWide(name)
    let _ = unsafe { sys.SetThreadDescription(sys.GetCurrentThread(), wide.asPtr()) }
}

/// Names the calling thread for debuggers and `ps`.
@cfg(not(target_os = "windows"))
func setOsThreadName(name: &string) {
    let bytes = name.asBytes()
    var n = bytes.len()
    if n > OS_NAME_MAX {
        n = OS_NAME_MAX
        // Don't cut a character in half.
        while n > 0 && (bytes[n] & 0xC0) == 0x80 {
            n -= 1
        }
    }
    var buf: Vec<uint8> = Vec.withCapacity(n + 1)
    var i: uint = 0
    while i < n {
        buf.push(bytes[i])
        i += 1
    }
    buf.push(0)
    setOsThreadNameRaw(buf.asPtr())
}

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
func setOsThreadNameRaw(name: *const uint8) {
    let _ = unsafe { pthread_setname_np(name) }
}

@cfg(any(target_os = "linux", target_os = "android"))
func setOsThreadNameRaw(name: *const uint8) {
    let _ = unsafe { pthread_setname_np_linux(pthread_self(), name) }
}

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func pthread_create(
        thread: *mut uint64,
        attr: *const uint8,
        startRoutine: extern "C" func(*mut ()) -> *mut (),
        arg: *mut ()
    ) -> c_int
    func pthread_join(thread: uint64, retval: *mut *mut ()) -> c_int
    func pthread_detach(thread: uint64) -> c_int
    func pthread_attr_init(attr: *mut PthreadAttr) -> c_int
    func pthread_attr_setstacksize(attr: *mut PthreadAttr, size: uint) -> c_int
    func pthread_attr_destroy(attr: *mut PthreadAttr) -> c_int
    func sched_yield() -> c_int
    func sysconf(name: c_int) -> int
}

// Windows: threads are `CreateThread` handles. The start routine is
// called the same way (one pointer argument), and what it returns becomes
// the thread's exit code, which nothing reads.
@cfg(target_os = "windows")
unsafe extern "C" {
    @linkName("CreateThread")
    func createThread(
        attrs: *const uint8,
        stackSize: uint,
        startRoutine: extern "C" func(*mut ()) -> *mut (),
        arg: *mut (),
        flags: uint32,
        threadId: *mut uint32
    ) -> int
}

/// `STACK_SIZE_PARAM_IS_A_RESERVATION`: the size is the stack's reserve,
/// committed as it grows, like a pthread stack.
@cfg(target_os = "windows")
const STACK_SIZE_PARAM_IS_A_RESERVATION: uint32 = 0x10000

@cfg(target_os = "windows")
unsafe func pthread_attr_init(attr: *mut PthreadAttr) -> c_int { 0 }
@cfg(target_os = "windows")
unsafe func pthread_attr_destroy(attr: *mut PthreadAttr) -> c_int { 0 }
@cfg(target_os = "windows")
unsafe func pthread_attr_setstacksize(attr: *mut PthreadAttr, size: uint) -> c_int {
    unsafe { (*attr).words[0] = size as uint64 }
    0
}
@cfg(target_os = "windows")
unsafe func pthread_create(
    thread: *mut uint64,
    attr: *const uint8,
    startRoutine: extern "C" func(*mut ()) -> *mut (),
    arg: *mut ()
) -> c_int {
    let stack = unsafe { (*(attr as *const PthreadAttr)).words[0] } as uint
    var tid: uint32 = 0
    let h = unsafe { createThread(null<uint8>(), stack, startRoutine, arg, STACK_SIZE_PARAM_IS_A_RESERVATION, &mut tid as *mut uint32) }
    if h == 0 {
        return sys.lastError()
    }
    unsafe { *thread = h as uint64 }
    0
}
@cfg(target_os = "windows")
unsafe func pthread_join(thread: uint64, retval: *mut *mut ()) -> c_int {
    if unsafe { sys.WaitForSingleObject(thread as sys.Handle, sys.INFINITE) } != sys.WAIT_OBJECT_0 {
        return sys.lastError()
    }
    let _ = unsafe { sys.CloseHandle(thread as sys.Handle) }
    0
}
@cfg(target_os = "windows")
unsafe func pthread_detach(thread: uint64) -> c_int {
    let _ = unsafe { sys.CloseHandle(thread as sys.Handle) }
    0
}
@cfg(target_os = "windows")
unsafe func sched_yield() -> c_int {
    let _ = unsafe { sys.SwitchToThread() }
    0
}
@cfg(target_os = "windows")
unsafe func sysconf(name: c_int) -> int {
    // ALL_PROCESSOR_GROUPS: every logical processor, past 64 too.
    unsafe { sys.GetActiveProcessorCount(0xFFFF) as int }
}

/// Error returned when a thread fails to join.
public struct ThreadError {
    code: int32
}

implement Debug for ThreadError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("ThreadError { code: ")?;
        Debug.fmt(&self.code, f)?;
        f.writeStr(" }")
    }
}

implement Display for ThreadError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("thread operation failed (code ")?;
        Display.fmt(&self.code, f)?;
        f.writeChar(')')
    }
}

// ---------------------------------------------------------------------------
// Thread handles and IDs
// ---------------------------------------------------------------------------

/// A unique identifier for a running thread. The main thread is
/// `ThreadId(1)`; IDs are never reused.
public struct ThreadId {
    value: uint64
}

implement Clone for ThreadId {
    func clone(&self) -> ThreadId {
        ThreadId { value: self.value }
    }
}

implement Copy for ThreadId {}

implement PartialEq for ThreadId {
    func eq(&self, other: &ThreadId) -> bool {
        self.value == other.value
    }
}

implement Eq for ThreadId {}

implement Hash for ThreadId {
    func hash<H: Hasher>(&self, state: &mut H) {
        self.value.hash(state)
    }
}

implement Debug for ThreadId {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("ThreadId(")?;
        Debug.fmt(&self.value, f)?;
        f.writeChar(')')
    }
}

/// The next ID to hand out; 1 is the main thread's.
static NEXT_ID: AtomicUint = AtomicUint.new(2)

implement ThreadId {
    func next() -> ThreadId {
        ThreadId { value: NEXT_ID.fetchAdd(1, Ordering.Relaxed) as uint64 }
    }
}

struct ThreadInner {
    name: Option<String>
    id: ThreadId
    /// Whether an `unpark` is waiting to be consumed by `park`.
    token: Mutex<bool>
    unparked: Condition
}

/// A handle to a thread: its name and ID, and a way to wake it from `park`.
/// Cloning it is cheap; every clone refers to the same thread.
public struct Thread {
    inner: Arc<ThreadInner>
}

unsafe implement Send for ThreadInner {}
unsafe implement Sync for ThreadInner {}

implement Thread {
    func create(name: Option<String>, id: ThreadId) -> Thread {
        Thread {
            inner: Arc.new(ThreadInner {
                name,
                id,
                token: Mutex.new(false),
                unparked: Condition.new(),
            }),
        }
    }

    /// The thread's name: `"main"` for the main thread, `None` for a thread
    /// spawned without one.
    public func name(&self) -> Option<&string> {
        match &self.inner.name {
            Option.Some(n) => Option.Some(n.asStr())
            Option.None => Option.None
        }
    }

    /// The thread's unique ID.
    public func id(&self) -> ThreadId {
        self.inner.id
    }

    /// Wakes the thread if it's blocked in `park`, or makes its next `park`
    /// return at once.
    public func unpark(&self) {
        var token = self.inner.token.lock()
        *token = true
        self.inner.unparked.notifyOne()
    }
}

implement Clone for Thread {
    func clone(&self) -> Thread {
        Thread { inner: self.inner.clone() }
    }
}

implement Debug for Thread {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("Thread { id: ")?;
        Debug.fmt(&self.inner.id, f)?;
        f.writeStr(", name: ")?;
        Debug.fmt(&self.name(), f)?;
        f.writeStr(", .. }")
    }
}

/// The running thread's `Thread`, as an `Arc` raw pointer; 0 until it's
/// first asked for on the main thread.
@threadLocal
static var CURRENT: uint = 0

/// Once set, `MAIN_THREAD` holds the main thread's `Arc<ThreadInner>`.
static MAIN_STATE: AtomicUint = AtomicUint.new(0)
static MAIN_PTR: AtomicUint = AtomicUint.new(0)

func setCurrent(thread: Thread) {
    unsafe { CURRENT = Arc.intoRawOpaque(thread.inner) as uint }
}

/// Drops the thread-local handle as a thread exits.
func clearCurrent() {
    let raw = unsafe { CURRENT }
    unsafe { CURRENT = 0 }
    if raw != 0 {
        let _inner: Arc<ThreadInner> = unsafe { Arc.fromRawOpaque(raw as *const ()) }
    }
}

/// The main thread's handle, made on first use. Threads that `std/thread`
/// didn't start also see it, as no one gave them a handle of their own.
func mainThread() -> Thread {
    if MAIN_STATE.load(Ordering.Acquire) == 2 {
        let raw = MAIN_PTR.load(Ordering.Acquire)
        let arc: Arc<ThreadInner> = unsafe { Arc.fromRawOpaque(raw as *const ()) }
        let copy = arc.clone()
        let _ = Arc.intoRawOpaque(arc)
        return Thread { inner: copy }
    }
    match MAIN_STATE.compareExchange(0, 1, Ordering.AcqRel, Ordering.Acquire) {
        Result.Ok(_) => {
            let t = Thread.create(Option.Some(String.from("main")), ThreadId { value: 1 })
            MAIN_PTR.store(Arc.intoRawOpaque(t.inner.clone()) as uint, Ordering.Release)
            MAIN_STATE.store(2, Ordering.Release)
            t
        }
        Result.Err(_) => {
            while MAIN_STATE.load(Ordering.Acquire) != 2 {
                yieldNow()
            }
            mainThread()
        }
    }
}

/// A handle to the calling thread.
public func current() -> Thread {
    let raw = unsafe { CURRENT }
    if raw == 0 {
        return mainThread()
    }
    let arc: Arc<ThreadInner> = unsafe { Arc.fromRawOpaque(raw as *const ()) }
    let copy = arc.clone()
    let _ = Arc.intoRawOpaque(arc)
    Thread { inner: copy }
}

/// Blocks until another thread calls `unpark` on this thread's handle, or
/// returns at once if one already did. It can also wake spuriously, so call
/// it in a loop that checks a condition.
public func park() {
    let me = current()
    var token = me.inner.token.lock()
    while !*token {
        token = me.inner.unparked.wait(token)
    }
    *token = false
}

/// Like `park`, but gives up after `dur`.
public func parkTimeout(dur: Duration) {
    let me = current()
    var token = me.inner.token.lock()
    if !*token {
        let (t, _) = me.inner.unparked.waitTimeout(token, dur)
        token = t
    }
    *token = false
}

// ---------------------------------------------------------------------------
// Spawning
// ---------------------------------------------------------------------------

/// Where a thread leaves its result for `join`.
struct Packet<T> {
    result: UnsafeCell<Option<T>>
    finished: AtomicBool
}

unsafe implement<T: Send> Send for Packet<T> {}
unsafe implement<T: Send> Sync for Packet<T> {}

/// Counts a scope's running threads so the scope can wait for them.
struct ScopeData {
    running: Mutex<uint>
    allDone: Condition
}

implement ScopeData {
    func increment(&self) {
        var n = self.running.lock()
        *n += 1
    }

    func decrement(&self) {
        var n = self.running.lock()
        *n -= 1
        if *n == 0 {
            self.allDone.notifyAll()
        }
    }

    func waitAll(&self) {
        var n = self.running.lock()
        while *n != 0 {
            n = self.allDone.wait(n)
        }
    }
}

/// Everything a new thread starts with.
struct ThreadStart<T, F> {
    thread: Thread
    packet: Arc<Packet<T>>
    scope: Option<Arc<ScopeData>>
    f: F
}

extern "C" func threadMain<T, F: FnOnce() -> T>(raw: *mut ()) -> *mut () {
    let start = Box.intoInner(unsafe { Box.fromRaw(raw as *mut ThreadStart<T, F>) })
    let ThreadStart { thread, packet, scope, f } = start
    match thread.name() {
        Option.Some(name) => setOsThreadName(name)
        Option.None => {}
    }
    setCurrent(thread)
    let value = f()
    unsafe { *packet.result.get() = Option.Some(value) }
    packet.finished.store(true, Ordering.Release)
    clearCurrent()
    match scope {
        Option.Some(data) => data.decrement()
        Option.None => {}
    }
    nullMut<()>()
}

/// The stack size of a spawned thread unless a `Builder` says otherwise:
/// 2 MiB, Rust's default.
const DEFAULT_STACK_SIZE: uint = 2097152

/// Rounds a requested stack size up to whole 16 KiB pages (a multiple of
/// the 4 KiB pages too), with a 64 KiB floor.
func roundStackSize(size: uint) -> uint {
    let page: uint = 16384
    let min: uint = 65536
    let s = if size < min { min } else { size }
    (s + page - 1) / page * page
}

func spawnInner<T, F: FnOnce() -> T>(
    name: Option<String>,
    stackSize: uint,
    scope: Option<Arc<ScopeData>>,
    f: F
) -> IoResult<JoinHandle<T>> {
    let thread = Thread.create(name, ThreadId.next())
    let packet: Arc<Packet<T>> = Arc.new(Packet {
        result: UnsafeCell.new(Option.None),
        finished: AtomicBool.new(false),
    })
    match &scope {
        Option.Some(data) => data.increment()
        Option.None => {}
    }
    let start = Box.new(ThreadStart {
        thread: thread.clone(),
        packet: packet.clone(),
        scope: scope.clone(),
        f,
    })
    let raw = Box.intoRaw(start) as *mut ()
    var attr = PthreadAttr { words: [0; 16] }
    let _ = unsafe { pthread_attr_init(&mut attr as *mut PthreadAttr) }
    let _ = unsafe { pthread_attr_setstacksize(&mut attr as *mut PthreadAttr, roundStackSize(stackSize)) }
    var tid: uint64 = 0
    let startFn: extern "C" func(*mut ()) -> *mut () = threadMain<T, F>
    let rc = unsafe {
        pthread_create(&mut tid as *mut uint64, &attr as *const PthreadAttr as *const uint8, startFn, raw)
    }
    let _ = unsafe { pthread_attr_destroy(&mut attr as *mut PthreadAttr) }
    if rc != 0 {
        let _reclaim = unsafe { Box.fromRaw(raw as *mut ThreadStart<T, F>) }
        match &scope {
            Option.Some(data) => data.decrement()
            Option.None => {}
        }
        return Result.Err(IoError.fromRawOsError(rc as int32))
    }
    Result.Ok(JoinHandle { native: tid, joined: false, thread, packet })
}

/// An owned permission to join on a thread (block on its termination).
/// Dropping it detaches the thread, which keeps running.
public struct JoinHandle<T> {
    native: uint64
    joined: bool
    thread: Thread
    packet: Arc<Packet<T>>
}

unsafe implement<T: Send> Send for JoinHandle<T> {}
unsafe implement<T: Send> Sync for JoinHandle<T> {}

implement<T> JoinHandle<T> {
    /// Waits for the thread to finish and returns its output.
    public func join(var self) -> Result<T, ThreadError> {
        var retval: *mut () = nullMut<()>()
        let rc = unsafe { pthread_join(self.native, &mut retval as *mut *mut ()) }
        self.joined = true
        if rc != 0 {
            return Result.Err(ThreadError { code: rc as int32 })
        }
        match unsafe { (*self.packet.result.get()).take() } {
            Option.Some(v) => Result.Ok(v)
            Option.None => Result.Err(ThreadError { code: -1 })
        }
    }

    /// The thread's handle.
    public func thread(&self) -> &Thread {
        &self.thread
    }

    /// Whether the thread has finished running its function (so `join`
    /// won't block for long).
    public func isFinished(&self) -> bool {
        self.packet.finished.load(Ordering.Acquire)
    }
}

implement<T> Drop for JoinHandle<T> {
    func drop(&mut self) {
        if !self.joined {
            let _ = unsafe { pthread_detach(self.native) }
            self.joined = true
        }
    }
}

/// Configures a thread before spawning it: its name and stack size.
///
/// ```vertex
/// let handle = thread.Builder.new().name("worker".toString()).spawn(func() { 7 })?
/// ```
public struct Builder {
    name: Option<String>
    stackSize: Option<uint>
}

implement Builder {
    /// A builder with no name and the default stack size (2 MiB).
    public func new() -> Builder {
        Builder { name: Option.None, stackSize: Option.None }
    }

    /// Names the thread. The name shows in panic messages and, cut to the
    /// OS limit, in debuggers.
    public func name(self, name: String) -> Builder {
        Builder { name: Option.Some(name), stackSize: self.stackSize }
    }

    /// Sets the thread's stack size in bytes, rounded up to whole pages.
    public func stackSize(self, size: uint) -> Builder {
        Builder { name: self.name, stackSize: Option.Some(size) }
    }

    /// Spawns the thread, or returns the OS error if it can't.
    public func spawn<T: Send + static, F: FnOnce() -> T + Send + static>(self, f: F) -> IoResult<JoinHandle<T>> {
        let size = self.stackSize.unwrapOr(DEFAULT_STACK_SIZE)
        spawnInner(self.name, size, Option.None, f)
    }

    /// Spawns a thread inside `scope`, which may borrow from outside it.
    public func spawnScoped<T: Send, F: FnOnce() -> T + Send>(self, scope: &Scope, f: F) -> IoResult<ScopedJoinHandle<T>> {
        let size = self.stackSize.unwrapOr(DEFAULT_STACK_SIZE)
        match spawnInner(self.name, size, Option.Some(scope.data.clone()), f) {
            Result.Ok(inner) => Result.Ok(ScopedJoinHandle { inner })
            Result.Err(e) => Result.Err(e)
        }
    }
}

/// Spawns a new OS thread, returning a `JoinHandle` for it. Panics if the
/// OS can't start one; `Builder.spawn` returns the error instead.
public func spawn<T: Send + static, F: FnOnce() -> T + Send + static>(f: F) -> JoinHandle<T> {
    match Builder.new().spawn(f) {
        Result.Ok(h) => h
        Result.Err(e) => panic("failed to spawn thread: {e}")
    }
}

/// Spawns a thread that runs `f` and isn't joined: `spawn` with the handle
/// dropped.
public func spawnDetached<F: FnOnce() + Send + static>(f: F) {
    let _ = spawn(f)
}

/// Spawns a detached thread with a name (for std's own threads: the task
/// runtime's workers and the timer).
internal func spawnNamed<F: FnOnce() + Send + static>(name: &string, f: F) {
    match Builder.new().name(String.from(name)).spawn(f) {
        Result.Ok(_) => {}
        Result.Err(e) => panic("failed to spawn thread: {e}")
    }
}

// ---------------------------------------------------------------------------
// Scoped threads
// ---------------------------------------------------------------------------

/// Threads spawned in a `scope`. They can borrow the caller's locals,
/// because `scope` doesn't return until every one of them has finished.
public struct Scope {
    data: Arc<ScopeData>
}

implement Scope {
    /// Spawns a thread that `scope` waits for. Unlike `thread.spawn`, the
    /// function can borrow from outside the scope.
    public func spawn<T: Send, F: FnOnce() -> T + Send>(&self, f: F) -> ScopedJoinHandle<T> {
        match spawnInner(Option.None, DEFAULT_STACK_SIZE, Option.Some(self.data.clone()), f) {
            Result.Ok(inner) => ScopedJoinHandle { inner }
            Result.Err(e) => panic("failed to spawn thread: {e}")
        }
    }
}

/// A handle to a thread spawned in a `scope`.
public struct ScopedJoinHandle<T> {
    inner: JoinHandle<T>
}

implement<T> ScopedJoinHandle<T> {
    /// Waits for the thread to finish and returns its output.
    public func join(self) -> Result<T, ThreadError> {
        self.inner.join()
    }

    /// The thread's handle.
    public func thread(&self) -> &Thread {
        self.inner.thread()
    }

    /// Whether the thread has finished running its function.
    public func isFinished(&self) -> bool {
        self.inner.isFinished()
    }
}

/// Runs `f` with a `Scope` for spawning threads that borrow from the
/// caller, then waits for all of them before returning `f`'s result.
///
/// ```vertex
/// var counts = [0, 0]
/// let words = ["a", "bb", "ccc"]
/// thread.scope(func(s) {
///     s.spawn(func() { println("{} words", words.len()) })
///     s.spawn(func() { counts[0] = words[2].len() })
/// })
/// ```
public func scope<T, F: for<a> FnOnce(&a Scope) -> T>(f: F) -> T {
    let s = Scope {
        data: Arc.new(ScopeData { running: Mutex.new(0), allDone: Condition.new() }),
    }
    let result = f(&s)
    s.data.waitAll()
    result
}

/// Puts the current thread to sleep for at least `dur`.
public func sleep(dur: Duration) {
    sleepBlocking(dur)
}

/// Cooperatively gives up a timeslice to the OS scheduler.
public func yieldNow() {
    let _ = unsafe { sched_yield() }
}

/// Returns an estimate of the default amount of parallelism a program should use.
public func availableParallelism() -> uint {
    let n = unsafe { sysconf(SC_NPROCESSORS_ONLN) }
    if n <= 0 { 1 } else { n as uint }
}
