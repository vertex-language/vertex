/// Subgroup operations (`gpu/subgroup`): the lanes of a subgroup (CUDA's
/// warp, Metal's SIMD-group) exchanging values without memory.
///
/// ```vertex
/// import "gpu/subgroup"
///
/// let total = subgroup.sum(x)              // every lane gets the sum
/// if subgroup.isFirst() { … }             // one lane writes it
/// ```
///
/// Every active lane of the subgroup must make the same call. Values are
/// `int32`, `uint32`, `float32`, `float16` or `bfloat16` (the `Lane`
/// types), which every GPU target has.
package subgroup

import { Copy } from "core/marker"

/// What every lane can pass to a subgroup operation. Implemented for
/// `int32`, `uint32`, `float32`, `float16` and `bfloat16` only; `Sealed`
/// keeps it that way.
public trait Lane: Copy + Sealed {}

/// Implemented in this package only, so `Lane` can't be implemented
/// elsewhere.
internal trait Sealed {}

implement Sealed for int32 {}
implement Sealed for uint32 {}
implement Sealed for float32 {}
implement Sealed for float16 {}
implement Sealed for bfloat16 {}
implement Lane for int32 {}
implement Lane for uint32 {}
implement Lane for float32 {}
implement Lane for float16 {}
implement Lane for bfloat16 {}

@intrinsic("gpu_reduce_add")
func reduceAdd<T: Lane>(x: T) -> T { x }
@intrinsic("gpu_reduce_min")
func reduceMin<T: Lane>(x: T) -> T { x }
@intrinsic("gpu_reduce_max")
func reduceMax<T: Lane>(x: T) -> T { x }
@intrinsic("gpu_scan_incl_add")
func scanInclAdd<T: Lane>(x: T) -> T { x }
@intrinsic("gpu_scan_excl_add")
func scanExclAdd<T: Lane>(x: T) -> T { x }
@intrinsic("gpu_shuffle")
func shuffleIdx<T: Lane>(x: T, lane: uint32) -> T { x }
@intrinsic("gpu_shuffle_xor")
func shuffleXorIdx<T: Lane>(x: T, mask: uint32) -> T { x }
@intrinsic("gpu_shuffle_up")
func shuffleUpBy<T: Lane>(x: T, delta: uint32) -> T { x }
@intrinsic("gpu_shuffle_down")
func shuffleDownBy<T: Lane>(x: T, delta: uint32) -> T { x }
@intrinsic("gpu_broadcast")
func broadcastIdx<T: Lane>(x: T, lane: uint32) -> T { x }
@intrinsic("gpu_broadcast_first")
func broadcastFirstLane<T: Lane>(x: T) -> T { x }
@intrinsic("gpu_ballot")
func ballotMask(p: bool) -> uint64 { 0 }
@intrinsic("gpu_any")
func anyLane(p: bool) -> bool { p }
@intrinsic("gpu_all")
func allLanes(p: bool) -> bool { p }
@intrinsic("gpu_is_first")
func isFirstLane() -> bool { true }
@intrinsic("gpu_subgroup_barrier")
func barrierSubgroup() {}

/// The sum of `x` over the active lanes, in every lane.
@inline
public func sum<T: Lane>(x: T) -> T { reduceAdd(x) }

/// The smallest `x` of the active lanes, in every lane.
@inline
public func min<T: Lane>(x: T) -> T { reduceMin(x) }

/// The largest `x` of the active lanes, in every lane.
@inline
public func max<T: Lane>(x: T) -> T { reduceMax(x) }

/// The sum of `x` over this lane and the active lanes below it.
@inline
public func inclusiveSum<T: Lane>(x: T) -> T { scanInclAdd(x) }

/// The sum of `x` over the active lanes below this one (0 in the lowest).
@inline
public func exclusiveSum<T: Lane>(x: T) -> T { scanExclAdd(x) }

/// `x` from lane `lane`.
@inline
public func shuffle<T: Lane>(x: T, lane: uint) -> T { shuffleIdx(x, lane as uint32) }

/// `x` from lane `laneId() ^ mask`: the butterfly step of a reduction.
@inline
public func shuffleXor<T: Lane>(x: T, mask: uint) -> T { shuffleXorIdx(x, mask as uint32) }

/// `x` from lane `laneId() - delta`, or this lane's own `x` below `delta`.
@inline
public func shuffleUp<T: Lane>(x: T, delta: uint) -> T { shuffleUpBy(x, delta as uint32) }

/// `x` from lane `laneId() + delta`, or this lane's own `x` past the end.
@inline
public func shuffleDown<T: Lane>(x: T, delta: uint) -> T { shuffleDownBy(x, delta as uint32) }

/// `x` from lane `lane`, in every lane. `lane` must be the same in every lane.
@inline
public func broadcast<T: Lane>(x: T, lane: uint) -> T { broadcastIdx(x, lane as uint32) }

/// `x` from the lowest active lane, in every lane.
@inline
public func broadcastFirst<T: Lane>(x: T) -> T { broadcastFirstLane(x) }

/// A mask with bit `i` set where lane `i` has `p` true.
@inline
public func ballot(p: bool) -> uint64 { ballotMask(p) }

/// Whether `p` is true in any active lane.
@inline
public func any(p: bool) -> bool { anyLane(p) }

/// Whether `p` is true in every active lane.
@inline
public func all(p: bool) -> bool { allLanes(p) }

/// True in exactly one lane: the lowest active one.
@inline
public func isFirst() -> bool { isFirstLane() }

/// Waits until every lane of the subgroup gets here, with group and device
/// memory ordered across it.
@inline
public func barrier() { barrierSubgroup() }
