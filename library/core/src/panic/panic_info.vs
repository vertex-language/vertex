// What the panic handler is told (Rust's `core::panic::PanicInfo`).

package panic

import { Display, Formatter, FormatArguments, Error } from "core/fmt"

/// A panic's message and where it happened, passed to the
/// `@panicHandler` function.
public struct PanicInfo {
    message: FormatArguments
    location: &static Location
}

implement PanicInfo {
    internal func new(message: FormatArguments, location: &static Location) -> PanicInfo {
        PanicInfo { message, location }
    }

    /// The message given to `panic`.
    public func message(&self) -> FormatArguments {
        self.message
    }

    /// Where the panic happened.
    public func location(&self) -> &static Location {
        self.location
    }
}

/// `panicked at file:line:column:` and the message on the next line, as
/// Rust's `PanicInfo` displays.
implement Display for PanicInfo {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.writeStr("panicked at ")?
        Display.fmt(self.location, f)?
        f.writeStr(":\n")?
        f.writeFmt(self.message)?
    }
}
