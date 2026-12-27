// Another module's trait, for types that aren't this module's.

package main

import "fmt"

struct S {}
struct Wrap<T> { value: T }

implement fmt.Display for Vec<int32> { //~ ERROR cannot implement `core.fmt.Display` for `alloc.vec.Vec<int32>` in this module
    func fmt(&self, f: &mut fmt.Formatter) -> fmt.Result { f.writeStr("x") }
}

// The built-in types are `core`'s.
implement From<bool> for (int32, int32) { //~ ERROR cannot implement `core.convert.From<bool>` for `(int32, int32)` in this module
    func from(b: bool) -> (int32, int32) { (0, 0) }
}

// `Vec<S>` is still `alloc`'s.
implement Default for [S; 2] { //~ ERROR cannot implement `core.default.Default` for `[S; 2]` in this module
    func default() -> [S; 2] { [S {}, S {}] }
}
implement From<Vec<S>> for string { //~ ERROR cannot implement `core.convert.From<alloc.vec.Vec<S>>` for `string` in this module
    func from(v: Vec<S>) -> string { "" }
}

// Ruling a trait out follows the same rule.
implement !Send for Vec<S> {} //~ ERROR cannot rule out `core.marker.Send` for `alloc.vec.Vec<S>` in this module

// `T` may be another module's type.
implement<T> fmt.Binary for T {
//~^ ERROR cannot implement `core.fmt.Binary` for any type `T` in this module
//~| ERROR conflicting implementations of trait `core.fmt.Binary` for type `int8`
    func fmt(&self, f: &mut fmt.Formatter) -> fmt.Result { f.writeStr("x") }
}
implement<a, T> fmt.Octal for &a T { //~ ERROR cannot implement `core.fmt.Octal` for any type `T` in this module
    func fmt(&self, f: &mut fmt.Formatter) -> fmt.Result { f.writeStr("x") }
}

// A type of this module after it is too late.
implement<T> PartialEq<S> for T { //~ ERROR cannot implement `core.cmp.PartialEq<S>` for any type `T` in this module
    func eq(&self, other: &S) -> bool { true }
}

func main() {}
