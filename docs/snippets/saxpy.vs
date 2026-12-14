package main

import "gpu"

kernel func saxpy(a: float32, x: &[float32], y: &mut [float32]) {
    let i = gpu.index()
    if i < y.len() {
        y[i] = a * x[i] + y[i]
    }
}

func main() -> gpu.Result<()> {
    let x: Vec<float32> = vec[1.0; 1_000_000]
    var y: Vec<float32> = vec[2.0; 1_000_000]
    saxpy.launchBlocking(y.len(), (2.0, &x, &mut y))?
    println("{}", y[0]) // 4
    Ok(())
}
