/// The standard library prelude (`std/prelude`).
///
/// Every file can use these names without an import, as Rust's prelude
/// (`std::prelude::rust_2024`).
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

// Core types and their variants.
import { Option } from "core/option"
import { Some, None } from "core/option/Option"
import { Result } from "core/result"
import { Ok, Err } from "core/result/Result"

// Heap-allocated types and traits from `alloc`.
import { Class } from "core"
import { Weak } from "alloc/rc"
import { Box } from "alloc/boxed"
import { Vec } from "alloc/vec"
import { String, ToString } from "alloc/string"
import { Arc } from "alloc/sync"
import { AnyError } from "std/error"
