// A hash map implemented with open addressing and linear probing (`collections`).

package collections

import { Vec } from "alloc/vec"
import { Borrow } from "core/borrow"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Default } from "core/default"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { Hash, Hasher, BuildHasher } from "core/hash"
import { Iterator, IntoIterator, FromIterator, Extend } from "core/iter"
import { FnOnce, Index } from "core/ops"
import { Option } from "core/option"
import { replace } from "core/mem"
import { RandomState } from "std/hash"

enum Bucket<K, V> {
    Empty
    Deleted
    Occupied(uint64, K, V)
}

func hashKey<K: ?Sized + Hash, S: BuildHasher>(builder: &S, key: &K) -> uint64 {
    var h = builder.buildHasher()
    key.hash(&mut h)
    h.finish()
}

/// A hash map storing key-value pairs with O(1) expected lookup, insertion, and removal.
///
/// By default it uses `RandomState` (keyed `SipHasher13`) to defend against hash-flooding DoS.
/// For trusted keys, pick a faster hasher such as `HashMap<K, V, BuildHasherDefault<FnvHasher>>`.
public struct HashMap<K, V, S = RandomState> {
    buckets: Vec<Bucket<K, V>>
    len: uint
    occupied: uint
    hashBuilder: S
}

implement<K, V> HashMap<K, V, RandomState> {
    /// Creates an empty `HashMap`.
    public func new() -> HashMap<K, V, RandomState> {
        HashMap.withHasher(RandomState.new())
    }

    /// Creates an empty `HashMap` with space for at least `cap` elements.
    public func withCapacity(cap: uint) -> HashMap<K, V, RandomState> {
        HashMap.withCapacityAndHasher(cap, RandomState.new())
    }
}

implement<K, V, S> HashMap<K, V, S> {
    /// Creates an empty `HashMap` which will use the given hash builder to hash keys.
    public func withHasher(hashBuilder: S) -> HashMap<K, V, S> {
        HashMap { buckets: Vec.new(), len: 0, occupied: 0, hashBuilder: hashBuilder }
    }

    /// Creates an empty `HashMap` with space for at least `cap` elements, using `hashBuilder`.
    public func withCapacityAndHasher(cap: uint, hashBuilder: S) -> HashMap<K, V, S> {
        var m = HashMap.withHasher(hashBuilder)
        if cap > 0 {
            var target: uint = 8
            while target * 7 / 10 < cap {
                target *= 2
            }
            m.buckets = Vec.withCapacity(target)
            var i: uint = 0
            while i < target {
                m.buckets.push(Bucket.Empty)
                i += 1
            }
        }
        m
    }

    /// Returns a reference to the map's `BuildHasher`.
    public func hasher(&self) -> &S {
        &self.hashBuilder
    }

    /// Returns the number of elements in the map.
    public func len(&self) -> uint {
        self.len
    }

    /// Returns `true` if the map contains no elements.
    public func isEmpty(&self) -> bool {
        self.len == 0
    }

    /// Clears the map, removing all key-value pairs.
    public func clear(&mut self) {
        var i: uint = 0
        while i < self.buckets.len() {
            self.buckets[i] = Bucket.Empty
            i += 1
        }
        self.len = 0
        self.occupied = 0
    }

    /// Returns an iterator visiting all key-value pairs in arbitrary order.
    public func iter<a>(&a self) -> MapIter<a, K, V> {
        MapIter { buckets: &self.buckets, idx: 0 }
    }

    /// Returns an iterator visiting all keys in arbitrary order.
    public func keys<a>(&a self) -> MapKeys<a, K, V> {
        MapKeys { inner: self.iter() }
    }

    /// Returns an iterator visiting all values in arbitrary order.
    public func values<a>(&a self) -> MapValues<a, K, V> {
        MapValues { inner: self.iter() }
    }
}

implement<K: Hash + Eq, V, S: BuildHasher> HashMap<K, V, S> {
    func rehash(&mut self, newCap: uint) {
        var next: Vec<Bucket<K, V>> = Vec.withCapacity(newCap)
        var i: uint = 0
        while i < newCap {
            next.push(Bucket.Empty)
            i += 1
        }
        let mask = newCap - 1
        let old = replace(&mut self.buckets, next)
        self.len = 0
        self.occupied = 0
        var it = old.intoIter()
        loop {
            match it.next() {
                Option.Some(Bucket.Occupied(h, k, v)) => {
                    var idx = (h as uint) & mask
                    loop {
                        match &self.buckets[idx] {
                            Bucket.Empty => {
                                self.buckets[idx] = Bucket.Occupied(h, k, v)
                                self.len += 1
                                self.occupied += 1
                                break
                            }
                            _ => { idx = (idx + 1) & mask }
                        }
                    }
                }
                Option.Some(_) => {}
                Option.None => break
            }
        }
    }

    func ensureSpace(&mut self) {
        let cap = self.buckets.len()
        if cap == 0 {
            self.rehash(8)
        } else if (self.occupied + 1) * 10 >= cap * 7 {
            let newCap = if self.len * 2 < cap { cap } else { cap * 2 }
            self.rehash(newCap)
        }
    }

    func findSlot<Q: ?Sized + Eq>(&self, key: &Q, h: uint64) -> Option<uint> where K: Borrow<Q> {
        let cap = self.buckets.len()
        if cap == 0 {
            return Option.None
        }
        let mask = cap - 1
        var idx = (h as uint) & mask
        var probes: uint = 0
        while probes < cap {
            match &self.buckets[idx] {
                Bucket.Empty => return Option.None
                Bucket.Deleted => {}
                Bucket.Occupied(bh, bk, _) => {
                    if *bh == h {
                        let found: &Q = bk.borrow()
                        if found.eq(key) {
                            return Option.Some(idx)
                        }
                    }
                }
            }
            idx = (idx + 1) & mask
            probes += 1
        }
        Option.None
    }

    /// Inserts a key-value pair into the map. If the map already had this key,
    /// the value is updated and the old value is returned.
    public func insert(&mut self, key: K, value: V) -> Option<V> {
        self.ensureSpace()
        let h = hashKey(&self.hashBuilder, &key)
        let cap = self.buckets.len()
        let mask = cap - 1
        var idx = (h as uint) & mask
        var firstDeleted: Option<uint> = Option.None
        var probes: uint = 0
        while probes < cap {
            match &mut self.buckets[idx] {
                Bucket.Empty => {
                    let target = match firstDeleted {
                        Option.Some(di) => di
                        Option.None => {
                            self.occupied += 1
                            idx
                        }
                    }
                    self.buckets[target] = Bucket.Occupied(h, key, value)
                    self.len += 1
                    return Option.None
                }
                Bucket.Deleted => {
                    if firstDeleted.isNone() {
                        firstDeleted = Option.Some(idx)
                    }
                }
                Bucket.Occupied(bh, bk, bv) => {
                    if *bh == h && bk.eq(&key) {
                        let old = replace(bv, value)
                        return Option.Some(old)
                    }
                }
            }
            idx = (idx + 1) & mask
            probes += 1
        }
        let target = firstDeleted.unwrap()
        self.buckets[target] = Bucket.Occupied(h, key, value)
        self.len += 1
        Option.None
    }

    /// Returns a reference to the value corresponding to `key`.
    public func get<a, Q: ?Sized + Hash + Eq>(&a self, key: &Q) -> Option<&a V> where K: Borrow<Q> {
        let h = hashKey(&self.hashBuilder, key)
        match self.findSlot(key, h) {
            Option.Some(idx) => match &self.buckets[idx] {
                Bucket.Occupied(_, _, v) => Option.Some(v)
                _ => Option.None
            }
            Option.None => Option.None
        }
    }

    /// Returns a mutable reference to the value corresponding to `key`.
    public func getMut<a, Q: ?Sized + Hash + Eq>(&a mut self, key: &Q) -> Option<&a mut V> where K: Borrow<Q> {
        let h = hashKey(&self.hashBuilder, key)
        match self.findSlot(key, h) {
            Option.Some(idx) => match &mut self.buckets[idx] {
                Bucket.Occupied(_, _, v) => Option.Some(v)
                _ => Option.None
            }
            Option.None => Option.None
        }
    }

    /// Returns `true` if the map contains a value for `key`.
    public func containsKey<Q: ?Sized + Hash + Eq>(&self, key: &Q) -> bool where K: Borrow<Q> {
        let h = hashKey(&self.hashBuilder, key)
        self.findSlot(key, h).isSome()
    }

    /// Removes `key` from the map, returning the value if it was present.
    public func remove<Q: ?Sized + Hash + Eq>(&mut self, key: &Q) -> Option<V> where K: Borrow<Q> {
        let h = hashKey(&self.hashBuilder, key)
        match self.findSlot(key, h) {
            Option.Some(idx) => {
                let prev = replace(&mut self.buckets[idx], Bucket.Deleted)
                self.len -= 1
                match prev {
                    Bucket.Occupied(_, _, v) => Option.Some(v)
                    _ => Option.None
                }
            }
            Option.None => Option.None
        }
    }

    /// Gets the given key's corresponding entry in the map for in-place manipulation.
    public func entry<a>(&a mut self, key: K) -> MapEntry<a, K, V, S> {
        let h = hashKey(&self.hashBuilder, &key)
        match self.findSlot(&key, h) {
            Option.Some(idx) => MapEntry.Occupied(OccupiedEntry { map: self, idx })
            Option.None => MapEntry.Vacant(VacantEntry { map: self, key })
        }
    }
}

/// A view into a single entry in a `HashMap`, which may be vacant or occupied.
public enum MapEntry<a, K, V, S = RandomState> {
    Occupied(OccupiedEntry<a, K, V, S>)
    Vacant(VacantEntry<a, K, V, S>)
}

/// A view into an occupied entry in a `HashMap`.
public struct OccupiedEntry<a, K, V, S = RandomState> {
    map: &a mut HashMap<K, V, S>
    idx: uint
}

/// A view into a vacant entry in a `HashMap`.
public struct VacantEntry<a, K, V, S = RandomState> {
    map: &a mut HashMap<K, V, S>
    key: K
}

implement<a, K: Hash + Eq, V, S: BuildHasher> MapEntry<a, K, V, S> {
    /// Ensures a value is in the entry by inserting `default` if empty, and
    /// returns a mutable reference to the value.
    public func orInsert(self, defaultVal: V) -> &a mut V {
        match self {
            MapEntry.Occupied(o) => match &mut o.map.buckets[o.idx] {
                Bucket.Occupied(_, _, v) => v
                _ => unreachable()
            }
            MapEntry.Vacant(v) => {
                let VacantEntry { map, key } = v
                map.ensureSpace()
                let h = hashKey(&map.hashBuilder, &key)
                let cap = map.buckets.len()
                let mask = cap - 1
                var idx = (h as uint) & mask
                loop {
                    match &map.buckets[idx] {
                        Bucket.Empty => {
                            map.buckets[idx] = Bucket.Occupied(h, key, defaultVal)
                            map.len += 1
                            map.occupied += 1
                            break
                        }
                        Bucket.Deleted => {
                            map.buckets[idx] = Bucket.Occupied(h, key, defaultVal)
                            map.len += 1
                            break
                        }
                        Bucket.Occupied(_, _, _) => { idx = (idx + 1) & mask }
                    }
                }
                match &mut map.buckets[idx] {
                    Bucket.Occupied(_, _, valRef) => valRef
                    _ => unreachable()
                }
            }
        }
    }

    /// Ensures a value is in the entry by inserting the result of `f` if empty.
    public func orInsertWith<F: FnOnce() -> V>(self, f: F) -> &a mut V {
        match self {
            MapEntry.Occupied(o) => match &mut o.map.buckets[o.idx] {
                Bucket.Occupied(_, _, v) => v
                _ => unreachable()
            }
            MapEntry.Vacant(_) => self.orInsert(f())
        }
    }

    /// Ensures a value is in the entry by inserting `V.default()` if empty.
    public func orDefault(self) -> &a mut V where V: Default {
        match self {
            MapEntry.Occupied(o) => match &mut o.map.buckets[o.idx] {
                Bucket.Occupied(_, _, v) => v
                _ => unreachable()
            }
            MapEntry.Vacant(_) => self.orInsert(V.default())
        }
    }
}

implement<K, V, S: Default> Default for HashMap<K, V, S> {
    func default() -> HashMap<K, V, S> {
        HashMap.withHasher(S.default())
    }
}

implement<K: Clone + Hash + Eq, V: Clone, S: BuildHasher + Clone> Clone for HashMap<K, V, S> {
    func clone(&self) -> HashMap<K, V, S> {
        var out: HashMap<K, V, S> = HashMap.withCapacityAndHasher(self.len, Clone.clone(&self.hashBuilder))
        var it = self.iter()
        loop {
            match it.next() {
                Option.Some((k, v)) => { let _ = out.insert(Clone.clone(k), Clone.clone(v)) }
                Option.None => break
            }
        }
        out
    }
}

implement<K: Hash + Eq, V: PartialEq, S: BuildHasher> PartialEq for HashMap<K, V, S> {
    func eq(&self, other: &HashMap<K, V, S>) -> bool {
        if self.len != other.len {
            return false
        }
        var it = self.iter()
        loop {
            match it.next() {
                Option.Some((k, v)) => match other.get(k) {
                    Option.Some(ov) => {
                        if !PartialEq.eq(v, ov) {
                            return false
                        }
                    }
                    Option.None => return false
                }
                Option.None => break
            }
        }
        true
    }
}

implement<K: Hash + Eq, V: Eq, S: BuildHasher> Eq for HashMap<K, V, S> {}

implement<K: Debug, V: Debug, S> Debug for HashMap<K, V, S> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        var map = f.debugMap()
        for (k, v) in self.iter() {
            map.entry(k, v)
        }
        map.finish()?
    }
}

/// An iterator over borrowed `(K, V)` entries of a `HashMap`.
public struct MapIter<a, K, V> {
    buckets: &a Vec<Bucket<K, V>>
    idx: uint
}

implement<a, K, V> Iterator for MapIter<a, K, V> {
    type Item = (&a K, &a V)

    func next(&mut self) -> Option<(&a K, &a V)> {
        while self.idx < self.buckets.len() {
            let i = self.idx
            self.idx += 1
            match &self.buckets[i] {
                Bucket.Occupied(_, k, v) => return Option.Some((k, v))
                _ => {}
            }
        }
        Option.None
    }
}

/// An iterator over borrowed keys of a `HashMap`.
public struct MapKeys<a, K, V> {
    inner: MapIter<a, K, V>
}

implement<a, K, V> Iterator for MapKeys<a, K, V> {
    type Item = &a K

    func next(&mut self) -> Option<&a K> {
        match self.inner.next() {
            Option.Some((k, _)) => Option.Some(k)
            Option.None => Option.None
        }
    }
}

/// An iterator over borrowed values of a `HashMap`.
public struct MapValues<a, K, V> {
    inner: MapIter<a, K, V>
}

implement<a, K, V> Iterator for MapValues<a, K, V> {
    type Item = &a V

    func next(&mut self) -> Option<&a V> {
        match self.inner.next() {
            Option.Some((_, v)) => Option.Some(v)
            Option.None => Option.None
        }
    }
}

/// An owning iterator over `(K, V)` pairs of a `HashMap`.
public struct MapIntoIter<K, V> {
    inner: Vec<Bucket<K, V>>
    pos: uint
}

implement<K, V> Iterator for MapIntoIter<K, V> {
    type Item = (K, V)

    func next(&mut self) -> Option<(K, V)> {
        while self.pos < self.inner.len() {
            let i = self.pos
            self.pos += 1
            let b = replace(&mut self.inner[i], Bucket.Empty)
            match b {
                Bucket.Occupied(_, k, v) => return Option.Some((k, v))
                _ => {}
            }
        }
        Option.None
    }
}

implement<a, K, V, S> IntoIterator for &a HashMap<K, V, S> {
    type Item = (&a K, &a V)
    type IntoIter = MapIter<a, K, V>

    func intoIter(self) -> MapIter<a, K, V> {
        self.iter()
    }
}

implement<K, V, S> IntoIterator for HashMap<K, V, S> {
    type Item = (K, V)
    type IntoIter = MapIntoIter<K, V>

    func intoIter(self) -> MapIntoIter<K, V> {
        MapIntoIter { inner: self.buckets, pos: 0 }
    }
}

implement<K: Hash + Eq, V, S: BuildHasher + Default> FromIterator<(K, V)> for HashMap<K, V, S> {
    func fromIter<I: IntoIterator<Item = (K, V)>>(iter: I) -> HashMap<K, V, S>
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = (K, V)>
    {
        var m: HashMap<K, V, S> = HashMap.withHasher(S.default())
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

implement<K: Hash + Eq, V, S: BuildHasher> Extend<(K, V)> for HashMap<K, V, S> {
    func extend<I: IntoIterator<Item = (K, V)>>(&mut self, iter: I)
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = (K, V)>
    {
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some((k, v)) => { let _ = self.insert(k, v) }
                Option.None => break
            }
        }
    }
}

/// The value of a key that's known to be there. Panics if it isn't.
implement<a, K: Hash + Eq + Borrow<Q>, Q: ?Sized + Hash + Eq, V, S: BuildHasher> Index<&a Q> for HashMap<K, V, S> {
    type Output = V
    @trackCaller
    func index(&self, key: &a Q) -> &V { self.get(key).expect("no entry found for key") }
}
