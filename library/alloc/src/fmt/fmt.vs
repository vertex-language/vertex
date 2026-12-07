//! String formatting (`alloc/fmt`, Rust's `alloc::fmt`).

package fmt

import { FormatArguments, write as fmtWrite } from "core/fmt"
import { String } from "alloc/string"

/// Creates a `String` using interpolation of runtime expressions (`format(…)`).
@lang("format")
public func formatArgs(args: FormatArguments) -> string {
    var output = String.new()
    let _ = fmtWrite(&mut output, args)
    output
}
