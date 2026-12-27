/// Multi-producer, multi-consumer (MPMC) channels (`std/channel`). The async
/// `send`/`recv` are in `async.vs`; the blocking forms are here.
package channel

import { Option } from "core/option"
import { Result } from "core/result"
import { Send, Sync } from "core/marker"
import { Clone } from "core/clone"
import { Drop } from "core/ops"
import { Iterator } from "core/iter"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { Error } from "core/error"
import { Deque } from "alloc/collections"
import { Arc } from "alloc/sync"
import { Mutex, Condition } from "std/sync"
import { Vec } from "alloc/vec"
import { Waker } from "core/task"

/// Error returned by `Sender.sendBlocking` when all receivers have been dropped.
public struct SendError<T> {
    public value: T
}

implement<T: Debug> Error for SendError<T> {}

implement<T: Debug> Debug for SendError<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("SendError(")?;
        Debug.fmt(&self.value, f)?;
        f.writeChar(')')?
    }
}

implement<T> Display for SendError<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("sending on a closed channel")?
    }
}

/// Error returned by `Sender.trySend`.
public enum TrySendError<T> {
    Full(T)
    Disconnected(T)
}

implement<T: Debug> Error for TrySendError<T> {}

implement<T: Debug> Debug for TrySendError<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        let (name, value) = match self {
            TrySendError.Full(value) => ("Full(", value)
            TrySendError.Disconnected(value) => ("Disconnected(", value)
        }
        f.writeStr(name)?
        Debug.fmt(value, f)?
        f.writeChar(')')?
    }
}

implement<T> Display for TrySendError<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match self {
            TrySendError.Full(_) => f.writeStr("sending on a full channel")?
            TrySendError.Disconnected(_) => f.writeStr("sending on a closed channel")?
        }
    }
}

/// Error returned by `Receiver.recvBlocking` when all senders have been dropped.
public struct RecvError

implement Error for RecvError {}

implement Debug for RecvError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr("RecvError")? }
}

implement Display for RecvError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr("receiving on an empty and closed channel")? }
}

/// Error returned by `Receiver.tryRecv`.
public enum TryRecvError {
    Empty
    Disconnected
}

implement Error for TryRecvError {}

implement Display for TryRecvError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match *self {
            TryRecvError.Empty => f.writeStr("receiving on an empty channel")?
            TryRecvError.Disconnected => f.writeStr("receiving on an empty and closed channel")?
        }
    }
}

implement Debug for TryRecvError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match *self {
            TryRecvError.Empty => f.writeStr("Empty")?
            TryRecvError.Disconnected => f.writeStr("Disconnected")?
        }
    }
}

struct QueueState<T> {
    queue: Deque<T>
    cap: Option<uint>
    senders: uint
    receivers: uint
    /// Tasks waiting in `recv().await` / `send().await`.
    recvWakers: Vec<Waker>
    sendWakers: Vec<Waker>
}

struct ChannelShared<T> {
    state: Mutex<QueueState<T>>
    notEmpty: Condition
    notFull: Condition
}

/// The sending half of an MPMC channel. Can be cloned to create multiple producers.
public struct Sender<T> {
    shared: Arc<ChannelShared<T>>
}

unsafe implement<T: Send> Send for Sender<T> {}
unsafe implement<T: Send> Sync for Sender<T> {}

/// The receiving half of an MPMC channel. Can be cloned to create multiple consumers.
public struct Receiver<T> {
    shared: Arc<ChannelShared<T>>
}

unsafe implement<T: Send> Send for Receiver<T> {}
unsafe implement<T: Send> Sync for Receiver<T> {}

/// Creates a new unbounded MPMC channel.
public func unbounded<T>() -> (Sender<T>, Receiver<T>) {
    let shared = Arc.new(ChannelShared {
        state: Mutex.new(QueueState {
            queue: Deque.new(),
            cap: Option.None,
            senders: 1,
            receivers: 1,
            recvWakers: Vec.new(),
            sendWakers: Vec.new(),
        }),
        notEmpty: Condition.new(),
        notFull: Condition.new(),
    })
    (Sender { shared: Clone.clone(&shared) }, Receiver { shared })
}

/// Creates a new bounded MPMC channel holding at most `capacity` buffered messages.
public func bounded<T>(capacity: uint) -> (Sender<T>, Receiver<T>) {
    let cap = if capacity == 0 { 1 } else { capacity }
    let shared = Arc.new(ChannelShared {
        state: Mutex.new(QueueState {
            queue: Deque.withCapacity(cap),
            cap: Option.Some(cap),
            senders: 1,
            receivers: 1,
            recvWakers: Vec.new(),
            sendWakers: Vec.new(),
        }),
        notEmpty: Condition.new(),
        notFull: Condition.new(),
    })
    (Sender { shared: Clone.clone(&shared) }, Receiver { shared })
}

implement<T> Sender<T> {
    /// Sends a value on this channel, blocking if a bounded channel is full.
    public func sendBlocking(&self, value: T) -> error<SendError<T>> {
        var guard = self.shared.state.lock()
        loop {
            if guard.receivers == 0 {
                return SendError { value }
            }
            match guard.cap {
                Option.Some(limit) => {
                    if guard.queue.len() >= limit {
                        guard = self.shared.notFull.wait(guard)
                        continue
                    }
                }
                Option.None => {}
            }
            guard.queue.pushBack(value)
            self.shared.notEmpty.notifyOne()
            wakeAll(&mut guard.recvWakers)
            return
        }
    }

    /// Attempts to send a value without blocking.
    public func trySend(&self, value: T) -> error<TrySendError<T>> {
        var guard = self.shared.state.lock()
        if guard.receivers == 0 {
            return TrySendError.Disconnected(value)
        }
        match guard.cap {
            Option.Some(limit) => {
                if guard.queue.len() >= limit {
                    return TrySendError.Full(value)
                }
            }
            Option.None => {}
        }
        guard.queue.pushBack(value)
        self.shared.notEmpty.notifyOne()
        wakeAll(&mut guard.recvWakers)
    }
}

implement<T> Clone for Sender<T> {
    func clone(&self) -> Sender<T> {
        {
            var guard = self.shared.state.lock()
            guard.senders += 1
        }
        Sender { shared: Clone.clone(&self.shared) }
    }
}

implement<T> Drop for Sender<T> {
    func drop(&mut self) {
        var guard = self.shared.state.lock()
        if guard.senders > 0 {
            guard.senders -= 1
        }
        if guard.senders == 0 {
            self.shared.notEmpty.notifyAll()
            wakeAll(&mut guard.recvWakers)
        }
    }
}

implement<T> Receiver<T> {
    /// Receives a value from this channel, blocking until one is available or all senders disconnect.
    public func recvBlocking(&self) -> (T, error<RecvError>) {
        var guard = self.shared.state.lock()
        loop {
            match guard.queue.popFront() {
                Option.Some(v) => {
                    self.shared.notFull.notifyOne()
                    wakeAll(&mut guard.sendWakers)
                    return v
                }
                Option.None => {
                    if guard.senders == 0 {
                        return (nil, RecvError)
                    }
                    guard = self.shared.notEmpty.wait(guard)
                }
            }
        }
    }

    /// Attempts to receive a value without blocking.
    public func tryRecv(&self) -> (T, error<TryRecvError>) {
        var guard = self.shared.state.lock()
        match guard.queue.popFront() {
            Option.Some(v) => {
                self.shared.notFull.notifyOne()
                wakeAll(&mut guard.sendWakers)
                v
            }
            Option.None => {
                if guard.senders == 0 {
                    return (nil, TryRecvError.Disconnected)
                } else {
                    return (nil, TryRecvError.Empty)
                }
            }
        }
    }
}

implement<T> Clone for Receiver<T> {
    func clone(&self) -> Receiver<T> {
        {
            var guard = self.shared.state.lock()
            guard.receivers += 1
        }
        Receiver { shared: Clone.clone(&self.shared) }
    }
}

implement<T> Drop for Receiver<T> {
    func drop(&mut self) {
        var guard = self.shared.state.lock()
        if guard.receivers > 0 {
            guard.receivers -= 1
        }
        if guard.receivers == 0 {
            self.shared.notFull.notifyAll()
            wakeAll(&mut guard.sendWakers)
        }
    }
}

implement<T> Iterator for Receiver<T> {
    type Item = T

    func next(&mut self) -> Option<T> {
        match self.recvBlocking() {
            Result.Ok(v) => Option.Some(v)
            Result.Err(_) => Option.None
        }
    }
}
