// Constructors used as functions, with the whole library: generic ones, and
// values that need dropping.

package coretests_tests

import { Rc } from "rc"

struct Meters(float64)

enum Shape { Circle(Meters); Named(string); Empty }

@test
func constructorsMap() {
    let lengths: Vec<Meters> = [1.5, 2.5].intoIter().map(Meters).collect()
    assertEq(lengths[1].0, 2.5)
    match Some(3.0).map(Meters).mapOr(Shape.Empty, Shape.Circle) {
        Shape.Circle(r) => assertEq(r.0, 3.0)
        _ => panic("not a circle")
    }
    match Some("a".toString()).map(Shape.Named) {
        Some(Shape.Named(s)) => assertEq(s, "a")
        _ => panic("not named")
    }
    let options: Vec<Option<string>> = ["a", "b"].iter().map(func(s) { s.toString() }).map(Some).collect()
    assertEq(options, [Some("a".toString()), Some("b".toString())])
}

@test
func constructorsDropOnce() {
    let shared = Rc.new(1)
    let wrapped: Vec<Option<Rc<int32>>> = [shared.clone(), shared.clone()].intoIter().map(Some).collect()
    assertEq(Rc.strongCount(&shared), 3)
    drop(wrapped)
    assertEq(Rc.strongCount(&shared), 1)
}
