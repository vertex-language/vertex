//! Ordered maps and sets (`collections`: `SortedMap` / `BTreeMap`, `SortedSet` / `BTreeSet`).

package collections

import { Vec } from "alloc/vec"
import { Clone } from "core/clone"
import { PartialEq, Eq, Ord, Ordering } from "core/cmp"
import { Default } from "core/default"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { Iterator, IntoIterator, DoubleEndedIterator, ExactSizeIterator, FromIterator } from "core/iter"
import { Option } from "core/option"
import { Result } from "core/result"
import { replace } from "core/mem"

/// An ordered map storing key-value pairs sorted by key.
public struct SortedMap<K, V> {
    entries: Vec<(K, V)>
}

/// Rust-compatible alias for `SortedMap<K, V>`.
public type BTreeMap<K, V> = SortedMap<K, V>

implement<K, V> SortedMap<K, V> {
    public func new() -> SortedMap<K, V> {
        SortedMap { entries: Vec.new() }
    }

    public func len(&self) -> uint {
        self.entries.len()
    }

    public func isEmpty(&self) -> bool {
        self.entries.isEmpty()
    }

    public func clear(&mut self) {
        self.entries.clear()
    }

    public func firstKeyValue<a>(&a self) -> Option<(&a K, &a V)> {
        if self.entries.isEmpty() {
            Option.None
        } else {
            Option.Some((&self.entries[0].0, &self.entries[0].1))
        }
    }

    public func lastKeyValue<a>(&a self) -> Option<(&a K, &a V)> {
        let n = self.entries.len()
        if n == 0 {
            Option.None
        } else {
            Option.Some((&self.entries[n - 1].0, &self.entries[n - 1].1))
        }
    }

    public func iter<a>(&a self) -> SortedMapIter<a, K, V> {
        SortedMapIter { entries: &self.entries, start: 0, end: self.entries.len() }
    }
}

implement<K: Ord, V> SortedMap<K, V> {
    func search(&self, key: &K) -> Result<uint, uint> {
        var lo: uint = 0
        var hi = self.entries.len()
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            match self.entries[mid].0.cmp(key) {
                Ordering.Equal => return Result.Ok(mid)
                Ordering.Less => { lo = mid + 1 }
                Ordering.Greater => { hi = mid }
            }
        }
        Result.Err(lo)
    }

    /// Inserts a key-value pair, returning the previous value if the key existed.
    public func insert(&mut self, key: K, value: V) -> Option<V> {
        match self.search(&key) {
            Result.Ok(idx) => Option.Some(replace(&mut self.entries[idx].1, value))
            Result.Err(pos) => {
                self.entries.insert(pos, (key, value))
                Option.None
            }
        }
    }

    public func get<a>(&a self, key: &K) -> Option<&a V> {
        match self.search(key) {
            Result.Ok(idx) => Option.Some(&self.entries[idx].1)
            Result.Err(_) => Option.None
        }
    }

    public func getMut<a>(&a mut self, key: &K) -> Option<&a mut V> {
        match self.search(key) {
            Result.Ok(idx) => Option.Some(&mut self.entries[idx].1)
            Result.Err(_) => Option.None
        }
    }

    public func containsKey(&self, key: &K) -> bool {
        self.search(key).isOk()
    }

    public func keys<a>(&a self) -> SortedMapKeys<a, K, V> {
        SortedMapKeys { inner: self.iter() }
    }

    public func values<a>(&a self) -> SortedMapValues<a, K, V> {
        SortedMapValues { inner: self.iter() }
    }

    public func remove(&mut self, key: &K) -> Option<V> {
        match self.search(key) {
            Result.Ok(idx) => Option.Some(self.entries.remove(idx).1)
            Result.Err(_) => Option.None
        }
    }
}

implement<K, V> Default for SortedMap<K, V> {
    func default() -> SortedMap<K, V> { SortedMap.new() }
}

implement<K: Clone, V: Clone> Clone for SortedMap<K, V> {
    func clone(&self) -> SortedMap<K, V> {
        SortedMap { entries: self.entries.clone() }
    }
}

implement<K: PartialEq, V: PartialEq> PartialEq for SortedMap<K, V> {
    func eq(&self, other: &SortedMap<K, V>) -> bool {
        if self.entries.len() != other.entries.len() {
            return false
        }
        var i: uint = 0
        while i < self.entries.len() {
            if !PartialEq.eq(&self.entries[i].0, &other.entries[i].0) || !PartialEq.eq(&self.entries[i].1, &other.entries[i].1) {
                return false
            }
            i += 1
        }
        true
    }
}

implement<K: Eq, V: Eq> Eq for SortedMap<K, V> {}

implement<K: Debug, V: Debug> Debug for SortedMap<K, V> {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeChar('{')?
        var i: uint = 0
        while i < self.entries.len() {
            if i > 0 {
                f.writeStr(", ")?
            }
            Debug.fmt(&self.entries[i].0, f)?
            f.writeStr(": ")?
            Debug.fmt(&self.entries[i].1, f)?
            i += 1
        }
        f.writeChar('}')
    }
}

public struct SortedMapIter<a, K, V> {
    entries: &a Vec<(K, V)>
    start: uint
    end: uint
}

implement<a, K, V> Iterator for SortedMapIter<a, K, V> {
    type Item = (&a K, &a V)

    func next(&mut self) -> Option<(&a K, &a V)> {
        if self.start < self.end {
            let i = self.start
            self.start += 1
            Option.Some((&self.entries[i].0, &self.entries[i].1))
        } else {
            Option.None
        }
    }
}

implement<a, K, V> DoubleEndedIterator for SortedMapIter<a, K, V> {
    func nextBack(&mut self) -> Option<(&a K, &a V)> {
        if self.start < self.end {
            self.end -= 1
            Option.Some((&self.entries[self.end].0, &self.entries[self.end].1))
        } else {
            Option.None
        }
    }
}

implement<a, K, V> ExactSizeIterator for SortedMapIter<a, K, V> {
    func len(&self) -> uint { self.end - self.start }
}

public struct SortedMapKeys<a, K, V> {
    inner: SortedMapIter<a, K, V>
}

implement<a, K, V> Iterator for SortedMapKeys<a, K, V> {
    type Item = &a K
    func next(&mut self) -> Option<&a K> {
        match self.inner.next() {
            Option.Some((k, _)) => Option.Some(k)
            Option.None => Option.None
        }
    }
}

implement<a, K, V> DoubleEndedIterator for SortedMapKeys<a, K, V> {
    func nextBack(&mut self) -> Option<&a K> {
        match self.inner.nextBack() {
            Option.Some((k, _)) => Option.Some(k)
            Option.None => Option.None
        }
    }
}

public struct SortedMapValues<a, K, V> {
    inner: SortedMapIter<a, K, V>
}

implement<a, K, V> Iterator for SortedMapValues<a, K, V> {
    type Item = &a V
    func next(&mut self) -> Option<&a V> {
        match self.inner.next() {
            Option.Some((_, v)) => Option.Some(v)
            Option.None => Option.None
        }
    }
}

implement<a, K, V> DoubleEndedIterator for SortedMapValues<a, K, V> {
    func nextBack(&mut self) -> Option<&a V> {
        match self.inner.nextBack() {
            Option.Some((_, v)) => Option.Some(v)
            Option.None => Option.None
        }
    }
}

implement<a, K, V> IntoIterator for &a SortedMap<K, V> {
    type Item = (&a K, &a V)
    type IntoIter = SortedMapIter<a, K, V>

    func intoIter(self) -> SortedMapIter<a, K, V> { self.iter() }
}

implement<K: Ord, V> FromIterator<(K, V)> for SortedMap<K, V> {
    func fromIter<I: IntoIterator<Item = (K, V)>>(iter: I) -> SortedMap<K, V>
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = (K, V)>
    {
        var m: SortedMap<K, V> = SortedMap.new()
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some((k, v)) => { let _ = m.insert(k, v) }
                Option.None => break
            }
        }
        m
    }
}

/// An ordered set storing unique values in ascending order.
public struct SortedSet<T> {
    map: SortedMap<T, ()>
}

/// Rust-compatible alias for `SortedSet<T>`.
public type BTreeSet<T> = SortedSet<T>

implement<T> SortedSet<T> {
    public func new() -> SortedSet<T> { SortedSet { map: SortedMap.new() } }
    public func len(&self) -> uint { self.map.len() }
    public func isEmpty(&self) -> bool { self.map.isEmpty() }
    public func clear(&mut self) { self.map.clear() }

    public func first<a>(&a self) -> Option<&a T> {
        match self.map.firstKeyValue() {
            Option.Some((k, _)) => Option.Some(k)
            Option.None => Option.None
        }
    }

    public func last<a>(&a self) -> Option<&a T> {
        match self.map.lastKeyValue() {
            Option.Some((k, _)) => Option.Some(k)
            Option.None => Option.None
        }
    }

    public func iter<a>(&a self) -> SortedSetIter<a, T> {
        SortedSetIter { inner: self.map.iter() }
    }
}

implement<T: Ord> SortedSet<T> {
    public func insert(&mut self, value: T) -> bool {
        self.map.insert(value, ()).isNone()
    }

    public func contains(&self, value: &T) -> bool {
        self.map.containsKey(value)
    }

    public func remove(&mut self, value: &T) -> bool {
        self.map.remove(value).isSome()
    }
}

implement<T> Default for SortedSet<T> {
    func default() -> SortedSet<T> { SortedSet.new() }
}

implement<T: Clone> Clone for SortedSet<T> {
    func clone(&self) -> SortedSet<T> { SortedSet { map: self.map.clone() } }
}

implement<T: PartialEq> PartialEq for SortedSet<T> {
    func eq(&self, other: &SortedSet<T>) -> bool { PartialEq.eq(&self.map, &other.map) }
}

implement<T: Eq> Eq for SortedSet<T> {}

implement<T: Debug> Debug for SortedSet<T> {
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

public struct SortedSetIter<a, T> {
    inner: SortedMapIter<a, T, ()>
}

implement<a, T> Iterator for SortedSetIter<a, T> {
    type Item = &a T

    func next(&mut self) -> Option<&a T> {
        match self.inner.next() {
            Option.Some((k, _)) => Option.Some(k)
            Option.None => Option.None
        }
    }
}

implement<a, T> DoubleEndedIterator for SortedSetIter<a, T> {
    func nextBack(&mut self) -> Option<&a T> {
        match self.inner.nextBack() {
            Option.Some((k, _)) => Option.Some(k)
            Option.None => Option.None
        }
    }
}

implement<a, T> IntoIterator for &a SortedSet<T> {
    type Item = &a T
    type IntoIter = SortedSetIter<a, T>

    func intoIter(self) -> SortedSetIter<a, T> { self.iter() }
}

implement<T: Ord> FromIterator<T> for SortedSet<T> {
    func fromIter<I: IntoIterator<Item = T>>(iter: I) -> SortedSet<T>
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = T>
    {
        var s: SortedSet<T> = SortedSet.new()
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
