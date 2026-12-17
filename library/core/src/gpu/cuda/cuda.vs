/// CUDA / PTX backend intrinsics (`gpu/cuda`, `proposed_vertex_gpu.md` §4.7):
/// warp-level Tensor Core MMA (`mma.sync`), shared-memory matrix loads
/// (`ldmatrix`), and asynchronous global-to-shared copies (`cp.async`).
///
/// Use under `@cfg(gpu = "cuda")` (and `@cfg(gpuArch = "sm_80")` for Ampere+
/// instructions) beside a portable fallback path.
package cuda

/// Packs two `float16` values into one 32-bit register (`lo` in the low 16 bits,
/// `hi` in the high 16 bits) in the `.f16x2` layout expected by `mmaM16n8k8*`
/// and `mmaM16n8k16*`.
@inline
public func packF16x2(lo: float16, hi: float16) -> uint32 {
    (lo.toBits() as uint32) | ((hi.toBits() as uint32) << 16)
}

/// Packs two `bfloat16` values into one 32-bit register (`lo` in the low 16 bits,
/// `hi` in the high 16 bits) in the `.bf16x2` layout expected by `mmaM16n8k16F32Bf16`.
@inline
public func packBf16x2(lo: bfloat16, hi: bfloat16) -> uint32 {
    (lo.toBits() as uint32) | ((hi.toBits() as uint32) << 16)
}

/// Zero-initialized `float32x4` MMA accumulator kept as a whole `V128` register.
@intrinsic("gpu_cuda_zero_f32x4")
public func zeroF32x4() -> float32x4 {
    float32x4.splat(0.0)
}

/// Extracts lane 0..3 from a `float32x4` MMA accumulator without taking its address.
@intrinsic("gpu_cuda_f32x4_lane0")
public func f32x4Lane0(v: float32x4) -> float32 { v[0] }
@intrinsic("gpu_cuda_f32x4_lane1")
public func f32x4Lane1(v: float32x4) -> float32 { v[1] }
@intrinsic("gpu_cuda_f32x4_lane2")
public func f32x4Lane2(v: float32x4) -> float32 { v[2] }
@intrinsic("gpu_cuda_f32x4_lane3")
public func f32x4Lane3(v: float32x4) -> float32 { v[3] }

/// Warp-cooperative Tensor Core MMA (`sm_75`+ / Turing T4 and newer):
/// `mma.sync.aligned.m16n8k8.row.col.f32.f16.f16.f32`.
///
/// Computes a `16×8` `float32` output tile `D = A × B + C`:
/// - `a`: 2 packed `f16x2` registers (`uint32x2`) holding this lane's fragment of `A` (`16×8`, row-major).
/// - `b`: 1 packed `f16x2` register (`uint32`) holding this lane's fragment of `B` (`8×8`, col-major).
/// - `c`: 4 `float32` accumulators (`float32x4`).
///
/// Every lane of the warp (subgroup) must reach this call uniformly.
@intrinsic("gpu_cuda_mma_m16n8k8_f32_f16")
public func mmaM16n8k8F32F16(a: uint32x2, b: uint32, c: float32x4) -> float32x4 {
    c
}

/// Warp-cooperative Tensor Core MMA (`sm_75`+ / Turing T4 and newer):
/// `mma.sync.aligned.m16n8k8.row.col.f16.f16.f16.f16`.
///
/// Same `16×8×8` tile as `mmaM16n8k8F32F16`, accumulating in packed `f16x2` (`uint32x2`).
@intrinsic("gpu_cuda_mma_m16n8k8_f16_f16")
public func mmaM16n8k8F16F16(a: uint32x2, b: uint32, c: uint32x2) -> uint32x2 {
    c
}

/// Warp-cooperative Tensor Core MMA (`sm_80`+ / Ampere and newer):
/// `mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32`.
///
/// Computes a `16×8` `float32` output tile `D = A × B + C` over `K = 16`:
/// - `a`: 4 packed `f16x2` registers (`uint32x4`) for `A` (`16×16`, row-major).
/// - `b`: 2 packed `f16x2` registers (`uint32x2`) for `B` (`16×8`, col-major).
/// - `c`: 4 `float32` accumulators (`float32x4`).
@intrinsic("gpu_cuda_mma_m16n8k16_f32_f16")
public func mmaM16n8k16F32F16(a: uint32x4, b: uint32x2, c: float32x4) -> float32x4 {
    c
}

/// Warp-cooperative Tensor Core MMA (`sm_80`+ / Ampere and newer):
/// `mma.sync.aligned.m16n8k16.row.col.f32.bf16.bf16.f32`.
@intrinsic("gpu_cuda_mma_m16n8k16_f32_bf16")
public func mmaM16n8k16F32Bf16(a: uint32x4, b: uint32x2, c: float32x4) -> float32x4 {
    c
}

/// Warp-cooperative shared-memory matrix load (`sm_75`+):
/// `ldmatrix.sync.aligned.m8n8.x1.shared.b16`.
@intrinsic("gpu_cuda_ldmatrix_x1")
public unsafe func ldmatrixX1(_smemPtr: *const uint8) -> uint32 {
    0
}

/// Transposed warp-cooperative shared-memory matrix load (`sm_75`+):
/// `ldmatrix.sync.aligned.m8n8.x1.trans.shared.b16`.
@intrinsic("gpu_cuda_ldmatrix_x1_trans")
public unsafe func ldmatrixX1Trans(_smemPtr: *const uint8) -> uint32 {
    0
}

/// Warp-cooperative shared-memory load of two `8×8` `b16` matrices (`sm_75`+):
/// `ldmatrix.sync.aligned.m8n8.x2.shared.b16`.
@intrinsic("gpu_cuda_ldmatrix_x2")
public unsafe func ldmatrixX2(_smemPtr: *const uint8) -> uint32x2 {
    uint32x2.splat(0)
}

/// Transposed warp-cooperative shared-memory load of two `8×8` `b16` matrices (`sm_75`+):
/// `ldmatrix.sync.aligned.m8n8.x2.trans.shared.b16`.
@intrinsic("gpu_cuda_ldmatrix_x2_trans")
public unsafe func ldmatrixX2Trans(_smemPtr: *const uint8) -> uint32x2 {
    uint32x2.splat(0)
}

/// Warp-cooperative shared-memory load of four `8×8` `b16` matrices (`sm_75`+):
/// `ldmatrix.sync.aligned.m8n8.x4.shared.b16`.
@intrinsic("gpu_cuda_ldmatrix_x4")
public unsafe func ldmatrixX4(_smemPtr: *const uint8) -> uint32x4 {
    uint32x4.splat(0)
}

/// Transposed warp-cooperative shared-memory load of four `8×8` `b16` matrices (`sm_75`+):
/// `ldmatrix.sync.aligned.m8n8.x4.trans.shared.b16`.
@intrinsic("gpu_cuda_ldmatrix_x4_trans")
public unsafe func ldmatrixX4Trans(_smemPtr: *const uint8) -> uint32x4 {
    uint32x4.splat(0)
}

/// Asynchronous 16-byte copy from device memory to `group var` memory, caching
/// in L1 and L2 (`cp.async.ca.shared.global`, `sm_80`+).
@intrinsic("gpu_cuda_cp_async_ca_16")
public unsafe func cpAsyncCa16(_smemDst: *mut uint8, _gmemSrc: *const uint8) {}

/// Asynchronous 16-byte copy from device memory to `group var` memory,
/// bypassing L1 (`cp.async.cg.shared.global`, `sm_80`+).
@intrinsic("gpu_cuda_cp_async_cg_16")
public unsafe func cpAsyncCg16(_smemDst: *mut uint8, _gmemSrc: *const uint8) {}

/// Commits all prior `cpAsync*` transfers issued by this thread into one
/// async-copy group (`cp.async.commit_group`, `sm_80`+).
@intrinsic("gpu_cuda_cp_async_commit")
public unsafe func cpAsyncCommit() {}

/// Waits until all committed `cpAsync*` groups have completed (`cp.async.wait_all`, `sm_80`+).
@intrinsic("gpu_cuda_cp_async_wait_all")
public unsafe func cpAsyncWaitAll() {}

/// Waits until all committed `cpAsync*` groups have completed (`cp.async.wait_group 0`, `sm_80`+).
@intrinsic("gpu_cuda_cp_async_wait_0")
public unsafe func cpAsyncWait0() {}

/// Waits until at most 1 committed `cpAsync*` group remains in flight (`cp.async.wait_group 1`, `sm_80`+).
@intrinsic("gpu_cuda_cp_async_wait_1")
public unsafe func cpAsyncWait1() {}
