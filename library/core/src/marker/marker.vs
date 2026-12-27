/// Primitive traits and types representing basic properties of types (`core/marker`).
package marker

import { Clone } from "core/clone"
import { Eq, Ord, Ordering, PartialEq, PartialOrd } from "core/cmp"
import { Default } from "core/default"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { Hash, Hasher } from "core/hash"
import { Option } from "core/option"

/// Types whose values can be duplicated simply by copying bits.
@lang("copy")
public trait Copy {}

/// Types with a constant size known at compile time.
@lang("sized")
public trait Sized {}

/// Types that can be transferred across thread boundaries.
@lang("send")
public unsafe trait Send {}

/// Types for which it is safe to share references between threads.
@lang("sync")
public unsafe trait Sync {}

/// Types that do not care about being moved after pinning.
@lang("unpin")
public trait Unpin {}

/// Zero-sized type used to mark things that "act like" they own a `T`.
@lang("PhantomData")
public struct PhantomData<T>

implement<T> Copy for PhantomData<T> {}

implement<T> Clone for PhantomData<T> {
    func clone(&self) -> PhantomData<T> { PhantomData }
}

implement<T> Default for PhantomData<T> {
    func default() -> PhantomData<T> { PhantomData }
}

implement<T> PartialEq for PhantomData<T> {
    func eq(&self, other: &PhantomData<T>) -> bool { true }
}

implement<T> Eq for PhantomData<T> {}

implement<T> PartialOrd for PhantomData<T> {
    func partialCmp(&self, other: &PhantomData<T>) -> Option<Ordering> { Option.Some(Ordering.Equal) }
}

implement<T> Ord for PhantomData<T> {
    func cmp(&self, other: &PhantomData<T>) -> Ordering { Ordering.Equal }
}

implement<T> Hash for PhantomData<T> {
    func hash<H: Hasher>(&self, state: &mut H) {}
}

implement<T> Debug for PhantomData<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr("PhantomData")? }
}

/// A marker type which does not implement `Unpin`.
public struct PhantomPinned

implement Copy for PhantomPinned {}
implement !Unpin for PhantomPinned {}
