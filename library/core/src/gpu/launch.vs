// Launching kernels from the host (`proposed_vertex_gpu.md` §5.1).
//
// `saxpy.launchBlocking(n, (2.0, &x, &mut y))` and
// `saxpy.on(&device).launch(grid, (2.0, &x, &mut y)).await` type-check the
// arguments against the kernel's parameters (accepting slices, `&Vec<T>`,
// `&[T; N]`, and `&gpu.Buffer<T>`), pack each argument into `PackedArg`,
// and hand std's runtime the kernel description and packed arguments.

package gpu

import { Result as CoreResult } from "core/result"
import { Display, Debug, Formatter, Error as FmtError } from "core/fmt"
import { Error as CoreError } from "core/error"
import { Copy, Unpin } from "core/marker"
import { Clone } from "core/clone"
import { Future } from "core/future"
import { Pin } from "core/pin"
import { Context, Poll, Waker } from "core/task"
import { Drop } from "core/ops"
import { sizeOf } from "core/mem"
import { null } from "core/ptr"

/// What went wrong with a GPU operation or launch.
public enum Error {
    /// No GPU this program can use.
    NoDevice
    /// The GPU ran out of memory.
    OutOfMemory
    /// The GPU can't run this kernel, and why.
    Unsupported(&static string)
    /// The GPU driver refused: the step that failed.
    Driver(&static string)
    /// A thread in the kernel panicked (a bounds check, integer division by
    /// zero, overflow, `unwrap`, or `panic(...)`).
    Panic {
        kernel: &static string
        location: &static string
        thread: Dim3
        message: &static string
    }
    /// The GPU stopped the kernel with a hardware or driver fault.
    Failed
}

/// The result of a GPU operation.
public type Result<T> = CoreResult<T, Error>

implement CoreError for Error {}

implement Display for Error {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match self {
            Error.NoDevice => f.writeStr("no GPU available")?
            Error.OutOfMemory => f.writeStr("the GPU is out of memory")?
            Error.Unsupported(why) => {
                f.writeStr("this GPU can't run the kernel: ")?
                f.writeStr(why)?
            }
            Error.Driver(step) => {
                f.writeStr("the GPU driver failed: ")?
                f.writeStr(step)?
            }
            Error.Panic { kernel, location, thread, message } => {
                if location.isEmpty() {
                    write(f, "kernel `{}` panicked (thread {:?}): {}", kernel, thread, message)?
                } else {
                    write(f, "kernel `{}` panicked at {} (thread {:?}): {}", kernel, location, thread, message)?
                }
            }
            Error.Failed => f.writeStr("the kernel stopped early (a hardware or driver fault)")?
        }
    }
}

implement Debug for Error {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match self {
            Error.NoDevice => f.writeStr("NoDevice")?
            Error.OutOfMemory => f.writeStr("OutOfMemory")?
            Error.Unsupported(why) => {
                f.writeStr("Unsupported(")?
                Debug.fmt(why, f)?
                f.writeStr(")")?
            }
            Error.Driver(step) => {
                f.writeStr("Driver(")?
                Debug.fmt(step, f)?
                f.writeStr(")")?
            }
            Error.Panic { kernel, location, thread, message } => {
                write(f, "Panic {{ kernel: {:?}, location: {:?}, thread: {:?}, message: {:?} }}", kernel, location, thread, message)?
            }
            Error.Failed => f.writeStr("Failed")?
        }
    }
}

/// How a `PackedArg` carries its value to std's runtime.
public const ARG_BY_PARAM: uint = 0
public const ARG_HOST_SLICE: uint = 1
public const ARG_DEVICE_BUFFER: uint = 2

/// One argument of a kernel launch, packed for std's runtime.
public struct PackedArg {
    /// `ARG_BY_PARAM` (interpret `ptrOrHandle` according to `KernelInfo.params`),
    /// `ARG_HOST_SLICE` (host slice pointer + length), or `ARG_DEVICE_BUFFER`
    /// (device buffer handle + byte offset + length).
    public kind: uint
    /// Pointer to host bytes/value, or backend device buffer handle.
    public ptrOrHandle: uint64
    /// Byte offset inside a device buffer.
    public offset: uint
    /// Byte size of an element (for slices/buffers) or value.
    public size: uint
    /// Element count (for slices/buffers).
    public len: uint
    /// Bit 0 = mutable (`&mut`).
    public flags: uint
    /// Buffer tracking ID for pending-work synchronization (0 if not a `Buffer`).
    public bufferId: uint64
}

implement Copy for PackedArg {}

implement Clone for PackedArg {
    func clone(&self) -> PackedArg { *self }
}

implement PackedArg {
    public func empty() -> PackedArg {
        PackedArg {
            kind: ARG_BY_PARAM,
            ptrOrHandle: 0,
            offset: 0,
            size: 0,
            len: 0,
            flags: 0,
            bufferId: 0,
        }
    }

    public func hostSlice(ptr: *const uint8, len: uint, elemSize: uint, mutable: bool) -> PackedArg {
        PackedArg {
            kind: ARG_HOST_SLICE,
            ptrOrHandle: ptr as uint64,
            offset: 0,
            size: elemSize,
            len: len,
            flags: if mutable { 1 } else { 0 },
            bufferId: 0,
        }
    }

    public func deviceBuffer(handle: uint64, offset: uint, len: uint, elemSize: uint, mutable: bool, bufferId: uint64) -> PackedArg {
        PackedArg {
            kind: ARG_DEVICE_BUFFER,
            ptrOrHandle: handle,
            offset: offset,
            size: elemSize,
            len: len,
            flags: if mutable { 1 } else { 0 },
            bufferId: bufferId,
        }
    }
}

/// A host value that can be passed for a kernel parameter of type `P`.
///
/// Every type `P` matches itself; `&Vec<T>`, `&[T; N]`, `&gpu.Buffer<T>`,
/// and `gpu.BufferSlice<T>` also match `&[T]` (and their `&mut` forms match
/// `&mut [T]`).
public trait KernelArg<P> {
    func packArg(&self) -> PackedArg
}

implement<T> KernelArg<T> for T {
    func packArg(&self) -> PackedArg {
        PackedArg {
            kind: ARG_BY_PARAM,
            ptrOrHandle: (self as *const T) as uint64,
            offset: 0,
            size: sizeOf<T>(),
            len: 0,
            flags: 0,
            bufferId: 0,
        }
    }
}

implement<a, T, const N: uint> KernelArg<&a [T]> for &a [T; N] {
    func packArg(&self) -> PackedArg {
        PackedArg.hostSlice((&(*self)[..]).asPtr() as *const uint8, N, sizeOf<T>(), false)
    }
}

implement<a, T, const N: uint> KernelArg<&a mut [T]> for &a mut [T; N] {
    func packArg(&self) -> PackedArg {
        PackedArg.hostSlice((&(*self)[..]).asPtr() as *const uint8, N, sizeOf<T>(), true)
    }
}

/// A tuple of host arguments matching a kernel's parameter tuple `Ps`.
public trait LaunchArgs<Ps> {
    func argCount() -> uint
    func packAll(&self, out: &mut [PackedArg])
}

implement LaunchArgs<()> for () {
    func argCount() -> uint { 0 }
    func packAll(&self, _out: &mut [PackedArg]) {}
}

implement<A0, P0> LaunchArgs<(P0,)> for (A0,) where A0: KernelArg<P0> {
    func argCount() -> uint { 1 }
    func packAll(&self, out: &mut [PackedArg]) {
        out[0] = KernelArg<P0>.packArg(&self.0)
    }
}

implement<A0, A1, P0, P1> LaunchArgs<(P0, P1)> for (A0, A1)
where
    A0: KernelArg<P0>,
    A1: KernelArg<P1>,
{
    func argCount() -> uint { 2 }
    func packAll(&self, out: &mut [PackedArg]) {
        out[0] = KernelArg<P0>.packArg(&self.0)
        out[1] = KernelArg<P1>.packArg(&self.1)
    }
}

implement<A0, A1, A2, P0, P1, P2> LaunchArgs<(P0, P1, P2)> for (A0, A1, A2)
where
    A0: KernelArg<P0>,
    A1: KernelArg<P1>,
    A2: KernelArg<P2>,
{
    func argCount() -> uint { 3 }
    func packAll(&self, out: &mut [PackedArg]) {
        out[0] = KernelArg<P0>.packArg(&self.0)
        out[1] = KernelArg<P1>.packArg(&self.1)
        out[2] = KernelArg<P2>.packArg(&self.2)
    }
}

implement<A0, A1, A2, A3, P0, P1, P2, P3> LaunchArgs<(P0, P1, P2, P3)> for (A0, A1, A2, A3)
where
    A0: KernelArg<P0>,
    A1: KernelArg<P1>,
    A2: KernelArg<P2>,
    A3: KernelArg<P3>,
{
    func argCount() -> uint { 4 }
    func packAll(&self, out: &mut [PackedArg]) {
        out[0] = KernelArg<P0>.packArg(&self.0)
        out[1] = KernelArg<P1>.packArg(&self.1)
        out[2] = KernelArg<P2>.packArg(&self.2)
        out[3] = KernelArg<P3>.packArg(&self.3)
    }
}

implement<A0, A1, A2, A3, A4, P0, P1, P2, P3, P4> LaunchArgs<(P0, P1, P2, P3, P4)> for (A0, A1, A2, A3, A4)
where
    A0: KernelArg<P0>,
    A1: KernelArg<P1>,
    A2: KernelArg<P2>,
    A3: KernelArg<P3>,
    A4: KernelArg<P4>,
{
    func argCount() -> uint { 5 }
    func packAll(&self, out: &mut [PackedArg]) {
        out[0] = KernelArg<P0>.packArg(&self.0)
        out[1] = KernelArg<P1>.packArg(&self.1)
        out[2] = KernelArg<P2>.packArg(&self.2)
        out[3] = KernelArg<P3>.packArg(&self.3)
        out[4] = KernelArg<P4>.packArg(&self.4)
    }
}

implement<A0, A1, A2, A3, A4, A5, P0, P1, P2, P3, P4, P5> LaunchArgs<(P0, P1, P2, P3, P4, P5)> for (A0, A1, A2, A3, A4, A5)
where
    A0: KernelArg<P0>,
    A1: KernelArg<P1>,
    A2: KernelArg<P2>,
    A3: KernelArg<P3>,
    A4: KernelArg<P4>,
    A5: KernelArg<P5>,
{
    func argCount() -> uint { 6 }
    func packAll(&self, out: &mut [PackedArg]) {
        out[0] = KernelArg<P0>.packArg(&self.0)
        out[1] = KernelArg<P1>.packArg(&self.1)
        out[2] = KernelArg<P2>.packArg(&self.2)
        out[3] = KernelArg<P3>.packArg(&self.3)
        out[4] = KernelArg<P4>.packArg(&self.4)
        out[5] = KernelArg<P5>.packArg(&self.5)
    }
}

implement<A0, A1, A2, A3, A4, A5, A6, P0, P1, P2, P3, P4, P5, P6> LaunchArgs<(P0, P1, P2, P3, P4, P5, P6)> for (A0, A1, A2, A3, A4, A5, A6)
where
    A0: KernelArg<P0>,
    A1: KernelArg<P1>,
    A2: KernelArg<P2>,
    A3: KernelArg<P3>,
    A4: KernelArg<P4>,
    A5: KernelArg<P5>,
    A6: KernelArg<P6>,
{
    func argCount() -> uint { 7 }
    func packAll(&self, out: &mut [PackedArg]) {
        out[0] = KernelArg<P0>.packArg(&self.0)
        out[1] = KernelArg<P1>.packArg(&self.1)
        out[2] = KernelArg<P2>.packArg(&self.2)
        out[3] = KernelArg<P3>.packArg(&self.3)
        out[4] = KernelArg<P4>.packArg(&self.4)
        out[5] = KernelArg<P5>.packArg(&self.5)
        out[6] = KernelArg<P6>.packArg(&self.6)
    }
}

implement<A0, A1, A2, A3, A4, A5, A6, A7, P0, P1, P2, P3, P4, P5, P6, P7> LaunchArgs<(P0, P1, P2, P3, P4, P5, P6, P7)> for (A0, A1, A2, A3, A4, A5, A6, A7)
where
    A0: KernelArg<P0>,
    A1: KernelArg<P1>,
    A2: KernelArg<P2>,
    A3: KernelArg<P3>,
    A4: KernelArg<P4>,
    A5: KernelArg<P5>,
    A6: KernelArg<P6>,
    A7: KernelArg<P7>,
{
    func argCount() -> uint { 8 }
    func packAll(&self, out: &mut [PackedArg]) {
        out[0] = KernelArg<P0>.packArg(&self.0)
        out[1] = KernelArg<P1>.packArg(&self.1)
        out[2] = KernelArg<P2>.packArg(&self.2)
        out[3] = KernelArg<P3>.packArg(&self.3)
        out[4] = KernelArg<P4>.packArg(&self.4)
        out[5] = KernelArg<P5>.packArg(&self.5)
        out[6] = KernelArg<P6>.packArg(&self.6)
        out[7] = KernelArg<P7>.packArg(&self.7)
    }
}

implement<A0, A1, A2, A3, A4, A5, A6, A7, A8, P0, P1, P2, P3, P4, P5, P6, P7, P8> LaunchArgs<(P0, P1, P2, P3, P4, P5, P6, P7, P8)> for (A0, A1, A2, A3, A4, A5, A6, A7, A8)
where
    A0: KernelArg<P0>,
    A1: KernelArg<P1>,
    A2: KernelArg<P2>,
    A3: KernelArg<P3>,
    A4: KernelArg<P4>,
    A5: KernelArg<P5>,
    A6: KernelArg<P6>,
    A7: KernelArg<P7>,
    A8: KernelArg<P8>,
{
    func argCount() -> uint { 9 }
    func packAll(&self, out: &mut [PackedArg]) {
        out[0] = KernelArg<P0>.packArg(&self.0)
        out[1] = KernelArg<P1>.packArg(&self.1)
        out[2] = KernelArg<P2>.packArg(&self.2)
        out[3] = KernelArg<P3>.packArg(&self.3)
        out[4] = KernelArg<P4>.packArg(&self.4)
        out[5] = KernelArg<P5>.packArg(&self.5)
        out[6] = KernelArg<P6>.packArg(&self.6)
        out[7] = KernelArg<P7>.packArg(&self.7)
        out[8] = KernelArg<P8>.packArg(&self.8)
    }
}

/// Something a kernel can launch onto: a `gpu.Device` (its default queue)
/// or a `gpu.Queue`.
public trait LaunchTarget {
    /// Internal runtime queue handle (0 = default device's default queue).
    func targetQueueHandle(&self) -> uint64
}

/// A kernel bound to a specific `gpu.Device` or `gpu.Queue` via `k.on(&dev)`.
public struct BoundKernel<K: Kernel> {
    kernel: K
    queueHandle: uint64
}

implement<K: Kernel> BoundKernel<K> {
    /// Runs the kernel on this device or queue and waits for it to finish.
    public func launchBlocking<G: IntoGrid, A: LaunchArgs<K.Args>>(self, grid: G, args: A) -> error<Error> {
        let info = K.kernelInfo(&self.kernel)
        let g = grid.intoGrid()
        var packed: [PackedArg; 10] = [
            PackedArg.empty(), PackedArg.empty(), PackedArg.empty(), PackedArg.empty(),
            PackedArg.empty(), PackedArg.empty(), PackedArg.empty(), PackedArg.empty(),
            PackedArg.empty(), PackedArg.empty(),
        ]
        let count = A.argCount()
        args.packAll(&mut packed)
        unsafe { launchHook(&info, self.queueHandle, &g, packed.asPtr(), count)? }
    }

    /// Enqueues the kernel on this device or queue and returns a future that
    /// submits on first poll and resolves when the GPU finishes.
    public func launch<G: IntoGrid, A: LaunchArgs<K.Args>>(self, grid: G, args: A) -> Launch<K.Args, A> {
        Launch {
            info: K.kernelInfo(&self.kernel),
            queueHandle: self.queueHandle,
            grid: grid.intoGrid(),
            args: args,
            pending: 0,
        }
    }
}

/// Future returned by `k.launch(grid, args)` (`proposed_vertex_gpu.md` §5.1).
///
/// Submission happens on the first poll, so a launch that is never awaited
/// never runs. Dropping a submitted launch waits for the GPU to finish.
@mustUse("a GPU launch does nothing unless awaited")
public struct Launch<Ps, A: LaunchArgs<Ps>> {
    info: KernelInfo
    queueHandle: uint64
    grid: Grid
    args: A
    /// `0` = not yet submitted, `1` = completed, `> 1` = runtime pending handle.
    pending: uint64
}

implement<Ps, A: LaunchArgs<Ps>> Unpin for Launch<Ps, A> {}

implement<Ps, A: LaunchArgs<Ps>> Future for Launch<Ps, A> {
    type Output = Result<()>

    func poll(self: Pin<&mut Self>, cx: &mut Context) -> Poll<Result<()>> {
        let this = unsafe { self.getUncheckedMut() }
        if this.pending == 0 {
            var packed: [PackedArg; 10] = [
                PackedArg.empty(), PackedArg.empty(), PackedArg.empty(), PackedArg.empty(),
                PackedArg.empty(), PackedArg.empty(), PackedArg.empty(), PackedArg.empty(),
                PackedArg.empty(), PackedArg.empty(),
            ]
            let count = A.argCount()
            this.args.packAll(&mut packed)
            var handle: uint64 = 0
            match unsafe { submitHook(&this.info, this.queueHandle, &this.grid, packed.asPtr(), count, &mut handle) } {
                CoreResult.Ok(()) => {
                    if handle == 0 {
                        this.pending = 1
                        return Poll.Ready(CoreResult.Ok(()))
                    }
                    this.pending = handle
                    if cx.waker().willWake(&Waker.noop()) {
                        return Poll.Pending
                    }
                }
                CoreResult.Err(e) => {
                    this.pending = 1
                    return Poll.Ready(CoreResult.Err(e))
                }
            }
        }
        if this.pending == 1 {
            return Poll.Ready(CoreResult.Ok(()))
        }
        var done: bool = false
        let res = unsafe { pollHook(this.pending, cx.waker() as *const Waker, &mut done) }
        if done {
            this.pending = 1
            Poll.Ready(res)
        } else {
            Poll.Pending
        }
    }
}

implement<Ps, A: LaunchArgs<Ps>> Drop for Launch<Ps, A> {
    func drop(&mut self) {
        if self.pending > 1 {
            let h = self.pending
            self.pending = 1
            unsafe { dropHook(h) }
        }
    }
}

/// A `kernel func`, named as a value: `saxpy.launchBlocking(...)` or
/// `saxpy.launch(...).await`. The compiler implements it for each kernel,
/// and for nothing else; `Args` is the kernel's parameters as a tuple.
@lang("gpuKernel")
public trait Kernel {
    /// The kernel's parameters, as a tuple: `(float32, &[float32], &mut [float32])`.
    type Args

    /// The compiler-generated descriptor for this kernel.
    func kernelInfo(&self) -> KernelInfo {
        KernelInfo {
            name: kernelName<Self>(),
            params: kernelParams<Self>(),
            groupSize: kernelGroupSize<Self>(),
            metal: metalModule(),
            cuda: cudaModule(),
            hip: hipModule(),
            hipFamilies: kernelHipFamilies<Self>(),
            panics: kernelPanics(),
            cpuEntry: kernelCpuEntry<Self>(),
            cpuFrameSize: kernelCpuFrameSize<Self>(),
            cpuGroupBytes: kernelCpuGroupBytes<Self>(),
        }
    }

    /// Binds this kernel to a `gpu.Device` or `gpu.Queue`.
    func on<T: LaunchTarget>(self, target: &T) -> BoundKernel<Self> {
        BoundKernel {
            kernel: self,
            queueHandle: target.targetQueueHandle(),
        }
    }

    /// Runs the kernel on `grid` on the default device and waits for it to
    /// finish. Slices are copied to the GPU before the launch, and `&mut`
    /// ones copied back after it; `gpu.Buffer<T>` arguments stay on the GPU.
    func launchBlocking<G: IntoGrid, A: LaunchArgs<Self.Args>>(self, grid: G, args: A) -> error<Error> {
        let info = self.kernelInfo()
        let g = grid.intoGrid()
        var packed: [PackedArg; 10] = [
            PackedArg.empty(), PackedArg.empty(), PackedArg.empty(), PackedArg.empty(),
            PackedArg.empty(), PackedArg.empty(), PackedArg.empty(), PackedArg.empty(),
            PackedArg.empty(), PackedArg.empty(),
        ]
        let count = A.argCount()
        args.packAll(&mut packed)
        unsafe { launchHook(&info, 0, &g, packed.asPtr(), count)? }
    }

    /// Enqueues the kernel on the default device and returns a future that
    /// submits on first poll and resolves when the GPU finishes.
    func launch<G: IntoGrid, A: LaunchArgs<Self.Args>>(self, grid: G, args: A) -> Launch<Self.Args, A> {
        Launch {
            info: self.kernelInfo(),
            queueHandle: 0,
            grid: grid.intoGrid(),
            args: args,
            pending: 0,
        }
    }
}

/// One kernel, as the runtime sees it. Built by the compiler.
public struct KernelInfo {
    /// The kernel's entry point in the device code.
    public name: &static string
    /// For each parameter, three numbers: how it is passed (0: its bytes;
    /// 1: `&[T]`, a buffer and then its length; 2: `&mut [T]`, copied
    /// back; 3: `&T`; 4: `&mut T`, copied back; 5: nothing, zero-sized;
    /// 6: a struct passed by reference, as a read-only buffer), its offset
    /// in the argument tuple, and its size (an element's, for a slice).
    public params: &static [uint]
    /// Threads per group from `@groupSize(N)`, or `0` for the runtime's
    /// choice.
    public groupSize: uint
    /// The program's `.metallib`, holding every kernel; empty if none.
    public metal: &static [uint8]
    /// The program's PTX, NUL-terminated, holding every kernel; empty if
    /// none.
    public cuda: &static [uint8]
    /// The program's AMD code objects, one for each family, with their
    /// panic tables, in one blob (std's `hip.vs` reads it); empty if none.
    public hip: &static [uint8]
    /// The AMD families whose code object holds this kernel, a bit for
    /// each (bit 0: RDNA3, `gfx11`; 1: RDNA4, `gfx12`; 2: CDNA3, `gfx9-4`).
    /// On another, the kernel runs on the CPU.
    public hipFamilies: uint
    /// Packed table of `(location, message)` for 1-based GPU panic site IDs.
    public panics: &static [uint8]
    /// Host CPU fallback entry point (`unsafe extern "C" func(*mut uint8, *const *const uint8, int32) -> int32`).
    public cpuEntry: *const c_void
    /// Per-thread MIR local frame size in bytes (0 = no barriers/subgroups, fast-path loop).
    public cpuFrameSize: uint
    /// Per-workgroup `group var` buffer size in bytes for the CPU fallback.
    public cpuGroupBytes: uint
}

@intrinsic("gpu_kernel_name")
func kernelName<K>() -> &static string { "" }

// The bodies run only where the compiler doesn't build kernels (the
// interpreter): no parameters, and no device code.
static NO_PARAMS: [uint; 0] = []
static NO_MODULE: [uint8; 0] = []

@intrinsic("gpu_kernel_group_size")
func kernelGroupSize<K>() -> uint { 0 }

@intrinsic("gpu_kernel_params")
func kernelParams<K>() -> &static [uint] { &NO_PARAMS }

@intrinsic("gpu_kernel_module_metal")
func metalModule() -> &static [uint8] { &NO_MODULE }

@intrinsic("gpu_kernel_module_cuda")
func cudaModule() -> &static [uint8] { &NO_MODULE }

@intrinsic("gpu_kernel_module_hip")
func hipModule() -> &static [uint8] { &NO_MODULE }

@intrinsic("gpu_kernel_hip_families")
func kernelHipFamilies<K>() -> uint { 0 }

@intrinsic("gpu_kernel_panics")
func kernelPanics() -> &static [uint8] { &NO_MODULE }

@intrinsic("gpu_kernel_cpu_entry")
func kernelCpuEntry<K>() -> *const c_void { null<c_void>() }

@intrinsic("gpu_kernel_cpu_frame_size")
func kernelCpuFrameSize<K>() -> uint { 0 }

@intrinsic("gpu_kernel_cpu_group_bytes")
func kernelCpuGroupBytes<K>() -> uint { 0 }

unsafe extern "Vertex" {
    /// std's runtime: launches `kernel` synchronously on `queue` (0 = default).
    @linkName("__vertex_gpu_launch")
    func launchHook(kernel: &KernelInfo, queue: uint64, grid: &Grid, args: *const PackedArg, argCount: uint) -> error<Error>

    /// std's runtime: submits `kernel` asynchronously on `queue`, returning a
    /// pending handle in `outHandle` (0 if already finished, e.g. empty grid).
    @linkName("__vertex_gpu_submit")
    func submitHook(kernel: &KernelInfo, queue: uint64, grid: &Grid, args: *const PackedArg, argCount: uint, outHandle: *mut uint64) -> error<Error>

    /// std's runtime: polls a submitted launch, registering `waker` if pending.
    @linkName("__vertex_gpu_poll")
    func pollHook(handle: uint64, waker: *const Waker, outDone: *mut bool) -> error<Error>

    /// std's runtime: waits for and cleans up a dropped submitted launch.
    @linkName("__vertex_gpu_drop")
    func dropHook(handle: uint64)
}
