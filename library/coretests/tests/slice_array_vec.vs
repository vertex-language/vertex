// Slice, array, Vec, and Cow P1 APIs.

package coretests_tests

import { GetDisjointMutError } from "slice"
import { fromFn as arrayFromFn } from "array"
import { Vec } from "vec"
import { String } from "string"
import { Str } from "str"
import { Cow, ToOwned } from "borrow"
import { Iterator, IntoIterator } from "iter"

@test
func sliceBorrowSplitting() {
    var a: [int32; 5] = [1, 2, 3, 4, 5]
    let (l, r) = a.asMutSlice().splitAtMut(2)
    l[0] = 10
    r[2] = 50
    assertEq(a, [10, 2, 3, 4, 50])

    assert(a.asSlice().splitAtChecked(5).isSome())
    assert(a.asSlice().splitAtChecked(6).isNone())
    assert(a.asMutSlice().splitAtMutChecked(6).isNone())

    let (first, rest) = a.asSlice().splitFirst().unwrap()
    assertEq(*first, 10)
    assertEq(rest.len(), 4)
    let (last, init) = a.asSlice().splitLast().unwrap()
    assertEq(*last, 50)
    assertEq(init.len(), 4)

    let (fm, _) = a.asMutSlice().splitFirstMut().unwrap()
    *fm = 11
    let (lm, _) = a.asMutSlice().splitLastMut().unwrap()
    *lm = 55
    assertEq(a[0], 11)
    assertEq(a[4], 55)

    let refs = a.asMutSlice().getDisjointMut([1, 3]).unwrap()
    *refs[0] = 22
    *refs[1] = 44
    assertEq(a, [11, 22, 3, 44, 55])
    assertEq(a.asMutSlice().getDisjointMut([1, 1]).unwrapErr(), GetDisjointMutError.OverlappingIndices)
    assertEq(a.asMutSlice().getDisjointMut([0, 9]).unwrapErr(), GetDisjointMutError.IndexOutOfBounds)
}

@test
func sliceViewsAndSplits() {
    let data: [int32; 5] = [1, 2, 3, 4, 5]
    let wins: Vec<Vec<int32>> = data.asSlice().windows(3).map(func(w: &[int32]) -> Vec<int32> { w.toVec() }).collect()
    assertEq(wins, vec[vec[1, 2, 3], vec[2, 3, 4], vec[3, 4, 5]])

    let ch: Vec<Vec<int32>> = data.asSlice().chunks(2).map(func(c: &[int32]) -> Vec<int32> { c.toVec() }).collect()
    assertEq(ch, vec[vec[1, 2], vec[3, 4], vec[5]])

    let ex = data.asSlice().chunksExact(2)
    assertEq(ex.remainder().toVec(), vec[5])
    let exv: Vec<Vec<int32>> = ex.map(func(c: &[int32]) -> Vec<int32> { c.toVec() }).collect()
    assertEq(exv, vec[vec[1, 2], vec[3, 4]])

    let rc: Vec<Vec<int32>> = data.asSlice().rchunks(2).map(func(c: &[int32]) -> Vec<int32> { c.toVec() }).collect()
    assertEq(rc, vec[vec[4, 5], vec[2, 3], vec[1]])

    var mutData: [int32; 4] = [1, 2, 3, 4]
    for c in mutData.asMutSlice().chunksMut(2) {
        c.reverse()
    }
    assertEq(mutData, [2, 1, 4, 3])

    let runs: [int32; 6] = [1, 1, 2, 3, 3, 3]
    let grouped: Vec<Vec<int32>> = runs.asSlice().chunkBy(func(a: &int32, b: &int32) -> bool { *a == *b })
        .map(func(g: &[int32]) -> Vec<int32> { g.toVec() }).collect()
    assertEq(grouped, vec[vec[1, 1], vec[2], vec[3, 3, 3]])

    let (arrChunks, arrRem) = data.asSlice().asChunks<2>()
    assertEq(arrChunks.len(), 2)
    assertEq(arrChunks[0], [1, 2])
    assertEq(arrChunks[1], [3, 4])
    assertEq(arrRem.toVec(), vec[5])
    assertEq(*data.asSlice().firstChunk<2>().unwrap(), [1, 2])
    assertEq(*data.asSlice().lastChunk<2>().unwrap(), [4, 5])
    assert(data.asSlice().firstChunk<6>().isNone())

    let sp: [int32; 5] = [10, 0, 20, 0, 30]
    let parts: Vec<Vec<int32>> = sp.asSlice().split(func(x: &int32) -> bool { *x == 0 })
        .map(func(s: &[int32]) -> Vec<int32> { s.toVec() }).collect()
    assertEq(parts, vec[vec[10], vec[20], vec[30]])

    let rparts: Vec<Vec<int32>> = sp.asSlice().rsplit(func(x: &int32) -> bool { *x == 0 })
        .map(func(s: &[int32]) -> Vec<int32> { s.toVec() }).collect()
    assertEq(rparts, vec[vec[30], vec[20], vec[10]])

    let sp2: Vec<Vec<int32>> = sp.asSlice().splitn(2, func(x: &int32) -> bool { *x == 0 })
        .map(func(s: &[int32]) -> Vec<int32> { s.toVec() }).collect()
    assertEq(sp2, vec[vec[10], vec[20, 0, 30]])
}

@test
func sliceSortSearchAndMove() {
    // Stability check on sortByKey.
    var pairs: [(int32, int32); 6] = [(2, 1), (1, 1), (2, 2), (1, 2), (2, 3), (0, 1)]
    pairs.asMutSlice().sortByKey(func(p: &(int32, int32)) -> int32 { p.0 })
    assertEq(pairs, [(0, 1), (1, 1), (1, 2), (2, 1), (2, 2), (2, 3)])
    assert(pairs.asSlice().isSortedByKey(func(p: &(int32, int32)) -> int32 { p.0 }))

    var v: [int32; 6] = [5, 1, 4, 2, 8, 3]
    v.asMutSlice().sortUnstable()
    assertEq(v, [1, 2, 3, 4, 5, 8])
    assert(v.asSlice().isSorted())
    assertEq(v.asSlice().binarySearchByKey(&4, func(x: &int32) -> int32 { *x }), Result.Ok(3))
    assertEq(v.asSlice().partitionPoint(func(x: &int32) -> bool { *x < 4 }), 3)

    var sel: [int32; 5] = [9, 1, 7, 3, 5]
    let (less, nth, greater) = sel.asMutSlice().selectNthUnstable(2)
    assertEq(*nth, 5)
    assertEq(less.len(), 2)
    assertEq(greater.len(), 2)
    for x in less.iter() { assert(*x <= 5) }
    for x in greater.iter() { assert(*x >= 5) }

    var rot: [int32; 5] = [1, 2, 3, 4, 5]
    rot.asMutSlice().rotateLeft(2)
    assertEq(rot, [3, 4, 5, 1, 2])
    rot.asMutSlice().rotateRight(2)
    assertEq(rot, [1, 2, 3, 4, 5])
    rot.asMutSlice().copyWithin(1..4, 0)
    assertEq(rot, [2, 3, 4, 4, 5])

    var other: [int32; 5] = [10, 20, 30, 40, 50]
    rot.asMutSlice().swapWithSlice(other.asMutSlice())
    assertEq(rot, [10, 20, 30, 40, 50])
    assertEq(other, [2, 3, 4, 4, 5])

    other.asMutSlice().cloneFromSlice(rot.asSlice())
    assertEq(other, [10, 20, 30, 40, 50])

    var cnt: int32 = 0
    other.asMutSlice().fillWith(func() -> int32 { cnt += 1; cnt * 10 })
    assertEq(other, [10, 20, 30, 40, 50])
}

@test
func arrayVecAllocSliceAndCow() {
    let arr: [int32; 4] = arrayFromFn(func(i: uint) -> int32 { (i as int32) * 3 })
    assertEq(arr, [0, 3, 6, 9])
    let mapped = arr.map(func(x: int32) -> int32 { x + 1 })
    assertEq(mapped, [1, 4, 7, 10])
    let refs = mapped.eachRef()
    assertEq(*refs[2], 7)
    var m = mapped
    let mrefs = m.eachMut()
    *mrefs[0] = 99
    assertEq(m[0], 99)

    // Array IntoIterator by value.
    let owned: Vec<int32> = [10 as int32, 20, 30].intoIter().rev().collect()
    assertEq(owned, vec[30, 20, 10])

    // Alloc slice methods: toVec, repeat, concat, join.
    assertEq([1 as int32, 2].asSlice().repeat(3), vec[1, 2, 1, 2, 1, 2])
    let words: [&string; 3] = ["a", "b", "c"]
    assertEq(words.asSlice().concat(), "abc")
    assertEq(words.asSlice().join("-"), "a-b-c")
    let vecs: [Vec<int32>; 2] = [vec[1, 2], vec[3]]
    let sep: [int32; 1] = [0]
    assertEq(vecs.asSlice().concat(), vec[1, 2, 3])
    assertEq(vecs.asSlice().join(sep.asSlice()), vec[1, 2, 0, 3])

    // Vec: dedup, dedupByKey, splitOff, retain, drain.
    var d: Vec<int32> = vec[1, 1, 2, 3, 3, 3, 2, 2]
    d.dedup()
    assertEq(d, vec[1, 2, 3, 2])

    var dk: Vec<int32> = vec[10, 11, 20, 29, 30]
    dk.dedupByKey(func(x: &mut int32) -> int32 { *x / 10 })
    assertEq(dk, vec[10, 20, 30])

    var sp: Vec<int32> = vec[1, 2, 3, 4, 5]
    let tail = sp.splitOff(2)
    assertEq(sp, vec[1, 2])
    assertEq(tail, vec[3, 4, 5])

    var rt: Vec<int32> = vec[1, 2, 3, 4, 5, 6]
    rt.retain(func(x: &int32) -> bool { *x % 2 == 0 })
    assertEq(rt, vec[2, 4, 6])

    var dr: Vec<int32> = vec[10, 20, 30, 40, 50]
    let drained: Vec<int32> = dr.drain(1..4).collect()
    assertEq(drained, vec[20, 30, 40])
    assertEq(dr, vec[10, 50])

    // Cow + String.fromUtf8Lossy.
    var c: Cow<Str> = Cow.Borrowed("hello")
    assert(c.isBorrowed())
    assertEq(&*c, "hello")
    c.toMut().pushStr(" world")
    assert(c.isOwned())
    assertEq(c.intoOwned(), "hello world")

    let valid: [uint8; 2] = [104, 105]
    let cValid = String.fromUtf8Lossy(valid.asSlice())
    assert(cValid.isBorrowed())
    assertEq(&*cValid, "hi")

    let bad: [uint8; 4] = [104, 0xFF, 105, 0xFE]
    let cBad = String.fromUtf8Lossy(bad.asSlice())
    assert(cBad.isOwned())
    assertEq(&*cBad, "h\u{FFFD}i\u{FFFD}")
}
