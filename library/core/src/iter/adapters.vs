// Iterator adapters (`core/iter`).

package iter

import { Option } from "core/option"
import { FnMut } from "core/ops"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq } from "core/cmp"
import { panicMsg } from "core/panicking"

/// An iterator that only iterates over the first `n` iterations of `iter`.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Take<I> {
    internal iter: I
    internal n: uint
}

implement<I: Iterator> Iterator for Take<I> {
    type Item = <I as Iterator>.Item

    func next(&mut self) -> Option<<I as Iterator>.Item> {
        if self.n != 0 {
            self.n -= 1
            self.iter.next()
        } else {
            Option.None
        }
    }
}

/// An iterator that skips over `n` elements of `iter`.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Skip<I> {
    internal iter: I
    internal n: uint
}

implement<I: Iterator> Iterator for Skip<I> {
    type Item = <I as Iterator>.Item

    func next(&mut self) -> Option<<I as Iterator>.Item> {
        while self.n > 0 {
            self.n -= 1
            match self.iter.next() {
                Option.Some(_) => {}
                Option.None => return Option.None
            }
        }
        self.iter.next()
    }
}

/// An iterator for stepping iterators by a custom amount.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct StepBy<I> {
    iter: I
    stepMinusOne: uint
    firstTake: bool
}

implement<I> StepBy<I> {
    internal func new(iter: I, step: uint) -> StepBy<I> {
        if step == 0 {
            panicMsg("assertion failed: step != 0")
        }
        StepBy { iter, stepMinusOne: step - 1, firstTake: true }
    }
}

implement<I: Iterator> Iterator for StepBy<I> {
    type Item = <I as Iterator>.Item

    func next(&mut self) -> Option<<I as Iterator>.Item> {
        if self.firstTake {
            self.firstTake = false
            self.iter.next()
        } else {
            self.iter.nth(self.stepMinusOne)
        }
    }
}

/// An iterator that yields the current count and the element during iteration.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Enumerate<I> {
    internal iter: I
    internal count: uint
}

implement<I: Iterator> Iterator for Enumerate<I> {
    type Item = (uint, <I as Iterator>.Item)

    func next(&mut self) -> Option<(uint, <I as Iterator>.Item)> {
        match self.iter.next() {
            Option.Some(a) => {
                let i = self.count
                self.count += 1
                Option.Some((i, a))
            }
            Option.None => Option.None
        }
    }
}

/// An iterator that links two iterators together, in a chain.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Chain<A, B> {
    internal a: Option<A>
    internal b: Option<B>
}

implement<A: Iterator, B: Iterator<Item = <A as Iterator>.Item>> Iterator for Chain<A, B> {
    type Item = <A as Iterator>.Item

    func next(&mut self) -> Option<<A as Iterator>.Item> {
        match &mut self.a {
            Option.Some(iterA) => match iterA.next() {
                Option.Some(v) => return Option.Some(v)
                Option.None => {
                    self.a = Option.None
                }
            }
            Option.None => {}
        }
        match &mut self.b {
            Option.Some(iterB) => iterB.next()
            Option.None => Option.None
        }
    }
}

implement<A: DoubleEndedIterator, B: DoubleEndedIterator<Item = <A as Iterator>.Item>> DoubleEndedIterator for Chain<A, B> {
    func nextBack(&mut self) -> Option<<A as Iterator>.Item> {
        match &mut self.b {
            Option.Some(iterB) => match iterB.nextBack() {
                Option.Some(v) => return Option.Some(v)
                Option.None => {
                    self.b = Option.None
                }
            }
            Option.None => {}
        }
        match &mut self.a {
            Option.Some(iterA) => iterA.nextBack()
            Option.None => Option.None
        }
    }
}

/// An iterator that iterates two other iterators simultaneously.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Zip<A, B> {
    internal a: A
    internal b: B
}

implement<A: Iterator, B: Iterator> Iterator for Zip<A, B> {
    type Item = (<A as Iterator>.Item, <B as Iterator>.Item)

    func next(&mut self) -> Option<(<A as Iterator>.Item, <B as Iterator>.Item)> {
        match self.a.next() {
            Option.Some(x) => match self.b.next() {
                Option.Some(y) => Option.Some((x, y))
                Option.None => Option.None
            }
            Option.None => Option.None
        }
    }
}

/// An iterator that maps the values of `iter` with `f`.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Map<I, F> {
    internal iter: I
    internal f: F
}

implement<B, I: Iterator, F: FnMut(<I as Iterator>.Item) -> B> Iterator for Map<I, F> {
    type Item = B

    func next(&mut self) -> Option<B> {
        match self.iter.next() {
            Option.Some(x) => Option.Some((self.f)(x))
            Option.None => Option.None
        }
    }
}

/// An iterator that filters the elements of `iter` with `predicate`.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Filter<I, P> {
    internal iter: I
    internal predicate: P
}

implement<I: Iterator, P: for<a> FnMut(&a I.Item) -> bool> Iterator for Filter<I, P> {
    type Item = I.Item

    func next(&mut self) -> Option<I.Item> {
        loop {
            match self.iter.next() {
                Option.Some(x) => {
                    if (self.predicate)(&x) {
                        return Option.Some(x)
                    }
                }
                Option.None => return Option.None
            }
        }
    }
}

/// An iterator that runs `iter` backwards.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Rev<I> {
    internal iter: I
}

implement<I: DoubleEndedIterator> Iterator for Rev<I> {
    type Item = <I as Iterator>.Item

    func next(&mut self) -> Option<<I as Iterator>.Item> {
        self.iter.nextBack()
    }
}

implement<I: DoubleEndedIterator> DoubleEndedIterator for Rev<I> {
    func nextBack(&mut self) -> Option<<I as Iterator>.Item> {
        self.iter.next()
    }
}

implement<B, I: DoubleEndedIterator, F: FnMut(<I as Iterator>.Item) -> B> DoubleEndedIterator for Map<I, F> {
    func nextBack(&mut self) -> Option<B> {
        match self.iter.nextBack() {
            Option.Some(x) => Option.Some((self.f)(x))
            Option.None => Option.None
        }
    }
}

implement<I: DoubleEndedIterator, P: for<a> FnMut(&a I.Item) -> bool> DoubleEndedIterator for Filter<I, P> {
    func nextBack(&mut self) -> Option<I.Item> {
        loop {
            match self.iter.nextBack() {
                Option.Some(x) => {
                    if (self.predicate)(&x) {
                        return Option.Some(x)
                    }
                }
                Option.None => return Option.None
            }
        }
    }
}

implement<I: DoubleEndedIterator + ExactSizeIterator> DoubleEndedIterator for Take<I> {
    func nextBack(&mut self) -> Option<<I as Iterator>.Item> {
        if self.n == 0 {
            return Option.None
        }
        let len = self.iter.len()
        if len > self.n {
            var toSkip = len - self.n
            while toSkip > 0 {
                let _ = self.iter.nextBack()
                toSkip -= 1
            }
        }
        self.n -= 1
        self.iter.nextBack()
    }
}

implement<I: DoubleEndedIterator + ExactSizeIterator> DoubleEndedIterator for Skip<I> {
    func nextBack(&mut self) -> Option<<I as Iterator>.Item> {
        if self.iter.len() > self.n {
            self.iter.nextBack()
        } else {
            Option.None
        }
    }
}

implement<I: DoubleEndedIterator + ExactSizeIterator> DoubleEndedIterator for Enumerate<I> {
    func nextBack(&mut self) -> Option<(uint, <I as Iterator>.Item)> {
        match self.iter.nextBack() {
            Option.Some(a) => {
                let len = self.iter.len()
                Option.Some((self.count + len, a))
            }
            Option.None => Option.None
        }
    }
}

/// An iterator with a `peek` method that returns an optional reference to the next element.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Peekable<I: Iterator> {
    internal iter: I
    internal peeked: Option<Option<I.Item>>
}

implement<I: Iterator> Peekable<I> {
    /// Returns a reference to the `next()` value without advancing the iterator.
    public func peek(&mut self) -> Option<&I.Item> {
        if self.peeked.isNone() {
            self.peeked = Option.Some(self.iter.next())
        }
        match &self.peeked {
            Option.Some(Option.Some(v)) => Option.Some(v)
            _ => Option.None
        }
    }

    /// Returns a mutable reference to the `next()` value without advancing the iterator.
    public func peekMut(&mut self) -> Option<&mut I.Item> {
        if self.peeked.isNone() {
            self.peeked = Option.Some(self.iter.next())
        }
        match &mut self.peeked {
            Option.Some(Option.Some(v)) => Option.Some(v)
            _ => Option.None
        }
    }

    /// Consume and return the next value if a predicate returns `true`.
    public func nextIf<F: for<a> FnMut(&a I.Item) -> bool>(&mut self, var func_: F) -> Option<I.Item> {
        let matched = match self.peek() {
            Option.Some(v) => func_(v)
            Option.None => false
        }
        if matched { self.next() } else { Option.None }
    }

    /// Consume and return the next value if it is equal to `expected`.
    public func nextIfEq<T>(&mut self, expected: &T) -> Option<I.Item>
    where
        I.Item: PartialEq<T>
    {
        self.nextIf(func(next: &I.Item) -> bool { next.eq(expected) })
    }
}

implement<I: Iterator> Iterator for Peekable<I> {
    type Item = I.Item

    func next(&mut self) -> Option<I.Item> {
        match self.peeked.take() {
            Option.Some(v) => v
            Option.None => self.iter.next()
        }
    }
}

implement<I: DoubleEndedIterator> DoubleEndedIterator for Peekable<I> {
    func nextBack(&mut self) -> Option<I.Item> {
        match &self.peeked {
            Option.Some(Option.None) => Option.None
            Option.Some(Option.Some(_)) => match self.iter.nextBack() {
                Option.Some(v) => Option.Some(v)
                Option.None => match self.peeked.take() {
                    Option.Some(v) => v
                    Option.None => Option.None
                }
            }
            Option.None => self.iter.nextBack()
        }
    }
}

/// An iterator that uses `f` to both filter and map elements from `iter`.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct FilterMap<I, F> {
    internal iter: I
    internal f: F
}

implement<B, I: Iterator, F: FnMut(<I as Iterator>.Item) -> Option<B>> Iterator for FilterMap<I, F> {
    type Item = B

    func next(&mut self) -> Option<B> {
        loop {
            match self.iter.next() {
                Option.Some(x) => match (self.f)(x) {
                    Option.Some(y) => return Option.Some(y)
                    Option.None => {}
                }
                Option.None => return Option.None
            }
        }
    }
}

implement<B, I: DoubleEndedIterator, F: FnMut(<I as Iterator>.Item) -> Option<B>> DoubleEndedIterator for FilterMap<I, F> {
    func nextBack(&mut self) -> Option<B> {
        loop {
            match self.iter.nextBack() {
                Option.Some(x) => match (self.f)(x) {
                    Option.Some(y) => return Option.Some(y)
                    Option.None => {}
                }
                Option.None => return Option.None
            }
        }
    }
}

/// An iterator that maps each element to an iterator, and yields the elements
/// of the produced iterators.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct FlatMap<I, U: IntoIterator, F> {
    internal iter: I
    internal f: F
    internal front: Option<<U as IntoIterator>.IntoIter>
}

implement<I: Iterator, U: IntoIterator, F: FnMut(<I as Iterator>.Item) -> U> Iterator for FlatMap<I, U, F>
where
    <U as IntoIterator>.IntoIter: Iterator<Item = <U as IntoIterator>.Item>
{
    type Item = <U as IntoIterator>.Item

    func next(&mut self) -> Option<<U as IntoIterator>.Item> {
        loop {
            match &mut self.front {
                Option.Some(inner) => match inner.next() {
                    Option.Some(v) => return Option.Some(v)
                    Option.None => {
                        self.front = Option.None
                    }
                }
                Option.None => match self.iter.next() {
                    Option.Some(x) => {
                        self.front = Option.Some((self.f)(x).intoIter())
                    }
                    Option.None => return Option.None
                }
            }
        }
    }
}

/// An iterator that calls a function with a reference to each element before yielding it.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Inspect<I, F> {
    internal iter: I
    internal f: F
}

implement<I: Iterator, F: for<a> FnMut(&a I.Item)> Iterator for Inspect<I, F> {
    type Item = I.Item

    func next(&mut self) -> Option<I.Item> {
        match self.iter.next() {
            Option.Some(x) => {
                (self.f)(&x)
                Option.Some(x)
            }
            Option.None => Option.None
        }
    }
}

implement<I: DoubleEndedIterator, F: for<a> FnMut(&a I.Item)> DoubleEndedIterator for Inspect<I, F> {
    func nextBack(&mut self) -> Option<I.Item> {
        match self.iter.nextBack() {
            Option.Some(x) => {
                (self.f)(&x)
                Option.Some(x)
            }
            Option.None => Option.None
        }
    }
}

/// An iterator that copies the elements of an underlying iterator.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Copied<I> {
    internal iter: I
}

implement<I: Clone> Clone for Copied<I> {
    func clone(&self) -> Copied<I> { Copied { iter: self.iter.clone() } }
}

implement<a, I: Iterator<Item = &a T>, T: Copy> Iterator for Copied<I> {
    type Item = T

    func next(&mut self) -> Option<T> {
        match self.iter.next() {
            Option.Some(x) => Option.Some(*x)
            Option.None => Option.None
        }
    }
}

implement<a, I: DoubleEndedIterator<Item = &a T>, T: Copy> DoubleEndedIterator for Copied<I> {
    func nextBack(&mut self) -> Option<T> {
        match self.iter.nextBack() {
            Option.Some(x) => Option.Some(*x)
            Option.None => Option.None
        }
    }
}

/// An iterator that clones the elements of an underlying iterator.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Cloned<I> {
    internal iter: I
}

implement<a, I: Iterator<Item = &a T>, T: Clone> Iterator for Cloned<I> {
    type Item = T

    func next(&mut self) -> Option<T> {
        match self.iter.next() {
            Option.Some(x) => Option.Some((*x).clone())
            Option.None => Option.None
        }
    }
}

implement<a, I: DoubleEndedIterator<Item = &a T>, T: Clone> DoubleEndedIterator for Cloned<I> {
    func nextBack(&mut self) -> Option<T> {
        match self.iter.nextBack() {
            Option.Some(x) => Option.Some((*x).clone())
            Option.None => Option.None
        }
    }
}

/// An iterator that only accepts elements while `predicate` returns `true`.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct TakeWhile<I, P> {
    internal iter: I
    internal flag: bool
    internal predicate: P
}

implement<I: Iterator, P: for<a> FnMut(&a I.Item) -> bool> Iterator for TakeWhile<I, P> {
    type Item = I.Item

    func next(&mut self) -> Option<I.Item> {
        if self.flag {
            return Option.None
        }
        match self.iter.next() {
            Option.Some(x) => {
                if (self.predicate)(&x) {
                    Option.Some(x)
                } else {
                    self.flag = true
                    Option.None
                }
            }
            Option.None => {
                self.flag = true
                Option.None
            }
        }
    }
}

implement<I: Iterator, P: for<a> FnMut(&a I.Item) -> bool> FusedIterator for TakeWhile<I, P> {}

/// An iterator that rejects elements while `predicate` returns `true`.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct SkipWhile<I, P> {
    internal iter: I
    internal flag: bool
    internal predicate: P
}

implement<I: Iterator, P: for<a> FnMut(&a I.Item) -> bool> Iterator for SkipWhile<I, P> {
    type Item = I.Item

    func next(&mut self) -> Option<I.Item> {
        if !self.flag {
            loop {
                match self.iter.next() {
                    Option.Some(x) => {
                        if !(self.predicate)(&x) {
                            self.flag = true
                            return Option.Some(x)
                        }
                    }
                    Option.None => {
                        self.flag = true
                        return Option.None
                    }
                }
            }
        }
        self.iter.next()
    }
}

/// An iterator that both yields elements based on a predicate and maps them.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct MapWhile<I, P> {
    internal iter: I
    internal predicate: P
}

implement<B, I: Iterator, P: FnMut(<I as Iterator>.Item) -> Option<B>> Iterator for MapWhile<I, P> {
    type Item = B

    func next(&mut self) -> Option<B> {
        match self.iter.next() {
            Option.Some(x) => (self.predicate)(x)
            Option.None => Option.None
        }
    }
}

/// An iterator to maintain state while iterating another iterator.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Scan<I, St, F> {
    internal iter: I
    internal state: St
    internal f: F
}

implement<B, I: Iterator, St, F: for<a> FnMut(&a mut St, <I as Iterator>.Item) -> Option<B>> Iterator for Scan<I, St, F> {
    type Item = B

    func next(&mut self) -> Option<B> {
        match self.iter.next() {
            Option.Some(x) => (self.f)(&mut self.state, x)
            Option.None => Option.None
        }
    }
}

/// An iterator that yields `None` forever after the underlying iterator yields `None` once.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Fuse<I> {
    internal iter: Option<I>
}

implement<I: Clone> Clone for Fuse<I> {
    func clone(&self) -> Fuse<I> {
        Fuse { iter: self.iter.clone() }
    }
}

implement<I: Iterator> Iterator for Fuse<I> {
    type Item = I.Item

    func next(&mut self) -> Option<I.Item> {
        match &mut self.iter {
            Option.Some(it) => match it.next() {
                Option.Some(v) => Option.Some(v)
                Option.None => {
                    self.iter = Option.None
                    Option.None
                }
            }
            Option.None => Option.None
        }
    }
}

implement<I: DoubleEndedIterator> DoubleEndedIterator for Fuse<I> {
    func nextBack(&mut self) -> Option<I.Item> {
        match &mut self.iter {
            Option.Some(it) => match it.nextBack() {
                Option.Some(v) => Option.Some(v)
                Option.None => {
                    self.iter = Option.None
                    Option.None
                }
            }
            Option.None => Option.None
        }
    }
}

implement<I: Iterator> FusedIterator for Fuse<I> {}

/// An iterator that repeats endlessly.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Cycle<I> {
    internal orig: I
    internal iter: I
}

implement<I: Clone> Clone for Cycle<I> {
    func clone(&self) -> Cycle<I> {
        Cycle { orig: self.orig.clone(), iter: self.iter.clone() }
    }
}

implement<I: Clone + Iterator> Iterator for Cycle<I> {
    type Item = I.Item

    func next(&mut self) -> Option<I.Item> {
        match self.iter.next() {
            Option.Some(x) => Option.Some(x)
            Option.None => {
                self.iter = self.orig.clone()
                self.iter.next()
            }
        }
    }
}

implement<I: Clone + Iterator> FusedIterator for Cycle<I> {}

/// An iterator that flattens one level of nesting in an iterator of things that can be turned into iterators.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Flatten<I, U> {
    internal iter: I
    internal front: Option<U>
}

implement<I: Iterator, U: Iterator> Iterator for Flatten<I, U>
where
    I.Item: IntoIterator<IntoIter = U, Item = U.Item>
{
    type Item = U.Item

    func next(&mut self) -> Option<U.Item> {
        loop {
            match &mut self.front {
                Option.Some(inner) => match inner.next() {
                    Option.Some(v) => return Option.Some(v)
                    Option.None => {
                        self.front = Option.None
                    }
                }
                Option.None => match self.iter.next() {
                    Option.Some(x) => {
                        self.front = Option.Some(x.intoIter())
                    }
                    Option.None => return Option.None
                }
            }
        }
    }
}
