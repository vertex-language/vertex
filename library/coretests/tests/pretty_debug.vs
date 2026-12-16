// `{:#?}` puts each entry of a collection on its own line, and nests.

package coretests_tests

import { Deque, HashMap, HashSet, SortedMap, SortedSet } from "collections"

@test
func prettyCollections() {
    let v = [[1, 2].toVec(), Vec.new()].toVec()
    assertEq(format("{v:?}"), "[[1, 2], []]")
    assertEq(format("{v:#?}"), "[\n    [\n        1,\n        2,\n    ],\n    [],\n]")

    var map = SortedMap.new()
    map.insert("a", Some(1))
    map.insert("b", None)
    assertEq(format("{map:?}"), "{\"a\": Some(1), \"b\": None}")
    assertEq(format("{map:#?}"), "{\n    \"a\": Some(\n        1,\n    ),\n    \"b\": None,\n}")

    var set = SortedSet.new()
    set.insert(1)
    assertEq(format("{set:?} {set:#?}"), "{1} {\n    1,\n}")
    var deque = Deque.new()
    deque.pushBack(1)
    assertEq(format("{deque:?} {deque:#?}"), "[1] [\n    1,\n]")

    var hashed = HashMap.new()
    hashed.insert(1, 'x')
    assertEq(format("{hashed:?} {hashed:#?}"), "{1: 'x'} {\n    1: 'x',\n}")
    var hashes = HashSet.new()
    hashes.insert(1)
    assertEq(format("{hashes:?} {hashes:#?}"), "{1} {\n    1,\n}")
}
