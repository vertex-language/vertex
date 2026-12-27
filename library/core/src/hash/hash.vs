/// Generic hashing support (`core/hash`).
package hash

import { Copy, PhantomData } from "core/marker"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { sliceLen } from "core/intrinsics"
import { Debug, Formatter, Error as FmtError } from "core/fmt"

/// A trait for hashing an arbitrary stream of bytes.
public trait Hasher {
    func finish(&self) -> uint64
    func write(&mut self, bytes: &[uint8])

    func writeU8(&mut self, i: uint8) {
        let buf: [uint8; 1] = [i]
        self.write(&buf)
    }

    func writeU16(&mut self, i: uint16) {
        let buf: [uint8; 2] = [i as uint8, (i >> 8) as uint8]
        self.write(&buf)
    }

    func writeU32(&mut self, i: uint32) {
        let buf: [uint8; 4] = [
            i as uint8,
            (i >> 8) as uint8,
            (i >> 16) as uint8,
            (i >> 24) as uint8
        ]
        self.write(&buf)
    }

    func writeU64(&mut self, i: uint64) {
        let buf: [uint8; 8] = [
            i as uint8,
            (i >> 8) as uint8,
            (i >> 16) as uint8,
            (i >> 24) as uint8,
            (i >> 32) as uint8,
            (i >> 40) as uint8,
            (i >> 48) as uint8,
            (i >> 56) as uint8
        ]
        self.write(&buf)
    }

    func writeUint(&mut self, i: uint) {
        self.writeU64(i as uint64)
    }

    func writeI8(&mut self, i: int8) { self.writeU8(i as uint8) }
    func writeI16(&mut self, i: int16) { self.writeU16(i as uint16) }
    func writeI32(&mut self, i: int32) { self.writeU32(i as uint32) }
    func writeI64(&mut self, i: int64) { self.writeU64(i as uint64) }
    func writeInt(&mut self, i: int) { self.writeUint(i as uint) }
}

/// A hashable type.
public trait Hash {
    func hash<H: Hasher>(&self, state: &mut H)
}

/// A trait for creating instances of `Hasher`: a `HashMap` holds one and
/// builds a fresh hasher for each key.
public trait BuildHasher {
    type Hasher: Hasher
    func buildHasher(&self) -> Self.Hasher

    /// Hashes `x` with a fresh hasher.
    func hashOne<T: Hash>(&self, x: T) -> uint64 {
        var h = self.buildHasher()
        x.hash(&mut h)
        h.finish()
    }
}

/// A `BuildHasher` that makes each hasher with `H.default()`: for a map
/// whose keys are trusted, `HashMap<K, V, BuildHasherDefault<FnvHasher>>`.
public struct BuildHasherDefault<H> {
    marker: PhantomData<H>
}

implement<H> BuildHasherDefault<H> {
    public func new() -> BuildHasherDefault<H> {
        BuildHasherDefault { marker: PhantomData }
    }
}

implement<H: Default + Hasher> BuildHasher for BuildHasherDefault<H> {
    type Hasher = H
    func buildHasher(&self) -> H {
        H.default()
    }
}

implement<H> Default for BuildHasherDefault<H> {
    func default() -> BuildHasherDefault<H> { BuildHasherDefault.new() }
}

implement<H> Clone for BuildHasherDefault<H> {
    func clone(&self) -> BuildHasherDefault<H> { BuildHasherDefault.new() }
}

implement<H> Debug for BuildHasherDefault<H> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("BuildHasherDefault")?
    }
}

/// SipHash-1-3 (one compression round, three finalization rounds), keyed
/// with 128 bits: the hasher behind `HashMap`'s `RandomState`, where the
/// random key keeps an attacker from choosing keys that collide.
public struct SipHasher13 {
    k0: uint64
    k1: uint64
    length: uint
    v0: uint64
    v1: uint64
    v2: uint64
    v3: uint64
    // The bytes not yet compressed, little-endian, and how many there are.
    tail: uint64
    ntail: uint
}

implement SipHasher13 {
    /// A hasher with both keys 0.
    public func new() -> SipHasher13 {
        SipHasher13.newWithKeys(0, 0)
    }

    /// A hasher keyed with `k0` and `k1`.
    public func newWithKeys(k0: uint64, k1: uint64) -> SipHasher13 {
        SipHasher13 {
            k0: k0,
            k1: k1,
            length: 0,
            v0: k0 ^ 0x736f6d6570736575,
            v1: k1 ^ 0x646f72616e646f6d,
            v2: k0 ^ 0x6c7967656e657261,
            v3: k1 ^ 0x7465646279746573,
            tail: 0,
            ntail: 0
        }
    }

    func round(&mut self) {
        self.v0 = self.v0.wrappingAdd(self.v1)
        self.v1 = self.v1.rotateLeft(13)
        self.v1 ^= self.v0
        self.v0 = self.v0.rotateLeft(32)
        self.v2 = self.v2.wrappingAdd(self.v3)
        self.v3 = self.v3.rotateLeft(16)
        self.v3 ^= self.v2
        self.v0 = self.v0.wrappingAdd(self.v3)
        self.v3 = self.v3.rotateLeft(21)
        self.v3 ^= self.v0
        self.v2 = self.v2.wrappingAdd(self.v1)
        self.v1 = self.v1.rotateLeft(17)
        self.v1 ^= self.v2
        self.v2 = self.v2.rotateLeft(32)
    }

    func compress(&mut self, m: uint64) {
        self.v3 ^= m
        self.round()
        self.v0 ^= m
    }
}

implement Hasher for SipHasher13 {
    func write(&mut self, bytes: &[uint8]) {
        let n = sliceLen(bytes)
        self.length += n
        var i: uint = 0
        // Fill the tail first.
        while self.ntail != 0 && i < n {
            self.tail |= (bytes[i] as uint64) << (8 * self.ntail as uint32)
            self.ntail += 1
            i += 1
            if self.ntail == 8 {
                let m = self.tail
                self.compress(m)
                self.tail = 0
                self.ntail = 0
            }
        }
        // Whole words.
        while i + 8 <= n {
            var m: uint64 = 0
            var j: uint = 0
            while j < 8 {
                m |= (bytes[i + j] as uint64) << (8 * j as uint32)
                j += 1
            }
            self.compress(m)
            i += 8
        }
        // What's left waits in the tail.
        while i < n {
            self.tail |= (bytes[i] as uint64) << (8 * self.ntail as uint32)
            self.ntail += 1
            i += 1
        }
    }

    func finish(&self) -> uint64 {
        var s = *self
        let b = (((s.length as uint64) & 0xff) << 56) | s.tail
        s.compress(b)
        s.v2 ^= 0xff
        s.round()
        s.round()
        s.round()
        s.v0 ^ s.v1 ^ s.v2 ^ s.v3
    }
}

implement Copy for SipHasher13 {}

implement Clone for SipHasher13 {
    func clone(&self) -> SipHasher13 { *self }
}

implement Default for SipHasher13 {
    func default() -> SipHasher13 { SipHasher13.new() }
}

implement Debug for SipHasher13 {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        // The keys are secret.
        f.writeStr("SipHasher13 { .. }")?
    }
}

implement Hash for bool {
    func hash<H: Hasher>(&self, state: &mut H) {
        state.writeU8(if *self { 1 } else { 0 })
    }
}

implement Hash for uint8 {
    func hash<H: Hasher>(&self, state: &mut H) { state.writeU8(*self) }
}

implement Hash for uint16 {
    func hash<H: Hasher>(&self, state: &mut H) { state.writeU16(*self) }
}

implement Hash for uint32 {
    func hash<H: Hasher>(&self, state: &mut H) { state.writeU32(*self) }
}

implement Hash for uint64 {
    func hash<H: Hasher>(&self, state: &mut H) { state.writeU64(*self) }
}

implement Hash for uint {
    func hash<H: Hasher>(&self, state: &mut H) { state.writeUint(*self) }
}

implement Hash for int8 {
    func hash<H: Hasher>(&self, state: &mut H) { state.writeI8(*self) }
}

implement Hash for int16 {
    func hash<H: Hasher>(&self, state: &mut H) { state.writeI16(*self) }
}

implement Hash for int32 {
    func hash<H: Hasher>(&self, state: &mut H) { state.writeI32(*self) }
}

implement Hash for int64 {
    func hash<H: Hasher>(&self, state: &mut H) { state.writeI64(*self) }
}

implement Hash for int {
    func hash<H: Hasher>(&self, state: &mut H) { state.writeInt(*self) }
}

implement Hash for uint128 {
    func hash<H: Hasher>(&self, state: &mut H) {
        state.writeU64(*self as uint64)
        state.writeU64((*self >> 64) as uint64)
    }
}

implement Hash for int128 {
    func hash<H: Hasher>(&self, state: &mut H) {
        (*self as uint128).hash(state)
    }
}

implement Hash for char {
    func hash<H: Hasher>(&self, state: &mut H) { state.writeU32(*self as uint32) }
}

/// A simple non-cryptographic 64-bit FNV-1a hasher.
public struct FnvHasher {
    state: uint64
}

implement Copy for FnvHasher {}

implement Clone for FnvHasher {
    func clone(&self) -> FnvHasher { *self }
}

implement Default for FnvHasher {
    func default() -> FnvHasher { FnvHasher.new() }
}

implement FnvHasher {
    public func new() -> FnvHasher {
        FnvHasher { state: 14695981039346656037 }
    }
}

implement Hasher for FnvHasher {
    func finish(&self) -> uint64 {
        self.state
    }

    func write(&mut self, bytes: &[uint8]) {
        var i: uint = 0
        let n = sliceLen(bytes)
        let prime: uint128 = 1099511628211
        while i < n {
            let xored = self.state ^ (bytes[i] as uint64)
            self.state = ((xored as uint128) * prime) as uint64
            i += 1
        }
    }
}
