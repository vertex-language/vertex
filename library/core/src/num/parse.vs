// Parsing integers from strings: `ParseIntError` and the helpers behind
// each integer type's `fromStrRadix` (generated into `int_impl.vs`).

package num

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { Error } from "core/error"

/// Why parsing an integer failed (Rust's `IntErrorKind`).
public enum IntErrorKind {
    /// The string was empty.
    Empty
    /// The string held something other than an optional sign and digits.
    InvalidDigit
    /// The number is larger than the type's maximum.
    PosOverflow
    /// The number is smaller than the type's minimum.
    NegOverflow
    /// The number was zero, for a type that can't be zero.
    Zero
}

implement Copy for IntErrorKind {}
implement Clone for IntErrorKind {
    func clone(&self) -> IntErrorKind { *self }
}

implement PartialEq for IntErrorKind {
    func eq(&self, other: &IntErrorKind) -> bool {
        kindIndex(*self) == kindIndex(*other)
    }
}
implement Eq for IntErrorKind {}

func kindIndex(k: IntErrorKind) -> uint8 {
    match k {
        IntErrorKind.Empty => 0
        IntErrorKind.InvalidDigit => 1
        IntErrorKind.PosOverflow => 2
        IntErrorKind.NegOverflow => 3
        IntErrorKind.Zero => 4
    }
}

implement Debug for IntErrorKind {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr(match *self {
            IntErrorKind.Empty => "Empty"
            IntErrorKind.InvalidDigit => "InvalidDigit"
            IntErrorKind.PosOverflow => "PosOverflow"
            IntErrorKind.NegOverflow => "NegOverflow"
            IntErrorKind.Zero => "Zero"
        })?
    }
}

/// The error from parsing an integer (`"x".parse<int32>()`,
/// `uint8.fromStrRadix`).
public struct ParseIntError {
    kind: IntErrorKind
}

implement ParseIntError {
    /// Why parsing failed.
    public func kind(&self) -> &IntErrorKind {
        &self.kind
    }
}

implement Clone for ParseIntError {
    func clone(&self) -> ParseIntError { ParseIntError { kind: self.kind } }
}

implement PartialEq for ParseIntError {
    func eq(&self, other: &ParseIntError) -> bool { self.kind == other.kind }
}
implement Eq for ParseIntError {}

implement Debug for ParseIntError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("ParseIntError { kind: ")?
        self.kind.fmt(f)?
        f.writeStr(" }")?
    }
}

implement Display for ParseIntError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr(match self.kind {
            IntErrorKind.Empty => "cannot parse integer from empty string"
            IntErrorKind.InvalidDigit => "invalid digit found in string"
            IntErrorKind.PosOverflow => "number too large to fit in target type"
            IntErrorKind.NegOverflow => "number too small to fit in target type"
            IntErrorKind.Zero => "number would be zero for non-zero type"
        })?
    }
}

implement Error for ParseIntError {}

func parseError(kind: IntErrorKind) -> ParseIntError {
    ParseIntError { kind }
}

@trackCaller
func checkRadix(radix: uint32) {
    if radix < 2 || radix > 36 {
        panic("fromStrRadix: radix must lie in the range `[2, 36]` - found {radix}")
    }
}

/// The value of the ASCII digit `b` (`0`–`9`, then `a`–`z` or `A`–`Z`), or
/// 99 when it isn't one.
func digitValue(b: uint8) -> uint32 {
    if b >= 48 && b <= 57 {
        (b - 48) as uint32
    } else if b >= 97 && b <= 122 {
        (b - 97) as uint32 + 10
    } else if b >= 65 && b <= 90 {
        (b - 65) as uint32 + 10
    } else {
        99
    }
}
