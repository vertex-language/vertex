// Two implementations of a trait that can apply to the same type.

package main

import "fmt"

struct S {}
struct Wrap<T> { value: T }

trait Same {}
implement Same for S {}
implement Same for S {} //~ ERROR conflicting implementations of trait `Same` for type `S`

// A blanket implementation covers every type.
trait Blanket {}
implement<T> Blanket for T {}
implement Blanket for S {} //~ ERROR conflicting implementations of trait `Blanket` for type `S`

trait TwoBlankets {}
implement<T: Clone> TwoBlankets for T {}
implement<T: Copy> TwoBlankets for T {} //~ ERROR conflicting implementations of trait `TwoBlankets`

trait Inner {}
implement<T> Inner for Wrap<T> {}
implement Inner for Wrap<int32> {} //~ ERROR conflicting implementations of trait `Inner` for type `Wrap<int32>`

trait Pairs {}
implement<T> Pairs for (T, int32) {}
implement<T> Pairs for (int32, T) {} //~ ERROR conflicting implementations of trait `Pairs` for type `(int32, int32)`

// The trait's arguments count too.
trait Convert<T> {}
implement<T> Convert<T> for S {}
implement Convert<int32> for S {} //~ ERROR conflicting implementations of trait `Convert<int32>` for type `S`

// The bound holds for `S`.
trait Named {}
implement Named for S {}
trait Bounded {}
implement<T: Named> Bounded for T {}
implement Bounded for S {} //~ ERROR conflicting implementations of trait `Bounded` for type `S`

// Lifetimes don't tell implementations apart.
trait Life {}
implement<a> Life for &a S {}
implement Life for &static S {} //~ ERROR conflicting implementations of trait `Life` for type `&S`

// Another module's trait and implementation.
implement<T> From<Wrap<T>> for Wrap<T> {} //~ ERROR conflicting implementations of trait `core.convert.From<Wrap<_>>` for type `Wrap<_>`

// `core` could implement `Display` for `[uint8]` one day.
trait Later {}
implement<T: fmt.Display> Later for T {}
implement Later for Vec<uint8> {} //~ ERROR conflicting implementations of trait `Later` for type `alloc.vec.Vec<uint8>`

// Three of the same: one error for each after the first.
trait Three {}
implement Three for S {}
implement Three for S {} //~ ERROR conflicting implementations of trait `Three` for type `S`
implement Three for S {} //~ ERROR conflicting implementations of trait `Three` for type `S`

// `!Sync for Half<int32>` doesn't rule out the other `Half`s.
struct Half<T> { value: T }
implement !Sync for Half<int32> {}
trait Shared {}
implement<T: Sync> Shared for T {}
implement<T> Shared for Half<T> {} //~ ERROR conflicting implementations of trait `Shared` for type `Half<_>`

// `Make<int32>` is all `S` has here, but another module can add its own.
trait Make<T> {}
implement Make<int32> for S {}
trait Small {}
implement Small for int64 {}
trait Made {}
implement<T: Small> Made for (S, T) where S: Make<T> {}
implement<T> Made for (S, T) {} //~ ERROR conflicting implementations of trait `Made` for type `(S, _)`

// `&_` may be another module's type.
trait Local {}
trait ByRef {}
implement<T: Local> ByRef for T {}
implement<a, T> ByRef for &a T {} //~ ERROR conflicting implementations of trait `ByRef` for type `&_`

// A `string` has a size (it's Rust's `String`), so the parameter covers it.
trait Text {}
implement<T> Text for T {}
implement Text for string {} //~ ERROR conflicting implementations of trait `Text` for type `string`

func main() {}
