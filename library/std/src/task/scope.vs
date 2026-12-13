// `task.scope`: structured concurrency. Child tasks may borrow from the
// caller; the scope waits for all of them, and the first child to fail
// cancels the rest.
//
// The children take turns on the scope's own task, as `task.join` does,
// rather than running on other worker threads. That's what lets them borrow
// (no `static` needed): they never outlive the scope's future. For work
// that should run in parallel on other CPUs, use `task.spawn` or
// `task.spawnBlocking`.
//
// `task.scopeLocal` is the same without the `Send` bound on children, for
// children that hold `!Send` values (a `window.Window`, Objective-C objects). Its
// future isn't `Send`, so it stays on the thread that awaits it.

package task

import { Option } from "core/option"
import { Result } from "core/result"
import { Send, Sync, Unpin, PhantomData } from "core/marker"
import { Drop, FnOnce } from "core/ops"
import { Pin } from "core/pin"
import { Future } from "core/future"
import { Poll, Context } from "core/task"
import { drop, take } from "core/mem"
import { Box } from "alloc/boxed"
import { Vec } from "alloc/vec"
import { Arc } from "alloc/sync"
import { Mutex as SyncMutex } from "std/sync"

/// A child future with its type erased. Polling it stores its value in its
/// handle's slot, or its error in the scope.
struct Child {
    fut: *mut ()
    /// Polls; `Ready(true)` if it succeeded, `Ready(false)` if it failed.
    pollFn: unsafe func(*mut (), &mut Context) -> Poll<bool>
    dropFn: unsafe func(*mut ())
}

unsafe implement Send for Child {}

implement Drop for Child {
    func drop(&mut self) {
        unsafe { (self.dropFn)(self.fut) }
    }
}

/// A child's future, where its output goes, and where an error goes.
struct ChildTask<T, E, F> {
    fut: F
    slot: Arc<SyncMutex<Option<T>>>
    error: Arc<SyncMutex<Option<E>>>
}

unsafe func pollChild<T, E, F: Future<Output = Result<T, E>>>(raw: *mut (), cx: &mut Context) -> Poll<bool> {
    let task = unsafe { &mut *(raw as *mut ChildTask<T, E, F>) }
    let fut = unsafe { Pin.newUnchecked(&mut task.fut) }
    match F.poll(fut, cx) {
        Poll.Ready(Result.Ok(v)) => {
            *task.slot.lock() = Option.Some(v)
            Poll.Ready(true)
        }
        Poll.Ready(Result.Err(e)) => {
            var first = task.error.lock()
            if first.isNone() {
                *first = Option.Some(e)
            }
            Poll.Ready(false)
        }
        Poll.Pending => Poll.Pending
    }
}

unsafe func dropChild<T, E, F>(raw: *mut ()) {
    let _boxed = unsafe { Box.fromRaw(raw as *mut ChildTask<T, E, F>) }
}

struct ScopeInner<E> {
    /// Children still running, in spawn order; `None` once one finishes or
    /// while it's being polled.
    children: SyncMutex<Vec<Option<Child>>>
    error: Arc<SyncMutex<Option<E>>>
}

/// What a `task.scope` function gets: `spawn` starts a child task.
public struct Scope<E> {
    inner: Arc<ScopeInner<E>>
}

unsafe implement<E: Send> Send for Scope<E> {}
unsafe implement<E: Send> Sync for Scope<E> {}

implement<E> Scope<E> {
    /// Starts a child task. It may borrow from outside the scope. If it
    /// fails, the scope cancels (drops) the other children and fails with
    /// its error. Its value is in the returned handle once the scope is done.
    public func spawn<T, F: Future<Output = Result<T, E>> + Send>(&self, fut: F) -> ScopeHandle<T> {
        spawnChild(&self.inner, fut)
    }
}

/// What a `task.scopeLocal` function gets: `spawn` starts a child task that
/// needn't be `Send`.
public struct LocalScope<E> {
    inner: Arc<ScopeInner<E>>
    _notSend: PhantomData<*mut ()>
}

implement<E> LocalScope<E> {
    /// Starts a child task, as `Scope.spawn` does, without requiring `Send`.
    public func spawn<T, F: Future<Output = Result<T, E>>>(&self, fut: F) -> ScopeHandle<T> {
        spawnChild(&self.inner, fut)
    }
}

func spawnChild<T, E, F: Future<Output = Result<T, E>>>(inner: &Arc<ScopeInner<E>>, fut: F) -> ScopeHandle<T> {
    let slot: Arc<SyncMutex<Option<T>>> = Arc.new(SyncMutex.new(Option.None))
    let task = Box.new(ChildTask { fut, slot: slot.clone(), error: inner.error.clone() })
    let child = Child {
        fut: Box.intoRaw(task) as *mut (),
        pollFn: pollChild<T, E, F>,
        dropFn: dropChild<T, E, F>,
    }
    inner.children.lock().push(Option.Some(child))
    ScopeHandle { slot }
}

func newInner<E>() -> Arc<ScopeInner<E>> {
    Arc.new(ScopeInner {
        children: SyncMutex.new(Vec.new()),
        error: Arc.new(SyncMutex.new(Option.None)),
    })
}

/// A child task's value, available once its scope has finished. A scope
/// function returns its handles (alone, in a tuple or in a `Vec`), and the
/// scope's result holds their values in the same shape.
public struct ScopeHandle<T> {
    slot: Arc<SyncMutex<Option<T>>>
}

unsafe implement<T: Send> Send for ScopeHandle<T> {}

/// What a scope function can return: handles, and tuples and `Vec`s of
/// them. `task.scope` gives back the same shape with each handle replaced
/// by its child's value.
public trait ScopeOutput {
    type Value

    func resolve(self) -> Self.Value
}

implement<T> ScopeOutput for ScopeHandle<T> {
    type Value = T

    func resolve(self) -> T {
        match self.slot.lock().take() {
            Option.Some(v) => v
            Option.None => panic("a `task.scope` handle was read before its child finished")
        }
    }
}

implement ScopeOutput for () {
    type Value = ()

    func resolve(self) -> () {}
}

implement<A: ScopeOutput, B: ScopeOutput> ScopeOutput for (A, B) {
    type Value = (A.Value, B.Value)

    func resolve(self) -> (A.Value, B.Value) {
        let (a, b) = self
        (a.resolve(), b.resolve())
    }
}

implement<A: ScopeOutput, B: ScopeOutput, C: ScopeOutput> ScopeOutput for (A, B, C) {
    type Value = (A.Value, B.Value, C.Value)

    func resolve(self) -> (A.Value, B.Value, C.Value) {
        let (a, b, c) = self
        (a.resolve(), b.resolve(), c.resolve())
    }
}

implement<A: ScopeOutput> ScopeOutput for Vec<A> {
    type Value = Vec<A.Value>

    func resolve(self) -> Vec<A.Value> {
        var out = Vec.withCapacity(self.len())
        for h in self {
            out.push(h.resolve())
        }
        out
    }
}

/// The future `task.scope` returns.
public struct ScopeFuture<E, R, F> {
    scope: Scope<E>
    f: Option<F>
    output: Option<R>
}

implement<E, R, F> Unpin for ScopeFuture<E, R, F> {}

implement<E, R: ScopeOutput, F: for<a> FnOnce(&a Scope<E>) -> R> Future for ScopeFuture<E, R, F> {
    type Output = Result<R.Value, E>

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<Result<R.Value, E>> {
        let this = unsafe { self.getUncheckedMut() }
        match this.f.take() {
            Option.Some(f) => this.output = Option.Some(f(&this.scope))
            Option.None => {}
        }
        finishScope(&this.scope.inner, &mut this.output, cx)
    }
}

/// Polls every running child, including ones spawned while polling. Once all
/// have finished, resolves `output`; at the first failure, drops the rest and
/// returns its error.
func finishScope<E, R: ScopeOutput>(inner: &ScopeInner<E>, output: &mut Option<R>, cx: &mut Context) -> Poll<Result<R.Value, E>> {
    var i: uint = 0
    var running = false
    loop {
        let child = {
            var children = inner.children.lock()
            if i >= children.len() {
                break
            }
            children[i].take()
        }
        match child {
            Option.Some(c) => {
                match unsafe { (c.pollFn)(c.fut, cx) } {
                    Poll.Ready(true) => {}
                    Poll.Ready(false) => {
                        // Cancel the rest: drop them, then fail.
                        drop(c)
                        let rest = take(&mut *inner.children.lock())
                        drop(rest)
                        let e = inner.error.lock().take()
                        match e {
                            Option.Some(e) => return Poll.Ready(Result.Err(e))
                            Option.None => panic("a `task.scope` child failed without an error")
                        }
                    }
                    Poll.Pending => {
                        running = true
                        inner.children.lock()[i] = Option.Some(c)
                    }
                }
            }
            Option.None => {}
        }
        i += 1
    }
    if running {
        return Poll.Pending
    }
    inner.children.lock().clear()
    match output.take() {
        Option.Some(r) => Poll.Ready(Result.Ok(r.resolve()))
        Option.None => panic("`task.scope` polled after it finished")
    }
}

/// The future `task.scopeLocal` returns. Not `Send`.
public struct LocalScopeFuture<E, R, F> {
    scope: LocalScope<E>
    f: Option<F>
    output: Option<R>
}

implement<E, R, F> Unpin for LocalScopeFuture<E, R, F> {}

implement<E, R: ScopeOutput, F: for<a> FnOnce(&a LocalScope<E>) -> R> Future for LocalScopeFuture<E, R, F> {
    type Output = Result<R.Value, E>

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<Result<R.Value, E>> {
        let this = unsafe { self.getUncheckedMut() }
        match this.f.take() {
            Option.Some(f) => this.output = Option.Some(f(&this.scope))
            Option.None => {}
        }
        finishScope(&this.scope.inner, &mut this.output, cx)
    }
}

/// Runs `f` to start child tasks with `s.spawn`, then waits for all of
/// them. Children can borrow the caller's locals. If one fails, the others
/// are cancelled and the scope fails with that error; otherwise its value is
/// `f`'s result with each handle replaced by its child's value. Dropping the
/// scope's future cancels every child.
///
/// ```vertex
/// let (user, posts) = task.scope(func(s) {
///     let u = s.spawn(fetchUser(id))
///     let p = s.spawn(fetchPosts(id))
///     (u, p)
/// }).await?
/// ```
public func scope<E, R: ScopeOutput, F: for<a> FnOnce(&a Scope<E>) -> R>(f: F) -> ScopeFuture<E, R, F> {
    ScopeFuture {
        scope: Scope { inner: newInner() },
        f: Option.Some(f),
        output: Option.None,
    }
}

/// `task.scope` for children that needn't be `Send`, such as ones holding a
/// `window.Window`. The scope's future isn't `Send` either, so it runs on the
/// thread that awaits it.
///
/// ```vertex
/// task.scopeLocal(func(s) {
///     s.spawn(runEditor(&editor))
///     s.spawn(runPalette(&palette))
/// }).await?
/// ```
public func scopeLocal<E, R: ScopeOutput, F: for<a> FnOnce(&a LocalScope<E>) -> R>(f: F) -> LocalScopeFuture<E, R, F> {
    LocalScopeFuture {
        scope: LocalScope { inner: newInner(), _notSend: PhantomData },
        f: Option.Some(f),
        output: Option.None,
    }
}
