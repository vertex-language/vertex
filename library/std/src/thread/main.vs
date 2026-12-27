// Which thread is the main one: `thread.isMain()` and the `MainThread` proof
// token. The main thread is the process's first thread, the one the OS hands
// to UI frameworks (AppKit, UIKit, Win32 message loops).

package thread

import { Option } from "core/option"
import { Result } from "core/result"
import { Copy, PhantomData } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { AtomicUint, Ordering } from "core/sync/atomic"

@cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))
unsafe extern "C" {
    @linkName("pthread_main_np")
    func mainThreadPthreadMainNp() -> c_int
}

@cfg(any(target_os = "linux", target_os = "android"))
unsafe extern "C" {
    @linkName("getpid")
    func mainThreadGetpid() -> c_int
    @linkName("syscall")
    func mainThreadSyscall(number: int, ...) -> int
}

@cfg(target_os = "windows")
unsafe extern "C" {
    @linkName("GetCurrentThreadId")
    func mainThreadGetCurrentThreadId() -> uint32
}

@cfg(target_os = "windows")
static WIN_MAIN_TID: AtomicUint = AtomicUint.new(0)

@cfg(all(any(target_os = "linux", target_os = "android"), target_arch = "x86_64"))
const SYS_GETTID: int = 186

@cfg(all(any(target_os = "linux", target_os = "android"), not(target_arch = "x86_64")))
const SYS_GETTID: int = 178

/// Returns `true` if the calling thread is the process's main thread.
@cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))
public func isMain() -> bool {
    unsafe { mainThreadPthreadMainNp() != 0 }
}

/// Returns `true` if the calling thread is the process's main thread.
@cfg(any(target_os = "linux", target_os = "android"))
public func isMain() -> bool {
    let pid = unsafe { mainThreadGetpid() as int }
    let tid = unsafe { mainThreadSyscall(SYS_GETTID) }
    pid == tid
}

/// Records the calling thread as main: the Windows entry point calls it
/// first thing.
@cfg(target_os = "windows")
internal func markMainThread() {
    let tid = unsafe { mainThreadGetCurrentThreadId() as uint }
    WIN_MAIN_TID.store(tid, Ordering.Release)
}

/// Returns `true` if the calling thread is the process's main thread.
///
/// Windows has no direct query: the entry point records it, and without
/// std's entry point the first thread to ask is taken as main.
@cfg(target_os = "windows")
public func isMain() -> bool {
    let tid = unsafe { mainThreadGetCurrentThreadId() as uint }
    let stored = WIN_MAIN_TID.load(Ordering.Acquire)
    if stored != 0 {
        return stored == tid
    }
    match WIN_MAIN_TID.compareExchange(0, tid, Ordering.AcqRel, Ordering.Acquire) {
        Result.Ok(_) => true
        Result.Err(prev) => prev == tid
    }
}

/// Zero-sized proof that the caller is on the main thread (Rust's
/// `objc2::MainThreadMarker`). Neither `Send` nor `Sync`, so it can't reach
/// another thread. Main-thread-only APIs, such as `darwin/appkit` constructors, take
/// one.
public struct MainThread {
    _notSendSync: PhantomData<*mut ()>
}

implement Copy for MainThread {}

implement Clone for MainThread {
    func clone(&self) -> MainThread { *self }
}

implement PartialEq for MainThread {
    func eq(&self, _other: &MainThread) -> bool { true }
}

implement Eq for MainThread {}

implement Debug for MainThread {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("MainThread")?
    }
}

implement MainThread {
    /// Returns the proof when called on the main thread, or `None` elsewhere.
    public func current() -> Option<MainThread> {
        if isMain() {
            Option.Some(MainThread { _notSendSync: PhantomData })
        } else {
            Option.None
        }
    }
}
