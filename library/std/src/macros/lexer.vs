// Lexing Vertex source into token trees, as the compiler does, so that
// `TokenStream` parses outside a macro. Spans are all `callSite()`.

package macros

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"
import { fromUtf8Unchecked } from "core/str"
import { take, replace } from "core/mem"

struct Lexer<a> {
    src: &a [uint8]
    pos: uint
    lineBreak: bool
}

/// An open group: its delimiter, where it opened, and its trees so far.
struct Open {
    delimiter: Delimiter
    open: uint8
    startsLine: bool
    trees: Vec<TokenTree>
}

func lexError(message: &string) -> LexError { LexError { message: String.from(message) } }

internal func lex(src: &string) -> CoreResult<TokenStream, LexError> {
    var lx = Lexer { src: src.asBytes(), pos: 0, lineBreak: false }
    var stack: Vec<Open> = Vec.new()
    var trees: Vec<TokenTree> = Vec.new()
    loop {
        lx.skipTrivia()?
        if lx.pos >= lx.src.len() {
            break
        }
        let startsLine = lx.lineBreak
        lx.lineBreak = false
        let b = lx.src[lx.pos]
        if b == 40 || b == 91 || b == 123 {
            lx.pos += 1
            let delimiter = if b == 40 { Delimiter.Parenthesis } else if b == 91 { Delimiter.Bracket } else { Delimiter.Brace }
            stack.push(Open { delimiter, open: b, startsLine, trees: take(&mut trees) })
            continue
        }
        if b == 41 || b == 93 || b == 125 {
            lx.pos += 1
            let want: uint8 = if b == 41 { 40 } else if b == 93 { 91 } else { 123 }
            match stack.pop() {
                Option.Some(open) => {
                    if open.open != want {
                        return CoreResult.Err(lexError("mismatched closing delimiter"))
                    }
                    let inner = TokenStream { trees: replace(&mut trees, open.trees) }
                    let g = Group.withSpans(open.delimiter, inner, Span.callSite(), Span.callSite(), Span.callSite(), open.startsLine, startsLine)
                    trees.push(TokenTree.Group(g))
                }
                Option.None => return CoreResult.Err(lexError("unexpected closing delimiter"))
            }
            continue
        }
        lx.token(startsLine, &mut trees)?
    }
    if !stack.isEmpty() {
        return CoreResult.Err(lexError("unclosed delimiter"))
    }
    CoreResult.Ok(TokenStream { trees })
}

implement<a> Lexer<a> {
    func peek(&self, n: uint) -> uint8 {
        if self.pos + n < self.src.len() { self.src[self.pos + n] } else { 0 }
    }

    func text(&self, from: uint) -> String {
        String.from(unsafe { fromUtf8Unchecked(&self.src[from..self.pos]) })
    }

    /// Skips whitespace and comments, noting line breaks. Doc comments are
    /// left for `token`.
    func skipTrivia(&mut self) -> CoreResult<(), LexError> {
        loop {
            if self.pos >= self.src.len() {
                return CoreResult.Ok(())
            }
            let b = self.src[self.pos]
            if b == 10 {
                self.lineBreak = true
                self.pos += 1
            } else if b == 32 || b == 9 || b == 13 {
                self.pos += 1
            } else if b == 47 && self.peek(1) == 47 {
                // `///` (not `////`) is a doc comment.
                if self.peek(2) == 47 && self.peek(3) != 47 {
                    return CoreResult.Ok(())
                }
                while self.pos < self.src.len() && self.src[self.pos] != 10 {
                    self.pos += 1
                }
            } else if b == 47 && self.peek(1) == 42 {
                if self.peek(2) == 42 && self.peek(3) != 42 && self.peek(3) != 47 {
                    return CoreResult.Ok(())
                }
                self.blockComment()?
            } else {
                return CoreResult.Ok(())
            }
        }
    }

    /// Past a `/* … */`, which nests. A line feed in it counts as a break.
    func blockComment(&mut self) -> CoreResult<(), LexError> {
        self.pos += 2
        var depth = 1
        while depth > 0 {
            if self.pos >= self.src.len() {
                return CoreResult.Err(lexError("unterminated block comment"))
            }
            let b = self.src[self.pos]
            if b == 10 {
                self.lineBreak = true
            }
            if b == 47 && self.peek(1) == 42 {
                depth += 1
                self.pos += 2
            } else if b == 42 && self.peek(1) == 47 {
                depth -= 1
                self.pos += 2
            } else {
                self.pos += 1
            }
        }
        CoreResult.Ok(())
    }

    func token(&mut self, startsLine: bool, trees: &mut Vec<TokenTree>) -> CoreResult<(), LexError> {
        let start = self.pos
        let b = self.src[self.pos]
        // Doc comments become `@doc = "…"`, as Rust's become `#[doc = "…"]`.
        if b == 47 && self.peek(1) == 47 {
            self.pos += 3
            let from = self.pos
            while self.pos < self.src.len() && self.src[self.pos] != 10 {
                self.pos += 1
            }
            let doc = self.text(from)
            pushDoc(doc.asStr(), startsLine, trees)
            return CoreResult.Ok(())
        }
        if b == 47 && self.peek(1) == 42 {
            let from = self.pos + 3
            self.blockComment()?
            self.lineBreak = false
            let doc = String.from(unsafe { fromUtf8Unchecked(&self.src[from..self.pos - 2]) })
            pushDoc(doc.asStr(), startsLine, trees)
            return CoreResult.Ok(())
        }
        // `r#name` is a raw identifier, as in Rust.
        if b == 114 && self.peek(1) == 35 && isIdentStartByte(self.peek(2)) {
            self.pos += 2
            let from = self.pos
            self.identRest()
            trees.push(TokenTree.Ident(Ident.withSpan(self.text(from), true, Span.callSite(), startsLine)))
            return CoreResult.Ok(())
        }
        // Prefixed strings and characters: b"", b'', br"", c"", cr"", r"", r#""#.
        if b == 98 || b == 99 || b == 114 {
            let p1 = self.peek(1)
            let p2 = self.peek(2)
            let raw = (b == 114 && (p1 == 34 || p1 == 35)) || ((b == 98 || b == 99) && p1 == 114 && (p2 == 34 || p2 == 35))
            if raw {
                self.pos += if b == 114 { 1 } else { 2 }
                self.rawString()?
                self.suffix()
                trees.push(self.literal(start, startsLine))
                return CoreResult.Ok(())
            }
            if (b == 98 || b == 99) && p1 == 34 {
                self.pos += 1
                self.quoted(34)?
                self.suffix()
                trees.push(self.literal(start, startsLine))
                return CoreResult.Ok(())
            }
            if b == 98 && p1 == 39 {
                self.pos += 1
                self.quoted(39)?
                self.suffix()
                trees.push(self.literal(start, startsLine))
                return CoreResult.Ok(())
            }
        }
        if isIdentStartByte(b) {
            self.identRest()
            let name = self.text(start)
            trees.push(TokenTree.Ident(Ident.withSpan(name, false, Span.callSite(), startsLine)))
            return CoreResult.Ok(())
        }
        if b >= 48 && b <= 57 {
            self.number()
            trees.push(self.literal(start, startsLine))
            return CoreResult.Ok(())
        }
        if b == 34 {
            self.quoted(34)?
            self.suffix()
            trees.push(self.literal(start, startsLine))
            return CoreResult.Ok(())
        }
        if b == 39 {
            // `'c'` is a character; `'a` (no closing quote) is `'` then `a`,
            // as a lifetime is in Rust's tokens.
            if self.isCharLiteral() {
                self.quoted(39)?
                self.suffix()
                trees.push(self.literal(start, startsLine))
                return CoreResult.Ok(())
            }
            self.pos += 1
            trees.push(TokenTree.Punct(Punct.withSpan('\'', Spacing.Joint, Span.callSite(), startsLine)))
            return CoreResult.Ok(())
        }
        if b < 128 && isPunctChar(b as char) {
            self.pos += 1
            let next = self.peek(0)
            let joint = next < 128 && next != 39 && isPunctChar(next as char)
            let spacing = if joint { Spacing.Joint } else { Spacing.Alone }
            trees.push(TokenTree.Punct(Punct.withSpan(b as char, spacing, Span.callSite(), startsLine)))
            return CoreResult.Ok(())
        }
        CoreResult.Err(lexError("unexpected character"))
    }

    func literal(&self, start: uint, startsLine: bool) -> TokenTree {
        TokenTree.Literal(Literal.withSpan(self.text(start), Span.callSite(), startsLine))
    }

    func identRest(&mut self) {
        while self.pos < self.src.len() && isIdentContinueByte(self.src[self.pos]) {
            self.pos += 1
        }
    }

    /// A literal's suffix: `u8`, `f32`, or any name.
    func suffix(&mut self) {
        if self.pos < self.src.len() && isIdentStartByte(self.src[self.pos]) {
            self.identRest()
        }
    }

    /// Whether `'` here opens a character literal rather than a lifetime.
    func isCharLiteral(&self) -> bool {
        let c = self.peek(1)
        if c == 92 {
            return true
        }
        // One character (possibly several bytes), then `'`.
        var n: uint = 1
        if c >= 128 {
            while n < 5 && self.peek(n + 1) >= 128 && self.peek(n + 1) < 192 {
                n += 1
            }
        }
        self.peek(n + 1) == 39
    }

    /// From the opening quote to past the closing one, skipping escapes.
    func quoted(&mut self, quote: uint8) -> CoreResult<(), LexError> {
        self.pos += 1
        loop {
            if self.pos >= self.src.len() {
                return CoreResult.Err(lexError(if quote == 34 { "unterminated string" } else { "unterminated character literal" }))
            }
            let b = self.src[self.pos]
            if b == 92 {
                self.pos += 2
            } else if b == quote {
                self.pos += 1
                return CoreResult.Ok(())
            } else {
                self.pos += 1
            }
        }
    }

    /// `#…#"…"#…#`, from the first `#` or quote.
    func rawString(&mut self) -> CoreResult<(), LexError> {
        var hashes: uint = 0
        while self.peek(0) == 35 {
            hashes += 1
            self.pos += 1
        }
        if self.peek(0) != 34 {
            return CoreResult.Err(lexError("expected `\"` in a raw string"))
        }
        self.pos += 1
        loop {
            if self.pos >= self.src.len() {
                return CoreResult.Err(lexError("unterminated raw string"))
            }
            if self.src[self.pos] == 34 {
                var n: uint = 0
                while n < hashes && self.peek(n + 1) == 35 {
                    n += 1
                }
                if n == hashes {
                    self.pos += 1 + hashes
                    return CoreResult.Ok(())
                }
            }
            self.pos += 1
        }
    }

    /// Digits, a fraction and an exponent, then a suffix. `1.foo()` and
    /// `1..2` keep their `.`.
    func number(&mut self) {
        let hex = self.peek(0) == 48 && (self.peek(1) == 120 || self.peek(1) == 111 || self.peek(1) == 98)
        if hex {
            self.pos += 2
            while self.pos < self.src.len() && (isHexDigit(self.src[self.pos]) || self.src[self.pos] == 95) {
                self.pos += 1
            }
            self.suffix()
            return
        }
        self.digits()
        if self.peek(0) == 46 && self.peek(1) != 46 && !isIdentStartByte(self.peek(1)) {
            self.pos += 1
            self.digits()
        }
        let e = self.peek(0)
        if e == 101 || e == 69 {
            let s = self.peek(1)
            let d = if s == 43 || s == 45 { self.peek(2) } else { s }
            if d >= 48 && d <= 57 {
                self.pos += if s == 43 || s == 45 { 2 } else { 1 }
                self.digits()
            }
        }
        self.suffix()
    }

    func digits(&mut self) {
        while self.pos < self.src.len() && ((self.src[self.pos] >= 48 && self.src[self.pos] <= 57) || self.src[self.pos] == 95) {
            self.pos += 1
        }
    }
}

/// `@doc = "text"`, from a doc comment's text after `///`.
func pushDoc(doc: &string, startsLine: bool, trees: &mut Vec<TokenTree>) {
    trees.push(TokenTree.Punct(Punct.withSpan('@', Spacing.Alone, Span.callSite(), startsLine)))
    trees.push(TokenTree.Ident(Ident.withSpan(String.from("doc"), false, Span.callSite(), false)))
    trees.push(TokenTree.Punct(Punct.withSpan('=', Spacing.Alone, Span.callSite(), false)))
    trees.push(TokenTree.Literal(Literal.string(doc)))
}

func isIdentStartByte(b: uint8) -> bool {
    (b >= 97 && b <= 122) || (b >= 65 && b <= 90) || b == 95 || b >= 128
}

func isIdentContinueByte(b: uint8) -> bool {
    isIdentStartByte(b) || (b >= 48 && b <= 57)
}

func isHexDigit(b: uint8) -> bool {
    (b >= 48 && b <= 57) || (b >= 97 && b <= 102) || (b >= 65 && b <= 70)
}
