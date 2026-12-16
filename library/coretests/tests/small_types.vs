// Comparing, hashing and printing the small generic types, and looking maps
// up by a borrowed key, as in Rust.

package coretests_tests

import { HashMap, HashSet, SortedMap } from "collections"
import { PhantomData } from "marker"
import { NonZeroUint8, Wrapping } from "num"
import { Bound } from "ops"
import { Duration, Timestamp } from "time"

@test
func rangesPrintAsWritten() {
    assertEq(format("{:?} {:?} {:?} {:?} {:?}", 1..2, 1.., ..2, 1..=2, ..=2), "1..2 1.. ..2 1..=2 ..=2")
    assert((1..2) == (1..2) && (1..2) != (1..3))
    let r = 1..3
    assertEq(r.clone().count() + r.count(), 4)
    assertEq(format("{:?} {:?}", Bound.Excluded(1), Bound.Unbounded<int32>), "Excluded(1) Unbounded")
    assertEq(Bound.Included(1), Bound.Included(1))
    assert(Bound.Included(1) != Bound.Excluded(1))
}

@test
func wrappersPrintTheirValue() {
    let w = Wrapping { value: 5 as int32 }
    let n = NonZeroUint8.new(7).unwrap()
    let p: PhantomData<string> = PhantomData
    assertEq(format("{w} {n} {n:?} {p:?}"), "5 7 7 PhantomData")
    assertEq(p.clone(), p)
}

@test
func hashMapsLookUpBorrowedKeys() {
    var m: HashMap<string, int32> = HashMap.new()
    m.insert("a".toString(), 1)
    m.insert("b".toString(), 2)
    assertEq(m.get("a"), Some(&1))
    assertEq(m.get(&"b".toString()), Some(&2))
    assertEq(m["a"] + m["b"], 3)
    *m.getMut("a").unwrap() += 10
    assert(m.containsKey("a") && !m.containsKey("c"))
    assertEq(m.remove("a"), Some(11))
    assertEq(m.get("a"), None)

    var s: HashSet<string> = HashSet.new()
    s.insert("x".toString())
    assert(s.contains("x") && s.remove("x") && !s.contains("x"))

    let sorted: SortedMap<string, int32> = [("k".toString(), 4)].intoIter().collect()
    assertEq(sorted["k"], 4)
}

@test
func timestampsAdd() {
    let t = Timestamp.UNIX_EPOCH + Duration.new(1, 2)
    assertEq(t.durationSinceUnixEpoch(), Duration.new(1, 2))
}
