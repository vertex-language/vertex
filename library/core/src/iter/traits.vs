// Composable external iteration traits (`core/iter`).

package iter

import { Option } from "core/option"
import { FnMut, ControlFlow, Try, FromResidual } from "core/ops"
import { PartialEq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { Default } from "core/default"

/// A trait for dealing with iterators.
@mustUse("iterators are lazy and do nothing unless consumed")
public trait Iterator {
    type Item

    @lang("next")
    func next(&mut self) -> Option<Self.Item>

    /// Returns the bounds on the remaining length of the iterator.
    func sizeHint(&self) -> (uint, Option<uint>) {
        (0, Option.None)
    }

    func count(var self) -> uint {
        var n: uint = 0
        loop {
            match self.next() {
                Option.Some(_) => { n += 1 }
                Option.None => break
            }
        }
        n
    }

    func last(var self) -> Option<Self.Item> {
        var last: Option<Self.Item> = Option.None
        loop {
            match self.next() {
                Option.Some(x) => { last = Option.Some(x) }
                Option.None => break
            }
        }
        last
    }

    func nth(&mut self, var n: uint) -> Option<Self.Item> {
        loop {
            match self.next() {
                Option.Some(x) => {
                    if n == 0 {
                        return Option.Some(x)
                    }
                    n -= 1
                }
                Option.None => return Option.None
            }
        }
    }

    func fold<B, F: FnMut(B, Self.Item) -> B>(var self, init: B, var f: F) -> B {
        var accum = init
        loop {
            match self.next() {
                Option.Some(x) => { accum = f(accum, x) }
                Option.None => break
            }
        }
        accum
    }

    func forEach<F: FnMut(Self.Item)>(var self, var f: F) {
        loop {
            match self.next() {
                Option.Some(x) => f(x)
                Option.None => break
            }
        }
    }

    /// An iterator method that applies a fallible function as long as it produces
    /// successfully, returning the final accumulator or the first error/break.
    func tryFold<B, F, R>(&mut self, init: B, var f: F) -> R
    where
        F: FnMut(B, Self.Item) -> R,
        R: Try<Output = B> + FromResidual<<R as Try>.Residual>
    {
        var accum = init
        loop {
            match self.next() {
                Option.Some(x) => match f(accum, x).branch() {
                    ControlFlow.Continue(v) => { accum = v }
                    ControlFlow.Break(r) => return FromResidual.fromResidual(r)
                }
                Option.None => break
            }
        }
        Try.fromOutput(accum)
    }

    /// Applies a fallible function to each item in turn, stopping at the first error.
    func tryForEach<F, R>(&mut self, var f: F) -> R
    where
        F: FnMut(Self.Item) -> R,
        R: Try<Output = ()> + FromResidual<<R as Try>.Residual>
    {
        self.tryFold((), func(_acc: (), x: Self.Item) -> R { f(x) })
    }

    func any<F: FnMut(Self.Item) -> bool>(&mut self, var f: F) -> bool {
        self.tryForEach(func(x: Self.Item) -> ControlFlow<(), ()> {
            if f(x) { ControlFlow.Break(()) } else { ControlFlow.Continue(()) }
        }).isBreak()
    }

    func all<F: FnMut(Self.Item) -> bool>(&mut self, var f: F) -> bool {
        self.tryForEach(func(x: Self.Item) -> ControlFlow<(), ()> {
            if f(x) { ControlFlow.Continue(()) } else { ControlFlow.Break(()) }
        }).isContinue()
    }

    func find<P: for<a> FnMut(&a Self.Item) -> bool>(&mut self, var predicate: P) -> Option<Self.Item> {
        self.tryForEach(func(x: Self.Item) -> ControlFlow<Self.Item, ()> {
            if predicate(&x) { ControlFlow.Break(x) } else { ControlFlow.Continue(()) }
        }).breakValue()
    }

    /// Applies `f` to the elements of the iterator and returns the first non-`None` result.
    func findMap<B, F: FnMut(Self.Item) -> Option<B>>(&mut self, var f: F) -> Option<B> {
        loop {
            match self.next() {
                Option.Some(x) => {
                    if let Option.Some(y) = f(x) {
                        return Option.Some(y)
                    }
                }
                Option.None => return Option.None
            }
        }
    }

    func position<P: FnMut(Self.Item) -> bool>(&mut self, var predicate: P) -> Option<uint> {
        var i: uint = 0
        loop {
            match self.next() {
                Option.Some(x) => {
                    if predicate(x) {
                        return Option.Some(i)
                    }
                    i += 1
                }
                Option.None => return Option.None
            }
        }
    }

    func take(self, n: uint) -> Take<Self> {
        Take { iter: self, n }
    }

    func skip(self, n: uint) -> Skip<Self> {
        Skip { iter: self, n }
    }

    func stepBy(self, step: uint) -> StepBy<Self> {
        StepBy.new(self, step)
    }

    func enumerate(self) -> Enumerate<Self> {
        Enumerate { iter: self, count: 0 }
    }

    func chain<U: IntoIterator>(self, other: U) -> Chain<Self, <U as IntoIterator>.IntoIter> {
        Chain { a: Option.Some(self), b: Option.Some(other.intoIter()) }
    }

    func zip<U: IntoIterator>(self, other: U) -> Zip<Self, <U as IntoIterator>.IntoIter> {
        Zip { a: self, b: other.intoIter() }
    }

    func map<B, F: FnMut(Self.Item) -> B>(self, f: F) -> Map<Self, F> {
        Map { iter: self, f }
    }

    func filter<P: for<a> FnMut(&a Self.Item) -> bool>(self, predicate: P) -> Filter<Self, P> {
        Filter { iter: self, predicate }
    }

    /// Iterates from the back (Rust's `Iterator::rev`).
    func rev(self) -> Rev<Self> where Self: DoubleEndedIterator {
        Rev { iter: self }
    }

    /// Creates an iterator which can use the `peek` method to look at the next
    /// element of the iterator without consuming it.
    func peekable(self) -> Peekable<Self> {
        Peekable { iter: self, peeked: Option.None }
    }

    /// Creates an iterator that both filters and maps.
    func filterMap<B, F: FnMut(Self.Item) -> Option<B>>(self, f: F) -> FilterMap<Self, F> {
        FilterMap { iter: self, f }
    }

    /// Creates an iterator that works like `map`, but flattens nested structure.
    func flatMap<U: IntoIterator, F: FnMut(Self.Item) -> U>(self, f: F) -> FlatMap<Self, U, F> {
        FlatMap { iter: self, f, front: Option.None }
    }

    /// Creates an iterator that flattens nested structure.
    func flatten(self) -> Flatten<Self, <Self.Item as IntoIterator>.IntoIter>
    where
        Self.Item: IntoIterator
    {
        Flatten { iter: self, front: Option.None }
    }

    /// Creates an iterator that yields elements while `predicate` returns `true`.
    func takeWhile<P: for<a> FnMut(&a Self.Item) -> bool>(self, predicate: P) -> TakeWhile<Self, P> {
        TakeWhile { iter: self, flag: false, predicate }
    }

    /// Creates an iterator that skips elements while `predicate` returns `true`.
    func skipWhile<P: for<a> FnMut(&a Self.Item) -> bool>(self, predicate: P) -> SkipWhile<Self, P> {
        SkipWhile { iter: self, flag: false, predicate }
    }

    /// Creates an iterator that both yields elements based on a predicate and maps.
    func mapWhile<B, P: FnMut(Self.Item) -> Option<B>>(self, predicate: P) -> MapWhile<Self, P> {
        MapWhile { iter: self, predicate }
    }

    /// An iterator adapter which holds internal state and produces a new iterator.
    func scan<St, B, F: for<a> FnMut(&a mut St, Self.Item) -> Option<B>>(self, initialState: St, f: F) -> Scan<Self, St, F> {
        Scan { iter: self, state: initialState, f }
    }

    /// Creates an iterator which ends after the first `None`.
    func fuse(self) -> Fuse<Self> {
        Fuse { iter: Option.Some(self) }
    }

    /// Repeats an iterator endlessly.
    func cycle(self) -> Cycle<Self> where Self: Clone {
        let orig = self.clone()
        Cycle { orig, iter: self }
    }

    /// Does something with each element of an iterator, passing the value on.
    func inspect<F: for<a> FnMut(&a Self.Item)>(self, f: F) -> Inspect<Self, F> {
        Inspect { iter: self, f }
    }

    /// Creates an iterator which copies all of its elements.
    func copied<a, T: Copy>(self) -> Copied<Self> where Self: Iterator<Item = &a T> {
        Copied { iter: self }
    }

    /// Creates an iterator which clones all of its elements.
    func cloned<a, T: Clone>(self) -> Cloned<Self> where Self: Iterator<Item = &a T> {
        Cloned { iter: self }
    }

    /// Reduces the elements to a single one, by repeatedly applying a reducing operation.
    func reduce<F: FnMut(Self.Item, Self.Item) -> Self.Item>(var self, var f: F) -> Option<Self.Item> {
        let first = self.next()?
        Option.Some(self.fold(first, f))
    }

    /// Returns the maximum element of an iterator.
    func max(var self) -> Option<Self.Item> where Self.Item: Ord {
        var best = self.next()?
        loop {
            match self.next() {
                Option.Some(x) => {
                    if x.cmp(&best) != Ordering.Less {
                        best = x
                    }
                }
                Option.None => break
            }
        }
        Option.Some(best)
    }

    /// Returns the minimum element of an iterator.
    func min(var self) -> Option<Self.Item> where Self.Item: Ord {
        var best = self.next()?
        loop {
            match self.next() {
                Option.Some(x) => {
                    if x.cmp(&best) == Ordering.Less {
                        best = x
                    }
                }
                Option.None => break
            }
        }
        Option.Some(best)
    }

    /// Returns the element that gives the maximum value with respect to the specified comparison function.
    func maxBy<F: for<a> FnMut(&a Self.Item, &a Self.Item) -> Ordering>(var self, var compare: F) -> Option<Self.Item> {
        var best = self.next()?
        loop {
            match self.next() {
                Option.Some(x) => {
                    if compare(&x, &best) != Ordering.Less {
                        best = x
                    }
                }
                Option.None => break
            }
        }
        Option.Some(best)
    }

    /// Returns the element that gives the minimum value with respect to the specified comparison function.
    func minBy<F: for<a> FnMut(&a Self.Item, &a Self.Item) -> Ordering>(var self, var compare: F) -> Option<Self.Item> {
        var best = self.next()?
        loop {
            match self.next() {
                Option.Some(x) => {
                    if compare(&x, &best) == Ordering.Less {
                        best = x
                    }
                }
                Option.None => break
            }
        }
        Option.Some(best)
    }

    /// Returns the element that gives the maximum value from the specified function.
    func maxByKey<B: Ord, F: for<a> FnMut(&a Self.Item) -> B>(var self, var f: F) -> Option<Self.Item> {
        let first = self.next()?
        var bestKey = f(&first)
        var best = first
        loop {
            match self.next() {
                Option.Some(x) => {
                    let k = f(&x)
                    if k.cmp(&bestKey) != Ordering.Less {
                        bestKey = k
                        best = x
                    }
                }
                Option.None => break
            }
        }
        Option.Some(best)
    }

    /// Returns the element that gives the minimum value from the specified function.
    func minByKey<B: Ord, F: for<a> FnMut(&a Self.Item) -> B>(var self, var f: F) -> Option<Self.Item> {
        let first = self.next()?
        var bestKey = f(&first)
        var best = first
        loop {
            match self.next() {
                Option.Some(x) => {
                    let k = f(&x)
                    if k.cmp(&bestKey) == Ordering.Less {
                        bestKey = k
                        best = x
                    }
                }
                Option.None => break
            }
        }
        Option.Some(best)
    }

    /// Consumes an iterator, creating two collections from it based on a predicate.
    func partition<B, F>(var self, var f: F) -> (B, B)
    where
        B: Default + Extend<Self.Item>,
        F: for<a> FnMut(&a Self.Item) -> bool
    {
        var left: B = B.default()
        var right: B = B.default()
        loop {
            match self.next() {
                Option.Some(x) => {
                    if f(&x) {
                        left.extend(once(x))
                    } else {
                        right.extend(once(x))
                    }
                }
                Option.None => break
            }
        }
        (left, right)
    }

    /// Converts an iterator of pairs into a pair of containers.
    func unzip<A, B, FromA, FromB>(var self) -> (FromA, FromB)
    where
        FromA: Default + Extend<A>,
        FromB: Default + Extend<B>,
        Self: Iterator<Item = (A, B)>
    {
        var ts: FromA = FromA.default()
        var us: FromB = FromB.default()
        loop {
            match self.next() {
                Option.Some((a, b)) => {
                    ts.extend(once(a))
                    us.extend(once(b))
                }
                Option.None => break
            }
        }
        (ts, us)
    }

    /// Checks if the elements of this iterator are sorted using the given comparator function.
    func isSortedBy<F: for<a> FnMut(&a Self.Item, &a Self.Item) -> bool>(var self, var compare: F) -> bool {
        var last = match self.next() {
            Option.Some(x) => x
            Option.None => return true
        }
        loop {
            match self.next() {
                Option.Some(curr) => {
                    if !compare(&last, &curr) {
                        return false
                    }
                    last = curr
                }
                Option.None => return true
            }
        }
    }

    /// Checks if the elements of this iterator are sorted.
    func isSorted(var self) -> bool where Self.Item: PartialOrd {
        self.isSortedBy(func(a: &Self.Item, b: &Self.Item) -> bool { a.le(b) })
    }

    /// Checks if the elements of this iterator are sorted using the given key extraction function.
    func isSortedByKey<K: PartialOrd, F: FnMut(Self.Item) -> K>(var self, var f: F) -> bool {
        self.map(f).isSorted()
    }

    /// Lexicographically compares the elements of this `Iterator` with those of another.
    func cmp<I: IntoIterator<Item = Self.Item>>(var self, other: I) -> Ordering
    where
        Self.Item: Ord,
        <I as IntoIterator>.IntoIter: Iterator<Item = Self.Item>
    {
        var otherIter = other.intoIter()
        loop {
            match (self.next(), otherIter.next()) {
                (Option.Some(x), Option.Some(y)) => {
                    let ord = x.cmp(&y)
                    if ord != Ordering.Equal {
                        return ord
                    }
                }
                (Option.None, Option.None) => return Ordering.Equal
                (Option.None, Option.Some(_)) => return Ordering.Less
                (Option.Some(_), Option.None) => return Ordering.Greater
            }
        }
    }

    /// Lexicographically compares the elements of this `Iterator` with those of another using `PartialOrd`.
    func partialCmp<I: IntoIterator>(var self, other: I) -> Option<Ordering>
    where
        Self.Item: PartialOrd<<I as IntoIterator>.Item>,
        <I as IntoIterator>.IntoIter: Iterator<Item = <I as IntoIterator>.Item>
    {
        var otherIter = other.intoIter()
        loop {
            match (self.next(), otherIter.next()) {
                (Option.Some(x), Option.Some(y)) => match x.partialCmp(&y) {
                    Option.Some(Ordering.Equal) => {}
                    nonEq => return nonEq
                }
                (Option.None, Option.None) => return Option.Some(Ordering.Equal)
                (Option.None, Option.Some(_)) => return Option.Some(Ordering.Less)
                (Option.Some(_), Option.None) => return Option.Some(Ordering.Greater)
            }
        }
    }

    /// Determines if the elements of this `Iterator` are equal to those of another.
    func eq<I: IntoIterator>(var self, other: I) -> bool
    where
        Self.Item: PartialEq<<I as IntoIterator>.Item>,
        <I as IntoIterator>.IntoIter: Iterator<Item = <I as IntoIterator>.Item>
    {
        var otherIter = other.intoIter()
        loop {
            match (self.next(), otherIter.next()) {
                (Option.Some(x), Option.Some(y)) => {
                    if !x.eq(&y) {
                        return false
                    }
                }
                (Option.None, Option.None) => return true
                _ => return false
            }
        }
    }

    /// Determines if the elements of this `Iterator` are unequal to those of another.
    func ne<I: IntoIterator>(self, other: I) -> bool
    where
        Self.Item: PartialEq<<I as IntoIterator>.Item>,
        <I as IntoIterator>.IntoIter: Iterator<Item = <I as IntoIterator>.Item>
    {
        !self.eq(other)
    }

    /// Determines if the elements of this `Iterator` are lexicographically less than those of another.
    func lt<I: IntoIterator>(self, other: I) -> bool
    where
        Self.Item: PartialOrd<<I as IntoIterator>.Item>,
        <I as IntoIterator>.IntoIter: Iterator<Item = <I as IntoIterator>.Item>
    {
        self.partialCmp(other) == Option.Some(Ordering.Less)
    }

    /// Determines if the elements of this `Iterator` are lexicographically less or equal to those of another.
    func le<I: IntoIterator>(self, other: I) -> bool
    where
        Self.Item: PartialOrd<<I as IntoIterator>.Item>,
        <I as IntoIterator>.IntoIter: Iterator<Item = <I as IntoIterator>.Item>
    {
        match self.partialCmp(other) {
            Option.Some(Ordering.Less | Ordering.Equal) => true
            _ => false
        }
    }

    /// Determines if the elements of this `Iterator` are lexicographically greater than those of another.
    func gt<I: IntoIterator>(self, other: I) -> bool
    where
        Self.Item: PartialOrd<<I as IntoIterator>.Item>,
        <I as IntoIterator>.IntoIter: Iterator<Item = <I as IntoIterator>.Item>
    {
        self.partialCmp(other) == Option.Some(Ordering.Greater)
    }

    /// Determines if the elements of this `Iterator` are lexicographically greater or equal to those of another.
    func ge<I: IntoIterator>(self, other: I) -> bool
    where
        Self.Item: PartialOrd<<I as IntoIterator>.Item>,
        <I as IntoIterator>.IntoIter: Iterator<Item = <I as IntoIterator>.Item>
    {
        match self.partialCmp(other) {
            Option.Some(Ordering.Greater | Ordering.Equal) => true
            _ => false
        }
    }

    /// Transforms an iterator into a collection.
    func collect<B: FromIterator<Self.Item>>(self) -> B {
        FromIterator.fromIter(self)
    }

    /// Sums the elements of an iterator.
    func sum<S: Sum<Self.Item>>(self) -> S {
        Sum.sum(self)
    }

    /// Iterates over the entire iterator, multiplying all the elements.
    func product<P: Product<Self.Item>>(self) -> P {
        Product.product(self)
    }
}

/// Conversion from an `Iterator`.
public trait FromIterator<A> {
    /// Creates a value from an iterator.
    func fromIter<T: IntoIterator<Item = A>>(iter: T) -> Self
    where
        <T as IntoIterator>.IntoIter: Iterator<Item = A>
}

/// Extend a collection with the contents of an iterator.
public trait Extend<A> {
    /// Extends a collection with the contents of an iterator.
    func extend<T: IntoIterator<Item = A>>(&mut self, iter: T)
    where
        <T as IntoIterator>.IntoIter: Iterator<Item = A>
}

implement<A, B, ExtendA: Extend<A>, ExtendB: Extend<B>> Extend<(A, B)> for (ExtendA, ExtendB) {
    func extend<T: IntoIterator<Item = (A, B)>>(&mut self, iter: T)
    where
        <T as IntoIterator>.IntoIter: Iterator<Item = (A, B)>
    {
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some((a, b)) => {
                    self.0.extend(once(a))
                    self.1.extend(once(b))
                }
                Option.None => break
            }
        }
    }
}

implement<A, B, FromA: Default + Extend<A>, FromB: Default + Extend<B>> FromIterator<(A, B)> for (FromA, FromB) {
    func fromIter<T: IntoIterator<Item = (A, B)>>(iter: T) -> (FromA, FromB)
    where
        <T as IntoIterator>.IntoIter: Iterator<Item = (A, B)>
    {
        var out: (FromA, FromB) = (FromA.default(), FromB.default())
        out.extend(iter)
        out
    }
}

/// Trait to represent types that can be created by summing up an iterator.
public trait Sum<A = Self> {
    /// Method which takes an iterator and generates `Self` from the elements by "summing up" the items.
    func sum<I: Iterator<Item = A>>(iter: I) -> Self
}

/// Trait to represent types that can be created by multiplying elements of an iterator.
public trait Product<A = Self> {
    /// Method which takes an iterator and generates `Self` from the elements by multiplying the items.
    func product<I: Iterator<Item = A>>(iter: I) -> Self
}

/// Conversion into an `Iterator`.
public trait IntoIterator {
    /// The type of the elements being iterated over.
    type Item
    /// Which kind of iterator this turns into.
    type IntoIter: Iterator<Item = Self.Item>

    @lang("intoIter")
    func intoIter(self) -> Self.IntoIter
}

implement<I: Iterator> IntoIterator for I {
    type Item = <I as Iterator>.Item
    type IntoIter = I

    func intoIter(self) -> I { self }
}

/// An iterator able to yield elements from both ends.
public trait DoubleEndedIterator: Iterator {
    func nextBack(&mut self) -> Option<<Self as Iterator>.Item>
}

/// An iterator that knows its exact length.
public trait ExactSizeIterator: Iterator {
    func len(&self) -> uint
}

/// An iterator that always continues to yield `None` when exhausted.
public trait FusedIterator: Iterator {}
