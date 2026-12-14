// Group memory (`proposed_vertex_gpu.md` §4.4): what `group var` lowers to.
//
//     group var partial: [float32; 64]
//
// is `let partial: &mut [float32; 64] = groupZero(groupAlloc())`. Every
// thread of the group sees the same memory, so a kernel writes its own
// slots, calls `gpu.barrier()`, and then reads the others'.

package gpu

import { sizeOf, alignOf } from "core/mem"
import { panicMsg } from "core/panicking"

/// Memory for one `group var`, shared by the group: a `space(group)`
/// global the compiler makes for each call, so each declaration in each
/// kernel instance has its own. Its contents are undefined until
/// `groupZero` runs.
@lang("gpuGroupAlloc")
@intrinsic("gpu_group_alloc")
func groupAlloc<T: Plain>() -> &static mut T {
    panicMsg("a `group var` exists only in a kernel running on a GPU")
}

/// Zero-fills `memory`, each thread of the group writing its share, and
/// waits for the whole group, so the memory starts zeroed for everyone (as
/// WGSL requires). Every thread of the group must get here.
@lang("gpuGroupZero")
func groupZero<T: Plain>(memory: &static mut T) -> &static mut T {
    let size = sizeOf<T>()
    let at = localIndex()
    let size3 = groupSize()
    let step = size3.x * size3.y * size3.z
    unsafe {
        if alignOf<T>() >= 4 && size % 4 == 0 {
            let words = &mut *memory as *mut T as *mut uint32
            var i = at
            while i < size / 4 {
                *words.add(i) = 0
                i += step
            }
        } else {
            let bytes = &mut *memory as *mut T as *mut uint8
            var i = at
            while i < size {
                *bytes.add(i) = 0
                i += step
            }
        }
    }
    barrier()
    memory
}
