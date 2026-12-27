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

// SIMD vector shapes (`core/simd`): `float32x4` is `Simd<float32, 4>`.
import {
    int8x2, int8x4, int8x8, int8x16, int8x32, int8x64,
    int16x2, int16x3, int16x4, int16x8, int16x16, int16x32,
    int32x2, int32x3, int32x4, int32x8, int32x16,
    int64x2, int64x4, int64x8,
    uint8x2, uint8x4, uint8x8, uint8x16, uint8x32, uint8x64,
    uint16x2, uint16x3, uint16x4, uint16x8, uint16x16, uint16x32,
    uint32x2, uint32x3, uint32x4, uint32x8, uint32x16,
    uint64x2, uint64x4, uint64x8,
    float16x2, float16x3, float16x4, float16x8, float16x16, float16x32,
    bfloat16x2, bfloat16x3, bfloat16x4, bfloat16x8, bfloat16x16, bfloat16x32,
    float32x2, float32x3, float32x4, float32x8, float32x16,
    float64x2, float64x4, float64x8
} from "core/simd"

// Heap-allocated types and traits from `alloc`.
import { Class } from "core"
import { Weak } from "alloc/rc"
import { Box } from "alloc/boxed"
import { Vec } from "alloc/vec"
import { String, ToString } from "alloc/string"
import { Arc } from "alloc/sync"
import { AnyError, ErrorContext } from "std/error"
