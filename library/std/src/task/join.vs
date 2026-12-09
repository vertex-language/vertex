// Joining a `Vec` of futures (`task.joinAll`, `task.tryJoinAll`) and three
// fallible futures (`task.tryJoin3`). Two and three plain futures are
// `task.join` and `task.join3`, in `task.vs`.

package task

import { Option } from "core/option"
import { Result } from "core/result"
import { Unpin } from "core/marker"
import { Pin } from "core/pin"
import { Future, MaybeDone, TryJoin3, tryJoin3 as coreTryJoin3 } from "core/future"
import { Poll, Context } from "core/task"
import { Vec } from "alloc/vec"

/// The future `task.joinAll` returns.
public struct JoinAll<F: Future> {
    items: Vec<MaybeDone<F>>
}

// The futures live on the heap and the `Vec` never grows, so they never move.
implement<F: Future> Unpin for JoinAll<F> {}

implement<F: Future> Future for JoinAll<F> {
    type Output = Vec<F.Output>

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<Vec<F.Output>> {
        let this = unsafe { self.getUncheckedMut() }
        var allDone = true
        var i: uint = 0
        while i < this.items.len() {
            if !MaybeDone.pollDone(unsafe { Pin.newUnchecked(&mut this.items[i]) }, &mut *cx) {
                allDone = false
            }
            i += 1
        }
        if !allDone {
            return Poll.Pending
        }
        var out: Vec<F.Output> = Vec.withCapacity(this.items.len())
        var j: uint = 0
        while j < this.items.len() {
            out.push(MaybeDone.takeOutput(unsafe { Pin.newUnchecked(&mut this.items[j]) }))
            j += 1
        }
        Poll.Ready(out)
    }
}

/// Runs every future in `futures` concurrently on this task and returns
/// their outputs in the same order.
public func joinAll<F: Future>(futures: Vec<F>) -> JoinAll<F> {
    var items: Vec<MaybeDone<F>> = Vec.withCapacity(futures.len())
    for f in futures {
        items.push(MaybeDone.Future(f))
    }
    JoinAll { items }
}

/// The future `task.tryJoinAll` returns.
public struct TryJoinAll<F: Future> {
    items: Vec<MaybeDone<F>>
}

implement<F: Future> Unpin for TryJoinAll<F> {}

implement<T, E, F: Future<Output = Result<T, E>>> Future for TryJoinAll<F> {
    type Output = Result<Vec<T>, E>

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<Result<Vec<T>, E>> {
        let this = unsafe { self.getUncheckedMut() }
        var allDone = true
        var i: uint = 0
        while i < this.items.len() {
            if MaybeDone.pollDone(unsafe { Pin.newUnchecked(&mut this.items[i]) }, &mut *cx) {
                if let MaybeDone.Done(Result.Err(_)) = &this.items[i] {
                    match MaybeDone.takeOutput(unsafe { Pin.newUnchecked(&mut this.items[i]) }) {
                        Result.Err(e) => return Poll.Ready(Result.Err(e))
                        Result.Ok(_) => {}
                    }
                }
            } else {
                allDone = false
            }
            i += 1
        }
        if !allDone {
            return Poll.Pending
        }
        var out: Vec<T> = Vec.withCapacity(this.items.len())
        var j: uint = 0
        while j < this.items.len() {
            match MaybeDone.takeOutput(unsafe { Pin.newUnchecked(&mut this.items[j]) }) {
                Result.Ok(v) => out.push(v)
                Result.Err(e) => return Poll.Ready(Result.Err(e))
            }
            j += 1
        }
        Poll.Ready(Result.Ok(out))
    }
}

/// Runs every fallible future in `futures` concurrently on this task. Stops
/// at the first error, dropping the rest; otherwise returns the values in
/// the same order.
public func tryJoinAll<T, E, F: Future<Output = Result<T, E>>>(futures: Vec<F>) -> TryJoinAll<F> {
    var items: Vec<MaybeDone<F>> = Vec.withCapacity(futures.len())
    for f in futures {
        items.push(MaybeDone.Future(f))
    }
    TryJoinAll { items }
}

/// Runs three fallible futures together; stops at the first error.
public func tryJoin3<
    T1, T2, T3, E,
    A: Future<Output = Result<T1, E>>,
    B: Future<Output = Result<T2, E>>,
    C: Future<Output = Result<T3, E>>,
>(a: A, b: B, c: C) -> TryJoin3<A, B, C> {
    coreTryJoin3(a, b, c)
}
