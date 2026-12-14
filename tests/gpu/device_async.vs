// Host GPU API (`proposed_vertex_gpu.md` §5): Device, Buffer, Queue, Event,
// Grid (1D, 2D, Grid.groups), async launch, sub-slices, generic kernel on
// Buffer<float16>, and async panic recovery.

package main

import "gpu"

kernel func saxpy(a: float32, x: &[float32], y: &mut [float32]) {
    let i = gpu.index()
    if i < y.len() {
        y[i] = a * x[i] + y[i]
    }
}

kernel func scale<T: gpu.Float>(k: T, xs: &mut [T]) {
    let i = gpu.index()
    if i < xs.len() {
        xs[i] = xs[i] * k
    }
}

kernel func fill2d(w: uint32, h: uint32, out: &mut [uint32]) {
    let id = gpu.globalId()
    let x = id.x as uint32
    let y = id.y as uint32
    if x < w && y < h {
        out[(y * w + x) as uint] = y * 100 + x
    }
}

kernel func addOne(xs: &mut [uint32]) {
    let i = gpu.index()
    if i < xs.len() {
        xs[i] = xs[i] + 1
    }
}

kernel func failAt(at: uint, xs: &mut [uint32]) {
    let i = gpu.index()
    if i == at {
        panic("async boom")
    }
    if i < xs.len() {
        xs[i] = 999
    }
}

async func main() -> gpu.Result<()> {
    // Device discovery & properties (§5.2).
    let all = gpu.devices()
    let device = gpu.Device.default()?
    let limits = device.limits()
    println(
        "devices>=1={} name={} mem>0={} lim={} f16={}",
        all.len() >= 1,
        !device.name().isEmpty(),
        device.memory() > 0,
        limits.maxGroupSize >= 256 && limits.subgroupSize >= 1,
        device.supports(gpu.Feature.Float16),
    )

    // §5.2's exact workflow: upload, zeros, on(&device).launch(...).await, download().await.
    let host: Vec<float32> = vec[1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0]
    let x = device.upload(&host)?
    var y = device.zeros<float32>(host.len())?
    saxpy.on(&device).launch(host.len(), (2.0, &x, &mut y)).await?
    let out: Vec<float32> = y.download().await?
    println("saxpy={:?}", out)

    // copyFrom + upload + sub-slices (`slice` / `sliceMut`).
    var z = device.zeros<float32>(host.len())?
    z.copyFrom(&y)?
    saxpy.on(&device).launch(4, (10.0, x.slice(2..6), z.sliceMut(2..6))).await?
    println("sliced={:?}", z.download().await?)

    // Unified memory mapping (`asSlice`/`asMutSlice`): Some on unified, None on discrete.
    let mappedOk = match z.asSlice() {
        Some(s) => device.supports(gpu.Feature.UnifiedMemory) && s[2] == 36.0
        None => !device.supports(gpu.Feature.UnifiedMemory)
    }
    println("mapped={}", mappedOk)

    // 2D thread grid and explicit `Grid.groups((gx, gy), (bx, by))`.
    var mat = device.zeros<uint32>(12)?
    fill2d.on(&device).launch((4, 3), (4 as uint32, 3 as uint32, &mut mat)).await?
    let m1 = mat.download().await?
    println("2d={} {}", m1[0], m1[11])

    var mat2 = device.zeros<uint32>(64)?
    fill2d.on(&device).launch(gpu.Grid.groups((2, 2), (4, 4)), (8 as uint32, 8 as uint32, &mut mat2)).await?
    let m2 = mat2.download().await?
    println("groups={} {}", m2[0], m2[63])

    // Multiple queues + cross-queue Event synchronization + GPU timing.
    let q1 = device.queue()?
    let q2 = device.queue()?
    var seq = device.zeros<uint32>(8)?
    let t0 = q1.record()?
    addOne.on(&q1).launch(8, (&mut seq,)).await?
    let mid = q1.record()?
    q2.wait(&mid)?
    addOne.on(&q2).launch(8, (&mut seq,)).await?
    let t1 = q2.record()?
    t1.wait()?
    let _elapsed = t1.elapsedSince(&t0)?
    println("queues={:?} ready={}", seq.download().await?, t1.isReady())

    // Async launch with host Vecs + generic kernel with Buffer<float16>.
    let hx: Vec<float32> = vec[1.0, 2.0, 3.0, 4.0]
    var hy: Vec<float32> = vec[1.0, 2.0, 3.0, 4.0]
    saxpy.launch(hy.len(), (3.0, &hx, &mut hy)).await?
    println("hostAsync={:?}", hy)

    var halves = device.upload(&[1.0f16, 2.0f16, 3.0f16])?
    scale.on(&device).launch(3, (2.0f16, &mut halves)).await?
    let hOut = halves.download().await?
    println("f16={} {} {}", hOut[0], hOut[1], hOut[2])

    // Unpolled launch never runs.
    {
        let _unused = addOne.on(&device).launch(8, (&mut seq,))
    }
    println("unpolled={}", seq.download().await?[0])

    // Async panic returns `Err(Error.Panic { ... })` and leaves the GPU usable.
    var scratch = device.zeros<uint32>(8)?
    match failAt.on(&device).launch(8, (3, &mut scratch)).await {
        Err(gpu.Error.Panic { kernel, thread, message, .. }) => {
            println("asyncPanic={} {:?} {}", kernel, thread, message)
        }
        other => println("unexpected={:?}", other)
    }
    addOne.on(&device).launch(8, (&mut seq,)).await?
    println("afterPanic={}", seq.download().await?[0])
    Ok(())
}
