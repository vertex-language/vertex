// Range types (`core/ops`).

package ops

import { Clone } from "core/clone"
import { Eq, PartialEq, PartialOrd } from "core/cmp"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { Hash, Hasher } from "core/hash"
import { Copy } from "core/marker"
import { Result } from "core/result"

/// An endpoint of a range of keys.
public enum Bound<T> {
    Included(T)
    Excluded(T)
    Unbounded
}

/// A (half-open) range bounded inclusively below and exclusively above (`start..end`).
@lang("Range")
public struct Range<Idx> {
    public start: Idx
    public end: Idx
}

implement<Idx: PartialOrd<Idx>> Range<Idx> {
    public func isEmpty(&self) -> bool {
        !(self.start < self.end)
    }

    public func contains(&self, item: &Idx) -> bool {
        !(*item < self.start) && (*item < self.end)
    }
}

/// A range only bounded inclusively below (`start..`).
@lang("RangeFrom")
public struct RangeFrom<Idx> {
    public start: Idx
}

implement<Idx: PartialOrd<Idx>> RangeFrom<Idx> {
    public func contains(&self, item: &Idx) -> bool {
        !(*item < self.start)
    }
}

/// A range only bounded exclusively above (`..end`).
@lang("RangeTo")
public struct RangeTo<Idx> {
    public end: Idx
}

implement<Idx: PartialOrd<Idx>> RangeTo<Idx> {
    public func contains(&self, item: &Idx) -> bool {
        *item < self.end
    }
}

/// An unbounded range (`..`).
@lang("RangeFull")
public struct RangeFull

/// A range bounded inclusively below and above (`start..=end`).
@lang("RangeInclusive")
public struct RangeInclusive<Idx> {
    start: Idx
    end: Idx
    exhausted: bool
}

implement<Idx> RangeInclusive<Idx> {
    @lang("rangeInclusiveNew")
    public func new(start: Idx, end: Idx) -> RangeInclusive<Idx> {
        RangeInclusive { start, end, exhausted: false }
    }

    public func start(&self) -> &Idx {
        &self.start
    }

    public func end(&self) -> &Idx {
        &self.end
    }

    public func intoInner(self) -> (Idx, Idx) {
        (self.start, self.end)
    }
}

implement<Idx: PartialOrd<Idx>> RangeInclusive<Idx> {
    public func isEmpty(&self) -> bool {
        self.exhausted || !(self.start <= self.end)
    }

    public func contains(&self, item: &Idx) -> bool {
        !self.exhausted && !(*item < self.start) && (*item <= self.end)
    }
}

/// A range only bounded inclusively above (`..=end`).
@lang("RangeToInclusive")
public struct RangeToInclusive<Idx> {
    public end: Idx
}

implement<Idx: PartialOrd<Idx>> RangeToInclusive<Idx> {
    public func contains(&self, item: &Idx) -> bool {
        *item <= self.end
    }
}

/// What every range type has in common: where it starts and ends (Rust's
/// `RangeBounds`). A function that takes any range bounds its parameter
/// with it, as `Bytes.slice` does.
public trait RangeBounds<T> {
    /// The start bound.
    func startBound(&self) -> Bound<&T>

    /// The end bound.
    func endBound(&self) -> Bound<&T>
}

implement<T> RangeBounds<T> for RangeFull {
    func startBound(&self) -> Bound<&T> { Bound.Unbounded }
    func endBound(&self) -> Bound<&T> { Bound.Unbounded }
}

implement<T> RangeBounds<T> for Range<T> {
    func startBound(&self) -> Bound<&T> { Bound.Included(&self.start) }
    func endBound(&self) -> Bound<&T> { Bound.Excluded(&self.end) }
}

implement<T> RangeBounds<T> for RangeFrom<T> {
    func startBound(&self) -> Bound<&T> { Bound.Included(&self.start) }
    func endBound(&self) -> Bound<&T> { Bound.Unbounded }
}

implement<T> RangeBounds<T> for RangeTo<T> {
    func startBound(&self) -> Bound<&T> { Bound.Unbounded }
    func endBound(&self) -> Bound<&T> { Bound.Excluded(&self.end) }
}

implement<T> RangeBounds<T> for RangeInclusive<T> {
    func startBound(&self) -> Bound<&T> { Bound.Included(&self.start) }
    func endBound(&self) -> Bound<&T> {
        // An exhausted `a..=b` iterator is empty (as Rust's is).
        if self.exhausted { Bound.Excluded(&self.end) } else { Bound.Included(&self.end) }
    }
}

implement<T> RangeBounds<T> for RangeToInclusive<T> {
    func startBound(&self) -> Bound<&T> { Bound.Unbounded }
    func endBound(&self) -> Bound<&T> { Bound.Included(&self.end) }
}

implement<T> RangeBounds<T> for (Bound<T>, Bound<T>) {
    func startBound(&self) -> Bound<&T> { self.0.asRef() }
    func endBound(&self) -> Bound<&T> { self.1.asRef() }
}

implement<T> Bound<T> {
    /// A bound on a reference to the value (Rust's `Bound::as_ref`).
    public func asRef(&self) -> Bound<&T> {
        match self {
            Bound.Included(x) => Bound.Included(x)
            Bound.Excluded(x) => Bound.Excluded(x)
            Bound.Unbounded => Bound.Unbounded
        }
    }
}

// Ranges compare and hash by their bounds, and print as they are written.

implement<Idx: PartialEq> PartialEq for Range<Idx> {
    func eq(&self, other: &Range<Idx>) -> bool { self.start == other.start && self.end == other.end }
}

implement<Idx: Eq> Eq for Range<Idx> {}

implement<Idx: Hash> Hash for Range<Idx> {
    func hash<H: Hasher>(&self, state: &mut H) {
        self.start.hash(state)
        self.end.hash(state)
    }
}

implement<Idx: Debug> Debug for Range<Idx> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        Debug.fmt(&self.start, f)?
        f.writeStr("..")?
        Debug.fmt(&self.end, f)
    }
}

implement<Idx: PartialEq> PartialEq for RangeFrom<Idx> {
    func eq(&self, other: &RangeFrom<Idx>) -> bool { self.start == other.start }
}

implement<Idx: Eq> Eq for RangeFrom<Idx> {}

implement<Idx: Hash> Hash for RangeFrom<Idx> {
    func hash<H: Hasher>(&self, state: &mut H) {
        self.start.hash(state)
    }
}

implement<Idx: Debug> Debug for RangeFrom<Idx> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        Debug.fmt(&self.start, f)?
        f.writeStr("..")
    }
}

implement<Idx: PartialEq> PartialEq for RangeTo<Idx> {
    func eq(&self, other: &RangeTo<Idx>) -> bool { self.end == other.end }
}

implement<Idx: Eq> Eq for RangeTo<Idx> {}

implement<Idx: Hash> Hash for RangeTo<Idx> {
    func hash<H: Hasher>(&self, state: &mut H) {
        self.end.hash(state)
    }
}

implement<Idx: Debug> Debug for RangeTo<Idx> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("..")?
        Debug.fmt(&self.end, f)
    }
}

implement<Idx: PartialEq> PartialEq for RangeInclusive<Idx> {
    func eq(&self, other: &RangeInclusive<Idx>) -> bool { self.start == other.start && self.end == other.end && self.exhausted == other.exhausted }
}

implement<Idx: Eq> Eq for RangeInclusive<Idx> {}

implement<Idx: Hash> Hash for RangeInclusive<Idx> {
    func hash<H: Hasher>(&self, state: &mut H) {
        self.start.hash(state)
        self.end.hash(state)
        self.exhausted.hash(state)
    }
}

implement<Idx: Debug> Debug for RangeInclusive<Idx> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        Debug.fmt(&self.start, f)?
        f.writeStr("..=")?
        Debug.fmt(&self.end, f)?
        if self.exhausted {
            f.writeStr(" (exhausted)")?
        }
        Result.Ok(())
    }
}

implement<Idx: PartialEq> PartialEq for RangeToInclusive<Idx> {
    func eq(&self, other: &RangeToInclusive<Idx>) -> bool { self.end == other.end }
}

implement<Idx: Eq> Eq for RangeToInclusive<Idx> {}

implement<Idx: Hash> Hash for RangeToInclusive<Idx> {
    func hash<H: Hasher>(&self, state: &mut H) {
        self.end.hash(state)
    }
}

implement<Idx: Debug> Debug for RangeToInclusive<Idx> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("..=")?
        Debug.fmt(&self.end, f)
    }
}

implement PartialEq for RangeFull {
    func eq(&self, other: &RangeFull) -> bool { true }
}

implement Eq for RangeFull {}

implement Debug for RangeFull {
    func fmt(&self, f: &mut Formatter) -> FmtResult { f.writeStr("..") }
}

implement<T: PartialEq> PartialEq for Bound<T> {
    func eq(&self, other: &Bound<T>) -> bool {
        match (self, other) {
            (Bound.Included(a), Bound.Included(b)) | (Bound.Excluded(a), Bound.Excluded(b)) => a == b
            (Bound.Unbounded, Bound.Unbounded) => true
            _ => false
        }
    }
}

implement<T: Eq> Eq for Bound<T> {}

implement<T: Hash> Hash for Bound<T> {
    func hash<H: Hasher>(&self, state: &mut H) {
        match self {
            Bound.Included(v) => {
                state.writeU8(0)
                v.hash(state)
            }
            Bound.Excluded(v) => {
                state.writeU8(1)
                v.hash(state)
            }
            Bound.Unbounded => state.writeU8(2)
        }
    }
}

implement<T: Debug> Debug for Bound<T> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match self {
            Bound.Included(v) => f.debugTuple("Included").field(v).finish()
            Bound.Excluded(v) => f.debugTuple("Excluded").field(v).finish()
            Bound.Unbounded => f.writeStr("Unbounded")
        }
    }
}

implement<Idx: Clone> Clone for Range<Idx> {
    func clone(&self) -> Range<Idx> { Range { start: self.start.clone(), end: self.end.clone() } }
}

implement<Idx: Clone> Clone for RangeFrom<Idx> {
    func clone(&self) -> RangeFrom<Idx> { RangeFrom { start: self.start.clone() } }
}

implement<Idx: Clone> Clone for RangeTo<Idx> {
    func clone(&self) -> RangeTo<Idx> { RangeTo { end: self.end.clone() } }
}

implement<Idx: Clone> Clone for RangeInclusive<Idx> {
    func clone(&self) -> RangeInclusive<Idx> { RangeInclusive { start: self.start.clone(), end: self.end.clone(), exhausted: self.exhausted.clone() } }
}

implement<Idx: Clone> Clone for RangeToInclusive<Idx> {
    func clone(&self) -> RangeToInclusive<Idx> { RangeToInclusive { end: self.end.clone() } }
}

implement<Idx: Copy> Copy for RangeTo<Idx> {}
implement<Idx: Copy> Copy for RangeToInclusive<Idx> {}
implement Copy for RangeFull {}

implement Clone for RangeFull {
    func clone(&self) -> RangeFull { RangeFull }
}

implement<T: Copy> Copy for Bound<T> {}

implement<T: Clone> Clone for Bound<T> {
    func clone(&self) -> Bound<T> {
        match self {
            Bound.Included(v) => Bound.Included(v.clone())
            Bound.Excluded(v) => Bound.Excluded(v.clone())
            Bound.Unbounded => Bound.Unbounded
        }
    }
}
