//! Range iterator implementations (`core/iter`, Rust's `iter/range.rs`).
//!
//! The interpreter runs `next` itself (the intrinsic names); native code
//! runs the bodies.

package iter

import { Option } from "core/option"
import { Range, RangeInclusive } from "core/ops"
import { replace } from "core/mem"

implement<T: Step> Iterator for Range<T> {
    type Item = T

    @intrinsic("range_next")
    func next(&mut self) -> Option<T> {
        if self.start < self.end {
            let n = Step.forwardUnchecked(self.start.clone(), 1)
            Option.Some(replace(&mut self.start, n))
        } else {
            Option.None
        }
    }
}

implement<T: Step> DoubleEndedIterator for Range<T> {
    func nextBack(&mut self) -> Option<T> {
        if self.start < self.end {
            self.end = Step.backwardUnchecked(self.end.clone(), 1)
            Option.Some(self.end.clone())
        } else {
            Option.None
        }
    }
}

implement<T: Step> Iterator for RangeInclusive<T> {
    type Item = T

    // `exhausted` marks that `end` was yielded, as in Rust, so `0..=MAX`
    // ends without overflowing.
    @intrinsic("range_inclusive_next")
    func next(&mut self) -> Option<T> {
        if self.exhausted || !(self.start <= self.end) {
            return Option.None
        }
        if self.start < self.end {
            let n = Step.forwardUnchecked(self.start.clone(), 1)
            Option.Some(replace(&mut self.start, n))
        } else {
            self.exhausted = true
            Option.Some(self.start.clone())
        }
    }
}

implement<T: Step> DoubleEndedIterator for RangeInclusive<T> {
    func nextBack(&mut self) -> Option<T> {
        if self.exhausted || !(self.start <= self.end) {
            return Option.None
        }
        if self.start < self.end {
            let n = Step.backwardUnchecked(self.end.clone(), 1)
            Option.Some(replace(&mut self.end, n))
        } else {
            self.exhausted = true
            Option.Some(self.end.clone())
        }
    }
}
