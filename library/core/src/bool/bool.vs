// Methods of `bool` (Rust's `bool.rs`).

package bool

import { Option } from "core/option"
import { FnOnce } from "core/ops"

implement bool {
    /// `Option.Some(t)` if `self` is `true`, `Option.None` otherwise. `t` is
    /// evaluated either way; `then` evaluates lazily.
    public func thenSome<T>(self, t: T) -> Option<T> {
        if self { Option.Some(t) } else { Option.None }
    }

    /// `Option.Some(f())` if `self` is `true`, `Option.None` otherwise.
    public func then<T, F: FnOnce() -> T>(self, f: F) -> Option<T> {
        if self { Option.Some(f()) } else { Option.None }
    }
}
