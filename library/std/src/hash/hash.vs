/// OS-seeded hashing (`std/hash`, merged with `core/hash`).
package hash

import { Clone } from "core/clone"
import { Default } from "core/default"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { BuildHasher, Hasher, SipHasher13 } from "core/hash"
import { fill as randomFill } from "std/random"

func seedKeys() -> (uint64, uint64) {
    var buf: [uint8; 16] = [0; 16]
    randomFill(buf.asMutSlice())
    let k0 = uint64.fromLeBytes([
        buf[0], buf[1], buf[2], buf[3], buf[4], buf[5], buf[6], buf[7]
    ])
    let k1 = uint64.fromLeBytes([
        buf[8], buf[9], buf[10], buf[11], buf[12], buf[13], buf[14], buf[15]
    ])
    (k0, k1)
}

/// The default `Hasher` used by `RandomState` (`SipHasher13`).
public struct DefaultHasher {
    inner: SipHasher13
}

implement DefaultHasher {
    /// Creates a new `DefaultHasher` with zero keys.
    public func new() -> DefaultHasher {
        DefaultHasher { inner: SipHasher13.new() }
    }
}

implement Hasher for DefaultHasher {
    func write(&mut self, bytes: &[uint8]) {
        self.inner.write(bytes)
    }

    func finish(&self) -> uint64 {
        self.inner.finish()
    }
}

implement Clone for DefaultHasher {
    func clone(&self) -> DefaultHasher {
        DefaultHasher { inner: self.inner }
    }
}

implement Default for DefaultHasher {
    func default() -> DefaultHasher {
        DefaultHasher.new()
    }
}

implement Debug for DefaultHasher {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("DefaultHasher { .. }")?
    }
}

/// The default `BuildHasher` for `HashMap` and `HashSet`: each instance draws
/// fresh 128-bit keys so attacker-chosen keys cannot force hash collisions.
public struct RandomState {
    k0: uint64
    k1: uint64
}

implement RandomState {
    /// Constructs a new `RandomState` initialized with random keys.
    public func new() -> RandomState {
        let (k0, k1) = seedKeys()
        RandomState { k0: k0, k1: k1 }
    }
}

implement BuildHasher for RandomState {
    type Hasher = DefaultHasher

    func buildHasher(&self) -> DefaultHasher {
        DefaultHasher { inner: SipHasher13.newWithKeys(self.k0, self.k1) }
    }
}

implement Default for RandomState {
    func default() -> RandomState {
        RandomState.new()
    }
}

implement Clone for RandomState {
    func clone(&self) -> RandomState {
        RandomState { k0: self.k0, k1: self.k1 }
    }
}

implement Debug for RandomState {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("RandomState { .. }")?
    }
}
