//! `Display` and `Debug` for the built-in types, references, slices,
//! `Option`, `Result` and tuples up to 12 (Rust's `fmt/mod.rs` impls).

package fmt

import { Option } from "core/option"
import { fromRawParts } from "core/slice"
import { fromUtf8Unchecked } from "core/str"
import { Result as CoreResult } from "core/result"

implement Display for bool {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.pad(if *self { "true" } else { "false" })
    }
}

implement Debug for bool {
    func fmt(&self, f: &mut Formatter) -> Result {
        Display.fmt(self, f)
    }
}

implement Display for char {
    func fmt(&self, f: &mut Formatter) -> Result {
        if f.width.isNone() && f.precision.isNone() {
            f.writeChar(*self)
        } else {
            var buf: [uint8; 4] = [0, 0, 0, 0]
            let n = encodeUtf8(*self, &mut buf)
            f.pad(unsafe { fromUtf8Unchecked(fromRawParts(buf.asPtr(), n)) })
        }
    }
}

implement Debug for char {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.writeChar('\'')?
        writeEscaped(f, *self, '\'')?
        f.writeChar('\'')
    }
}

/// Writes `c` as it appears in a literal quoted with `quote`.
func writeEscaped(f: &mut Formatter, c: char, quote: char) -> Result {
    match c {
        '\t' => f.writeStr("\\t")
        '\r' => f.writeStr("\\r")
        '\n' => f.writeStr("\\n")
        '\\' => f.writeStr("\\\\")
        '\0' => f.writeStr("\\0")
        _ if c == quote => {
            f.writeChar('\\')?
            f.writeChar(c)
        }
        _ => f.writeChar(c)
    }
}

implement<a> Display for &a string {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.pad(*self)
    }
}

implement<a> Debug for &a string {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.writeChar('"')?
        let bytes = self.asBytes()
        var i: uint = 0
        var start: uint = 0
        while i < bytes.len() {
            let b = bytes[i]
            let esc = b == 9 || b == 13 || b == 10 || b == 92 || b == 0 || b == 34
            if esc {
                f.writeStr(sub(*self, start, i))?
                writeEscaped(f, b as char, '"')?
                start = i + 1
            }
            i += 1
        }
        f.writeStr(sub(*self, start, bytes.len()))?
        f.writeChar('"')
    }
}

implement<a, T: Display> Display for &a T {
    func fmt(&self, f: &mut Formatter) -> Result {
        Display.fmt(*self, f)
    }
}

implement<a, T: Debug> Debug for &a T {
    func fmt(&self, f: &mut Formatter) -> Result {
        Debug.fmt(*self, f)
    }
}

implement<a, T: Display> Display for &a mut T {
    func fmt(&self, f: &mut Formatter) -> Result {
        Display.fmt(&**self, f)
    }
}

implement<a, T: Debug> Debug for &a mut T {
    func fmt(&self, f: &mut Formatter) -> Result {
        Debug.fmt(&**self, f)
    }
}

implement Debug for () {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.pad("()")
    }
}

implement Display for never {
    func fmt(&self, _f: &mut Formatter) -> Result {
        *self
    }
}

implement Debug for never {
    func fmt(&self, _f: &mut Formatter) -> Result {
        *self
    }
}

implement<T: Debug> Debug for [T] {
    func fmt(&self, f: &mut Formatter) -> Result {
        var list = f.debugList()
        var i: uint = 0
        while i < self.len() {
            list.entry(&self[i])
            i += 1
        }
        list.finish()
    }
}

implement<T: Debug, const N: uint> Debug for [T; N] {
    func fmt(&self, f: &mut Formatter) -> Result {
        var list = f.debugList()
        var i: uint = 0
        while i < self.len() {
            list.entry(&self[i])
            i += 1
        }
        list.finish()
    }
}

implement<T: Debug> Debug for Option<T> {
    func fmt(&self, f: &mut Formatter) -> Result {
        match self {
            Option.Some(v) => f.debugTuple("Some").field(v).finish()
            Option.None => f.writeStr("None")
        }
    }
}

implement<T: Debug, E: Debug> Debug for CoreResult<T, E> {
    func fmt(&self, f: &mut Formatter) -> Result {
        match self {
            CoreResult.Ok(v) => f.debugTuple("Ok").field(v).finish()
            CoreResult.Err(e) => f.debugTuple("Err").field(e).finish()
        }
    }
}

implement<A: Debug> Debug for (A,) {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.debugTuple("").field(&self.0).finish()
    }
}

implement<A: Debug, B: Debug> Debug for (A, B) {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.debugTuple("").field(&self.0).field(&self.1).finish()
    }
}

implement<A: Debug, B: Debug, C: Debug> Debug for (A, B, C) {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).finish()
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug> Debug for (A, B, C, D) {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).finish()
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug> Debug for (A, B, C, D, E) {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).finish()
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug> Debug for (A, B, C, D, E, F) {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).finish()
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug, G: Debug> Debug for (A, B, C, D, E, F, G) {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).field(&self.6).finish()
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug, G: Debug, H: Debug> Debug for (A, B, C, D, E, F, G, H) {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).field(&self.6).field(&self.7).finish()
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug, G: Debug, H: Debug, I: Debug> Debug for (A, B, C, D, E, F, G, H, I) {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).field(&self.6).field(&self.7).field(&self.8).finish()
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug, G: Debug, H: Debug, I: Debug, J: Debug> Debug for (A, B, C, D, E, F, G, H, I, J) {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).field(&self.6).field(&self.7).field(&self.8).field(&self.9).finish()
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug, G: Debug, H: Debug, I: Debug, J: Debug, K: Debug> Debug for (A, B, C, D, E, F, G, H, I, J, K) {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).field(&self.6).field(&self.7).field(&self.8).field(&self.9).field(&self.10).finish()
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug, G: Debug, H: Debug, I: Debug, J: Debug, K: Debug, L: Debug> Debug for (A, B, C, D, E, F, G, H, I, J, K, L) {
    func fmt(&self, f: &mut Formatter) -> Result {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).field(&self.6).field(&self.7).field(&self.8).field(&self.9).field(&self.10).field(&self.11).finish()
    }
}

implement<T> Pointer for *const T {
    func fmt(&self, f: &mut Formatter) -> Result {
        fmtPointer(*self as uint, f)
    }
}

implement<T> Pointer for *mut T {
    func fmt(&self, f: &mut Formatter) -> Result {
        fmtPointer(*self as uint, f)
    }
}

implement<a, T> Pointer for &a T {
    func fmt(&self, f: &mut Formatter) -> Result {
        fmtPointer(*self as *const T as uint, f)
    }
}

/// `0x…`, in lower-case hexadecimal (Rust's `pointer_fmt_inner`).
func fmtPointer(addr: uint, f: &mut Formatter) -> Result {
    let oldFlags = f.flags
    f.flags = f.flags | 4
    let r = fmtRadix(addr as uint64, 16, false, "0x", f)
    f.flags = oldFlags
    r
}
