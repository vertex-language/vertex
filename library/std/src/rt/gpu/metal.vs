// Metal runtime backend (`proposed_vertex_gpu.md` §5, §6.2, §11 question 6):
// loads `libobjc` and `Metal.framework` with `dlopen` on first use and drives
// devices, buffers, queues, events, and sync/async kernel launches through
// `objc_msgSend`.

package gpu

import { Grid, KernelInfo, PackedArg, Result, Error } from "core/gpu"
import { transmute } from "core/mem"
import { copyNonoverlapping, writeBytes, null, nullMut } from "core/ptr"
import { CStr } from "core/ffi"
import { Send, Sync } from "core/marker"
import { Box } from "alloc/boxed"
import { String } from "alloc/string"
import { Vec } from "alloc/vec"
import { Arc } from "alloc/sync"
import { Mutex, Condition, OnceLock } from "std/sync"

@cfg(any(target_os = "macos", target_os = "ios"))
unsafe extern "C" {
    func dlopen(path: *const uint8, mode: c_int) -> *mut c_void
    func dlsym(handle: *mut c_void, name: *const uint8) -> *mut c_void
    func dispatch_data_create(buffer: *const c_void, size: uint, queue: *mut c_void, destructor: *mut c_void) -> *mut c_void
}

/// `RTLD_LAZY | RTLD_LOCAL` on Apple systems.
const RTLD_LAZY: c_int = 1

/// `MTLCommandBufferStatusCompleted` (4) and `MTLCommandBufferStatusError` (5).
const STATUS_COMPLETED: uint = 4
const STATUS_ERROR: uint = 5

/// `MTLSize`, passed by value.
@repr(C)
struct MTLSize {
    width: uint
    height: uint
    depth: uint
}

// `objc_msgSend`, cast to each message's C signature.
type Id = *mut c_void
type Send0 = unsafe extern "C" func(Id, Id) -> Id
type SendUint0 = unsafe extern "C" func(Id, Id) -> uint
type SendU64_0 = unsafe extern "C" func(Id, Id) -> uint64
type SendU8_0 = unsafe extern "C" func(Id, Id) -> uint8
type SendF64_0 = unsafe extern "C" func(Id, Id) -> float64
type SendPtr0 = unsafe extern "C" func(Id, Id) -> *const uint8
type SendVoid0 = unsafe extern "C" func(Id, Id)
type SendVoid1 = unsafe extern "C" func(Id, Id, Id)
type Send1 = unsafe extern "C" func(Id, Id, Id) -> Id
type Send1Err = unsafe extern "C" func(Id, Id, Id, *mut Id) -> Id
type SendBytes = unsafe extern "C" func(Id, Id, *const c_void, uint, uint) -> Id
type SendLenOpts = unsafe extern "C" func(Id, Id, uint, uint) -> Id
type SendSetBuffer = unsafe extern "C" func(Id, Id, Id, uint, uint)
type SendSetBytes = unsafe extern "C" func(Id, Id, *const c_void, uint, uint)
type SendDispatch = unsafe extern "C" func(Id, Id, MTLSize, MTLSize)
type SendEventVal = unsafe extern "C" func(Id, Id, Id, uint64)

/// Lock-free function pointers cached on first `Metal.open()`, so waiting on
/// a command buffer or polling its status never contends with submission.
struct MetalFns {
    msgSend: Id
    selRegister: unsafe extern "C" func(*const uint8) -> Id
}

unsafe implement Send for MetalFns {}
unsafe implement Sync for MetalFns {}

static METAL_FNS: OnceLock<MetalFns> = OnceLock.new()

/// What the Metal runtime keeps between launches.
struct Metal {
    msgSend: Id
    selRegister: unsafe extern "C" func(*const uint8) -> Id
    getClass: unsafe extern "C" func(*const uint8) -> Id
    poolPush: unsafe extern "C" func() -> Id
    poolPop: unsafe extern "C" func(Id)
    device: Id
    queue: Id
    sharedEvent: Id
    nextEventVal: uint64
    /// The program's library, and the `.metallib` it was made from.
    library: Id
    libraryFrom: *const uint8
    /// Each kernel's pipeline, by entry point name.
    pipelines: Vec<(&static string, Id)>
}

unsafe implement Send for Metal {}
unsafe implement Sync for Metal {}

static METAL: OnceLock<Mutex<Option<Metal>>> = OnceLock.new()

struct MetalEvent {
    cb: Id
    value: uint64
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalState() -> &static Mutex<Option<Metal>> {
    METAL.getOrInit(func() -> Mutex<Option<Metal>> { Mutex.new(unsafe { Metal.open() }) })
}

@cfg(any(target_os = "macos", target_os = "ios"))
implement Metal {
    unsafe func open() -> Option<Metal> {
        unsafe {
            let objc = dlopen("/usr/lib/libobjc.A.dylib\0".asPtr(), RTLD_LAZY)
            let mtl = dlopen("/System/Library/Frameworks/Metal.framework/Metal\0".asPtr(), RTLD_LAZY)
            if objc == nullMut<c_void>() || mtl == nullMut<c_void>() {
                return None
            }
            let sym = func(lib: Id, name: &static string) -> Id { dlsym(lib, name.asPtr()) }
            let msgSend = sym(objc, "objc_msgSend\0")
            let names = [
                sym(objc, "sel_registerName\0"),
                sym(objc, "objc_getClass\0"),
                sym(objc, "objc_autoreleasePoolPush\0"),
                sym(objc, "objc_autoreleasePoolPop\0"),
                sym(mtl, "MTLCreateSystemDefaultDevice\0"),
            ]
            if msgSend == nullMut<c_void>() || names.iter().any(func(p: &Id) -> bool { *p == nullMut<c_void>() }) {
                return None
            }
            let create = transmute<Id, unsafe extern "C" func() -> Id>(names[4])
            let device = create()
            if device == nullMut<c_void>() {
                return None
            }
            let selReg = transmute<Id, unsafe extern "C" func(*const uint8) -> Id>(names[0])
            let _ = METAL_FNS.getOrInit(func() -> MetalFns {
                MetalFns { msgSend: msgSend, selRegister: selReg }
            })
            var m = Metal {
                msgSend: msgSend,
                selRegister: selReg,
                getClass: transmute<Id, unsafe extern "C" func(*const uint8) -> Id>(names[1]),
                poolPush: transmute<Id, unsafe extern "C" func() -> Id>(names[2]),
                poolPop: transmute<Id, unsafe extern "C" func(Id)>(names[3]),
                device: device,
                queue: nullMut<c_void>(),
                sharedEvent: nullMut<c_void>(),
                nextEventVal: 0,
                library: nullMut<c_void>(),
                libraryFrom: null<uint8>(),
                pipelines: Vec.new(),
            }
            m.queue = m.send0(device, "newCommandQueue\0")
            if m.queue == nullMut<c_void>() {
                return None
            }
            m.sharedEvent = m.send0(device, "newSharedEvent\0")
            Some(m)
        }
    }

    unsafe func sel(&self, name: &static string) -> Id {
        unsafe { (self.selRegister)(name.asPtr()) }
    }

    unsafe func send0(&self, obj: Id, name: &static string) -> Id {
        unsafe { transmute<Id, Send0>(self.msgSend)(obj, self.sel(name)) }
    }

    unsafe func retain(&self, obj: Id) -> Id {
        unsafe {
            if obj != nullMut<c_void>() {
                self.send0(obj, "retain\0")
            } else {
                obj
            }
        }
    }

    unsafe func release(&self, obj: Id) {
        unsafe {
            if obj != nullMut<c_void>() {
                transmute<Id, SendVoid0>(self.msgSend)(obj, self.sel("release\0"))
            }
        }
    }

    unsafe func deviceDesc(&self) -> DeviceDesc {
        unsafe {
            let pool = (self.poolPush)()
            let nsName = self.send0(self.device, "name\0")
            let name = if nsName != nullMut<c_void>() {
                let cptr = transmute<Id, SendPtr0>(self.msgSend)(nsName, self.sel("UTF8String\0"))
                if cptr != null<uint8>() {
                    String.from(CStr.fromPtr(cptr).toStr().unwrapOr("Apple GPU"))
                } else {
                    String.from("Apple GPU")
                }
            } else {
                String.from("Apple GPU")
            }
            let mem = transmute<Id, SendU64_0>(self.msgSend)(self.device, self.sel("recommendedMaxWorkingSetSize\0"))
            let maxGroupMem = transmute<Id, SendUint0>(self.msgSend)(self.device, self.sel("maxThreadgroupMemoryLength\0"))
            let unified = transmute<Id, SendU8_0>(self.msgSend)(self.device, self.sel("hasUnifiedMemory\0")) != 0
            (self.poolPop)(pool)
            DeviceDesc {
                index: 0,
                name: name,
                backend: BACKEND_METAL,
                memory: mem,
                maxGroupSize: 1024,
                maxGroupMemory: maxGroupMem,
                subgroupSize: 32,
                supportsFloat64: false,
                supportsFloat16: true,
                supportsBfloat16: true,
                unifiedMemory: unified,
            }
        }
    }

    unsafe func library(&mut self, metallib: &[uint8]) -> Result<Id> {
        unsafe {
            if self.library != nullMut<c_void>() && self.libraryFrom == metallib.asPtr() {
                return Ok(self.library)
            }
            if metallib.isEmpty() {
                return Err(Error.Unsupported("the program has no kernels built for Metal"))
            }
            let data = dispatch_data_create(metallib.asPtr() as *const c_void, metallib.len(), nullMut<c_void>(), nullMut<c_void>())
            var err: Id = nullMut<c_void>()
            let lib = transmute<Id, Send1Err>(self.msgSend)(self.device, self.sel("newLibraryWithData:error:\0"), data, &mut err)
            self.release(data)
            if lib == nullMut<c_void>() {
                return Err(Error.Driver("loading the kernels (newLibraryWithData)"))
            }
            self.release(self.library)
            self.library = lib
            self.libraryFrom = metallib.asPtr()
            self.pipelines.clear()
            Ok(lib)
        }
    }

    unsafe func pipeline(&mut self, kernel: &KernelInfo) -> Result<Id> {
        unsafe {
            let lib = self.library(kernel.metal)?
            for (name, p) in self.pipelines.iter() {
                if *name == kernel.name {
                    return Ok(*p)
                }
            }
            let cls = (self.getClass)("NSString\0".asPtr())
            let alloc = self.send0(cls, "alloc\0")
            let utf8: uint = 4
            let nsName = transmute<Id, SendBytes>(self.msgSend)(alloc, self.sel("initWithBytes:length:encoding:\0"), kernel.name.asPtr() as *const c_void, kernel.name.len(), utf8)
            let function = transmute<Id, Send1>(self.msgSend)(lib, self.sel("newFunctionWithName:\0"), nsName)
            self.release(nsName)
            if function == nullMut<c_void>() {
                return Err(Error.Driver("finding the kernel in the library (newFunctionWithName)"))
            }
            var err: Id = nullMut<c_void>()
            let p = transmute<Id, Send1Err>(self.msgSend)(self.device, self.sel("newComputePipelineStateWithFunction:error:\0"), function, &mut err)
            self.release(function)
            if p == nullMut<c_void>() {
                return Err(Error.Driver("making the pipeline (newComputePipelineStateWithFunction)"))
            }
            self.pipelines.push((kernel.name, p))
            Ok(p)
        }
    }

    /// A shared buffer holding a copy of `size` bytes at `data` (at least
    /// one byte: Metal makes no empty buffers).
    unsafe func bufferWithBytes(&self, data: *const uint8, size: uint) -> Result<Id> {
        unsafe {
            let shared: uint = 0
            let one: uint8 = 0
            let (src, n) = if size == 0 { (&one as *const uint8, 1) } else { (data, size) }
            let b = transmute<Id, SendBytes>(self.msgSend)(self.device, self.sel("newBufferWithBytes:length:options:\0"), src as *const c_void, n, shared)
            if b == nullMut<c_void>() {
                return Err(Error.OutOfMemory)
            }
            Ok(b)
        }
    }

    /// A zeroed shared buffer of `size` bytes (at least one byte).
    unsafe func zeroBuffer(&self, size: uint) -> Result<Id> {
        unsafe {
            let shared: uint = 0
            let n = if size == 0 { 1 } else { size }
            let b = transmute<Id, SendLenOpts>(self.msgSend)(self.device, self.sel("newBufferWithLength:options:\0"), n, shared)
            if b == nullMut<c_void>() {
                return Err(Error.OutOfMemory)
            }
            let ptr = self.send0(b, "contents\0") as *mut uint8
            if ptr != nullMut<uint8>() {
                writeBytes(ptr, 0, n)
            }
            Ok(b)
        }
    }

    /// Encodes and commits a kernel launch on `queueHandle` (0 = default),
    /// returning the retained command buffer plus temporary/copy-back buffers
    /// without waiting for GPU completion.
    unsafe func encodeAndCommit(
        &mut self,
        kernel: &KernelInfo,
        queueHandle: uint64,
        grid: &Grid,
        ps: &Vec<Param>,
    ) -> Result<(Id, Id, Vec<(uint64, uint64, uint)>, Vec<uint64>, Vec<uint64>)> {
        unsafe {
            let pipeline = self.pipeline(kernel)?
            var staging: Vec<(uint, Id)> = Vec.new()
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
                if p.kind == SLICE || p.kind == MUT_SLICE || p.kind == REF || p.kind == MUT_REF {
                    match self.bufferWithBytes(p.data as *const uint8, p.size) {
                        Ok(b) => {
                            staging.push((i, b))
                            tempBufs.push(b as uint64)
                            if (p.kind == MUT_SLICE || p.kind == MUT_REF) && p.size > 0 {
                                copyBack.push((p.data, b as uint64, p.size))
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
            var errBuf: Id = nullMut<c_void>()
            if failed.isNone() {
                match self.bufferWithBytes(&errInit as *const [uint32; 5] as *const uint8, 20) {
                    Ok(b) => {
                        errBuf = b
                        tempBufs.push(b as uint64)
                    }
                    Err(e) => failed = Some(e)
                }
            }
            if let Some(e) = failed {
                for b in tempBufs.iter() {
                    self.release(*b as Id)
                }
                return Err(e)
            }

            let q = if queueHandle == 0 { self.queue } else { queueHandle as Id }
            let cb = self.send0(q, "commandBuffer\0")
            let enc = self.send0(cb, "computeCommandEncoder\0")
            if cb == nullMut<c_void>() || enc == nullMut<c_void>() {
                for b in tempBufs.iter() {
                    self.release(*b as Id)
                }
                return Err(Error.Driver("starting a command buffer"))
            }
            transmute<Id, SendVoid1>(self.msgSend)(enc, self.sel("setComputePipelineState:\0"), pipeline)
            let setBuffer = transmute<Id, SendSetBuffer>(self.msgSend)
            let setBytes = transmute<Id, SendSetBytes>(self.msgSend)
            let (selBuffer, selBytes) = (self.sel("setBuffer:offset:atIndex:\0"), self.sel("setBytes:length:atIndex:\0"))
            var slot: uint = 0
            var nextStage: uint = 0
            for p in ps.iter() {
                if p.kind == NOTHING {
                    continue
                }
                if p.kind == BYTES || p.kind == INDIRECT {
                    setBytes(enc, selBytes, p.data as *const c_void, p.size, slot)
                    slot += 1
                    continue
                }
                if p.isDeviceBuffer {
                    setBuffer(enc, selBuffer, p.data as Id, p.offset, slot)
                } else {
                    let (_, b) = staging[nextStage]
                    nextStage += 1
                    setBuffer(enc, selBuffer, b, 0, slot)
                }
                slot += 1
                if p.kind == SLICE || p.kind == MUT_SLICE {
                    let len = p.len as uint64
                    setBytes(enc, selBytes, &len as *const uint64 as *const c_void, 8, slot)
                    slot += 1
                }
            }
            // Trailing per-launch error record buffer.
            setBuffer(enc, selBuffer, errBuf, 0, slot)

            let most = transmute<Id, SendUint0>(self.msgSend)(pipeline, self.sel("maxTotalThreadsPerThreadgroup\0"))
            if grid.explicitGroups {
                let perGroup = grid.groupSize.x * grid.groupSize.y * grid.groupSize.z
                if perGroup > most {
                    transmute<Id, SendVoid0>(self.msgSend)(enc, self.sel("endEncoding\0"))
                    for b in tempBufs.iter() {
                        self.release(*b as Id)
                    }
                    return Err(Error.Unsupported("the grid's group size is larger than this GPU runs the kernel with"))
                }
                let groups = MTLSize { width: grid.groups.x, height: grid.groups.y, depth: grid.groups.z }
                let size = MTLSize { width: grid.groupSize.x, height: grid.groupSize.y, depth: grid.groupSize.z }
                transmute<Id, SendDispatch>(self.msgSend)(enc, self.sel("dispatchThreadgroups:threadsPerThreadgroup:\0"), groups, size)
            } else {
                let g = match chooseGroupSize(grid.threads, kernel.groupSize, most) {
                    Ok(sz) => sz
                    Err(e) => {
                        transmute<Id, SendVoid0>(self.msgSend)(enc, self.sel("endEncoding\0"))
                        for b in tempBufs.iter() {
                            self.release(*b as Id)
                        }
                        return Err(e)
                    }
                }
                let threads = MTLSize { width: grid.threads.x, height: grid.threads.y, depth: grid.threads.z }
                let size = MTLSize { width: g.x, height: g.y, depth: g.z }
                transmute<Id, SendDispatch>(self.msgSend)(enc, self.sel("dispatchThreads:threadsPerThreadgroup:\0"), threads, size)
            }
            transmute<Id, SendVoid0>(self.msgSend)(enc, self.sel("endEncoding\0"))
            let _ = self.retain(cb)
            transmute<Id, SendVoid0>(self.msgSend)(cb, self.sel("commit\0"))
            Ok((cb, errBuf, copyBack, tempBufs, bufferIds))
        }
    }
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalWaitToken(_deviceIndex: uint, token: uint64) {
    if token == 0 { return }
    if let Some(fns) = METAL_FNS.get() {
        unsafe {
            let sel = (fns.selRegister)("waitUntilCompleted\0".asPtr())
            transmute<Id, SendVoid0>(fns.msgSend)(token as Id, sel)
        }
    }
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalPollToken(_deviceIndex: uint, token: uint64) -> bool {
    if token == 0 { return true }
    if let Some(fns) = METAL_FNS.get() {
        unsafe {
            let sel = (fns.selRegister)("status\0".asPtr())
            let status = transmute<Id, SendUint0>(fns.msgSend)(token as Id, sel)
            return status >= STATUS_COMPLETED
        }
    }
    true
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalFinish(entry: &PendingLaunch, copyBack: bool) -> Result<()> {
    let Some(fns) = METAL_FNS.get() else { return Err(Error.NoDevice) }
    unsafe {
        let cb = entry.token as Id
        let status = transmute<Id, SendUint0>(fns.msgSend)(cb, (fns.selRegister)("status\0".asPtr()))
        var res: Result<()> = Ok(())
        if status == STATUS_ERROR {
            res = Err(Error.Failed)
        } else {
            let raw = transmute<Id, Send0>(fns.msgSend)(entry.errBuf as Id, (fns.selRegister)("contents\0".asPtr())) as *const uint32
            var rec: [uint32; 5] = [0, 0, 0, 0, 0]
            copyNonoverlapping(raw, &mut rec as *mut [uint32; 5] as *mut uint32, 5)
            if rec[0] != 0 {
                res = Err(decodePanic(&entry.kernel, &rec))
            }
        }
        if copyBack && res.isOk() {
            let selContents = (fns.selRegister)("contents\0".asPtr())
            for (dst, buf, size) in entry.copyBack.iter() {
                let contents = transmute<Id, Send0>(fns.msgSend)(*buf as Id, selContents) as *const uint8
                copyNonoverlapping(contents, *dst as *mut uint8, *size)
            }
        }
        let selRelease = (fns.selRegister)("release\0".asPtr())
        let rel = transmute<Id, SendVoid0>(fns.msgSend)
        rel(cb, selRelease)
        for b in entry.tempBufs.iter() {
            rel(*b as Id, selRelease)
        }
        res
    }
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalSubmit(kernel: &KernelInfo, queueHandle: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> Result<Arc<PendingLaunch>> {
    let lock = metalState()
    var guard = lock.lock()
    match &mut *guard {
        Some(m) => unsafe {
            let pool = (m.poolPush)()
            let ps = resolveParams(kernel, args, argCount)
            let r = m.encodeAndCommit(kernel, queueHandle, grid, &ps)
            (m.poolPop)(pool)
            match r {
                Ok((cb, errBuf, copyBack, tempBufs, bufferIds)) => Ok(Arc.new(PendingLaunch {
                    id: freshId(),
                    token: cb as uint64,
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
                    errBuf: errBuf as uint64,
                    bufferIds: bufferIds,
                    state: Mutex.new(PendingState { gpuDone: false, waiterQueued: false, waker: None }),
                    cond: Condition.new(),
                }))
                Err(e) => Err(e)
            }
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalLaunch(kernel: &KernelInfo, queueHandle: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> Result<()> {
    if gridIsEmpty(grid) {
        return Ok(())
    }
    let entry = metalSubmit(kernel, queueHandle, grid, args, argCount)?
    metalWaitToken(0, entry.token)
    metalFinish(&entry, true)
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalDevices() -> Vec<DeviceDesc> {
    var out: Vec<DeviceDesc> = Vec.new()
    if let Ok(d) = metalDefaultDevice() {
        out.push(d)
    }
    out
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalDefaultDevice() -> Result<DeviceDesc> {
    let lock = metalState()
    let guard = lock.lock()
    match &*guard {
        Some(m) => Ok(unsafe { m.deviceDesc() })
        None => Err(Error.NoDevice)
    }
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalDefaultQueueHandle(_deviceIndex: uint) -> uint64 { 0 }

@cfg(any(target_os = "macos", target_os = "ios"))
func metalCreateQueue(_deviceIndex: uint) -> Result<uint64> {
    let lock = metalState()
    let guard = lock.lock()
    match &*guard {
        Some(m) => unsafe {
            let q = m.send0(m.device, "newCommandQueue\0")
            if q == nullMut<c_void>() {
                return Err(Error.Driver("creating a Metal command queue (newCommandQueue)"))
            }
            Ok(q as uint64)
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalDestroyQueue(queueHandle: uint64) {
    if queueHandle == 0 { return }
    if let Some(fns) = METAL_FNS.get() {
        unsafe {
            transmute<Id, SendVoid0>(fns.msgSend)(queueHandle as Id, (fns.selRegister)("release\0".asPtr()))
        }
    }
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalSyncQueue(queueHandle: uint64) -> Result<()> {
    let cb: Id = {
        let lock = metalState()
        let guard = lock.lock()
        match &*guard {
            Some(m) => unsafe {
                let pool = (m.poolPush)()
                let q = if queueHandle == 0 { m.queue } else { queueHandle as Id }
                let c = m.send0(q, "commandBuffer\0")
                if c == nullMut<c_void>() {
                    (m.poolPop)(pool)
                    return Err(Error.Driver("syncing a Metal command queue"))
                }
                let _ = m.retain(c)
                transmute<Id, SendVoid0>(m.msgSend)(c, m.sel("commit\0"))
                (m.poolPop)(pool)
                c
            }
            None => return Err(Error.NoDevice)
        }
    }
    metalWaitToken(0, cb as uint64)
    if let Some(fns) = METAL_FNS.get() {
        unsafe { transmute<Id, SendVoid0>(fns.msgSend)(cb, (fns.selRegister)("release\0".asPtr())) }
    }
    Ok(())
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalAllocBuffer(_deviceIndex: uint, byteLen: uint, initData: *const uint8) -> Result<(uint64, uint64)> {
    let lock = metalState()
    let guard = lock.lock()
    match &*guard {
        Some(m) => unsafe {
            let b = if initData == null<uint8>() {
                m.zeroBuffer(byteLen)?
            } else {
                m.bufferWithBytes(initData, byteLen)?
            }
            Ok((b as uint64, freshId()))
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalFreeBuffer(_deviceIndex: uint, handle: uint64) {
    if handle == 0 { return }
    if let Some(fns) = METAL_FNS.get() {
        unsafe { transmute<Id, SendVoid0>(fns.msgSend)(handle as Id, (fns.selRegister)("release\0".asPtr())) }
    }
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalUploadBuffer(_deviceIndex: uint, handle: uint64, src: *const uint8, byteLen: uint) -> Result<()> {
    if byteLen == 0 { return Ok(()) }
    let Some(fns) = METAL_FNS.get() else { return Err(Error.NoDevice) }
    unsafe {
        let dst = transmute<Id, Send0>(fns.msgSend)(handle as Id, (fns.selRegister)("contents\0".asPtr())) as *mut uint8
        if dst == nullMut<uint8>() {
            return Err(Error.Driver("mapping a Metal buffer for upload"))
        }
        copyNonoverlapping(src, dst, byteLen)
    }
    Ok(())
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalDownloadBuffer(_deviceIndex: uint, handle: uint64, dst: *mut uint8, byteLen: uint) -> Result<()> {
    if byteLen == 0 { return Ok(()) }
    let Some(fns) = METAL_FNS.get() else { return Err(Error.NoDevice) }
    unsafe {
        let src = transmute<Id, Send0>(fns.msgSend)(handle as Id, (fns.selRegister)("contents\0".asPtr())) as *const uint8
        if src == null<uint8>() {
            return Err(Error.Driver("mapping a Metal buffer for download"))
        }
        copyNonoverlapping(src, dst, byteLen)
    }
    Ok(())
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalCopyBuffer(_deviceIndex: uint, dstHandle: uint64, srcHandle: uint64, byteLen: uint) -> Result<()> {
    if byteLen == 0 { return Ok(()) }
    let Some(fns) = METAL_FNS.get() else { return Err(Error.NoDevice) }
    unsafe {
        let sel = (fns.selRegister)("contents\0".asPtr())
        let src = transmute<Id, Send0>(fns.msgSend)(srcHandle as Id, sel) as *const uint8
        let dst = transmute<Id, Send0>(fns.msgSend)(dstHandle as Id, sel) as *mut uint8
        if src == null<uint8>() || dst == nullMut<uint8>() {
            return Err(Error.Driver("copying a Metal buffer"))
        }
        copyNonoverlapping(src, dst, byteLen)
    }
    Ok(())
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalBufferContents(_deviceIndex: uint, handle: uint64) -> *mut uint8 {
    if handle == 0 { return nullMut<uint8>() }
    if let Some(fns) = METAL_FNS.get() {
        unsafe {
            return transmute<Id, Send0>(fns.msgSend)(handle as Id, (fns.selRegister)("contents\0".asPtr())) as *mut uint8
        }
    }
    nullMut<uint8>()
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalRecordEvent(queueHandle: uint64) -> Result<uint64> {
    let lock = metalState()
    var guard = lock.lock()
    match &mut *guard {
        Some(m) => unsafe {
            let pool = (m.poolPush)()
            let q = if queueHandle == 0 { m.queue } else { queueHandle as Id }
            let cb = m.send0(q, "commandBuffer\0")
            if cb == nullMut<c_void>() {
                (m.poolPop)(pool)
                return Err(Error.Driver("recording a Metal event"))
            }
            m.nextEventVal += 1
            let val = m.nextEventVal
            if m.sharedEvent != nullMut<c_void>() {
                transmute<Id, SendEventVal>(m.msgSend)(cb, m.sel("encodeSignalEvent:value:\0"), m.sharedEvent, val)
            }
            let _ = m.retain(cb)
            transmute<Id, SendVoid0>(m.msgSend)(cb, m.sel("commit\0"))
            (m.poolPop)(pool)
            let ev = Box.new(MetalEvent { cb: cb, value: val })
            Ok(Box.intoRaw(ev) as uint64)
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalQueueWaitEvent(queueHandle: uint64, eventHandle: uint64) -> Result<()> {
    if eventHandle == 0 { return Ok(()) }
    let val = unsafe { (*(eventHandle as *const MetalEvent)).value }
    let lock = metalState()
    let guard = lock.lock()
    match &*guard {
        Some(m) => unsafe {
            if m.sharedEvent == nullMut<c_void>() {
                return Ok(())
            }
            let pool = (m.poolPush)()
            let q = if queueHandle == 0 { m.queue } else { queueHandle as Id }
            let cb = m.send0(q, "commandBuffer\0")
            if cb == nullMut<c_void>() {
                (m.poolPop)(pool)
                return Err(Error.Driver("waiting for a Metal event on a queue"))
            }
            transmute<Id, SendEventVal>(m.msgSend)(cb, m.sel("encodeWaitForEvent:value:\0"), m.sharedEvent, val)
            transmute<Id, SendVoid0>(m.msgSend)(cb, m.sel("commit\0"))
            (m.poolPop)(pool)
            Ok(())
        }
        None => Err(Error.NoDevice)
    }
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalEventWait(eventHandle: uint64) -> Result<()> {
    if eventHandle == 0 { return Ok(()) }
    let cb = unsafe { (*(eventHandle as *const MetalEvent)).cb }
    metalWaitToken(0, cb as uint64)
    Ok(())
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalEventReady(eventHandle: uint64) -> bool {
    if eventHandle == 0 { return true }
    let cb = unsafe { (*(eventHandle as *const MetalEvent)).cb }
    metalPollToken(0, cb as uint64)
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalEventElapsedNanos(startHandle: uint64, endHandle: uint64) -> Result<uint64> {
    if startHandle == 0 || endHandle == 0 { return Ok(0) }
    let Some(fns) = METAL_FNS.get() else { return Err(Error.NoDevice) }
    let cb0 = unsafe { (*(startHandle as *const MetalEvent)).cb }
    let cb1 = unsafe { (*(endHandle as *const MetalEvent)).cb }
    metalWaitToken(0, cb0 as uint64)
    metalWaitToken(0, cb1 as uint64)
    unsafe {
        let sel = (fns.selRegister)("GPUEndTime\0".asPtr())
        let t0 = transmute<Id, SendF64_0>(fns.msgSend)(cb0, sel)
        let t1 = transmute<Id, SendF64_0>(fns.msgSend)(cb1, sel)
        let diff = t1 - t0
        if diff <= 0.0 {
            Ok(0)
        } else {
            Ok((diff * 1_000_000_000.0) as uint64)
        }
    }
}

@cfg(any(target_os = "macos", target_os = "ios"))
func metalDestroyEvent(eventHandle: uint64) {
    if eventHandle == 0 { return }
    unsafe {
        let ev = Box.fromRaw(eventHandle as *mut MetalEvent)
        if let Some(fns) = METAL_FNS.get() {
            transmute<Id, SendVoid0>(fns.msgSend)(ev.cb, (fns.selRegister)("release\0".asPtr()))
        }
    }
}
