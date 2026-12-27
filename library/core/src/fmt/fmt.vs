/// Utilities for formatting and printing strings (`core/fmt`).
///
/// As in Rust's `core::fmt`: `println("{} {:?}", a, b)` builds
/// `FormatArguments` (the format string's pieces, and each argument with
/// the function that formats it), and `write` runs them against a `Write`
/// through a `Formatter`, which carries the placeholder's options.
package fmt

import { Copy, PhantomData } from "core/marker"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { fromRawParts } from "core/slice"
import { fromUtf8Unchecked } from "core/str"
import { Fn } from "core/ops"

/// The error type which is returned from formatting a message into a stream.
public struct Error

implement Copy for Error {}
implement Clone for Error {
    func clone(&self) -> Error { Error }
}
implement Default for Error {
    func default() -> Error { Error }
}
implement PartialEq for Error {
    func eq(&self, _other: &Error) -> bool { true }
}
implement Eq for Error {}
implement PartialOrd for Error {
    func partialCmp(&self, _other: &Error) -> Option<Ordering> { Option.Some(Ordering.Equal) }
}
implement Ord for Error {
    func cmp(&self, _other: &Error) -> Ordering { Ordering.Equal }
}
implement Hash for Error {
    func hash<H: Hasher>(&self, _state: &mut H) {}
}
implement Debug for Error {
    func fmt(&self, f: &mut Formatter) -> error<Error> { f.writeStr("Error")? }
}
implement Display for Error {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.writeStr("an error occurred when formatting an argument")?
    }
}

/// The type returned by formatter methods.
public type Result = CoreResult<(), Error>

/// A trait for writing or formatting into Unicode-accepting buffers or streams.
public trait Write {
    /// Writes a string slice into this writer.
    func writeStr(&mut self, s: &string) -> error<Error>

    /// Writes a `char` into this writer.
    func writeChar(&mut self, c: char) -> error<Error> {
        var buf: [uint8; 4] = [0, 0, 0, 0]
        self.writeStr(c.encodeUtf8(&mut buf))?
    }

    /// Writes formatted arguments into this writer (`write(w, "…", …)`).
    func writeFmt(&mut self, args: FormatArguments) -> error<Error> {
        var f = Formatter.new(self)
        f.run(args)?
    }
}

/// Writes `args` into `out` (Rust's `fmt::write`).
public func write<W: Write>(out: &mut W, args: FormatArguments) -> error<Error> {
    var f = Formatter.new(out)
    f.run(args)?
}

/// Wrapper returned by `fmt.fromFn`: formats by calling `f`.
public struct FromFn<F> {
    f: F
}

/// Creates a `Display` + `Debug` adapter from a closure `func(&mut Formatter) -> error<fmt.Error>`.
public func fromFn<F: for<a, b> Fn(&a mut Formatter<b>) -> error<Error>>(f: F) -> FromFn<F> {
    FromFn { f }
}

implement<F: for<a, b> Fn(&a mut Formatter<b>) -> error<Error>> Display for FromFn<F> {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        (self.f)(f)?
    }
}

implement<F: for<a, b> Fn(&a mut Formatter<b>) -> error<Error>> Debug for FromFn<F> {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        (self.f)(f)?
    }
}

// ---------------------------------------------------------------------------
// The formatting traits
// ---------------------------------------------------------------------------

/// Format trait for an empty format, `{}`.
public trait Display {
    func fmt(&self, f: &mut Formatter) -> error<Error>
}

/// Format trait for the `?` format, `{:?}`.
public trait Debug {
    func fmt(&self, f: &mut Formatter) -> error<Error>
}

/// `x` formatting: lower-case hexadecimal.
public trait LowerHex {
    func fmt(&self, f: &mut Formatter) -> error<Error>
}

/// `X` formatting: upper-case hexadecimal.
public trait UpperHex {
    func fmt(&self, f: &mut Formatter) -> error<Error>
}

/// `o` formatting: octal.
public trait Octal {
    func fmt(&self, f: &mut Formatter) -> error<Error>
}

/// `b` formatting: binary.
public trait Binary {
    func fmt(&self, f: &mut Formatter) -> error<Error>
}

/// `e` formatting: lower-case scientific notation.
public trait LowerExp {
    func fmt(&self, f: &mut Formatter) -> error<Error>
}

/// `E` formatting: upper-case scientific notation.
public trait UpperExp {
    func fmt(&self, f: &mut Formatter) -> error<Error>
}

/// `p` formatting: a memory location, in hexadecimal.
public trait Pointer {
    func fmt(&self, f: &mut Formatter) -> error<Error>
}

/// Possible alignments returned by `Formatter.align`.
public enum Alignment {
    Left
    Right
    Center
}

// ---------------------------------------------------------------------------
// Formatter
// ---------------------------------------------------------------------------

/// What a formatted value points to: a type-erased value.
public struct Opaque {}

/// Configuration for formatting, and where the output goes.
public struct Formatter<a> {
    flags: uint32
    fill: char
    align: FormatAlignment
    width: Option<uint>
    precision: Option<uint>
    out: &a mut dyn Write
}

implement<a> Formatter<a> {
    /// A formatter with the default options that writes to `out`.
    public func new(out: &a mut dyn Write) -> Formatter<a> {
        Formatter {
            flags: 0,
            fill: ' ',
            align: FormatAlignment.Unknown,
            width: Option.None,
            precision: Option.None,
            out
        }
    }

    /// Runs the format string's pieces and arguments.
    public func run(&mut self, args: FormatArguments) -> error<Error> {
        let pieces = unsafe { fromRawParts(args.pieces, args.piecesLen) }
        let a = unsafe { fromRawParts(args.args, args.argsLen) }
        var i: uint = 0
        if !args.hasPlaceholders {
            while i < a.len() {
                if i < pieces.len() && !pieces[i].isEmpty() {
                    self.writeStr(pieces[i])?
                }
                let arg = a[i]
                unsafe { (arg.formatter)(arg.value, self)? }
                i += 1
            }
        } else {
            let ps = unsafe { fromRawParts(args.placeholders, args.placeholdersLen) }
            while i < ps.len() {
                if i < pieces.len() && !pieces[i].isEmpty() {
                    self.writeStr(pieces[i])?
                }
                let p = ps[i]
                self.fill = p.fill
                self.align = p.align
                self.flags = p.flags
                self.width = count(p.width, a)
                self.precision = count(p.precision, a)
                let arg = a[p.position]
                unsafe { (arg.formatter)(arg.value, self)? }
                i += 1
            }
        }
        while i < pieces.len() {
            self.writeStr(pieces[i])?
            i += 1
        }
    }

    /// Writes a string with no padding.
    public func writeStr(&mut self, s: &string) -> error<Error> {
        self.out.writeStr(s)?
    }

    /// Writes a `char` with no padding.
    public func writeChar(&mut self, c: char) -> error<Error> {
        var buf: [uint8; 4] = [0, 0, 0, 0]
        self.writeStr(c.encodeUtf8(&mut buf))?
    }

    /// Writes formatted arguments, with their own options.
    public func writeFmt(&mut self, args: FormatArguments) -> error<Error> {
        var inner = Formatter.new(self.out)
        inner.run(args)?
    }

    /// Writes `s`, truncated to the precision and padded to the width.
    public func pad(&mut self, s: &string) -> error<Error> {
        if self.width.isNone() && self.precision.isNone() {
            self.writeStr(s)?
            return
        }
        let s = match self.precision {
            Option.Some(max) => truncateChars(s, max)
            Option.None => s
        }
        match self.width {
            Option.Some(width) => {
                let chars = countChars(s)
                if chars >= width {
                    self.writeStr(s)?
                } else {
                    let (pre, post) = self.padding(width - chars, FormatAlignment.Left)
                    self.writeFill(pre)?
                    self.writeStr(s)?
                    self.writeFill(post)?
                }
            }
            Option.None => self.writeStr(s)?
        }
    }

    /// Writes an integer's digits with its sign and prefix (`0x`), padded
    /// to the width; with the `0` flag, zeros go between the sign and the
    /// digits.
    public func padIntegral(&mut self, isNonnegative: bool, prefix: &string, digits: &string) -> error<Error> {
        var width = digits.len()
        var sign: Option<char> = Option.None
        if !isNonnegative {
            sign = Option.Some('-')
            width += 1
        } else if self.signPlus() {
            sign = Option.Some('+')
            width += 1
        }
        let usePrefix = self.alternate()
        if usePrefix {
            width += countChars(prefix)
        }
        match self.width {
            Option.Some(min) if width < min => {
                if self.signAwareZeroPad() {
                    let oldFill = self.fill
                    let oldAlign = self.align
                    self.fill = '0'
                    self.align = FormatAlignment.Right
                    self.writePrefix(sign, usePrefix, prefix)?
                    let (pre, post) = self.padding(min - width, FormatAlignment.Right)
                    self.writeFill(pre)?
                    self.writeStr(digits)?
                    self.writeFill(post)?
                    self.fill = oldFill
                    self.align = oldAlign
                } else {
                    let (pre, post) = self.padding(min - width, FormatAlignment.Right)
                    self.writeFill(pre)?
                    self.writePrefix(sign, usePrefix, prefix)?
                    self.writeStr(digits)?
                    self.writeFill(post)?
                }
            }
            _ => {
                self.writePrefix(sign, usePrefix, prefix)?
                self.writeStr(digits)?
            }
        }
    }

    func writePrefix(&mut self, sign: Option<char>, usePrefix: bool, prefix: &string) -> error<Error> {
        if let Option.Some(c) = sign {
            self.writeChar(c)?
        }
        if usePrefix {
            self.writeStr(prefix)?
        }
    }

    /// How much fill goes before and after, for `padding` in all.
    func padding(&self, padding: uint, default: FormatAlignment) -> (uint, uint) {
        let align = match self.align {
            FormatAlignment.Unknown => default
            other => other
        }
        match align {
            FormatAlignment.Left => (0, padding)
            FormatAlignment.Center => (padding / 2, (padding + 1) / 2)
            _ => (padding, 0)
        }
    }

    func writeFill(&mut self, n: uint) -> error<Error> {
        var i: uint = 0
        while i < n {
            self.writeChar(self.fill)?
            i += 1
        }
    }

    /// The flags, as bits (Rust's deprecated `Formatter::flags`).
    public func flags(&self) -> uint32 {
        self.flags
    }

    /// The character used to fill.
    public func fill(&self) -> char {
        self.fill
    }

    /// The requested alignment, if any.
    public func align(&self) -> Option<Alignment> {
        match self.align {
            FormatAlignment.Left => Option.Some(Alignment.Left)
            FormatAlignment.Right => Option.Some(Alignment.Right)
            FormatAlignment.Center => Option.Some(Alignment.Center)
            FormatAlignment.Unknown => Option.None
        }
    }

    /// The requested minimum width, if any.
    public func width(&self) -> Option<uint> {
        self.width
    }

    /// The requested precision, if any.
    public func precision(&self) -> Option<uint> {
        self.precision
    }

    /// Whether the `+` flag was given.
    public func signPlus(&self) -> bool {
        self.flags & 1 != 0
    }

    /// Whether the `-` flag was given.
    public func signMinus(&self) -> bool {
        self.flags & 2 != 0
    }

    /// Whether the `#` flag was given.
    public func alternate(&self) -> bool {
        self.flags & 4 != 0
    }

    /// Whether the `0` flag was given.
    public func signAwareZeroPad(&self) -> bool {
        self.flags & 8 != 0
    }

    /// Whether `{:x?}` was given.
    public func debugLowerHex(&self) -> bool {
        self.flags & 16 != 0
    }

    /// Whether `{:X?}` was given.
    public func debugUpperHex(&self) -> bool {
        self.flags & 32 != 0
    }
}

implement<a> Write for Formatter<a> {
    func writeStr(&mut self, s: &string) -> error<Error> {
        self.out.writeStr(s)?
    }
}

/// The number of `char`s in `s`.
func countChars(s: &string) -> uint {
    let bytes = s.asBytes()
    var n: uint = 0
    var i: uint = 0
    while i < bytes.len() {
        if bytes[i] & 0xC0 != 0x80 {
            n += 1
        }
        i += 1
    }
    n
}

/// `s` cut to its first `max` `char`s.
func truncateChars(s: &string, max: uint) -> &string {
    let bytes = s.asBytes()
    var chars: uint = 0
    var i: uint = 0
    while i < bytes.len() {
        if bytes[i] & 0xC0 != 0x80 {
            if chars == max {
                return unsafe { fromUtf8Unchecked(fromRawParts(bytes.asPtr(), i)) }
            }
            chars += 1
        }
        i += 1
    }
    s
}

func count(c: FormatCount, args: &[FormatArgument]) -> Option<uint> {
    match c {
        FormatCount.Is(n) => Option.Some(n)
        FormatCount.Param(i) => Option.Some(unsafe { *(args[i].value as *const uint) })
        FormatCount.Implied => Option.None
    }
}

// ---------------------------------------------------------------------------
// What `println` and `format` build (Rust's `fmt::Arguments` and `fmt::rt`)
// ---------------------------------------------------------------------------

/// A format string's pieces and arguments, ready to write. The compiler
/// builds these; they borrow the pieces and arguments of the statement
/// they're in.
@lang("formatArguments")
public struct FormatArguments {
    pieces: *const &static string
    piecesLen: uint
    args: *const FormatArgument
    argsLen: uint
    hasPlaceholders: bool
    placeholders: *const FormatPlaceholder
    placeholdersLen: uint
}

implement Copy for FormatArguments {}
implement Clone for FormatArguments {
    func clone(&self) -> FormatArguments { *self }
}

implement FormatArguments {
    /// A format string with no arguments.
    @intrinsic("format_new_const")
    public func newConst(pieces: &[&static string]) -> FormatArguments {
        FormatArguments {
            pieces: pieces.asPtr(),
            piecesLen: pieces.len(),
            args: 0 as uint as *const FormatArgument,
            argsLen: 0,
            hasPlaceholders: false,
            placeholders: 0 as uint as *const FormatPlaceholder,
            placeholdersLen: 0
        }
    }

    /// Arguments in order, each with the default options.
    @intrinsic("format_new_v1")
    public func newV1(pieces: &[&static string], args: &[FormatArgument]) -> FormatArguments {
        FormatArguments {
            pieces: pieces.asPtr(),
            piecesLen: pieces.len(),
            args: args.asPtr(),
            argsLen: args.len(),
            hasPlaceholders: false,
            placeholders: 0 as uint as *const FormatPlaceholder,
            placeholdersLen: 0
        }
    }

    /// Arguments with options, placeholder by placeholder.
    @intrinsic("format_new_v1_formatted")
    public func newV1Formatted(
        pieces: &[&static string],
        args: &[FormatArgument],
        placeholders: &[FormatPlaceholder]
    ) -> FormatArguments {
        FormatArguments {
            pieces: pieces.asPtr(),
            piecesLen: pieces.len(),
            args: args.asPtr(),
            argsLen: args.len(),
            hasPlaceholders: true,
            placeholders: placeholders.asPtr(),
            placeholdersLen: placeholders.len()
        }
    }

    /// The text, if the format string has no arguments.
    public func asStr(&self) -> Option<&static string> {
        if self.argsLen == 0 && self.piecesLen == 1 {
            Option.Some(unsafe { *self.pieces })
        } else if self.argsLen == 0 && self.piecesLen == 0 {
            Option.Some("")
        } else {
            Option.None
        }
    }
}

implement Display for FormatArguments {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.writeFmt(*self)?
    }
}

implement Debug for FormatArguments {
    func fmt(&self, f: &mut Formatter) -> error<Error> {
        f.writeFmt(*self)?
    }
}

/// One type-erased argument to a format string: the value, and the
/// function that formats it.
@lang("formatArgument")
public struct FormatArgument {
    value: *const Opaque
    formatter: unsafe func(*const Opaque, &mut Formatter) -> error<Error>
}

implement Copy for FormatArgument {}
implement Clone for FormatArgument {
    func clone(&self) -> FormatArgument { *self }
}

unsafe func callDisplay<T: Display>(v: *const Opaque, f: &mut Formatter) -> error<Error> {
    unsafe { Display.fmt(&*(v as *const T), f)? }
}

unsafe func callDebug<T: Debug>(v: *const Opaque, f: &mut Formatter) -> error<Error> {
    unsafe { Debug.fmt(&*(v as *const T), f)? }
}

unsafe func callLowerExp<T: LowerExp>(v: *const Opaque, f: &mut Formatter) -> error<Error> {
    unsafe { LowerExp.fmt(&*(v as *const T), f)? }
}

unsafe func callUpperExp<T: UpperExp>(v: *const Opaque, f: &mut Formatter) -> error<Error> {
    unsafe { UpperExp.fmt(&*(v as *const T), f)? }
}

unsafe func callOctal<T: Octal>(v: *const Opaque, f: &mut Formatter) -> error<Error> {
    unsafe { Octal.fmt(&*(v as *const T), f)? }
}

unsafe func callPointer<T: Pointer>(v: *const Opaque, f: &mut Formatter) -> error<Error> {
    unsafe { Pointer.fmt(&*(v as *const T), f)? }
}

unsafe func callBinary<T: Binary>(v: *const Opaque, f: &mut Formatter) -> error<Error> {
    unsafe { Binary.fmt(&*(v as *const T), f)? }
}

unsafe func callLowerHex<T: LowerHex>(v: *const Opaque, f: &mut Formatter) -> error<Error> {
    unsafe { LowerHex.fmt(&*(v as *const T), f)? }
}

unsafe func callUpperHex<T: UpperHex>(v: *const Opaque, f: &mut Formatter) -> error<Error> {
    unsafe { UpperHex.fmt(&*(v as *const T), f)? }
}

@intrinsic("type_name")
func typeNameIntrinsic<T>() -> &static string {
    ""
}

unsafe func callTypeName<T>(_v: *const Opaque, f: &mut Formatter) -> error<Error> {
    f.pad(typeNameIntrinsic<T>())?
}

unsafe func callUsize(v: *const Opaque, f: &mut Formatter) -> error<Error> {
    unsafe { Display.fmt(&*(v as *const uint), f)? }
}

func erase<T>(x: &T) -> *const Opaque {
    x as *const T as *const Opaque
}

implement FormatArgument {
    @intrinsic("format_arg_display")
    public func newDisplay<T: Display>(x: &T) -> FormatArgument {
        FormatArgument { value: erase(x), formatter: callDisplay<T> }
    }

    @intrinsic("format_arg_debug")
    public func newDebug<T: Debug>(x: &T) -> FormatArgument {
        FormatArgument { value: erase(x), formatter: callDebug<T> }
    }

    @intrinsic("format_arg_lower_exp")
    public func newLowerExp<T: LowerExp>(x: &T) -> FormatArgument {
        FormatArgument { value: erase(x), formatter: callLowerExp<T> }
    }

    @intrinsic("format_arg_upper_exp")
    public func newUpperExp<T: UpperExp>(x: &T) -> FormatArgument {
        FormatArgument { value: erase(x), formatter: callUpperExp<T> }
    }

    @intrinsic("format_arg_octal")
    public func newOctal<T: Octal>(x: &T) -> FormatArgument {
        FormatArgument { value: erase(x), formatter: callOctal<T> }
    }

    @intrinsic("format_arg_pointer")
    public func newPointer<T: Pointer>(x: &T) -> FormatArgument {
        FormatArgument { value: erase(x), formatter: callPointer<T> }
    }

    @intrinsic("format_arg_binary")
    public func newBinary<T: Binary>(x: &T) -> FormatArgument {
        FormatArgument { value: erase(x), formatter: callBinary<T> }
    }

    @intrinsic("format_arg_lower_hex")
    public func newLowerHex<T: LowerHex>(x: &T) -> FormatArgument {
        FormatArgument { value: erase(x), formatter: callLowerHex<T> }
    }

    @intrinsic("format_arg_upper_hex")
    public func newUpperHex<T: UpperHex>(x: &T) -> FormatArgument {
        FormatArgument { value: erase(x), formatter: callUpperHex<T> }
    }

    @intrinsic("format_arg_type_name")
    public func newTypeName<T>(x: &T) -> FormatArgument {
        FormatArgument { value: erase(x), formatter: callTypeName<T> }
    }

    /// A width or precision given as an argument (`{:1$}`).
    @intrinsic("format_arg_usize")
    public func fromUsize(x: &uint) -> FormatArgument {
        FormatArgument { value: erase(x), formatter: callUsize }
    }
}

/// A parsed formatting placeholder specification.
@lang("formatPlaceholder")
public struct FormatPlaceholder {
    position: uint
    fill: char
    align: FormatAlignment
    flags: uint32
    precision: FormatCount
    width: FormatCount
}

implement Copy for FormatPlaceholder {}
implement Clone for FormatPlaceholder {
    func clone(&self) -> FormatPlaceholder { *self }
}

implement FormatPlaceholder {
    @intrinsic("format_placeholder_new")
    public func new(
        position: uint,
        fill: char,
        align: FormatAlignment,
        flags: uint32,
        precision: FormatCount,
        width: FormatCount
    ) -> FormatPlaceholder {
        FormatPlaceholder { position, fill, align, flags, precision, width }
    }
}

/// Width or precision specification for a placeholder.
@lang("formatCount")
public enum FormatCount {
    Is(uint)
    Param(uint)
    Implied
}

implement Copy for FormatCount {}
implement Clone for FormatCount {
    func clone(&self) -> FormatCount { *self }
}

/// Alignment specification for a placeholder.
@lang("formatAlignment")
public enum FormatAlignment {
    Left
    Right
    Center
    Unknown
}

implement Copy for FormatAlignment {}
implement Clone for FormatAlignment {
    func clone(&self) -> FormatAlignment { *self }
}
