// `TypeId`, `typeName`, `Any` and downcasting.

package coretests_tests

import { Any, TypeId, typeName, typeNameOfVal } from "any"
import { Box } from "boxed"
import { String } from "string"
import { Vec } from "vec"

struct Point {
    x: int32
}

@test
func typeIds() {
    assertEq(TypeId.of<int32>(), TypeId.of<int32>())
    assertNe(TypeId.of<int32>(), TypeId.of<uint32>())
    assertEq(TypeId.of<Vec<String>>(), TypeId.of<Vec<String>>())
    assertNe(TypeId.of<Vec<String>>(), TypeId.of<Vec<int32>>())
    assertNe(TypeId.of<Point>(), TypeId.of<(int32,)>())
    assertNe(TypeId.of<&int32>(), TypeId.of<&mut int32>())
    // Lifetimes don't count, as in Rust.
    assertEq(TypeId.of<&static string>(), (&"x").typeId())
    assert(TypeId.of<uint8>() < TypeId.of<uint16>() || TypeId.of<uint8>() > TypeId.of<uint16>())
}

@test
func names() {
    assertEq(typeName<int32>(), "int32")
    assertEq(typeName<Option<String>>(), "Option<string>")
    assertEq(typeNameOfVal(&1.5), "float64")
}

func describe(v: &dyn Any) -> String {
    if let Some(n) = v.downcastRef<int32>() {
        format("int32 {}", n)
    } else if let Some(p) = v.downcastRef<Point>() {
        format("Point {}", p.x)
    } else {
        format("{:?}", v)
    }
}

@test
func downcasting() {
    assertEq(describe(&5), "int32 5")
    assertEq(describe(&Point { x: 2 }), "Point 2")
    assertEq(describe(&"s"), "Any { .. }")
    var b: Box<dyn Any> = Box.new(7 as int32)
    assert(b.is<int32>() && !b.is<int64>())
    if let Some(x) = b.downcastMut<int32>() {
        *x += 1
    }
    assertEq(b.downcastRef<int32>(), Some(&8))
    assertEq(b.downcastRef<String>(), None)
    let items: Vec<Box<dyn Any>> = vec[Box.new(1 as int32), Box.new(String.from("two")), Box.new(Point { x: 3 })]
    let ints = items.iter().filter(func(a) { a.is<int32>() }).count()
    assertEq(ints, 1)
}
