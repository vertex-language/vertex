// `Display` and `Debug` for the built-in types, references, slices,
// `Option`, `Result` and tuples up to 12 (Rust's `fmt/mod.rs` impls).

package fmt

import { Option } from "core/option"
import { fromRawParts } from "core/slice"
import { fromUtf8Unchecked, decodeAt, Str } from "core/str"
import { Result as CoreResult } from "core/result"
import { escapeDebugExt } from "core/char"

implement Display for bool {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.pad(if *self { "true" } else { "false" })?
    }
}

implement Debug for bool {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        Display.fmt(self, f)?
    }
}

implement Display for char {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        if f.width.isNone() && f.precision.isNone() {
            f.writeChar(*self)?
        } else {
            var buf: [uint8; 4] = [0, 0, 0, 0]
            f.pad(self.encodeUtf8(&mut buf))?
        }
    }
}

implement Debug for char {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.writeChar('\'')?
        escapeDebugExt(*self, true, false).writeTo(f)?
        f.writeChar('\'')?
    }
}

implement Display for Str {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.pad(self)?
    }
}

implement Debug for Str {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.writeChar('"')?
        let bytes = self.asBytes()
        var i: uint = 0
        var start: uint = 0
        while i < bytes.len() {
            let b = bytes[i]
            if b >= 0x20 && b < 0x7F && b != 34 && b != 92 {
                i += 1
                continue
            }
            let (c, n) = decodeAt(bytes, i)
            let esc = escapeDebugExt(c, false, true)
            if !esc.isItself(c) {
                f.writeStr(sub(self, start, i))?
                esc.writeTo(f)?
                start = i + n
            }
            i += n
        }
        f.writeStr(sub(self, start, bytes.len()))?
        f.writeChar('"')?
    }
}

implement<a, T: ?Sized + Display> Display for &a T {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        Display.fmt(*self, f)?
    }
}

implement<a, T: ?Sized + Debug> Debug for &a T {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        Debug.fmt(*self, f)?
    }
}

implement<a, T: ?Sized + Display> Display for &a mut T {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        Display.fmt(&**self, f)?
    }
}

implement<a, T: ?Sized + Debug> Debug for &a mut T {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        Debug.fmt(&**self, f)?
    }
}

implement Debug for () {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.pad("()")?
    }
}

implement Display for never {
    func fmt(&self, _f: &mut Formatter) -> error<Error> {
        *self
    }
}

implement Debug for never {
    func fmt(&self, _f: &mut Formatter) -> error<Error> {
        *self
    }
}

implement<T: Debug> Debug for [T] {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        var list = f.debugList()
        var i: uint = 0
        while i < self.len() {
            list.entry(&self[i])
            i += 1
        }
        list.finish()?
    }
}

implement<T: Debug, const N: uint> Debug for [T; N] {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        var list = f.debugList()
        var i: uint = 0
        while i < self.len() {
            list.entry(&self[i])
            i += 1
        }
        list.finish()?
    }
}

implement<T: Debug> Debug for Option<T> {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        match self {
            Option.Some(v) => f.debugTuple("Some").field(v).finish()?
            Option.None => f.writeStr("None")?
        }
    }
}

implement<T: Debug, E: Debug> Debug for CoreResult<T, E> {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        match self {
            CoreResult.Ok(v) => f.debugTuple("Ok").field(v).finish()?
            CoreResult.Err(e) => f.debugTuple("Err").field(e).finish()?
        }
    }
}

implement<A: Debug> Debug for (A,) {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.debugTuple("").field(&self.0).finish()?
    }
}

implement<A: Debug, B: Debug> Debug for (A, B) {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.debugTuple("").field(&self.0).field(&self.1).finish()?
    }
}

implement<A: Debug, B: Debug, C: Debug> Debug for (A, B, C) {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).finish()?
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug> Debug for (A, B, C, D) {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).finish()?
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug> Debug for (A, B, C, D, E) {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).finish()?
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug> Debug for (A, B, C, D, E, F) {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).finish()?
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug, G: Debug> Debug for (A, B, C, D, E, F, G) {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).field(&self.6).finish()?
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug, G: Debug, H: Debug> Debug for (A, B, C, D, E, F, G, H) {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).field(&self.6).field(&self.7).finish()?
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug, G: Debug, H: Debug, I: Debug> Debug for (A, B, C, D, E, F, G, H, I) {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).field(&self.6).field(&self.7).field(&self.8).finish()?
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug, G: Debug, H: Debug, I: Debug, J: Debug> Debug for (A, B, C, D, E, F, G, H, I, J) {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).field(&self.6).field(&self.7).field(&self.8).field(&self.9).finish()?
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug, G: Debug, H: Debug, I: Debug, J: Debug, K: Debug> Debug for (A, B, C, D, E, F, G, H, I, J, K) {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).field(&self.6).field(&self.7).field(&self.8).field(&self.9).field(&self.10).finish()?
    }
}

implement<A: Debug, B: Debug, C: Debug, D: Debug, E: Debug, F: Debug, G: Debug, H: Debug, I: Debug, J: Debug, K: Debug, L: Debug> Debug for (A, B, C, D, E, F, G, H, I, J, K, L) {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.debugTuple("").field(&self.0).field(&self.1).field(&self.2).field(&self.3).field(&self.4).field(&self.5).field(&self.6).field(&self.7).field(&self.8).field(&self.9).field(&self.10).field(&self.11).finish()?
    }
}

implement<T> Pointer for *const T {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtPointer(*self as uint, f)?
    }
}

implement<T> Pointer for *mut T {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtPointer(*self as uint, f)?
    }
}

implement<T> Debug for *const T {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtPointer(*self as uint, f)?
    }
}

implement<T> Debug for *mut T {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtPointer(*self as uint, f)?
    }
}

implement<a, T> Pointer for &a T {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        fmtPointer(*self as *const T as uint, f)?
    }
}

/// `0x…`, in lower-case hexadecimal (Rust's `pointer_fmt_inner`).
func fmtPointer(addr: uint, f: &mut Formatter) -> error<Error> {
    let oldFlags = f.flags
    f.flags = f.flags | 4
    let r = fmtRadix(addr as uint64, 16, false, "0x", f)
    f.flags = oldFlags
    r?
}
