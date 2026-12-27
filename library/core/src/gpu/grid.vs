// Launch grids (`proposed_vertex_gpu.md` §5.1): 1D, 2D and 3D thread counts,
// or explicit `(groups, groupSize)`.

package gpu

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Debug, Formatter, Error as FmtError } from "core/fmt"

/// A 1D, 2D or 3D size convertible to `Dim3`: `n`, `(w, h)`, `(w, h, d)`,
/// or `Dim3`.
public trait IntoDim3 {
    func intoDim3(self) -> Dim3
}

implement IntoDim3 for Dim3 {
    func intoDim3(self) -> Dim3 { self }
}

implement IntoDim3 for uint {
    func intoDim3(self) -> Dim3 { Dim3 { x: self, y: 1, z: 1 } }
}

implement IntoDim3 for (uint, uint) {
    func intoDim3(self) -> Dim3 { Dim3 { x: self.0, y: self.1, z: 1 } }
}

implement IntoDim3 for (uint, uint, uint) {
    func intoDim3(self) -> Dim3 { Dim3 { x: self.0, y: self.1, z: self.2 } }
}

/// How many threads or groups a launch runs (`proposed_vertex_gpu.md` §5.1).
///
/// Pass a `uint`, `(w, h)`, `(w, h, d)`, `Dim3`, or `Grid.groups(count, size)`
/// to `launch` / `launchBlocking`.
public struct Grid {
    /// Total threads to run when `explicitGroups` is `false`.
    public threads: Dim3
    /// Exact group count when `explicitGroups` is `true`.
    public groups: Dim3
    /// Exact group size when `explicitGroups` is `true`; `(0, 0, 0)` otherwise.
    public groupSize: Dim3
    /// `true` when constructed with `Grid.groups(count, size)`.
    public explicitGroups: bool
}

implement Copy for Grid {}

implement Clone for Grid {
    func clone(&self) -> Grid { *self }
}

implement PartialEq<Grid> for Grid {
    func eq(&self, other: &Grid) -> bool {
        self.threads == other.threads
            && self.groups == other.groups
            && self.groupSize == other.groupSize
            && self.explicitGroups == other.explicitGroups
    }
}

implement Eq for Grid {}

implement Debug for Grid {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        if self.explicitGroups {
            write(f, "Grid.groups({:?}, {:?})", self.groups, self.groupSize)?
        } else {
            write(f, "Grid.threads({:?})", self.threads)?
        }
    }
}

implement Grid {
    /// A grid sized by total thread count (`n`, `(w, h)`, `(w, h, d)`, or
    /// `Dim3`). The runtime chooses the group size (or uses `@groupSize`).
    public func threads<D: IntoDim3>(count: D) -> Grid {
        let d = count.intoDim3()
        Grid {
            threads: d,
            groups: Dim3 { x: 0, y: 0, z: 0 },
            groupSize: Dim3 { x: 0, y: 0, z: 0 },
            explicitGroups: false,
        }
    }

    /// An exact CUDA-style grid: `count` groups of `size` threads each.
    public func groups<C: IntoDim3, S: IntoDim3>(count: C, size: S) -> Grid {
        let c = count.intoDim3()
        let s = size.intoDim3()
        Grid {
            threads: Dim3 { x: c.x * s.x, y: c.y * s.y, z: c.z * s.z },
            groups: c,
            groupSize: s,
            explicitGroups: true,
        }
    }
}

/// Anything that converts to a `gpu.Grid`: `uint`, `(w, h)`, `(w, h, d)`,
/// `Dim3`, or `Grid`.
public trait IntoGrid {
    func intoGrid(self) -> Grid
}

implement IntoGrid for Grid {
    func intoGrid(self) -> Grid { self }
}

implement IntoGrid for uint {
    func intoGrid(self) -> Grid {
        if self == 0 {
            Grid.threads(Dim3 { x: 0, y: 0, z: 0 })
        } else {
            Grid.threads(Dim3 { x: self, y: 1, z: 1 })
        }
    }
}

implement IntoGrid for (uint, uint) {
    func intoGrid(self) -> Grid {
        Grid.threads(Dim3 { x: self.0, y: self.1, z: 1 })
    }
}

implement IntoGrid for (uint, uint, uint) {
    func intoGrid(self) -> Grid {
        Grid.threads(Dim3 { x: self.0, y: self.1, z: self.2 })
    }
}

implement IntoGrid for Dim3 {
    func intoGrid(self) -> Grid {
        Grid.threads(self)
    }
}
