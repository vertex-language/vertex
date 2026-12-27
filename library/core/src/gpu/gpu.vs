/// The GPU as a `kernel func` sees it (`gpu`): where this thread is, how big
/// the launch is, and barriers. Subgroup operations are in `gpu/subgroup`.
///
/// Every function maps onto obsidian's portable GPU operations, so a kernel
/// that uses only this package builds for every GPU target (`air64`,
/// `nvptx64`). The names follow `proposed_vertex_gpu.md` §3: a launch is a
/// grid of groups of threads, and threads run in subgroups of lanes.
///
/// ```vertex
/// import "gpu"
///
/// kernel func scale(k: float32, xs: &mut [float32]) {
///     let i = gpu.index()
///     if i < xs.len() {
///         xs[i] = xs[i] * k
///     }
/// }
/// ```
///
/// Outside a kernel (on a CPU target) these have no meaning, and calling one
/// is a compile error from the backend.
package gpu

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Debug, Formatter, Error as FmtError } from "core/fmt"

/// A 3D position or size: `x` varies fastest.
public struct Dim3 {
    public x: uint
    public y: uint
    public z: uint
}

implement Copy for Dim3 {}

implement Clone for Dim3 {
    func clone(&self) -> Dim3 {
        *self
    }
}

implement PartialEq<Dim3> for Dim3 {
    func eq(&self, other: &Dim3) -> bool {
        self.x == other.x && self.y == other.y && self.z == other.z
    }
}

implement Eq for Dim3 {}

implement Debug for Dim3 {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        write(f, "({}, {}, {})", self.x, self.y, self.z)?
    }
}

// The obsidian operations. They produce 32-bit values, widened to `uint` below.

@intrinsic("gpu_thread_id_x")
func threadIdX() -> uint32 { 0 }
@intrinsic("gpu_thread_id_y")
func threadIdY() -> uint32 { 0 }
@intrinsic("gpu_thread_id_z")
func threadIdZ() -> uint32 { 0 }
@intrinsic("gpu_local_id_x")
func localIdX() -> uint32 { 0 }
@intrinsic("gpu_local_id_y")
func localIdY() -> uint32 { 0 }
@intrinsic("gpu_local_id_z")
func localIdZ() -> uint32 { 0 }
@intrinsic("gpu_group_id_x")
func groupIdX() -> uint32 { 0 }
@intrinsic("gpu_group_id_y")
func groupIdY() -> uint32 { 0 }
@intrinsic("gpu_group_id_z")
func groupIdZ() -> uint32 { 0 }
@intrinsic("gpu_group_size_x")
func groupSizeX() -> uint32 { 0 }
@intrinsic("gpu_group_size_y")
func groupSizeY() -> uint32 { 0 }
@intrinsic("gpu_group_size_z")
func groupSizeZ() -> uint32 { 0 }
@intrinsic("gpu_grid_groups_x")
func gridGroupsX() -> uint32 { 0 }
@intrinsic("gpu_grid_groups_y")
func gridGroupsY() -> uint32 { 0 }
@intrinsic("gpu_grid_groups_z")
func gridGroupsZ() -> uint32 { 0 }
@intrinsic("gpu_grid_size_x")
func gridSizeX() -> uint32 { 0 }
@intrinsic("gpu_grid_size_y")
func gridSizeY() -> uint32 { 0 }
@intrinsic("gpu_grid_size_z")
func gridSizeZ() -> uint32 { 0 }
@intrinsic("gpu_local_index")
func localIndex32() -> uint32 { 0 }
@intrinsic("gpu_lane_id")
func laneId32() -> uint32 { 0 }
@intrinsic("gpu_subgroup_id")
func subgroupId32() -> uint32 { 0 }
@intrinsic("gpu_subgroup_size")
func subgroupSize32() -> uint32 { 0 }
@intrinsic("gpu_subgroups")
func subgroups32() -> uint32 { 0 }
@intrinsic("gpu_barrier")
func barrierAll() {}

/// This thread's index in the grid along `x`: `globalId().x`, the one index
/// a one-dimensional kernel needs.
@inline
public func index() -> uint {
    threadIdX() as uint
}

/// This thread's position in the grid (CUDA's `blockIdx * blockDim +
/// threadIdx`, Metal's `thread_position_in_grid`, WGSL's
/// `global_invocation_id`).
@inline
public func globalId() -> Dim3 {
    Dim3 { x: threadIdX() as uint, y: threadIdY() as uint, z: threadIdZ() as uint }
}

/// This thread's position in its group (CUDA's `threadIdx`).
@inline
public func localId() -> Dim3 {
    Dim3 { x: localIdX() as uint, y: localIdY() as uint, z: localIdZ() as uint }
}

/// This thread's position in its group, flattened: `x + y*w + z*w*h`.
@inline
public func localIndex() -> uint {
    localIndex32() as uint
}

/// The group's position in the grid (CUDA's `blockIdx`).
@inline
public func groupId() -> Dim3 {
    Dim3 { x: groupIdX() as uint, y: groupIdY() as uint, z: groupIdZ() as uint }
}

/// Threads per group (CUDA's `blockDim`).
@inline
public func groupSize() -> Dim3 {
    Dim3 { x: groupSizeX() as uint, y: groupSizeY() as uint, z: groupSizeZ() as uint }
}

/// Groups in the grid (CUDA's `gridDim`).
@inline
public func gridGroups() -> Dim3 {
    Dim3 { x: gridGroupsX() as uint, y: gridGroupsY() as uint, z: gridGroupsZ() as uint }
}

/// Threads in the grid: `gridGroups() * groupSize()` on each axis.
@inline
public func gridSize() -> Dim3 {
    Dim3 { x: gridSizeX() as uint, y: gridSizeY() as uint, z: gridSizeZ() as uint }
}

/// This thread's lane in its subgroup, from 0 to `subgroupSize() - 1`.
@inline
public func laneId() -> uint {
    laneId32() as uint
}

/// This thread's subgroup in its group.
@inline
public func subgroupId() -> uint {
    subgroupId32() as uint
}

/// Lanes per subgroup: 32 on NVIDIA and Apple GPUs, 32 or 64 on AMD.
@inline
public func subgroupSize() -> uint {
    subgroupSize32() as uint
}

/// Subgroups in this group.
@inline
public func subgroups() -> uint {
    subgroups32() as uint
}

/// Waits until every thread of the group gets here, and makes their writes
/// to group and device memory visible to each other. Every thread of the
/// group must reach the same `barrier()` call.
@inline
public func barrier() {
    barrierAll()
}

/// Whether the code is built for one of the targets in `mask`, a bit for
/// each (`vsc_session::gpu_target`): the test a `@cfg(gpu = …)` statement
/// becomes in a program built for a CPU, folded when each target's module
/// is built.
@lang("gpuTargetIn")
@intrinsic("gpu_target_in")
func gpuTargetIn(mask: uint) -> bool { false }
