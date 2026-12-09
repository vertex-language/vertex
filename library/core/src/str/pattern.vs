// String patterns (Rust's `str::pattern`): what `find`, `split`,
// `trimMatches` and the other searching methods of `&string` accept.
//
// Rust's `Pattern` trait and its searchers are unstable; what is stable is
// which types are patterns, and that is the same here: a `char`, a
// `&string`, an array or slice of `char`s (matching any of them), and a
// `func(char) -> bool`.

package str

import { Option } from "core/option"
import { FnMut } from "core/ops"
import { transmute } from "core/intrinsics"

/// Something to search a string for: `'x'`, `"xy"`, `['x', 'y']`,
/// `&chars[..]` or `func(c: char) -> bool { … }`.
public trait Pattern {
    /// The first match starting at or after byte `from` of `haystack` (a
    /// char boundary), as byte offsets `(start, end)`.
    func nextMatch(&mut self, haystack: &string, from: uint) -> Option<(uint, uint)>

    /// The last match ending at or before byte `to` of `haystack` (a char
    /// boundary), as byte offsets `(start, end)`.
    func nextMatchBack(&mut self, haystack: &string, to: uint) -> Option<(uint, uint)>

    /// The length of the match at the start of `haystack`, if there is one.
    func prefixLen(&mut self, haystack: &string) -> Option<uint>

    /// The start of the match at the end of `haystack`, if there is one.
    func suffixStart(&mut self, haystack: &string) -> Option<uint>
}

/// The char starting at byte `i` of valid UTF-8 `b`, and its length.
internal func decodeAt(b: &[uint8], i: uint) -> (char, uint) {
    let b0 = b[i]
    let (code, n): (uint32, uint) = if b0 < 0x80 {
        (b0 as uint32, 1)
    } else if b0 < 0xE0 {
        ((((b0 & 0x1F) as uint32) << 6) | (b[i + 1] & 0x3F) as uint32, 2)
    } else if b0 < 0xF0 {
        ((((b0 & 0x0F) as uint32) << 12) | (((b[i + 1] & 0x3F) as uint32) << 6) | (b[i + 2] & 0x3F) as uint32, 3)
    } else {
        ((((b0 & 0x07) as uint32) << 18) | (((b[i + 1] & 0x3F) as uint32) << 12) | (((b[i + 2] & 0x3F) as uint32) << 6) | (b[i + 3] & 0x3F) as uint32, 4)
    }
    (unsafe { transmute<uint32, char>(code) }, n)
}

/// The char ending at byte `end` of valid UTF-8 `b`, and where it starts.
internal func decodeBefore(b: &[uint8], end: uint) -> (char, uint) {
    var start = end - 1
    while (b[start] & 0xC0) == 0x80 {
        start -= 1
    }
    let (c, _) = decodeAt(b, start)
    (c, start)
}

/// The first char at or after `from` for which `f` holds.
func charNext<F: FnMut(char) -> bool>(h: &string, from: uint, var f: F) -> Option<(uint, uint)> {
    let b = h.asBytes()
    var i = from
    while i < b.len() {
        let (c, n) = decodeAt(b, i)
        if f(c) {
            return Option.Some((i, i + n))
        }
        i += n
    }
    Option.None
}

/// The last char ending at or before `to` for which `f` holds.
func charNextBack<F: FnMut(char) -> bool>(h: &string, to: uint, var f: F) -> Option<(uint, uint)> {
    let b = h.asBytes()
    var end = to
    while end > 0 {
        let (c, start) = decodeBefore(b, end)
        if f(c) {
            return Option.Some((start, end))
        }
        end = start
    }
    Option.None
}

func charPrefix<F: FnMut(char) -> bool>(h: &string, var f: F) -> Option<uint> {
    let b = h.asBytes()
    if b.len() == 0 {
        return Option.None
    }
    let (c, n) = decodeAt(b, 0)
    if f(c) { Option.Some(n) } else { Option.None }
}

func charSuffix<F: FnMut(char) -> bool>(h: &string, var f: F) -> Option<uint> {
    let b = h.asBytes()
    if b.len() == 0 {
        return Option.None
    }
    let (c, start) = decodeBefore(b, b.len())
    if f(c) { Option.Some(start) } else { Option.None }
}

/// A `char` matches itself.
implement Pattern for char {
    func nextMatch(&mut self, haystack: &string, from: uint) -> Option<(uint, uint)> {
        let me = *self
        if (me as uint32) < 128 {
            // A byte search: an ASCII byte is never part of another char.
            let b = haystack.asBytes()
            let x = me as uint8
            var i = from
            while i < b.len() {
                if b[i] == x {
                    return Option.Some((i, i + 1))
                }
                i += 1
            }
            return Option.None
        }
        charNext(haystack, from, func(c: char) -> bool { c == me })
    }

    func nextMatchBack(&mut self, haystack: &string, to: uint) -> Option<(uint, uint)> {
        let me = *self
        charNextBack(haystack, to, func(c: char) -> bool { c == me })
    }

    func prefixLen(&mut self, haystack: &string) -> Option<uint> {
        let me = *self
        charPrefix(haystack, func(c: char) -> bool { c == me })
    }

    func suffixStart(&mut self, haystack: &string) -> Option<uint> {
        let me = *self
        charSuffix(haystack, func(c: char) -> bool { c == me })
    }
}

/// A string matches itself; the empty string matches at every char
/// boundary.
implement<b> Pattern for &b string {
    func nextMatch(&mut self, haystack: &string, from: uint) -> Option<(uint, uint)> {
        let h = haystack.asBytes()
        let n = self.asBytes()
        if n.len() == 0 {
            return Option.Some((from, from))
        }
        if n.len() > h.len() {
            return Option.None
        }
        let first = n[0]
        var i = from
        while i + n.len() <= h.len() {
            if h[i] == first {
                var j: uint = 1
                while j < n.len() && h[i + j] == n[j] {
                    j += 1
                }
                if j == n.len() {
                    return Option.Some((i, i + n.len()))
                }
            }
            i += 1
        }
        Option.None
    }

    func nextMatchBack(&mut self, haystack: &string, to: uint) -> Option<(uint, uint)> {
        let h = haystack.asBytes()
        let n = self.asBytes()
        if n.len() == 0 {
            return Option.Some((to, to))
        }
        if n.len() > to {
            return Option.None
        }
        var i = to - n.len() + 1
        while i > 0 {
            i -= 1
            var j: uint = 0
            while j < n.len() && h[i + j] == n[j] {
                j += 1
            }
            if j == n.len() {
                return Option.Some((i, i + n.len()))
            }
        }
        Option.None
    }

    func prefixLen(&mut self, haystack: &string) -> Option<uint> {
        if haystack.asBytes().startsWith(self.asBytes()) { Option.Some(self.len()) } else { Option.None }
    }

    func suffixStart(&mut self, haystack: &string) -> Option<uint> {
        if haystack.asBytes().endsWith(self.asBytes()) { Option.Some(haystack.len() - self.len()) } else { Option.None }
    }
}

/// An array of `char`s matches any of them.
implement<const N: uint> Pattern for [char; N] {
    func nextMatch(&mut self, haystack: &string, from: uint) -> Option<(uint, uint)> {
        let set = &*self
        charNext(haystack, from, func(c: char) -> bool { set.contains(&c) })
    }

    func nextMatchBack(&mut self, haystack: &string, to: uint) -> Option<(uint, uint)> {
        let set = &*self
        charNextBack(haystack, to, func(c: char) -> bool { set.contains(&c) })
    }

    func prefixLen(&mut self, haystack: &string) -> Option<uint> {
        let set = &*self
        charPrefix(haystack, func(c: char) -> bool { set.contains(&c) })
    }

    func suffixStart(&mut self, haystack: &string) -> Option<uint> {
        let set = &*self
        charSuffix(haystack, func(c: char) -> bool { set.contains(&c) })
    }
}

/// A slice of `char`s matches any of them.
implement<b> Pattern for &b [char] {
    func nextMatch(&mut self, haystack: &string, from: uint) -> Option<(uint, uint)> {
        let set = *self
        charNext(haystack, from, func(c: char) -> bool { set.contains(&c) })
    }

    func nextMatchBack(&mut self, haystack: &string, to: uint) -> Option<(uint, uint)> {
        let set = *self
        charNextBack(haystack, to, func(c: char) -> bool { set.contains(&c) })
    }

    func prefixLen(&mut self, haystack: &string) -> Option<uint> {
        let set = *self
        charPrefix(haystack, func(c: char) -> bool { set.contains(&c) })
    }

    func suffixStart(&mut self, haystack: &string) -> Option<uint> {
        let set = *self
        charSuffix(haystack, func(c: char) -> bool { set.contains(&c) })
    }
}

/// A predicate matches the chars it holds for.
implement<F: FnMut(char) -> bool> Pattern for F {
    func nextMatch(&mut self, haystack: &string, from: uint) -> Option<(uint, uint)> {
        charNext(haystack, from, func(c: char) -> bool { self(c) })
    }

    func nextMatchBack(&mut self, haystack: &string, to: uint) -> Option<(uint, uint)> {
        charNextBack(haystack, to, func(c: char) -> bool { self(c) })
    }

    func prefixLen(&mut self, haystack: &string) -> Option<uint> {
        charPrefix(haystack, func(c: char) -> bool { self(c) })
    }

    func suffixStart(&mut self, haystack: &string) -> Option<uint> {
        charSuffix(haystack, func(c: char) -> bool { self(c) })
    }
}

/// Successive non-overlapping matches of a pattern, from the front and from
/// the back (Rust's searchers). An empty match is reported once per
/// position.
internal struct Matcher<a, P> {
    haystack: &a string
    pat: P
    /// The front search starts here.
    front: uint
    /// The back search ends here.
    back: uint
    /// Where the last empty match from the front was, plus one (0: none).
    emptyFront: uint
    /// Where the last empty match from the back was, plus one (0: none).
    emptyBack: uint
}

implement<a, P: Pattern> Matcher<a, P> {
    internal func new(haystack: &a string, pat: P) -> Matcher<a, P> {
        Matcher { haystack, pat, front: 0, back: haystack.len(), emptyFront: 0, emptyBack: 0 }
    }

    /// The next match from the front.
    internal func next(&mut self) -> Option<(uint, uint)> {
        loop {
            if self.front > self.back {
                return Option.None
            }
            let (s, e) = self.pat.nextMatch(self.haystack, self.front)?
            if e > self.back {
                return Option.None
            }
            if s == e {
                if self.emptyFront == s + 1 {
                    // Reported already: try one char on.
                    if s >= self.back {
                        return Option.None
                    }
                    let (_, n) = decodeAt(self.haystack.asBytes(), s)
                    self.front = s + n
                    continue
                }
                self.emptyFront = s + 1
            }
            self.front = e
            return Option.Some((s, e))
        }
    }

    /// The next match from the back.
    internal func nextBack(&mut self) -> Option<(uint, uint)> {
        loop {
            if self.back < self.front {
                return Option.None
            }
            let (s, e) = self.pat.nextMatchBack(self.haystack, self.back)?
            if s < self.front {
                return Option.None
            }
            if s == e {
                if self.emptyBack == e + 1 {
                    if e <= self.front {
                        return Option.None
                    }
                    let (_, start) = decodeBefore(self.haystack.asBytes(), e)
                    self.back = start
                    continue
                }
                self.emptyBack = e + 1
            }
            self.back = s
            return Option.Some((s, e))
        }
    }
}
