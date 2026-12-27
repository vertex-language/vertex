// AMD HIP runtime backend (`proposed_vertex_amd.md` §5): loads
// `libamdhip64.so` with `dlopen` on first use (no ROCm SDK needed to build,
// only its runtime to run) and drives devices, buffers, streams (`Queue`),
// events (`Event`), and sync/async kernel launches through HIP's module API,
// as `cuda.vs` does through CUDA's driver API.
//
// The compiler builds a code object for each AMD family (`KernelInfo.hip`):
// RDNA3 (`gfx11-generic`), RDNA4 (`gfx12-generic`) and CDNA3
// (`gfx9-4-generic`). The runtime loads the one for the GPU it finds; a GPU
// of another family isn't used, and kernels run on the CPU.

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
    func hipDlopen(path: *const uint8, mode: c_int) -> *mut c_void
    @linkName("dlsym")
    func hipDlsym(handle: *mut c_void, name: *const uint8) -> *mut c_void
}

/// `RTLD_NOW` on Linux.
const HIP_RTLD_NOW: c_int = 2

/// `HIP_FUNC_ATTRIBUTE_MAX_THREADS_PER_BLOCK`.
const HIP_FUNC_MAX_THREADS_PER_BLOCK: c_int = 0

/// `hipDeviceAttribute_t` values (`hip_runtime_api.h`).
const HIP_ATTR_INTEGRATED: c_int = 16
const HIP_ATTR_COMPUTE_CAPABILITY_MAJOR: c_int = 23
const HIP_ATTR_MAX_THREADS_PER_BLOCK: c_int = 56
const HIP_ATTR_COMPUTE_CAPABILITY_MINOR: c_int = 61
const HIP_ATTR_MAX_SHARED_MEMORY_PER_BLOCK: c_int = 74
const HIP_ATTR_WARP_SIZE: c_int = 87

/// `hipSuccess`, `hipErrorOutOfMemory` (2) and `hipErrorNotReady` (600).
const HIP_SUCCESS: c_int = 0
const HIP_ERR_OUT_OF_MEMORY: c_int = 2
const HIP_ERR_NOT_READY: c_int = 600

/// The AMD families, as bits of `KernelInfo.hipFamilies` and the family
/// numbers of the blob (`vsc_session::gpu_target::HIP_FAMILIES`).
const HIP_FAMILY_GFX11: uint = 0
const HIP_FAMILY_GFX12: uint = 1
const HIP_FAMILY_GFX9_4: uint = 2
const HIP_FAMILY_NONE: uint = 99

// HIP function pointer types.
type HipHandle = *mut c_void
type HipPtr = uint64
type HipInit = unsafe extern "C" func(uint32) -> c_int
type HipGetDeviceCount = unsafe extern "C" func(*mut c_int) -> c_int
type HipDeviceGetName = unsafe extern "C" func(*mut uint8, c_int, c_int) -> c_int
type HipDeviceTotalMem = unsafe extern "C" func(*mut uint64, c_int) -> c_int
type HipDeviceGetAttribute = unsafe extern "C" func(*mut c_int, c_int, c_int) -> c_int
type HipSetDevice = unsafe extern "C" func(c_int) -> c_int
type HipModuleLoadData = unsafe extern "C" func(*mut HipHandle, *const c_void) -> c_int
type HipModuleUnload = unsafe extern "C" func(HipHandle) -> c_int
type HipModuleGetFunction = unsafe extern "C" func(*mut HipHandle, HipHandle, *const uint8) -> c_int
type HipFuncGetAttribute = unsafe extern "C" func(*mut c_int, c_int, HipHandle) -> c_int
type HipMalloc = unsafe extern "C" func(*mut HipPtr, uint) -> c_int
type HipFree = unsafe extern "C" func(HipPtr) -> c_int
type HipMemsetD8 = unsafe extern "C" func(HipPtr, uint8, uint) -> c_int
type HipMemcpyHtoD = unsafe extern "C" func(HipPtr, *const c_void, uint) -> c_int
type HipMemcpyDtoH = unsafe extern "C" func(*mut c_void, HipPtr, uint) -> c_int
type HipMemcpyDtoD = unsafe extern "C" func(HipPtr, HipPtr, uint) -> c_int
type HipModuleLaunchKernel = unsafe extern "C" func(HipHandle, uint32, uint32, uint32, uint32, uint32, uint32, uint32, HipHandle, *mut *mut c_void, *mut *mut c_void) -> c_int
type HipStreamCreate = unsafe extern "C" func(*mut HipHandle) -> c_int
type HipStreamDestroy = unsafe extern "C" func(HipHandle) -> c_int
type HipStreamSynchronize = unsafe extern "C" func(HipHandle) -> c_int
type HipStreamWaitEvent = unsafe extern "C" func(HipHandle, HipHandle, uint32) -> c_int
type HipEventCreate = unsafe extern "C" func(*mut HipHandle) -> c_int
type HipEventDestroy = unsafe extern "C" func(HipHandle) -> c_int
type HipEventRecord = unsafe extern "C" func(HipHandle, HipHandle) -> c_int
type HipEventSynchronize = unsafe extern "C" func(HipHandle) -> c_int
type HipEventQuery = unsafe extern "C" func(HipHandle) -> c_int
type HipEventElapsedTime = unsafe extern "C" func(*mut float32, HipHandle, HipHandle) -> c_int

/// Lock-free HIP function pointers for waiting on events off the main mutex.
struct HipWaitFns {
    eventSync: HipEventSynchronize
    eventQuery: HipEventQuery
    eventDestroy: HipEventDestroy
    eventElapsed: HipEventElapsedTime
    memcpyDtoH: HipMemcpyDtoH
    memFree: HipFree
}

unsafe implement Send for HipWaitFns {}
unsafe implement Sync for HipWaitFns {}

static HIP_WAIT: OnceLock<HipWaitFns> = OnceLock.new()

struct Hip {
    deviceCount: c_int
    /// The family of device 0 (`HIP_FAMILY_*`), whose code object is loaded.
    family: uint
    deviceGetName: HipDeviceGetName
    deviceTotalMem: HipDeviceTotalMem
    deviceGetAttr: HipDeviceGetAttribute
    moduleLoadData: HipModuleLoadData
    moduleUnload: HipModuleUnload
    moduleGetFunction: HipModuleGetFunction
    funcGetAttribute: HipFuncGetAttribute
    memAlloc: HipMalloc
    memFree: HipFree
    memsetD8: HipMemsetD8
    memcpyHtoD: HipMemcpyHtoD
    memcpyDtoH: HipMemcpyDtoH
    memcpyDtoD: HipMemcpyDtoD
    launchKernel: HipModuleLaunchKernel
    streamCreate: HipStreamCreate
    streamDestroy: HipStreamDestroy
    streamSync: HipStreamSynchronize
    streamWaitEvent: HipStreamWaitEvent
    eventCreate: HipEventCreate
    eventDestroy: HipEventDestroy
    eventRecord: HipEventRecord
    eventSync: HipEventSynchronize
    eventQuery: HipEventQuery
    eventElapsed: HipEventElapsedTime
    module: HipHandle
    moduleFrom: *const uint8
    stopped: bool
    functions: Vec<(&static string, HipHandle, uint)>
}

unsafe implement Send for Hip {}
unsafe implement Sync for Hip {}

static HIP: OnceLock<Mutex<Option<Hip>>> = OnceLock.new()

@cfg(target_os = "linux")
func hipState() -> &static Mutex<Option<Hip>> {
    HIP.getOrInit(func() -> Mutex<Option<Hip>> { Mutex.new(unsafe { Hip.open() }) })
}

/// Whether HIP found an AMD GPU of a family the compiler builds for.
@cfg(target_os = "linux")
func hipAvailable() -> bool {
    let lock = hipState()
    let guard = lock.lock()
    (*guard).isSome()
}

func hipCheck(code: c_int, what: &static string) -> error<Error> {
    if code == HIP_ERR_OUT_OF_MEMORY { return Error.OutOfMemory }
    if code != HIP_SUCCESS { return Error.Driver(what) }
}

/// The family of a GPU with ISA version `major.minor` (`gfx1100` is 11.0,
/// `gfx1201` 12.0, `gfx942` 9.4): the generic targets the compiler builds
/// cover every gfx11 and gfx12 GPU, and gfx940 to gfx950.
func hipFamilyOf(major: c_int, minor: c_int) -> uint {
    if major == 11 {
        HIP_FAMILY_GFX11
    } else if major == 12 {
        HIP_FAMILY_GFX12
    } else if major == 9 && (minor == 4 || minor == 5) {
        HIP_FAMILY_GFX9_4
    } else {
        HIP_FAMILY_NONE
    }
}

/// `family`'s code object and panic table in the blob `KernelInfo.hip`
/// (`hip_blob` in `vsc_codegen_obsidian/src/device.rs`): `"VXH1"`, the
/// count, then for each its family and the offset and size of each part,
/// all `u32` little endian. Empty if the blob has none for `family`.
func hipBlobEntry(blob: &static [uint8], family: uint) -> (&static [uint8], &static [uint8]) {
    let none: (&static [uint8], &static [uint8]) = (&blob[0..0], &blob[0..0])
    if blob.len() < 8 || blob[0] != 86 || blob[1] != 88 || blob[2] != 72 || blob[3] != 49 {
        return none
    }
    let count = readU32Le(blob, 4)
    var i: uint = 0
    while i < count {
        let at = 8 + 20 * i
        if at + 20 > blob.len() {
            return none
        }
        if readU32Le(blob, at) == family {
            let codeAt = readU32Le(blob, at + 4)
            let codeLen = readU32Le(blob, at + 8)
            let panicsAt = readU32Le(blob, at + 12)
            let panicsLen = readU32Le(blob, at + 16)
            if codeAt + codeLen > blob.len() || panicsAt + panicsLen > blob.len() {
                return none
            }
            return (&blob[codeAt..codeAt + codeLen], &blob[panicsAt..panicsAt + panicsLen])
        }
        i += 1
    }
    none
}

/// Whether `kernel` was built for the family of the GPU HIP uses.
@cfg(target_os = "linux")
func hipHasKernel(kernel: &KernelInfo) -> bool {
    let lock = hipState()
    let guard = lock.lock()
    match &*guard {
        Some(h) => h.family != HIP_FAMILY_NONE && (kernel.hipFamilies >> h.family) & 1 != 0
        None => false
    }
}

@cfg(target_os = "linux")
implement Hip {
    unsafe func open() -> Option<Hip> {
        unsafe {
            let paths = ["libamdhip64.so\0", "libamdhip64.so.7\0", "libamdhip64.so.6\0", "/opt/rocm/lib/libamdhip64.so\0"]
            var lib: *mut c_void = nullMut<c_void>()
            for path in paths.iter() {
                lib = hipDlopen(path.asPtr(), HIP_RTLD_NOW)
                if lib != nullMut<c_void>() {
                    break
                }
            }
            if lib == nullMut<c_void>() {
                return None
            }
            let names = [
                "hipInit\0", "hipGetDeviceCount\0", "hipDeviceGetName\0", "hipDeviceTotalMem\0",
                "hipDeviceGetAttribute\0", "hipSetDevice\0", "hipModuleLoadData\0",
                "hipModuleUnload\0", "hipModuleGetFunction\0", "hipFuncGetAttribute\0",
                "hipMalloc\0", "hipFree\0", "hipMemsetD8\0",
                "hipMemcpyHtoD\0", "hipMemcpyDtoH\0", "hipMemcpyDtoD\0",
                "hipModuleLaunchKernel\0", "hipStreamCreate\0", "hipStreamDestroy\0",
                "hipStreamSynchronize\0", "hipStreamWaitEvent\0", "hipEventCreate\0",
                "hipEventDestroy\0", "hipEventRecord\0", "hipEventSynchronize\0",
                "hipEventQuery\0", "hipEventElapsedTime\0",
            ]
            var f: Vec<HipHandle> = Vec.new()
            for name in names.iter() {
                let p = hipDlsym(lib, name.asPtr())
                if p == nullMut<c_void>() {
                    return None
                }
                f.push(p)
            }
            if transmute<HipHandle, HipInit>(f[0])(0) != HIP_SUCCESS {
                return None
            }
            var count: c_int = 0
            if transmute<HipHandle, HipGetDeviceCount>(f[1])(&mut count) != HIP_SUCCESS || count <= 0 {
                return None
            }
            if transmute<HipHandle, HipSetDevice>(f[5])(0) != HIP_SUCCESS {
                return None
            }
            let deviceGetAttr = transmute<HipHandle, HipDeviceGetAttribute>(f[4])
            var major: c_int = 0
            var minor: c_int = 0
            let _ = deviceGetAttr(&mut major, HIP_ATTR_COMPUTE_CAPABILITY_MAJOR, 0)
            let _ = deviceGetAttr(&mut minor, HIP_ATTR_COMPUTE_CAPABILITY_MINOR, 0)
            let family = hipFamilyOf(major, minor)
            if family == HIP_FAMILY_NONE {
                // A GPU none of the code objects runs on: its buffers would be
                // of no use to kernels on the CPU, so it isn't used at all.
                return None
            }
            let memFree = transmute<HipHandle, HipFree>(f[11])
            let memcpyDtoH = transmute<HipHandle, HipMemcpyDtoH>(f[14])
            let eventDestroy = transmute<HipHandle, HipEventDestroy>(f[22])
            let eventSync = transmute<HipHandle, HipEventSynchronize>(f[24])
            let eventQuery = transmute<HipHandle, HipEventQuery>(f[25])
            let eventElapsed = transmute<HipHandle, HipEventElapsedTime>(f[26])
            let _ = HIP_WAIT.getOrInit(func() -> HipWaitFns {
                HipWaitFns {
                    eventSync: eventSync,
                    eventQuery: eventQuery,
                    eventDestroy: eventDestroy,
                    eventElapsed: eventElapsed,
                    memcpyDtoH: memcpyDtoH,
                    memFree: memFree,
                }
            })
            Some(Hip {
                deviceCount: count,
                family: family,
                deviceGetName: transmute<HipHandle, HipDeviceGetName>(f[2]),
                deviceTotalMem: transmute<HipHandle, HipDeviceTotalMem>(f[3]),
                deviceGetAttr: deviceGetAttr,
                moduleLoadData: transmute<HipHandle, HipModuleLoadData>(f[6]),
                moduleUnload: transmute<HipHandle, HipModuleUnload>(f[7]),
                moduleGetFunction: transmute<HipHandle, HipModuleGetFunction>(f[8]),
                funcGetAttribute: transmute<HipHandle, HipFuncGetAttribute>(f[9]),
                memAlloc: transmute<HipHandle, HipMalloc>(f[10]),
                memFree: memFree,
                memsetD8: transmute<HipHandle, HipMemsetD8>(f[12]),
                memcpyHtoD: transmute<HipHandle, HipMemcpyHtoD>(f[13]),
                memcpyDtoH: memcpyDtoH,
                memcpyDtoD: transmute<HipHandle, HipMemcpyDtoD>(f[15]),
                launchKernel: transmute<HipHandle, HipModuleLaunchKernel>(f[16]),
                streamCreate: transmute<HipHandle, HipStreamCreate>(f[17]),
                streamDestroy: transmute<HipHandle, HipStreamDestroy>(f[18]),
                streamSync: transmute<HipHandle, HipStreamSynchronize>(f[19]),
                streamWaitEvent: transmute<HipHandle, HipStreamWaitEvent>(f[20]),
                eventCreate: transmute<HipHandle, HipEventCreate>(f[21]),
                eventDestroy: eventDestroy,
                eventRecord: transmute<HipHandle, HipEventRecord>(f[23]),
                eventSync: eventSync,
                eventQuery: eventQuery,
                eventElapsed: eventElapsed,
                stopped: false,
                module: nullMut<c_void>(),
                moduleFrom: nullMut<uint8>() as *const uint8,
                functions: Vec.new(),
            })
        }
    }

    unsafe func deviceDesc(&self, idx: c_int) -> (DeviceDesc, error<Error>) {
        unsafe {
            var buf: [uint8; 256] = [0; 256]
            hipCheck((self.deviceGetName)(buf.asMutPtr(), 256, idx), "reading the AMD GPU's name (hipDeviceGetName)")?
            let name = String.from(CStr.fromPtr(buf.asPtr()).toStr().unwrapOr("AMD GPU"))
            var mem: uint64 = 0
            let _ = (self.deviceTotalMem)(&mut mem, idx)
            var maxThreads: c_int = 1024
            var maxShared: c_int = 65536
            var wave: c_int = 32
            var integrated: c_int = 0
            let _ = (self.deviceGetAttr)(&mut maxThreads, HIP_ATTR_MAX_THREADS_PER_BLOCK, idx)
            let _ = (self.deviceGetAttr)(&mut maxShared, HIP_ATTR_MAX_SHARED_MEMORY_PER_BLOCK, idx)
            let _ = (self.deviceGetAttr)(&mut wave, HIP_ATTR_WARP_SIZE, idx)
            let _ = (self.deviceGetAttr)(&mut integrated, HIP_ATTR_INTEGRATED, idx)
            DeviceDesc {
                index: idx as uint,
                name: name,
                backend: BACKEND_HIP,
                memory: mem,
                maxGroupSize: maxThreads as uint,
                maxGroupMemory: maxShared as uint,
                subgroupSize: wave as uint,
                supportsFloat64: true,
                supportsFloat16: true,
                supportsBfloat16: false,
                unifiedMemory: integrated != 0,
            }
        }
    }

    /// The code object for this GPU's family, loaded, and its panic table.
    unsafe func module(&mut self, blob: &static [uint8]) -> (HipHandle, error<Error>) {
        unsafe {
            if self.module != nullMut<c_void>() && self.moduleFrom == blob.asPtr() {
                return self.module
            }
            let (code, _) = hipBlobEntry(blob, self.family)
            if code.isEmpty() {
                return (nil, Error.Unsupported("the program has no kernels built for this AMD GPU"))
            }
            var m: HipHandle = nullMut<c_void>()
            hipCheck((self.moduleLoadData)(&mut m, code.asPtr() as *const c_void), "loading the kernels (hipModuleLoadData)")?
            if self.module != nullMut<c_void>() {
                let _ = (self.moduleUnload)(self.module)
            }
            self.module = m
            self.moduleFrom = blob.asPtr()
            self.functions.clear()
            m
        }
    }

    unsafe func function(&mut self, kernel: &KernelInfo) -> (HipHandle, uint, error<Error>) {
        unsafe {
            if (kernel.hipFamilies >> self.family) & 1 == 0 {
                return (nil, nil, Error.Unsupported("this kernel isn't built for this AMD GPU (the compiler said why when it built the program)"))
            }
            let m = self.module(kernel.hip)?
            for (name, f, most) in self.functions.iter() {
                if *name == kernel.name {
                    return (*f, *most)
                }
            }
            var cname: Vec<uint8> = Vec.new()
            cname.extendFromSlice(kernel.name.asBytes())
            cname.push(0)
            var f: HipHandle = nullMut<c_void>()
            hipCheck((self.moduleGetFunction)(&mut f, m, cname.asPtr()), "finding the kernel in the module (hipModuleGetFunction)")?
            var most: c_int = 0
            if (self.funcGetAttribute)(&mut most, HIP_FUNC_MAX_THREADS_PER_BLOCK, f) != HIP_SUCCESS || most <= 0 {
                most = 1024
                let _ = (self.deviceGetAttr)(&mut most, HIP_ATTR_MAX_THREADS_PER_BLOCK, 0)
            }
            self.functions.push((kernel.name, f, most as uint))
            (f, most as uint)
        }
    }

    unsafe func allocUpload(&self, data: *const uint8, size: uint) -> (HipPtr, error<Error>) {
        unsafe {
            var d: HipPtr = 0
            let n = if size == 0 { 1 } else { size }
            hipCheck((self.memAlloc)(&mut d, n), "allocating device memory (hipMalloc)")?
            if data == null<uint8>() {
                if let Err(e) = hipCheck((self.memsetD8)(d, 0, n), "zeroing device memory (hipMemsetD8)") {
                    let _ = (self.memFree)(d)
                    return (nil, e)
                }
            } else if size > 0 {
                if let Err(e) = hipCheck((self.memcpyHtoD)(d, data as *const c_void, size), "copying to the GPU (hipMemcpyHtoD)") {
                    let _ = (self.memFree)(d)
                    return (nil, e)
                }
            }
            d
        }
    }

    unsafe func enqueue(
        &mut self,
        kernel: &KernelInfo,
        queueHandle: uint64,
        grid: &Grid,
        ps: &Vec<Param>,
    ) -> (HipHandle, HipPtr, Vec<(uint64, uint64, uint)>, Vec<uint64>, Vec<uint64>, error<Error>) {
        unsafe {
            if self.stopped {
                return (nil, nil, nil, nil, nil, Error.Driver("an earlier kernel failed, and HIP can't use the GPU again in this process"))
            }
            let (f, most) = self.function(kernel)?

            var staging: Vec<(uint, HipPtr)> = Vec.new()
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
            var errDev: HipPtr = 0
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
                    for d in tempBufs.iter() { let _ = (self.memFree)(*d) }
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
                        for d in tempBufs.iter() { let _ = (self.memFree)(*d) }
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
            // HIP's grid is at most 2^32 - 1 threads along each axis.
            if gx * bx > 4294967295 || gy * by > 4294967295 || gz * bz > 4294967295 {
                for d in tempBufs.iter() { let _ = (self.memFree)(*d) }
                return (nil, nil, nil, nil, nil, Error.Unsupported("more groups than HIP can launch"))
            }

            let stream = if queueHandle == 0 { nullMut<c_void>() } else { queueHandle as HipHandle }
            if let Err(e) = hipCheck(
                (self.launchKernel)(f, gx as uint32, gy as uint32, gz as uint32, bx as uint32, by as uint32, bz as uint32, 0, stream, values.asMutPtr(), nullMut<*mut c_void>()),
                "launching the kernel (hipModuleLaunchKernel)",
            ) {
                for d in tempBufs.iter() { let _ = (self.memFree)(*d) }
                return (nil, nil, nil, nil, nil, e)
            }
            var ev: HipHandle = nullMut<c_void>()
            if let Err(e) = hipCheck((self.eventCreate)(&mut ev), "creating completion event (hipEventCreate)") {
                for d in tempBufs.iter() { let _ = (self.memFree)(*d) }
                return (nil, nil, nil, nil, nil, e)
            }
            if let Err(e) = hipCheck((self.eventRecord)(ev, stream), "recording completion event (hipEventRecord)") {
                let _ = (self.eventDestroy)(ev)
                for d in tempBufs.iter() { let _ = (self.memFree)(*d) }
                return (nil, nil, nil, nil, nil, e)
            }
            (ev, errDev, copyBack, tempBufs, bufferIds)
        }
    }
}

@cfg(target_os = "linux")
func hipWaitToken(_deviceIndex: uint, token: uint64) {
    if token == 0 { return }
    if let Some(fns) = HIP_WAIT.get() {
        unsafe {
            let _ = (fns.eventSync)(token as HipHandle)
        }
    }
}

@cfg(target_os = "linux")
func hipPollToken(_deviceIndex: uint, token: uint64) -> bool {
    if token == 0 { return true }
    if let Some(fns) = HIP_WAIT.get() {
        unsafe {
            let code = (fns.eventQuery)(token as HipHandle)
            return code != HIP_ERR_NOT_READY
        }
    }
    true
}

@cfg(target_os = "linux")
func hipFinish(entry: &PendingLaunch, copyBack: bool) -> error<Error> {
    let Some(fns) = HIP_WAIT.get() else { return Error.NoDevice }
    unsafe {
        let ev = entry.token as HipHandle
        let syncCode = (fns.eventSync)(ev)
        let _ = (fns.eventDestroy)(ev)
        var res: Result<()> = Ok(())
        if syncCode != HIP_SUCCESS {
            res = Err(Error.Failed)
        } else {
            var rec: [uint32; 5] = [0, 0, 0, 0, 0]
            if let Err(e) = hipCheck((fns.memcpyDtoH)(&mut rec as *mut [uint32; 5] as *mut c_void, entry.errBuf, 20), "reading the kernel's error record (hipMemcpyDtoH)") {
                res = Err(e)
            } else if rec[0] != 0 {
                res = Err(decodePanic(&entry.kernel, &rec))
            }
        }
        if copyBack && res.isOk() {
            for (dst, dptr, size) in entry.copyBack.iter() {
                if let Err(e) = hipCheck((fns.memcpyDtoH)(*dst as *mut c_void, *dptr, *size), "copying from the GPU (hipMemcpyDtoH)") {
                    res = Err(e)
                    break
                }
            }
        }
        for d in entry.tempBufs.iter() {
            let _ = (fns.memFree)(*d)
        }
        if let Err(Error.Failed) = &res {
            let lock = hipState()
            var g = lock.lock()
            if let Some(h) = &mut *g {
                h.stopped = true
            }
        }
        res?
    }
}

@cfg(target_os = "linux")
func hipSubmit(kernel: &KernelInfo, queueHandle: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> (Arc<PendingLaunch>, error<Error>) {
    let lock = hipState()
    var guard = lock.lock()
    match &mut *guard {
        Some(h) => unsafe {
            let ps = resolveParams(kernel, args, argCount)
            // Each code object numbers its own panic sites.
            let (_, panics) = hipBlobEntry(kernel.hip, h.family)
            let (ev, errDev, copyBack, tempBufs, bufferIds) = h.enqueue(kernel, queueHandle, grid, &ps)?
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
                    panics: panics,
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
func hipLaunch(kernel: &KernelInfo, queueHandle: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> error<Error> {
    if gridIsEmpty(grid) {
        return
    }
    let entry = hipSubmit(kernel, queueHandle, grid, args, argCount)?
    hipWaitToken(0, entry.token)
    hipFinish(&entry, true)?
}

@cfg(target_os = "linux")
func hipDevices() -> Vec<DeviceDesc> {
    let lock = hipState()
    let guard = lock.lock()
    var out: Vec<DeviceDesc> = Vec.new()
    if let Some(h) = &*guard {
        // Kernels run on device 0 (HIP's current device), as on CUDA.
        if h.deviceCount > 0 {
            if let Ok(d) = unsafe { h.deviceDesc(0) } {
                out.push(d)
            }
        }
    }
    out
}

@cfg(target_os = "linux")
func hipDefaultDevice() -> (DeviceDesc, error<Error>) {
    let lock = hipState()
    let guard = lock.lock()
    match &*guard {
        Some(h) => unsafe { h.deviceDesc(0)? }
        None => return (nil, Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func hipDefaultQueueHandle(_deviceIndex: uint) -> uint64 { 0 }

@cfg(target_os = "linux")
func hipCreateQueue(_deviceIndex: uint) -> (uint64, error<Error>) {
    let lock = hipState()
    let guard = lock.lock()
    match &*guard {
        Some(h) => unsafe {
            var stream: HipHandle = nullMut<c_void>()
            hipCheck((h.streamCreate)(&mut stream), "creating HIP stream (hipStreamCreate)")?
            stream as uint64
        }
        None => return (nil, Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func hipDestroyQueue(queueHandle: uint64) {
    if queueHandle == 0 { return }
    let lock = hipState()
    let guard = lock.lock()
    if let Some(h) = &*guard {
        unsafe {
            let _ = (h.streamDestroy)(queueHandle as HipHandle)
        }
    }
}

@cfg(target_os = "linux")
func hipSyncQueue(queueHandle: uint64) -> error<Error> {
    let lock = hipState()
    let guard = lock.lock()
    match &*guard {
        Some(h) => unsafe {
            let stream = if queueHandle == 0 { nullMut<c_void>() } else { queueHandle as HipHandle }
            hipCheck((h.streamSync)(stream), "synchronizing HIP stream (hipStreamSynchronize)")?
        }
        None => return Error.NoDevice
    }
}

@cfg(target_os = "linux")
func hipAllocBuffer(_deviceIndex: uint, byteLen: uint, initData: *const uint8) -> (uint64, uint64, error<Error>) {
    let lock = hipState()
    let guard = lock.lock()
    match &*guard {
        Some(h) => unsafe {
            let d = h.allocUpload(initData, byteLen)?
            (d, freshId())
        }
        None => return (nil, nil, Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func hipFreeBuffer(_deviceIndex: uint, handle: uint64) {
    if handle == 0 { return }
    if let Some(fns) = HIP_WAIT.get() {
        unsafe {
            let _ = (fns.memFree)(handle)
        }
    }
}

@cfg(target_os = "linux")
func hipUploadBuffer(_deviceIndex: uint, handle: uint64, src: *const uint8, byteLen: uint) -> error<Error> {
    if byteLen == 0 { return }
    let lock = hipState()
    let guard = lock.lock()
    match &*guard {
        Some(h) => unsafe {
            hipCheck((h.memcpyHtoD)(handle, src as *const c_void, byteLen), "uploading buffer to GPU (hipMemcpyHtoD)")?
        }
        None => return Error.NoDevice
    }
}

@cfg(target_os = "linux")
func hipDownloadBuffer(_deviceIndex: uint, handle: uint64, dst: *mut uint8, byteLen: uint) -> error<Error> {
    if byteLen == 0 { return }
    let lock = hipState()
    let guard = lock.lock()
    match &*guard {
        Some(h) => unsafe {
            hipCheck((h.memcpyDtoH)(dst as *mut c_void, handle, byteLen), "downloading buffer from GPU (hipMemcpyDtoH)")?
        }
        None => return Error.NoDevice
    }
}

@cfg(target_os = "linux")
func hipCopyBuffer(_deviceIndex: uint, dstHandle: uint64, srcHandle: uint64, byteLen: uint) -> error<Error> {
    if byteLen == 0 { return }
    let lock = hipState()
    let guard = lock.lock()
    match &*guard {
        Some(h) => unsafe {
            hipCheck((h.memcpyDtoD)(dstHandle, srcHandle, byteLen), "copying buffer on GPU (hipMemcpyDtoD)")?
        }
        None => return Error.NoDevice
    }
}

@cfg(target_os = "linux")
func hipRecordEvent(queueHandle: uint64) -> (uint64, error<Error>) {
    let lock = hipState()
    let guard = lock.lock()
    match &*guard {
        Some(h) => unsafe {
            var ev: HipHandle = nullMut<c_void>()
            hipCheck((h.eventCreate)(&mut ev), "creating HIP event (hipEventCreate)")?
            let stream = if queueHandle == 0 { nullMut<c_void>() } else { queueHandle as HipHandle }
            if let Err(e) = hipCheck((h.eventRecord)(ev, stream), "recording HIP event (hipEventRecord)") {
                let _ = (h.eventDestroy)(ev)
                return (nil, e)
            }
            ev as uint64
        }
        None => return (nil, Error.NoDevice)
    }
}

@cfg(target_os = "linux")
func hipQueueWaitEvent(queueHandle: uint64, eventHandle: uint64) -> error<Error> {
    if eventHandle == 0 { return }
    let lock = hipState()
    let guard = lock.lock()
    match &*guard {
        Some(h) => unsafe {
            let stream = if queueHandle == 0 { nullMut<c_void>() } else { queueHandle as HipHandle }
            hipCheck((h.streamWaitEvent)(stream, eventHandle as HipHandle, 0), "waiting for HIP event on stream (hipStreamWaitEvent)")?
        }
        None => return Error.NoDevice
    }
}

@cfg(target_os = "linux")
func hipEventWait(eventHandle: uint64) -> error<Error> {
    if eventHandle == 0 { return }
    let Some(fns) = HIP_WAIT.get() else { return Error.NoDevice }
    unsafe {
        hipCheck((fns.eventSync)(eventHandle as HipHandle), "waiting for HIP event (hipEventSynchronize)")?
    }
}

@cfg(target_os = "linux")
func hipEventReady(eventHandle: uint64) -> bool {
    hipPollToken(0, eventHandle)
}

@cfg(target_os = "linux")
func hipEventElapsedNanos(startHandle: uint64, endHandle: uint64) -> (uint64, error<Error>) {
    if startHandle == 0 || endHandle == 0 { return 0 }
    let Some(fns) = HIP_WAIT.get() else { return (nil, Error.NoDevice) }
    unsafe {
        hipCheck((fns.eventSync)(startHandle as HipHandle), "syncing start event")?
        hipCheck((fns.eventSync)(endHandle as HipHandle), "syncing end event")?
        var ms: float32 = 0.0
        hipCheck((fns.eventElapsed)(&mut ms, startHandle as HipHandle, endHandle as HipHandle), "measuring HIP event elapsed time (hipEventElapsedTime)")?
        if ms <= 0.0 {
            0
        } else {
            ((ms as float64) * 1_000_000.0) as uint64
        }
    }
}

@cfg(target_os = "linux")
func hipDestroyEvent(eventHandle: uint64) {
    if eventHandle == 0 { return }
    if let Some(fns) = HIP_WAIT.get() {
        unsafe {
            let _ = (fns.eventDestroy)(eventHandle as HipHandle)
        }
    }
}
