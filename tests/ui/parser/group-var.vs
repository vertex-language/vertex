// `group var` (`proposed_vertex_gpu.md` §4.4) needs its type, and takes no
// initializer: group memory starts zero-filled.

package main

kernel func k(xs: &mut [float32]) {
    group var a = 0 //~ ERROR a `group var` needs its type
}

kernel func m(xs: &mut [float32]) {
    group var b: [float32; 4] = [1.0; 4] //~ ERROR a `group var` can't have an initializer
}

// `group` stays an ordinary name elsewhere.
func n() -> int32 {
    let group = 3
    group + 1
}
