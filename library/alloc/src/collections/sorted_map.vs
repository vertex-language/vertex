// Ordered maps and sets (`collections`: `SortedMap` / `BTreeMap`, `SortedSet` / `BTreeSet`).

package collections

import { Vec, IntoIter as VecIntoIter } from "alloc/vec"
import { Borrow } from "core/borrow"
import { Clone } from "core/clone"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Default } from "core/default"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { Hash, Hasher } from "core/hash"
import { Iterator, IntoIterator, DoubleEndedIterator, ExactSizeIterator, FromIterator, Extend } from "core/iter"
import { Option } from "core/option"
import { Result } from "core/result"
import { replace, swap } from "core/mem"
import { FnMut, FnOnce, Index } from "core/ops"
import { IterMut as SliceIterMut } from "core/slice"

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

    /// The entries in key order, with the values open to change.
    public func iterMut<a>(&a mut self) -> SortedMapIterMut<a, K, V> {
        SortedMapIterMut { inner: self.entries.iterMut() }
    }

    /// The values in key order, open to change.
    public func valuesMut<a>(&a mut self) -> SortedMapValuesMut<a, K, V> {
        SortedMapValuesMut { inner: self.iterMut() }
    }

    /// Removes the first entry, the one with the least key.
    public func popFirst(&mut self) -> Option<(K, V)> {
        if self.entries.isEmpty() { Option.None } else { Option.Some(self.entries.remove(0)) }
    }

    /// Removes the last entry, the one with the greatest key.
    public func popLast(&mut self) -> Option<(K, V)> {
        self.entries.pop()
    }

    /// Keeps only the entries `f` returns true for.
    public func retain<F: for<a> FnMut(&a K, &a mut V) -> bool>(&mut self, var f: F) {
        self.entries.retainMut(func(e) { f(&e.0, &mut e.1) })
    }
}

implement<K: Ord, V> SortedMap<K, V> {
    /// The index of `key`, or where it would go.
    func search<Q: ?Sized + Ord>(&self, key: &Q) -> Result<uint, uint> where K: Borrow<Q> {
        var lo: uint = 0
        var hi = self.entries.len()
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            let found: &Q = self.entries[mid].0.borrow()
            match found.cmp(key) {
                Ordering.Equal => return Result.Ok(mid)
                Ordering.Less => { lo = mid + 1 }
                Ordering.Greater => { hi = mid }
            }
        }
        Result.Err(lo)
    }

    /// A map of `entries` in any order. Of entries with the same key, the
    /// last one wins, as if each had been inserted in turn. Sorting once is
    /// much faster than inserting into the middle for every entry.
    func fromEntries(var entries: Vec<(K, V)>) -> SortedMap<K, V> {
        entries.sortBy(func(a, b) { a.0.cmp(&b.0) })
        entries.dedupBy(func(later, kept) {
            if later.0.cmp(&kept.0) == Ordering.Equal {
                swap(later, kept)
                true
            } else {
                false
            }
        })
        SortedMap { entries }
    }

    /// Inserts a key-value pair, returning the previous value if the key existed.
    public func insert(&mut self, key: K, value: V) -> Option<V> {
        match self.search<K>(&key) {
            Result.Ok(idx) => Option.Some(replace(&mut self.entries[idx].1, value))
            Result.Err(pos) => {
                self.entries.insert(pos, (key, value))
                Option.None
            }
        }
    }

    public func get<a, Q: ?Sized + Ord>(&a self, key: &Q) -> Option<&a V> where K: Borrow<Q> {
        match self.search(key) {
            Result.Ok(idx) => Option.Some(&self.entries[idx].1)
            Result.Err(_) => Option.None
        }
    }

    public func getMut<a, Q: ?Sized + Ord>(&a mut self, key: &Q) -> Option<&a mut V> where K: Borrow<Q> {
        match self.search(key) {
            Result.Ok(idx) => Option.Some(&mut self.entries[idx].1)
            Result.Err(_) => Option.None
        }
    }

    /// The stored key and its value.
    public func getKeyValue<a, Q: ?Sized + Ord>(&a self, key: &Q) -> Option<(&a K, &a V)> where K: Borrow<Q> {
        match self.search(key) {
            Result.Ok(idx) => Option.Some((&self.entries[idx].0, &self.entries[idx].1))
            Result.Err(_) => Option.None
        }
    }

    public func containsKey<Q: ?Sized + Ord>(&self, key: &Q) -> bool where K: Borrow<Q> {
        self.search(key).isOk()
    }

    public func keys<a>(&a self) -> SortedMapKeys<a, K, V> {
        SortedMapKeys { inner: self.iter() }
    }

    public func values<a>(&a self) -> SortedMapValues<a, K, V> {
        SortedMapValues { inner: self.iter() }
    }

    public func remove<Q: ?Sized + Ord>(&mut self, key: &Q) -> Option<V> where K: Borrow<Q> {
        match self.removeEntry(key) {
            Option.Some((_, v)) => Option.Some(v)
            Option.None => Option.None
        }
    }

    /// Removes a key, returning the stored key with its value.
    public func removeEntry<Q: ?Sized + Ord>(&mut self, key: &Q) -> Option<(K, V)> where K: Borrow<Q> {
        match self.search(key) {
            Result.Ok(idx) => Option.Some(self.entries.remove(idx))
            Result.Err(_) => Option.None
        }
    }

    /// Moves every entry of `other` into this map, leaving `other` empty.
    public func append(&mut self, other: &mut SortedMap<K, V>) {
        let moved = replace(other, SortedMap.new())
        self.extend(moved)
    }

    /// The place of `key` in the map, to read, change or fill in one lookup.
    public func entry<a>(&a mut self, key: K) -> SortedMapEntry<a, K, V> {
        match self.search<K>(&key) {
            Result.Ok(idx) => SortedMapEntry.Occupied(SortedMapOccupiedEntry { map: self, idx })
            Result.Err(idx) => SortedMapEntry.Vacant(SortedMapVacantEntry { map: self, idx, key })
        }
    }
}

/// The value of a key that's known to be there. Panics if it isn't.
implement<a, K: Ord + Borrow<Q>, Q: ?Sized + Ord, V> Index<&a Q> for SortedMap<K, V> {
    type Output = V
    @trackCaller
    func index(&self, key: &a Q) -> &V { self.get(key).expect("no entry found for key") }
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

implement<K: PartialOrd, V: PartialOrd> PartialOrd for SortedMap<K, V> {
    func partialCmp(&self, other: &SortedMap<K, V>) -> Option<Ordering> { self.entries.partialCmp(&other.entries) }
}

implement<K: Ord, V: Ord> Ord for SortedMap<K, V> {
    func cmp(&self, other: &SortedMap<K, V>) -> Ordering { self.entries.cmp(&other.entries) }
}

implement<K: Hash, V: Hash> Hash for SortedMap<K, V> {
    func hash<H: Hasher>(&self, state: &mut H) { self.entries.hash(state) }
}

implement<K: Debug, V: Debug> Debug for SortedMap<K, V> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        var map = f.debugMap()
        for (k, v) in self.iter() {
            map.entry(k, v)
        }
        map.finish()?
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
        var entries: Vec<(K, V)> = Vec.new()
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(e) => entries.push(e)
                Option.None => break
            }
        }
        SortedMap.fromEntries(entries)
    }
}

implement<K: Ord, V> Extend<(K, V)> for SortedMap<K, V> {
    func extend<I: IntoIterator<Item = (K, V)>>(&mut self, iter: I) {
        var entries = replace(&mut self.entries, Vec.new())
        for e in iter {
            entries.push(e)
        }
        *self = SortedMap.fromEntries(entries)
    }
}

/// Entries by value, in key order.
public struct SortedMapIntoIter<K, V> {
    inner: VecIntoIter<(K, V)>
}

implement<K, V> Iterator for SortedMapIntoIter<K, V> {
    type Item = (K, V)
    func next(&mut self) -> Option<(K, V)> { self.inner.next() }
    func sizeHint(&self) -> (uint, Option<uint>) { self.inner.sizeHint() }
}

implement<K, V> DoubleEndedIterator for SortedMapIntoIter<K, V> {
    func nextBack(&mut self) -> Option<(K, V)> { self.inner.nextBack() }
}

implement<K, V> ExactSizeIterator for SortedMapIntoIter<K, V> {
    func len(&self) -> uint { self.inner.len() }
}

implement<K, V> IntoIterator for SortedMap<K, V> {
    type Item = (K, V)
    type IntoIter = SortedMapIntoIter<K, V>

    func intoIter(self) -> SortedMapIntoIter<K, V> {
        SortedMapIntoIter { inner: self.entries.intoIter() }
    }
}

/// Entries with their values open to change, in key order. The keys stay
/// shared: changing one could break the order.
public struct SortedMapIterMut<a, K, V> {
    inner: SliceIterMut<a, (K, V)>
}

implement<a, K, V> Iterator for SortedMapIterMut<a, K, V> {
    type Item = (&a K, &a mut V)

    func next(&mut self) -> Option<(&a K, &a mut V)> {
        match self.inner.next() {
            Option.Some(e) => Option.Some((&e.0, &mut e.1))
            Option.None => Option.None
        }
    }
}

implement<a, K, V> DoubleEndedIterator for SortedMapIterMut<a, K, V> {
    func nextBack(&mut self) -> Option<(&a K, &a mut V)> {
        match self.inner.nextBack() {
            Option.Some(e) => Option.Some((&e.0, &mut e.1))
            Option.None => Option.None
        }
    }
}

implement<a, K, V> IntoIterator for &a mut SortedMap<K, V> {
    type Item = (&a K, &a mut V)
    type IntoIter = SortedMapIterMut<a, K, V>

    func intoIter(self) -> SortedMapIterMut<a, K, V> { self.iterMut() }
}

public struct SortedMapValuesMut<a, K, V> {
    inner: SortedMapIterMut<a, K, V>
}

implement<a, K, V> Iterator for SortedMapValuesMut<a, K, V> {
    type Item = &a mut V

    func next(&mut self) -> Option<&a mut V> {
        match self.inner.next() {
            Option.Some((_, v)) => Option.Some(v)
            Option.None => Option.None
        }
    }
}

/// A key's place in a `SortedMap`, filled or not.
public enum SortedMapEntry<a, K, V> {
    Occupied(SortedMapOccupiedEntry<a, K, V>)
    Vacant(SortedMapVacantEntry<a, K, V>)
}

/// A key that is in the map.
public struct SortedMapOccupiedEntry<a, K, V> {
    map: &a mut SortedMap<K, V>
    idx: uint
}

/// A key that isn't in the map, and where it would go.
public struct SortedMapVacantEntry<a, K, V> {
    map: &a mut SortedMap<K, V>
    idx: uint
    key: K
}

implement<a, K: Ord, V> SortedMapEntry<a, K, V> {
    public func key(&self) -> &K {
        match self {
            SortedMapEntry.Occupied(e) => e.key()
            SortedMapEntry.Vacant(e) => e.key()
        }
    }

    /// The value, after putting `value` there if there was none.
    public func orInsert(self, value: V) -> &a mut V {
        match self {
            SortedMapEntry.Occupied(e) => e.intoMut()
            SortedMapEntry.Vacant(e) => e.insert(value)
        }
    }

    /// As `orInsert`, calling `f` only when the value is needed.
    public func orInsertWith<F: FnOnce() -> V>(self, f: F) -> &a mut V {
        match self {
            SortedMapEntry.Occupied(e) => e.intoMut()
            SortedMapEntry.Vacant(e) => e.insert(f())
        }
    }

    public func orDefault(self) -> &a mut V where V: Default {
        match self {
            SortedMapEntry.Occupied(e) => e.intoMut()
            SortedMapEntry.Vacant(e) => e.insert(V.default())
        }
    }

    /// Changes the value if there is one, and returns the entry.
    public func andModify<F: for<b> FnOnce(&b mut V)>(self, f: F) -> SortedMapEntry<a, K, V> {
        match self {
            SortedMapEntry.Occupied(var e) => {
                f(e.getMut())
                SortedMapEntry.Occupied(e)
            }
            SortedMapEntry.Vacant(e) => SortedMapEntry.Vacant(e)
        }
    }
}

implement<a, K: Ord, V> SortedMapOccupiedEntry<a, K, V> {
    public func key(&self) -> &K { &self.map.entries[self.idx].0 }
    public func get(&self) -> &V { &self.map.entries[self.idx].1 }
    public func getMut(&mut self) -> &mut V { &mut self.map.entries[self.idx].1 }

    /// The value, for as long as the map is borrowed.
    public func intoMut(self) -> &a mut V { &mut self.map.entries[self.idx].1 }

    /// Puts `value` in and returns what was there.
    public func insert(&mut self, value: V) -> V { replace(self.getMut(), value) }

    public func remove(self) -> V { self.removeEntry().1 }
    public func removeEntry(self) -> (K, V) { self.map.entries.remove(self.idx) }
}

implement<a, K: Ord, V> SortedMapVacantEntry<a, K, V> {
    public func key(&self) -> &K { &self.key }
    public func intoKey(self) -> K { self.key }

    public func insert(self, value: V) -> &a mut V {
        let SortedMapVacantEntry { map, idx, key } = self
        map.entries.insert(idx, (key, value))
        &mut map.entries[idx].1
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

    public func contains<Q: ?Sized + Ord>(&self, value: &Q) -> bool where T: Borrow<Q> {
        self.map.containsKey(value)
    }

    public func remove<Q: ?Sized + Ord>(&mut self, value: &Q) -> bool where T: Borrow<Q> {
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

implement<T: PartialOrd> PartialOrd for SortedSet<T> {
    func partialCmp(&self, other: &SortedSet<T>) -> Option<Ordering> { self.map.partialCmp(&other.map) }
}

implement<T: Ord> Ord for SortedSet<T> {
    func cmp(&self, other: &SortedSet<T>) -> Ordering { self.map.cmp(&other.map) }
}

implement<T: Hash> Hash for SortedSet<T> {
    func hash<H: Hasher>(&self, state: &mut H) { self.map.hash(state) }
}

implement<T: Debug> Debug for SortedSet<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        var set = f.debugSet()
        for x in self.iter() {
            set.entry(x)
        }
        set.finish()?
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
        var entries: Vec<(T, ())> = Vec.new()
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(x) => entries.push((x, ()))
                Option.None => break
            }
        }
        SortedSet { map: SortedMap.fromEntries(entries) }
    }
}

/// Values by value, in order.
public struct SortedSetIntoIter<T> {
    inner: SortedMapIntoIter<T, ()>
}

implement<T> Iterator for SortedSetIntoIter<T> {
    type Item = T

    func next(&mut self) -> Option<T> {
        match self.inner.next() {
            Option.Some((k, _)) => Option.Some(k)
            Option.None => Option.None
        }
    }
}

implement<T> IntoIterator for SortedSet<T> {
    type Item = T
    type IntoIter = SortedSetIntoIter<T>

    func intoIter(self) -> SortedSetIntoIter<T> {
        SortedSetIntoIter { inner: self.map.intoIter() }
    }
}
