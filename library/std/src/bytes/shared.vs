// Shared, sliceable byte buffers (the `bytes` crate's `Bytes` and
// `BytesMut`): `Bytes` is an immutable view that clones and slices
// without copying, and `ByteBuffer` is a growable buffer whose filled
// part `freeze`s into one.

package bytes

import { AtomicUint, Ordering, fence } from "core/sync/atomic"
import { Bound, RangeBounds } from "core/ops"
import { Box } from "alloc/boxed"
import { Vec } from "alloc/vec"
import { Formatter, Error as FmtError } from "core/fmt"

/// The allocation `Bytes` and `ByteBuffer` handles share. Each handle owns
/// a disjoint range of it, and the last one to drop frees it.
struct Shared {
    buf: Vec<uint8>
    refs: AtomicUint
}

func newShared(buf: Vec<uint8>) -> *mut Shared {
    Box.intoRaw(Box.new(Shared { buf, refs: AtomicUint.new(1) }))
}

func retain(s: *mut Shared) {
    if !s.isNull() {
        let _ = unsafe { (*s).refs.fetchAdd(1, Ordering.Relaxed) }
    }
}

func release(s: *mut Shared) {
    if !s.isNull() && unsafe { (*s).refs.fetchSub(1, Ordering.Release) } == 1 {
        fence(Ordering.Acquire)
        let _ = unsafe { Box.fromRaw(s) }
    }
}

/// Whether this is the only handle, so the whole allocation is its own.
func isUnique(s: *mut Shared) -> bool {
    !s.isNull() && unsafe { (*s).refs.load(Ordering.Acquire) } == 1
}

func base(s: *mut Shared) -> *mut uint8 {
    unsafe { (*s).buf.asMutPtr() }
}

func allocated(s: *mut Shared) -> uint {
    unsafe { (*s).buf.capacity() }
}

/// `range` as `start..end` within `len` bytes.
func bounds<R: RangeBounds<uint>>(range: &R, len: uint) -> (uint, uint) {
    let start = match range.startBound() {
        Bound.Included(s) => *s
        Bound.Excluded(s) => *s + 1
        Bound.Unbounded => 0
    }
    let end = match range.endBound() {
        Bound.Included(e) => *e + 1
        Bound.Excluded(e) => *e
        Bound.Unbounded => len
    }
    if start > end {
        panic("range start must not be greater than end: {start} <= {end}")
    }
    if end > len {
        panic("range end out of bounds: {end} <= {len}")
    }
    (start, end)
}

/// Writes `bytes` as a byte string literal, `b"GET / \r\n\x00"`, as the
/// `bytes` crate's `Debug` does.
func debugBytes(bytes: &[uint8], f: &mut Formatter) -> error<FmtError> {
    let hex = "0123456789abcdef".asBytes()
    f.writeStr("b\"")?
    for b in bytes.iter() {
        let c = *b
        if c == 0x0a {
            f.writeStr("\\n")?
        } else if c == 0x0d {
            f.writeStr("\\r")?
        } else if c == 0x09 {
            f.writeStr("\\t")?
        } else if c == 0x5c || c == 0x22 {
            f.writeChar('\\')?
            f.writeChar(c as char)?
        } else if c >= 0x20 && c < 0x7f {
            f.writeChar(c as char)?
        } else {
            f.writeStr("\\x")?
            f.writeChar(hex[(c >> 4) as uint] as char)?
            f.writeChar(hex[(c & 0xf) as uint] as char)?
        }
    }
    f.writeChar('"')?
}
