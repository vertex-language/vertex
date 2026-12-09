// The main thread's executor: `spawnMain`, `onMain`, and the `MainLoop` hook a
// host event loop (`window`) uses to own the main thread.
//
// The main executor is an ordinary `LocalExecutor` that lives for the whole
// process. `blockOn` (so `async func main`) and `runLocal` use it when they
// run on the main thread, and `spawnMain` reaches it from any thread. How the
// main thread waits depends on what it is running: a `Parker` by default, the
// private reactor while it is in `runLocal`, or the host's `MainLoop` once one
// is installed.

package task

import { Option } from "core/option"
import { Result } from "core/result"
import { Send, Sync } from "core/marker"
import { Clone } from "core/clone"
import { Future } from "core/future"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { Arc } from "alloc/sync"
import { Mutex as SyncMutex, OnceLock } from "std/sync"
import { Instant } from "std/time"
import { isMain, MainThread as ThreadMainThread } from "std/thread"

/// A host event loop that owns the OS main thread (AppKit, Win32, Wayland,
/// UIKit, the browser). Install one with `setMainLoop`; the main executor
/// then waits in `park` instead of on its own, so OS events and main tasks
/// share the thread.
public trait MainLoop: Sync {
    /// Dispatches OS events until `wake()` is called or `deadline` passes.
    /// A `wake()` that comes before `park` must make it return at once.
    func park(&self, deadline: Option<Instant>)

    /// Ends `park` early. Called from any thread.
    func wake(&self)
}

/// The error from `setMainLoop` when a host loop is already installed.
public struct AlreadySet

implement Debug for AlreadySet {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("AlreadySet")
    }
}

implement Display for AlreadySet {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("a main loop is already installed")
    }
}

struct MainState {
    executor: Arc<LocalExecutor>
    parker: Arc<Parker>
    /// The private reactor while the main thread is inside `runLocal`.
    reactor: SyncMutex<Option<Arc<Reactor>>>
}

unsafe implement Send for MainState {}
unsafe implement Sync for MainState {}

static MAIN: OnceLock<MainState> = OnceLock.new()
static MAIN_LOOP: OnceLock<&static dyn MainLoop> = OnceLock.new()

func mainState() -> &static MainState {
    MAIN.getOrInit(func() {
        MainState {
            executor: LocalExecutor.new(Park.Main),
            parker: Parker.new(),
            reactor: SyncMutex.new(Option.None),
        }
    })
}

/// The process-wide main executor.
func mainExecutor() -> Arc<LocalExecutor> {
    mainState().executor.clone()
}

/// Wakes the main thread from wherever it is waiting.
func unparkMain() {
    match MAIN_LOOP.get() {
        Option.Some(host) => {
            host.wake()
            return
        }
        Option.None => {}
    }
    let st = mainState()
    let reactor = st.reactor.lock().clone()
    match reactor {
        Option.Some(r) => wakeSpecificReactor(&*r)
        Option.None => st.parker.unpark()
    }
    // A host installed while this ran parks in the host, not the parker.
    match MAIN_LOOP.get() {
        Option.Some(host) => host.wake()
        Option.None => {}
    }
}

/// Puts the main thread to sleep until `unparkMain`.
func parkMain() {
    match MAIN_LOOP.get() {
        Option.Some(host) => {
            // A wake sent to the parker just before the host arrived.
            if !mainState().parker.tryTake() {
                host.park(Option.None)
            }
        }
        Option.None => mainState().parker.park()
    }
}

/// `runLocal` on the main thread: wakes go to its reactor until it returns.
func enterMainReactor(r: &Arc<Reactor>) {
    if MAIN_LOOP.get().isSome() {
        panic("`task.runLocal` can't run on the main thread while a host loop owns it; use `task.blockOn`")
    }
    *mainState().reactor.lock() = Option.Some(r.clone())
}

func leaveMainReactor() {
    *mainState().reactor.lock() = Option.None
    // A wake that raced with leaving may have gone to the reactor.
    mainState().parker.unpark()
}

/// Installs the host loop that owns the main thread. `window` calls this
/// once, the first time it is used. Fails if a loop is already installed.
public func setMainLoop(host: &static dyn MainLoop) -> Result<(), AlreadySet> {
    match MAIN_LOOP.set(host) {
        Result.Ok(_) => {
            // The main thread may be asleep on its parker; move it to the host.
            mainState().parker.unpark()
            Result.Ok(())
        }
        Result.Err(_) => Result.Err(AlreadySet)
    }
}

/// Runs a `Send` future on the main thread, from any thread, and returns a
/// handle that `.await`s its output. It runs while the main thread is inside
/// the runtime: in `async func main`, `blockOn`, `runLocal`, or a host loop.
public func spawnMain<F: Future + Send + static>(fut: F) -> TaskHandle<F.Output>
where
    F.Output: Send
{
    let slot = newSlot()
    let task = spawnOnto(mainExecutor(), SpawnedTask { fut, slot: Clone.clone(&slot) })
    TaskHandle { slot, task: Option.Some(task) }
}

/// Runs `fut` on the main thread and awaits its output (Kotlin's
/// `withContext(Dispatchers.Main)`, Swift's `MainActor.run`). Works from
/// workers and from main itself.
public async func onMain<F: Future + Send + static>(fut: F) -> F.Output
where
    F.Output: Send
{
    spawnMain(fut).await
}

/// Deprecated: use `thread.isMain()`.
public func isMainThread() -> bool {
    isMain()
}

/// Deprecated: use `thread.MainThread`.
public type MainThread = ThreadMainThread
