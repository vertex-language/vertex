// Helpers for `Debug` impls (Rust's `fmt::builders`): `debugStruct`,
// `debugTuple` and `debugList`, with `{:#?}` printing one entry per line.

package fmt

import { Option } from "core/option"
import { fromRawParts } from "core/slice"
import { fromUtf8Unchecked } from "core/str"
import { IntoIterator, Iterator } from "core/iter"

/// A writer that indents every line by four spaces (Rust's `PadAdapter`),
/// for `{:#?}`.
struct PadAdapter<a> {
    out: &a mut dyn Write
    onNewline: bool
}

implement<a> Write for PadAdapter<a> {
    func writeStr(&mut self, s: &string) -> error<Error> {
        let bytes = s.asBytes()
        var start: uint = 0
        var i: uint = 0
        while i < bytes.len() {
            if self.onNewline {
                self.out.writeStr("    ")?
            }
            // Up to and including the next newline.
            var end = i
            while end < bytes.len() && bytes[end] != 10 {
                end += 1
            }
            if end < bytes.len() {
                end += 1
            }
            self.onNewline = bytes[end - 1] == 10
            self.out.writeStr(sub(s, i, end))?
            i = end
            start = end
        }
        let _ = start
    }
}

/// The bytes of `s` from `start` to `end`, which must be `char` boundaries.
func sub(s: &string, start: uint, end: uint) -> &string {
    unsafe {
        let p = s.asPtr().add(start)
        fromUtf8Unchecked(fromRawParts(p, end - start))
    }
}

implement<b> Formatter<b> {
    /// Writes `value` with this formatter's options, indented for `{:#?}`.
    func writeIndented<T: Debug>(&mut self, value: &T) -> error<Error> {
        var pad = PadAdapter { out: self.out, onNewline: true }
        var f = Formatter.new(&mut pad)
        f.flags = self.flags
        f.fill = self.fill
        f.align = self.align
        f.width = self.width
        f.precision = self.precision
        Debug.fmt(value, &mut f)?
    }

    /// Starts `Name { field: value, … }`.
    public func debugStruct<a>(&a mut self, name: &string) -> DebugStruct<a, b> {
        let result = self.writeStr(name)
        DebugStruct { fmt: self, result, hasFields: false }
    }

    /// Starts `Name(value, …)`.
    public func debugTuple<a>(&a mut self, name: &string) -> DebugTuple<a, b> {
        let result = self.writeStr(name)
        DebugTuple { fmt: self, result, fields: 0, emptyName: name.isEmpty() }
    }

    /// Starts `[value, …]`.
    public func debugList<a>(&a mut self) -> DebugList<a, b> {
        let result = self.writeStr("[")
        DebugList { fmt: self, result, hasEntries: false }
    }

    /// Starts `{value, …}`.
    public func debugSet<a>(&a mut self) -> DebugSet<a, b> {
        let result = self.writeStr("{")
        DebugSet { fmt: self, result, hasEntries: false }
    }

    /// Starts `{key: value, …}`.
    public func debugMap<a>(&a mut self) -> DebugMap<a, b> {
        let result = self.writeStr("{")
        DebugMap { fmt: self, result, hasEntries: false }
    }
}

/// Builds `Name { field: value, … }`.
public struct DebugStruct<a, b> {
    fmt: &a mut Formatter<b>
    result: Result
    hasFields: bool
}

implement<a, b> DebugStruct<a, b> {
    /// Adds a field.
    public func field<T: Debug>(&mut self, name: &string, value: &T) -> &mut DebugStruct<a, b> {
        if self.result.isOk() {
            self.result = self.writeField(name, value)
        }
        self.hasFields = true
        self
    }

    func writeField<T: Debug>(&mut self, name: &string, value: &T) -> error<Error> {
        if self.fmt.alternate() {
            if !self.hasFields {
                self.fmt.writeStr(" {\n")?
            }
            var pad = PadAdapter { out: self.fmt.out, onNewline: true }
            var f = Formatter.new(&mut pad)
            f.flags = self.fmt.flags
            f.writeStr(name)?
            f.writeStr(": ")?
            Debug.fmt(value, &mut f)?
            f.writeStr(",\n")?
        } else {
            let prefix = if self.hasFields { ", " } else { " { " }
            self.fmt.writeStr(prefix)?
            self.fmt.writeStr(name)?
            self.fmt.writeStr(": ")?
            Debug.fmt(value, self.fmt)?
        }
    }

    /// Finishes the struct.
    public func finish(&mut self) -> error<Error> {
        if self.hasFields && self.result.isOk() {
            self.result = if self.fmt.alternate() { self.fmt.writeStr("}") } else { self.fmt.writeStr(" }") }
        }
        self.result?
    }

    /// Finishes the struct with `..` indicating omitted fields.
    public func finishNonExhaustive(&mut self) -> error<Error> {
        if self.result.isOk() {
            self.result = if self.fmt.alternate() {
                if !self.hasFields {
                    self.fmt.writeStr(" {\n    ..\n}")
                } else {
                    self.fmt.writeStr("    ..\n}")
                }
            } else {
                if !self.hasFields {
                    self.fmt.writeStr(" { .. }")
                } else {
                    self.fmt.writeStr(", .. }")
                }
            }
        }
        self.result?
    }
}

/// Builds `Name(value, …)`.
public struct DebugTuple<a, b> {
    fmt: &a mut Formatter<b>
    result: Result
    fields: uint
    emptyName: bool
}

implement<a, b> DebugTuple<a, b> {
    /// Adds a field.
    public func field<T: Debug>(&mut self, value: &T) -> &mut DebugTuple<a, b> {
        if self.result.isOk() {
            self.result = self.writeField(value)
        }
        self.fields += 1
        self
    }

    func writeField<T: Debug>(&mut self, value: &T) -> error<Error> {
        if self.fmt.alternate() {
            if self.fields == 0 {
                self.fmt.writeStr("(\n")?
            }
            var pad = PadAdapter { out: self.fmt.out, onNewline: true }
            var f = Formatter.new(&mut pad)
            f.flags = self.fmt.flags
            Debug.fmt(value, &mut f)?
            f.writeStr(",\n")?
        } else {
            let prefix = if self.fields == 0 { "(" } else { ", " }
            self.fmt.writeStr(prefix)?
            Debug.fmt(value, self.fmt)?
        }
    }

    /// Finishes the tuple.
    public func finish(&mut self) -> error<Error> {
        if self.fields > 0 && self.result.isOk() {
            if self.fields == 1 && self.emptyName && !self.fmt.alternate() {
                self.fmt.writeStr(",")?
            }
            self.result = self.fmt.writeStr(")")
        }
        self.result?
    }
}

/// Builds `[value, …]`.
public struct DebugList<a, b> {
    fmt: &a mut Formatter<b>
    result: Result
    hasEntries: bool
}

implement<a, b> DebugList<a, b> {
    /// Adds an entry.
    public func entry<T: Debug>(&mut self, value: &T) -> &mut DebugList<a, b> {
        if self.result.isOk() {
            self.result = self.writeEntry(value)
        }
        self.hasEntries = true
        self
    }

    /// Adds every entry of an iterator.
    public func entries<D: Debug, I: IntoIterator<Item = D>>(&mut self, entries: I) -> &mut DebugList<a, b> {
        for entry in entries {
            self.entry(&entry)
        }
        self
    }

    func writeEntry<T: Debug>(&mut self, value: &T) -> error<Error> {
        if self.fmt.alternate() {
            if !self.hasEntries {
                self.fmt.writeStr("\n")?
            }
            var pad = PadAdapter { out: self.fmt.out, onNewline: true }
            var f = Formatter.new(&mut pad)
            f.flags = self.fmt.flags
            Debug.fmt(value, &mut f)?
            f.writeStr(",\n")?
        } else {
            if self.hasEntries {
                self.fmt.writeStr(", ")?
            }
            Debug.fmt(value, self.fmt)?
        }
    }

    /// Finishes the list.
    public func finish(&mut self) -> error<Error> {
        if self.result.isOk() {
            self.result = self.fmt.writeStr("]")
        }
        self.result?
    }
}

/// Builds `{value, …}`.
public struct DebugSet<a, b> {
    fmt: &a mut Formatter<b>
    result: Result
    hasEntries: bool
}

implement<a, b> DebugSet<a, b> {
    /// Adds an entry to the set output.
    public func entry<T: Debug>(&mut self, entry: &T) -> &mut DebugSet<a, b> {
        if self.result.isOk() {
            self.result = self.writeEntry(entry)
        }
        self.hasEntries = true
        self
    }

    /// Adds every entry of an iterator.
    public func entries<D: Debug, I: IntoIterator<Item = D>>(&mut self, entries: I) -> &mut DebugSet<a, b> {
        for entry in entries {
            self.entry(&entry)
        }
        self
    }

    func writeEntry<T: Debug>(&mut self, value: &T) -> error<Error> {
        if self.fmt.alternate() {
            if !self.hasEntries {
                self.fmt.writeStr("\n")?
            }
            var pad = PadAdapter { out: self.fmt.out, onNewline: true }
            var f = Formatter.new(&mut pad)
            f.flags = self.fmt.flags
            Debug.fmt(value, &mut f)?
            f.writeStr(",\n")?
        } else {
            if self.hasEntries {
                self.fmt.writeStr(", ")?
            }
            Debug.fmt(value, self.fmt)?
        }
    }

    /// Finishes the set.
    public func finish(&mut self) -> error<Error> {
        if self.result.isOk() {
            self.result = self.fmt.writeStr("}")
        }
        self.result?
    }
}

/// Builds `{key: value, …}`.
public struct DebugMap<a, b> {
    fmt: &a mut Formatter<b>
    result: Result
    hasEntries: bool
}

implement<a, b> DebugMap<a, b> {
    /// Adds a key-value entry to the map output.
    public func entry<K: Debug, V: Debug>(&mut self, key: &K, value: &V) -> &mut DebugMap<a, b> {
        if self.result.isOk() {
            self.result = self.writeEntry(key, value)
        }
        self.hasEntries = true
        self
    }

    /// Adds every key-value pair of an iterator.
    public func entries<K: Debug, V: Debug, I: IntoIterator<Item = (K, V)>>(&mut self, entries: I) -> &mut DebugMap<a, b> {
        for (k, v) in entries {
            self.entry(&k, &v)
        }
        self
    }

    func writeEntry<K: Debug, V: Debug>(&mut self, key: &K, value: &V) -> error<Error> {
        if self.fmt.alternate() {
            if !self.hasEntries {
                self.fmt.writeStr("\n")?
            }
            var pad = PadAdapter { out: self.fmt.out, onNewline: true }
            var f = Formatter.new(&mut pad)
            f.flags = self.fmt.flags
            Debug.fmt(key, &mut f)?
            f.writeStr(": ")?
            Debug.fmt(value, &mut f)?
            f.writeStr(",\n")?
        } else {
            if self.hasEntries {
                self.fmt.writeStr(", ")?
            }
            Debug.fmt(key, self.fmt)?
            self.fmt.writeStr(": ")?
            Debug.fmt(value, self.fmt)?
        }
    }

    /// Finishes the map.
    public func finish(&mut self) -> error<Error> {
        if self.result.isOk() {
            self.result = self.fmt.writeStr("}")
        }
        self.result?
    }
}
