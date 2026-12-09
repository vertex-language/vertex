// `Error.source` / downcasting, `SipHasher13`, `RandomState`, `BuildHasherDefault`,
// and `HashMap` / `HashSet` with custom hashers.

package coretests_tests

import { Error } from "error"
import { Debug, Display, Formatter, Result as FmtResult } from "fmt"
import {
    Hash, Hasher, BuildHasher, BuildHasherDefault, SipHasher13, FnvHasher,
    RandomState, DefaultHasher
} from "hash"
import { HashMap, HashSet } from "collections"
import { Box } from "boxed"
import { String } from "string"
import { Ordering } from "cmp"

struct RootErr {
    code: int32
}

implement Debug for RootErr {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        write(f, "RootErr({})", self.code)
    }
}

implement Display for RootErr {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        write(f, "root error {}", self.code)
    }
}

implement Error for RootErr {}

struct WrapErr {
    msg: String
    cause: RootErr
}

implement Debug for WrapErr {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        write(f, "WrapErr({})", self.msg)
    }
}

implement Display for WrapErr {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        write(f, "wrap: {}", self.msg)
    }
}

implement Error for WrapErr {
    func source(&self) -> Option<&dyn Error> {
        let e: &dyn Error = &self.cause
        Option.Some(e)
    }
}

@test
func errorSourceAndDowncast() {
    var root = RootErr { code: 42 }
    let rDyn: &dyn Error = &root
    assert(rDyn.source().isNone())
    assert(rDyn.is<RootErr>())
    assert(!rDyn.is<WrapErr>())
    assertEq(rDyn.downcastRef<RootErr>().unwrap().code, 42)
    assert(rDyn.downcastRef<WrapErr>().isNone())

    let rMut: &mut dyn Error = &mut root
    if let Option.Some(r) = rMut.downcastMut<RootErr>() {
        r.code = 99
    }
    assertEq(root.code, 99)

    let wrap = WrapErr { msg: String.from("outer"), cause: RootErr { code: 7 } }
    let wDyn: &dyn Error = &wrap
    assert(wDyn.is<WrapErr>())
    let src = wDyn.source().unwrap()
    assert(src.is<RootErr>())
    assertEq(src.downcastRef<RootErr>().unwrap().code, 7)
}

func sip13(k0: uint64, k1: uint64, bytes: &[uint8]) -> uint64 {
    var h = SipHasher13.newWithKeys(k0, k1)
    h.write(bytes)
    h.finish()
}

@test
func sipHasher13Vectors() {
    let k0: uint64 = 0x0706050403020100
    let k1: uint64 = 0x0f0e0d0c0b0a0908
    let empty: [uint8; 0] = []
    assertEq(sip13(k0, k1, &empty), 0xabac0158050fc4dc)

    let b1: [uint8; 1] = [0]
    assertEq(sip13(k0, k1, &b1), 0xc9f49bf37d57ca93)

    let b7: [uint8; 7] = [0, 1, 2, 3, 4, 5, 6]
    assertEq(sip13(k0, k1, &b7), 0xd3927d989bb11140)

    let b8: [uint8; 8] = [0, 1, 2, 3, 4, 5, 6, 7]
    assertEq(sip13(k0, k1, &b8), 0x369095118d299a8e)

    let b9: [uint8; 9] = [0, 1, 2, 3, 4, 5, 6, 7, 8]
    assertEq(sip13(k0, k1, &b9), 0x25a48eb36c063de4)

    let b15: [uint8; 15] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14]
    assertEq(sip13(k0, k1, &b15), 0xd320d86d2a519956)

    let b16: [uint8; 16] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]
    assertEq(sip13(k0, k1, &b16), 0xcc4fdd1a7d908b66)

    let b20: [uint8; 20] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19]
    assertEq(sip13(k0, k1, &b20), 0xc0dc2f46a6cce040)

    // Streaming writes in chunks must equal one-shot write.
    var h = SipHasher13.newWithKeys(k0, k1)
    h.write(&b20[0..3])
    h.write(&b20[3..11])
    h.write(&b20[11..13])
    h.write(&b20[13..20])
    assertEq(h.finish(), 0xc0dc2f46a6cce040)
}

@test
func randomStateAndCustomHasherMaps() {
    let s1 = RandomState.new()
    let s2 = RandomState.new()
    // Two distinct RandomStates should produce different hashes for the same key.
    assertNe(s1.hashOne("hello"), s2.hashOne("hello"))
    assertEq(s1.hashOne("hello"), s1.hashOne("hello"))

    // Default HashMap uses RandomState.
    var m: HashMap<String, int32> = HashMap.new()
    let _ = m.insert(String.from("a"), 1)
    let _ = m.insert(String.from("b"), 2)
    assertEq(m.get(&String.from("a")), Option.Some(&1))
    assertEq(m.get(&String.from("b")), Option.Some(&2))
    assertEq(m.len(), 2)

    // Custom FnvHasher via BuildHasherDefault.
    var fast: HashMap<int32, int32, BuildHasherDefault<FnvHasher>> =
        HashMap.withHasher(BuildHasherDefault.new())
    let _ = fast.insert(10, 100)
    let _ = fast.insert(20, 200)
    assertEq(fast.get(&10), Option.Some(&100))
    assertEq(fast.remove(&10), Option.Some(100))
    assertEq(fast.len(), 1)

    // HashSet with default and custom hasher.
    var set: HashSet<Option<int32>> = HashSet.new()
    assert(set.insert(Option.None))
    assert(!set.insert(Option.None))
    assert(set.insert(Option.Some(5)))
    assert(set.contains(&Option.Some(5)))

    var fastSet: HashSet<Result<int32, Ordering>, BuildHasherDefault<FnvHasher>> =
        HashSet.withHasher(BuildHasherDefault.new())
    assert(fastSet.insert(Result.Ok(1)))
    assert(fastSet.insert(Result.Err(Ordering.Less)))
    assert(fastSet.contains(&Result.Err(Ordering.Less)))

    // Box<T> and uint128 Hash impls.
    let b = BuildHasherDefault<DefaultHasher>.new()
    assertNe(b.hashOne(Box.new(1 as int32)), b.hashOne(Box.new(2 as int32)))
    assertNe(b.hashOne(1 as uint128), b.hashOne(2 as uint128))
}
