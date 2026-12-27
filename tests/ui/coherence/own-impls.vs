//@ check-pass
// Implementations a module may have: for its own traits, or its own types.

package main

import "fmt"
import "vec"

struct S {}
struct Wrap<T> { value: T }
class Node { let id: int32 }

// Its own trait, for any type.
trait Named {}
implement Named for int32 {}
implement Named for Vec<int32> {}
trait Every {}
implement<T> Every for T {}

// Another module's trait, for its own type.
implement fmt.Display for S {
    func fmt(&self, f: &mut fmt.Formatter) -> fmt.Result { f.writeStr("S") }
}
implement<T> Default for Wrap<Vec<T>> {
    func default() -> Self { Wrap { value: Vec.new() } }
}
implement fmt.Debug for Node {
    func fmt(&self, f: &mut fmt.Formatter) -> fmt.Result { f.writeStr("Node") }
}
implement fmt.Display for dyn Named {
    func fmt(&self, f: &mut fmt.Formatter) -> fmt.Result { f.writeStr("dyn") }
}
implement !Send for S {}

// A reference or a `Box` belongs with what it holds.
implement<a> IntoIterator for &a S {
    type Item = int32
    type IntoIter = vec.IntoIter<int32>
    func intoIter(self) -> vec.IntoIter<int32> { Vec.new().intoIter() }
}
implement Default for Box<S> {
    func default() -> Box<S> { Box.new(S {}) }
}

// Its own type as an argument of the trait.
implement From<S> for int64 { func from(s: S) -> int64 { 0 } }
implement PartialEq<S> for Vec<int32> { func eq(&self, other: &S) -> bool { true } }
implement<T> From<Wrap<T>> for Vec<T> { func from(w: Wrap<T>) -> Vec<T> { Vec.new() } }
// Any parameter may follow it.
implement<T> PartialEq<T> for S { func eq(&self, other: &T) -> bool { true } }

func main() {}
