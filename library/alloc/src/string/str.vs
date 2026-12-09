// The methods of string slices that allocate (Rust's `alloc::str`), and
// `&String` as a `Pattern`.

package string

import { Vec } from "alloc/vec"
import { Option } from "core/option"
import { Iterator } from "core/iter"
import { Pattern } from "core/str"
import { isCaseIgnorable, isCased } from "core/unicode"

implement<a> &a string {
    /// The string in lowercase. A capital sigma becomes `ς` at the end of a
    /// word and `σ` elsewhere.
    public func toLowercase(self) -> String {
        var out = String.withCapacity(self.len())
        for (i, c) in self.charIndices() {
            if c == 'Σ' {
                // Unicode's Final_Sigma: cased letters before it (past any
                // case-ignorable ones), and none after.
                let before = casedBefore((&self[..i]).chars().rev())
                let after = casedBefore((&self[i + 2..]).chars())
                out.push(if before && !after { 'ς' } else { 'σ' })
            } else {
                for m in c.toLowercase() {
                    out.push(m)
                }
            }
        }
        out
    }

    /// The string in uppercase.
    public func toUppercase(self) -> String {
        var out = String.withCapacity(self.len())
        for c in self.chars() {
            for m in c.toUppercase() {
                out.push(m)
            }
        }
        out
    }

    /// The string with ASCII letters lowercased.
    public func toAsciiLowercase(self) -> String {
        var s = String.from(self)
        s.makeAsciiLowercase()
        s
    }

    /// The string with ASCII letters uppercased.
    public func toAsciiUppercase(self) -> String {
        var s = String.from(self)
        s.makeAsciiUppercase()
        s
    }

    /// The string with every match of `pat` replaced by `to`.
    public func replace<P: Pattern>(self, pat: P, to: &string) -> String {
        self.replacen(pat, uint.MAX, to)
    }

    /// The string with the first `count` matches of `pat` replaced by `to`.
    public func replacen<P: Pattern>(self, pat: P, count: uint, to: &string) -> String {
        var out = String.withCapacity(self.len())
        var last: uint = 0
        for (start, part) in self.matchIndices(pat).take(count) {
            out.pushStr(&self[last..start])
            out.pushStr(to)
            last = start + part.len()
        }
        out.pushStr(&self[last..])
        out
    }

    /// The string `n` times over.
    public func repeat(self, n: uint) -> String {
        var out = String.withCapacity(self.len() * n)
        var i: uint = 0
        while i < n {
            out.pushStr(self)
            i += 1
        }
        out
    }
}

/// Whether the first character of `chars` that isn't case-ignorable is
/// cased.
func casedBefore<I: Iterator<Item = char>>(var chars: I) -> bool {
    while let Option.Some(c) = chars.next() {
        if !isCaseIgnorable(c) {
            return isCased(c)
        }
    }
    false
}

/// A `String` matches as its contents do.
implement<b> Pattern for &b String {
    func nextMatch(&mut self, haystack: &string, from: uint) -> Option<(uint, uint)> {
        var s = self.asStr()
        s.nextMatch(haystack, from)
    }

    func nextMatchBack(&mut self, haystack: &string, to: uint) -> Option<(uint, uint)> {
        var s = self.asStr()
        s.nextMatchBack(haystack, to)
    }

    func prefixLen(&mut self, haystack: &string) -> Option<uint> {
        var s = self.asStr()
        s.prefixLen(haystack)
    }

    func suffixStart(&mut self, haystack: &string) -> Option<uint> {
        var s = self.asStr()
        s.suffixStart(haystack)
    }
}
