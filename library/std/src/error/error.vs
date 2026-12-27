/// Dynamic errors (`std/error`, merged with `core/error`): what a plain
/// `error` is.
package error

import { Send, Sync } from "core/marker"
import { From, Into } from "core/convert"
import { Debug, Display, Formatter, FormatArguments, Error as FmtError } from "core/fmt"
import { Option } from "core/option"
import { Result } from "core/result"
import { Error } from "core/error"
import { formatArgs } from "alloc/fmt"
import { Box } from "alloc/boxed"
import { String } from "alloc/string"

/// What `error("…")` makes.
struct MessageError {
    message: String
}

implement Debug for MessageError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr(self.message.asStr())?
    }
}

implement Display for MessageError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr(self.message.asStr())?
    }
}

implement Error for MessageError {}

/// What `.context(…)` makes: an error, and what was being done when it
/// happened. Its text has both, so its source is its cause's source.
struct ContextError {
    context: String
    cause: AnyError
}

implement Debug for ContextError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Display.fmt(self, f)?
    }
}

implement Display for ContextError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr(self.context.asStr())?
        f.writeStr(": ")?
        Display.fmt(&self.cause, f)?
    }
}

implement Error for ContextError {
    func source(&self) -> Option<&dyn Error> {
        self.cause.source()
    }
}

/// Any error, on the heap. `error` is this type: `(T, error)` returns a `T`
/// or an `AnyError`, and `error("…")` makes one from a message.
///
/// `?` and `return (nil, err)` convert any `Error + Send + Sync + static`
/// into it.
@lang("AnyError")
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

    /// `error("…")`.
    @lang("anyErrorMessage")
    public func message(args: FormatArguments) -> AnyError {
        AnyError.new(MessageError { message: formatArgs(args) })
    }

    /// Returns the lower-level source of the underlying error, if any.
    public func source(&self) -> Option<&dyn Error> {
        self.inner.source()
    }

    /// The error itself, under any `.context(…)` added to it.
    func root(&self) -> &dyn Error {
        var err: &dyn Error = &*self.inner
        while let Option.Some(c) = err.downcastRef<ContextError>() {
            err = &*c.cause.inner
        }
        err
    }

    /// Returns `true` if the underlying error has concrete type `T`. Looks
    /// under any `.context(…)`.
    public func is<T: Error + static>(&self) -> bool {
        self.root().is<T>()
    }

    /// The underlying error as a `&T`, if that's its type. Looks under any
    /// `.context(…)`.
    public func downcastRef<T: Error + static>(&self) -> Option<&T> {
        self.root().downcastRef<T>()
    }

    /// The underlying error as a `&mut T`, if that's its type. Looks under
    /// any `.context(…)`.
    public func downcastMut<T: Error + static>(&mut self) -> Option<&mut T> {
        if self.inner.is<ContextError>() {
            return self.inner.downcastMut<ContextError>()?.cause.downcastMut<T>()
        }
        self.inner.downcastMut<T>()
    }
}

implement<E: Error + Send + Sync + static> From<E> for AnyError {
    func from(err: E) -> AnyError {
        AnyError.new(err)
    }
}

implement Display for AnyError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Display.fmt(&*self.inner, f)?
    }
}

implement Debug for AnyError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Display.fmt(&*self.inner, f)?
        var cur = self.inner.source()
        while let Option.Some(src) = cur {
            f.writeStr("\nCaused by: ")?
            Display.fmt(src, f)?
            cur = src.source()
        }
    }
}

/// `f().context("…")`: says what was being done when an error happened.
public trait ErrorContext<T> {
    /// Puts `text` in front of the error, if there is one:
    /// `loading config: No such file or directory`.
    func context<C: Into<String>>(self, text: C) -> (T, error)
}

implement<T, E: Into<AnyError>> ErrorContext<T> for Result<T, E> {
    func context<C: Into<String>>(self, text: C) -> (T, error) {
        match self {
            Result.Ok(value) => value
            Result.Err(err) => return (nil, ContextError { context: text.into(), cause: err.into() })
        }
    }
}
