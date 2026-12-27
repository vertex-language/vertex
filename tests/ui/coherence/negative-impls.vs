// A type can't both have a trait and rule it out.

package main

import { PhantomPinned } from "marker"

struct S {}
implement Send for S {}
implement !Send for S {} //~ ERROR `core.marker.Send` is both implemented and ruled out for `S`

struct Wrap<T> { value: T }
implement<T> !Sync for Wrap<T> {}
implement Sync for Wrap<int32> {} //~ ERROR `core.marker.Sync` is both implemented and ruled out for `Wrap<int32>`

struct Twice {}
implement !Send for Twice {}
implement !Send for Twice {} //~ ERROR conflicting implementations of trait `core.marker.Send` for type `Twice`

// `PhantomPinned` is `core`'s, which rules `Unpin` out.
implement Unpin for PhantomPinned {}
//~^ ERROR cannot implement `core.marker.Unpin` for `core.marker.PhantomPinned` in this module
//~| ERROR `core.marker.Unpin` is both implemented and ruled out for `core.marker.PhantomPinned`

func main() {}
