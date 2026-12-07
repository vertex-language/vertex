//! The core prelude (`core/prelude`).
//!
//! Every file can use these names without an import, as Rust's prelude
//! (`core::prelude::rust_2024`). The names this package imports are the
//! prelude: the compiler looks a name up here after the file's own items
//! and imports, and before the built-in types.

package prelude

// Marker and operator traits.
import { Copy, Send, Sized, Sync, Unpin } from "core/marker"
import { Drop, Fn, FnMut, FnOnce, AsyncFn, AsyncFnMut, AsyncFnOnce } from "core/ops"

// Functions.
import { drop, sizeOf, alignOf } from "core/mem"

// Traits.
import { Clone } from "core/clone"
import { PartialEq, PartialOrd, Eq, Ord } from "core/cmp"
import { AsRef, AsMut, Into, From, TryFrom, TryInto } from "core/convert"
import { Default } from "core/default"
import { Iterator, IntoIterator, DoubleEndedIterator, ExactSizeIterator, FromIterator } from "core/iter"
import { Future, IntoFuture } from "core/future"

// Types and their variants.
import { Option } from "core/option"
import { Some, None } from "core/option/Option"
import { Result } from "core/result"
import { Ok, Err } from "core/result/Result"
