// A priority queue implemented with a binary max-heap (`collections`).

package collections

import { Vec } from "alloc/vec"
import { Clone } from "core/clone"
import { Ord, Ordering } from "core/cmp"
import { Default } from "core/default"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import { Iterator, IntoIterator, FromIterator } from "core/iter"
import { Option } from "core/option"

/// A priority queue implemented with a binary max-heap.
public struct PriorityQueue<T> {
    data: Vec<T>
}

/// Rust-compatible alias for `PriorityQueue<T>`.
public type BinaryHeap<T> = PriorityQueue<T>

implement<T> PriorityQueue<T> {
    public func new() -> PriorityQueue<T> {
        PriorityQueue { data: Vec.new() }
    }

    public func withCapacity(cap: uint) -> PriorityQueue<T> {
        PriorityQueue { data: Vec.withCapacity(cap) }
    }

    public func len(&self) -> uint {
        self.data.len()
    }

    public func isEmpty(&self) -> bool {
        self.data.isEmpty()
    }

    public func clear(&mut self) {
        self.data.clear()
    }

    /// Returns the greatest item in the queue, or `None` if empty.
    public func peek<a>(&a self) -> Option<&a T> {
        if self.data.isEmpty() { Option.None } else { Option.Some(&self.data[0]) }
    }
}

implement<T: Ord> PriorityQueue<T> {
    /// Pushes an item onto the priority queue.
    public func push(&mut self, item: T) {
        self.data.push(item)
        var pos = self.data.len() - 1
        while pos > 0 {
            let parent = (pos - 1) / 2
            if self.data[pos].cmp(&self.data[parent]) == Ordering.Greater {
                self.data.asMutSlice().swap(pos, parent)
                pos = parent
            } else {
                break
            }
        }
    }

    /// Removes the greatest item from the priority queue and returns it, or `None` if empty.
    public func pop(&mut self) -> Option<T> {
        if self.data.isEmpty() {
            return Option.None
        }
        let top = self.data.swapRemove(0)
        let n = self.data.len()
        var pos: uint = 0
        loop {
            let left = pos * 2 + 1
            if left >= n {
                break
            }
            var largest = pos
            if self.data[left].cmp(&self.data[largest]) == Ordering.Greater {
                largest = left
            }
            let right = left + 1
            if right < n && self.data[right].cmp(&self.data[largest]) == Ordering.Greater {
                largest = right
            }
            if largest == pos {
                break
            }
            self.data.asMutSlice().swap(pos, largest)
            pos = largest
        }
        Option.Some(top)
    }

    /// Consumes the queue and returns a vector in ascending sorted order.
    public func intoSortedVec(var self) -> Vec<T> {
        var out: Vec<T> = Vec.withCapacity(self.len())
        loop {
            match self.pop() {
                Option.Some(v) => out.push(v)
                Option.None => break
            }
        }
        out.asMutSlice().reverse()
        out
    }
}

implement<T> Default for PriorityQueue<T> {
    func default() -> PriorityQueue<T> { PriorityQueue.new() }
}

implement<T: Clone> Clone for PriorityQueue<T> {
    func clone(&self) -> PriorityQueue<T> { PriorityQueue { data: self.data.clone() } }
}

implement<T: Debug> Debug for PriorityQueue<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Debug.fmt(&self.data, f)?
    }
}

implement<T: Ord> FromIterator<T> for PriorityQueue<T> {
    func fromIter<I: IntoIterator<Item = T>>(iter: I) -> PriorityQueue<T>
    where
        <I as IntoIterator>.IntoIter: Iterator<Item = T>
    {
        var pq: PriorityQueue<T> = PriorityQueue.new()
        var it = iter.intoIter()
        loop {
            match it.next() {
                Option.Some(x) => pq.push(x)
                Option.None => break
            }
        }
        pq
    }
}
