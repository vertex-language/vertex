//@ compile-flags: -Z parse-only
// `kernel func` declares a GPU kernel: `@kernel func`. It must be a top-level
// function without a receiver, and `kernel` is a keyword only before `func`.

package main

kernel func saxpy(a: float32, x: &[float32], y: &mut [float32]) {}

public kernel func scale<T>(k: T, xs: &mut [T]) {}

func kernel(kernel: int32) -> int32 { kernel }

struct Grid {
    w: uint
}

kernel func (g: &Grid) fill(out: &mut [uint]) {} //~ ERROR a `kernel func` can't have a receiver

implement Grid {
    kernel func fill(&self, out: &mut [uint]) {} //~ ERROR a `kernel func` must be a top-level function
}
