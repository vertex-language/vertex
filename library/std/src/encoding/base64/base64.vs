/// RFC 4648 Base64 encoding and decoding (`encoding/base64`).
package base64

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { Error } from "core/error"
import { Result } from "core/result"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"

/// Error returned when decoding an invalid Base64 string.
public enum DecodeError {
    /// Input length is invalid (`len % 4 == 1`).
    InvalidLength
    /// Input contained an invalid character `(byte, index)`.
    InvalidChar(uint8, uint)
    /// Padding (`=`) was malformed or non-canonical trailing bits were set.
    InvalidPadding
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
            (DecodeError.InvalidPadding, DecodeError.InvalidPadding) => true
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
            DecodeError.InvalidPadding => f.writeStr("DecodeError.InvalidPadding")
        }
    }
}
implement Display for DecodeError {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match self {
            DecodeError.InvalidLength => f.writeStr("invalid base64 length")
            DecodeError.InvalidChar(b, i) => write(f, "invalid base64 byte {:#x} at index {}", *b, *i)
            DecodeError.InvalidPadding => f.writeStr("invalid base64 padding")
        }
    }
}
implement Error for DecodeError {}

const STD_ALPHA: &static string = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
const URL_ALPHA: &static string = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

func encodeWith(bytes: &[uint8], alphabet: &[uint8], pad: bool) -> String {
    let n = bytes.len()
    var out: Vec<uint8> = Vec.withCapacity(((n + 2) / 3) * 4)
    var i: uint = 0
    while i + 3 <= n {
        let v: uint32 = ((bytes[i] as uint32) << 16) | ((bytes[i + 1] as uint32) << 8) | (bytes[i + 2] as uint32)
        out.push(alphabet[((v >> 18) & 0x3F) as uint])
        out.push(alphabet[((v >> 12) & 0x3F) as uint])
        out.push(alphabet[((v >> 6) & 0x3F) as uint])
        out.push(alphabet[(v & 0x3F) as uint])
        i += 3
    }
    let rem = n - i
    if rem == 1 {
        let v: uint32 = (bytes[i] as uint32) << 16
        out.push(alphabet[((v >> 18) & 0x3F) as uint])
        out.push(alphabet[((v >> 12) & 0x3F) as uint])
        if pad {
            out.push(61)
            out.push(61)
        }
    } else if rem == 2 {
        let v: uint32 = ((bytes[i] as uint32) << 16) | ((bytes[i + 1] as uint32) << 8)
        out.push(alphabet[((v >> 18) & 0x3F) as uint])
        out.push(alphabet[((v >> 12) & 0x3F) as uint])
        out.push(alphabet[((v >> 6) & 0x3F) as uint])
        if pad {
            out.push(61)
        }
    }
    String.fromUtf8(out).unwrap()
}

/// Encodes `bytes` using standard RFC 4648 Base64 with `=` padding.
public func encode(bytes: &[uint8]) -> String {
    encodeWith(bytes, STD_ALPHA.asBytes(), true)
}

/// Encodes `bytes` using standard RFC 4648 Base64 without `=` padding.
public func encodeNoPad(bytes: &[uint8]) -> String {
    encodeWith(bytes, STD_ALPHA.asBytes(), false)
}

/// Encodes `bytes` using URL-safe Base64 (`-_`) with `=` padding.
public func encodeUrl(bytes: &[uint8]) -> String {
    encodeWith(bytes, URL_ALPHA.asBytes(), true)
}

/// Encodes `bytes` using URL-safe Base64 (`-_`) without `=` padding.
public func encodeUrlNoPad(bytes: &[uint8]) -> String {
    encodeWith(bytes, URL_ALPHA.asBytes(), false)
}

func decodeChar(b: uint8, url: bool) -> int8 {
    if b >= 65 && b <= 90 {
        (b - 65) as int8
    } else if b >= 97 && b <= 122 {
        (b - 97 + 26) as int8
    } else if b >= 48 && b <= 57 {
        (b - 48 + 52) as int8
    } else if !url && b == 43 {
        62
    } else if !url && b == 47 {
        63
    } else if url && b == 45 {
        62
    } else if url && b == 95 {
        63
    } else {
        -1
    }
}

func decodeWith(s: &string, url: bool) -> Result<Vec<uint8>, DecodeError> {
    let raw = s.asBytes()
    var end = raw.len()
    if end == 0 {
        return Result.Ok(Vec.new())
    }
    var padCount: uint = 0
    if raw[end - 1] == 61 {
        if (end % 4) != 0 {
            return Result.Err(DecodeError.InvalidPadding)
        }
        padCount = 1
        end -= 1
        if end > 0 && raw[end - 1] == 61 {
            padCount = 2
            end -= 1
        }
    }
    if (end % 4) == 1 {
        return Result.Err(DecodeError.InvalidLength)
    }
    var out: Vec<uint8> = Vec.withCapacity((end / 4) * 3 + 2)
    var i: uint = 0
    while i + 4 <= end {
        let a = decodeChar(raw[i], url)
        if a < 0 { return Result.Err(DecodeError.InvalidChar(raw[i], i)) }
        let b = decodeChar(raw[i + 1], url)
        if b < 0 { return Result.Err(DecodeError.InvalidChar(raw[i + 1], i + 1)) }
        let c = decodeChar(raw[i + 2], url)
        if c < 0 { return Result.Err(DecodeError.InvalidChar(raw[i + 2], i + 2)) }
        let d = decodeChar(raw[i + 3], url)
        if d < 0 { return Result.Err(DecodeError.InvalidChar(raw[i + 3], i + 3)) }
        let v: uint32 = ((a as uint32) << 18) | ((b as uint32) << 12) | ((c as uint32) << 6) | (d as uint32)
        out.push(((v >> 16) & 0xFF) as uint8)
        out.push(((v >> 8) & 0xFF) as uint8)
        out.push((v & 0xFF) as uint8)
        i += 4
    }
    let rem = end - i
    if rem == 2 {
        if padCount != 0 && padCount != 2 {
            return Result.Err(DecodeError.InvalidPadding)
        }
        let a = decodeChar(raw[i], url)
        if a < 0 { return Result.Err(DecodeError.InvalidChar(raw[i], i)) }
        let b = decodeChar(raw[i + 1], url)
        if b < 0 { return Result.Err(DecodeError.InvalidChar(raw[i + 1], i + 1)) }
        if (b & 0x0F) != 0 {
            return Result.Err(DecodeError.InvalidPadding)
        }
        out.push((((a as uint32) << 2) | ((b as uint32) >> 4)) as uint8)
    } else if rem == 3 {
        if padCount != 0 && padCount != 1 {
            return Result.Err(DecodeError.InvalidPadding)
        }
        let a = decodeChar(raw[i], url)
        if a < 0 { return Result.Err(DecodeError.InvalidChar(raw[i], i)) }
        let b = decodeChar(raw[i + 1], url)
        if b < 0 { return Result.Err(DecodeError.InvalidChar(raw[i + 1], i + 1)) }
        let c = decodeChar(raw[i + 2], url)
        if c < 0 { return Result.Err(DecodeError.InvalidChar(raw[i + 2], i + 2)) }
        if (c & 0x03) != 0 {
            return Result.Err(DecodeError.InvalidPadding)
        }
        let v: uint32 = ((a as uint32) << 10) | ((b as uint32) << 4) | ((c as uint32) >> 2)
        out.push(((v >> 8) & 0xFF) as uint8)
        out.push((v & 0xFF) as uint8)
    }
    Result.Ok(out)
}

/// Decodes standard Base64 (with or without `=` padding) into bytes.
public func decode(s: &string) -> Result<Vec<uint8>, DecodeError> {
    decodeWith(s, false)
}

/// Decodes URL-safe Base64 (`-_`, with or without `=` padding) into bytes.
public func decodeUrl(s: &string) -> Result<Vec<uint8>, DecodeError> {
    decodeWith(s, true)
}
