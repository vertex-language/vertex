// Metal, through the Objective-C runtime (`proposed_vertex_gpu.md` §11,
// question 6): about twenty messages, sent with `objc_msgSend` cast to each
// one's C signature. Metal and `libobjc` are loaded with `dlopen` on the
// first launch; `darwin/metal` remains the complete public binding.

package gpu

import { KernelInfo, Result, Error } from "core/gpu"
import { transmute } from "core/mem"
import { copyNonoverlapping, null, nullMut } from "core/ptr"
import { Mutex, OnceLock } from "std/sync"

@cfg(any(target_os = "macos", target_os = "ios"))
unsafe extern "C" {
    func dlopen(path: *const uint8, mode: c_int) -> *mut c_void
    func dlsym(handle: *mut c_void, name: *const uint8) -> *mut c_void
    func dispatch_data_create(buffer: *const c_void, size: uint, queue: *mut c_void, destructor: *mut c_void) -> *mut c_void
}

/// `RTLD_LAZY | RTLD_LOCAL` on Apple systems.
const RTLD_LAZY: c_int = 1

/// `MTLCommandBufferStatusError`.
const STATUS_ERROR: uint = 5

/// `MTLSize`, passed by value.
@repr(C)
struct MTLSize {
    width: uint
    height: uint
    depth: uint
}

// `objc_msgSend`, cast to the signature of each message sent.
type Id = *mut c_void
type Send0 = unsafe extern "C" func(Id, Id) -> Id
type SendUint0 = unsafe extern "C" func(Id, Id) -> uint
type SendVoid0 = unsafe extern "C" func(Id, Id)
type SendVoid1 = unsafe extern "C" func(Id, Id, Id)
type Send1 = unsafe extern "C" func(Id, Id, Id) -> Id
type Send1Err = unsafe extern "C" func(Id, Id, Id, *mut Id) -> Id
type SendBytes = unsafe extern "C" func(Id, Id, *const c_void, uint, uint) -> Id
type SendSetBuffer = unsafe extern "C" func(Id, Id, Id, uint, uint)
type SendSetBytes = unsafe extern "C" func(Id, Id, *const c_void, uint, uint)
type SendDispatch = unsafe extern "C" func(Id, Id, MTLSize, MTLSize)

/// What the runtime keeps between launches.
struct Metal {
    msgSend: Id
    selRegister: unsafe extern "C" func(*const uint8) -> Id
    getClass: unsafe extern "C" func(*const uint8) -> Id
    poolPush: unsafe extern "C" func() -> Id
    poolPop: unsafe extern "C" func(Id)
    device: Id
    queue: Id
    /// The program's library, and the `.metallib` it was made from.
    library: Id
    libraryFrom: *const uint8
    /// Each kernel's pipeline, by entry point name.
    pipelines: Vec<(&static string, Id)>
}

unsafe implement Send for Metal {}
unsafe implement Sync for Metal {}

static METAL: OnceLock<Mutex<Option<Metal>>> = OnceLock.new()

@cfg(any(target_os = "macos", target_os = "ios"))
implement Metal {
    /// Loads Metal and finds the default GPU. `None` if there isn't one.
    unsafe func open() -> Option<Metal> {
        unsafe {
            let objc = dlopen("/usr/lib/libobjc.A.dylib\0".asPtr(), RTLD_LAZY)
            let mtl = dlopen("/System/Library/Frameworks/Metal.framework/Metal\0".asPtr(), RTLD_LAZY)
            if objc == nullMut<c_void>() || mtl == nullMut<c_void>() {
                return None
            }
            let sym = func(lib: Id, name: &static string) -> Id { dlsym(lib, name.asPtr()) }
            let msgSend = sym(objc, "objc_msgSend\0")
            let names = [sym(objc, "sel_registerName\0"), sym(objc, "objc_getClass\0"), sym(objc, "objc_autoreleasePoolPush\0"), sym(objc, "objc_autoreleasePoolPop\0"), sym(mtl, "MTLCreateSystemDefaultDevice\0")]
            if msgSend == nullMut<c_void>() || names.iter().any(func(p: &Id) -> bool { *p == nullMut<c_void>() }) {
                return None
            }
            let create = transmute<Id, unsafe extern "C" func() -> Id>(names[4])
            let device = create()
            if device == nullMut<c_void>() {
                return None
            }
            var m = Metal {
                msgSend: msgSend,
                selRegister: transmute<Id, unsafe extern "C" func(*const uint8) -> Id>(names[0]),
                getClass: transmute<Id, unsafe extern "C" func(*const uint8) -> Id>(names[1]),
                poolPush: transmute<Id, unsafe extern "C" func() -> Id>(names[2]),
                poolPop: transmute<Id, unsafe extern "C" func(Id)>(names[3]),
                device: device,
                queue: nullMut<c_void>(),
                library: nullMut<c_void>(),
                libraryFrom: null<uint8>(),
                pipelines: Vec.new(),
            }
            m.queue = m.send0(device, "newCommandQueue\0")
            if m.queue == nullMut<c_void>() {
                return None
            }
            Some(m)
        }
    }

    unsafe func sel(&self, name: &static string) -> Id {
        unsafe {
            (self.selRegister)(name.asPtr())
        }
    }

    unsafe func send0(&self, obj: Id, name: &static string) -> Id {
        unsafe {
            transmute<Id, Send0>(self.msgSend)(obj, self.sel(name))
        }
    }

    unsafe func release(&self, obj: Id) {
        unsafe {
            if obj != nullMut<c_void>() {
                transmute<Id, SendVoid0>(self.msgSend)(obj, self.sel("release\0"))
            }
        }
    }

    /// The library made from `metallib`, made on first use.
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

    /// The pipeline running the kernel `name`, made on first use.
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
    unsafe func buffer(&self, data: *const uint8, size: uint) -> Result<Id> {
        unsafe {
            let shared: uint = 0
            let one: uint8 = 0
            let (src, n) = if size == 0 { (&one as *const uint8, 1) } else { (data, size) }
            let b = transmute<Id, SendBytes>(self.msgSend)(self.device, self.sel("newBufferWithBytes:length:options:\0"), src as *const c_void, n, shared)
            if b == nullMut<c_void>() {
                return Err(Error.Driver("allocating a buffer (newBufferWithBytes)"))
            }
            Ok(b)
        }
    }

    /// Runs `kernel` on `threads` threads and waits; copies `&mut`
    /// parameters back.
    unsafe func run(&mut self, kernel: &KernelInfo, threads: uint, args: *const uint8) -> Result<()> {
        unsafe {
            let pipeline = self.pipeline(kernel)?
            let ps = params(kernel, args)
            var buffers: Vec<(uint, Id)> = Vec.new()
            var failed: Option<Error> = None
            for (i, p) in ps.iter().enumerate() {
                if p.kind == SLICE || p.kind == MUT_SLICE || p.kind == REF || p.kind == MUT_REF {
                    match self.buffer(p.data, p.size) {
                        Ok(b) => buffers.push((i, b))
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
                match self.buffer(&errInit as *const [uint32; 5] as *const uint8, 20) {
                    Ok(b) => errBuf = b
                    Err(e) => failed = Some(e)
                }
            }
            if failed.isNone() {
                failed = self.encode(kernel, pipeline, &ps, &buffers, errBuf, threads, kernel.groupSize).err()
            }
            if failed.isNone() {
                // Copy the `&mut` parameters back.
                for (i, b) in buffers.iter() {
                    let p = &ps[*i]
                    if (p.kind == MUT_SLICE || p.kind == MUT_REF) && p.size > 0 {
                        let contents = self.send0(*b, "contents\0") as *const uint8
                        copyNonoverlapping(contents, p.data as *mut uint8, p.size)
                    }
                }
            }
            self.release(errBuf)
            for (_, b) in buffers.iter() {
                self.release(*b)
            }
            match failed {
                Some(e) => Err(e)
                None => Ok(())
            }
        }
    }

    /// Encodes the launch, commits it and waits.
    unsafe func encode(&self, kernel: &KernelInfo, pipeline: Id, ps: &Vec<Param>, buffers: &Vec<(uint, Id)>, errBuf: Id, threads: uint, groupSize: uint) -> Result<()> {
        unsafe {
            let cb = self.send0(self.queue, "commandBuffer\0")
            let enc = self.send0(cb, "computeCommandEncoder\0")
            if cb == nullMut<c_void>() || enc == nullMut<c_void>() {
                return Err(Error.Driver("starting a command buffer"))
            }
            transmute<Id, SendVoid1>(self.msgSend)(enc, self.sel("setComputePipelineState:\0"), pipeline)
            let setBuffer = transmute<Id, SendSetBuffer>(self.msgSend)
            let setBytes = transmute<Id, SendSetBytes>(self.msgSend)
            let (selBuffer, selBytes) = (self.sel("setBuffer:offset:atIndex:\0"), self.sel("setBytes:length:atIndex:\0"))
            // Each parameter takes one argument slot, a slice two (its buffer,
            // then its length), and a zero-sized one none.
            var slot: uint = 0
            var nextBuffer: uint = 0
            for (i, p) in ps.iter().enumerate() {
                if p.kind == NOTHING {
                    continue
                }
                if p.kind == BYTES || p.kind == INDIRECT {
                    setBytes(enc, selBytes, p.data as *const c_void, p.size, slot)
                    slot += 1
                    continue
                }
                let (_, b) = buffers[nextBuffer]
                nextBuffer += 1
                setBuffer(enc, selBuffer, b, 0, slot)
                slot += 1
                if p.kind == SLICE || p.kind == MUT_SLICE {
                    let len = p.len as uint64
                    setBytes(enc, selBytes, &len as *const uint64 as *const c_void, 8, slot)
                    slot += 1
                }
                let _ = i
            }
            // The trailing per-launch error record buffer.
            setBuffer(enc, selBuffer, errBuf, 0, slot)
            if threads > 0 {
                // Groups as wide as the pipeline allows, up to 256 threads; the
                // last one is partial.
                let most = transmute<Id, SendUint0>(self.msgSend)(pipeline, self.sel("maxTotalThreadsPerThreadgroup\0"))
                if groupSize > most {
                    return Err(Error.Unsupported("the kernel's @groupSize is larger than this GPU runs it with"))
                }
                let group = if groupSize > 0 { groupSize } else if most < 256 { most } else { 256 }
                let grid = MTLSize { width: threads, height: 1, depth: 1 }
                let size = MTLSize { width: group, height: 1, depth: 1 }
                transmute<Id, SendDispatch>(self.msgSend)(enc, self.sel("dispatchThreads:threadsPerThreadgroup:\0"), grid, size)
            }
            transmute<Id, SendVoid0>(self.msgSend)(enc, self.sel("endEncoding\0"))
            transmute<Id, SendVoid0>(self.msgSend)(cb, self.sel("commit\0"))
            transmute<Id, SendVoid0>(self.msgSend)(cb, self.sel("waitUntilCompleted\0"))
            let status = transmute<Id, SendUint0>(self.msgSend)(cb, self.sel("status\0"))
            if status == STATUS_ERROR {
                return Err(Error.Failed)
            }
            if threads > 0 {
                let raw = self.send0(errBuf, "contents\0") as *const uint32
                var rec: [uint32; 5] = [0, 0, 0, 0, 0]
                copyNonoverlapping(raw, &mut rec as *mut [uint32; 5] as *mut uint32, 5)
                if rec[0] != 0 {
                    return Err(decodePanic(kernel, &rec))
                }
            }
            Ok(())
        }
    }
}

/// Launches on Metal, opening it on the first launch.
@cfg(any(target_os = "macos", target_os = "ios"))
func metalLaunch(kernel: &KernelInfo, threads: uint, args: *const uint8) -> Result<()> {
    let lock = METAL.getOrInit(func() -> Mutex<Option<Metal>> { Mutex.new(unsafe { Metal.open() }) })
    var guard = lock.lock()
    match &mut *guard {
        Some(m) => unsafe {
            // The command buffer and encoder are autoreleased.
            let pool = (m.poolPush)()
            let r = m.run(kernel, threads, args)
            (m.poolPop)(pool)
            r
        }
        None => Err(Error.NoDevice)
    }
}
