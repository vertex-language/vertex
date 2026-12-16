// References, slices, `Vec`, `Deque` and the sorted collections order, hash
// and default as they do in Rust.

package coretests_tests

import { Ordering } from "cmp"
import { Deque, SortedMap, SortedSet } from "collections"
import { Hash, Hasher, DefaultHasher } from "hash"

func hashOf<T: ?Sized + Hash>(value: &T) -> uint64 {
    var h = DefaultHasher.new()
    value.hash(&mut h)
    h.finish()
}

func order<T: Ord>(a: T, b: T) -> Ordering { a.cmp(&b) }

@test
func referencesOrderAsWhatTheyReferTo() {
    let (a, b) = (3 as int32, 4 as int32)
    assertEq(order(&a, &b), Ordering.Less)
    assertEq(order("pear", "apple"), Ordering.Greater)
    assertEq(hashOf(&&a), hashOf(&a))
    assertEq(hashOf(&"x"), hashOf("x"))
    let left: &[uint8] = &[1, 2]
    let right: &[uint8] = &[1, 2, 0]
    assertEq(order(left, right), Ordering.Less)
    assertEq(left.partialCmp(left), Some(Ordering.Equal))
}

@test
func emptyReferencesAreTheDefault() {
    let bytes: &[uint8] = Default.default()
    let text: &string = Default.default()
    assert(bytes.isEmpty() && text.isEmpty())
}

@test
func collectionsOrderElementByElement() {
    assertEq(order(vec[1, 2, 3], vec[1, 3]), Ordering.Less)
    assertEq(order(vec["b"], vec["a", "z"]), Ordering.Greater)
    assertEq(vec[1.0, float64.NAN].partialCmp(&vec[1.0, 2.0]), None)

    let a: Deque<int32> = [1, 2].intoIter().collect()
    let b: Deque<int32> = [1, 2, 3].intoIter().collect()
    assertEq(order(a.clone(), b.clone()), Ordering.Less)
    var c: Deque<int32> = Deque.new()
    c.pushBack(2)
    c.pushFront(1)
    assertEq(hashOf(&a), hashOf(&c))

    let x: SortedMap<int32, int32> = [(2, 1), (1, 1)].intoIter().collect()
    let y: SortedMap<int32, int32> = [(1, 1), (2, 2)].intoIter().collect()
    assertEq(order(x.clone(), y), Ordering.Less)
    let same: SortedMap<int32, int32> = [(1, 1), (2, 1)].intoIter().collect()
    assertEq(hashOf(&x), hashOf(&same))
    let s: SortedSet<int32> = [3, 1].intoIter().collect()
    let t: SortedSet<int32> = [1, 2].intoIter().collect()
    assertEq(order(s, t), Ordering.Greater)
}
