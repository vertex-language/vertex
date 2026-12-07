//! Utilities for the array primitive type `[T; N]` (`core/array`).

package array

import { sliceLen } from "core/intrinsics"
import { PartialEq } from "core/cmp"

/// Returns the fixed length of an array.
public func len<T, const N: uint>(arr: &[T; N]) -> uint {
    sliceLen(arr)
}

/// `==` on arrays compares them element by element.
implement<A: PartialEq<B>, B, const N: uint> PartialEq<[B; N]> for [A; N] {
    func eq(&self, other: &[B; N]) -> bool {
        var i: uint = 0
        while i < sliceLen(self) {
            if !self[i].eq(&other[i]) {
                return false
            }
            i += 1
        }
        true
    }
}
