//! Pinned boxes and boxed futures.

package boxed

import { Future } from "core/future"
import { Pin } from "core/pin"

implement<T> Box<T> {
    /// Allocates `x` on the heap and pins it there (Rust's `Box::pin`).
    public func pin(x: T) -> Pin<Box<T>> {
        unsafe { Pin.newUnchecked(Box.new(x)) }
    }
}

/// Boxes a future behind `dyn Future`. An `async func` called through
/// `dyn Trait` returns this type: the vtable entry calls the concrete
/// method and boxes the future it returns.
@lang("boxFuture")
public func boxFuture<F: Future>(f: F) -> Pin<Box<dyn Future<Output = F.Output>>> {
    let b: Box<dyn Future<Output = F.Output>> = Box.new(f)
    unsafe { Pin.newUnchecked(b) }
}
