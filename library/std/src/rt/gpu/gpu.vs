/// The GPU runtime behind `gpu.Kernel` (`proposed_vertex_gpu.md` §5–6):
/// `saxpy.launchBlocking(n, args)` in `core` ends here, in
/// `__vertex_gpu_launch`.
///
/// It finds a GPU the first time a kernel is launched, and keeps the device
/// and what it built (the program's module, each kernel's pipeline) for the
/// life of the process. On macOS and iOS that's Metal (`metal.vs`), on
/// Linux the NVIDIA driver (`cuda.vs`); other systems have no backend yet,
/// and a launch returns `Error.NoDevice`.
///
/// The GPU libraries are loaded with `dlopen`, never linked, so a program
/// starts on a machine without them.
package gpu

import { KernelInfo, Result, Error } from "core/gpu"

/// How a parameter is passed (`KernelInfo.params`).
const BYTES: uint = 0
const SLICE: uint = 1
const MUT_SLICE: uint = 2
const REF: uint = 3
const MUT_REF: uint = 4
const NOTHING: uint = 5
const INDIRECT: uint = 6

@unsafe(exportName = "__vertex_gpu_launch")
func launch(kernel: &KernelInfo, threads: uint, args: *const uint8) -> Result<()> {
    backendLaunch(kernel, threads, args)
}

@cfg(any(target_os = "macos", target_os = "ios"))
func backendLaunch(kernel: &KernelInfo, threads: uint, args: *const uint8) -> Result<()> {
    metalLaunch(kernel, threads, args)
}

@cfg(target_os = "linux")
func backendLaunch(kernel: &KernelInfo, threads: uint, args: *const uint8) -> Result<()> {
    cudaLaunch(kernel, threads, args)
}

@cfg(not(any(target_os = "macos", target_os = "ios", target_os = "linux")))
func backendLaunch(kernel: &KernelInfo, threads: uint, args: *const uint8) -> Result<()> {
    let _ = (kernel, threads, args)
    Err(Error.NoDevice)
}

/// One parameter of a launch, read from the argument tuple.
struct Param {
    kind: uint
    /// The value's bytes (`BYTES`, `INDIRECT`), or what a reference points
    /// at.
    data: *const uint8
    /// Bytes: the value's size, or the whole slice's.
    size: uint
    /// A slice's length in elements.
    len: uint
}

/// The parameters of `kernel`, read from the tuple at `args`.
unsafe func params(kernel: &KernelInfo, args: *const uint8) -> Vec<Param> {
    unsafe {
        var out: Vec<Param> = Vec.new()
        var i: uint = 0
        while i + 3 <= kernel.params.len() {
            let (kind, offset, size) = (kernel.params[i], kernel.params[i + 1], kernel.params[i + 2])
            let at = args.add(offset)
            let p = if kind == SLICE || kind == MUT_SLICE {
                // A slice is its data pointer, then its length.
                let data = *(at as *const *const uint8)
                let len = *(at.add(8) as *const uint)
                Param { kind: kind, data: data, size: len * size, len: len }
            } else if kind == REF || kind == MUT_REF {
                Param { kind: kind, data: *(at as *const *const uint8), size: size, len: 1 }
            } else {
                Param { kind: kind, data: at, size: size, len: 0 }
            }
            out.push(p)
            i += 3
        }
        out
    }
}
