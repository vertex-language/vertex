//! Cross-platform filesystem path manipulation (`std/path`).

package path

import { Option } from "core/option"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Deref } from "core/ops"
import { Debug, Display, Formatter, Result as FmtResult } from "core/fmt"
import { Str } from "core/str"
import { String } from "alloc/string"
import { cStringBytes } from "std/io"

unsafe extern "C" {
    func access(path: *const uint8, mode: c_int) -> c_int
}

/// An owned, UTF-8 filesystem path (combines Rust's `Path` and `PathBuf`).
public struct Path {
    inner: string
}

/// Rust-compatible alias for `Path`.
public type PathBuf = Path

implement Path {
    /// Creates an empty `Path`.
    public func new() -> Path {
        Path { inner: String.new() }
    }

    /// Creates a `Path` from a string slice.
    public func from(s: &string) -> Path {
        Path { inner: String.from(s) }
    }

    /// Creates a `Path` by taking ownership of a `string`.
    public func fromString(s: string) -> Path {
        Path { inner: s }
    }

    /// Returns the underlying UTF-8 path string slice.
    public func asStr(&self) -> &string {
        self.inner.asStr()
    }

    /// Consumes the `Path`, yielding its underlying `string`.
    public func intoString(self) -> string {
        self.inner
    }

    /// Returns `true` if the path is empty.
    public func isEmpty(&self) -> bool {
        self.inner.isEmpty()
    }

    /// Returns `true` if the path starts with a root separator (`/`).
    public func isAbsolute(&self) -> bool {
        self.inner.asStr().startsWith("/")
    }

    /// Returns `true` if the path is not absolute.
    public func isRelative(&self) -> bool {
        !self.isAbsolute()
    }

    /// Appends `component` to this path in place. If `component` is absolute, it replaces `self`.
    public func push(&mut self, component: &string) {
        if component.startsWith("/") {
            self.inner = String.from(component)
            return
        }
        if component.isEmpty() {
            return
        }
        if !self.inner.isEmpty() && !self.inner.asStr().endsWith("/") {
            self.inner.push('/')
        }
        self.inner.pushStr(component)
    }

    /// Creates a new `Path` with `component` adjoined to `self`.
    public func join(&self, component: &string) -> Path {
        var out = Path { inner: self.inner.clone() }
        out.push(component)
        out
    }

    /// Returns the path without its final component, if there is one.
    public func parent<a>(&a self) -> Option<&a string> {
        let s = trimTrailingSlashes(self.inner.asStr())
        if s.isEmpty() || s == "/" {
            return Option.None
        }
        match s.rfind("/") {
            Option.None => Option.Some("")
            Option.Some(0) => Option.Some("/")
            Option.Some(idx) => Option.Some(s.slice(0, idx))
        }
    }

    /// Truncates `self` to its parent, returning `false` if there was no parent.
    public func pop(&mut self) -> bool {
        match self.parent() {
            Option.Some(p) => {
                let next = String.from(p)
                self.inner = next
                true
            }
            Option.None => false
        }
    }

    /// Returns the final component of the path, if there is one.
    public func fileName<a>(&a self) -> Option<&a string> {
        let s = trimTrailingSlashes(self.inner.asStr())
        if s.isEmpty() || s == "/" {
            return Option.None
        }
        match s.rfind("/") {
            Option.None => Option.Some(s)
            Option.Some(idx) => {
                let tail = s.slice(idx + 1, s.len())
                if tail.isEmpty() || tail == "." || tail == ".." {
                    Option.None
                } else {
                    Option.Some(tail)
                }
            }
        }
    }

    /// Extracts the stem (non-extension) portion of `fileName`.
    public func fileStem<a>(&a self) -> Option<&a string> {
        match self.fileName() {
            Option.None => Option.None
            Option.Some(name) => {
                match name.rfind(".") {
                    Option.Some(idx) => {
                        if idx == 0 {
                            Option.Some(name)
                        } else {
                            Option.Some(name.slice(0, idx))
                        }
                    }
                    Option.None => Option.Some(name)
                }
            }
        }
    }

    /// Extracts the extension of `fileName`, without the leading dot.
    public func extension<a>(&a self) -> Option<&a string> {
        match self.fileName() {
            Option.None => Option.None
            Option.Some(name) => {
                match name.rfind(".") {
                    Option.Some(idx) => {
                        if idx == 0 || idx + 1 >= name.len() {
                            Option.None
                        } else {
                            Option.Some(name.slice(idx + 1, name.len()))
                        }
                    }
                    Option.None => Option.None
                }
            }
        }
    }

    /// Returns a new `Path` with the file name replaced by `name`.
    public func withFileName(&self, name: &string) -> Path {
        match self.parent() {
            Option.Some(p) => {
                if p.isEmpty() {
                    Path.from(name)
                } else {
                    Path.from(p).join(name)
                }
            }
            Option.None => Path.from(name)
        }
    }

    /// Returns a new `Path` with the extension replaced by `ext` (or removed if `ext` is empty).
    public func withExtension(&self, ext: &string) -> Path {
        match self.fileStem() {
            Option.None => Path { inner: self.inner.clone() }
            Option.Some(stem) => {
                var newName = String.from(stem)
                if !ext.isEmpty() {
                    newName.push('.')
                    newName.pushStr(ext)
                }
                self.withFileName(newName.asStr())
            }
        }
    }

    /// Returns `true` if this path currently exists on the filesystem.
    public func existsBlocking(&self) -> bool {
        let cpath = cStringBytes(self.inner.asStr())
        unsafe { access(cpath.asPtr(), 0) == 0 }
    }
}

func trimTrailingSlashes<a>(s: &a string) -> &a string {
    var end = s.len()
    let bytes = s.asBytes()
    while end > 1 && bytes[end - 1] == 47 {
        end -= 1
    }
    s.slice(0, end)
}

implement Default for Path {
    func default() -> Path { Path.new() }
}

implement Clone for Path {
    func clone(&self) -> Path { Path { inner: self.inner.clone() } }
}

implement PartialEq for Path {
    func eq(&self, other: &Path) -> bool { self.inner == other.inner }
}

implement Eq for Path {}

implement PartialOrd for Path {
    func partialCmp(&self, other: &Path) -> Option<Ordering> {
        self.inner.partialCmp(&other.inner)
    }
}

implement Ord for Path {
    func cmp(&self, other: &Path) -> Ordering {
        self.inner.cmp(&other.inner)
    }
}

implement Hash for Path {
    func hash<H: Hasher>(&self, state: &mut H) {
        self.inner.asStr().hash(state)
    }
}

implement Deref for Path {
    type Target = Str
    func deref(&self) -> &Str { self.inner.deref() }
}

implement Display for Path {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr(self.inner.asStr())
    }
}

implement Debug for Path {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        Debug.fmt(&self.inner, f)
    }
}
