/// Dynamic typing and type reflection (`core/any`, Rust's `core::any`):
/// `TypeId`, `typeName`, and the `Any` trait, whose `dyn Any` values can be
/// downcast back to their concrete type.
package any

import { Option } from "core/option"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Debug, Formatter, Error as FmtError } from "core/fmt"

@intrinsic("type_id")
func typeIdIntrinsic<T: ?Sized>() -> uint128 {
    0
}

@intrinsic("type_name")
func typeNameIntrinsic<T: ?Sized>() -> &static string {
    ""
}

/// A type's identity: equal for the same type, different for different
/// ones, within one program.
public struct TypeId {
    t: uint128
}

implement TypeId {
    /// The `TypeId` of `T`.
    public func of<T: ?Sized + static>() -> TypeId {
        TypeId { t: typeIdIntrinsic<T>() }
    }
}

implement Copy for TypeId {}
implement Clone for TypeId {
    func clone(&self) -> TypeId { *self }
}
implement PartialEq for TypeId {
    func eq(&self, other: &TypeId) -> bool { self.t == other.t }
}
implement Eq for TypeId {}
implement PartialOrd for TypeId {
    func partialCmp(&self, other: &TypeId) -> Option<Ordering> { Option.Some(self.t.cmp(&other.t)) }
}
implement Ord for TypeId {
    func cmp(&self, other: &TypeId) -> Ordering { self.t.cmp(&other.t) }
}
implement Hash for TypeId {
    func hash<H: Hasher>(&self, state: &mut H) {
        // The id is already a hash: its low half is enough (Rust's too).
        state.writeU64(self.t as uint64)
    }
}
implement Debug for TypeId {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        write(f, "TypeId({:#034x})", self.t)?
    }
}

/// The name of `T`, for diagnostics: not unique, and not stable between
/// compiler versions.
public func typeName<T: ?Sized>() -> &static string {
    typeNameIntrinsic<T>()
}

/// The name of the type of `val`, for diagnostics (`typeName`).
public func typeNameOfVal<T: ?Sized>(_val: &T) -> &static string {
    typeNameIntrinsic<T>()
}

/// A value whose type is known at run time: every `static` type is `Any`,
/// and a `&dyn Any` can be downcast back to its type.
public trait Any: static {
    /// The `TypeId` of `self`'s type.
    func typeId(&self) -> TypeId
}

implement<T: ?Sized + static> Any for T {
    func typeId(&self) -> TypeId {
        TypeId.of<T>()
    }
}

implement dyn Any {
    /// Whether the value is a `T`.
    public func is<T: Any>(&self) -> bool {
        self.typeId() == TypeId.of<T>()
    }

    /// The value as a `&T`, if it is one.
    public func downcastRef<T: Any>(&self) -> Option<&T> {
        if self.is<T>() {
            Option.Some(unsafe { &*(self as *const dyn Any as *const T) })
        } else {
            Option.None
        }
    }

    /// The value as a `&mut T`, if it is one.
    public func downcastMut<T: Any>(&mut self) -> Option<&mut T> {
        if self.is<T>() {
            Option.Some(unsafe { &mut *(self as *mut dyn Any as *mut T) })
        } else {
            Option.None
        }
    }
}

implement Debug for dyn Any {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("Any { .. }")?
    }
}
