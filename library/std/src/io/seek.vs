//! Moving a stream's position: `SeekFrom`, the async `Seek` and the
//! blocking `BlockingSeek` (Rust's `Seek`, tokio's `AsyncSeek`).

package io

import { Copy, Sized } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { Result as CoreResult } from "core/result"
import { Box } from "alloc/boxed"

/// Where a seek counts from (Rust's `SeekFrom`).
public enum SeekFrom {
    /// This many bytes from the start.
    Start(uint64)
    /// This many bytes from the end (negative to go back).
    End(int64)
    /// This many bytes from the current position.
    Current(int64)
}

implement Copy for SeekFrom {}

implement Clone for SeekFrom {
    func clone(&self) -> SeekFrom { *self }
}

implement PartialEq for SeekFrom {
    func eq(&self, other: &SeekFrom) -> bool {
        match (*self, *other) {
            (SeekFrom.Start(a), SeekFrom.Start(b)) => a == b
            (SeekFrom.End(a), SeekFrom.End(b)) => a == b
            (SeekFrom.Current(a), SeekFrom.Current(b)) => a == b
            _ => false
        }
    }
}

implement Eq for SeekFrom {}

implement Debug for SeekFrom {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match *self {
            SeekFrom.Start(n) => f.debugTuple("Start").field(&n).finish()
            SeekFrom.End(n) => f.debugTuple("End").field(&n).finish()
            SeekFrom.Current(n) => f.debugTuple("Current").field(&n).finish()
        }
    }
}

/// A stream whose position can move.
public trait Seek {
    /// Moves to `pos` and returns the new position from the start.
    async func seek(&mut self, pos: SeekFrom) -> Result<uint64>

    /// Moves back to the start.
    async func rewind(&mut self) -> Result<()> {
        self.seek(SeekFrom.Start(0)).await?
        CoreResult.Ok(())
    }

    /// The current position from the start.
    async func streamPosition(&mut self) -> Result<uint64> {
        self.seek(SeekFrom.Current(0)).await
    }
}

implement<a, S: Seek + ?Sized> Seek for &a mut S {
    async func seek(&mut self, pos: SeekFrom) -> Result<uint64> { (**self).seek(pos).await }
}

implement<S: Seek + ?Sized> Seek for Box<S> {
    async func seek(&mut self, pos: SeekFrom) -> Result<uint64> { (**self).seek(pos).await }
}

/// The blocking form of `Seek` (Rust's `Seek`).
public trait BlockingSeek {
    func seekBlocking(&mut self, pos: SeekFrom) -> Result<uint64>

    func rewindBlocking(&mut self) -> Result<()> {
        self.seekBlocking(SeekFrom.Start(0))?
        CoreResult.Ok(())
    }

    func streamPositionBlocking(&mut self) -> Result<uint64> {
        self.seekBlocking(SeekFrom.Current(0))
    }
}
