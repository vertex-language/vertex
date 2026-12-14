// Kernel panics returned as `Err(gpu.Error.Panic { ... })` (`proposed_vertex_gpu.md` §4.6):
// bounds checks, division by zero, `Option.unwrap()`, `panic(...)`, and `assert(...)`
// all end only the failing thread and leave the GPU usable for later launches.

package main

import "gpu"

kernel func oob(xs: &[int32], out: &mut [int32]) {
    let i = gpu.index()
    if i == 2 {
        out[0] = xs[10]
    }
}

kernel func divZero(a: int32, b: int32, out: &mut [int32]) {
    let i = gpu.index()
    if i == 3 {
        out[0] = a / b
    }
}

kernel func unwrapNone(out: &mut [int32]) {
    let i = gpu.index()
    if i == 4 {
        let x: Option<int32> = None
        out[0] = x.unwrap()
    }
}

kernel func explicitPanic(out: &mut [int32]) {
    let i = gpu.index()
    if i == 7 {
        panic("boom!")
    }
    if i < out.len() {
        out[i] = 1
    }
}

kernel func assertFail(out: &mut [int32]) {
    let i = gpu.index()
    if i == 5 {
        assert(i != 5)
    }
    if i < out.len() {
        out[i] = 1
    }
}

kernel func okAfter(xs: &mut [int32]) {
    let i = gpu.index()
    if i < xs.len() {
        xs[i] = xs[i] + 10
    }
}

func show(res: gpu.Result<()>) {
    match res {
        Ok(()) => println("ok")
        Err(gpu.Error.Panic { kernel, location, thread, message }) => {
            let hasLoc = location.contains(":")
            println("panic kernel={} loc={} thread={:?} msg={}", kernel, hasLoc, thread, message)
        }
        Err(e) => println("other: {:?}", e)
    }
}

func main() -> gpu.Result<()> {
    let xs: Vec<int32> = vec[1, 2, 3, 4]
    var out: Vec<int32> = vec[99, 99, 99, 99]

    show(oob.launchBlocking(8, (&xs, &mut out)))
    // Failed launch must not copy `&mut` slices back.
    println("out0={}", out[0])

    show(divZero.launchBlocking(8, (10, 0, &mut out)))
    show(unwrapNone.launchBlocking(8, (&mut out,)))
    show(explicitPanic.launchBlocking(16, (&mut out,)))
    show(assertFail.launchBlocking(16, (&mut out,)))

    // Later launches still succeed after earlier panics.
    var ok: Vec<int32> = vec[1, 2, 3, 4]
    okAfter.launchBlocking(ok.len(), (&mut ok,))?
    println("{:?}", ok)
    Ok(())
}
