// Dropping down to hardware (`proposed_vertex_gpu.md` §4.7, phase 5):
// single-source GEMM with backend-specific tensor/matrix-unit paths
// (`gpu/cuda` Tensor Core `mma.sync` + `ldmatrix`, `gpu/metal`
// `simdgroup_matrix_8x8`) beside a portable tiled GEMM (`group var` +
// `gpu.barrier()`), verified against each other on Metal, CUDA, AMD and CPU.

package main

import "gpu"
import { get as envGet } from "env"
@cfg(gpu = "cuda")
import cuda from "gpu/cuda"
@cfg(gpu = "metal")
import metal from "gpu/metal"

// Portable tiled GEMM (`16×16` block tile, `group var` + `gpu.barrier()`).
// Runs unchanged on CUDA, Metal, AMD, and the CPU fallback.
@groupSize(256)
kernel func gemmPortable(a: &[float16], b: &[float16], c: &mut [float32], m: uint, n: uint, k: uint) {
    group var sA: [float16; 256]
    group var sB: [float16; 256]

    let lid = gpu.localIndex()
    let lr = lid / 16
    let lc = lid % 16
    let row = gpu.groupId().y * 16 + lr
    let col = gpu.groupId().x * 16 + lc

    var acc: float32 = 0.0
    var kt: uint = 0
    while kt < k {
        let aCol = kt + lc
        let bRow = kt + lr
        sA[lr * 16 + lc] = if row < m && aCol < k { a[row * k + aCol] } else { 0.0f16 }
        sB[lr * 16 + lc] = if bRow < k && col < n { b[bRow * n + col] } else { 0.0f16 }
        gpu.barrier()
        var kk: uint = 0
        while kk < 16 {
            acc += (sA[lr * 16 + kk] as float32) * (sB[kk * 16 + lc] as float32)
            kk += 1
        }
        gpu.barrier()
        kt += 16
    }

    if row < m && col < n {
        c[row * n + col] = acc
    }
}

// Hardware-accelerated `64×64` tiled GEMM (`@groupSize(256)` = 8 subgroups of 32):
// - CUDA (`sm_75`+): `gpu/cuda` `ldmatrix` + `mmaM16n8k8F32F16` Tensor Cores.
// - Metal (Apple silicon): `gpu/metal` `simdgroup_matrix_8x8` (`f16 × f16 -> f32`).
// - AMD and the CPU fallback: `4×4`-per-thread tiled accumulation in the same
//   workgroup layout (it doesn't depend on the subgroup size: AMD's are 32 or 64).
// Requires `m`, `n` multiples of 64 and `k` a multiple of 32.
@groupSize(256)
kernel func gemmFast(a: &[float16], b: &[float16], c: &mut [float32], m: uint, n: uint, k: uint) {
    // Stride-padded shared tiles (stride 40 for A = 80 B, stride 72 for B = 144 B:
    // both multiples of 16 B for `ldmatrix` while avoiding shared-memory bank conflicts).
    group var sA: [float16; 2560]  // 64 rows × 40 stride (active cols 0..32)
    group var sB: [float16; 2304]  // 32 rows × 72 stride (active cols 0..64)

    let lid = gpu.localIndex()
    let bx = gpu.groupId().x * 64
    let by = gpu.groupId().y * 64

    // Thread coordinates for loading `sA` (`64×32` = 2048 elems -> 8 elems/thread)
    // and `sB` (`32×64` = 2048 elems -> 8 elems/thread).
    let aRow = lid / 4           // 0..64
    let aCol0 = (lid % 4) * 8    // 0, 8, 16, 24
    let bRow = lid / 8           // 0..32
    let bCol0 = (lid % 8) * 8    // 0, 8, ..., 56

    let sg = gpu.subgroupId()    // 0..8
    let lane = gpu.laneId()      // 0..32
    let sgRow = (sg / 2) * 16    // 0, 16, 32, 48
    let sgCol = (sg % 2) * 32    // 0, 32

    @cfg(gpu = "cuda")
    {
        var c0 = float32x4.splat(0.0)
        var c1 = float32x4.splat(0.0)
        var c2 = float32x4.splat(0.0)
        var c3 = float32x4.splat(0.0)

        let aLdRow = sgRow + (lane % 16)
        let bLdRow = lane % 8
        let bLdHalf = ((lane / 8) % 2) * 8

        var kt: uint = 0
        while kt < k {
            unsafe {
                let gA = a.asPtr().add((by + aRow) * k + kt + aCol0) as *const uint32x4
                let lA = sA.asMutPtr().add(aRow * 40 + aCol0) as *mut uint32x4
                *lA = *gA
                let gB = b.asPtr().add((kt + bRow) * n + bx + bCol0) as *const uint32x4
                let lB = sB.asMutPtr().add(bRow * 72 + bCol0) as *mut uint32x4
                *lB = *gB
            }
            gpu.barrier()

            var kk: uint = 0
            while kk < 32 {
                let pa = unsafe { sA.asPtr().add(aLdRow * 40 + kk) as *const uint8 }
                let pb01 = unsafe { sB.asPtr().add((kk + bLdRow) * 72 + sgCol + bLdHalf) as *const uint8 }
                let pb23 = unsafe { sB.asPtr().add((kk + bLdRow) * 72 + sgCol + 16 + bLdHalf) as *const uint8 }
                let fa = unsafe { cuda.ldmatrixX2(pa) }
                let fb01 = unsafe { cuda.ldmatrixX2Trans(pb01) }
                let fb23 = unsafe { cuda.ldmatrixX2Trans(pb23) }
                c0 = cuda.mmaM16n8k8F32F16(fa, fb01[0], c0)
                c1 = cuda.mmaM16n8k8F32F16(fa, fb01[1], c1)
                c2 = cuda.mmaM16n8k8F32F16(fa, fb23[0], c2)
                c3 = cuda.mmaM16n8k8F32F16(fa, fb23[1], c3)
                kk += 8
            }
            gpu.barrier()
            kt += 32
        }

        // Write `m16n8k8` output fragments for each of the four `16×8` tiles.
        let r0 = by + sgRow + (lane / 4)
        let r1 = r0 + 8
        let tc = (lane % 4) * 2
        let col0 = bx + sgCol + tc
        c[r0 * n + col0] = c0[0]
        c[r0 * n + col0 + 1] = c0[1]
        c[r1 * n + col0] = c0[2]
        c[r1 * n + col0 + 1] = c0[3]

        c[r0 * n + col0 + 8] = c1[0]
        c[r0 * n + col0 + 9] = c1[1]
        c[r1 * n + col0 + 8] = c1[2]
        c[r1 * n + col0 + 9] = c1[3]

        c[r0 * n + col0 + 16] = c2[0]
        c[r0 * n + col0 + 17] = c2[1]
        c[r1 * n + col0 + 16] = c2[2]
        c[r1 * n + col0 + 17] = c2[3]

        c[r0 * n + col0 + 24] = c3[0]
        c[r0 * n + col0 + 25] = c3[1]
        c[r1 * n + col0 + 24] = c3[2]
        c[r1 * n + col0 + 25] = c3[3]
    }

    @cfg(gpu = "metal")
    {
        var c00 = metal.zero8x8F32()
        var c01 = metal.zero8x8F32()
        var c02 = metal.zero8x8F32()
        var c03 = metal.zero8x8F32()
        var c10 = metal.zero8x8F32()
        var c11 = metal.zero8x8F32()
        var c12 = metal.zero8x8F32()
        var c13 = metal.zero8x8F32()

        var kt: uint = 0
        while kt < k {
            unsafe {
                let gA = a.asPtr().add((by + aRow) * k + kt + aCol0) as *const uint32x4
                let lA = sA.asMutPtr().add(aRow * 40 + aCol0) as *mut uint32x4
                *lA = *gA
                let gB = b.asPtr().add((kt + bRow) * n + bx + bCol0) as *const uint32x4
                let lB = sB.asMutPtr().add(bRow * 72 + bCol0) as *mut uint32x4
                *lB = *gB
            }
            gpu.barrier()

            var kk: uint = 0
            while kk < 32 {
                let ma0 = unsafe { metal.load8x8F16(sA.asPtr().add(sgRow * 40 + kk), 40) }
                let ma1 = unsafe { metal.load8x8F16(sA.asPtr().add((sgRow + 8) * 40 + kk), 40) }
                let mb0 = unsafe { metal.load8x8F16(sB.asPtr().add(kk * 72 + sgCol), 72) }
                let mb1 = unsafe { metal.load8x8F16(sB.asPtr().add(kk * 72 + sgCol + 8), 72) }
                let mb2 = unsafe { metal.load8x8F16(sB.asPtr().add(kk * 72 + sgCol + 16), 72) }
                let mb3 = unsafe { metal.load8x8F16(sB.asPtr().add(kk * 72 + sgCol + 24), 72) }

                c00 = metal.mma8x8F16F32(ma0, mb0, c00)
                c01 = metal.mma8x8F16F32(ma0, mb1, c01)
                c02 = metal.mma8x8F16F32(ma0, mb2, c02)
                c03 = metal.mma8x8F16F32(ma0, mb3, c03)
                c10 = metal.mma8x8F16F32(ma1, mb0, c10)
                c11 = metal.mma8x8F16F32(ma1, mb1, c11)
                c12 = metal.mma8x8F16F32(ma1, mb2, c12)
                c13 = metal.mma8x8F16F32(ma1, mb3, c13)
                kk += 8
            }
            gpu.barrier()
            kt += 32
        }

        let base = unsafe { c.asMutPtr().add((by + sgRow) * n + bx + sgCol) }
        unsafe {
            metal.store8x8F32(c00, base, n)
            metal.store8x8F32(c01, base.add(8), n)
            metal.store8x8F32(c02, base.add(16), n)
            metal.store8x8F32(c03, base.add(24), n)
            metal.store8x8F32(c10, base.add(8 * n), n)
            metal.store8x8F32(c11, base.add(8 * n + 8), n)
            metal.store8x8F32(c12, base.add(8 * n + 16), n)
            metal.store8x8F32(c13, base.add(8 * n + 24), n)
        }
    }

    @cfg(any(gpu = "cpu", gpu = "hip"))
    {
        let tr = (lid / 16) * 4
        let tc = (lid % 16) * 4
        var acc: [float32; 16] = [0.0; 16]

        var kt: uint = 0
        while kt < k {
            var e: uint = 0
            while e < 8 {
                sA[aRow * 40 + aCol0 + e] = a[(by + aRow) * k + (kt + aCol0 + e)]
                sB[bRow * 72 + bCol0 + e] = b[(kt + bRow) * n + (bx + bCol0 + e)]
                e += 1
            }
            gpu.barrier()

            var kk: uint = 0
            while kk < 32 {
                var r: uint = 0
                while r < 4 {
                    let av = sA[(tr + r) * 40 + kk] as float32
                    var col: uint = 0
                    while col < 4 {
                        acc[r * 4 + col] += av * (sB[kk * 72 + tc + col] as float32)
                        col += 1
                    }
                    r += 1
                }
                kk += 1
            }
            gpu.barrier()
            kt += 32
        }

        var r: uint = 0
        while r < 4 {
            var col: uint = 0
            while col < 4 {
                c[(by + tr + r) * n + (bx + tc + col)] = acc[r * 4 + col]
                col += 1
            }
            r += 1
        }
    }
}

// Verifies `@cfg(gpu = ...)` selects the matching backend in single-source builds.
kernel func whichBackend(out: &mut [uint32]) {
    if gpu.index() == 0 {
        var tag: uint32 = 0
        @cfg(gpu = "cuda")
        { tag = 1 }
        @cfg(gpu = "metal")
        { tag = 2 }
        @cfg(gpu = "cpu")
        { tag = 3 }
        @cfg(gpu = "hip")
        { tag = 4 }
        out[0] = tag
    }
}

func main() -> gpu.Result<()> {
    let dev = gpu.Device.default()?
    var tag: Vec<uint32> = vec[0; 1]
    whichBackend.launchBlocking(1, (&mut tag,))?
    let expectedTag: uint32 = match dev.backend() {
        gpu.Backend.Cuda => 1
        gpu.Backend.Metal => 2
        gpu.Backend.Cpu => 3
        gpu.Backend.Hip => 4
        _ => 0
    }
    assertEq(tag[0], expectedTag)
    println("cfgBackend=ok")

    // Exact small-integer f16 inputs (representable without rounding) so both
    // portable and tensor-core / simdgroup_matrix paths match with 0.0 error.
    let m: uint = 128
    let n: uint = 128
    let k: uint = 128
    var a: Vec<float16> = Vec.withCapacity(m * k)
    var b: Vec<float16> = Vec.withCapacity(k * n)
    var i: uint = 0
    while i < m {
        var j: uint = 0
        while j < k {
            a.push((((i * 3 + j) % 5) as float32 - 2.0) as float16)
            j += 1
        }
        i += 1
    }
    i = 0
    while i < k {
        var j: uint = 0
        while j < n {
            b.push((((i + j * 2) % 5) as float32 - 2.0) as float16)
            j += 1
        }
        i += 1
    }

    let dA = dev.upload(&a)?
    let dB = dev.upload(&b)?
    var dCPort = dev.zeros<float32>(m * n)?
    var dCFast = dev.zeros<float32>(m * n)?

    gemmPortable.on(&dev).launchBlocking(gpu.Grid.groups((n / 16, m / 16), 256), (&dA, &dB, &mut dCPort, m, n, k))?
    gemmFast.on(&dev).launchBlocking(gpu.Grid.groups((n / 64, m / 64), 256), (&dA, &dB, &mut dCFast, m, n, k))?

    let cPort = dCPort.downloadBlocking()?
    let cFast = dCFast.downloadBlocking()?

    var maxDiff: float32 = 0.0
    var idx: uint = 0
    while idx < m * n {
        let diff = cPort[idx] - cFast[idx]
        let ad = if diff < 0.0 { -diff } else { diff }
        if ad > maxDiff {
            maxDiff = ad
        }
        idx += 1
    }
    // Check spot values against CPU reference formula.
    var ref00: float32 = 0.0
    var refLast: float32 = 0.0
    var kk: uint = 0
    while kk < k {
        ref00 += (a[kk] as float32) * (b[kk * n] as float32)
        refLast += (a[(m - 1) * k + kk] as float32) * (b[kk * n + (n - 1)] as float32)
        kk += 1
    }
    assertEq(cPort[0], ref00)
    assertEq(cFast[0], ref00)
    assertEq(cPort[m * n - 1], refLast)
    assertEq(cFast[m * n - 1], refLast)
    println("gemm maxDiff={} c00={} cLast={}", maxDiff, cFast[0], cFast[m * n - 1])

    // Optional `1024×1024×1024` performance benchmark (`VERTEX_GPU_BENCH=1`):
    // confirms hardware tensor-core / simdgroup_matrix GEMM beats portable tiled GEMM.
    if let Some(v) = envGet("VERTEX_GPU_BENCH") {
        if v == "1" {
            let bm: uint = 1024
            let bn: uint = 1024
            let bk: uint = 1024
            let ha: Vec<float16> = vec[0.5f16; bm * bk]
            let hb: Vec<float16> = vec[0.5f16; bk * bn]
            let ba = dev.upload(&ha)?
            let bb = dev.upload(&hb)?
            var bcp = dev.zeros<float32>(bm * bn)?
            var bcf = dev.zeros<float32>(bm * bn)?
            let q = dev.queue()?

            // Warmup
            gemmPortable.on(&q).launchBlocking(gpu.Grid.groups((bn / 16, bm / 16), 256), (&ba, &bb, &mut bcp, bm, bn, bk))?
            gemmFast.on(&q).launchBlocking(gpu.Grid.groups((bn / 64, bm / 64), 256), (&ba, &bb, &mut bcf, bm, bn, bk))?
            q.sync()?

            let iters: uint = 5
            let p0 = q.record()?
            var it: uint = 0
            while it < iters {
                gemmPortable.on(&q).launchBlocking(gpu.Grid.groups((bn / 16, bm / 16), 256), (&ba, &bb, &mut bcp, bm, bn, bk))?
                it += 1
            }
            let p1 = q.record()?
            p1.wait()?
            let portNs = p1.elapsedSince(&p0)?.asNanos() as float64 / (iters as float64)

            let f0 = q.record()?
            it = 0
            while it < iters {
                gemmFast.on(&q).launchBlocking(gpu.Grid.groups((bn / 64, bm / 64), 256), (&ba, &bb, &mut bcf, bm, bn, bk))?
                it += 1
            }
            let f1 = q.record()?
            f1.wait()?
            let fastNs = f1.elapsedSince(&f0)?.asNanos() as float64 / (iters as float64)

            let checkP = bcp.downloadBlocking()?
            let checkF = bcf.downloadBlocking()?
            assertEq(checkP[0], 256.0)
            assertEq(checkF[0], 256.0)
            assertEq(checkF[bm * bn - 1], 256.0)

            let flops: float64 = 2.0 * (bm as float64) * (bn as float64) * (bk as float64)
            let portGflops = flops / portNs
            let fastGflops = flops / fastNs
            let speedup = portNs / fastNs
            println(
                "bench 1024x1024x1024 ({:?}): portable={:.2}ms ({:.1} GFLOPS) fast={:.2}ms ({:.1} GFLOPS) speedup={:.2}x",
                dev.backend(),
                portNs / 1_000_000.0,
                portGflops,
                fastNs / 1_000_000.0,
                fastGflops,
                speedup,
            )
            assert(fastNs < portNs)
        }
    }
    Ok(())
}
