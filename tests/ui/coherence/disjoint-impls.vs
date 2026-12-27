//@ check-pass
// Implementations that can't apply to the same type.

package main

import "fmt"

struct A {}
struct B {}
struct Wrap<T> { value: T }

trait ByType {}
implement ByType for A {}
implement ByType for B {}
implement<a> ByType for &a A {}
implement<a> ByType for &a mut A {}
implement ByType for Wrap<int32> {}
implement ByType for Wrap<int64> {}
implement ByType for [uint8; 2] {}
implement ByType for [uint8; 3] {}
implement<T> ByType for (T,) {}
implement<T> ByType for (T, T) {}

// Different arguments of the trait.
trait Convert<T> {}
implement Convert<int32> for A {}
implement Convert<int64> for A {}
implement From<A> for B { func from(a: A) -> B { B {} } }
implement From<int32> for B { func from(n: int32) -> B { B {} } }

// `(T, Wrap<T>)` is never `(U, U)`.
trait Infinite {}
implement<T> Infinite for (T, Wrap<T>) {}
implement<T> Infinite for (T, T) {}

// The trait and the type are this module's, so nobody else can make the
// bound hold.
trait Named {}
implement Named for A {}
trait Bounded {}
implement<T: Named> Bounded for T {}
implement Bounded for B {}
implement<T: Named> Bounded for Wrap<T> {}

// `B` is this module's, so `Display` is never added to it elsewhere.
trait Shown {}
implement<T: fmt.Display> Shown for T {}
implement Shown for B {}

// An associated type decides.
trait Kind { type Is }
implement Kind for A { type Is = int32 }
implement Kind for B { type Is = int64 }
trait ByKind {}
implement<T: Kind<Is = int32>> ByKind for T {}
implement ByKind for B {}

// A bound on a recursive type is settled.
struct List { next: Option<Box<List>> }
trait Sendable {}
implement Sendable for List {}
implement Sendable for A {}

// Slices and `dyn Trait` have no size, and a parameter does.
trait Sizes {}
implement<T> Sizes for T {}
implement Sizes for [uint8] {}
implement Sizes for dyn Named {}

// Every one of a wrapper's kind is ruled out.
struct Cage<T> { value: T }
implement<T> !Send for Cage<T> {}
trait Moves {}
implement<T: Send> Moves for T {}
implement<T> Moves for Cage<T> {}

struct OnlySend {}
implement Send for OnlySend {}
implement !Sync for OnlySend {}

func main() {}
