//! The async forms of `send` and `recv`: the plain names, as
//! `proposed_std.md` section 2.2 sets out. Each waits by storing its task's
//! waker in the channel instead of blocking the thread.

package channel

import { Option } from "core/option"
import { Result } from "core/result"
import { Unpin } from "core/marker"
import { Clone } from "core/clone"
import { Pin } from "core/pin"
import { Future } from "core/future"
import { Poll, Context, Waker } from "core/task"
import { Vec } from "alloc/vec"

/// Wakes every task waiting in `wakers`; each one checks the channel again.
func wakeAll(wakers: &mut Vec<Waker>) {
    while true {
        match wakers.pop() {
            Option.Some(w) => w.wake()
            Option.None => break
        }
    }
}

/// Stores `waker` unless an equivalent one is already waiting.
func addWaker(wakers: &mut Vec<Waker>, waker: &Waker) {
    for w in wakers.iter() {
        if w.willWake(waker) {
            return
        }
    }
    wakers.push(Clone.clone(waker))
}

/// The future returned by `Sender.send`.
public struct SendFuture<a, T> {
    sender: &a Sender<T>
    value: Option<T>
}

implement<a, T> Unpin for SendFuture<a, T> {}

implement<a, T> Future for SendFuture<a, T> {
    type Output = Result<(), SendError<T>>

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<Result<(), SendError<T>>> {
        let this = unsafe { self.getUncheckedMut() }
        let value = match this.value.take() {
            Option.Some(v) => v
            Option.None => panic("`SendFuture` polled after it finished")
        }
        match this.sender.trySend(value) {
            Result.Ok(()) => Poll.Ready(Result.Ok(()))
            Result.Err(TrySendError.Disconnected(v)) => Poll.Ready(Result.Err(SendError { value: v }))
            Result.Err(TrySendError.Full(v)) => {
                var guard = this.sender.shared.state.lock()
                // Room may have appeared before the lock was taken.
                let full = match guard.cap {
                    Option.Some(limit) => guard.queue.len() >= limit
                    Option.None => false
                }
                if !full || guard.receivers == 0 {
                    this.value = Option.Some(v)
                    cx.waker().wakeByRef()
                    return Poll.Pending
                }
                addWaker(&mut guard.sendWakers, cx.waker())
                this.value = Option.Some(v)
                Poll.Pending
            }
        }
    }
}

/// The future returned by `Receiver.recv`.
public struct RecvFuture<a, T> {
    receiver: &a Receiver<T>
}

implement<a, T> Unpin for RecvFuture<a, T> {}

implement<a, T> Future for RecvFuture<a, T> {
    type Output = Result<T, RecvError>

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<Result<T, RecvError>> {
        let this = unsafe { self.getUncheckedMut() }
        var guard = this.receiver.shared.state.lock()
        match guard.queue.popFront() {
            Option.Some(v) => {
                this.receiver.shared.notFull.notifyOne()
                wakeAll(&mut guard.sendWakers)
                Poll.Ready(Result.Ok(v))
            }
            Option.None => {
                if guard.senders == 0 {
                    return Poll.Ready(Result.Err(RecvError))
                }
                addWaker(&mut guard.recvWakers, cx.waker())
                Poll.Pending
            }
        }
    }
}

implement<T> Sender<T> {
    /// Sends a value, waiting while a bounded channel is full:
    /// `tx.send(v).await`.
    public func send<a>(&a self, value: T) -> SendFuture<a, T> {
        SendFuture { sender: self, value: Option.Some(value) }
    }
}

implement<T> Receiver<T> {
    /// Receives the next value, waiting until one arrives or every sender
    /// is gone: `rx.recv().await`.
    public func recv<a>(&a self) -> RecvFuture<a, T> {
        RecvFuture { receiver: self }
    }
}
