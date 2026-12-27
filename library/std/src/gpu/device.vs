/// Host-side GPU API (`std/gpu`, merged with `core/gpu`, `proposed_vertex_gpu.md` §5):
/// devices, queues, events, buffers, and async kernel launches.
package gpu

import { Plain, Error, LaunchTarget } from "core/gpu"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { sizeOf } from "core/mem"
import { null } from "core/ptr"
import { String } from "alloc/string"
import { Vec } from "alloc/vec"
import {
    DeviceDesc, BACKEND_METAL, BACKEND_CUDA, BACKEND_HIP, BACKEND_VULKAN, BACKEND_CPU,
    rtDevices, rtDefaultDevice, rtDefaultQueueHandle, rtCreateQueue, rtAllocBuffer,
} from "std/rt/gpu"

/// Which GPU API drives a `Device`.
public enum Backend {
    Metal
    Cuda
    Hip
    Vulkan
    Cpu
}

implement Copy for Backend {}

implement Clone for Backend {
    func clone(&self) -> Backend { *self }
}

implement PartialEq<Backend> for Backend {
    func eq(&self, other: &Backend) -> bool {
        match (self, other) {
            (Backend.Metal, Backend.Metal) => true
            (Backend.Cuda, Backend.Cuda) => true
            (Backend.Hip, Backend.Hip) => true
            (Backend.Vulkan, Backend.Vulkan) => true
            (Backend.Cpu, Backend.Cpu) => true
            _ => false
        }
    }
}

implement Eq for Backend {}

implement Debug for Backend {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match self {
            Backend.Metal => f.writeStr("Metal")?
            Backend.Cuda => f.writeStr("Cuda")?
            Backend.Hip => f.writeStr("Hip")?
            Backend.Vulkan => f.writeStr("Vulkan")?
            Backend.Cpu => f.writeStr("Cpu")?
        }
    }
}

implement Display for Backend {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Debug.fmt(self, f)?
    }
}

func backendFromTag(tag: uint) -> Backend {
    if tag == BACKEND_METAL {
        Backend.Metal
    } else if tag == BACKEND_CUDA {
        Backend.Cuda
    } else if tag == BACKEND_HIP {
        Backend.Hip
    } else if tag == BACKEND_VULKAN {
        Backend.Vulkan
    } else {
        Backend.Cpu
    }
}

/// Optional hardware features queryable through `device.supports(...)`.
public enum Feature {
    Float64
    Float16
    Bfloat16
    Subgroups
    UnifiedMemory
}

implement Copy for Feature {}

implement Clone for Feature {
    func clone(&self) -> Feature { *self }
}

implement PartialEq<Feature> for Feature {
    func eq(&self, other: &Feature) -> bool {
        match (self, other) {
            (Feature.Float64, Feature.Float64) => true
            (Feature.Float16, Feature.Float16) => true
            (Feature.Bfloat16, Feature.Bfloat16) => true
            (Feature.Subgroups, Feature.Subgroups) => true
            (Feature.UnifiedMemory, Feature.UnifiedMemory) => true
            _ => false
        }
    }
}

implement Eq for Feature {}

implement Debug for Feature {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match self {
            Feature.Float64 => f.writeStr("Float64")?
            Feature.Float16 => f.writeStr("Float16")?
            Feature.Bfloat16 => f.writeStr("Bfloat16")?
            Feature.Subgroups => f.writeStr("Subgroups")?
            Feature.UnifiedMemory => f.writeStr("UnifiedMemory")?
        }
    }
}

/// Hardware limits reported by `device.limits()`.
public struct Limits {
    /// Maximum threads in one workgroup (`@groupSize`).
    public maxGroupSize: uint
    /// Maximum bytes of `group var` memory per workgroup.
    public maxGroupMemory: uint
    /// Lanes per subgroup (warp / SIMD-group).
    public subgroupSize: uint
}

implement Copy for Limits {}

implement Clone for Limits {
    func clone(&self) -> Limits { *self }
}

implement Debug for Limits {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        write(f, "Limits {{ maxGroupSize: {}, maxGroupMemory: {}, subgroupSize: {} }}", self.maxGroupSize, self.maxGroupMemory, self.subgroupSize)?
    }
}

/// A handle to a GPU device (`proposed_vertex_gpu.md` §5.2).
public struct Device {
    index: uint
    name: String
    backend: Backend
    memory: uint64
    limits: Limits
    supportsFloat64: bool
    supportsFloat16: bool
    supportsBfloat16: bool
    unifiedMemory: bool
}

implement Clone for Device {
    func clone(&self) -> Device {
        Device {
            index: self.index,
            name: Clone.clone(&self.name),
            backend: self.backend,
            memory: self.memory,
            limits: self.limits,
            supportsFloat64: self.supportsFloat64,
            supportsFloat16: self.supportsFloat16,
            supportsBfloat16: self.supportsBfloat16,
            unifiedMemory: self.unifiedMemory,
        }
    }
}

implement Debug for Device {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        write(f, "Device({:?}, {:?})", self.name.asStr(), self.backend)?
    }
}

func deviceFromDesc(d: DeviceDesc) -> Device {
    Device {
        index: d.index,
        name: d.name,
        backend: backendFromTag(d.backend),
        memory: d.memory,
        limits: Limits {
            maxGroupSize: d.maxGroupSize,
            maxGroupMemory: d.maxGroupMemory,
            subgroupSize: d.subgroupSize,
        },
        supportsFloat64: d.supportsFloat64,
        supportsFloat16: d.supportsFloat16,
        supportsBfloat16: d.supportsBfloat16,
        unifiedMemory: d.unifiedMemory,
    }
}

/// Lists every GPU device the runtime found.
public func devices() -> Vec<Device> {
    var out: Vec<Device> = Vec.new()
    for d in rtDevices().intoIter() {
        out.push(deviceFromDesc(d))
    }
    out
}

implement LaunchTarget for Device {
    func targetQueueHandle(&self) -> uint64 {
        rtDefaultQueueHandle(self.index)
    }
}

implement Device {
    /// Opens the system's default GPU, or returns `Error.NoDevice`.
    public func default() -> (Device, error<Error>) {
        deviceFromDesc(rtDefaultDevice()?)
    }

    /// Human-readable GPU name (e.g. `"Apple M1"`, `"Tesla T4"`).
    public func name(&self) -> &string {
        self.name.asStr()
    }

    /// Which backend drives this device (`Metal`, `Cuda`, ...).
    public func backend(&self) -> Backend {
        self.backend
    }

    /// Approximate total GPU memory in bytes.
    public func memory(&self) -> uint64 {
        self.memory
    }

    /// Hardware execution limits (group size, group memory, subgroup width).
    public func limits(&self) -> Limits {
        self.limits
    }

    /// Whether this device supports `feature`.
    public func supports(&self, feature: Feature) -> bool {
        match feature {
            Feature.Float64 => self.supportsFloat64
            Feature.Float16 => self.supportsFloat16
            Feature.Bfloat16 => self.supportsBfloat16
            Feature.Subgroups => true
            Feature.UnifiedMemory => self.unifiedMemory
        }
    }

    /// Allocates a `Buffer<T>` on this device initialized with a copy of `data`.
    public func upload<T: Plain>(&self, data: &[T]) -> (Buffer<T>, error<Error>) {
        let byteLen = data.len() * sizeOf<T>()
        let (handle, id) = rtAllocBuffer(self.index, byteLen, data.asPtr() as *const uint8)?
        Buffer.fromRaw(Clone.clone(self), handle, id, data.len())
    }

    /// Allocates a zero-filled `Buffer<T>` of `len` elements on this device.
    public func zeros<T: Plain>(&self, len: uint) -> (Buffer<T>, error<Error>) {
        let byteLen = len * sizeOf<T>()
        let (handle, id) = rtAllocBuffer(self.index, byteLen, null<uint8>())?
        Buffer.fromRaw(Clone.clone(self), handle, id, len)
    }

    /// Creates a new ordered command queue (CUDA stream / Metal command queue)
    /// on this device.
    public func queue(&self) -> (Queue, error<Error>) {
        let handle = rtCreateQueue(self.index)?
        Queue.fromRaw(Clone.clone(self), handle, true)
    }

    /// Returns a handle to this device's default command queue.
    public func defaultQueue(&self) -> Queue {
        Queue.fromRaw(Clone.clone(self), rtDefaultQueueHandle(self.index), false)
    }
}
