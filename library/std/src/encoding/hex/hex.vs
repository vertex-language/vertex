/// RFC 4648 hexadecimal encoding and decoding (`encoding/hex`).
package hex

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { Error } from "core/error"
import { Result } from "core/result"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"

/// Error returned when decoding an invalid hexadecimal string.
public enum DecodeError {
    /// Input had an odd number of hex characters.
    InvalidLength
    /// Input contained a non-hex byte `(byte, index)`.
    InvalidChar(uint8, uint)
}

implement Copy for DecodeError {}
implement Clone for DecodeError {
    func clone(&self) -> DecodeError { *self }
}
implement PartialEq for DecodeError {
    func eq(&self, other: &DecodeError) -> bool {
        match (self, other) {
            (DecodeError.InvalidLength, DecodeError.InvalidLength) => true
            (DecodeError.InvalidChar(b1, i1), DecodeError.InvalidChar(b2, i2)) => *b1 == *b2 && *i1 == *i2
            _ => false
        }
    }
}
implement Eq for DecodeError {}
implement Debug for DecodeError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match self {
            DecodeError.InvalidLength => f.writeStr("DecodeError.InvalidLength")
            DecodeError.InvalidChar(b, i) => write(f, "DecodeError.InvalidChar({:#x}, {})", *b, *i)
        }
    }
}
implement Display for DecodeError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match self {
            DecodeError.InvalidLength => f.writeStr("invalid hex length: odd number of digits")
            DecodeError.InvalidChar(b, i) => write(f, "invalid hex byte {:#x} at index {}", *b, *i)
        }
    }
}
implement Error for DecodeError {}

const LOWER: [uint8; 16] = [
    48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 97, 98, 99, 100, 101, 102
]
const UPPER: [uint8; 16] = [
    48, 49, 50, 51, 52, 53, 54, 55, 56, 57, 65, 66, 67, 68, 69, 70
]

func encodeWith(bytes: &[uint8], table: &[uint8; 16]) -> String {
    var out: Vec<uint8> = Vec.withCapacity(bytes.len() * 2)
    var i: uint = 0
    while i < bytes.len() {
        let b = bytes[i]
        out.push(table[((b >> 4) & 0x0F) as uint])
        out.push(table[(b & 0x0F) as uint])
        i += 1
    }
    String.fromUtf8(out).unwrap()
}

/// Encodes `bytes` as lowercase hexadecimal.
public func encode(bytes: &[uint8]) -> String {
    encodeWith(bytes, &LOWER)
}

/// Encodes `bytes` as uppercase hexadecimal.
public func encodeUpper(bytes: &[uint8]) -> String {
    encodeWith(bytes, &UPPER)
}

func nibble(b: uint8) -> int8 {
    if b >= 48 && b <= 57 {
        (b - 48) as int8
    } else if b >= 97 && b <= 102 {
        (b - 97 + 10) as int8
    } else if b >= 65 && b <= 70 {
        (b - 65 + 10) as int8
    } else {
        -1
    }
}

/// Decodes a hexadecimal string (lowercase or uppercase) into bytes.
public func decode(s: &string) -> Result<Vec<uint8>, DecodeError> {
    let raw = s.asBytes()
    let len = raw.len()
    if (len & 1) != 0 {
        return Result.Err(DecodeError.InvalidLength)
    }
    var out: Vec<uint8> = Vec.withCapacity(len / 2)
    var i: uint = 0
    while i < len {
        let hi = nibble(raw[i])
        if hi < 0 {
            return Result.Err(DecodeError.InvalidChar(raw[i], i))
        }
        let lo = nibble(raw[i + 1])
        if lo < 0 {
            return Result.Err(DecodeError.InvalidChar(raw[i + 1], i + 1))
        }
        out.push((((hi as uint8) << 4) | (lo as uint8)))
        i += 2
    }
    Result.Ok(out)
}
