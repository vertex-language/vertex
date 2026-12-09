// A hash set implemented over `HashMap<T, (), S>` (`collections`).

package collections

import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Default } from "core/default"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { Hash, BuildHasher } from "core/hash"
import { Iterator, IntoIterator, FromIterator, Extend } from "core/iter"
import { Option } from "core/option"
import { RandomState } from "std/hash"

/// A hash set storing unique elements with O(1) expected membership queries.
public struct HashSet<T, S = RandomState> {
    map: HashMap<T, (), S>
}

implement<T> HashSet<T, RandomState> {
    public func new() -> HashSet<T, RandomState> {
        HashSet { map: HashMap.new() }
    }

    public func withCapacity(cap: uint) -> HashSet<T, RandomState> {
        HashSet { map: HashMap.withCapacity(cap) }
    }
}

implement<T, S> HashSet<T, S> {
    public func withHasher(hashBuilder: S) -> HashSet<T, S> {
        HashSet { map: HashMap.withHasher(hashBuilder) }
    }

    public func withCapacityAndHasher(cap: uint, hashBuilder: S) -> HashSet<T, S> {
        HashSet { map: HashMap.withCapacityAndHasher(cap, hashBuilder) }
    }

    public func hasher(&self) -> &S {
        self.map.hasher()
    }

    public func len(&self) -> uint {
        self.map.len()
    }

    public func isEmpty(&self) -> bool {
        self.map.isEmpty()
    }

    public func clear(&mut self) {
        self.map.clear()
    }

    public func iter<a>(&a self) -> SetIter<a, T> {
        SetIter { inner: self.map.keys() }
    }
}

implement<T: Hash + Eq, S: BuildHasher> HashSet<T, S> {
    /// Adds a value to the set. Returns `true` if the value was newly inserted.
    public func insert(&mut self, value: T) -> bool {
        self.map.insert(value, ()).isNone()
    }

    /// Returns `true` if the set contains `value`.
    public func contains(&self, value: &T) -> bool {
        self.map.containsKey(value)
    }

    /// Removes a value from the set. Returns `true` if it was present.
    public func remove(&mut self, value: &T) -> bool {
        self.map.remove(value).isSome()
    }

    /// Returns `true` if `self` is a subset of `other`.
    public func isSubset(&self, other: &HashSet<T, S>) -> bool {
        if self.len() > other.len() {
            return false
        }
        var it = self.iter()
        loop {
            match it.next() {
                Option.Some(v) => {
                    if !other.contains(v) {
                        return false
                    }
                }
                Option.None => break
            }
        }
        true
    }

    /// Returns `true` if `self` is a superset of `other`.
    public func isSuperset(&self, other: &HashSet<T, S>) -> bool {
        other.isSubset(self)
    }

    /// Returns `true` if `self` has no elements in common with `other`.
    public func isDisjoint(&self, other: &HashSet<T, S>) -> bool {
        var it = self.iter()
        loop {
            match it.next() {
                Option.Some(v) => {
                    if other.contains(v) {
                        return false
                    }
                }
                Option.None => break
            }
        }
        true
    }
}

implement<T, S: Default> Default for HashSet<T, S> {
    func default() -> HashSet<T, S> { HashSet.withHasher(S.default()) }
}

implement<T: Clone + Hash + Eq, S: BuildHasher + Clone> Clone for HashSet<T, S> {
    func clone(&self) -> HashSet<T, S> {
        HashSet { map: self.map.clone() }
    }
}

implement<T: Hash + Eq, S: BuildHasher> PartialEq for HashSet<T, S> {
    func eq(&self, other: &HashSet<T, S>) -> bool {
        self.len() == other.len() && self.isSubset(other)
    }
}

implement<T: Hash + Eq, S: BuildHasher> Eq for HashSet<T, S> {}

implement<T: Debug, S> Debug for HashSet<T, S> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeChar('{')?
        var first = true
        var it = self.iter()
        loop {
            match it.next() {
                Option.Some(v) => {
                    if !first {
                        f.writeStr(", ")?
                    }
                    first = false
                    Debug.fmt(v, f)?
                }
                Option.None => break
            }
        }
        f.writeChar('}')
    }
}

public struct SetIter<a, T> {
    inner: MapKeys<a, T, ()>
}

implement<a, T> Iterator for SetIter<a, T> {
    type Item = &a T

    func next(&mut self) -> Option<&a T> {
        self.inner.next()
    }
}

public struct SetIntoIter<T> {
    inner: MapIntoIter<T, ()>
}

implement<T> Iterator for SetIntoIter<T> {
    type Item = T

    func next(&mut self) -> Option<T> {
        match self.inner.next() {
            Option.Some((k, _)) => Option.Some(k)
            Option.None => Option.None
        }
    }
}

implement<a, T, S> IntoIterator for &a HashSet<T, S> {
    type Item = &a T
    type IntoIter = SetIter<a, T>

    func intoIter(self) -> SetIter<a, T> { self.iter() }
}

implement<T, S> IntoIterator for HashSet<T, S> {
    type Item = T
    type IntoIter = SetIntoIter<T>

    func intoIter(self) -> SetIntoIter<T> {
        SetIntoIter { inner: self.map.intoIter() }
    }
}

implement<T: Hash + Eq, S: BuildHasher + Default> FromIterator<T> for HashSet<T, S> {
    func fromIter<I: IntoIterator<Item = T>>(iter: I) -> HashSet<T, S>
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = T>
    {
        var s: HashSet<T, S> = HashSet.withHasher(S.default())
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(x) => { let _ = s.insert(x) }
                Option.None => break
            }
        }
        s
    }
}

implement<T: Hash + Eq, S: BuildHasher> Extend<T> for HashSet<T, S> {
    func extend<I: IntoIterator<Item = T>>(&mut self, iter: I)
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = T>
    {
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(x) => { let _ = self.insert(x) }
                Option.None => break
            }
        }
    }
}
