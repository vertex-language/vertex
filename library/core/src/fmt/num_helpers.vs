// Writing integers' digits (Rust's `fmt/num.rs`). The impls for each
// integer type are in `num.vs`.

package fmt

import { fromRawParts } from "core/slice"
import { fromUtf8Unchecked } from "core/str"

/// Writes `n` in decimal, with `-` when `isNonnegative` is false.
public func fmtU64(n: uint64, isNonnegative: bool, f: &mut Formatter) -> error<Error> {
    var buf: [uint8; 20] = [0; 20]
    var curr: uint = 20
    var v = n
    loop {
        curr -= 1
        buf[curr] = (48 + v % 10) as uint8
        v = v / 10
        if v == 0 {
            break
        }
    }
    f.padIntegral(isNonnegative, "", digits(&buf, curr))?
}

/// Writes a 128-bit `n` in decimal.
public func fmtU128(n: uint128, isNonnegative: bool, f: &mut Formatter) -> error<Error> {
    var buf: [uint8; 39] = [0; 39]
    var curr: uint = 39
    var v = n
    loop {
        curr -= 1
        buf[curr] = (48 + v % 10) as uint8
        v = v / 10
        if v == 0 {
            break
        }
    }
    let s = unsafe { fromUtf8Unchecked(fromRawParts(buf.asPtr().add(curr), 39 - curr)) }
    f.padIntegral(isNonnegative, "", s)?
}

/// Writes `n` in base 2, 8 or 16, with `prefix` for `{:#…}`.
public func fmtRadix(n: uint64, base: uint64, upper: bool, prefix: &string, f: &mut Formatter) -> error<Error> {
    var buf: [uint8; 64] = [0; 64]
    var curr: uint = 64
    var v = n
    loop {
        curr -= 1
        let d = (v % base) as uint8
        buf[curr] = if d < 10 { 48 + d } else if upper { 55 + d } else { 87 + d }
        v = v / base
        if v == 0 {
            break
        }
    }
    let s = unsafe { fromUtf8Unchecked(fromRawParts(buf.asPtr().add(curr), 64 - curr)) }
    f.padIntegral(true, prefix, s)?
}

/// Writes a 128-bit `n` in base 2, 8 or 16.
public func fmtRadix128(n: uint128, base: uint128, upper: bool, prefix: &string, f: &mut Formatter) -> error<Error> {
    var buf: [uint8; 128] = [0; 128]
    var curr: uint = 128
    var v = n
    loop {
        curr -= 1
        let d = (v % base) as uint8
        buf[curr] = if d < 10 { 48 + d } else if upper { 55 + d } else { 87 + d }
        v = v / base
        if v == 0 {
            break
        }
    }
    let s = unsafe { fromUtf8Unchecked(fromRawParts(buf.asPtr().add(curr), 128 - curr)) }
    f.padIntegral(true, prefix, s)?
}

func digits(buf: &[uint8; 20], curr: uint) -> &string {
    unsafe { fromUtf8Unchecked(fromRawParts(buf.asPtr().add(curr), 20 - curr)) }
}
