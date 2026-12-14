// Host CPU fallback backend for GPU kernels (`proposed_vertex_gpu.md` §6.5):
//
// - Runs workgroups in parallel on a persistent worker thread pool.
// - Kernels without barriers/subgroups run in a direct per-thread loop.
// - Kernels with `gpu.barrier()` or `gpu/subgroup` operations run as
//   cooperative work-item loops with per-thread local frames and 32-lane
//   subgroups (POCL-style region splitting).
// - Kernel panics unwind only the failing GPU thread via `_setjmp`/`_longjmp`,
//   claiming the shared 20-byte error record atomically and returning
//   `Err(gpu.Error.Panic { ... })`.
// - Under `--gpu-check` (`-Z gpu-check`), checks runtime barrier/subgroup
//   uniformity and detects data races via per-byte shadow memory.

package gpu

import { Dim3, Grid, KernelInfo, PackedArg, Result, Error } from "core/gpu"
import { transmute, drop } from "core/mem"
import { copyNonoverlapping, null, nullMut } from "core/ptr"
import { Clone } from "core/clone"
import { Copy, Send, Sync } from "core/marker"
import { AtomicUint32, AtomicUint, Ordering } from "core/sync/atomic"
import { Box } from "alloc/boxed"
import { String } from "alloc/string"
import { Vec } from "alloc/vec"
import { Arc } from "alloc/sync"
import { Mutex, Condition, OnceLock } from "std/sync"
import { spawnDetached, availableParallelism } from "std/thread"
import { Instant } from "std/time"
import { get as envGet } from "std/env"

/// Tag bit on queue/event handles belonging to the CPU fallback backend.
const CPU_TAG: uint64 = 0x8000_0000_0000_0000

/// Sentinel device index for the CPU fallback device.
const CPU_DEVICE_INDEX: uint = 1_000_000

/// Subgroup width on the CPU fallback (matches Apple M1 and NVIDIA T4, and
/// satisfies `group var partial: [float32; 64]` at `@groupSize(256)`).
const CPU_SUBGROUP_SIZE: uint = 32

type CpuKernelFn = unsafe extern "C" func(*mut uint8, *const *const uint8, int32) -> int32

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func _setjmp(env: *mut uint64) -> c_int
    func _longjmp(env: *mut uint64, val: c_int) -> never
}

@cfg(not(target_os = "windows"))
unsafe func cpuSetjmp(env: *mut uint64) -> c_int {
    unsafe { _setjmp(env) }
}

@cfg(not(target_os = "windows"))
unsafe func cpuLongjmp(env: *mut uint64, val: c_int) -> never {
    unsafe { _longjmp(env, val) }
}

@cfg(target_os = "windows")
unsafe func cpuSetjmp(_env: *mut uint64) -> c_int { 0 }

@cfg(target_os = "windows")
unsafe func cpuLongjmp(_env: *mut uint64, _val: c_int) -> never {
    loop {}
}

// ---------------------------------------------------------------------------
// Per-worker thread context accessed by compiled CPU kernels
// ---------------------------------------------------------------------------

struct ShadowCell {
    lastWriter: uint32
    writerGroup: uint32
    writerEpoch: uint32
    lastReader: uint32
    readerGroup: uint32
    readerEpoch: uint32
}

implement Copy for ShadowCell {}
implement Clone for ShadowCell {
    func clone(&self) -> ShadowCell { *self }
}

struct DeviceShadowRegion {
    base: uint64
    len: uint64
    cells: Vec<ShadowCell>
}

struct RaceChecker {
    regions: Mutex<Vec<DeviceShadowRegion>>
}

unsafe implement Send for RaceChecker {}
unsafe implement Sync for RaceChecker {}

struct CpuCtx {
    groupIdX: uint32
    groupIdY: uint32
    groupIdZ: uint32
    groupSizeX: uint32
    groupSizeY: uint32
    groupSizeZ: uint32
    gridGroupsX: uint32
    gridGroupsY: uint32
    gridGroupsZ: uint32
    gridSizeX: uint32
    gridSizeY: uint32
    gridSizeZ: uint32
    localIdX: uint32
    localIdY: uint32
    localIdZ: uint32
    localIndex: uint32
    globalIdX: uint32
    globalIdY: uint32
    globalIdZ: uint32
    groupLinearId: uint32
    barrierEpoch: uint32
    groupMem: *mut uint8
    groupMemLen: uint64
    groupShadow: *mut ShadowCell
    raceChecker: *const RaceChecker
    errRecord: *mut uint32
    errClaimed: *const AtomicUint32
    jmpBuf: [uint64; 64]
    yielded: uint32
    yieldBarrierId: uint32
    yieldSiteId: uint32
    yieldSubOp: uint32
    yieldSubTy: uint32
    yieldSubVal: uint64
    yieldSubLane: uint32
    yieldSubDst: *mut uint8
}

@threadLocal
static var CPU_CTX_ADDR: uint64 = 0

unsafe func currentCpuCtx() -> *mut CpuCtx {
    unsafe { CPU_CTX_ADDR as *mut CpuCtx }
}

/// Atomically claims the shared 20-byte error record for the first failing
/// GPU thread and records `(siteId, globalId)`.
unsafe func recordCpuError(ctx: *mut CpuCtx, siteId: uint32) {
    unsafe {
        let claimed = &*(*ctx).errClaimed
        if claimed.swap(1, Ordering.Relaxed) == 0 {
            let rec = (*ctx).errRecord
            *rec.add(0) = 1
            *rec.add(1) = siteId
            *rec.add(2) = (*ctx).globalIdX
            *rec.add(3) = (*ctx).globalIdY
            *rec.add(4) = (*ctx).globalIdZ
        }
    }
}

// ---------------------------------------------------------------------------
// C-ABI runtime callbacks invoked directly from CPU-compiled kernels
// ---------------------------------------------------------------------------

@unsafe(exportName = "__vertex_gpu_cpu_query")
extern "C" func cpuQueryHook(id: uint32) -> uint32 {
    unsafe {
        let ctx = currentCpuCtx()
        if ctx == nullMut<CpuCtx>() {
            return 0
        }
        let c = &*ctx
        if id == 0 { c.globalIdX }
        else if id == 1 { c.globalIdY }
        else if id == 2 { c.globalIdZ }
        else if id == 3 { c.localIdX }
        else if id == 4 { c.localIdY }
        else if id == 5 { c.localIdZ }
        else if id == 6 { c.groupIdX }
        else if id == 7 { c.groupIdY }
        else if id == 8 { c.groupIdZ }
        else if id == 9 { c.groupSizeX }
        else if id == 10 { c.groupSizeY }
        else if id == 11 { c.groupSizeZ }
        else if id == 12 { c.gridGroupsX }
        else if id == 13 { c.gridGroupsY }
        else if id == 14 { c.gridGroupsZ }
        else if id == 15 { c.gridSizeX }
        else if id == 16 { c.gridSizeY }
        else if id == 17 { c.gridSizeZ }
        else if id == 18 { c.localIndex }
        else if id == 19 { c.localIndex % (CPU_SUBGROUP_SIZE as uint32) }
        else if id == 20 { c.localIndex / (CPU_SUBGROUP_SIZE as uint32) }
        else if id == 21 { CPU_SUBGROUP_SIZE as uint32 }
        else if id == 22 {
            let total = c.groupSizeX * c.groupSizeY * c.groupSizeZ
            (total + (CPU_SUBGROUP_SIZE as uint32) - 1) / (CPU_SUBGROUP_SIZE as uint32)
        } else {
            0
        }
    }
}

@unsafe(exportName = "__vertex_gpu_cpu_group_mem")
extern "C" func cpuGroupMemHook(offset: uint64) -> *mut uint8 {
    unsafe {
        let ctx = currentCpuCtx()
        if ctx == nullMut<CpuCtx>() || (*ctx).groupMem == nullMut<uint8>() {
            return nullMut<uint8>()
        }
        (*ctx).groupMem.add(offset as uint)
    }
}

@unsafe(exportName = "__vertex_gpu_cpu_panic")
extern "C" func cpuPanicHook(siteId: uint32) {
    unsafe {
        let ctx = currentCpuCtx()
        if ctx != nullMut<CpuCtx>() {
            recordCpuError(ctx, siteId)
            cpuLongjmp((*ctx).jmpBuf.asMutPtr(), 1)
        }
    }
}

@unsafe(exportName = "__vertex_gpu_cpu_yield_barrier")
extern "C" func cpuYieldBarrierHook(barrierId: uint32, siteId: uint32) {
    unsafe {
        let ctx = currentCpuCtx()
        if ctx != nullMut<CpuCtx>() {
            (*ctx).yielded = 1
            (*ctx).yieldBarrierId = barrierId
            (*ctx).yieldSiteId = siteId
        }
    }
}

@unsafe(exportName = "__vertex_gpu_cpu_yield_subgroup")
extern "C" func cpuYieldSubgroupHook(
    barrierId: uint32,
    siteId: uint32,
    op: uint32,
    tyTag: uint32,
    valBits: uint64,
    lane: uint32,
    dstPtr: *mut uint8,
) {
    unsafe {
        let ctx = currentCpuCtx()
        if ctx != nullMut<CpuCtx>() {
            (*ctx).yielded = 2
            (*ctx).yieldBarrierId = barrierId
            (*ctx).yieldSiteId = siteId
            (*ctx).yieldSubOp = op
            (*ctx).yieldSubTy = tyTag
            (*ctx).yieldSubVal = valBits
            (*ctx).yieldSubLane = lane
            (*ctx).yieldSubDst = dstPtr
        }
    }
}

func checkCellAccess(
    cell: &mut ShadowCell,
    tid: uint32,
    groupId: uint32,
    epoch: uint32,
    isWrite: bool,
) -> bool {
    if isWrite {
        // Check against previous writer.
        if cell.lastWriter != 0 && cell.lastWriter != tid {
            let synced = cell.writerGroup == groupId && cell.writerEpoch != epoch
            if !synced {
                return false
            }
        }
        // Check against previous reader(s).
        if cell.lastReader != 0 && cell.lastReader != tid {
            let synced = cell.readerGroup == groupId && cell.readerEpoch != epoch
            if !synced {
                return false
            }
        }
        cell.lastWriter = tid
        cell.writerGroup = groupId
        cell.writerEpoch = epoch
        // A synchronized write in a new epoch supersedes prior readers in that group.
        if cell.readerGroup == groupId && cell.readerEpoch != epoch {
            cell.lastReader = 0
        }
        true
    } else {
        // Read: race only against a different thread's unsynchronized write.
        if cell.lastWriter != 0 && cell.lastWriter != tid {
            let synced = cell.writerGroup == groupId && cell.writerEpoch != epoch
            if !synced {
                return false
            }
        }
        if cell.lastReader == 0 || (cell.readerGroup == groupId && cell.readerEpoch != epoch) {
            cell.lastReader = tid
            cell.readerGroup = groupId
            cell.readerEpoch = epoch
        } else if cell.readerGroup != groupId {
            cell.lastReader = 0xFFFF_FFFF
            cell.readerGroup = 0xFFFF_FFFF
            cell.readerEpoch = 0
        } else if cell.lastReader != tid {
            cell.lastReader = 0xFFFF_FFFF
        }
        true
    }
}

unsafe func runRaceCheck(addr: *const uint8, size: uint64, siteId: uint32, isWrite: bool) {
    unsafe {
        let ctx = currentCpuCtx()
        if ctx == nullMut<CpuCtx>() {
            return
        }
        let c = &*ctx
        let a = addr as uint64
        let gBase = c.groupMem as uint64
        // Fast path: access to this workgroup's `group var` memory (no lock needed).
        if c.groupShadow != nullMut<ShadowCell>() && gBase != 0 && a >= gBase && a + size <= gBase + c.groupMemLen {
            let start = (a - gBase) as uint
            let tid = c.localIndex + 1
            var i: uint = 0
            while i < (size as uint) {
                let cell = &mut *c.groupShadow.add(start + i)
                if !checkCellAccess(cell, tid, c.groupLinearId, c.barrierEpoch, isWrite) {
                    recordCpuError(ctx, siteId)
                    cpuLongjmp((*ctx).jmpBuf.asMutPtr(), 1)
                }
                i += 1
            }
            return
        }
        // Device buffer regions registered for this launch.
        if c.raceChecker == null<RaceChecker>() {
            return
        }
        let rc = &*c.raceChecker
        let tid = c.groupLinearId * (c.groupSizeX * c.groupSizeY * c.groupSizeZ) + c.localIndex + 1
        var guard = rc.regions.lock()
        var racy = false
        for reg in guard.iterMut() {
            if a >= reg.base && a + size <= reg.base + reg.len {
                let start = (a - reg.base) as uint
                var i: uint = 0
                while i < (size as uint) {
                    if !checkCellAccess(&mut reg.cells[start + i], tid, c.groupLinearId, c.barrierEpoch, isWrite) {
                        racy = true
                        break
                    }
                    i += 1
                }
                break
            }
        }
        drop(guard)
        if racy {
            recordCpuError(ctx, siteId)
            cpuLongjmp((*ctx).jmpBuf.asMutPtr(), 1)
        }
    }
}

@unsafe(exportName = "__vertex_gpu_check_read")
extern "C" func cpuCheckReadHook(addr: *const uint8, size: uint64, siteId: uint32) {
    unsafe { runRaceCheck(addr, size, siteId, false) }
}

@unsafe(exportName = "__vertex_gpu_check_write")
extern "C" func cpuCheckWriteHook(addr: *const uint8, size: uint64, siteId: uint32) {
    unsafe { runRaceCheck(addr, size, siteId, true) }
}

// ---------------------------------------------------------------------------
// 32-lane subgroup collective evaluator
// ---------------------------------------------------------------------------

func bitsToF32(b: uint64) -> float32 {
    unsafe { transmute<uint32, float32>(b as uint32) }
}

func f32ToBits(v: float32) -> uint64 {
    (unsafe { transmute<float32, uint32>(v) }) as uint64
}

func bitsToF16(b: uint64) -> float32 {
    float16.fromBits(b as uint16) as float32
}

func f16ToBits(v: float32) -> uint64 {
    (v as float16).toBits() as uint64
}

func bitsToBf16(b: uint64) -> float32 {
    bfloat16.fromBits(b as uint16) as float32
}

func bf16ToBits(v: float32) -> uint64 {
    (v as bfloat16).toBits() as uint64
}

unsafe func writeSubResult(dst: *mut uint8, op: uint32, tyTag: uint32, bits: uint64) {
    if dst == nullMut<uint8>() { return }
    unsafe {
        if op == 12 {
            // ballot -> uint64
            *(dst as *mut uint64) = bits
        } else if op == 13 || op == 14 || tyTag == 5 {
            // any / all / bool
            *dst = if bits != 0 { 1 } else { 0 }
        } else if tyTag == 3 || tyTag == 4 {
            // float16 / bfloat16
            *(dst as *mut uint16) = bits as uint16
        } else {
            // int32 / uint32 / float32
            *(dst as *mut uint32) = bits as uint32
        }
    }
}

unsafe func resolveSubgroups(
    groupThreads: uint,
    ops: &Vec<uint32>,
    tyTags: &Vec<uint32>,
    vals: &Vec<uint64>,
    lanes: &Vec<uint32>,
    dsts: &Vec<*mut uint8>,
    active: &Vec<bool>,
) {
    var base: uint = 0
    while base < groupThreads {
        let end = if base + CPU_SUBGROUP_SIZE < groupThreads { base + CPU_SUBGROUP_SIZE } else { groupThreads }
        let width = end - base

        var op: uint32 = 0
        var tyTag: uint32 = 0
        var lScan: uint = 0
        while lScan < width {
            if active[base + lScan] {
                op = ops[base + lScan]
                tyTag = tyTags[base + lScan]
                break
            }
            lScan += 1
        }
        if op == 0 || op == 15 {
            base += CPU_SUBGROUP_SIZE
            continue
        }

        if op == 12 {
            // ballot
            var mask: uint64 = 0
            var l: uint = 0
            while l < width {
                if active[base + l] && vals[base + l] != 0 {
                    mask = mask | ((1 as uint64) << (l as uint64))
                }
                l += 1
            }
            l = 0
            while l < width {
                if active[base + l] { unsafe { writeSubResult(dsts[base + l], op, tyTag, mask) } }
                l += 1
            }
        } else if op == 13 || op == 14 {
            // any / all
            var res: bool = op == 14
            var l: uint = 0
            while l < width {
                if active[base + l] {
                    let p = vals[base + l] != 0
                    if op == 13 && p { res = true }
                    if op == 14 && !p { res = false }
                }
                l += 1
            }
            let bits: uint64 = if res { 1 } else { 0 }
            l = 0
            while l < width {
                if active[base + l] { unsafe { writeSubResult(dsts[base + l], op, tyTag, bits) } }
                l += 1
            }
        } else if op == 6 || op == 7 || op == 8 || op == 9 || op == 10 || op == 11 {
            // shuffle / shuffleXor / shuffleUp / shuffleDown / broadcast / broadcastFirst
            var firstActive: uint = 0
            while firstActive < width && !active[base + firstActive] {
                firstActive += 1
            }
            var l: uint = 0
            while l < width {
                if active[base + l] {
                    let arg = lanes[base + l] as uint
                    let src = if op == 6 || op == 10 {
                        if arg < width { arg } else { l }
                    } else if op == 7 {
                        let t = l ^ arg
                        if t < width { t } else { l }
                    } else if op == 8 {
                        if l >= arg { l - arg } else { l }
                    } else if op == 9 {
                        if l + arg < width { l + arg } else { l }
                    } else {
                        if firstActive < width { firstActive } else { l }
                    }
                    unsafe { writeSubResult(dsts[base + l], op, tyTag, vals[base + src]) }
                }
                l += 1
            }
        } else if op == 1 || op == 2 || op == 3 || op == 4 || op == 5 {
            // sum, min, max, inclusiveSum, exclusiveSum
            if tyTag == 0 {
                // int32
                var acc: int32 = 0
                var hasInit = false
                var l: uint = 0
                while l < width {
                    if active[base + l] {
                        let v = (vals[base + l] as uint32) as int32
                        if op == 5 {
                            unsafe { writeSubResult(dsts[base + l], op, tyTag, (acc as uint32) as uint64) }
                        }
                        if op == 1 || op == 4 || op == 5 {
                            acc = acc.wrappingAdd(v)
                        } else if op == 2 {
                            acc = if !hasInit || v < acc { v } else { acc }
                            hasInit = true
                        } else {
                            acc = if !hasInit || v > acc { v } else { acc }
                            hasInit = true
                        }
                        if op == 4 {
                            unsafe { writeSubResult(dsts[base + l], op, tyTag, (acc as uint32) as uint64) }
                        }
                    }
                    l += 1
                }
                if op == 1 || op == 2 || op == 3 {
                    l = 0
                    while l < width {
                        if active[base + l] { unsafe { writeSubResult(dsts[base + l], op, tyTag, (acc as uint32) as uint64) } }
                        l += 1
                    }
                }
            } else if tyTag == 1 {
                // uint32
                var acc: uint32 = 0
                var hasInit = false
                var l: uint = 0
                while l < width {
                    if active[base + l] {
                        let v = vals[base + l] as uint32
                        if op == 5 {
                            unsafe { writeSubResult(dsts[base + l], op, tyTag, acc as uint64) }
                        }
                        if op == 1 || op == 4 || op == 5 {
                            acc = acc.wrappingAdd(v)
                        } else if op == 2 {
                            acc = if !hasInit || v < acc { v } else { acc }
                            hasInit = true
                        } else {
                            acc = if !hasInit || v > acc { v } else { acc }
                            hasInit = true
                        }
                        if op == 4 {
                            unsafe { writeSubResult(dsts[base + l], op, tyTag, acc as uint64) }
                        }
                    }
                    l += 1
                }
                if op == 1 || op == 2 || op == 3 {
                    l = 0
                    while l < width {
                        if active[base + l] { unsafe { writeSubResult(dsts[base + l], op, tyTag, acc as uint64) } }
                        l += 1
                    }
                }
            } else {
                // float32 / float16 / bfloat16 (accumulated in float32, rounded back)
                var acc: float32 = 0.0
                var hasInit = false
                var l: uint = 0
                while l < width {
                    if active[base + l] {
                        let v = if tyTag == 3 { bitsToF16(vals[base + l]) } else if tyTag == 4 { bitsToBf16(vals[base + l]) } else { bitsToF32(vals[base + l]) }
                        if op == 5 {
                            let outBits = if tyTag == 3 { f16ToBits(acc) } else if tyTag == 4 { bf16ToBits(acc) } else { f32ToBits(acc) }
                            unsafe { writeSubResult(dsts[base + l], op, tyTag, outBits) }
                        }
                        if op == 1 || op == 4 || op == 5 {
                            acc = acc + v
                        } else if op == 2 {
                            acc = if !hasInit || v < acc { v } else { acc }
                            hasInit = true
                        } else {
                            acc = if !hasInit || v > acc { v } else { acc }
                            hasInit = true
                        }
                        if op == 4 {
                            let outBits = if tyTag == 3 { f16ToBits(acc) } else if tyTag == 4 { bf16ToBits(acc) } else { f32ToBits(acc) }
                            unsafe { writeSubResult(dsts[base + l], op, tyTag, outBits) }
                        }
                    }
                    l += 1
                }
                if op == 1 || op == 2 || op == 3 {
                    let outBits = if tyTag == 3 { f16ToBits(acc) } else if tyTag == 4 { bf16ToBits(acc) } else { f32ToBits(acc) }
                    l = 0
                    while l < width {
                        if active[base + l] { unsafe { writeSubResult(dsts[base + l], op, tyTag, outBits) } }
                        l += 1
                    }
                }
            }
        }
        base += CPU_SUBGROUP_SIZE
    }
}

// ---------------------------------------------------------------------------
// Workgroup runner and parallel thread pool
// ---------------------------------------------------------------------------

struct GridJob {
    entry: CpuKernelFn
    frameSize: uint
    groupBytes: uint
    argPtrs: *const *const uint8
    groups: Dim3
    groupSize: Dim3
    gridSize: Dim3
    explicitGroups: bool
    errClaimed: AtomicUint32
    errRecord: [uint32; 5]
    checkEnabled: bool
    raceChecker: Option<RaceChecker>
    nextGroup: AtomicUint
    totalGroups: uint
    remaining: Mutex<uint>
    doneCond: Condition
}

unsafe implement Send for GridJob {}
unsafe implement Sync for GridJob {}

func runOneWorkgroup(job: &GridJob, gIdx: uint) {
    let gx = job.groups.x
    let gy = job.groups.y
    let gidX = (gIdx % gx) as uint32
    let gidY = ((gIdx / gx) % gy) as uint32
    let gidZ = (gIdx / (gx * gy)) as uint32
    let bx = job.groupSize.x
    let by = job.groupSize.y
    let bz = job.groupSize.z
    let groupThreads = bx * by * bz

    let zeroCell = ShadowCell { lastWriter: 0, writerGroup: 0, writerEpoch: 0, lastReader: 0, readerGroup: 0, readerEpoch: 0 }
    var groupBuf: Vec<uint8> = if job.groupBytes > 0 { vec[0; job.groupBytes] } else { Vec.new() }
    var groupShadow: Vec<ShadowCell> = if job.checkEnabled && job.groupBytes > 0 {
        vec[zeroCell; job.groupBytes]
    } else {
        Vec.new()
    }

    let rcPtr: *const RaceChecker = match &job.raceChecker {
        Some(rc) => rc as *const RaceChecker
        None => null<RaceChecker>()
    }

    var ctx = CpuCtx {
        groupIdX: gidX,
        groupIdY: gidY,
        groupIdZ: gidZ,
        groupSizeX: bx as uint32,
        groupSizeY: by as uint32,
        groupSizeZ: bz as uint32,
        gridGroupsX: job.groups.x as uint32,
        gridGroupsY: job.groups.y as uint32,
        gridGroupsZ: job.groups.z as uint32,
        gridSizeX: job.gridSize.x as uint32,
        gridSizeY: job.gridSize.y as uint32,
        gridSizeZ: job.gridSize.z as uint32,
        localIdX: 0,
        localIdY: 0,
        localIdZ: 0,
        localIndex: 0,
        globalIdX: 0,
        globalIdY: 0,
        globalIdZ: 0,
        groupLinearId: gIdx as uint32,
        barrierEpoch: 0,
        groupMem: if job.groupBytes > 0 { groupBuf.asMutPtr() } else { nullMut<uint8>() },
        groupMemLen: job.groupBytes as uint64,
        groupShadow: if groupShadow.isEmpty() { nullMut<ShadowCell>() } else { groupShadow.asMutPtr() },
        raceChecker: rcPtr,
        errRecord: (&job.errRecord as *const [uint32; 5] as *mut [uint32; 5]) as *mut uint32,
        errClaimed: &job.errClaimed as *const AtomicUint32,
        jmpBuf: [0; 64],
        yielded: 0,
        yieldBarrierId: 0,
        yieldSiteId: 0,
        yieldSubOp: 0,
        yieldSubTy: 0,
        yieldSubVal: 0,
        yieldSubLane: 0,
        yieldSubDst: nullMut<uint8>(),
    }

    let prevCtx = unsafe { CPU_CTX_ADDR }
    unsafe { CPU_CTX_ADDR = (&mut ctx as *mut CpuCtx) as uint64 }

    if job.frameSize == 0 {
        // Fast path: no barriers, no subgroup collectives.
        var t: uint = 0
        while t < groupThreads {
            let lx = (t % bx) as uint32
            let ly = ((t / bx) % by) as uint32
            let lz = (t / (bx * by)) as uint32
            let tx = gidX * (bx as uint32) + lx
            let ty = gidY * (by as uint32) + ly
            let tz = gidZ * (bz as uint32) + lz
            if job.explicitGroups || (tx < ctx.gridSizeX && ty < ctx.gridSizeY && tz < ctx.gridSizeZ) {
                ctx.localIdX = lx
                ctx.localIdY = ly
                ctx.localIdZ = lz
                ctx.localIndex = t as uint32
                ctx.globalIdX = tx
                ctx.globalIdY = ty
                ctx.globalIdZ = tz
                if unsafe { cpuSetjmp(ctx.jmpBuf.asMutPtr()) } == 0 {
                    let _ = unsafe { (job.entry)(nullMut<uint8>(), job.argPtrs, 0) }
                }
            }
            t += 1
        }
    } else {
        // Barrier / subgroup path: cooperative work-item loops with per-thread frames.
        var frames: Vec<uint8> = vec[0; groupThreads * job.frameSize]
        var nextBb: Vec<int32> = vec[0; groupThreads]
        var waitingBarrier: Vec<bool> = vec[false; groupThreads]
        var barrierIds: Vec<uint32> = vec[0; groupThreads]
        var barrierSites: Vec<uint32> = vec[0; groupThreads]
        var subOps: Vec<uint32> = vec[0; groupThreads]
        var subTys: Vec<uint32> = vec[0; groupThreads]
        var subVals: Vec<uint64> = vec[0; groupThreads]
        var subLanes: Vec<uint32> = vec[0; groupThreads]
        var subDsts: Vec<*mut uint8> = vec[nullMut<uint8>(); groupThreads]
        var subIds: Vec<uint32> = vec[0; groupThreads]
        var subSites: Vec<uint32> = vec[0; groupThreads]
        var subActive: Vec<bool> = vec[false; groupThreads]

        loop {
            var anySubgroup = false
            var anyWaitingBarrier = false

            var t: uint = 0
            while t < groupThreads {
                subActive[t] = false
                if nextBb[t] >= 0 && !waitingBarrier[t] {
                    let lx = (t % bx) as uint32
                    let ly = ((t / bx) % by) as uint32
                    let lz = (t / (bx * by)) as uint32
                    ctx.localIdX = lx
                    ctx.localIdY = ly
                    ctx.localIdZ = lz
                    ctx.localIndex = t as uint32
                    ctx.globalIdX = gidX * (bx as uint32) + lx
                    ctx.globalIdY = gidY * (by as uint32) + ly
                    ctx.globalIdZ = gidZ * (bz as uint32) + lz
                    ctx.yielded = 0
                    let frameT = unsafe { frames.asMutPtr().add(t * job.frameSize) }
                    if unsafe { cpuSetjmp(ctx.jmpBuf.asMutPtr()) } == 0 {
                        nextBb[t] = unsafe { (job.entry)(frameT, job.argPtrs, nextBb[t]) }
                    } else {
                        nextBb[t] = -1
                        ctx.yielded = 0
                    }
                    if ctx.yielded == 1 {
                        waitingBarrier[t] = true
                        barrierIds[t] = ctx.yieldBarrierId
                        barrierSites[t] = ctx.yieldSiteId
                        anyWaitingBarrier = true
                    } else if ctx.yielded == 2 {
                        anySubgroup = true
                        subActive[t] = true
                        subIds[t] = ctx.yieldBarrierId
                        subSites[t] = ctx.yieldSiteId
                        subOps[t] = ctx.yieldSubOp
                        subTys[t] = ctx.yieldSubTy
                        subVals[t] = ctx.yieldSubVal
                        subLanes[t] = ctx.yieldSubLane
                        subDsts[t] = ctx.yieldSubDst
                    }
                } else if waitingBarrier[t] {
                    anyWaitingBarrier = true
                }
                t += 1
            }

            if anySubgroup {
                // Runtime subgroup uniformity verification under `--gpu-check`.
                if job.checkEnabled && job.errClaimed.load(Ordering.Relaxed) == 0 {
                    var diverged = false
                    var divSite: uint32 = 0
                    var base: uint = 0
                    while base < groupThreads {
                        let end = if base + CPU_SUBGROUP_SIZE < groupThreads { base + CPU_SUBGROUP_SIZE } else { groupThreads }
                        var sgId: uint32 = 0
                        var sgSite: uint32 = 0
                        var anyInSg = false
                        var allMatch = true
                        var i = base
                        while i < end {
                            if subActive[i] {
                                if !anyInSg {
                                    anyInSg = true
                                    sgId = subIds[i]
                                    sgSite = subSites[i]
                                } else if subIds[i] != sgId {
                                    allMatch = false
                                }
                            } else {
                                allMatch = false
                            }
                            i += 1
                        }
                        if anyInSg && !allMatch {
                            diverged = true
                            divSite = sgSite
                            break
                        }
                        base += CPU_SUBGROUP_SIZE
                    }
                    if diverged {
                        unsafe { recordCpuError(&mut ctx as *mut CpuCtx, divSite) }
                        break
                    }
                }
                unsafe { resolveSubgroups(groupThreads, &subOps, &subTys, &subVals, &subLanes, &subDsts, &subActive) }
                // Subgroup-only barrier: do not release threads paused at a workgroup barrier yet.
                continue
            }

            if !anyWaitingBarrier {
                break
            }

            // All runnable threads have either exited or reached a workgroup barrier.
            var firstId: uint32 = 0
            var firstSite: uint32 = 0
            var foundFirst = false
            var diverged = false
            var i: uint = 0
            while i < groupThreads {
                if waitingBarrier[i] {
                    if !foundFirst {
                        foundFirst = true
                        firstId = barrierIds[i]
                        firstSite = barrierSites[i]
                    } else if barrierIds[i] != firstId {
                        diverged = true
                        break
                    }
                } else {
                    diverged = true
                    break
                }
                i += 1
            }
            if diverged {
                if job.checkEnabled && job.errClaimed.load(Ordering.Relaxed) == 0 {
                    unsafe { recordCpuError(&mut ctx as *mut CpuCtx, firstSite) }
                }
                break
            }

            // Release all threads from the workgroup barrier and advance the epoch.
            ctx.barrierEpoch += 1
            i = 0
            while i < groupThreads {
                waitingBarrier[i] = false
                i += 1
            }
        }
    }

    unsafe { CPU_CTX_ADDR = prevCtx }
}

struct CpuPool {
    jobs: Mutex<Vec<Arc<GridJob>>>
    cond: Condition
}

static CPU_POOL: OnceLock<Arc<CpuPool>> = OnceLock.new()

func cpuPool() -> &static Arc<CpuPool> {
    CPU_POOL.getOrInit(func() -> Arc<CpuPool> {
        let pool = Arc.new(CpuPool {
            jobs: Mutex.new(Vec.new()),
            cond: Condition.new(),
        })
        var workers = availableParallelism()
        if workers < 2 { workers = 2 }
        if workers > 8 { workers = 8 }
        var w: uint = 0
        while w < workers {
            let p = Clone.clone(&pool)
            spawnDetached(func() {
                loop {
                    var jobOpt: Option<Arc<GridJob>> = None
                    {
                        var g = p.jobs.lock()
                        while g.isEmpty() {
                            g = p.cond.wait(g)
                        }
                        jobOpt = Some(Clone.clone(&g[0]))
                    }
                    if let Some(job) = jobOpt {
                        loop {
                            let idx = job.nextGroup.fetchAdd(1, Ordering.Relaxed)
                            if idx >= job.totalGroups {
                                break
                            }
                            runOneWorkgroup(&job, idx)
                            var rem = job.remaining.lock()
                            *rem -= 1
                            if *rem == 0 {
                                job.doneCond.notifyAll()
                            }
                        }
                        // Remove exhausted job from queue head if still there.
                        var g = p.jobs.lock()
                        if !g.isEmpty() && g[0].nextGroup.load(Ordering.Relaxed) >= g[0].totalGroups {
                            let _ = g.remove(0)
                        }
                    }
                }
            })
            w += 1
        }
        pool
    })
}

func executeGrid(job: Arc<GridJob>) {
    if job.totalGroups == 0 {
        return
    }
    if job.totalGroups == 1 {
        runOneWorkgroup(&job, 0)
        return
    }
    let pool = cpuPool()
    {
        var g = pool.jobs.lock()
        g.push(Clone.clone(&job))
        pool.cond.notifyAll()
    }
    // Calling thread helps drain workgroups too, then waits for completion.
    loop {
        let idx = job.nextGroup.fetchAdd(1, Ordering.Relaxed)
        if idx >= job.totalGroups {
            break
        }
        runOneWorkgroup(&job, idx)
        var rem = job.remaining.lock()
        *rem -= 1
        if *rem == 0 {
            job.doneCond.notifyAll()
        }
    }
    var rem = job.remaining.lock()
    while *rem > 0 {
        rem = job.doneCond.wait(rem)
    }
}

// ---------------------------------------------------------------------------
// CPU backend buffers, queues, events, and launches
// ---------------------------------------------------------------------------

struct CpuBufferObj {
    data: Vec<uint8>
}

struct CpuEventObj {
    at: Instant
}

func isGpuCheckEnv() -> bool {
    match envGet("VERTEX_GPU_CHECK") {
        Some(v) => v == "1" || v == "true"
        None => false
    }
}

func cpuDeviceDesc() -> DeviceDesc {
    DeviceDesc {
        index: CPU_DEVICE_INDEX,
        name: String.from("CPU fallback"),
        backend: BACKEND_CPU,
        memory: 1_073_741_824, // 1 GiB nominal reporting
        maxGroupSize: 1024,
        maxGroupMemory: 65536,
        subgroupSize: CPU_SUBGROUP_SIZE,
        supportsFloat64: true,
        supportsFloat16: true,
        supportsBfloat16: true,
        unifiedMemory: true,
    }
}

func cpuLaunch(kernel: &KernelInfo, _queueHandle: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> Result<()> {
    if gridIsEmpty(grid) {
        return Ok(())
    }
    if kernel.cpuEntry == null<c_void>() {
        return Err(Error.Unsupported("this kernel has no CPU fallback entry point"))
    }
    let ps = unsafe { resolveParams(kernel, args, argCount) }

    // Stage host `&[T]` / `&mut [T]` / `&T` / `&mut T` so a panicked launch
    // never mutates caller memory (matching Metal and CUDA semantics).
    var staging: Vec<Vec<uint8>> = Vec.new()
    var copyBack: Vec<(uint64, uint, uint)> = Vec.new()
    var argPtrs: Vec<*const uint8> = Vec.new()
    var checkRegions: Vec<DeviceShadowRegion> = Vec.new()
    let checkEnabled = isGpuCheckEnv()

    for p in ps.iter() {
        if p.kind == NOTHING {
            continue
        }
        if p.kind == BYTES || p.kind == INDIRECT {
            argPtrs.push(p.data as *const uint8)
            continue
        }
        var dataPtr: *const uint8 = null<uint8>()
        if p.isDeviceBuffer {
            let bufObj = unsafe { &*(p.data as *const CpuBufferObj) }
            dataPtr = unsafe { bufObj.data.asPtr().add(p.offset) }
        } else {
            let n = if p.size == 0 { 1 } else { p.size }
            var copy: Vec<uint8> = vec[0; n]
            if p.size > 0 && p.data != 0 {
                unsafe { copyNonoverlapping(p.data as *const uint8, copy.asMutPtr(), p.size) }
            }
            dataPtr = copy.asPtr()
            let stageIdx = staging.len()
            staging.push(copy)
            if (p.kind == MUT_SLICE || p.kind == MUT_REF) && p.size > 0 {
                copyBack.push((p.data, stageIdx, p.size))
            }
        }
        if checkEnabled && p.size > 0 && p.size <= 33_554_432 {
            let zeroCell = ShadowCell { lastWriter: 0, writerGroup: 0, writerEpoch: 0, lastReader: 0, readerGroup: 0, readerEpoch: 0 }
            let cells: Vec<ShadowCell> = vec[zeroCell; p.size]
            checkRegions.push(DeviceShadowRegion { base: dataPtr as uint64, len: p.size as uint64, cells: cells })
        }
        argPtrs.push(dataPtr)
        if p.kind == SLICE || p.kind == MUT_SLICE {
            argPtrs.push(p.len as *const uint8)
        }
    }

    var groups = Dim3 { x: 1, y: 1, z: 1 }
    var groupSize = Dim3 { x: 1, y: 1, z: 1 }
    var gridSize = Dim3 { x: 1, y: 1, z: 1 }
    if grid.explicitGroups {
        let perGroup = grid.groupSize.x * grid.groupSize.y * grid.groupSize.z
        if perGroup > 1024 {
            return Err(Error.Unsupported("the grid's group size is larger than the CPU fallback supports"))
        }
        groups = grid.groups
        groupSize = grid.groupSize
        gridSize = grid.threads
    } else {
        let g = chooseGroupSize(grid.threads, kernel.groupSize, 1024)?
        groupSize = g
        groups = Dim3 {
            x: (grid.threads.x + g.x - 1) / g.x,
            y: (grid.threads.y + g.y - 1) / g.y,
            z: (grid.threads.z + g.z - 1) / g.z,
        }
        gridSize = grid.threads
    }
    let totalGroups = groups.x * groups.y * groups.z

    let job = Arc.new(GridJob {
        entry: unsafe { transmute<*const c_void, CpuKernelFn>(kernel.cpuEntry) },
        frameSize: kernel.cpuFrameSize,
        groupBytes: kernel.cpuGroupBytes,
        argPtrs: argPtrs.asPtr(),
        groups: groups,
        groupSize: groupSize,
        gridSize: gridSize,
        explicitGroups: grid.explicitGroups,
        errClaimed: AtomicUint32.new(0),
        errRecord: [0, 0, 0, 0, 0],
        checkEnabled: checkEnabled,
        raceChecker: if checkEnabled { Some(RaceChecker { regions: Mutex.new(checkRegions) }) } else { None },
        nextGroup: AtomicUint.new(0),
        totalGroups: totalGroups,
        remaining: Mutex.new(totalGroups),
        doneCond: Condition.new(),
    })

    executeGrid(Clone.clone(&job))

    if job.errClaimed.load(Ordering.Relaxed) != 0 {
        return Err(decodePanic(kernel, &job.errRecord))
    }
    for (dst, stageIdx, size) in copyBack.iter() {
        unsafe { copyNonoverlapping(staging[*stageIdx].asPtr(), *dst as *mut uint8, *size) }
    }
    Ok(())
}

func cpuAllocBuffer(byteLen: uint, initData: *const uint8) -> Result<(uint64, uint64)> {
    let n = if byteLen == 0 { 1 } else { byteLen }
    var data: Vec<uint8> = vec[0; n]
    if initData != null<uint8>() && byteLen > 0 {
        unsafe { copyNonoverlapping(initData, data.asMutPtr(), byteLen) }
    }
    let boxed = Box.new(CpuBufferObj { data: data })
    Ok((Box.intoRaw(boxed) as uint64, freshId()))
}

func cpuFreeBuffer(handle: uint64) {
    if handle == 0 { return }
    unsafe { let _ = Box.fromRaw(handle as *mut CpuBufferObj) }
}

func cpuUploadBuffer(handle: uint64, src: *const uint8, byteLen: uint) -> Result<()> {
    if byteLen == 0 { return Ok(()) }
    unsafe {
        let obj = &mut *(handle as *mut CpuBufferObj)
        copyNonoverlapping(src, obj.data.asMutPtr(), byteLen)
    }
    Ok(())
}

func cpuDownloadBuffer(handle: uint64, dst: *mut uint8, byteLen: uint) -> Result<()> {
    if byteLen == 0 { return Ok(()) }
    unsafe {
        let obj = &*(handle as *const CpuBufferObj)
        copyNonoverlapping(obj.data.asPtr(), dst, byteLen)
    }
    Ok(())
}

func cpuCopyBuffer(dstHandle: uint64, srcHandle: uint64, byteLen: uint) -> Result<()> {
    if byteLen == 0 { return Ok(()) }
    unsafe {
        let src = &*(srcHandle as *const CpuBufferObj)
        let dst = &mut *(dstHandle as *mut CpuBufferObj)
        copyNonoverlapping(src.data.asPtr(), dst.data.asMutPtr(), byteLen)
    }
    Ok(())
}

func cpuBufferContents(handle: uint64) -> *mut uint8 {
    if handle == 0 { return nullMut<uint8>() }
    unsafe { (*(handle as *mut CpuBufferObj)).data.asMutPtr() }
}

func cpuCreateQueue() -> Result<uint64> {
    Ok(CPU_TAG | freshId())
}

func cpuRecordEvent() -> Result<uint64> {
    let ev = Box.new(CpuEventObj { at: Instant.now() })
    Ok(CPU_TAG | (Box.intoRaw(ev) as uint64))
}

func cpuEventElapsedNanos(startHandle: uint64, endHandle: uint64) -> Result<uint64> {
    let sPtr = (startHandle & !CPU_TAG) as *const CpuEventObj
    let ePtr = (endHandle & !CPU_TAG) as *const CpuEventObj
    if sPtr == null<CpuEventObj>() || ePtr == null<CpuEventObj>() {
        return Ok(0)
    }
    unsafe {
        let dur = (*ePtr).at.durationSince((*sPtr).at)
        Ok(dur.asNanos() as uint64)
    }
}

func cpuDestroyEvent(eventHandle: uint64) {
    let ptr = (eventHandle & !CPU_TAG) as *mut CpuEventObj
    if ptr != nullMut<CpuEventObj>() {
        unsafe { let _ = Box.fromRaw(ptr) }
    }
}
