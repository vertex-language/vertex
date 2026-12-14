// Launching kernels from the host (`proposed_vertex_gpu.md` §5.1).
//
// `saxpy.launchBlocking(n, (2.0, &x, &mut y))` type-checks the arguments
// against the kernel's parameters, then hands std's runtime a description of
// the kernel (its name, its parameters' layout, and the device code built
// beside the program) and a pointer to the arguments. The runtime is std's
// (`__vertex_gpu_launch`), as the panic handler is: `core` only describes.

package gpu

import { Result as CoreResult } from "core/result"
import { Display, Debug, Formatter, Result as FmtResult } from "core/fmt"

/// What went wrong with a launch.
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

implement Display for Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match self {
            Error.NoDevice => f.writeStr("no GPU available")
            Error.OutOfMemory => f.writeStr("the GPU is out of memory")
            Error.Unsupported(why) => {
                f.writeStr("this GPU can't run the kernel: ")?
                f.writeStr(why)
            }
            Error.Driver(step) => {
                f.writeStr("the GPU driver failed: ")?
                f.writeStr(step)
            }
            Error.Panic { kernel, location, thread, message } => {
                if location.isEmpty() {
                    write(f, "kernel `{}` panicked (thread {:?}): {}", kernel, thread, message)
                } else {
                    write(f, "kernel `{}` panicked at {} (thread {:?}): {}", kernel, location, thread, message)
                }
            }
            Error.Failed => f.writeStr("the kernel stopped early (a hardware or driver fault)")
        }
    }
}

implement Debug for Error {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match self {
            Error.NoDevice => f.writeStr("NoDevice")
            Error.OutOfMemory => f.writeStr("OutOfMemory")
            Error.Unsupported(why) => {
                f.writeStr("Unsupported(")?
                Debug.fmt(why, f)?
                f.writeStr(")")
            }
            Error.Driver(step) => {
                f.writeStr("Driver(")?
                Debug.fmt(step, f)?
                f.writeStr(")")
            }
            Error.Panic { kernel, location, thread, message } => {
                write(f, "Panic {{ kernel: {:?}, location: {:?}, thread: {:?}, message: {:?} }}", kernel, location, thread, message)
            }
            Error.Failed => f.writeStr("Failed")
        }
    }
}

/// A `kernel func`, named as a value: `saxpy.launchBlocking(...)`. The
/// compiler implements it for each kernel, and for nothing else; `Args` is
/// the kernel's parameters as a tuple.
@lang("gpuKernel")
public trait Kernel {
    /// The kernel's parameters, as a tuple: `(float32, &[float32], &mut [float32])`.
    type Args

    /// Runs the kernel on `threads` threads, one-dimensionally, and waits
    /// for it to finish. Slices are copied to the GPU before the launch,
    /// and `&mut` ones copied back after it. Kernels test `i < len`,
    /// because the last group of threads may run past the end.
    func launchBlocking(self, threads: uint, args: Self.Args) -> Result<()> {
        let info = KernelInfo {
            name: kernelName<Self>(),
            params: kernelParams<Self>(),
            groupSize: kernelGroupSize<Self>(),
            metal: metalModule(),
            cuda: cudaModule(),
            panics: kernelPanics(),
        }
        unsafe { launchHook(&info, threads, &args as *const Self.Args as *const uint8) }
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
    /// Packed table of `(location, message)` for 1-based GPU panic site IDs.
    public panics: &static [uint8]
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

@intrinsic("gpu_kernel_panics")
func kernelPanics() -> &static [uint8] { &NO_MODULE }

unsafe extern "Vertex" {
    /// std's runtime: launches `kernel` with the arguments at `args`, laid
    /// out as `kernel.params` says, and waits.
    @linkName("__vertex_gpu_launch")
    func launchHook(kernel: &KernelInfo, threads: uint, args: *const uint8) -> Result<()>
}
