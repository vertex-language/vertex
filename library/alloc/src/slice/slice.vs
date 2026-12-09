/// Allocating utilities for slices (`alloc/slice`, merged with `core/slice`).
package slice

import { Vec } from "alloc/vec"
import { String } from "alloc/string"
import { Clone } from "core/clone"
import { Copy } from "core/marker"
import { sliceLen } from "core/intrinsics"
import { copyNonoverlapping } from "core/ptr"

/// Helper trait for `[T].concat()`.
public trait Concat<Item: ?Sized> {
    type Output
    func concat(slice: &Self) -> Self.Output
}

/// Helper trait for `[T].join(sep)`.
public trait Join<Separator> {
    type Output
    func join(slice: &Self, sep: Separator) -> Self.Output
}

implement<T: Clone> Concat<T> for [Vec<T>] {
    type Output = Vec<T>

    func concat(slice: &[Vec<T>]) -> Vec<T> {
        var total: uint = 0
        var i: uint = 0
        while i < sliceLen(slice) {
            total += slice[i].len()
            i += 1
        }
        var out: Vec<T> = Vec.withCapacity(total)
        i = 0
        while i < sliceLen(slice) {
            out.extendFromSlice(slice[i].asSlice())
            i += 1
        }
        out
    }
}

implement<a, T: Clone> Concat<T> for [&a [T]] {
    type Output = Vec<T>

    func concat(slice: &[&a [T]]) -> Vec<T> {
        var total: uint = 0
        var i: uint = 0
        while i < sliceLen(slice) {
            total += slice[i].len()
            i += 1
        }
        var out: Vec<T> = Vec.withCapacity(total)
        i = 0
        while i < sliceLen(slice) {
            out.extendFromSlice(slice[i])
            i += 1
        }
        out
    }
}

implement<a> Concat<String> for [&a string] {
    type Output = String

    func concat(slice: &[&a string]) -> String {
        var total: uint = 0
        var i: uint = 0
        while i < sliceLen(slice) {
            total += slice[i].len()
            i += 1
        }
        var out = String.withCapacity(total)
        i = 0
        while i < sliceLen(slice) {
            out.pushStr(slice[i])
            i += 1
        }
        out
    }
}

implement Concat<String> for [String] {
    type Output = String

    func concat(slice: &[String]) -> String {
        var total: uint = 0
        var i: uint = 0
        while i < sliceLen(slice) {
            total += slice[i].len()
            i += 1
        }
        var out = String.withCapacity(total)
        i = 0
        while i < sliceLen(slice) {
            out.pushStr(slice[i].asStr())
            i += 1
        }
        out
    }
}

implement<a, T: Clone> Join<&a [T]> for [Vec<T>] {
    type Output = Vec<T>

    func join(slice: &[Vec<T>], sep: &a [T]) -> Vec<T> {
        let n = sliceLen(slice)
        if n == 0 {
            return Vec.new()
        }
        var out: Vec<T> = Vec.new()
        var i: uint = 0
        while i < n {
            if i > 0 {
                out.extendFromSlice(sep)
            }
            out.extendFromSlice(slice[i].asSlice())
            i += 1
        }
        out
    }
}

implement<a, b, T: Clone> Join<&b [T]> for [&a [T]] {
    type Output = Vec<T>

    func join(slice: &[&a [T]], sep: &b [T]) -> Vec<T> {
        let n = sliceLen(slice)
        if n == 0 {
            return Vec.new()
        }
        var out: Vec<T> = Vec.new()
        var i: uint = 0
        while i < n {
            if i > 0 {
                out.extendFromSlice(sep)
            }
            out.extendFromSlice(slice[i])
            i += 1
        }
        out
    }
}

implement<a, b> Join<&b string> for [&a string] {
    type Output = String

    func join(slice: &[&a string], sep: &b string) -> String {
        let n = sliceLen(slice)
        if n == 0 {
            return String.new()
        }
        var out = String.new()
        var i: uint = 0
        while i < n {
            if i > 0 {
                out.pushStr(sep)
            }
            out.pushStr(slice[i])
            i += 1
        }
        out
    }
}

implement<a> Join<&a string> for [String] {
    type Output = String

    func join(slice: &[String], sep: &a string) -> String {
        let n = sliceLen(slice)
        if n == 0 {
            return String.new()
        }
        var out = String.new()
        var i: uint = 0
        while i < n {
            if i > 0 {
                out.pushStr(sep)
            }
            out.pushStr(slice[i].asStr())
            i += 1
        }
        out
    }
}

implement<T> [T] {
    /// Copies `self` into a new `Vec`.
    public func toVec(&self) -> Vec<T> where T: Clone {
        var v: Vec<T> = Vec.withCapacity(sliceLen(self))
        v.extendFromSlice(self)
        v
    }

    /// Creates a vector by repeating a slice `n` times.
    public func repeat(&self, n: uint) -> Vec<T> where T: Copy {
        let len = sliceLen(self)
        if n == 0 || len == 0 {
            return Vec.new()
        }
        let total = len.checkedMul(n).expect("capacity overflow")
        var v: Vec<T> = Vec.withCapacity(total)
        let dst = v.asMutPtr()
        let src = self.asPtr()
        var i: uint = 0
        while i < n {
            unsafe { copyNonoverlapping(src, dst.add(i * len), len) }
            i += 1
        }
        unsafe { v.setLen(total) }
        v
    }

    /// Flattens a slice of `T` into a single value `Self.Output`.
    public func concat<Item: ?Sized>(&self) -> <[T] as Concat<Item>>.Output
    where
        [T]: Concat<Item>
    {
        Concat.concat(self)
    }

    /// Flattens a slice of `T` into a single value `Self.Output`, placing `sep` between each.
    public func join<Separator>(&self, sep: Separator) -> <[T] as Join<Separator>>.Output
    where
        [T]: Join<Separator>
    {
        Join.join(self, sep)
    }
}
