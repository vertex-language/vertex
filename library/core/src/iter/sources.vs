// Iterator sources (`core/iter`).

package iter

import { Option } from "core/option"
import { Clone } from "core/clone"
import { PhantomData } from "core/marker"
import { FnOnce, FnMut } from "core/ops"
import { swap } from "core/mem"

/// An iterator that yields nothing.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Empty<T> {
    marker: PhantomData<T>
}

/// Creates an iterator that yields nothing.
public func empty<T>() -> Empty<T> {
    Empty { marker: PhantomData }
}

implement<T> Clone for Empty<T> {
    func clone(&self) -> Empty<T> { Empty { marker: PhantomData } }
}

implement<T> Iterator for Empty<T> {
    type Item = T
    func next(&mut self) -> Option<T> { Option.None }
    func sizeHint(&self) -> (uint, Option<uint>) { (0, Option.Some(0)) }
}

implement<T> DoubleEndedIterator for Empty<T> {
    func nextBack(&mut self) -> Option<T> { Option.None }
}

implement<T> ExactSizeIterator for Empty<T> {
    func len(&self) -> uint { 0 }
}

implement<T> FusedIterator for Empty<T> {}

/// An iterator that yields an element exactly once.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Once<T> {
    inner: Option<T>
}

/// Creates an iterator that yields an element exactly once.
public func once<T>(value: T) -> Once<T> {
    Once { inner: Option.Some(value) }
}

implement<T: Clone> Clone for Once<T> {
    func clone(&self) -> Once<T> { Once { inner: self.inner.clone() } }
}

implement<T> Iterator for Once<T> {
    type Item = T

    func next(&mut self) -> Option<T> {
        match self.inner {
            Option.Some(_) => {
                var tmp: Option<T> = Option.None
                swap(&mut self.inner, &mut tmp)
                tmp
            }
            Option.None => Option.None
        }
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        let n: uint = if self.inner.isSome() { 1 } else { 0 }
        (n, Option.Some(n))
    }
}

implement<T> DoubleEndedIterator for Once<T> {
    func nextBack(&mut self) -> Option<T> {
        self.next()
    }
}

implement<T> ExactSizeIterator for Once<T> {
    func len(&self) -> uint {
        if self.inner.isSome() { 1 } else { 0 }
    }
}

implement<T> FusedIterator for Once<T> {}

/// An iterator that lazily generates a single value with a closure.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct OnceWith<F> {
    maker: Option<F>
}

/// Creates an iterator that lazily generates a value exactly once by invoking `maker`.
public func onceWith<A, F: FnOnce() -> A>(maker: F) -> OnceWith<F> {
    OnceWith { maker: Option.Some(maker) }
}

implement<A, F: FnOnce() -> A> Iterator for OnceWith<F> {
    type Item = A

    func next(&mut self) -> Option<A> {
        match self.maker.take() {
            Option.Some(f) => Option.Some(f())
            Option.None => Option.None
        }
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        let n: uint = if self.maker.isSome() { 1 } else { 0 }
        (n, Option.Some(n))
    }
}

implement<A, F: FnOnce() -> A> DoubleEndedIterator for OnceWith<F> {
    func nextBack(&mut self) -> Option<A> {
        self.next()
    }
}

implement<A, F: FnOnce() -> A> ExactSizeIterator for OnceWith<F> {
    func len(&self) -> uint {
        if self.maker.isSome() { 1 } else { 0 }
    }
}

implement<A, F: FnOnce() -> A> FusedIterator for OnceWith<F> {}

/// An iterator that repeats an element endlessly.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Repeat<T> {
    element: T
}

/// Creates a new iterator that endlessly repeats a single element.
public func repeat<T: Clone>(elt: T) -> Repeat<T> {
    Repeat { element: elt }
}

implement<T: Clone> Clone for Repeat<T> {
    func clone(&self) -> Repeat<T> { Repeat { element: self.element.clone() } }
}

implement<T: Clone> Iterator for Repeat<T> {
    type Item = T

    func next(&mut self) -> Option<T> {
        Option.Some(self.element.clone())
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        (uint.MAX, Option.None)
    }
}

implement<T: Clone> DoubleEndedIterator for Repeat<T> {
    func nextBack(&mut self) -> Option<T> {
        Option.Some(self.element.clone())
    }
}

implement<T: Clone> FusedIterator for Repeat<T> {}

/// An iterator that repeats an element an exact number of times.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct RepeatN<T> {
    element: Option<T>
    count: uint
}

/// Creates a new iterator that repeats a single element a given number of times.
public func repeatN<T: Clone>(element: T, count: uint) -> RepeatN<T> {
    let elt = if count == 0 { Option.None } else { Option.Some(element) }
    RepeatN { element: elt, count: count }
}

implement<T: Clone> Clone for RepeatN<T> {
    func clone(&self) -> RepeatN<T> {
        RepeatN { element: self.element.clone(), count: self.count }
    }
}

implement<T: Clone> Iterator for RepeatN<T> {
    type Item = T

    func next(&mut self) -> Option<T> {
        if self.count == 0 {
            return Option.None
        }
        self.count -= 1
        if self.count == 0 {
            self.element.take()
        } else {
            match &self.element {
                Option.Some(e) => Option.Some(e.clone())
                Option.None => Option.None
            }
        }
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        (self.count, Option.Some(self.count))
    }
}

implement<T: Clone> DoubleEndedIterator for RepeatN<T> {
    func nextBack(&mut self) -> Option<T> {
        self.next()
    }
}

implement<T: Clone> ExactSizeIterator for RepeatN<T> {
    func len(&self) -> uint {
        self.count
    }
}

implement<T: Clone> FusedIterator for RepeatN<T> {}

/// An iterator that repeats elements of type `A` endlessly by applying the provided closure.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct RepeatWith<F> {
    repeater: F
}

/// Creates a new iterator that repeats elements endlessly by applying `repeater`.
public func repeatWith<A, F: FnMut() -> A>(repeater: F) -> RepeatWith<F> {
    RepeatWith { repeater: repeater }
}

implement<A, F: FnMut() -> A> Iterator for RepeatWith<F> {
    type Item = A

    func next(&mut self) -> Option<A> {
        Option.Some((self.repeater)())
    }

    func sizeHint(&self) -> (uint, Option<uint>) {
        (uint.MAX, Option.None)
    }
}

implement<A, F: FnMut() -> A> FusedIterator for RepeatWith<F> {}

/// An iterator where each iteration calls the provided closure `F: FnMut() -> Option<T>`.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct FromFn<F> {
    f: F
}

/// Creates an iterator with the provided closure `f` as its `next` method.
public func fromFn<T, F: FnMut() -> Option<T>>(f: F) -> FromFn<F> {
    FromFn { f: f }
}

implement<T, F: FnMut() -> Option<T>> Iterator for FromFn<F> {
    type Item = T

    func next(&mut self) -> Option<T> {
        (self.f)()
    }
}

/// An iterator where each successive item is computed based on the preceding one.
@mustUse("iterators are lazy and do nothing unless consumed")
public struct Successors<T, F> {
    nextVal: Option<T>
    succ: F
}

/// Creates a new iterator where each successive item is computed from the preceding one.
public func successors<T, F: for<a> FnMut(&a T) -> Option<T>>(first: Option<T>, succ: F) -> Successors<T, F> {
    Successors { nextVal: first, succ: succ }
}

implement<T, F: for<a> FnMut(&a T) -> Option<T>> Iterator for Successors<T, F> {
    type Item = T

    func next(&mut self) -> Option<T> {
        let item = self.nextVal.take()?
        self.nextVal = (self.succ)(&item)
        Option.Some(item)
    }
}

implement<T, F: for<a> FnMut(&a T) -> Option<T>> FusedIterator for Successors<T, F> {}
