/// A module for working with borrowed and owned data (`alloc/borrow`, merged with `core/borrow`).
package borrow

import { From } from "core/convert"
import { Borrow } from "core/borrow"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Default } from "core/default"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { Hash, Hasher } from "core/hash"
import { Deref } from "core/ops"
import { Option } from "core/option"
import { Str } from "core/str"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"

/// A generalization of `Clone` to borrowed data.
public trait ToOwned {
    /// The resulting type after obtaining ownership.
    type Owned: Borrow<Self>

    /// Creates owned data from borrowed data, usually by cloning.
    func toOwned(&self) -> Self.Owned
}

implement<T: Clone> ToOwned for T {
    type Owned = T

    func toOwned(&self) -> T {
        self.clone()
    }
}

implement<T> Borrow<[T]> for Vec<T> {
    func borrow(&self) -> &[T] {
        self.asSlice()
    }
}

implement<T: Clone> ToOwned for [T] {
    type Owned = Vec<T>

    func toOwned(&self) -> Vec<T> {
        self.toVec()
    }
}

implement Borrow<Str> for String {
    func borrow(&self) -> &string {
        self.asStr()
    }
}

implement ToOwned for Str {
    type Owned = String

    func toOwned(&self) -> String {
        String.from(self)
    }
}

/// A clone-on-write smart pointer: encloses either borrowed data or owned data,
/// cloning only when mutation or ownership is requested.
public enum Cow<a, B: ?Sized + ToOwned> {
    /// Borrowed data.
    Borrowed(&a B)
    /// Owned data.
    Owned(<B as ToOwned>.Owned)
}

implement<a, B: ?Sized + ToOwned> Cow<a, B> {
    /// Returns `true` if the data is borrowed, i.e. if `toMut` would require additional work.
    public func isBorrowed(&self) -> bool {
        match self {
            Cow.Borrowed(_) => true
            Cow.Owned(_) => false
        }
    }

    /// Returns `true` if the data is owned, i.e. if `toMut` would be a no-op.
    public func isOwned(&self) -> bool {
        !self.isBorrowed()
    }

    /// Acquires a mutable reference to the owned form of the data, cloning if borrowed.
    public func toMut(&mut self) -> &mut <B as ToOwned>.Owned {
        match self {
            Cow.Borrowed(b) => {
                *self = Cow.Owned(b.toOwned())
                match self {
                    Cow.Owned(o) => o
                    Cow.Borrowed(_) => unreachable()
                }
            }
            Cow.Owned(o) => o
        }
    }

    /// Extracts the owned data, cloning if it is not already owned.
    public func intoOwned(self) -> <B as ToOwned>.Owned {
        match self {
            Cow.Borrowed(b) => b.toOwned()
            Cow.Owned(o) => o
        }
    }
}

implement<a, B: ?Sized + ToOwned> Deref for Cow<a, B> {
    type Target = B

    func deref(&self) -> &B {
        match self {
            Cow.Borrowed(b) => b
            Cow.Owned(o) => Borrow.borrow(o)
        }
    }
}

implement<a, B: ?Sized + ToOwned> Clone for Cow<a, B> {
    func clone(&self) -> Cow<a, B> {
        match self {
            Cow.Borrowed(b) => Cow.Borrowed(*b)
            Cow.Owned(o) => Cow.Owned(Borrow.borrow(o).toOwned())
        }
    }
}

implement<a, B: ?Sized + ToOwned> Default for Cow<a, B>
where
    <B as ToOwned>.Owned: Default
{
    func default() -> Cow<a, B> {
        Cow.Owned(<B as ToOwned>.Owned.default())
    }
}

implement<a, b, B: ?Sized + ToOwned + PartialEq<C>, C: ?Sized + ToOwned> PartialEq<Cow<b, C>> for Cow<a, B> {
    func eq(&self, other: &Cow<b, C>) -> bool {
        PartialEq.eq(&**self, &**other)
    }
}

implement<a, B: ?Sized + ToOwned + Eq> Eq for Cow<a, B> {}

implement<a, B: ?Sized + ToOwned + PartialOrd> PartialOrd for Cow<a, B> {
    func partialCmp(&self, other: &Cow<a, B>) -> Option<Ordering> {
        PartialOrd.partialCmp(&**self, &**other)
    }
}

implement<a, B: ?Sized + ToOwned + Ord> Ord for Cow<a, B> {
    func cmp(&self, other: &Cow<a, B>) -> Ordering {
        Ord.cmp(&**self, &**other)
    }
}

implement<a, B: ?Sized + ToOwned + Hash> Hash for Cow<a, B> {
    func hash<H: Hasher>(&self, state: &mut H) {
        Hash.hash(&**self, state)
    }
}

implement<a, B: ?Sized + ToOwned + Debug> Debug for Cow<a, B> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Debug.fmt(&**self, f)?
    }
}

implement<a, B: ?Sized + ToOwned + Display> Display for Cow<a, B> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Display.fmt(&**self, f)?
    }
}

implement<a> From<&a string> for Cow<a, Str> {
    func from(s: &a string) -> Cow<a, Str> { Cow.Borrowed(s) }
}

implement<a> From<String> for Cow<a, Str> {
    func from(s: String) -> Cow<a, Str> { Cow.Owned(s) }
}

implement<a, T: Clone> From<&a [T]> for Cow<a, [T]> {
    func from(items: &a [T]) -> Cow<a, [T]> { Cow.Borrowed(items) }
}

implement<a, T: Clone> From<Vec<T>> for Cow<a, [T]> {
    func from(items: Vec<T>) -> Cow<a, [T]> { Cow.Owned(items) }
}
