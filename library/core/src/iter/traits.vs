//! Composable external iteration traits (`core/iter`).

package iter

import { Option } from "core/option"
import { FnMut } from "core/ops"
import { Ord, Ordering } from "core/cmp"
import { Copy } from "core/marker"
import { Clone } from "core/clone"

/// A trait for dealing with iterators.
public trait Iterator {
    type Item

    @lang("next")
    func next(&mut self) -> Option<Self.Item>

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

    func any<F: FnMut(Self.Item) -> bool>(&mut self, var f: F) -> bool {
        loop {
            match self.next() {
                Option.Some(x) => {
                    if f(x) {
                        return true
                    }
                }
                Option.None => return false
            }
        }
    }

    func all<F: FnMut(Self.Item) -> bool>(&mut self, var f: F) -> bool {
        loop {
            match self.next() {
                Option.Some(x) => {
                    if !f(x) {
                        return false
                    }
                }
                Option.None => return true
            }
        }
    }

    func find<P: for<a> FnMut(&a Self.Item) -> bool>(&mut self, var predicate: P) -> Option<Self.Item> {
        loop {
            match self.next() {
                Option.Some(x) => {
                    if predicate(&x) {
                        return Option.Some(x)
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
    type Item
    type IntoIter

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
