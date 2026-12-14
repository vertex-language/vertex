// std's float methods in kernels (`x.exp()`, `x.tanh()`, ...). On a GPU
// they become obsidian's `FMath` operations, or short sequences of them
// (`vsc_codegen_obsidian::gpu_libm`); on the CPU fallback, and here on the
// host, they call the C math library. Each function is compared, element by
// element, with the host's result, in units in the last place.

package main

import "gpu"

func f(which: uint32, x: float32, y: float32) -> float32 {
    match which {
        0 => x.exp()
        1 => x.exp2()
        2 => x.ln()
        3 => x.log2()
        4 => x.sin()
        5 => x.cos()
        6 => x.tan()
        7 => x.abs().powf(y)
        8 => x.log10()
        9 => x.expM1()
        10 => x.ln1p()
        11 => x.tanh()
        12 => x.sinh()
        13 => x.cosh()
        14 => x.asinh()
        15 => x.acosh()
        16 => x.atanh()
        17 => x.cbrt()
        _ => x.hypot(y)
    }
}

kernel func apply(which: uint32, xs: &[float32], ys: &[float32], out: &mut [float32]) {
    let i = gpu.index()
    if i < out.len() {
        out[i] = f(which, xs[i], ys[i])
    }
}

/// How far `got` is from `want`, in units in the last place of `want`.
/// NaN matches NaN, and infinities and zeros must match exactly.
func ulps(got: float32, want: float32) -> float64 {
    if want.isNan() {
        return if got.isNan() { 0.0 } else { 1.0e9 }
    }
    if got.toBits() == want.toBits() {
        return 0.0
    }
    if got == want {
        return 1.0e9                                    // a zero with the wrong sign
    }
    // GPUs may flush subnormal results to zero (Apple's do).
    if want.abs() < float32.MIN_POSITIVE && got.abs() < float32.MIN_POSITIVE {
        return 0.0
    }
    if got.isNan() || got.isInfinite() || want.isInfinite() || want == 0.0 {
        return 1.0e9
    }
    let a = want.abs()
    let ulp = (float32.fromBits(a.toBits() + 1) - a) as float64
    ((got as float64) - (want as float64)).abs() / ulp
}

func main() -> gpu.Result<()> {
    let names = [
        "exp", "exp2", "ln", "log2", "sin", "cos", "tan", "powf", "log10", "expM1",
        "ln1p", "tanh", "sinh", "cosh", "asinh", "acosh", "atanh", "cbrt", "hypot",
    ]
    // Metal's precise math is within 4 ulp (6 for `tan`, 16 for `pow`); the
    // functions built from it get a little more.
    let tolerance: [float64; 19] = [4.0, 4.0, 4.0, 4.0, 4.0, 4.0, 6.0, 16.0, 6.0, 8.0, 8.0, 8.0, 8.0, 8.0, 8.0, 8.0, 8.0, 2.0, 2.0]
    var xs: Vec<float32> = vec[
        -100.0, -30.0, -10.0, -3.5, -1.0, -0.75, -0.1, -1.0e-3, -1.0e-6, 1.0e-7, 1.0e-4,
        0.01, 0.3, 0.5, 0.9, 1.0, 1.5, 2.0, 3.25, 7.0, 12.5, 30.0, 80.0, 100.0, 5000.0,
        1.0e20,
    ]
    // Special values: exact results only.
    let inf = float32.INFINITY
    for v in [0.0f32, -0.0, inf, -inf, float32.NAN, -1.0, 1.0] {
        xs.push(v)
    }
    var ys: Vec<float32> = Vec.new()
    for i in 0..xs.len() {
        ys.push(0.37 * (i as float32) - 2.0)
    }
    ys[xs.len() - 3] = float32.NAN                     // hypot(inf, NaN) is inf
    var failures = 0
    for which in 0..19u32 {
        var out: Vec<float32> = vec[0.0; xs.len()]
        apply.launchBlocking(xs.len(), (which, &xs, &ys, &mut out))?
        var worst: float64 = 0.0
        var at = 0
        for i in 0..xs.len() {
            let e = ulps(out[i], f(which, xs[i], ys[i]))
            if e > worst {
                worst = e
                at = i
            }
        }
        let w = which as uint
        if worst > tolerance[w] {
            failures += 1
            println(
                "{}: {} ulp at x = {:e}, y = {:e}: got {:e}, want {:e}",
                names[w], worst, xs[at], ys[at], out[at], f(which, xs[at], ys[at]),
            )
        }
    }
    println("19 functions, {} inputs each, {} failed", xs.len(), failures)
    Ok(())
}
