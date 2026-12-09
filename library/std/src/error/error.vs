/// Application-level dynamic error handling (`std/error`, merged with `core/error`).
package error

import { Send, Sync } from "core/marker"
import { From } from "core/convert"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { Option } from "core/option"
import { Error } from "core/error"
import { Box } from "alloc/boxed"
import { String } from "alloc/string"

/// Internal error type backing `AnyError.msg(...)`.
struct MsgError {
    msg: String
}

implement Debug for MsgError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr(self.msg.asStr())
    }
}

implement Display for MsgError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr(self.msg.asStr())
    }
}

implement Error for MsgError {}

/// A dynamic, heap-allocated error type for application code (e.g.
/// `func main() -> Result<(), AnyError>`).
///
/// Any `Error + Send + Sync + static` converts into `AnyError` via `?` (`From`).
public struct AnyError {
    inner: Box<dyn Error>
}

// Sound: every constructor requires `E: Send + Sync`.
unsafe implement Send for AnyError {}
unsafe implement Sync for AnyError {}

implement AnyError {
    /// Wraps any `Error + Send + Sync + static` value into an `AnyError`.
    public func new<E: Error + Send + Sync + static>(err: E) -> AnyError {
        let boxed: Box<dyn Error> = Box.new(err)
        AnyError { inner: boxed }
    }

    /// Creates an `AnyError` from a message string.
    public func msg(message: &string) -> AnyError {
        AnyError.new(MsgError { msg: String.from(message) })
    }

    /// Returns the lower-level source of the underlying error, if any.
    public func source(&self) -> Option<&dyn Error> {
        self.inner.source()
    }

    /// Returns `true` if the underlying error has concrete type `T`.
    public func is<T: Error + static>(&self) -> bool {
        self.inner.is<T>()
    }

    /// Attempts to downcast the underlying error to a shared reference `&T`.
    public func downcastRef<T: Error + static>(&self) -> Option<&T> {
        self.inner.downcastRef<T>()
    }

    /// Attempts to downcast the underlying error to a mutable reference `&mut T`.
    public func downcastMut<T: Error + static>(&mut self) -> Option<&mut T> {
        self.inner.downcastMut<T>()
    }
}

implement<E: Error + Send + Sync + static> From<E> for AnyError {
    func from(err: E) -> AnyError {
        AnyError.new(err)
    }
}

implement Display for AnyError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        Display.fmt(&*self.inner, f)
    }
}

implement Debug for AnyError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        Display.fmt(&*self.inner, f)?;
        var cur = self.inner.source()
        while let Option.Some(src) = cur {
            f.writeStr("\nCaused by: ")?;
            Display.fmt(src, f)?;
            cur = src.source()
        }
        Ok(())
    }
}
