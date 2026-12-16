// NVIDIA CUDA runtime backend (`proposed_vertex_gpu.md` §5, §6.2):
// loads `libcuda.so.1` with `dlopen` on first use (no CUDA toolkit needed)
// and drives devices, buffers, streams (`Queue`), events (`Event`), and
// sync/async kernel launches through the CUDA driver API.

package gpu

import { Grid, KernelInfo, PackedArg, Result, Error } from "core/gpu"
import { transmute } from "core/mem"
import { null, nullMut } from "core/ptr"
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
type CuMemcpyHtoD = unsafe extern "C" func(DevPtr, *const c_void, uint) -> c_int
type CuMemcpyDtoH = unsafe extern "C" func(*mut c_void, DevPtr, uint) -> c_int
type CuMemcpyDtoD = unsafe extern "C" func(DevPtr, DevPtr, uint) -> c_int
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

/// Lock-free CUDA function pointers for waiting on events off the main mutex.
struct CudaWaitFns {
    context: Handle
    setCurrent: CuCtxSetCurrent
    eventSync: CuEventSynchronize
    eventQuery: CuEventQuery
    eventDestroy: CuEventDestroy
    eventElapsed: CuEventElapsedTime
    memcpyDtoH: CuMemcpyDtoH
    memFree: CuMemFree
}

unsafe implement Send for CudaWaitFns {}
unsafe implement Sync for CudaWaitFns {}

static CUDA_WAIT: OnceLock<CudaWaitFns> = OnceLock.new()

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
    memcpyHtoD: CuMemcpyHtoD
    memcpyDtoH: CuMemcpyDtoH
    memcpyDtoD: CuMemcpyDtoD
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
    context: Handle
    module: Handle
    moduleFrom: *const uint8
    stopped: bool
    functions: Vec<(&static string, Handle, uint)>
}

unsafe implement Send for Cuda {}
unsafe implement Sync for Cuda {}

static CUDA: OnceLock<Mutex<Option<Cuda>>> = OnceLock.new()

@cfg(target_os = "linux")
func cudaState() -> &static Mutex<Option<Cuda>> {
    CUDA.getOrInit(func() -> Mutex<Option<Cuda>> { Mutex.new(unsafe { Cuda.open() }) })
}

func check(code: c_int, what: &static string) -> Result<()> {
    if code == SUCCESS {
        Ok(())
    } else if code == ERR_OUT_OF_MEMORY {
        Err(Error.OutOfMemory)
    } else {
        Err(Error.Driver(what))
    }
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
            let memFree = transmute<Handle, CuMemFree>(f[14])
            let memcpyDtoH = transmute<Handle, CuMemcpyDtoH>(f[17])
            let eventDestroy = transmute<Handle, CuEventDestroy>(f[25])
            let eventSync = transmute<Handle, CuEventSynchronize>(f[27])
            let eventQuery = transmute<Handle, CuEventQuery>(f[28])
            let eventElapsed = transmute<Handle, CuEventElapsedTime>(f[29])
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
                memcpyHtoD: transmute<Handle, CuMemcpyHtoD>(f[16]),
                memcpyDtoH: memcpyDtoH,
                memcpyDtoD: transmute<Handle, CuMemcpyDtoD>(f[18]),
                launchKernel: transmute<Handle, CuLaunchKernel>(f[19]),
                streamCreate: transmute<Handle, CuStreamCreate>(f[20]),
                streamDestroy: transmute<Handle, CuStreamDestroy>(f[21]),
                streamSync: transmute<Handle, CuStreamSynchronize>(f[22]),
                streamWaitEvent: transmute<Handle, CuStreamWaitEvent>(f[23]),
                eventCreate: transmute<Handle, CuEventCreate>(f[24]),
                eventDestroy: eventDestroy,
                eventRecord: transmute<Handle, CuEventRecord>(f[26]),
                eventSync: eventSync,
                eventQuery: eventQuery,
                eventElapsed: eventElapsed,
                context: context,
                stopped: false,
                module: nullMut<c_void>(),
                moduleFrom: nullMut<uint8>() as *const uint8,
                functions: Vec.new(),
            })
        }
    }

    unsafe func deviceDesc(&self, idx: c_int) -> Result<DeviceDesc> {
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
            Ok(DeviceDesc {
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
            })
        }
    }

    unsafe func module(&mut self, ptx: &[uint8]) -> Result<Handle> {
        unsafe {
            if self.module != nullMut<c_void>() && self.moduleFrom == ptx.asPtr() {
                return Ok(self.module)
            }
            if ptx.isEmpty() {
                return Err(Error.Unsupported("the program has no kernels built for CUDA"))
            }
            var m: Handle = nullMut<c_void>()
            check((self.moduleLoadData)(&mut m, ptx.asPtr() as *const c_void), "loading the kernels (cuModuleLoadData)")?
            if self.module != nullMut<c_void>() {
                let _ = (self.moduleUnload)(self.module)
            }
            self.module = m
            self.moduleFrom = ptx.asPtr()
            self.functions.clear()
            Ok(m)
        }
    }

    unsafe func function(&mut self, kernel: &KernelInfo) -> Result<(Handle, uint)> {
        unsafe {
            let m = self.module(kernel.cuda)?
            for (name, f, most) in self.functions.iter() {
                if *name == kernel.name {
                    return Ok((*f, *most))
                }
            }
            var cname: Vec<uint8> = Vec.new()
            cname.extendFromSlice(kernel.name.asBytes())
            cname.push(0)
            var f: Handle = nullMut<c_void>()
            check((self.moduleGetFunction)(&mut f, m, cname.asPtr()), "finding the kernel in the module (cuModuleGetFunction)")?
            var most: c_int = 0
            check((self.funcGetAttribute)(&mut most, MAX_THREADS_PER_BLOCK, f), "reading the kernel's block size (cuFuncGetAttribute)")?
            self.functions.push((kernel.name, f, most as uint))
            Ok((f, most as uint))
        }
    }

    unsafe func allocUpload(&self, data: *const uint8, size: uint) -> Result<DevPtr> {
        unsafe {
            var d: DevPtr = 0
            let n = if size == 0 { 1 } else { size }
            check((self.memAlloc)(&mut d, n), "allocating device memory (cuMemAlloc)")?
            if data == null<uint8>() {
                if let Err(e) = check((self.memsetD8)(d, 0, n), "zeroing device memory (cuMemsetD8)") {
                    let _ = (self.memFree)(d)
                    return Err(e)
                }
            } else if size > 0 {
                if let Err(e) = check((self.memcpyHtoD)(d, data as *const c_void, size), "copying to the GPU (cuMemcpyHtoD)") {
                    let _ = (self.memFree)(d)
                    return Err(e)
                }
            }
            Ok(d)
        }
    }

    unsafe func enqueue(
        &mut self,
        kernel: &KernelInfo,
        queueHandle: uint64,
        grid: &Grid,
        ps: &Vec<Param>,
    ) -> Result<(Handle, DevPtr, Vec<(uint64, uint64, uint)>, Vec<uint64>, Vec<uint64>)> {
        unsafe {
            if self.stopped {
                return Err(Error.Driver("an earlier kernel failed, and CUDA can't use the GPU again in this process"))
            }
            check((self.setCurrent)(self.context), "making the GPU's context current (cuCtxSetCurrent)")?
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

            let errInit: [uint32; 5] = [0, 0, 0, 0, 0]
            var errDev: DevPtr = 0
            if failed.isNone() {
                match self.allocUpload(&errInit as *const [uint32; 5] as *const uint8, 20) {
                    Ok(d) => {
                        errDev = d
                        tempBufs.push(d)
                    }
                    Err(e) => failed = Some(e)
                }
            }
            if let Some(e) = failed {
                for d in tempBufs.iter() {
                    let _ = (self.memFree)(*d)
                }
                return Err(e)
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
                    for d in tempBufs.iter() { let _ = (self.memFree)(*d) }
                    return Err(Error.Unsupported("the grid's group size is larger than this GPU runs the kernel with"))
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
                        for d in tempBufs.iter() { let _ = (self.memFree)(*d) }
                        return Err(e)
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
                for d in tempBufs.iter() { let _ = (self.memFree)(*d) }
                return Err(Error.Unsupported("more blocks than CUDA can launch"))
            }

            let stream = if queueHandle == 0 { nullMut<c_void>() } else { queueHandle as Handle }
            if let Err(e) = check(
                (self.launchKernel)(f, gx as uint32, gy as uint32, gz as uint32, bx as uint32, by as uint32, bz as uint32, 0, stream, values.asMutPtr(), nullMut<*mut c_void>()),
                "launching the kernel (cuLaunchKernel)",
            ) {
                for d in tempBufs.iter() { let _ = (self.memFree)(*d) }
                return Err(e)
            }
            var ev: Handle = nullMut<c_void>()
            if let Err(e) = check((self.eventCreate)(&mut ev, 0), "creating completion event (cuEventCreate)") {
                for d in tempBufs.iter() { let _ = (self.memFree)(*d) }
                return Err(e)
            }
            if let Err(e) = check((self.eventRecord)(ev, stream), "recording completion event (cuEventRecord)") {
                let _ = (self.eventDestroy)(ev)
                for d in tempBufs.iter() { let _ = (self.memFree)(*d) }
                return Err(e)
            }
            Ok((ev, errDev, copyBack, tempBufs, bufferIds))
        }
    }
}

@cfg(target_os = "linux")
func cudaWaitToken(_deviceIndex: uint, token: uint64) {
    if token == 0 { return }
    if let Some(fns) = CUDA_WAIT.get() {
        unsafe {
            let _ = (fns.setCurrent)(fns.context)
            let _ = (fns.eventSync)(token as Handle)
        }
    }
}

@cfg(target_os = "linux")
func cudaPollToken(_deviceIndex: uint, token: uint64) -> bool {
    if token == 0 { return true }
    if let Some(fns) = CUDA_WAIT.get() {
        unsafe {
            let _ = (fns.setCurrent)(fns.context)
            let code = (fns.eventQuery)(token as Handle)
            return code != ERR_NOT_READY
        }
    }
    true
}

@cfg(target_os = "linux")
func cudaFinish(entry: &PendingLaunch, copyBack: bool) -> Result<()> {
    let Some(fns) = CUDA_WAIT.get() else { return Err(Error.NoDevice) }
    unsafe {
        let _ = (fns.setCurrent)(fns.context)
        let ev = entry.token as Handle
        let syncCode = (fns.eventSync)(ev)
        let _ = (fns.eventDestroy)(ev)
        var res: Result<()> = Ok(())
        if syncCode != SUCCESS {
            res = Err(Error.Failed)
        } else {
            var rec: [uint32; 5] = [0, 0, 0, 0, 0]
            if let Err(e) = check((fns.memcpyDtoH)(&mut rec as *mut [uint32; 5] as *mut c_void, entry.errBuf, 20), "reading the kernel's error record (cuMemcpyDtoH)") {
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
        for d in entry.tempBufs.iter() {
            let _ = (fns.memFree)(*d)
        }
        if let Err(Error.Failed) = &res {
            let lock = cudaState()
            var g = lock.lock()
            if let Some(c) = &mut *g {
                c.stopped = true
            }
        }
        res
    }
}

@cfg(target_os = "linux")
func cudaSubmit(kernel: &KernelInfo, queueHandle: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> Result<Arc<PendingLaunch>> {
    let lock = cudaState()
    var guard = lock.lock()
    match &mut *guard {
        Some(c) => unsafe {
            let ps = resolveParams(kernel, args, argCount)
            match c.enqueue(kernel, queueHandle, grid, &ps) {
                Ok((ev, errDev, copyBack, tempBufs, bufferIds)) => Ok(Arc.new(PendingLaunch {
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
                    state: Mutex.new(PendingState { gpuDone: false, waker: None }),
                    cond: Condition.new(),
                }))
                Err(e) => Err(e)
            }
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaLaunch(kernel: &KernelInfo, queueHandle: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> Result<()> {
    if gridIsEmpty(grid) {
        return Ok(())
    }
    let entry = cudaSubmit(kernel, queueHandle, grid, args, argCount)?
    cudaWaitToken(0, entry.token)
    cudaFinish(&entry, true)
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
func cudaDefaultDevice() -> Result<DeviceDesc> {
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe { c.deviceDesc(0) }
        None => Err(Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaDefaultQueueHandle(_deviceIndex: uint) -> uint64 { 0 }

@cfg(target_os = "linux")
func cudaCreateQueue(_deviceIndex: uint) -> Result<uint64> {
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check((c.setCurrent)(c.context), "making CUDA context current")?
            var stream: Handle = nullMut<c_void>()
            check((c.streamCreate)(&mut stream, 0), "creating CUDA stream (cuStreamCreate)")?
            Ok(stream as uint64)
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaDestroyQueue(queueHandle: uint64) {
    if queueHandle == 0 { return }
    let lock = cudaState()
    let guard = lock.lock()
    if let Some(c) = &*guard {
        unsafe {
            let _ = (c.setCurrent)(c.context)
            let _ = (c.streamDestroy)(queueHandle as Handle)
        }
    }
}

@cfg(target_os = "linux")
func cudaSyncQueue(queueHandle: uint64) -> Result<()> {
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check((c.setCurrent)(c.context), "making CUDA context current")?
            let stream = if queueHandle == 0 { nullMut<c_void>() } else { queueHandle as Handle }
            check((c.streamSync)(stream), "synchronizing CUDA stream (cuStreamSynchronize)")
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaAllocBuffer(_deviceIndex: uint, byteLen: uint, initData: *const uint8) -> Result<(uint64, uint64)> {
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check((c.setCurrent)(c.context), "making CUDA context current")?
            let d = c.allocUpload(initData, byteLen)?
            Ok((d, freshId()))
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaFreeBuffer(_deviceIndex: uint, handle: uint64) {
    if handle == 0 { return }
    if let Some(fns) = CUDA_WAIT.get() {
        unsafe {
            let _ = (fns.setCurrent)(fns.context)
            let _ = (fns.memFree)(handle)
        }
    }
}

@cfg(target_os = "linux")
func cudaUploadBuffer(_deviceIndex: uint, handle: uint64, src: *const uint8, byteLen: uint) -> Result<()> {
    if byteLen == 0 { return Ok(()) }
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check((c.setCurrent)(c.context), "making CUDA context current")?
            check((c.memcpyHtoD)(handle, src as *const c_void, byteLen), "uploading buffer to GPU (cuMemcpyHtoD)")
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaDownloadBuffer(_deviceIndex: uint, handle: uint64, dst: *mut uint8, byteLen: uint) -> Result<()> {
    if byteLen == 0 { return Ok(()) }
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check((c.setCurrent)(c.context), "making CUDA context current")?
            check((c.memcpyDtoH)(dst as *mut c_void, handle, byteLen), "downloading buffer from GPU (cuMemcpyDtoH)")
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaCopyBuffer(_deviceIndex: uint, dstHandle: uint64, srcHandle: uint64, byteLen: uint) -> Result<()> {
    if byteLen == 0 { return Ok(()) }
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check((c.setCurrent)(c.context), "making CUDA context current")?
            check((c.memcpyDtoD)(dstHandle, srcHandle, byteLen), "copying buffer on GPU (cuMemcpyDtoD)")
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaRecordEvent(queueHandle: uint64) -> Result<uint64> {
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check((c.setCurrent)(c.context), "making CUDA context current")?
            var ev: Handle = nullMut<c_void>()
            check((c.eventCreate)(&mut ev, 0), "creating CUDA event (cuEventCreate)")?
            let stream = if queueHandle == 0 { nullMut<c_void>() } else { queueHandle as Handle }
            if let Err(e) = check((c.eventRecord)(ev, stream), "recording CUDA event (cuEventRecord)") {
                let _ = (c.eventDestroy)(ev)
                return Err(e)
            }
            Ok(ev as uint64)
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaQueueWaitEvent(queueHandle: uint64, eventHandle: uint64) -> Result<()> {
    if eventHandle == 0 { return Ok(()) }
    let lock = cudaState()
    let guard = lock.lock()
    match &*guard {
        Some(c) => unsafe {
            check((c.setCurrent)(c.context), "making CUDA context current")?
            let stream = if queueHandle == 0 { nullMut<c_void>() } else { queueHandle as Handle }
            check((c.streamWaitEvent)(stream, eventHandle as Handle, 0), "waiting for CUDA event on stream (cuStreamWaitEvent)")
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func cudaEventWait(eventHandle: uint64) -> Result<()> {
    if eventHandle == 0 { return Ok(()) }
    let Some(fns) = CUDA_WAIT.get() else { return Err(Error.NoDevice) }
    unsafe {
        let _ = (fns.setCurrent)(fns.context)
        check((fns.eventSync)(eventHandle as Handle), "waiting for CUDA event (cuEventSynchronize)")
    }
}

@cfg(target_os = "linux")
func cudaEventReady(eventHandle: uint64) -> bool {
    cudaPollToken(0, eventHandle)
}

@cfg(target_os = "linux")
func cudaEventElapsedNanos(startHandle: uint64, endHandle: uint64) -> Result<uint64> {
    if startHandle == 0 || endHandle == 0 { return Ok(0) }
    let Some(fns) = CUDA_WAIT.get() else { return Err(Error.NoDevice) }
    unsafe {
        let _ = (fns.setCurrent)(fns.context)
        check((fns.eventSync)(startHandle as Handle), "syncing start event")?
        check((fns.eventSync)(endHandle as Handle), "syncing end event")?
        var ms: float32 = 0.0
        check((fns.eventElapsed)(&mut ms, startHandle as Handle, endHandle as Handle), "measuring CUDA event elapsed time (cuEventElapsedTime)")?
        if ms <= 0.0 {
            Ok(0)
        } else {
            Ok(((ms as float64) * 1_000_000.0) as uint64)
        }
    }
}

@cfg(target_os = "linux")
func cudaDestroyEvent(eventHandle: uint64) {
    if eventHandle == 0 { return }
    if let Some(fns) = CUDA_WAIT.get() {
        unsafe {
            let _ = (fns.setCurrent)(fns.context)
            let _ = (fns.eventDestroy)(eventHandle as Handle)
        }
    }
}
