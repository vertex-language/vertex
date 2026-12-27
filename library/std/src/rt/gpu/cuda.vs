// NVIDIA CUDA runtime backend (`proposed_vertex_gpu.md` §5, §6.2):
// loads `libcuda.so.1` with `dlopen` on first use (no CUDA toolkit needed)
// and drives devices, buffers, streams (`Queue`), events (`Event`), and
// sync/async kernel launches through the CUDA driver API.

package gpu

import { Grid, KernelInfo, PackedArg, Result, Error } from "core/gpu"
import { transmute } from "core/mem"
import { null, nullMut, writeBytes, copyNonoverlapping } from "core/ptr"
import { CStr } from "core/ffi"
import { Send, Sync } from "core/marker"
import { String } from "alloc/string"
import { Vec } from "alloc/vec"
import { Arc } from "alloc/sync"
import { Mutex, Condition, OnceLock } from "std/sync"

@cfg(target_os = "linux")
unsafe extern "C" {
    @linkName("dlopen")
    func dlopenLinux(path: *const uint8, mode: c_int) -> *mut c_void
    @linkName("dlsym")
    func dlsymLinux(handle: *mut c_void, name: *const uint8) -> *mut c_void
    func pthread_self() -> uint64
}

/// `RTLD_NOW` on Linux.
const RTLD_NOW_LINUX: c_int = 2

/// `CU_FUNC_ATTRIBUTE_MAX_THREADS_PER_BLOCK`.
const MAX_THREADS_PER_BLOCK: c_int = 0

/// `CUdevice_attribute` values.
const ATTR_MAX_THREADS_PER_BLOCK: c_int = 1
const ATTR_MAX_SHARED_MEMORY_PER_BLOCK: c_int = 8
const ATTR_WARP_SIZE: c_int = 10
const ATTR_INTEGRATED: c_int = 18
const ATTR_COMPUTE_CAPABILITY_MAJOR: c_int = 75

/// `CUDA_SUCCESS` and `CUDA_ERROR_OUT_OF_MEMORY` (2), `CUDA_ERROR_NOT_READY` (600).
const SUCCESS: c_int = 0
const ERR_OUT_OF_MEMORY: c_int = 2
const ERR_NOT_READY: c_int = 600

/// Stream, event, and pinned host memory flags.
const CU_STREAM_NON_BLOCKING: uint32 = 1
const CU_EVENT_DISABLE_TIMING: uint32 = 2
const CU_MEMHOSTALLOC_PORTABLE: uint32 = 1
const CU_MEMHOSTALLOC_DEVICEMAP: uint32 = 2

/// Pooled zero-copy mapped host memory for per-launch error records (20B padded to 32B)
/// and small read-only host parameters (e.g. `&Layout`, `SdpaDims`, up to 256B), plus
/// a pinned bounce buffer for fast async H2D/D2H transfers.
const ERR_POOL_SLOTS: uint = 4096
const ERR_SLOT_STRIDE: uint = 32
const ERR_POOL_BYTES: uint = 4096 * 32

const STAGE_POOL_SLOTS: uint = 4096
const STAGE_SLOT_STRIDE: uint = 256
const STAGE_POOL_BYTES: uint = 4096 * 256

const BOUNCE_BYTES: uint = 4 * 1024 * 1024

// Driver API function pointer types.
type Handle = *mut c_void
type DevPtr = uint64
type CuInit = unsafe extern "C" func(uint32) -> c_int
type CuDeviceGetCount = unsafe extern "C" func(*mut c_int) -> c_int
type CuDeviceGet = unsafe extern "C" func(*mut c_int, c_int) -> c_int
type CuDeviceGetName = unsafe extern "C" func(*mut uint8, c_int, c_int) -> c_int
type CuDeviceTotalMem = unsafe extern "C" func(*mut uint64, c_int) -> c_int
type CuDeviceGetAttribute = unsafe extern "C" func(*mut c_int, c_int, c_int) -> c_int
type CuPrimaryCtxRetain = unsafe extern "C" func(*mut Handle, c_int) -> c_int
type CuCtxSetCurrent = unsafe extern "C" func(Handle) -> c_int
type CuCtxSynchronize = unsafe extern "C" func() -> c_int
type CuModuleLoadData = unsafe extern "C" func(*mut Handle, *const c_void) -> c_int
type CuModuleUnload = unsafe extern "C" func(Handle) -> c_int
type CuModuleGetFunction = unsafe extern "C" func(*mut Handle, Handle, *const uint8) -> c_int
type CuFuncGetAttribute = unsafe extern "C" func(*mut c_int, c_int, Handle) -> c_int
type CuMemAlloc = unsafe extern "C" func(*mut DevPtr, uint) -> c_int
type CuMemFree = unsafe extern "C" func(DevPtr) -> c_int
type CuMemsetD8 = unsafe extern "C" func(DevPtr, uint8, uint) -> c_int
type CuMemsetD8Async = unsafe extern "C" func(DevPtr, uint8, uint, Handle) -> c_int
type CuMemcpyHtoD = unsafe extern "C" func(DevPtr, *const c_void, uint) -> c_int
type CuMemcpyHtoDAsync = unsafe extern "C" func(DevPtr, *const c_void, uint, Handle) -> c_int
type CuMemcpyDtoH = unsafe extern "C" func(*mut c_void, DevPtr, uint) -> c_int
type CuMemcpyDtoHAsync = unsafe extern "C" func(*mut c_void, DevPtr, uint, Handle) -> c_int
type CuMemcpyDtoD = unsafe extern "C" func(DevPtr, DevPtr, uint) -> c_int
type CuMemcpyDtoDAsync = unsafe extern "C" func(DevPtr, DevPtr, uint, Handle) -> c_int
type CuMemHostAlloc = unsafe extern "C" func(*mut *mut c_void, uint, uint32) -> c_int
type CuMemHostGetDevicePointer = unsafe extern "C" func(*mut DevPtr, *mut c_void, uint32) -> c_int
type CuLaunchKernel = unsafe extern "C" func(Handle, uint32, uint32, uint32, uint32, uint32, uint32, uint32, Handle, *mut *mut c_void, *mut *mut c_void) -> c_int
type CuStreamCreate = unsafe extern "C" func(*mut Handle, uint32) -> c_int
type CuStreamDestroy = unsafe extern "C" func(Handle) -> c_int
type CuStreamSynchronize = unsafe extern "C" func(Handle) -> c_int
type CuStreamWaitEvent = unsafe extern "C" func(Handle, Handle, uint32) -> c_int
type CuEventCreate = unsafe extern "C" func(*mut Handle, uint32) -> c_int
type CuEventDestroy = unsafe extern "C" func(Handle) -> c_int
type CuEventRecord = unsafe extern "C" func(Handle, Handle) -> c_int
type CuEventSynchronize = unsafe extern "C" func(Handle) -> c_int
type CuEventQuery = unsafe extern "C" func(Handle) -> c_int
type CuEventElapsedTime = unsafe extern "C" func(*mut float32, Handle, Handle) -> c_int
type CuStreamBeginCapture = unsafe extern "C" func(Handle, c_int) -> c_int
type CuStreamEndCapture = unsafe extern "C" func(Handle, *mut Handle) -> c_int
type CuGraphInstantiateWithFlags = unsafe extern "C" func(*mut Handle, Handle, uint64) -> c_int
type CuGraphLaunch = unsafe extern "C" func(Handle, Handle) -> c_int
type CuGraphExecDestroy = unsafe extern "C" func(Handle) -> c_int
type CuGraphDestroy = unsafe extern "C" func(Handle) -> c_int

const CU_STREAM_CAPTURE_MODE_RELAXED: c_int = 2

struct CapturedGraph {
    id: uint64
    exec: Handle
    errDev: DevPtr
    keepBufs: Vec<uint64>
}

unsafe implement Send for CapturedGraph {}
unsafe implement Sync for CapturedGraph {}

static CAPTURED_GRAPHS: OnceLock<Mutex<Vec<CapturedGraph>>> = OnceLock.new()

func capturedGraphs() -> &static Mutex<Vec<CapturedGraph>> {
    CAPTURED_GRAPHS.getOrInit(func() -> Mutex<Vec<CapturedGraph>> { Mutex.new(Vec.new()) })
}

/// Reusable CUDA handles and mapped pinned host slots, guarded by a dedicated
/// lightweight mutex so `cudaFinish` can recycle without contending on `CUDA`.
struct CudaPools {
    errFree: Vec<uint>
    stageFree: Vec<uint>
    eventFree: Vec<Handle>
    /// Buffers freed while a graph was being captured: freed with the graph.
    captureFrees: Vec<uint64>
}

unsafe implement Send for CudaPools {}
unsafe implement Sync for CudaPools {}

/// Lock-free CUDA function pointers and mapped-pool base addresses for waiting
/// and finishing launches off the main `CUDA` mutex.
struct CudaWaitFns {
    context: Handle
    setCurrent: CuCtxSetCurrent
    eventSync: CuEventSynchronize
    eventQuery: CuEventQuery
    eventDestroy: CuEventDestroy
    eventElapsed: CuEventElapsedTime
    memcpyDtoH: CuMemcpyDtoH
    memFree: CuMemFree
    errHostBase: *mut uint8
    errDevBase: DevPtr
    stageHostBase: *mut uint8
    stageDevBase: DevPtr
    pools: Mutex<CudaPools>
}

unsafe implement Send for CudaWaitFns {}
unsafe implement Sync for CudaWaitFns {}

static CUDA_WAIT: OnceLock<CudaWaitFns> = OnceLock.new()

/// The thread capturing a graph, or 0. Written under `cudaState`'s lock.
static var CAPTURE_TID: uint64 = 0

/// The context this thread last made current, so `makeCurrent` can skip
/// `cuCtxSetCurrent`: it costs microseconds on WSL2, and every launch, poll
/// and finish needs the context.
@threadLocal
static var CUDA_CURRENT: uint64 = 0

func makeCurrent(set: CuCtxSetCurrent, ctx: Handle) -> c_int {
    unsafe {
        if CUDA_CURRENT == ctx as uint64 {
            return SUCCESS
        }
        let code = set(ctx)
        if code == SUCCESS {
            CUDA_CURRENT = ctx as uint64
        }
        code
    }
}

struct Cuda {
    deviceCount: c_int
    deviceGet: CuDeviceGet
    deviceGetName: CuDeviceGetName
    deviceTotalMem: CuDeviceTotalMem
    deviceGetAttr: CuDeviceGetAttribute
    setCurrent: CuCtxSetCurrent
    synchronize: CuCtxSynchronize
    moduleLoadData: CuModuleLoadData
    moduleUnload: CuModuleUnload
    moduleGetFunction: CuModuleGetFunction
    funcGetAttribute: CuFuncGetAttribute
    memAlloc: CuMemAlloc
    memFree: CuMemFree
    memsetD8: CuMemsetD8
    memsetD8Async: CuMemsetD8Async
    memcpyHtoD: CuMemcpyHtoD
    memcpyHtoDAsync: CuMemcpyHtoDAsync
    memcpyDtoH: CuMemcpyDtoH
    memcpyDtoHAsync: CuMemcpyDtoHAsync
    memcpyDtoD: CuMemcpyDtoD
    memcpyDtoDAsync: CuMemcpyDtoDAsync
    launchKernel: CuLaunchKernel
    streamCreate: CuStreamCreate
    streamDestroy: CuStreamDestroy
    streamSync: CuStreamSynchronize
    streamWaitEvent: CuStreamWaitEvent
    eventCreate: CuEventCreate
    eventDestroy: CuEventDestroy
    eventRecord: CuEventRecord
    eventSync: CuEventSynchronize
    eventQuery: CuEventQuery
    eventElapsed: CuEventElapsedTime
    streamBeginCapture: CuStreamBeginCapture
    streamEndCapture: CuStreamEndCapture
    graphInstantiateWithFlags: CuGraphInstantiateWithFlags
    graphLaunch: CuGraphLaunch
    graphExecDestroy: CuGraphExecDestroy
    graphDestroy: CuGraphDestroy
    context: Handle
    defaultStream: Handle
    captureStream: Handle
    bounceHost: *mut uint8
    /// Every loaded module, by the address of its PTX: a program's kernels
    /// may come in more than one, and loading one JIT-compiles it.
    modules: Vec<(*const uint8, Handle)>
    stopped: bool
    capturing: bool
    captureTid: uint64
    captureErrDev: DevPtr
    captureKeepBufs: Vec<uint64>
    functions: Vec<(*const uint8, &static string, Handle, uint)>
}

unsafe implement Send for Cuda {}
unsafe implement Sync for Cuda {}

static CUDA: OnceLock<Mutex<Option<Cuda>>> = OnceLock.new()

@cfg(target_os = "linux")
func cudaState() -> &static Mutex<Option<Cuda>> {
    CUDA.getOrInit(func() -> Mutex<Option<Cuda>> { Mutex.new(unsafe { Cuda.open() }) })
}

func check(code: c_int, what: &static string) -> error<Error> {
    if code == ERR_OUT_OF_MEMORY { return Error.OutOfMemory }
    if code != SUCCESS { return Error.Driver(what) }
}

@cfg(target_os = "linux")
implement Cuda {
    unsafe func open() -> Option<Cuda> {
        unsafe {
            let lib = dlopenLinux("libcuda.so.1\0".asPtr(), RTLD_NOW_LINUX)
            if lib == nullMut<c_void>() {
                return None
            }
            let names = [
                "cuInit\0", "cuDeviceGetCount\0", "cuDeviceGet\0", "cuDeviceGetName\0",
                "cuDeviceTotalMem_v2\0", "cuDeviceGetAttribute\0", "cuDevicePrimaryCtxRetain\0",
                "cuCtxSetCurrent\0", "cuCtxSynchronize\0", "cuModuleLoadData\0",
                "cuModuleUnload\0", "cuModuleGetFunction\0", "cuFuncGetAttribute\0",
                "cuMemAlloc_v2\0", "cuMemFree_v2\0", "cuMemsetD8_v2\0",
                "cuMemcpyHtoD_v2\0", "cuMemcpyDtoH_v2\0", "cuMemcpyDtoD_v2\0",
                "cuLaunchKernel\0", "cuStreamCreate\0", "cuStreamDestroy_v2\0",
                "cuStreamSynchronize\0", "cuStreamWaitEvent\0", "cuEventCreate\0",
                "cuEventDestroy_v2\0", "cuEventRecord\0", "cuEventSynchronize\0",
                "cuEventQuery\0", "cuEventElapsedTime\0",
                "cuMemsetD8Async\0", "cuMemcpyHtoDAsync_v2\0", "cuMemcpyDtoHAsync_v2\0",
                "cuMemcpyDtoDAsync_v2\0", "cuMemHostAlloc\0", "cuMemHostGetDevicePointer_v2\0",
                "cuStreamBeginCapture_v2\0", "cuStreamEndCapture\0", "cuGraphInstantiateWithFlags\0",
                "cuGraphLaunch\0", "cuGraphExecDestroy\0", "cuGraphDestroy\0",
            ]
            var f: Vec<Handle> = Vec.new()
            for name in names.iter() {
                let p = dlsymLinux(lib, name.asPtr())
                if p == nullMut<c_void>() {
                    return None
                }
                f.push(p)
            }
            if transmute<Handle, CuInit>(f[0])(0) != SUCCESS {
                return None
            }
            var count: c_int = 0
            if transmute<Handle, CuDeviceGetCount>(f[1])(&mut count) != SUCCESS || count <= 0 {
                return None
            }
            var device: c_int = 0
            if transmute<Handle, CuDeviceGet>(f[2])(&mut device, 0) != SUCCESS {
                return None
            }
            var context: Handle = nullMut<c_void>()
            if transmute<Handle, CuPrimaryCtxRetain>(f[6])(&mut context, device) != SUCCESS {
                return None
            }
            let setCurrent = transmute<Handle, CuCtxSetCurrent>(f[7])
            let _ = setCurrent(context)
            let memFree = transmute<Handle, CuMemFree>(f[14])
            let memcpyDtoH = transmute<Handle, CuMemcpyDtoH>(f[17])
            let streamCreate = transmute<Handle, CuStreamCreate>(f[20])
            let eventDestroy = transmute<Handle, CuEventDestroy>(f[25])
            let eventSync = transmute<Handle, CuEventSynchronize>(f[27])
            let eventQuery = transmute<Handle, CuEventQuery>(f[28])
            let eventElapsed = transmute<Handle, CuEventElapsedTime>(f[29])
            let memHostAlloc = transmute<Handle, CuMemHostAlloc>(f[34])
            let memHostGetDevPtr = transmute<Handle, CuMemHostGetDevicePointer>(f[35])

            // Create a dedicated non-blocking default stream and isolated capture stream.
            var defaultStream: Handle = nullMut<c_void>()
            if streamCreate(&mut defaultStream, CU_STREAM_NON_BLOCKING) != SUCCESS {
                defaultStream = nullMut<c_void>()
            }
            var captureStream: Handle = nullMut<c_void>()
            if streamCreate(&mut captureStream, CU_STREAM_NON_BLOCKING) != SUCCESS {
                captureStream = defaultStream
            }

            // Allocate mapped pinned pools for per-launch error records and small read-only params.
            var errHostRaw: *mut c_void = nullMut<c_void>()
            var errDevBase: DevPtr = 0
            var errFree: Vec<uint> = Vec.new()
            if memHostAlloc(&mut errHostRaw, ERR_POOL_BYTES, CU_MEMHOSTALLOC_PORTABLE | CU_MEMHOSTALLOC_DEVICEMAP) == SUCCESS {
                if memHostGetDevPtr(&mut errDevBase, errHostRaw, 0) == SUCCESS && errDevBase != 0 {
                    writeBytes(errHostRaw as *mut uint8, 0, ERR_POOL_BYTES)
                    errFree = Vec.withCapacity(ERR_POOL_SLOTS)
                    var si: uint = 0
                    while si < ERR_POOL_SLOTS {
                        errFree.push(si)
                        si += 1
                    }
                } else {
                    errHostRaw = nullMut<c_void>()
                    errDevBase = 0
                }
            }

            var stageHostRaw: *mut c_void = nullMut<c_void>()
            var stageDevBase: DevPtr = 0
            var stageFree: Vec<uint> = Vec.new()
            if memHostAlloc(&mut stageHostRaw, STAGE_POOL_BYTES, CU_MEMHOSTALLOC_PORTABLE | CU_MEMHOSTALLOC_DEVICEMAP) == SUCCESS {
                if memHostGetDevPtr(&mut stageDevBase, stageHostRaw, 0) == SUCCESS && stageDevBase != 0 {
                    stageFree = Vec.withCapacity(STAGE_POOL_SLOTS)
                    var si: uint = 0
                    while si < STAGE_POOL_SLOTS {
                        stageFree.push(si)
                        si += 1
                    }
                } else {
                    stageHostRaw = nullMut<c_void>()
                    stageDevBase = 0
                }
            }

            var bounceRaw: *mut c_void = nullMut<c_void>()
            if memHostAlloc(&mut bounceRaw, BOUNCE_BYTES, CU_MEMHOSTALLOC_PORTABLE) != SUCCESS {
                bounceRaw = nullMut<c_void>()
            }

            let _ = CUDA_WAIT.getOrInit(func() -> CudaWaitFns {
                CudaWaitFns {
                    context: context,
                    setCurrent: setCurrent,
                    eventSync: eventSync,
                    eventQuery: eventQuery,
                    eventDestroy: eventDestroy,
                    eventElapsed: eventElapsed,
                    memcpyDtoH: memcpyDtoH,
                    memFree: memFree,
                    errHostBase: errHostRaw as *mut uint8,
                    errDevBase: errDevBase,
                    stageHostBase: stageHostRaw as *mut uint8,
                    stageDevBase: stageDevBase,
                    pools: Mutex.new(CudaPools {
                        errFree: errFree,
                        stageFree: stageFree,
                        eventFree: Vec.withCapacity(128),
                        captureFrees: Vec.new(),
                    }),
                }
            })
            Some(Cuda {
                deviceCount: count,
                deviceGet: transmute<Handle, CuDeviceGet>(f[2]),
                deviceGetName: transmute<Handle, CuDeviceGetName>(f[3]),
                deviceTotalMem: transmute<Handle, CuDeviceTotalMem>(f[4]),
                deviceGetAttr: transmute<Handle, CuDeviceGetAttribute>(f[5]),
                setCurrent: setCurrent,
                synchronize: transmute<Handle, CuCtxSynchronize>(f[8]),
                moduleLoadData: transmute<Handle, CuModuleLoadData>(f[9]),
                moduleUnload: transmute<Handle, CuModuleUnload>(f[10]),
                moduleGetFunction: transmute<Handle, CuModuleGetFunction>(f[11]),
                funcGetAttribute: transmute<Handle, CuFuncGetAttribute>(f[12]),
                memAlloc: transmute<Handle, CuMemAlloc>(f[13]),
                memFree: memFree,
                memsetD8: transmute<Handle, CuMemsetD8>(f[15]),
                memsetD8Async: transmute<Handle, CuMemsetD8Async>(f[30]),
                memcpyHtoD: transmute<Handle, CuMemcpyHtoD>(f[16]),
                memcpyHtoDAsync: transmute<Handle, CuMemcpyHtoDAsync>(f[31]),
                memcpyDtoH: memcpyDtoH,
                memcpyDtoHAsync: transmute<Handle, CuMemcpyDtoHAsync>(f[32]),
                memcpyDtoD: transmute<Handle, CuMemcpyDtoD>(f[18]),
                memcpyDtoDAsync: transmute<Handle, CuMemcpyDtoDAsync>(f[33]),
                launchKernel: transmute<Handle, CuLaunchKernel>(f[19]),
                streamCreate: streamCreate,
                streamDestroy: transmute<Handle, CuStreamDestroy>(f[21]),
                streamSync: transmute<Handle, CuStreamSynchronize>(f[22]),
                streamWaitEvent: transmute<Handle, CuStreamWaitEvent>(f[23]),
                eventCreate: transmute<Handle, CuEventCreate>(f[24]),
                eventDestroy: eventDestroy,
                eventRecord: transmute<Handle, CuEventRecord>(f[26]),
                eventSync: eventSync,
                eventQuery: eventQuery,
                eventElapsed: eventElapsed,
                streamBeginCapture: transmute<Handle, CuStreamBeginCapture>(f[36]),
                streamEndCapture: transmute<Handle, CuStreamEndCapture>(f[37]),
                graphInstantiateWithFlags: transmute<Handle, CuGraphInstantiateWithFlags>(f[38]),
                graphLaunch: transmute<Handle, CuGraphLaunch>(f[39]),
                graphExecDestroy: transmute<Handle, CuGraphExecDestroy>(f[40]),
                graphDestroy: transmute<Handle, CuGraphDestroy>(f[41]),
                context: context,
                defaultStream: defaultStream,
                captureStream: captureStream,
                bounceHost: bounceRaw as *mut uint8,
                stopped: false,
                capturing: false,
                captureTid: 0,
                captureErrDev: 0,
                captureKeepBufs: Vec.new(),
                modules: Vec.new(),
                functions: Vec.new(),
            })
        }
    }

    unsafe func deviceDesc(&self, idx: c_int) -> (DeviceDesc, error<Error>) {
        unsafe {
            var dev: c_int = 0
            check((self.deviceGet)(&mut dev, idx), "getting CUDA device (cuDeviceGet)")?
            var buf: [uint8; 256] = [0; 256]
            check((self.deviceGetName)(buf.asMutPtr(), 256, dev), "reading CUDA device name")?
            let name = String.from(CStr.fromPtr(buf.asPtr()).toStr().unwrapOr("NVIDIA GPU"))
            var mem: uint64 = 0
            let _ = (self.deviceTotalMem)(&mut mem, dev)
            var maxThreads: c_int = 1024
            var maxShared: c_int = 49152
            var warp: c_int = 32
            var major: c_int = 7
            var integrated: c_int = 0
            let _ = (self.deviceGetAttr)(&mut maxThreads, ATTR_MAX_THREADS_PER_BLOCK, dev)
            let _ = (self.deviceGetAttr)(&mut maxShared, ATTR_MAX_SHARED_MEMORY_PER_BLOCK, dev)
            let _ = (self.deviceGetAttr)(&mut warp, ATTR_WARP_SIZE, dev)
            let _ = (self.deviceGetAttr)(&mut major, ATTR_COMPUTE_CAPABILITY_MAJOR, dev)
            let _ = (self.deviceGetAttr)(&mut integrated, ATTR_INTEGRATED, dev)
            DeviceDesc {
                index: idx as uint,
                name: name,
                backend: BACKEND_CUDA,
                memory: mem,
                maxGroupSize: maxThreads as uint,
                maxGroupMemory: maxShared as uint,
                subgroupSize: warp as uint,
                supportsFloat64: true,
                supportsFloat16: true,
                supportsBfloat16: major >= 8,
                unifiedMemory: integrated != 0,
            }
        }
    }

    unsafe func module(&mut self, ptx: &[uint8]) -> (Handle, error<Error>) {
        unsafe {
            for (from, m) in self.modules.iter() {
                if *from == ptx.asPtr() {
                    return *m
                }
            }
            if ptx.isEmpty() {
                return (nil, Error.Unsupported("the program has no kernels built for CUDA"))
            }
            var m: Handle = nullMut<c_void>()
            check((self.moduleLoadData)(&mut m, ptx.asPtr() as *const c_void), "loading the kernels (cuModuleLoadData)")?
            self.modules.push((ptx.asPtr(), m))
            m
        }
    }

    unsafe func function(&mut self, kernel: &KernelInfo) -> (Handle, uint, error<Error>) {
        unsafe {
            let from = kernel.cuda.asPtr()
            for (src, name, f, most) in self.functions.iter() {
                if *src == from && (*name).asPtr() == kernel.name.asPtr() {
                    return (*f, *most)
                }
            }
            let m = self.module(kernel.cuda)?
            for (src, name, f, most) in self.functions.iter() {
                if *src == from && *name == kernel.name {
                    return (*f, *most)
                }
            }
            var cname: Vec<uint8> = Vec.new()
            cname.extendFromSlice(kernel.name.asBytes())
            cname.push(0)
            var f: Handle = nullMut<c_void>()
            check((self.moduleGetFunction)(&mut f, m, cname.asPtr()), "finding the kernel in the module (cuModuleGetFunction)")?
            var most: c_int = 0
            check((self.funcGetAttribute)(&mut most, MAX_THREADS_PER_BLOCK, f), "reading the kernel's block size (cuFuncGetAttribute)")?
            self.functions.push((from, kernel.name, f, most as uint))
            (f, most as uint)
        }
    }

    unsafe func allocUpload(&self, data: *const uint8, size: uint) -> (DevPtr, error<Error>) {
        unsafe {
            var d: DevPtr = 0
            let n = if size == 0 { 1 } else { size }
            check((self.memAlloc)(&mut d, n), "allocating device memory (cuMemAlloc)")?
            if data == null<uint8>() {
                if let Err(e) = check((self.memsetD8Async)(d, 0, n, self.defaultStream), "zeroing device memory (cuMemsetD8Async)") {
                    let _ = (self.memFree)(d)
                    return (nil, e)
                }
            } else if size > 0 {
                if let Err(e) = check((self.memcpyHtoDAsync)(d, data as *const c_void, size, self.defaultStream), "copying to the GPU (cuMemcpyHtoDAsync)") {
                    let _ = (self.memFree)(d)
                    return (nil, e)
                }
            }
            d
        }
    }

    unsafe func allocSmallStage(&self, data: *const uint8, size: uint) -> Option<DevPtr> {
        if size > STAGE_SLOT_STRIDE {
            return None
        }
        let Some(fns) = CUDA_WAIT.get() else { return None }
        if fns.stageDevBase == 0 || fns.stageHostBase == nullMut<uint8>() {
            return None
        }
        let slot = fns.pools.lock().stageFree.pop()
        match slot {
            Some(s) => unsafe {
                let off = s * STAGE_SLOT_STRIDE
                if size > 0 && data != null<uint8>() {
                    copyNonoverlapping(data, fns.stageHostBase.add(off), size)
                }
                Some(fns.stageDevBase + (off as uint64))
            }
            None => None
        }
    }

    unsafe func allocErrSlot(&self) -> Option<DevPtr> {
        let Some(fns) = CUDA_WAIT.get() else { return None }
        if fns.errDevBase == 0 || fns.errHostBase == nullMut<uint8>() {
            return None
        }
        let slot = fns.pools.lock().errFree.pop()
        match slot {
            Some(s) => unsafe {
                let off = s * ERR_SLOT_STRIDE
                writeBytes(fns.errHostBase.add(off), 0, 20)
                Some(fns.errDevBase + (off as uint64))
            }
            None => None
        }
    }

    unsafe func takeEvent(&self) -> (Handle, error<Error>) {
        if let Some(fns) = CUDA_WAIT.get() {
            if let Some(ev) = fns.pools.lock().eventFree.pop() {
                return ev
            }
        }
        unsafe {
            var ev: Handle = nullMut<c_void>()
            check((self.eventCreate)(&mut ev, CU_EVENT_DISABLE_TIMING), "creating completion event (cuEventCreate)")?
            ev
        }
    }

    unsafe func enqueue(
        &mut self,
        kernel: &KernelInfo,
        queueHandle: uint64,
        grid: &Grid,
        ps: &Vec<Param>,
    ) -> (Handle, DevPtr, Vec<(uint64, uint64, uint)>, Vec<uint64>, Vec<uint64>, error<Error>) {
        unsafe {
            if self.stopped {
                return (nil, nil, nil, nil, nil, Error.Driver("an earlier kernel failed, and CUDA can't use the GPU again in this process"))
            }
            check(makeCurrent(self.setCurrent, self.context), "making the GPU's context current (cuCtxSetCurrent)")?
            let (f, most) = self.function(kernel)?

            var staging: Vec<(uint, DevPtr)> = Vec.new()
            var copyBack: Vec<(uint64, uint64, uint)> = Vec.new()
            var tempBufs: Vec<uint64> = Vec.new()
            var bufferIds: Vec<uint64> = Vec.new()
            var failed: Option<Error> = None

            for (i, p) in ps.iter().enumerate() {
                if p.isDeviceBuffer {
                    if p.bufferId != 0 {
                        bufferIds.push(p.bufferId)
                    }
                    continue
                }
                if p.kind == SLICE || p.kind == MUT_SLICE || p.kind == REF || p.kind == MUT_REF || p.kind == INDIRECT {
                    let isReadOnly = p.kind == SLICE || p.kind == REF || p.kind == INDIRECT
                    if isReadOnly {
                        if let Some(d) = self.allocSmallStage(p.data as *const uint8, p.size) {
                            staging.push((i, d))
                            tempBufs.push(d)
                            continue
                        }
                    }
                    match self.allocUpload(p.data as *const uint8, p.size) {
                        Ok(d) => {
                            staging.push((i, d))
                            tempBufs.push(d)
                            if (p.kind == MUT_SLICE || p.kind == MUT_REF) && p.size > 0 {
                                copyBack.push((p.data, d, p.size))
                            }
                        }
                        Err(e) => {
                            failed = Some(e)
                            break
                        }
                    }
                }
            }

            let inCapture = self.capturing && self.captureTid == pthread_self()
            var errDev: DevPtr = 0
            if failed.isNone() {
                if inCapture && self.captureErrDev != 0 {
                    errDev = self.captureErrDev
                } else if let Some(d) = self.allocErrSlot() {
                    errDev = d
                    tempBufs.push(d)
                } else {
                    let errInit: [uint32; 5] = [0, 0, 0, 0, 0]
                    match self.allocUpload(&errInit as *const [uint32; 5] as *const uint8, 20) {
                        Ok(d) => {
                            errDev = d
                            tempBufs.push(d)
                        }
                        Err(e) => failed = Some(e)
                    }
                }
            }
            if let Some(e) = failed {
                cudaReleaseTempBufs(&tempBufs)
                return (nil, nil, nil, nil, nil, e)
            }

            var words: Vec<uint64> = Vec.new()
            var nextStage: uint = 0
            for p in ps.iter() {
                if p.kind == SLICE || p.kind == MUT_SLICE {
                    let addr = if p.isDeviceBuffer {
                        p.data + (p.offset as uint64)
                    } else {
                        let (_, d) = staging[nextStage]
                        nextStage += 1
                        d
                    }
                    words.push(addr)
                    words.push(p.len as uint64)
                } else if p.kind == REF || p.kind == MUT_REF || p.kind == INDIRECT {
                    let addr = if p.isDeviceBuffer {
                        p.data + (p.offset as uint64)
                    } else {
                        let (_, d) = staging[nextStage]
                        nextStage += 1
                        d
                    }
                    words.push(addr)
                }
            }
            words.push(errDev)

            var values: Vec<*mut c_void> = Vec.new()
            var w: uint = 0
            for p in ps.iter() {
                if p.kind == NOTHING {
                    continue
                }
                if p.kind == BYTES {
                    values.push(p.data as *mut c_void)
                    continue
                }
                values.push(words.asMutPtr().add(w) as *mut c_void)
                w += 1
                if p.kind == SLICE || p.kind == MUT_SLICE {
                    values.push(words.asMutPtr().add(w) as *mut c_void)
                    w += 1
                }
            }
            values.push(words.asMutPtr().add(w) as *mut c_void)

            var gx: uint = 1
            var gy: uint = 1
            var gz: uint = 1
            var bx: uint = 1
            var by: uint = 1
            var bz: uint = 1
            if grid.explicitGroups {
                let perGroup = grid.groupSize.x * grid.groupSize.y * grid.groupSize.z
                if perGroup > most {
                    cudaReleaseTempBufs(&tempBufs)
                    return (nil, nil, nil, nil, nil, Error.Unsupported("the grid's group size is larger than this GPU runs the kernel with"))
                }
                gx = grid.groups.x
                gy = grid.groups.y
                gz = grid.groups.z
                bx = grid.groupSize.x
                by = grid.groupSize.y
                bz = grid.groupSize.z
            } else {
                let g = match chooseGroupSize(grid.threads, kernel.groupSize, most) {
                    Ok(sz) => sz
                    Err(e) => {
                        cudaReleaseTempBufs(&tempBufs)
                        return (nil, nil, nil, nil, nil, e)
                    }
                }
                bx = g.x
                by = g.y
                bz = g.z
                gx = (grid.threads.x + bx - 1) / bx
                gy = (grid.threads.y + by - 1) / by
                gz = (grid.threads.z + bz - 1) / bz
            }
            if gx > 2147483647 || gy > 65535 || gz > 65535 {
                cudaReleaseTempBufs(&tempBufs)
                return (nil, nil, nil, nil, nil, Error.Unsupported("more blocks than CUDA can launch"))
            }

            let stream = if inCapture {
                self.captureStream
            } else if queueHandle == 0 {
                self.defaultStream
            } else {
                queueHandle as Handle
            }
            if let Err(e) = check(
                (self.launchKernel)(f, gx as uint32, gy as uint32, gz as uint32, bx as uint32, by as uint32, bz as uint32, 0, stream, values.asMutPtr(), nullMut<*mut c_void>()),
                "launching the kernel (cuLaunchKernel)",
            ) {
                cudaReleaseTempBufs(&tempBufs)
                return (nil, nil, nil, nil, nil, e)
            }
            if inCapture {
                for d in tempBufs.iter() {
                    self.captureKeepBufs.push(*d)
                }
                return (nullMut<c_void>(), errDev, copyBack, Vec.new(), Vec.new())
            }
            let ev = match self.takeEvent() {
                Ok(e) => e
                Err(e) => {
                    cudaReleaseTempBufs(&tempBufs)
                    return (nil, nil, nil, nil, nil, e)
                }
            }
            if let Err(e) = check((self.eventRecord)(ev, stream), "recording completion event (cuEventRecord)") {
                cudaRecycleEvent(ev)
                cudaReleaseTempBufs(&tempBufs)
                return (nil, nil, nil, nil, nil, e)
            }
            (ev, errDev, copyBack, tempBufs, bufferIds)
        }
    }
}

@cfg(target_os = "linux")
func cudaWaitToken(_deviceIndex: uint, token: uint64) {
    if token == 0 { return }
    if let Some(fns) = CUDA_WAIT.get() {
        unsafe {
            let _ = makeCurrent(fns.setCurrent, fns.context)
            let _ = (fns.eventSync)(token as Handle)
        }
    }
}

@cfg(target_os = "linux")
func cudaPollToken(_deviceIndex: uint, token: uint64) -> bool {
    if token == 0 { return true }
    if let Some(fns) = CUDA_WAIT.get() {
        unsafe {
            let _ = makeCurrent(fns.setCurrent, fns.context)
            let code = (fns.eventQuery)(token as Handle)
            return code != ERR_NOT_READY
        }
    }
    true
}

@cfg(target_os = "linux")
func cudaRecycleEvent(ev: Handle) {
    if ev == nullMut<c_void>() { return }
    let Some(fns) = CUDA_WAIT.get() else { return }
    var destroy = false
    {
        var p = fns.pools.lock()
        if p.eventFree.len() < 2048 {
            p.eventFree.push(ev)
        } else {
            destroy = true
        }
    }
    if destroy {
        unsafe { let _ = (fns.eventDestroy)(ev) }
    }
}

@cfg(target_os = "linux")
func cudaReleaseTempBufs(tempBufs: &Vec<uint64>) {
    if tempBufs.isEmpty() { return }
    let Some(fns) = CUDA_WAIT.get() else { return }
    let errEnd = fns.errDevBase + (ERR_POOL_BYTES as uint64)
    let stageEnd = fns.stageDevBase + (STAGE_POOL_BYTES as uint64)
    var toFree: Vec<uint64> = Vec.new()
    {
        var p = fns.pools.lock()
        for d in tempBufs.iter() {
            let addr = *d
            if fns.errDevBase != 0 && addr >= fns.errDevBase && addr < errEnd {
                p.errFree.push(((addr - fns.errDevBase) / (ERR_SLOT_STRIDE as uint64)) as uint)
            } else if fns.stageDevBase != 0 && addr >= fns.stageDevBase && addr < stageEnd {
                p.stageFree.push(((addr - fns.stageDevBase) / (STAGE_SLOT_STRIDE as uint64)) as uint)
            } else {
                toFree.push(addr)
            }
        }
    }
    for d in toFree.iter() {
        unsafe { let _ = (fns.memFree)(*d) }
    }
}

@cfg(target_os = "linux")
func cudaFinish(entry: &PendingLaunch, copyBack: bool) -> error<Error> {
    let Some(fns) = CUDA_WAIT.get() else { return Error.NoDevice }
    unsafe {
        let _ = makeCurrent(fns.setCurrent, fns.context)
        let ev = entry.token as Handle
        var syncCode = (fns.eventQuery)(ev)
        if syncCode == ERR_NOT_READY {
            syncCode = (fns.eventSync)(ev)
        }
        cudaRecycleEvent(ev)
        var res: Result<()> = Ok(())
        if syncCode != SUCCESS {
            res = Err(Error.Failed)
        } else {
            let errEnd = fns.errDevBase + (ERR_POOL_BYTES as uint64)
            var rec: [uint32; 5] = [0, 0, 0, 0, 0]
            if fns.errDevBase != 0 && entry.errBuf >= fns.errDevBase && entry.errBuf < errEnd {
                let off = (entry.errBuf - fns.errDevBase) as uint
                let hp = fns.errHostBase.add(off) as *const uint32
                if *hp != 0 {
                    rec[0] = *hp
                    rec[1] = *hp.add(1)
                    rec[2] = *hp.add(2)
                    rec[3] = *hp.add(3)
                    rec[4] = *hp.add(4)
                    res = Err(decodePanic(&entry.kernel, &rec))
                }
            } else if let Err(e) = check((fns.memcpyDtoH)(&mut rec as *mut [uint32; 5] as *mut c_void, entry.errBuf, 20), "reading the kernel's error record (cuMemcpyDtoH)") {
                res = Err(e)
            } else if rec[0] != 0 {
                res = Err(decodePanic(&entry.kernel, &rec))
            }
        }
        if copyBack && res.isOk() {
            for (dst, dptr, size) in entry.copyBack.iter() {
                if let Err(e) = check((fns.memcpyDtoH)(*dst as *mut c_void, *dptr, *size), "copying from the GPU (cuMemcpyDtoH)") {
                    res = Err(e)
                    break
                }
            }
        }
        cudaReleaseTempBufs(&entry.tempBufs)
        if let Err(Error.Failed) = &res {
            let lock = cudaState()
            var g = lock.lock()
            if let Some(c) = &mut *g {
                c.stopped = true
            }
        }
        res?
    }
}

@cfg(target_os = "linux")
func cudaSubmit(kernel: &KernelInfo, queueHandle: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> (Arc<PendingLaunch>, error<Error>) {
    let lock = cudaState()
    var guard = lock.lock()
    match &mut *guard {
        Some(c) => unsafe {
            let ps = resolveParams(kernel, args, argCount)
            let (ev, errDev, copyBack, tempBufs, bufferIds) = c.enqueue(kernel, queueHandle, grid, &ps)?
            Arc.new(PendingLaunch {
                id: freshId(),
                token: ev as uint64,
                deviceIndex: 0,
                kernel: KernelInfo {
                    name: kernel.name,
                    params: kernel.params,
                    groupSize: kernel.groupSize,
                    metal: kernel.metal,
                    cuda: kernel.cuda,
                    hip: kernel.hip,
                    hipFamilies: kernel.hipFamilies,
                    panics: kernel.panics,
                    cpuEntry: kernel.cpuEntry,
                    cpuFrameSize: kernel.cpuFrameSize,
                    cpuGroupBytes: kernel.cpuGroupBytes,
                },
                copyBack: copyBack,
                tempBufs: tempBufs,
                errBuf: errDev,
                bufferIds: bufferIds,
                state: Mutex.new(PendingState { gpuDone: false, waiterQueued: false, waker: None }),
                cond: Condition.new(),
            })
        }
        None => return (nil, Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaLaunch(kernel: &KernelInfo, queueHandle: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> error<Error> {
    if gridIsEmpty(grid) {
        return
    }
    let entry = cudaSubmit(kernel, queueHandle, grid, args, argCount)?
    cudaWaitToken(0, entry.token)
    cudaFinish(&entry, true)?
}

@cfg(target_os = "linux")
func cudaDevices() -> Vec<DeviceDesc> {
    let lock = cudaState()
    let guard = lock.lock()
    var out: Vec<DeviceDesc> = Vec.new()
    if let Some(c) = &*guard {
        var i: c_int = 0
        while i < c.deviceCount {
            if let Ok(d) = unsafe { c.deviceDesc(i) } {
                out.push(d)
            }
            i += 1
        }
    }
    out
}

@cfg(target_os = "linux")
func cudaDefaultDevice() -> (DeviceDesc, error<Error>) {
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe { c.deviceDesc(0)? }
        None => return (nil, Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaDefaultQueueHandle(_deviceIndex: uint) -> uint64 { 0 }

@cfg(target_os = "linux")
func cudaCreateQueue(_deviceIndex: uint) -> (uint64, error<Error>) {
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check(makeCurrent(c.setCurrent, c.context), "making CUDA context current")?
            var stream: Handle = nullMut<c_void>()
            check((c.streamCreate)(&mut stream, 0), "creating CUDA stream (cuStreamCreate)")?
            stream as uint64
        }
        None => return (nil, Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaDestroyQueue(queueHandle: uint64) {
    if queueHandle == 0 { return }
    let lock = cudaState()
    let guard = lock.lock()
    if let Some(c) = &*guard {
        unsafe {
            let _ = makeCurrent(c.setCurrent, c.context)
            let _ = (c.streamDestroy)(queueHandle as Handle)
        }
    }
}

@cfg(target_os = "linux")
func cudaSyncQueue(queueHandle: uint64) -> error<Error> {
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check(makeCurrent(c.setCurrent, c.context), "making CUDA context current")?
            let stream = if queueHandle == 0 { c.defaultStream } else { queueHandle as Handle }
            check((c.streamSync)(stream), "synchronizing CUDA stream (cuStreamSynchronize)")?
        }
        None => return Error.NoDevice
    }
}

@cfg(target_os = "linux")
func cudaAllocBuffer(_deviceIndex: uint, byteLen: uint, initData: *const uint8) -> (uint64, uint64, error<Error>) {
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check(makeCurrent(c.setCurrent, c.context), "making CUDA context current")?
            let d = c.allocUpload(initData, byteLen)?
            (d, freshId())
        }
        None => return (nil, nil, Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaFreeBuffer(_deviceIndex: uint, handle: uint64) {
    if handle == 0 { return }
    if let Some(fns) = CUDA_WAIT.get() {
        // A graph being captured on this thread may read the buffer when it
        // runs (a launch while capturing finishes at once, so nothing holds
        // its inputs alive): free it with the graph instead.
        let tid = unsafe { CAPTURE_TID }
        if tid != 0 && tid == unsafe { pthread_self() } {
            fns.pools.lock().captureFrees.push(handle)
            return
        }
        unsafe {
            let _ = makeCurrent(fns.setCurrent, fns.context)
            let _ = (fns.memFree)(handle)
        }
    }
}

@cfg(target_os = "linux")
func cudaUploadBuffer(_deviceIndex: uint, handle: uint64, src: *const uint8, byteLen: uint) -> error<Error> {
    if byteLen == 0 { return }
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check(makeCurrent(c.setCurrent, c.context), "making CUDA context current")?
            check((c.memcpyHtoDAsync)(handle, src as *const c_void, byteLen, c.defaultStream), "uploading buffer to GPU (cuMemcpyHtoDAsync)")?
        }
        None => return Error.NoDevice
    }
}

@cfg(target_os = "linux")
func cudaDownloadBuffer(_deviceIndex: uint, handle: uint64, dst: *mut uint8, byteLen: uint) -> error<Error> {
    if byteLen == 0 { return }
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check(makeCurrent(c.setCurrent, c.context), "making CUDA context current")?
            check((c.memcpyDtoHAsync)(dst as *mut c_void, handle, byteLen, c.defaultStream), "downloading buffer from GPU (cuMemcpyDtoHAsync)")?
            check((c.streamSync)(c.defaultStream), "synchronizing CUDA stream after download")?
        }
        None => return Error.NoDevice
    }
}

@cfg(target_os = "linux")
func cudaCopyBuffer(_deviceIndex: uint, dstHandle: uint64, srcHandle: uint64, byteLen: uint) -> error<Error> {
    if byteLen == 0 { return }
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check(makeCurrent(c.setCurrent, c.context), "making CUDA context current")?
            check((c.memcpyDtoDAsync)(dstHandle, srcHandle, byteLen, c.defaultStream), "copying buffer on GPU (cuMemcpyDtoDAsync)")?
        }
        None => return Error.NoDevice
    }
}

@cfg(target_os = "linux")
func cudaRecordEvent(queueHandle: uint64) -> (uint64, error<Error>) {
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check(makeCurrent(c.setCurrent, c.context), "making CUDA context current")?
            var ev: Handle = nullMut<c_void>()
            check((c.eventCreate)(&mut ev, 0), "creating CUDA event (cuEventCreate)")?
            let stream = if queueHandle == 0 { c.defaultStream } else { queueHandle as Handle }
            if let Err(e) = check((c.eventRecord)(ev, stream), "recording CUDA event (cuEventRecord)") {
                let _ = (c.eventDestroy)(ev)
                return (nil, e)
            }
            ev as uint64
        }
        None => return (nil, Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaQueueWaitEvent(queueHandle: uint64, eventHandle: uint64) -> error<Error> {
    if eventHandle == 0 { return }
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check(makeCurrent(c.setCurrent, c.context), "making CUDA context current")?
            let stream = if queueHandle == 0 { c.defaultStream } else { queueHandle as Handle }
            check((c.streamWaitEvent)(stream, eventHandle as Handle, 0), "waiting for CUDA event on stream (cuStreamWaitEvent)")?
        }
        None => return Error.NoDevice
    }
}

@cfg(target_os = "linux")
func cudaEventWait(eventHandle: uint64) -> error<Error> {
    if eventHandle == 0 { return }
    let Some(fns) = CUDA_WAIT.get() else { return Error.NoDevice }
    unsafe {
        let _ = makeCurrent(fns.setCurrent, fns.context)
        check((fns.eventSync)(eventHandle as Handle), "waiting for CUDA event (cuEventSynchronize)")?
    }
}

@cfg(target_os = "linux")
func cudaEventReady(eventHandle: uint64) -> bool {
    cudaPollToken(0, eventHandle)
}

@cfg(target_os = "linux")
func cudaEventElapsedNanos(startHandle: uint64, endHandle: uint64) -> (uint64, error<Error>) {
    if startHandle == 0 || endHandle == 0 { return 0 }
    let Some(fns) = CUDA_WAIT.get() else { return (nil, Error.NoDevice) }
    unsafe {
        let _ = makeCurrent(fns.setCurrent, fns.context)
        check((fns.eventSync)(startHandle as Handle), "syncing start event")?
        check((fns.eventSync)(endHandle as Handle), "syncing end event")?
        var ms: float32 = 0.0
        check((fns.eventElapsed)(&mut ms, startHandle as Handle, endHandle as Handle), "measuring CUDA event elapsed time (cuEventElapsedTime)")?
        if ms <= 0.0 {
            0
        } else {
            ((ms as float64) * 1_000_000.0) as uint64
        }
    }
}

@cfg(target_os = "linux")
func cudaDestroyEvent(eventHandle: uint64) {
    if eventHandle == 0 { return }
    if let Some(fns) = CUDA_WAIT.get() {
        unsafe {
            let _ = makeCurrent(fns.setCurrent, fns.context)
            let _ = (fns.eventDestroy)(eventHandle as Handle)
        }
    }
}

@cfg(target_os = "linux")
func cudaBeginCapture(queueHandle: uint64) -> error<Error> {
    let lock = cudaState()
    var guard = lock.lock()
    match &mut *guard {
        Some(c) => unsafe {
            if c.capturing {
                return Error.Driver("CUDA stream capture already active")
            }
            check(makeCurrent(c.setCurrent, c.context), "making CUDA context current")?
            let stream = if queueHandle == 0 { c.defaultStream } else { queueHandle as Handle }
            check((c.streamSync)(stream), "synchronizing CUDA stream before capture")?
            let errDev = match c.allocErrSlot() {
                Some(d) => d
                None => c.allocUpload(null<uint8>(), 20)?
            }
            c.captureErrDev = errDev
            c.captureKeepBufs = Vec.new()
            if let Err(e) = check((c.streamBeginCapture)(c.captureStream, CU_STREAM_CAPTURE_MODE_RELAXED), "beginning CUDA graph capture (cuStreamBeginCapture)") {
                var rel: Vec<uint64> = Vec.new()
                rel.push(errDev)
                cudaReleaseTempBufs(&rel)
                c.captureErrDev = 0
                return e
            }
            c.captureTid = pthread_self()
            c.capturing = true
            CAPTURE_TID = c.captureTid
        }
        None => return Error.NoDevice
    }
}

@cfg(target_os = "linux")
func cudaEndCapture(queueHandle: uint64) -> (uint64, error<Error>) {
    let lock = cudaState()
    var guard = lock.lock()
    match &mut *guard {
        Some(c) => unsafe {
            if !c.capturing {
                return (nil, Error.Driver("CUDA stream capture not active"))
            }
            c.capturing = false
            c.captureTid = 0
            CAPTURE_TID = 0
            let errDev = c.captureErrDev
            c.captureErrDev = 0
            var keepBufs: Vec<uint64> = Vec.new()
            for d in c.captureKeepBufs.iter() {
                keepBufs.push(*d)
            }
            c.captureKeepBufs.clear()
            if let Some(fns) = CUDA_WAIT.get() {
                var pools = fns.pools.lock()
                for d in pools.captureFrees.iter() {
                    keepBufs.push(*d)
                }
                pools.captureFrees.clear()
            }

            check(makeCurrent(c.setCurrent, c.context), "making CUDA context current")?
            var graph: Handle = nullMut<c_void>()
            if let Err(e) = check((c.streamEndCapture)(c.captureStream, &mut graph), "ending CUDA graph capture (cuStreamEndCapture)") {
                if errDev != 0 { keepBufs.push(errDev) }
                cudaReleaseTempBufs(&keepBufs)
                return (nil, e)
            }
            var exec: Handle = nullMut<c_void>()
            let instCode = (c.graphInstantiateWithFlags)(&mut exec, graph, 0)
            let _ = (c.graphDestroy)(graph)
            if let Err(e) = check(instCode, "instantiating CUDA graph (cuGraphInstantiateWithFlags)") {
                if errDev != 0 { keepBufs.push(errDev) }
                cudaReleaseTempBufs(&keepBufs)
                return (nil, e)
            }
            let id = freshId()
            {
                var gs = capturedGraphs().lock()
                gs.push(CapturedGraph { id, exec, errDev, keepBufs })
            }
            id
        }
        None => return (nil, Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaLaunchGraph(graphId: uint64, queueHandle: uint64) -> error<Error> {
    if graphId == 0 { return }
    var exec: Handle = nullMut<c_void>()
    var errDev: DevPtr = 0
    {
        let gs = capturedGraphs().lock()
        for g in gs.iter() {
            if g.id == graphId {
                exec = g.exec
                errDev = g.errDev
                break
            }
        }
    }
    if exec == nullMut<c_void>() {
        return Error.Driver("invalid CUDA graph handle")
    }
    // Reset mapped pinned error slot before replay (2 ns host write).
    if let Some(fns) = CUDA_WAIT.get() {
        let errEnd = fns.errDevBase + (ERR_POOL_BYTES as uint64)
        if fns.errDevBase != 0 && errDev >= fns.errDevBase && errDev < errEnd {
            let off = (errDev - fns.errDevBase) as uint
            unsafe { writeBytes(fns.errHostBase.add(off), 0, 20) }
        }
    }
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check(makeCurrent(c.setCurrent, c.context), "making CUDA context current")?
            let stream = if queueHandle == 0 { c.defaultStream } else { queueHandle as Handle }
            check((c.graphLaunch)(exec, stream), "launching CUDA graph (cuGraphLaunch)")?
        }
        None => return Error.NoDevice
    }
}

@cfg(target_os = "linux")
func cudaDestroyGraph(graphId: uint64) {
    if graphId == 0 { return }
    var found: Option<(Handle, DevPtr, Vec<uint64>)> = None
    {
        var gs = capturedGraphs().lock()
        var i: uint = 0
        while i < gs.len() {
            if gs[i].id == graphId {
                let g = gs.remove(i)
                found = Some((g.exec, g.errDev, g.keepBufs))
                break
            }
            i += 1
        }
    }
    if let Some((exec, errDev, keep)) = found {
        var keepBufs = keep
        let lock = cudaState()
        let guard = lock.lock()
        if let Some(c) = &*guard {
            unsafe {
                let _ = makeCurrent(c.setCurrent, c.context)
                let _ = (c.graphExecDestroy)(exec)
            }
        }
        if errDev != 0 {
            keepBufs.push(errDev)
        }
        cudaReleaseTempBufs(&keepBufs)
    }
}
