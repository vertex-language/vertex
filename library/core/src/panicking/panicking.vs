//! Panic support for `core` (`core/panicking`, Rust's `core::panicking`).
//!
//! Every panic ends in `panicFmt`, which hands the message and the caller's
//! location to the program's `@panicHandler` (std's, unless a `@noStd`
//! program brings its own). The entry points are `@trackCaller`, so the
//! location is the user's code, not these functions.

package panicking

import { FormatArguments, Debug } from "core/fmt"
import { Option } from "core/option"
import { Location, PanicInfo } from "core/panic"

unsafe extern "Vertex" {
    /// The `@panicHandler` function, by the symbol it is given.
    @linkName("__vertex_panic_handler")
    func panicImpl(info: &PanicInfo) -> never
}

/// The kind of assertion that failed.
@lang("assertKind")
public enum AssertKind {
    Eq
    Ne
}

/// The entry point for panicking with formatted arguments.
@lang("panicFmt")
@trackCaller
public func panicFmt(args: FormatArguments) -> never {
    let info = PanicInfo.new(args, Location.caller())
    unsafe { panicImpl(&info) }
}

/// The entry point for panicking with a message.
@lang("panic")
@trackCaller
public func panicMsg(msg: &string) -> never {
    panic("{}", msg)
}

/// Where a failed bounds check goes.
@lang("panicBoundsCheck")
@trackCaller
func panicBoundsCheck(index: uint, len: uint) -> never {
    panic("index out of bounds: the len is {len} but the index is {index}")
}

/// Internal function for `assertEq` and `assertNe` failures.
@lang("assertFailed")
@trackCaller
public func assertFailed<T: Debug, U: Debug>(
    kind: AssertKind,
    left: &T,
    right: &U,
    msg: Option<FormatArguments>
) -> never {
    let op = match kind {
        AssertKind.Eq => "=="
        AssertKind.Ne => "!="
    }
    match msg {
        Option.Some(args) => panic("assertion `left {op} right` failed: {args}\n  left: {left:?}\n right: {right:?}")
        Option.None => panic("assertion `left {op} right` failed\n  left: {left:?}\n right: {right:?}")
    }
}
