// Generic numbers for kernels (`proposed_vertex_gpu.md` §4.5).

package gpu

import { Add, Sub, Mul, Div, Neg } from "core/ops"
import { Copy } from "core/marker"
import { PartialEq, PartialOrd } from "core/cmp"

/// The floating-point types a kernel computes with: `float16`, `bfloat16`,
/// `float32`, and `float64` where the GPU has it (not Metal). One generic
/// kernel covers them all; each launch instantiates it for its type.
///
/// ```vertex
/// kernel func scale<T: gpu.Float>(k: T, xs: &mut [T]) {
///     let i = gpu.index()
///     if i < xs.len() {
///         xs[i] = xs[i] * k
///     }
/// }
///
/// scale.launchBlocking(n, (2.0 as float16, &mut halves))?
/// ```
public trait Float: Plain + PartialEq + PartialOrd + Add<Output = Self> + Sub<Output = Self> + Mul<Output = Self> + Div<Output = Self> + Neg<Output = Self> {
    /// `x`, rounded to this type: for constants in generic code
    /// (`T.fromFloat32(0.5)`).
    func fromFloat32(x: float32) -> Self

    /// This value as a `float32` (exact, except from `float64`).
    func toFloat32(self) -> float32
}

implement Float for float16 {
    func fromFloat32(x: float32) -> float16 { x as float16 }
    func toFloat32(self) -> float32 { self as float32 }
}

implement Float for bfloat16 {
    func fromFloat32(x: float32) -> bfloat16 { x as bfloat16 }
    func toFloat32(self) -> float32 { self as float32 }
}

implement Float for float32 {
    func fromFloat32(x: float32) -> float32 { x }
    func toFloat32(self) -> float32 { self }
}

implement Float for float64 {
    func fromFloat32(x: float32) -> float64 { x as float64 }
    func toFloat32(self) -> float32 { self as float32 }
}
