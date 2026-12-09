// Lookups in the Unicode tables of `unicode_data.vs`, for `char`'s methods
// (Rust's `core/unicode`).

package unicode

import { transmute } from "core/intrinsics"

/// Whether `c` is in one of `table`'s inclusive ranges, by binary search.
func inRanges(table: &[uint32], c: uint32) -> bool {
    var lo: uint = 0
    var hi = table.len() / 2
    while lo < hi {
        let mid = (lo + hi) / 2
        if c < table[2 * mid] {
            hi = mid
        } else if c > table[2 * mid + 1] {
            lo = mid + 1
        } else {
            return true
        }
    }
    false
}

/// Whether `c` has the `Alphabetic` property.
internal func isAlphabetic(c: char) -> bool {
    inRanges(&ALPHABETIC, c as uint32)
}

/// Whether `c` has the `Lowercase` property.
internal func isLowercase(c: char) -> bool {
    inRanges(&LOWERCASE, c as uint32)
}

/// Whether `c` has the `Uppercase` property.
internal func isUppercase(c: char) -> bool {
    inRanges(&UPPERCASE, c as uint32)
}

/// Whether `c` has the `White_Space` property.
internal func isWhiteSpace(c: char) -> bool {
    inRanges(&WHITE_SPACE, c as uint32)
}

/// Whether `c` is in general category `Nd`, `Nl` or `No`.
internal func isNumeric(c: char) -> bool {
    inRanges(&NUMERIC, c as uint32)
}

/// Whether `char.escapeDebug` writes `c` as `\u{…}`: it isn't printable, or
/// it's a grapheme extender.
internal func needsUnicodeEscape(c: char) -> bool {
    inRanges(&ESCAPE_DEBUG, c as uint32)
}

/// The case mapping of `c` in `keys`, `values` and `multi`: one to three
/// characters, the unused ones `'\0'`.
func caseMap(c: char, keys: &[uint32], values: &[uint32], multi: &[uint32]) -> [char; 3] {
    let code = c as uint32
    var lo: uint = 0
    var hi = keys.len()
    while lo < hi {
        let mid = (lo + hi) / 2
        if code < keys[mid] {
            hi = mid
        } else if code > keys[mid] {
            lo = mid + 1
        } else {
            let v = values[mid]
            if v & 0x80000000 == 0 {
                return [unsafe { transmute<uint32, char>(v) }, '\0', '\0']
            }
            let i = ((v & 0x7FFFFFFF) * 3) as uint
            return unsafe {
                [transmute<uint32, char>(multi[i]), transmute<uint32, char>(multi[i + 1]), transmute<uint32, char>(multi[i + 2])]
            }
        }
    }
    [c, '\0', '\0']
}

/// The lowercase of `c`: one to three characters, the unused ones `'\0'`.
internal func toLower(c: char) -> [char; 3] {
    if (c as uint32) < 128 {
        let b = c as uint8
        return [(if b >= 65 && b <= 90 { b + 32 } else { b }) as char, '\0', '\0']
    }
    caseMap(c, &LOWERCASE_KEYS, &LOWERCASE_VALUES, &LOWERCASE_MULTI)
}

/// The uppercase of `c`: one to three characters, the unused ones `'\0'`.
internal func toUpper(c: char) -> [char; 3] {
    if (c as uint32) < 128 {
        let b = c as uint8
        return [(if b >= 97 && b <= 122 { b - 32 } else { b }) as char, '\0', '\0']
    }
    caseMap(c, &UPPERCASE_KEYS, &UPPERCASE_VALUES, &UPPERCASE_MULTI)
}

/// Whether `c` has the `Case_Ignorable` property. For `alloc`'s
/// `toLowercase`; Rust's `core::unicode::Case_Ignorable`, unstable there.
public func isCaseIgnorable(c: char) -> bool {
    inRanges(&CASE_IGNORABLE, c as uint32)
}

/// Whether `c` has the `Cased` property (asked only of characters that
/// aren't `Case_Ignorable`). For `alloc`'s `toLowercase`; Rust's
/// `core::unicode::Cased`, unstable there.
public func isCased(c: char) -> bool {
    inRanges(&CASED, c as uint32)
}
