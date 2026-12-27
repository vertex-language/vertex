/// The GPU runtime behind `core/gpu` and `std/gpu` (`proposed_vertex_gpu.md` §5–6):
/// synchronous and asynchronous kernel launches, devices, buffers, queues,
/// events, per-buffer pending-work tracking, and the host CPU fallback.
///
/// On macOS and iOS this drives Metal (`metal.vs`), on Linux the NVIDIA CUDA
/// driver (`cuda.vs`) or AMD's HIP runtime (`hip.vs`), and on every platform the CPU fallback (`cpu.vs`) is
/// available automatically when no GPU is present or when `VERTEX_GPU=cpu` is
/// set. GPU libraries are loaded with `dlopen`, never linked.
package gpu

import {
    Dim3, Grid, KernelInfo, PackedArg, Result, Error,
    ARG_BY_PARAM, ARG_HOST_SLICE, ARG_DEVICE_BUFFER,
} from "core/gpu"
import { fromUtf8 } from "core/str"
import { Waker } from "core/task"
import { Clone } from "core/clone"
import { Send, Sync } from "core/marker"
import { AtomicUint64, Ordering } from "core/sync/atomic"
import { null, nullMut } from "core/ptr"
import { String } from "alloc/string"
import { Vec } from "alloc/vec"
import { Arc } from "alloc/sync"
import { Mutex, Condition, OnceLock } from "std/sync"
import { spawnDetached } from "std/thread"
import { get as envGet } from "std/env"

/// How a parameter is passed (`KernelInfo.params`).
const BYTES: uint = 0
const SLICE: uint = 1
const MUT_SLICE: uint = 2
const REF: uint = 3
const MUT_REF: uint = 4
const NOTHING: uint = 5
const INDIRECT: uint = 6

/// Backend tags shared with `std/gpu`.
public const BACKEND_METAL: uint = 0
public const BACKEND_CUDA: uint = 1
public const BACKEND_HIP: uint = 2
public const BACKEND_VULKAN: uint = 3
public const BACKEND_CPU: uint = 4

/// Static description of one GPU device.
public struct DeviceDesc {
    public index: uint
    public name: String
    public backend: uint
    public memory: uint64
    public maxGroupSize: uint
    public maxGroupMemory: uint
    public subgroupSize: uint
    public supportsFloat64: bool
    public supportsFloat16: bool
    public supportsBfloat16: bool
    public unifiedMemory: bool
}

/// One resolved parameter of a launch.
struct Param {
    kind: uint
    /// True if this parameter came directly from a `gpu.Buffer<T>` (no staging copy).
    isDeviceBuffer: bool
    /// Pointer to host bytes (`!isDeviceBuffer`), or raw backend buffer handle (`isDeviceBuffer`).
    data: uint64
    /// Byte offset inside a device buffer.
    offset: uint
    /// Total byte size (value size, or `len * elemSize` for slices/buffers).
    size: uint
    /// Element count for slices/buffers (1 for refs, 0 for values).
    len: uint
    /// Tracking ID of the `gpu.Buffer` (0 for host arguments).
    bufferId: uint64
}

/// Resolves `kernel.params` against the `argCount` packed host arguments.
unsafe func resolveParams(kernel: &KernelInfo, packed: *const PackedArg, argCount: uint) -> Vec<Param> {
    unsafe {
        var out: Vec<Param> = Vec.new()
        var i: uint = 0
        var idx: uint = 0
        while i + 3 <= kernel.params.len() && idx < argCount {
            let (kind, _offset, elemSize) = (kernel.params[i], kernel.params[i + 1], kernel.params[i + 2])
            let arg = *packed.add(idx)
            let p = if arg.kind == ARG_DEVICE_BUFFER {
                Param {
                    kind: kind,
                    isDeviceBuffer: true,
                    data: arg.ptrOrHandle,
                    offset: arg.offset,
                    size: arg.len * arg.size,
                    len: arg.len,
                    bufferId: arg.bufferId,
                }
            } else if arg.kind == ARG_HOST_SLICE {
                Param {
                    kind: kind,
                    isDeviceBuffer: false,
                    data: arg.ptrOrHandle,
                    offset: 0,
                    size: arg.len * arg.size,
                    len: arg.len,
                    bufferId: 0,
                }
            } else {
                // `ARG_BY_PARAM`: `arg.ptrOrHandle` points to the typed value `P`.
                let at = arg.ptrOrHandle as *const uint8
                if kind == SLICE || kind == MUT_SLICE {
                    let data = *(at as *const *const uint8)
                    let len = *(at.add(8) as *const uint)
                    Param {
                        kind: kind,
                        isDeviceBuffer: false,
                        data: data as uint64,
                        offset: 0,
                        size: len * elemSize,
                        len: len,
                        bufferId: 0,
                    }
                } else if kind == REF || kind == MUT_REF {
                    let data = *(at as *const *const uint8)
                    Param {
                        kind: kind,
                        isDeviceBuffer: false,
                        data: data as uint64,
                        offset: 0,
                        size: elemSize,
                        len: 1,
                        bufferId: 0,
                    }
                } else {
                    Param {
                        kind: kind,
                        isDeviceBuffer: false,
                        data: at as uint64,
                        offset: 0,
                        size: elemSize,
                        len: 0,
                        bufferId: 0,
                    }
                }
            }
            out.push(p)
            i += 3
            idx += 1
        }
        out
    }
}

/// Decodes a claimed 20-byte GPU error record (`[claimed, site, x, y, z]`)
/// into `Error.Panic`, looking up `(location, message)` in `kernel.panics`.
func decodePanic(kernel: &KernelInfo, rec: &[uint32; 5]) -> Error {
    let site = rec[1] as uint
    let thread = Dim3 { x: rec[2] as uint, y: rec[3] as uint, z: rec[4] as uint }
    var location: &static string = ""
    var message: &static string = "panicked on the GPU"
    if site > 0 {
        let table = kernel.panics
        var pos: uint = 0
        var cur: uint = 1
        while pos + 4 <= table.len() {
            let locLen = readU32Le(table, pos)
            pos += 4
            if pos + locLen > table.len() { break }
            let locSlice = &table[pos..pos + locLen]
            pos += locLen
            if pos + 4 > table.len() { break }
            let msgLen = readU32Le(table, pos)
            pos += 4
            if pos + msgLen > table.len() { break }
            let msgSlice = &table[pos..pos + msgLen]
            pos += msgLen
            if cur == site {
                location = fromUtf8(locSlice).unwrapOr("")
                message = fromUtf8(msgSlice).unwrapOr("panicked on the GPU")
                break
            }
            cur += 1
        }
    }
    Error.Panic {
        kernel: kernel.name,
        location: location,
        thread: thread,
        message: message,
    }
}

func readU32Le(bytes: &[uint8], at: uint) -> uint {
    (bytes[at] as uint)
        | ((bytes[at + 1] as uint) << 8)
        | ((bytes[at + 2] as uint) << 16)
        | ((bytes[at + 3] as uint) << 24)
}

/// Picks a `(bx, by, bz)` group size for `Grid.threads` launches.
func chooseGroupSize(threads: Dim3, fixed: uint, most: uint) -> (Dim3, error<Error>) {
    if fixed > most {
        return (nil, Error.Unsupported("the kernel's @groupSize is larger than this GPU runs it with"))
    }
    if fixed > 0 {
        return Dim3 { x: fixed, y: 1, z: 1 }
    }
    let cap = if most < 256 { most } else { 256 }
    if threads.z > 1 {
        if cap >= 256 {
            Dim3 { x: 8, y: 8, z: 4 }
        } else if cap >= 64 {
            Dim3 { x: 4, y: 4, z: 4 }
        } else {
            Dim3 { x: cap, y: 1, z: 1 }
        }
    } else if threads.y > 1 {
        if cap >= 256 {
            Dim3 { x: 16, y: 16, z: 1 }
        } else if cap >= 64 {
            Dim3 { x: 8, y: 8, z: 1 }
        } else {
            Dim3 { x: cap, y: 1, z: 1 }
        }
    } else {
        Dim3 { x: cap, y: 1, z: 1 }
    }
}

/// True if `grid` launches zero threads.
func gridIsEmpty(grid: &Grid) -> bool {
    if grid.explicitGroups {
        grid.groups.x == 0 || grid.groups.y == 0 || grid.groups.z == 0
            || grid.groupSize.x == 0 || grid.groupSize.y == 0 || grid.groupSize.z == 0
    } else {
        grid.threads.x == 0 || grid.threads.y == 0 || grid.threads.z == 0
    }
}

// ---------------------------------------------------------------------------
// Async launch completion tracking and per-buffer synchronization
// ---------------------------------------------------------------------------

static NEXT_ID: AtomicUint64 = AtomicUint64.new(2)

func freshId() -> uint64 {
    NEXT_ID.fetchAdd(1, Ordering.Relaxed)
}

struct PendingState {
    gpuDone: bool
    waiterQueued: bool
    waker: Option<Waker>
}

struct PendingLaunch {
    id: uint64
    /// Backend-specific completion token (retained `MTLCommandBuffer` or `CUevent`).
    token: uint64
    /// Device index this launch ran on.
    deviceIndex: uint
    /// Kernel metadata for panic decoding.
    kernel: KernelInfo
    /// Staging buffers to copy back on normal completion: `(hostDst, backendBuf, size)`.
    copyBack: Vec<(uint64, uint64, uint)>
    /// All temporary backend buffers (staging + error buffer) to free on completion.
    tempBufs: Vec<uint64>
    /// The 20-byte error record backend buffer handle.
    errBuf: uint64
    /// `gpu.Buffer` IDs touched by this launch (for `rtWaitBuffer`).
    bufferIds: Vec<uint64>
    /// Completion flag + registered `Waker`, synchronized between waiter thread and poll.
    state: Mutex<PendingState>
    cond: Condition
}

unsafe implement Send for PendingLaunch {}
unsafe implement Sync for PendingLaunch {}

struct WaiterQueue {
    jobs: Mutex<Vec<Arc<PendingLaunch>>>
    cond: Condition
}

static PENDING_MAP: OnceLock<Mutex<Vec<Arc<PendingLaunch>>>> = OnceLock.new()
static WAITER: OnceLock<Arc<WaiterQueue>> = OnceLock.new()

func pendingMap() -> &static Mutex<Vec<Arc<PendingLaunch>>> {
    PENDING_MAP.getOrInit(func() -> Mutex<Vec<Arc<PendingLaunch>>> { Mutex.new(Vec.new()) })
}

func enqueueWaiter(job: Arc<PendingLaunch>) {
    let q = WAITER.getOrInit(func() -> Arc<WaiterQueue> {
        let wq = Arc.new(WaiterQueue {
            jobs: Mutex.new(Vec.new()),
            cond: Condition.new(),
        })
        let bg = Clone.clone(&wq)
        spawnDetached(func() {
            loop {
                var next: Option<Arc<PendingLaunch>> = None
                {
                    var g = bg.jobs.lock()
                    while g.isEmpty() {
                        g = bg.cond.wait(g)
                    }
                    next = Some(g.remove(0))
                }
                if let Some(entry) = next {
                    backendWaitToken(entry.deviceIndex, entry.token)
                    var wake: Option<Waker> = None
                    {
                        var st = entry.state.lock()
                        st.gpuDone = true
                        wake = st.waker.take()
                        entry.cond.notifyAll()
                    }
                    if let Some(w) = wake {
                        w.wake()
                    }
                }
            }
        })
        wq
    })
    var g = q.jobs.lock()
    g.push(job)
    q.cond.notifyOne()
}

func registerPending(entry: Arc<PendingLaunch>) -> uint64 {
    let id = entry.id
    {
        var map = pendingMap().lock()
        map.push(entry)
    }
    id
}

func takePending(id: uint64) -> Option<Arc<PendingLaunch>> {
    var map = pendingMap().lock()
    var i: uint = 0
    while i < map.len() {
        if map[i].id == id {
            let lastIdx = map.len() - 1
            if i == lastIdx {
                return map.pop()
            }
            let found = Clone.clone(&map[i])
            if let Some(last) = map.pop() {
                map[i] = last
            }
            return Some(found)
        }
        i += 1
    }
    None
}

func findPending(id: uint64) -> Option<Arc<PendingLaunch>> {
    let map = pendingMap().lock()
    for entry in map.iter() {
        if entry.id == id {
            return Some(Clone.clone(entry))
        }
    }
    None
}

/// Waits until every in-flight async launch that touches `bufferId` has
/// completed on the GPU. Safe even if a `Launch` future was leaked.
public func rtWaitBuffer(bufferId: uint64) {
    if bufferId == 0 {
        return
    }
    var toWait: Vec<Arc<PendingLaunch>> = Vec.new()
    {
        let map = pendingMap().lock()
        for entry in map.iter() {
            var touches = false
            for bid in entry.bufferIds.iter() {
                if *bid == bufferId {
                    touches = true
                    break
                }
            }
            if touches {
                toWait.push(Clone.clone(entry))
            }
        }
    }
    for entry in toWait.iter() {
        var shouldEnqueue = false
        {
            var st = entry.state.lock()
            if !st.gpuDone && !st.waiterQueued {
                st.waiterQueued = true
                shouldEnqueue = true
            }
        }
        if shouldEnqueue {
            enqueueWaiter(Clone.clone(entry))
        }
        var st = entry.state.lock()
        while !st.gpuDone {
            st = entry.cond.wait(st)
        }
    }
}

// ---------------------------------------------------------------------------
// Backend selection (`VERTEX_GPU=cpu|metal|cuda|...`) and multi-backend routing
// ---------------------------------------------------------------------------

const BACKEND_UNKNOWN: uint = 99

static SELECTED_BACKEND: OnceLock<Option<uint>> = OnceLock.new()

func envSelectedBackend() -> Option<uint> {
    *SELECTED_BACKEND.getOrInit(func() -> Option<uint> {
        match envGet("VERTEX_GPU") {
            Some(v) => {
                let s = v.asStr()
                if s.len() == 0 {
                    None
                } else if s == "cpu" || s == "CPU" {
                    Some(BACKEND_CPU)
                } else if s == "metal" || s == "METAL" {
                    Some(BACKEND_METAL)
                } else if s == "cuda" || s == "CUDA" {
                    Some(BACKEND_CUDA)
                } else if s == "hip" || s == "HIP" {
                    Some(BACKEND_HIP)
                } else if s == "vulkan" || s == "VULKAN" {
                    Some(BACKEND_VULKAN)
                } else {
                    Some(BACKEND_UNKNOWN)
                }
            }
            None => None
        }
    })
}

func isCpuDevice(deviceIndex: uint) -> bool {
    deviceIndex == CPU_DEVICE_INDEX
}

func isCpuHandle(handle: uint64) -> bool {
    (handle & CPU_TAG) != 0
}

static CPU_DEFAULT_QUEUE: OnceLock<bool> = OnceLock.new()

/// Whether the default queue runs on the CPU. Asked on every launch, so it is
/// worked out once: describing the device takes several driver calls.
func useCpuForDefaultQueue() -> bool {
    *CPU_DEFAULT_QUEUE.getOrInit(func() -> bool {
        match envSelectedBackend() {
            Some(b) => b == BACKEND_CPU
            None => hwDefaultDevice().isErr()
        }
    })
}

func useCpuForQueue(queue: uint64) -> bool {
    if isCpuHandle(queue) {
        true
    } else if queue != 0 {
        false
    } else {
        useCpuForDefaultQueue()
    }
}

func forcedUnavailableHardware(queue: uint64) -> bool {
    if queue != 0 {
        return false
    }
    match envSelectedBackend() {
        Some(b) => b != BACKEND_CPU && b != hwBackendTag()
        None => false
    }
}

func shouldFallbackKernelToCpu(kernel: &KernelInfo, queue: uint64) -> bool {
    queue == 0 && envSelectedBackend().isNone() && !hwHasKernelBlob(kernel) && kernel.cpuEntry != null<c_void>()
}

/// Whether any argument of a launch is a GPU buffer, which a kernel run on
/// the CPU can't read (an AMD kernel the compiler left out runs there).
func hasDeviceBuffers(kernel: &KernelInfo, args: *const PackedArg, argCount: uint) -> bool {
    let ps = unsafe { resolveParams(kernel, args, argCount) }
    for p in ps.iter() {
        if p.isDeviceBuffer {
            return true
        }
    }
    false
}

/// The error for a kernel the GPU has no code for, given GPU buffers.
func noKernelForGpu(kernel: &KernelInfo) -> Error {
    let _ = kernel
    Error.Unsupported("this kernel isn't built for this GPU (the compiler said why when it built the program), and its GPU buffers can't go to the CPU")
}

// ---------------------------------------------------------------------------
// Extern hooks called from `core/gpu/launch.vs`
// ---------------------------------------------------------------------------

@unsafe(exportName = "__vertex_gpu_launch")
func launchEntry(kernel: &KernelInfo, queue: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> error<Error> {
    if !useCpuForQueue(queue) && shouldFallbackKernelToCpu(kernel, queue) && hasDeviceBuffers(kernel, args, argCount) {
        return noKernelForGpu(kernel)
    }
    if useCpuForQueue(queue) || shouldFallbackKernelToCpu(kernel, queue) {
        cpuLaunch(kernel, queue, grid, args, argCount)?
        return
    }
    if forcedUnavailableHardware(queue) {
        return Error.NoDevice
    }
    hwLaunch(kernel, queue, grid, args, argCount)?
}

@unsafe(exportName = "__vertex_gpu_submit")
func submitEntry(
    kernel: &KernelInfo,
    queue: uint64,
    grid: &Grid,
    args: *const PackedArg,
    argCount: uint,
    outHandle: *mut uint64,
) -> error<Error> {
    if gridIsEmpty(grid) {
        unsafe { *outHandle = 0 }
        return
    }
    if !useCpuForQueue(queue) && shouldFallbackKernelToCpu(kernel, queue) && hasDeviceBuffers(kernel, args, argCount) {
        return noKernelForGpu(kernel)
    }
    if useCpuForQueue(queue) || shouldFallbackKernelToCpu(kernel, queue) {
        cpuLaunch(kernel, queue, grid, args, argCount)?
        unsafe { *outHandle = 0 }
        return
    }
    if forcedUnavailableHardware(queue) {
        return Error.NoDevice
    }
    let entry = hwSubmit(kernel, queue, grid, args, argCount)?
    if entry.token == 0 {
        // Captured into a GPU command graph (e.g. CUDA stream capture): no pending wait token.
        unsafe { *outHandle = 0 }
        return
    }
    let id = registerPending(entry)
    unsafe { *outHandle = id }
}

@unsafe(exportName = "__vertex_gpu_poll")
func pollEntry(handle: uint64, waker: *const Waker, outDone: *mut bool) -> error<Error> {
    let Some(entry) = findPending(handle) else {
        unsafe { *outDone = true }
        return
    }
    var ready = false
    var shouldEnqueue = false
    let w = unsafe { &*waker }
    let isNoop = w.willWake(&Waker.noop())
    {
        var st = entry.state.lock()
        if st.gpuDone {
            ready = true
        } else if !st.waiterQueued && backendPollToken(entry.deviceIndex, entry.token) {
            st.gpuDone = true
            ready = true
        } else if !isNoop {
            st.waker = Some(Clone.clone(w))
            if !st.waiterQueued {
                st.waiterQueued = true
                shouldEnqueue = true
            }
        }
    }
    if shouldEnqueue {
        enqueueWaiter(Clone.clone(&entry))
    }
    if !ready {
        unsafe { *outDone = false }
        return
    }
    let _ = takePending(handle)
    unsafe { *outDone = true }
    backendFinish(&entry, true)?
}

@unsafe(exportName = "__vertex_gpu_drop")
func dropEntry(handle: uint64) {
    let Some(entry) = takePending(handle) else {
        return
    }
    var waitDirectly = false
    {
        var st = entry.state.lock()
        if st.waiterQueued {
            while !st.gpuDone {
                st = entry.cond.wait(st)
            }
        } else if !st.gpuDone {
            st.gpuDone = true
            waitDirectly = true
        }
    }
    if waitDirectly {
        backendWaitToken(entry.deviceIndex, entry.token)
    }
    let _ = backendFinish(&entry, false)
}

// ---------------------------------------------------------------------------
// Public runtime entry points used by `std/gpu`
// ---------------------------------------------------------------------------

public func rtDevices() -> Vec<DeviceDesc> {
    match envSelectedBackend() {
        Some(b) => {
            if b == BACKEND_CPU {
                vec[cpuDeviceDesc()]
            } else if b == hwBackendTag() {
                hwDevices()
            } else {
                Vec.new()
            }
        }
        None => {
            var out = hwDevices()
            out.push(cpuDeviceDesc())
            out
        }
    }
}

public func rtDefaultDevice() -> (DeviceDesc, error<Error>) {
    match envSelectedBackend() {
        Some(b) => {
            if b == BACKEND_CPU {
                cpuDeviceDesc()
            } else if b == hwBackendTag() {
                hwDefaultDevice()?
            } else {
                return (nil, Error.NoDevice)
            }
        }
        None => match hwDefaultDevice() {
            Ok(d) => d
            Err(_) => cpuDeviceDesc()
        }
    }
}

public func rtDefaultQueueHandle(deviceIndex: uint) -> uint64 {
    if isCpuDevice(deviceIndex) { CPU_TAG } else { hwDefaultQueueHandle(deviceIndex) }
}

public func rtCreateQueue(deviceIndex: uint) -> (uint64, error<Error>) {
    if isCpuDevice(deviceIndex) { cpuCreateQueue()? } else { hwCreateQueue(deviceIndex)? }
}

public func rtDestroyQueue(queueHandle: uint64) {
    if !isCpuHandle(queueHandle) { hwDestroyQueue(queueHandle) }
}

public func rtSyncQueue(queueHandle: uint64) -> error<Error> {
    if !useCpuForQueue(queueHandle) { hwSyncQueue(queueHandle)? }
}

public func rtAllocBuffer(deviceIndex: uint, byteLen: uint, initData: *const uint8) -> (uint64, uint64, error<Error>) {
    if isCpuDevice(deviceIndex) { cpuAllocBuffer(byteLen, initData)? } else { hwAllocBuffer(deviceIndex, byteLen, initData)? }
}

public func rtFreeBuffer(deviceIndex: uint, handle: uint64, bufferId: uint64) {
    rtWaitBuffer(bufferId)
    if isCpuDevice(deviceIndex) { cpuFreeBuffer(handle) } else { hwFreeBuffer(deviceIndex, handle) }
}

public func rtUploadBuffer(deviceIndex: uint, handle: uint64, bufferId: uint64, src: *const uint8, byteLen: uint) -> error<Error> {
    rtWaitBuffer(bufferId)
    if isCpuDevice(deviceIndex) { cpuUploadBuffer(handle, src, byteLen)? } else { hwUploadBuffer(deviceIndex, handle, src, byteLen)? }
}

public func rtDownloadBuffer(deviceIndex: uint, handle: uint64, bufferId: uint64, dst: *mut uint8, byteLen: uint) -> error<Error> {
    rtWaitBuffer(bufferId)
    if isCpuDevice(deviceIndex) { cpuDownloadBuffer(handle, dst, byteLen)? } else { hwDownloadBuffer(deviceIndex, handle, dst, byteLen)? }
}

public func rtCopyBuffer(deviceIndex: uint, dstHandle: uint64, dstId: uint64, srcHandle: uint64, srcId: uint64, byteLen: uint) -> error<Error> {
    rtWaitBuffer(dstId)
    rtWaitBuffer(srcId)
    if isCpuDevice(deviceIndex) { cpuCopyBuffer(dstHandle, srcHandle, byteLen)? } else { hwCopyBuffer(deviceIndex, dstHandle, srcHandle, byteLen)? }
}

public func rtBufferContents(deviceIndex: uint, handle: uint64, bufferId: uint64) -> *mut uint8 {
    rtWaitBuffer(bufferId)
    if isCpuDevice(deviceIndex) { cpuBufferContents(handle) } else { hwBufferContents(deviceIndex, handle) }
}

public func rtRecordEvent(queueHandle: uint64) -> (uint64, error<Error>) {
    if useCpuForQueue(queueHandle) { cpuRecordEvent()? } else { hwRecordEvent(queueHandle)? }
}

public func rtQueueWaitEvent(queueHandle: uint64, eventHandle: uint64) -> error<Error> {
    if !(useCpuForQueue(queueHandle) || isCpuHandle(eventHandle)) { hwQueueWaitEvent(queueHandle, eventHandle)? }
}

public func rtEventWait(eventHandle: uint64) -> error<Error> {
    if !isCpuHandle(eventHandle) { hwEventWait(eventHandle)? }
}

public func rtEventReady(eventHandle: uint64) -> bool {
    if isCpuHandle(eventHandle) { true } else { hwEventReady(eventHandle) }
}

public func rtEventElapsedNanos(startHandle: uint64, endHandle: uint64) -> (uint64, error<Error>) {
    if isCpuHandle(startHandle) || isCpuHandle(endHandle) {
        cpuEventElapsedNanos(startHandle, endHandle)?
    } else {
        hwEventElapsedNanos(startHandle, endHandle)?
    }
}

public func rtDestroyEvent(eventHandle: uint64) {
    if isCpuHandle(eventHandle) { cpuDestroyEvent(eventHandle) } else { hwDestroyEvent(eventHandle) }
}

public func rtBeginCapture(queueHandle: uint64) -> error<Error> {
    if useCpuForQueue(queueHandle) { return Error.Unsupported("graph capture is not supported on CPU") } else { hwBeginCapture(queueHandle)? }
}

public func rtEndCapture(queueHandle: uint64) -> (uint64, error<Error>) {
    if useCpuForQueue(queueHandle) { return (nil, Error.Unsupported("graph capture is not supported on CPU")) } else { hwEndCapture(queueHandle)? }
}

public func rtLaunchGraph(graphHandle: uint64, queueHandle: uint64) -> error<Error> {
    if useCpuForQueue(queueHandle) { return Error.Unsupported("graph launch is not supported on CPU") } else { hwLaunchGraph(graphHandle, queueHandle)? }
}

public func rtDestroyGraph(graphHandle: uint64) {
    hwDestroyGraph(graphHandle)
}

// ---------------------------------------------------------------------------
// Per-OS hardware backend dispatch
// ---------------------------------------------------------------------------

@cfg(any(target_os = "macos", target_os = "ios"))
func hwBackendTag() -> uint { BACKEND_METAL }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwHasKernelBlob(kernel: &KernelInfo) -> bool { !kernel.metal.isEmpty() }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwLaunch(kernel: &KernelInfo, queue: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> error<Error> {
    metalLaunch(kernel, queue, grid, args, argCount)?
}
@cfg(any(target_os = "macos", target_os = "ios"))
func hwSubmit(kernel: &KernelInfo, queue: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> (Arc<PendingLaunch>, error<Error>) {
    metalSubmit(kernel, queue, grid, args, argCount)?
}
@cfg(any(target_os = "macos", target_os = "ios"))
func backendWaitToken(deviceIndex: uint, token: uint64) { metalWaitToken(deviceIndex, token) }
@cfg(any(target_os = "macos", target_os = "ios"))
func backendPollToken(deviceIndex: uint, token: uint64) -> bool { metalPollToken(deviceIndex, token) }
@cfg(any(target_os = "macos", target_os = "ios"))
func backendFinish(entry: &PendingLaunch, copyBack: bool) -> error<Error> { metalFinish(entry, copyBack)? }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwDevices() -> Vec<DeviceDesc> { metalDevices() }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwDefaultDevice() -> (DeviceDesc, error<Error>) { metalDefaultDevice()? }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwDefaultQueueHandle(deviceIndex: uint) -> uint64 { metalDefaultQueueHandle(deviceIndex) }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwCreateQueue(deviceIndex: uint) -> (uint64, error<Error>) { metalCreateQueue(deviceIndex)? }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwDestroyQueue(queueHandle: uint64) { metalDestroyQueue(queueHandle) }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwSyncQueue(queueHandle: uint64) -> error<Error> { metalSyncQueue(queueHandle)? }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwAllocBuffer(deviceIndex: uint, byteLen: uint, initData: *const uint8) -> (uint64, uint64, error<Error>) { metalAllocBuffer(deviceIndex, byteLen, initData)? }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwFreeBuffer(deviceIndex: uint, handle: uint64) { metalFreeBuffer(deviceIndex, handle) }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwUploadBuffer(deviceIndex: uint, handle: uint64, src: *const uint8, byteLen: uint) -> error<Error> { metalUploadBuffer(deviceIndex, handle, src, byteLen)? }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwDownloadBuffer(deviceIndex: uint, handle: uint64, dst: *mut uint8, byteLen: uint) -> error<Error> { metalDownloadBuffer(deviceIndex, handle, dst, byteLen)? }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwCopyBuffer(deviceIndex: uint, dstHandle: uint64, srcHandle: uint64, byteLen: uint) -> error<Error> { metalCopyBuffer(deviceIndex, dstHandle, srcHandle, byteLen)? }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwBufferContents(deviceIndex: uint, handle: uint64) -> *mut uint8 { metalBufferContents(deviceIndex, handle) }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwRecordEvent(queueHandle: uint64) -> (uint64, error<Error>) { metalRecordEvent(queueHandle)? }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwQueueWaitEvent(queueHandle: uint64, eventHandle: uint64) -> error<Error> { metalQueueWaitEvent(queueHandle, eventHandle)? }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwEventWait(eventHandle: uint64) -> error<Error> { metalEventWait(eventHandle)? }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwEventReady(eventHandle: uint64) -> bool { metalEventReady(eventHandle) }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwEventElapsedNanos(startHandle: uint64, endHandle: uint64) -> (uint64, error<Error>) { metalEventElapsedNanos(startHandle, endHandle)? }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwDestroyEvent(eventHandle: uint64) { metalDestroyEvent(eventHandle) }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwBeginCapture(_queueHandle: uint64) -> error<Error> { return Error.Unsupported("graph capture is not supported on Metal") }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwEndCapture(_queueHandle: uint64) -> (uint64, error<Error>) { return (nil, Error.Unsupported("graph capture is not supported on Metal")) }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwLaunchGraph(_graphHandle: uint64, _queueHandle: uint64) -> error<Error> { return Error.Unsupported("graph launch is not supported on Metal") }
@cfg(any(target_os = "macos", target_os = "ios"))
func hwDestroyGraph(_graphHandle: uint64) {}

// On Linux the GPU is NVIDIA's (CUDA) or AMD's (HIP), chosen once:
// `VERTEX_GPU=cuda` or `hip` if set, else CUDA if it finds a GPU, else HIP
// (`proposed_vertex_amd.md` §5.2).
@cfg(target_os = "linux")
static LINUX_BACKEND: OnceLock<uint> = OnceLock.new()

@cfg(target_os = "linux")
func linuxBackend() -> uint {
    *LINUX_BACKEND.getOrInit(func() -> uint {
        match envSelectedBackend() {
            Some(b) => {
                if b == BACKEND_HIP {
                    return BACKEND_HIP
                }
                if b == BACKEND_CUDA {
                    return BACKEND_CUDA
                }
            }
            None => {}
        }
        if cudaDefaultDevice().isOk() {
            BACKEND_CUDA
        } else if hipAvailable() {
            BACKEND_HIP
        } else {
            BACKEND_CUDA
        }
    })
}

@cfg(target_os = "linux")
func onHip() -> bool { linuxBackend() == BACKEND_HIP }

@cfg(target_os = "linux")
func hwBackendTag() -> uint { linuxBackend() }
@cfg(target_os = "linux")
func hwHasKernelBlob(kernel: &KernelInfo) -> bool {
    if onHip() { hipHasKernel(kernel) } else { !kernel.cuda.isEmpty() }
}
@cfg(target_os = "linux")
func hwLaunch(kernel: &KernelInfo, queue: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> error<Error> {
    if onHip() { hipLaunch(kernel, queue, grid, args, argCount)? } else { cudaLaunch(kernel, queue, grid, args, argCount)? }
}
@cfg(target_os = "linux")
func hwSubmit(kernel: &KernelInfo, queue: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> (Arc<PendingLaunch>, error<Error>) {
    if onHip() { hipSubmit(kernel, queue, grid, args, argCount)? } else { cudaSubmit(kernel, queue, grid, args, argCount)? }
}
@cfg(target_os = "linux")
func backendWaitToken(deviceIndex: uint, token: uint64) {
    if onHip() { hipWaitToken(deviceIndex, token) } else { cudaWaitToken(deviceIndex, token) }
}
@cfg(target_os = "linux")
func backendPollToken(deviceIndex: uint, token: uint64) -> bool {
    if onHip() { hipPollToken(deviceIndex, token) } else { cudaPollToken(deviceIndex, token) }
}
@cfg(target_os = "linux")
func backendFinish(entry: &PendingLaunch, copyBack: bool) -> error<Error> {
    if onHip() { hipFinish(entry, copyBack)? } else { cudaFinish(entry, copyBack)? }
}
@cfg(target_os = "linux")
func hwDevices() -> Vec<DeviceDesc> { if onHip() { hipDevices() } else { cudaDevices() } }
@cfg(target_os = "linux")
func hwDefaultDevice() -> (DeviceDesc, error<Error>) { if onHip() { hipDefaultDevice()? } else { cudaDefaultDevice()? } }
@cfg(target_os = "linux")
func hwDefaultQueueHandle(deviceIndex: uint) -> uint64 {
    if onHip() { hipDefaultQueueHandle(deviceIndex) } else { cudaDefaultQueueHandle(deviceIndex) }
}
@cfg(target_os = "linux")
func hwCreateQueue(deviceIndex: uint) -> (uint64, error<Error>) { if onHip() { hipCreateQueue(deviceIndex)? } else { cudaCreateQueue(deviceIndex)? } }
@cfg(target_os = "linux")
func hwDestroyQueue(queueHandle: uint64) { if onHip() { hipDestroyQueue(queueHandle) } else { cudaDestroyQueue(queueHandle) } }
@cfg(target_os = "linux")
func hwSyncQueue(queueHandle: uint64) -> error<Error> { if onHip() { hipSyncQueue(queueHandle)? } else { cudaSyncQueue(queueHandle)? } }
@cfg(target_os = "linux")
func hwAllocBuffer(deviceIndex: uint, byteLen: uint, initData: *const uint8) -> (uint64, uint64, error<Error>) {
    if onHip() { hipAllocBuffer(deviceIndex, byteLen, initData)? } else { cudaAllocBuffer(deviceIndex, byteLen, initData)? }
}
@cfg(target_os = "linux")
func hwFreeBuffer(deviceIndex: uint, handle: uint64) { if onHip() { hipFreeBuffer(deviceIndex, handle) } else { cudaFreeBuffer(deviceIndex, handle) } }
@cfg(target_os = "linux")
func hwUploadBuffer(deviceIndex: uint, handle: uint64, src: *const uint8, byteLen: uint) -> error<Error> {
    if onHip() { hipUploadBuffer(deviceIndex, handle, src, byteLen)? } else { cudaUploadBuffer(deviceIndex, handle, src, byteLen)? }
}
@cfg(target_os = "linux")
func hwDownloadBuffer(deviceIndex: uint, handle: uint64, dst: *mut uint8, byteLen: uint) -> error<Error> {
    if onHip() { hipDownloadBuffer(deviceIndex, handle, dst, byteLen)? } else { cudaDownloadBuffer(deviceIndex, handle, dst, byteLen)? }
}
@cfg(target_os = "linux")
func hwCopyBuffer(deviceIndex: uint, dstHandle: uint64, srcHandle: uint64, byteLen: uint) -> error<Error> {
    if onHip() { hipCopyBuffer(deviceIndex, dstHandle, srcHandle, byteLen)? } else { cudaCopyBuffer(deviceIndex, dstHandle, srcHandle, byteLen)? }
}
@cfg(target_os = "linux")
func hwBufferContents(_deviceIndex: uint, _handle: uint64) -> *mut uint8 { nullMut<uint8>() }
@cfg(target_os = "linux")
func hwRecordEvent(queueHandle: uint64) -> (uint64, error<Error>) { if onHip() { hipRecordEvent(queueHandle)? } else { cudaRecordEvent(queueHandle)? } }
@cfg(target_os = "linux")
func hwQueueWaitEvent(queueHandle: uint64, eventHandle: uint64) -> error<Error> {
    if onHip() { hipQueueWaitEvent(queueHandle, eventHandle)? } else { cudaQueueWaitEvent(queueHandle, eventHandle)? }
}
@cfg(target_os = "linux")
func hwEventWait(eventHandle: uint64) -> error<Error> { if onHip() { hipEventWait(eventHandle)? } else { cudaEventWait(eventHandle)? } }
@cfg(target_os = "linux")
func hwEventReady(eventHandle: uint64) -> bool { if onHip() { hipEventReady(eventHandle) } else { cudaEventReady(eventHandle) } }
@cfg(target_os = "linux")
func hwEventElapsedNanos(startHandle: uint64, endHandle: uint64) -> (uint64, error<Error>) {
    if onHip() { hipEventElapsedNanos(startHandle, endHandle)? } else { cudaEventElapsedNanos(startHandle, endHandle)? }
}
@cfg(target_os = "linux")
func hwDestroyEvent(eventHandle: uint64) { if onHip() { hipDestroyEvent(eventHandle) } else { cudaDestroyEvent(eventHandle) } }
@cfg(target_os = "linux")
func hwBeginCapture(queueHandle: uint64) -> error<Error> {
    if onHip() { return Error.Unsupported("graph capture is not yet supported on HIP") } else { cudaBeginCapture(queueHandle)? }
}
@cfg(target_os = "linux")
func hwEndCapture(queueHandle: uint64) -> (uint64, error<Error>) {
    if onHip() { return (nil, Error.Unsupported("graph capture is not yet supported on HIP")) } else { cudaEndCapture(queueHandle)? }
}
@cfg(target_os = "linux")
func hwLaunchGraph(graphHandle: uint64, queueHandle: uint64) -> error<Error> {
    if onHip() { return Error.Unsupported("graph launch is not yet supported on HIP") } else { cudaLaunchGraph(graphHandle, queueHandle)? }
}
@cfg(target_os = "linux")
func hwDestroyGraph(graphHandle: uint64) {
    if !onHip() { cudaDestroyGraph(graphHandle) }
}

@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwBackendTag() -> uint { BACKEND_UNKNOWN }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwHasKernelBlob(_k: &KernelInfo) -> bool { false }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwLaunch(_k: &KernelInfo, _q: uint64, _g: &Grid, _a: *const PackedArg, _n: uint) -> error<Error> { return Error.NoDevice }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwSubmit(_k: &KernelInfo, _q: uint64, _g: &Grid, _a: *const PackedArg, _n: uint) -> (Arc<PendingLaunch>, error<Error>) { return (nil, Error.NoDevice) }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func backendWaitToken(_d: uint, _t: uint64) {}
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func backendPollToken(_d: uint, _t: uint64) -> bool { true }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func backendFinish(_e: &PendingLaunch, _c: bool) -> error<Error> { return Error.NoDevice }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwDevices() -> Vec<DeviceDesc> { Vec.new() }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwDefaultDevice() -> (DeviceDesc, error<Error>) { return (nil, Error.NoDevice) }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwDefaultQueueHandle(_d: uint) -> uint64 { 0 }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwCreateQueue(_d: uint) -> (uint64, error<Error>) { return (nil, Error.NoDevice) }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwDestroyQueue(_q: uint64) {}
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwSyncQueue(_q: uint64) -> error<Error> { return Error.NoDevice }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwAllocBuffer(_d: uint, _n: uint, _p: *const uint8) -> (uint64, uint64, error<Error>) { return (nil, nil, Error.NoDevice) }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwFreeBuffer(_d: uint, _h: uint64) {}
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwUploadBuffer(_d: uint, _h: uint64, _s: *const uint8, _n: uint) -> error<Error> { return Error.NoDevice }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwDownloadBuffer(_d: uint, _h: uint64, _dst: *mut uint8, _n: uint) -> error<Error> { return Error.NoDevice }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwCopyBuffer(_d: uint, _dh: uint64, _sh: uint64, _n: uint) -> error<Error> { return Error.NoDevice }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwBufferContents(_d: uint, _h: uint64) -> *mut uint8 { nullMut<uint8>() }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwRecordEvent(_q: uint64) -> (uint64, error<Error>) { return (nil, Error.NoDevice) }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwQueueWaitEvent(_q: uint64, _e: uint64) -> error<Error> { return Error.NoDevice }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwBeginCapture(_q: uint64) -> error<Error> { return Error.NoDevice }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwEndCapture(_q: uint64) -> (uint64, error<Error>) { return (nil, Error.NoDevice) }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwLaunchGraph(_g: uint64, _q: uint64) -> error<Error> { return Error.NoDevice }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwDestroyGraph(_g: uint64) {}
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwEventWait(_e: uint64) -> error<Error> { return Error.NoDevice }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwEventReady(_e: uint64) -> bool { true }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwEventElapsedNanos(_s: uint64, _e: uint64) -> (uint64, error<Error>) { return (nil, Error.NoDevice) }
@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func hwDestroyEvent(_e: uint64) {}
