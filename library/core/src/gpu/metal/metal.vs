/// Apple Metal backend intrinsics (`gpu/metal`, `proposed_vertex_gpu.md` §4.7):
/// Apple silicon 8×8 SIMD-group matrix unit (`simdgroup_matrix_8x8`).
///
/// Use under `@cfg(gpu = "metal")` beside a portable fallback path. Every lane
/// of the 32-lane SIMD-group (subgroup) must reach each load, MMA, and store
/// call uniformly.
package metal

import { Copy } from "core/marker"
import { Clone } from "core/clone"

/// An opaque 8×8 `float32` matrix held in SIMD-group registers (`<64 x float>` in AIR).
@lang("gpuMetalMatrix8x8F32")
public struct Matrix8x8F32 {
    _opaque: uint64
}

implement Copy for Matrix8x8F32 {}

implement Clone for Matrix8x8F32 {
    func clone(&self) -> Matrix8x8F32 { *self }
}

/// An opaque 8×8 `float16` matrix held in SIMD-group registers (`<64 x half>` in AIR).
@lang("gpuMetalMatrix8x8F16")
public struct Matrix8x8F16 {
    _opaque: uint64
}

implement Copy for Matrix8x8F16 {}

implement Clone for Matrix8x8F16 {
    func clone(&self) -> Matrix8x8F16 { *self }
}

/// Returns a zero-initialized 8×8 `float32` SIMD-group matrix.
@intrinsic("gpu_metal_matrix8x8_zero_f32")
public func zero8x8F32() -> Matrix8x8F32 {
    Matrix8x8F32 { _opaque: 0 }
}

/// Returns a zero-initialized 8×8 `float16` SIMD-group matrix.
@intrinsic("gpu_metal_matrix8x8_zero_f16")
public func zero8x8F16() -> Matrix8x8F16 {
    Matrix8x8F16 { _opaque: 0 }
}

/// Loads an 8×8 row-major `float32` tile from device or `group var` memory at
/// `ptr` with row stride `stride` (in elements).
@intrinsic("gpu_metal_matrix8x8_load_f32")
public unsafe func load8x8F32(_ptr: *const float32, _stride: uint) -> Matrix8x8F32 {
    Matrix8x8F32 { _opaque: 0 }
}

/// Loads an 8×8 row-major `float16` tile from device or `group var` memory at
/// `ptr` with row stride `stride` (in elements).
@intrinsic("gpu_metal_matrix8x8_load_f16")
public unsafe func load8x8F16(_ptr: *const float16, _stride: uint) -> Matrix8x8F16 {
    Matrix8x8F16 { _opaque: 0 }
}

/// Computes `a × b + c` on 8×8 `float32` SIMD-group matrices.
@intrinsic("gpu_metal_matrix8x8_mma_f32")
public func mma8x8F32(_a: Matrix8x8F32, _b: Matrix8x8F32, c: Matrix8x8F32) -> Matrix8x8F32 {
    c
}

/// Computes `a × b + c` on 8×8 `float16` SIMD-group matrices.
@intrinsic("gpu_metal_matrix8x8_mma_f16")
public func mma8x8F16(_a: Matrix8x8F16, _b: Matrix8x8F16, c: Matrix8x8F16) -> Matrix8x8F16 {
    c
}

/// Computes mixed-precision `a × b + c` (`float16 × float16 + float32 -> float32`)
/// on 8×8 SIMD-group matrices.
@intrinsic("gpu_metal_matrix8x8_mma_f16_f32")
public func mma8x8F16F32(_a: Matrix8x8F16, _b: Matrix8x8F16, c: Matrix8x8F32) -> Matrix8x8F32 {
    c
}

/// Stores an 8×8 row-major `float32` SIMD-group matrix to device or `group var`
/// memory at `ptr` with row stride `stride` (in elements).
@intrinsic("gpu_metal_matrix8x8_store_f32")
public unsafe func store8x8F32(_mat: Matrix8x8F32, _ptr: *mut float32, _stride: uint) {}

/// Stores an 8×8 row-major `float16` SIMD-group matrix to device or `group var`
/// memory at `ptr` with row stride `stride` (in elements).
@intrinsic("gpu_metal_matrix8x8_store_f16")
public unsafe func store8x8F16(_mat: Matrix8x8F16, _ptr: *mut float16, _stride: uint) {}
