// Subgroup collectives, mixed subgroup+barrier control flow, multi-group
// parallel reduction, and explicit `Backend.Cpu` device execution
// (`proposed_vertex_gpu.md` §6.5). Prints the same on Metal, CUDA, and CPU.

package main

import "gpu"
import "gpu/subgroup"

@groupSize(64)
kernel func subgroupOps(out: &mut [uint32]) {
    let l = gpu.laneId() as uint32
    let v: uint32 = (l % 4) + 1
    let ones: uint32 = 1

    let sMin = subgroup.min(v)
    let sMax = subgroup.max(v)
    let inc = subgroup.inclusiveSum(ones)
    let exc = subgroup.exclusiveSum(ones)
    let shf = subgroup.shuffle(l, 2)
    let sxor = subgroup.shuffleXor(l, 1)
    let sup = subgroup.shuffleUp(l, 1)
    let sdn = subgroup.shuffleDown(l, 1)
    let bcast = subgroup.broadcast(l + 10, 3)
    let bfirst = subgroup.broadcastFirst(l + 100)
    let mask = subgroup.ballot(l < 4)
    let hasThree = subgroup.any(l == 3)
    let allUnder64 = subgroup.all(l < 64)
    let allUnder2 = subgroup.all(l < 2)

    if gpu.localIndex() == 0 {
        out[0] = sMin
        out[1] = sMax
        out[2] = shf
        out[3] = sxor
        out[4] = bcast
        out[5] = bfirst
        out[6] = mask as uint32
        out[7] = if hasThree { 1 } else { 0 }
        out[8] = if allUnder64 { 1 } else { 0 }
        out[9] = if allUnder2 { 1 } else { 0 }
    }
    if gpu.localIndex() == 2 {
        out[10] = sdn
    }
    if gpu.localIndex() == 3 {
        out[11] = inc
        out[12] = exc
        out[13] = sup
    }
}

// Subgroup-uniform collective inside one subgroup followed by a workgroup barrier.
// (128 threads: at least two subgroups, of 32 or of 64.)
@groupSize(128)
kernel func mixedSubgroupBarrier(out: &mut [uint32]) {
    group var slot: [uint32; 2]
    let sg = gpu.subgroupId()
    if sg == 1 {
        let s = subgroup.sum(1u32)
        if subgroup.isFirst() {
            slot[1] = s
        }
    } else if sg == 0 {
        if subgroup.isFirst() {
            slot[0] = 7
        }
    }
    gpu.barrier()
    if gpu.localIndex() == 0 {
        out[0] = slot[0]
        out[1] = slot[1]
    }
}

// Multi-group workgroup reduction to exercise parallel thread-pool execution.
@groupSize(64)
kernel func multiGroupSum(xs: &[uint32], out: &mut [uint32]) {
    group var buf: [uint32; 64]
    let l = gpu.localIndex()
    let i = gpu.index()
    buf[l] = if i < xs.len() { xs[i] } else { 0 }
    gpu.barrier()
    if l == 0 {
        var total: uint32 = 0
        var k: uint = 0
        while k < 64 {
            total += buf[k]
            k += 1
        }
        out[gpu.groupId().x] = total
    }
}

async func main() -> gpu.Result<()> {
    var ops: Vec<uint32> = vec[0; 14]
    subgroupOps.launchBlocking(gpu.Grid.groups(1, 64), (&mut ops,))?
    println("ops={:?}", ops)

    var mixed: Vec<uint32> = vec[0; 2]
    mixedSubgroupBarrier.launchBlocking(gpu.Grid.groups(1, 128), (&mut mixed,))?
    println("mixed={} nonzero={}", mixed[0], mixed[1] > 0)

    // 16 workgroups × 64 threads = 1024 elements.
    let xs: Vec<uint32> = vec[3; 1024]
    var sums: Vec<uint32> = vec[0; 16]
    multiGroupSum.launchBlocking(xs.len(), (&xs, &mut sums))?
    println("groups={} first={} last={}", sums.len(), sums[0], sums[15])

    // When the CPU fallback device is enumerated, run directly on it with
    // `Buffer`, `Queue`, and `Event` and verify identical results.
    for dev in gpu.devices().intoIter() {
        if dev.backend() == gpu.Backend.Cpu {
            let q = dev.queue()?
            let dxs = dev.upload(&xs)?
            var dout = dev.zeros<uint32>(16)?
            let t0 = q.record()?
            multiGroupSum.on(&q).launch(xs.len(), (&dxs, &mut dout)).await?
            let t1 = q.record()?
            q.sync()?
            assert(t1.isReady())
            let _elapsed = t1.elapsedSince(&t0)?
            let got = dout.download().await?
            assertEq(got[0], 192)
            assertEq(got[15], 192)
        }
    }
    println("ok")
    Ok(())
}
