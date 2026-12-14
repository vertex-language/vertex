package main

// One program, host and GPU (`proposed_vertex_gpu.md` §4.1): the kernels are
// built for the GPU beside the host code (a .metallib on macOS, PTX on
// Linux), embedded in the executable, and launched with `launchBlocking`.
// It prints the same on Metal and on CUDA.

import "gpu"

kernel func saxpy(a: float32, x: &[float32], y: &mut [float32]) {
    let i = gpu.index()
    if i < y.len() {
        y[i] = a * x[i] + y[i]
    }
}

struct Affine {
    scale: float32
    shift: float32
    count: uint32
}

implement Copy for Affine {}
implement Clone for Affine {
    func clone(&self) -> Affine { *self }
}

// A struct by value; 1000 threads, so the last group is partial.
kernel func affine(t: Affine, xs: &mut [float32]) {
    let i = gpu.index()
    if i < xs.len() {
        xs[i] = xs[i] * t.scale + t.shift + t.count as float32
    }
}

// `&T` and `&mut T`: one value each.
kernel func total(xs: &[uint32], k: &uint32, out: &mut uint32) {
    if gpu.index() == 0 {
        var s: uint32 = 0
        for x in xs.iter() {
            s += *x
        }
        *out = s * *k
    }
}

// `unwrap` in a kernel: a panic there would end the thread.
kernel func doubled(xs: &[int32], out: &mut [int32]) {
    let i = gpu.index()
    if i < out.len() {
        out[i] = xs.get(i).copied().unwrap() * 2
    }
}

// SIMD vectors and half floats in buffers.
kernel func vecs(v: &mut [float32x4], h: &mut [float16]) {
    let i = gpu.index()
    if i < v.len() {
        v[i] = v[i] * float32x4.splat(2.0)
    }
    if i < h.len() {
        h[i] = h[i] + 0.5f16
    }
}

func main() -> gpu.Result<()> {
    let x: Vec<float32> = vec[1.0; 1_000_000]
    var y: Vec<float32> = vec[2.0; 1_000_000]
    saxpy.launchBlocking(y.len(), (2.0, &x, &mut y))?
    println("{} {}", y[0], y[999_999])

    var xs: Vec<float32> = Vec.new()
    var n: uint = 0
    while n < 1000 {
        xs.push(n as float32)
        n += 1
    }
    let t = Affine { scale: 2.0, shift: 0.5, count: 3 }
    affine.launchBlocking(xs.len(), (t, &mut xs))?
    println("{} {}", xs[0], xs[999])
    // Again, with the pipeline it made the first time.
    affine.launchBlocking(xs.len(), (t, &mut xs))?
    println("{}", xs[1])

    let us: Vec<uint32> = vec[1, 2, 3, 4, 5]
    var out: uint32 = 0
    total.launchBlocking(1, (&us, &10, &mut out))?
    println("{}", out)

    let src: Vec<int32> = vec[5, -6, 7]
    var dst: Vec<int32> = vec[0; 3]
    doubled.launchBlocking(3, (&src, &mut dst))?
    println("{:?}", dst)

    // An empty slice, with no threads and with some.
    var none: Vec<float32> = Vec.new()
    affine.launchBlocking(0, (t, &mut none))?
    affine.launchBlocking(4, (t, &mut none))?
    println("{}", none.len())

    var v: Vec<float32x4> = vec[float32x4.fromArray([1.0, 2.0, 3.0, 4.0]); 2]
    var h: Vec<float16> = vec[1.0f16, 2.0f16, 3.0f16]
    vecs.launchBlocking(3, (&mut v, &mut h))?
    println("{:?} {:?}", v, h)
    Ok(())
}
