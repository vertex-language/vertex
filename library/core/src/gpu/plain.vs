// Plain-old-data types for GPU memory (`proposed_vertex_gpu.md` §4.3, §4.4).

package gpu

import { Copy } from "core/marker"

/// A type where every bit pattern is valid: integers, floats, SIMD vectors,
/// arrays, tuples, and `Copy` structs built from them — no `bool`, `char`,
/// enums, references, pointers, `NonZero*`, or heap types.
///
/// Implemented automatically by the compiler, as `Copy` and `Send` are.
/// Required by `group var`, `&mut` kernel buffers, and `gpu.Buffer<T>`.
@lang("gpuPlain")
public trait Plain: Copy {}
