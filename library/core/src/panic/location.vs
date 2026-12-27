// Where a panic happened (Rust's `core::panic::Location`).

package panic

import { Display, Formatter, Error } from "core/fmt"

/// A place in the source: a file, a line and a column, both from 1.
///
/// `Location.caller()` in a `@trackCaller` function gives the place it was
/// called from, which is how a panic in `Option.unwrap` reports the line
/// that called `unwrap`.
@lang("panicLocation")
public struct Location {
    file: &static string
    line: uint32
    col: uint32
}

implement Location {
    /// Where the function calling this was called from, if it is
    /// `@trackCaller`; otherwise where this call is.
    @trackCaller
    @intrinsic("caller_location")
    public func caller() -> &static Location {
        loop {}
    }

    /// The source file's name.
    public func file(&self) -> &static string {
        self.file
    }

    /// The line, from 1.
    public func line(&self) -> uint32 {
        self.line
    }

    /// The column, from 1.
    public func column(&self) -> uint32 {
        self.col
    }
}

/// `file:line:column`.
implement Display for Location {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.writeStr(self.file)?
        f.writeChar(':')?
        Display.fmt(&self.line, f)?
        f.writeChar(':')?
        Display.fmt(&self.col, f)?
    }
}
