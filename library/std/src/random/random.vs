/// Cryptographically secure OS randomness and deterministic PRNGs (`std/random`).
package random

import { Clone } from "core/clone"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { Option } from "core/option"
import { Range } from "core/ops"
import { panicMsg } from "core/panicking"
import { Vec } from "alloc/vec"
@cfg(target_os = "windows")
import "std/sys"

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func getentropy(buf: *mut uint8, len: uint) -> c_int
}

/// Windows: `ProcessPrng` (bcryptprimitives), the system CSPRNG, which
/// never fails.
@cfg(target_os = "windows")
unsafe func getentropy(buf: *mut uint8, len: uint) -> c_int {
    let _ = unsafe { sys.ProcessPrng(buf, len) }
    0
}

/// Fills `buf` with cryptographically secure random bytes from the OS.
public func fill(buf: &mut [uint8]) {
    var offset: uint = 0
    let total = buf.len()
    while offset < total {
        let rem = total - offset
        // POSIX `getentropy` caps each call at 256 bytes.
        let chunk = if rem > 256 { 256 } else { rem }
        let rc = unsafe { getentropy(buf.asMutPtr().add(offset), chunk) }
        if rc != 0 {
            panicMsg("random.fill: OS entropy source failed")
        }
        offset += chunk
    }
}

/// Returns a `Vec<uint8>` of `n` cryptographically secure random bytes.
public func bytes(n: uint) -> Vec<uint8> {
    var out: Vec<uint8> = vec[0 as uint8; n]
    fill(out.asMutSlice())
    out
}

/// Returns a random `uint64` from the OS CSPRNG.
public func u64() -> uint64 {
    var buf: [uint8; 8] = [0; 8]
    fill(buf.asMutSlice())
    uint64.fromLeBytes(buf)
}

/// Returns a random `uint32` from the OS CSPRNG.
public func u32() -> uint32 {
    var buf: [uint8; 4] = [0; 4]
    fill(buf.asMutSlice())
    uint32.fromLeBytes(buf)
}

/// Returns a random `bool` with equal probability of `true` and `false`.
public func bool() -> bool {
    (u64() & 1) != 0
}

/// Unbiased uniform `uint64` in `[0, bound)` via Lemire / rejection sampling.
func nextBelow(bound: uint64, nextWord: func() -> uint64) -> uint64 {
    let zone = uint64.MAX - (uint64.MAX % bound)
    loop {
        let v = nextWord()
        if v < zone {
            return v % bound
        }
    }
}

/// Returns a uniform random `uint64` in `range` (`start..end`).
@trackCaller
public func uint(range: Range<uint64>) -> uint64 {
    if range.start >= range.end {
        panic("random.uint: empty range {}..{}", range.start, range.end)
    }
    let span = range.end - range.start
    range.start + nextBelow(span, u64)
}

/// Returns a uniform random `int64` in `range` (`start..end`).
@trackCaller
public func int(range: Range<int64>) -> int64 {
    if range.start >= range.end {
        panic("random.int: empty range {}..{}", range.start, range.end)
    }
    let span = (range.end as uint64).wrappingSub(range.start as uint64)
    let offset = nextBelow(span, u64)
    (range.start as uint64).wrappingAdd(offset) as int64
}

/// Returns a uniform random `float64` in `[0.0, 1.0)`.
public func float() -> float64 {
    // Top 53 bits divided by 2^53.
    ((u64() >> 11) as float64) * (1.0 / 9007199254740992.0)
}

/// Randomly shuffles `slice` in place using the Fisher-Yates algorithm.
public func shuffle<T>(slice: &mut [T]) {
    var i = slice.len()
    while i > 1 {
        let j = nextBelow(i as uint64, u64) as uint
        i -= 1
        slice.swap(i, j)
    }
}

/// Returns a random element from `slice`, or `None` if `slice` is empty.
public func choice<a, T>(slice: &a [T]) -> Option<&a T> {
    let n = slice.len()
    if n == 0 {
        return Option.None
    }
    let idx = nextBelow(n as uint64, u64) as uint
    Option.Some(&slice[idx])
}

// ---------------------------------------------------------------------------
// Seeded: deterministic non-cryptographic PRNG (Xoshiro256++ seeded via SplitMix64)
// ---------------------------------------------------------------------------

func splitMix64(state: &mut uint64) -> uint64 {
    *state = (*state).wrappingAdd(0x9e3779b97f4a7c15)
    var z = *state
    z = (z ^ (z >> 30)).wrappingMul(0xbf58476d1ce4e5b9)
    z = (z ^ (z >> 27)).wrappingMul(0x94d049bb133111eb)
    z ^ (z >> 31)
}

/// A fast, deterministic, non-cryptographic PRNG (`Xoshiro256++`) for repeatable
/// tests and simulations. Not suitable for cryptographic keys.
public struct Seeded {
    s0: uint64
    s1: uint64
    s2: uint64
    s3: uint64
}

implement Seeded {
    /// Creates a deterministic generator from a 64-bit `seed`.
    public func new(seed: uint64) -> Seeded {
        var sm = seed
        let s0 = splitMix64(&mut sm)
        let s1 = splitMix64(&mut sm)
        let s2 = splitMix64(&mut sm)
        let s3 = splitMix64(&mut sm)
        Seeded { s0, s1, s2, s3 }
    }

    /// Generates the next `uint64`.
    public func nextU64(&mut self) -> uint64 {
        let result = self.s0.wrappingAdd(self.s3).rotateLeft(23).wrappingAdd(self.s0)
        let t = self.s1 << 17
        self.s2 ^= self.s0
        self.s3 ^= self.s1
        self.s1 ^= self.s2
        self.s0 ^= self.s3
        self.s2 ^= t
        self.s3 = self.s3.rotateLeft(45)
        result
    }

    /// Generates the next `uint32`.
    public func nextU32(&mut self) -> uint32 {
        (self.nextU64() >> 32) as uint32
    }

    /// Fills `buf` with pseudorandom bytes.
    public func fill(&mut self, buf: &mut [uint8]) {
        var i: uint = 0
        let n = buf.len()
        while i < n {
            let w = self.nextU64().toLeBytes()
            var j: uint = 0
            while j < 8 && i < n {
                buf[i] = w[j]
                i += 1
                j += 1
            }
        }
    }

    /// Returns a `Vec<uint8>` of `n` pseudorandom bytes.
    public func bytes(&mut self, n: uint) -> Vec<uint8> {
        var out: Vec<uint8> = vec[0 as uint8; n]
        self.fill(out.asMutSlice())
        out
    }

    /// Returns a pseudorandom `bool`.
    public func bool(&mut self) -> bool {
        (self.nextU64() & 1) != 0
    }

    func below(&mut self, bound: uint64) -> uint64 {
        let zone = uint64.MAX - (uint64.MAX % bound)
        loop {
            let v = self.nextU64()
            if v < zone {
                return v % bound
            }
        }
    }

    /// Returns a uniform pseudorandom `uint64` in `range` (`start..end`).
    @trackCaller
    public func uint(&mut self, range: Range<uint64>) -> uint64 {
        if range.start >= range.end {
            panic("Seeded.uint: empty range {}..{}", range.start, range.end)
        }
        range.start + self.below(range.end - range.start)
    }

    /// Returns a uniform pseudorandom `int64` in `range` (`start..end`).
    @trackCaller
    public func int(&mut self, range: Range<int64>) -> int64 {
        if range.start >= range.end {
            panic("Seeded.int: empty range {}..{}", range.start, range.end)
        }
        let span = (range.end as uint64).wrappingSub(range.start as uint64)
        let offset = self.below(span)
        (range.start as uint64).wrappingAdd(offset) as int64
    }

    /// Returns a uniform pseudorandom `float64` in `[0.0, 1.0)`.
    public func float(&mut self) -> float64 {
        ((self.nextU64() >> 11) as float64) * (1.0 / 9007199254740992.0)
    }

    /// Randomly shuffles `slice` in place.
    public func shuffle<T>(&mut self, slice: &mut [T]) {
        var i = slice.len()
        while i > 1 {
            let j = self.below(i as uint64) as uint
            i -= 1
            slice.swap(i, j)
        }
    }

    /// Returns a pseudorandom element from `slice`, or `None` if empty.
    public func choice<a, T>(&mut self, slice: &a [T]) -> Option<&a T> {
        let n = slice.len()
        if n == 0 {
            return Option.None
        }
        let idx = self.below(n as uint64) as uint
        Option.Some(&slice[idx])
    }
}

implement Clone for Seeded {
    func clone(&self) -> Seeded {
        Seeded { s0: self.s0, s1: self.s1, s2: self.s2, s3: self.s3 }
    }
}

implement Debug for Seeded {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("Seeded { .. }")?
    }
}
