// Generic kernels (`proposed_vertex_gpu.md` §4.5): each launch instantiates
// the kernel for its types, and the device module holds every instance.

package main

import "gpu"

kernel func scale<T: gpu.Float>(k: T, xs: &mut [T]) {
    let i = gpu.index()
    if i < xs.len() { xs[i] = xs[i] * k }
}

// Two type parameters, and a constant through `fromFloat32`.
kernel func mix<T: gpu.Float, U: gpu.Float>(xs: &[T], out: &mut [U]) {
    let i = gpu.index()
    if i < out.len() {
        out[i] = U.fromFloat32(xs[i].toFloat32() + 0.5)
    }
}

func main() -> gpu.Result<()> {
    var halves: Vec<float16> = vec[1.5f16; 5]
    let n = halves.len()
    scale.launchBlocking(n, (2.0 as float16, &mut halves))?    // instantiates scale<float16>
    var floats: Vec<float32> = vec[3.0; 3]
    scale.launchBlocking(floats.len(), (0.5f32, &mut floats))?
    var brains: Vec<bfloat16> = vec[1.0 as bfloat16; 2]
    scale.launchBlocking(2, (3.0 as bfloat16, &mut brains))?
    var out: Vec<float32> = vec[0.0; 3]
    mix.launchBlocking(3, (&halves, &mut out))?
    println("{:?} {:?} {:?} {:?}", halves, floats, brains, out)
    Ok(())
}
