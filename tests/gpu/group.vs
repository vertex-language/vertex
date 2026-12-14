// Group memory and @groupSize (`proposed_vertex_gpu.md` §4.4): §4.4's
// kernel, and two group vars that must start zeroed in every launch.

package main

import "gpu"
import "gpu/subgroup"

@groupSize(256)
kernel func groupSums(xs: &[float32], sums: &mut [float32]) {
    group var partial: [float32; 64]          // one slot per subgroup; 64 covers 4-lane subgroups
    let i = gpu.index()
    let v = if i < xs.len() { xs[i] } else { 0.0 }
    let s = subgroup.sum(v)
    if subgroup.isFirst() {
        partial[gpu.subgroupId()] = s
    }
    gpu.barrier()
    if gpu.localIndex() == 0 {
        var total: float32 = 0.0
        for k in 0..gpu.subgroups() {
            total += partial[k]
        }
        sums[gpu.groupId().x] = total
    }
}

// Two group vars of different types, and a reversal through group memory.
@groupSize(64)
kernel func reverse(xs: &mut [uint32], flags: &mut [uint32]) {
    group var tile: [uint32; 64]
    group var seen: [uint8; 64]
    let l = gpu.localIndex()
    let i = gpu.index()
    if seen[l] != 0 {
        flags[0] = 1                           // never: group memory starts zeroed
    }
    if i < xs.len() {
        tile[l] = xs[i]
        seen[l] = 1
    }
    gpu.barrier()
    if i < xs.len() {
        xs[i] = tile[63 - l]
    }
}

func main() -> gpu.Result<()> {
    var xs: Vec<float32> = Vec.new()
    var n: uint = 0
    while n < 1000 {
        xs.push(1.0)
        n += 1
    }
    var sums: Vec<float32> = vec[0.0; 4]
    groupSums.launchBlocking(xs.len(), (&xs, &mut sums))?
    println("{:?}", sums)

    var ys: Vec<uint32> = Vec.new()
    var m: uint32 = 0
    while m < 128 {
        ys.push(m)
        m += 1
    }
    var flags: Vec<uint32> = vec[0; 1]
    reverse.launchBlocking(ys.len(), (&mut ys, &mut flags))?
    // Twice: the first launch's group memory doesn't leak into the second.
    reverse.launchBlocking(ys.len(), (&mut ys, &mut flags))?
    println("{} {} {} {} {:?}", ys[0], ys[63], ys[64], ys[127], flags)
    Ok(())
}
