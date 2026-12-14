// NVIDIA GPUs, through the CUDA driver API (`proposed_vertex_gpu.md` §6.2):
// `libcuda.so.1` comes with the NVIDIA driver and is loaded with `dlopen` on
// the first launch, so no CUDA toolkit is needed, and a program starts on
// machines without one. The driver compiles the program's PTX for the GPU
// it finds (and caches the result in `~/.nv/ComputeCache`).

package gpu

import { KernelInfo, Result, Error } from "core/gpu"
import { transmute } from "core/mem"
import { nullMut } from "core/ptr"
import { Mutex, OnceLock } from "std/sync"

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

/// `CUDA_SUCCESS`, and the errors a failed kernel leaves: an illegal address
/// (700), a trap (719, `CUDA_ERROR_LAUNCH_FAILED`), and the like.
const SUCCESS: c_int = 0

// The driver's handles and functions. Every call returns a `CUresult`.
type Handle = *mut c_void
type DevPtr = uint64
type CuInit = unsafe extern "C" func(uint32) -> c_int
type CuDeviceGet = unsafe extern "C" func(*mut c_int, c_int) -> c_int
type CuPrimaryCtxRetain = unsafe extern "C" func(*mut Handle, c_int) -> c_int
type CuCtxSetCurrent = unsafe extern "C" func(Handle) -> c_int
type CuCtxSynchronize = unsafe extern "C" func() -> c_int
type CuModuleLoadData = unsafe extern "C" func(*mut Handle, *const c_void) -> c_int
type CuModuleUnload = unsafe extern "C" func(Handle) -> c_int
type CuModuleGetFunction = unsafe extern "C" func(*mut Handle, Handle, *const uint8) -> c_int
type CuFuncGetAttribute = unsafe extern "C" func(*mut c_int, c_int, Handle) -> c_int
type CuMemAlloc = unsafe extern "C" func(*mut DevPtr, uint) -> c_int
type CuMemFree = unsafe extern "C" func(DevPtr) -> c_int
type CuMemcpyHtoD = unsafe extern "C" func(DevPtr, *const c_void, uint) -> c_int
type CuMemcpyDtoH = unsafe extern "C" func(*mut c_void, DevPtr, uint) -> c_int
type CuLaunchKernel = unsafe extern "C" func(Handle, uint32, uint32, uint32, uint32, uint32, uint32, uint32, Handle, *mut *mut c_void, *mut *mut c_void) -> c_int

/// What the runtime keeps between launches.
struct Cuda {
    setCurrent: CuCtxSetCurrent
    synchronize: CuCtxSynchronize
    moduleLoadData: CuModuleLoadData
    moduleUnload: CuModuleUnload
    moduleGetFunction: CuModuleGetFunction
    funcGetAttribute: CuFuncGetAttribute
    memAlloc: CuMemAlloc
    memFree: CuMemFree
    memcpyHtoD: CuMemcpyHtoD
    memcpyDtoH: CuMemcpyDtoH
    launchKernel: CuLaunchKernel
    /// The first GPU's primary context.
    context: Handle
    /// The program's module, and the PTX it was loaded from.
    module: Handle
    moduleFrom: *const uint8
    /// Whether a kernel has failed. CUDA's errors from a kernel (a trap,
    /// a bad address) are "sticky": the process can't use the GPU again.
    stopped: bool
    /// Each kernel's function and its largest block, by entry point name.
    functions: Vec<(&static string, Handle, uint)>
}

unsafe implement Send for Cuda {}
unsafe implement Sync for Cuda {}

static CUDA: OnceLock<Mutex<Option<Cuda>>> = OnceLock.new()

/// `Ok` if the driver call succeeded, else a driver error naming `what`.
func check(code: c_int, what: &static string) -> Result<()> {
    if code == SUCCESS { Ok(()) } else { Err(Error.Driver(what)) }
}

@cfg(target_os = "linux")
implement Cuda {
    /// Loads the driver and opens the first GPU. `None` if there's no
    /// driver or no GPU.
    unsafe func open() -> Option<Cuda> {
        unsafe {
            let lib = dlopenLinux("libcuda.so.1\0".asPtr(), RTLD_NOW_LINUX)
            if lib == nullMut<c_void>() {
                return None
            }
            let names = [
                "cuInit\0", "cuDeviceGet\0", "cuDevicePrimaryCtxRetain\0", "cuCtxSetCurrent\0",
                "cuCtxSynchronize\0", "cuModuleLoadData\0", "cuModuleUnload\0", "cuModuleGetFunction\0",
                "cuFuncGetAttribute\0", "cuMemAlloc_v2\0", "cuMemFree_v2\0", "cuMemcpyHtoD_v2\0",
                "cuMemcpyDtoH_v2\0", "cuLaunchKernel\0",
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
            var device: c_int = 0
            if transmute<Handle, CuDeviceGet>(f[1])(&mut device, 0) != SUCCESS {
                return None
            }
            var context: Handle = nullMut<c_void>()
            if transmute<Handle, CuPrimaryCtxRetain>(f[2])(&mut context, device) != SUCCESS {
                return None
            }
            Some(Cuda {
                setCurrent: transmute<Handle, CuCtxSetCurrent>(f[3]),
                synchronize: transmute<Handle, CuCtxSynchronize>(f[4]),
                moduleLoadData: transmute<Handle, CuModuleLoadData>(f[5]),
                moduleUnload: transmute<Handle, CuModuleUnload>(f[6]),
                moduleGetFunction: transmute<Handle, CuModuleGetFunction>(f[7]),
                funcGetAttribute: transmute<Handle, CuFuncGetAttribute>(f[8]),
                memAlloc: transmute<Handle, CuMemAlloc>(f[9]),
                memFree: transmute<Handle, CuMemFree>(f[10]),
                memcpyHtoD: transmute<Handle, CuMemcpyHtoD>(f[11]),
                memcpyDtoH: transmute<Handle, CuMemcpyDtoH>(f[12]),
                launchKernel: transmute<Handle, CuLaunchKernel>(f[13]),
                context: context,
                stopped: false,
                module: nullMut<c_void>(),
                moduleFrom: nullMut<uint8>() as *const uint8,
                functions: Vec.new(),
            })
        }
    }

    /// The module loaded from `ptx`, loaded on first use. The driver
    /// compiles the PTX here.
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

    /// The kernel `name`'s function, and the most threads a block of it
    /// may have.
    unsafe func function(&mut self, kernel: &KernelInfo) -> Result<(Handle, uint)> {
        unsafe {
            let m = self.module(kernel.cuda)?
            for (name, f, most) in self.functions.iter() {
                if *name == kernel.name {
                    return Ok((*f, *most))
                }
            }
            // The driver wants the name as a C string.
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

    /// Device memory holding a copy of `size` bytes at `data` (at least one
    /// byte: the driver makes no empty allocations).
    unsafe func upload(&self, data: *const uint8, size: uint) -> Result<DevPtr> {
        unsafe {
            var d: DevPtr = 0
            let n = if size == 0 { 1 } else { size }
            check((self.memAlloc)(&mut d, n), "allocating device memory (cuMemAlloc)")?
            if size > 0 {
                if let Err(e) = check((self.memcpyHtoD)(d, data as *const c_void, size), "copying to the GPU (cuMemcpyHtoD)") {
                    let _ = (self.memFree)(d)
                    return Err(e)
                }
            }
            Ok(d)
        }
    }

    /// Runs `kernel` on `threads` threads and waits; copies `&mut`
    /// parameters back.
    unsafe func run(&mut self, kernel: &KernelInfo, threads: uint, args: *const uint8) -> Result<()> {
        unsafe {
            if self.stopped {
                return Err(Error.Driver("an earlier kernel failed, and CUDA can't use the GPU again in this process"))
            }
            check((self.setCurrent)(self.context), "making the GPU's context current (cuCtxSetCurrent)")?
            let (f, most) = self.function(kernel)?
            let ps = params(kernel, args)
            // The device copies of the parameters that need one, by index.
            var memory: Vec<(uint, DevPtr)> = Vec.new()
            var failed: Option<Error> = None
            for (i, p) in ps.iter().enumerate() {
                if p.kind == SLICE || p.kind == MUT_SLICE || p.kind == REF || p.kind == MUT_REF || p.kind == INDIRECT {
                    match self.upload(p.data, p.size) {
                        Ok(d) => memory.push((i, d))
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
                match self.upload(&errInit as *const [uint32; 5] as *const uint8, 20) {
                    Ok(d) => errDev = d
                    Err(e) => failed = Some(e)
                }
            }
            if failed.isNone() {
                failed = self.launch(kernel, f, most, kernel.groupSize, &ps, &memory, errDev, threads).err()
            }
            if failed.isNone() {
                // Copy the `&mut` parameters back.
                for (i, d) in memory.iter() {
                    let p = &ps[*i]
                    if (p.kind == MUT_SLICE || p.kind == MUT_REF) && p.size > 0 && failed.isNone() {
                        failed = check((self.memcpyDtoH)(p.data as *mut c_void, *d, p.size), "copying from the GPU (cuMemcpyDtoH)").err()
                    }
                }
            }
            if errDev != 0 {
                let _ = (self.memFree)(errDev)
            }
            for (_, d) in memory.iter() {
                let _ = (self.memFree)(*d)
            }
            if let Some(Error.Failed) = failed {
                self.stopped = true
            }
            match failed {
                Some(e) => Err(e)
                None => Ok(())
            }
        }
    }

    /// Launches in blocks of the kernel's `@groupSize`, or up to 256
    /// threads, and waits.
    unsafe func launch(&self, kernel: &KernelInfo, f: Handle, most: uint, groupSize: uint, ps: &Vec<Param>, memory: &Vec<(uint, DevPtr)>, errDev: DevPtr, threads: uint) -> Result<()> {
        unsafe {
            if threads == 0 {
                return Ok(())
            }
            // `cuLaunchKernel` takes a pointer to each parameter's value: a
            // value's own bytes, a buffer's device address, a slice's
            // address and then its length. The addresses and lengths live
            // in `words`, filled before any pointer into it is taken.
            var words: Vec<uint64> = Vec.new()
            var next: uint = 0
            for p in ps.iter() {
                if p.kind == SLICE || p.kind == MUT_SLICE {
                    let (_, d) = memory[next]
                    next += 1
                    words.push(d)
                    words.push(p.len as uint64)
                } else if p.kind == REF || p.kind == MUT_REF || p.kind == INDIRECT {
                    let (_, d) = memory[next]
                    next += 1
                    words.push(d)
                }
            }
            // The trailing per-launch error record device pointer.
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
            if groupSize > most {
                return Err(Error.Unsupported("the kernel's @groupSize is larger than this GPU runs it with"))
            }
            let block = if groupSize > 0 { groupSize } else if most < 256 { most } else { 256 }
            let blocks = (threads + block - 1) / block
            if blocks > 2147483647 {
                return Err(Error.Unsupported("more threads than CUDA can launch in one dimension"))
            }
            check((self.launchKernel)(f, blocks as uint32, 1, 1, block as uint32, 1, 1, 0, nullMut<c_void>(), values.asMutPtr(), nullMut<*mut c_void>()), "launching the kernel (cuLaunchKernel)")?
            // An error here is a hardware fault (e.g. an illegal address in
            // unsafe code). A Vertex panic claims the error record and exits
            // cleanly, so synchronize succeeds and we read the record below.
            if (self.synchronize)() != SUCCESS {
                return Err(Error.Failed)
            }
            var rec: [uint32; 5] = [0, 0, 0, 0, 0]
            check((self.memcpyDtoH)(&mut rec as *mut [uint32; 5] as *mut c_void, errDev, 20), "reading the kernel's error record (cuMemcpyDtoH)")?
            if rec[0] != 0 {
                return Err(decodePanic(kernel, &rec))
            }
            Ok(())
        }
    }
}

/// Launches on the first NVIDIA GPU, opening the driver on the first
/// launch.
@cfg(target_os = "linux")
func cudaLaunch(kernel: &KernelInfo, threads: uint, args: *const uint8) -> Result<()> {
    let lock = CUDA.getOrInit(func() -> Mutex<Option<Cuda>> { Mutex.new(unsafe { Cuda.open() }) })
    var guard = lock.lock()
    match &mut *guard {
        Some(c) => unsafe { c.run(kernel, threads, args) }
        None => Err(Error.NoDevice)
    }
}
