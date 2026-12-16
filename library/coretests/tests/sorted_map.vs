// `SortedMap` and `SortedSet` as Rust's `BTreeMap` and `BTreeSet`, and the
// blocking readers and writers over memory.
package coretests_tests

import { SortedMap, SortedSet, SortedMapEntry } from "collections"
import { BlockingReader, BlockingWriter } from "io"

func abc() -> SortedMap<string, int32> {
    var m = SortedMap.new()
    for (i, k) in ["c", "a", "b"].iter().enumerate() {
        m.insert(k.toString(), i as int32)
    }
    m
}

@test
func sortedMapLookupByBorrowedKey() {
    var m = abc()
    assertEq(m.get("a"), Some(&1))
    assertEq(m.get(&"a".toString()), Some(&1))
    assertEq(m.get("z"), None)
    assert(m.containsKey("b"))
    assertEq(m.getKeyValue("c"), Some((&"c".toString(), &0)))
    *m.getMut("b").unwrap() += 10
    assertEq(m.remove("b"), Some(12))
    assertEq(m.removeEntry("a"), Some(("a".toString(), 1)))
    assertEq(m.len(), 1)
    var n: SortedMap<int32, char> = SortedMap.new()
    n.insert(3, 'x')
    assertEq(n.get(&3), Some(&'x'))
}

@test
func sortedMapEntry() {
    var m = abc()
    *m.entry("a".toString()).orInsert(100) += 1
    *m.entry("d".toString()).orInsert(100) += 1
    *m.entry("e".toString()).orInsertWith(func() { 7 }) += 1
    *m.entry("aa".toString()).orDefault() += 1
    m.entry("a".toString()).andModify(func(v) { *v *= 2 }).orInsert(0)
    let got: Vec<(string, int32)> = m.clone().intoIter().collect()
    let want = [("a", 4), ("aa", 1), ("b", 2), ("c", 0), ("d", 101), ("e", 8)]
    assertEq(got.len(), want.len())
    for (g, w) in got.iter().zip(want.iter()) {
        assertEq(g.0, w.0)
        assertEq(g.1, w.1)
    }
    match m.entry("c".toString()) {
        SortedMapEntry.Occupied(e) => assertEq(e.remove(), 0)
        SortedMapEntry.Vacant(_) => panic("c is in the map")
    }
    assert(!m.containsKey("c"))
}

@test
func sortedMapBulkKeepsTheLastOfEqualKeys() {
    var entries: Vec<(int32, uint)> = Vec.new()
    for i in 0..1000 {
        entries.push((((i * 7919) % 100) as int32, i))
    }
    var slow: SortedMap<int32, uint> = SortedMap.new()
    for (k, v) in entries.clone() {
        slow.insert(k, v)
    }
    let fast: SortedMap<int32, uint> = entries.intoIter().collect()
    assertEq(fast.len(), 100)
    assertEq(fast, slow)
}

@test
func sortedMapIteration() {
    var m = abc()
    for (_, v) in m.iterMut() {
        *v += 1
    }
    for (_, v) in &mut m {
        *v *= 10
    }
    for v in m.valuesMut() {
        *v += 1
    }
    let values: Vec<int32> = m.values().copied().collect()
    assertEq(values, vec[21, 31, 11])
    let back: Vec<string> = m.clone().intoIter().rev().map(func(e) { e.0 }).collect()
    assertEq(back.join(""), "cba")
    m.retain(func(k, v) { k.asStr() != "a" && *v > 0 })
    assertEq(m.len(), 2)
    var other = abc()
    m.append(&mut other)
    assert(other.isEmpty())
    assertEq(m.get("b"), Some(&2))
    assertEq(m.popFirst(), Some(("a".toString(), 1)))
    assertEq(m.popLast(), Some(("c".toString(), 0)))
    assertEq(m.len(), 1)
}

@test
func sortedSetByValue() {
    let s: SortedSet<string> = ["b", "a", "b"].iter().map(func(s) { s.toString() }).collect()
    assert(s.contains("a"))
    assert(!s.contains("c"))
    let v: Vec<string> = s.intoIter().collect()
    assertEq(v.join(""), "ab")
}

func count<I: IntoIterator>(items: I) -> uint {
    var n: uint = 0
    for _ in items {
        n += 1
    }
    n
}

@test
func intoIteratorPromisesAnIterator() {
    assertEq(count(vec[1, 2, 3]), 3)
    assertEq(count(0..5), 5)
    assertEq(count(&abc()), 3)
}

@test
func blockingMemoryStreams() {
    var out: Vec<uint8> = Vec.new()
    out.writeAllBlocking(b"hello ").unwrap()
    let w = &mut out
    w.writeAllBlocking(b"world").unwrap()
    var input: &[uint8] = &out
    var head: [uint8; 5] = [0; 5]
    input.readExactBlocking(&mut head).unwrap()
    assertEq(&head, b"hello")
    var rest = string.new()
    input.readToStringBlocking(&mut rest).unwrap()
    assertEq(rest, " world")
    assert(input.readExactBlocking(&mut head).isErr())
}
