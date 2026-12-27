// GPU command queues and events (`proposed_vertex_gpu.md` §5.2).

package gpu

import { LaunchTarget } from "core/gpu"
import { Send, Sync } from "core/marker"
import { Drop } from "core/ops"
import { Duration } from "core/time"
import {
    rtDestroyQueue, rtSyncQueue,
    rtRecordEvent, rtQueueWaitEvent, rtEventWait, rtEventReady, rtEventElapsedNanos, rtDestroyEvent,
    rtBeginCapture, rtEndCapture, rtLaunchGraph, rtDestroyGraph,
} from "std/rt/gpu"

/// An ordered stream of GPU work on a `Device` (CUDA stream / Metal command queue).
///
/// Launches on one `Queue` run in submission order; separate queues may
/// overlap and synchronize through `gpu.Event`.
public struct Queue {
    device: Device
    handle: uint64
    owned: bool
}

unsafe implement Send for Queue {}
unsafe implement Sync for Queue {}

implement LaunchTarget for Queue {
    func targetQueueHandle(&self) -> uint64 {
        self.handle
    }
}

implement Queue {
    func fromRaw(device: Device, handle: uint64, owned: bool) -> Queue {
        Queue { device: device, handle: handle, owned: owned }
    }

    /// The device this queue submits work to.
    public func device(&self) -> &Device {
        &self.device
    }

    /// Records an `Event` at the current position in this queue.
    public func record(&self) -> (Event, error<Error>) {
        let h = rtRecordEvent(self.handle)?
        Event { handle: h }
    }

    /// Orders subsequent work on this queue to wait until `event` completes.
    public func wait(&self, event: &Event) -> error<Error> {
        rtQueueWaitEvent(self.handle, event.handle)?
    }

    /// Blocks the calling host thread until all work submitted to this queue
    /// so far has finished.
    public func sync(&self) -> error<Error> {
        rtSyncQueue(self.handle)?
    }

    /// Begins capturing kernel launches on this queue into a replayable `Graph`
    /// (CUDA Graph stream capture on NVIDIA GPUs).
    public func beginCapture(&self) -> error<Error> {
        rtBeginCapture(self.handle)?
    }

    /// Ends capture on this queue and returns an executable `Graph`.
    public func endCapture(&self) -> (Graph, error<Error>) {
        let h = rtEndCapture(self.handle)?
        Graph { handle: h, queueHandle: self.handle }
    }
}

implement Drop for Queue {
    func drop(&mut self) {
        if self.owned && self.handle != 0 {
            rtDestroyQueue(self.handle)
            self.handle = 0
        }
    }
}

/// A synchronization and timing point recorded on a `Queue`
/// (`proposed_vertex_gpu.md` §5.2).
public struct Event {
    handle: uint64
}

unsafe implement Send for Event {}
unsafe implement Sync for Event {}

implement Event {
    /// Returns `true` if the GPU has reached this event.
    public func isReady(&self) -> bool {
        rtEventReady(self.handle)
    }

    /// Blocks the calling host thread until the GPU reaches this event.
    public func wait(&self) -> error<Error> {
        rtEventWait(self.handle)?
    }

    /// GPU time elapsed from `start` to `self`. Waits for both events to
    /// complete if they have not yet finished.
    public func elapsedSince(&self, start: &Event) -> (Duration, error<Error>) {
        let nanos = rtEventElapsedNanos(start.handle, self.handle)?
        Duration.fromNanos(nanos)
    }
}

implement Drop for Event {
    func drop(&mut self) {
        if self.handle != 0 {
            rtDestroyEvent(self.handle)
            self.handle = 0
        }
    }
}

/// A captured, replayable GPU command graph (CUDA Graph).
public struct Graph {
    handle: uint64
    queueHandle: uint64
}

unsafe implement Send for Graph {}
unsafe implement Sync for Graph {}

implement Graph {
    /// Launches the entire captured graph onto its queue in one driver call.
    public func launch(&self) -> error<Error> {
        rtLaunchGraph(self.handle, self.queueHandle)?
    }
}

implement Drop for Graph {
    func drop(&mut self) {
        if self.handle != 0 {
            rtDestroyGraph(self.handle)
            self.handle = 0
        }
    }
}
