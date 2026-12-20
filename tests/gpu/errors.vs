// Errors inside a kernel: the functions it calls can have `raises`, and it
// handles them with `try … except`.

package main

import "gpu"

enum MathError {
    Negative(int32)
    TooBig { by: int32 }
}

func root(x: int32) raises MathError -> int32 {
    if x < 0 { raise MathError.Negative(x) }
    if x > 100 { raise MathError.TooBig { by: x - 100 } }
    var r: int32 = 0
    while (r + 1) * (r + 1) <= x { r += 1 }
    r
}

func sumOfRoots(a: int32, b: int32) raises MathError -> int32 { root(a)? + root(b)? }

func positive(x: int32) raises int32 { if x < 0 { raise x } }

implement From<int32> for MathError { func from(x: int32) -> MathError { MathError.Negative(x * 10) } }

kernel func roots(a: &[int32], b: &[int32], out: &mut [int32]) {
    let i = gpu.index()
    if i >= out.len() { return }
    out[i] = try { sumOfRoots(a[i], b[i])? } except err {
        match err {
            MathError.Negative(x) => x
            MathError.TooBig { by } => -1000 - by
        }
    }
}

kernel func mixed(a: &[int32], out: &mut [int32]) {
    let i = gpu.index()
    if i >= out.len() { return }
    try raises MathError {
        positive(a[i])?
        if a[i] == 4 { return }
        out[i] = root(a[i])?
    } except err {
        if let MathError.Negative(x) = err { out[i] = x }
    }
}

func main() raises gpu.Error {
    let a: Vec<int32> = vec[16, -3, 9, 150, 4, 100]
    let b: Vec<int32> = vec[25, 1, -7, 1, 4, 0]
    var out: Vec<int32> = vec[0; 6]
    roots.launchBlocking(6, (&a, &b, &mut out))?
    println("{out:?}")
    var out: Vec<int32> = vec[1; 6]
    mixed.launchBlocking(6, (&a, &mut out))?
    println("{out:?}")
}
