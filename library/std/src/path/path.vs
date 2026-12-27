/// Cross-platform filesystem path manipulation (`std/path`).
package path

import { Option } from "core/option"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Deref } from "core/ops"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { Str } from "core/str"
import { String } from "alloc/string"
import { cStringBytes } from "std/io"
@cfg(target_os = "windows")
import { cStrToString } from "std/io"
@cfg(target_os = "windows")
import "std/sys"

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func access(path: *const uint8, mode: c_int) -> c_int
}

/// Windows: whether `path` (UTF-8, NUL-terminated) exists, as `access(path,
/// F_OK)`; other modes are not checked.
@cfg(target_os = "windows")
unsafe func access(path: *const uint8, mode: c_int) -> c_int {
    let wide = sys.toWide(unsafe { cStrToString(path) }.asStr())
    if unsafe { sys.GetFileAttributesW(wide.asPtr()) } == 0xFFFF_FFFF { -1 } else { 0 }
}

/// The separator `push` and `join` put between components.
@cfg(not(target_os = "windows"))
public const MAIN_SEPARATOR: char = '/'
@cfg(target_os = "windows")
public const MAIN_SEPARATOR: char = '\\'

/// Whether `b` separates components: `/`, and on Windows `\` too.
@cfg(not(target_os = "windows"))
public func isSeparator(b: uint8) -> bool { b == 47 }
@cfg(target_os = "windows")
public func isSeparator(b: uint8) -> bool { b == 47 || b == 92 }

/// The length of the Windows prefix `s` starts with: a drive (`C:`), or a
/// UNC or device share (`\\server\share`, `\\?\C:`). 0 on other systems.
@cfg(not(target_os = "windows"))
func prefixLen(s: &string) -> uint { 0 }

@cfg(target_os = "windows")
func prefixLen(s: &string) -> uint {
    let b = s.asBytes()
    if b.len() >= 2 && b[1] == 58 && ((b[0] >= 65 && b[0] <= 90) || (b[0] >= 97 && b[0] <= 122)) {
        return 2
    }
    if b.len() >= 2 && isSeparator(b[0]) && isSeparator(b[1]) {
        // Two components after the leading pair: server and share.
        var i: uint = 2
        var parts = 0
        while parts < 2 {
            while i < b.len() && !isSeparator(b[i]) {
                i += 1
            }
            parts += 1
            if parts < 2 && i < b.len() {
                i += 1
            }
        }
        return i
    }
    0
}

/// Where the path's root ends: after the prefix, and after the separator
/// that follows it if there is one.
func rootEnd(s: &string) -> uint {
    let p = prefixLen(s)
    if s.len() > p && isSeparator(s.asBytes()[p]) { p + 1 } else { p }
}

/// The index of the last separator in `s` at or after `from`.
func lastSeparator(s: &string, from: uint) -> Option<uint> {
    let b = s.asBytes()
    var i = b.len()
    while i > from {
        i -= 1
        if isSeparator(b[i]) {
            return Option.Some(i)
        }
    }
    Option.None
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

    /// Returns `true` if the path starts with a root separator (`/`); on
    /// Windows, with a drive and a separator (`C:\`) or a UNC share.
    @cfg(not(target_os = "windows"))
    public func isAbsolute(&self) -> bool {
        self.inner.asStr().startsWith("/")
    }

    @cfg(target_os = "windows")
    public func isAbsolute(&self) -> bool {
        let s = self.inner.asStr()
        let b = s.asBytes()
        let p = prefixLen(s)
        if p > 2 {
            return true
        }
        p == 2 && b.len() > 2 && isSeparator(b[2])
    }

    /// Returns `true` if the path is not absolute.
    public func isRelative(&self) -> bool {
        !self.isAbsolute()
    }

    /// Appends `component` to this path in place. If `component` is absolute, it replaces `self`.
    public func push(&mut self, component: &string) {
        if rootEnd(component) > 0 {
            self.inner = String.from(component)
            return
        }
        if component.isEmpty() {
            return
        }
        let b = self.inner.asBytes()
        if !b.isEmpty() && !isSeparator(b[b.len() - 1]) && !(b.len() == prefixLen(self.inner.asStr())) {
            self.inner.push(MAIN_SEPARATOR)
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
        let root = rootEnd(s)
        if s.len() == root {
            return Option.None
        }
        match lastSeparator(s, root) {
            Option.None => Option.Some(&s[..root])
            Option.Some(idx) => Option.Some(&s[..idx])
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
        let root = rootEnd(s)
        if s.len() == root {
            return Option.None
        }
        let start = match lastSeparator(s, root) {
            Option.None => {
                if root == 0 {
                    return Option.Some(s)
                }
                root
            }
            Option.Some(idx) => idx + 1
        }
        let tail = &s[start..]
        if tail.isEmpty() || tail == "." || tail == ".." {
            Option.None
        } else {
            Option.Some(tail)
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
                            Option.Some(&name[..idx])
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
                            Option.Some(&name[idx + 1..])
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
    /// The rest of the path is kept as written, separators included, as
    /// Rust's `with_extension` does.
    public func withExtension(&self, ext: &string) -> Path {
        let (name, stem) = match (self.fileName(), self.fileStem()) {
            (Option.Some(n), Option.Some(st)) => (n, st)
            _ => return Path { inner: self.inner.clone() }
        }
        // The file name ends the path, but for trailing separators.
        let stemEnd = trimTrailingSlashes(self.inner.asStr()).len() - name.len() + stem.len()
        var out = String.from(&self.inner.asStr()[..stemEnd])
        if !ext.isEmpty() {
            out.push('.')
            out.pushStr(ext)
        }
        Path.from(out.asStr())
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
    let root = rootEnd(s)
    let keep = if root > 1 { root } else { 1 }
    while end > keep && isSeparator(bytes[end - 1]) {
        end -= 1
    }
    &s[..end]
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
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr(self.inner.asStr())?
    }
}

implement Debug for Path {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        Debug.fmt(&self.inner, f)?
    }
}
