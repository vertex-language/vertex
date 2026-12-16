/// The procedural macro server: what a `type macro` module's `main` runs.
/// The compiler writes it; nothing else should call this.
///
/// The compiler starts the module's program and talks to it over its
/// standard input and output, a line per message part. It sends `list`, or
/// `expand KIND NAME` and token streams; the program answers between
/// `\u{1}VSC-BEGIN` and `\u{1}VSC-END` lines. Anything else the macro
/// prints is passed on to the compiler's standard error, and a diagnostic
/// is a `\u{1}VSC-DIAG` line. A macro that panics ends the program, and the
/// compiler reports the panic and starts it again.
///
/// A token stream is one line per token, then `.`:
///
/// - `( D OPEN CLOSE WHOLE NL`: a group opens, `D` is `p`, `b`, `k` or `n`
///   (parentheses, braces, brackets, none), then three span ids
/// - `) NL`: the group closes
/// - `i SPAN NL RAW NAME`: an identifier
/// - `p SPAN NL J|A CHAR`: punctuation, joined to the next or alone
/// - `l SPAN NL TEXT`: a literal, with `\n`, `\r` and `\\` escaped
///
/// `NL` is 1 when the token starts a line. Span ids are the compiler's;
/// 0, 1 and 2 are the call site, the mixed site and the definition site.
package bridge

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Vec } from "alloc/vec"
import { String, ToString } from "alloc/string"
import { take, replace } from "core/mem"
import { Stdin, stdin, Stdout, stdout, BufReader, BlockingWriter } from "std/io"
import { exit } from "std/process"
import { TokenStream, TokenTree, Group, Delimiter, Ident, Punct, Spacing, Literal, Span } from "std/macros"

/// What a macro is called by.
@derive(Clone, Copy, PartialEq, Eq)
public enum Kind {
    Bang
    Attr
    Derive
}

/// One macro of the module.
public struct Macro {
    kind: Kind
    name: String
    helpers: Vec<String>
    one: Option<func(TokenStream) -> TokenStream>
    two: Option<func(TokenStream, TokenStream) -> TokenStream>
}

/// `@macro`: `name(…)`.
public func bang(name: &string, f: func(TokenStream) -> TokenStream) -> Macro {
    Macro { kind: Kind.Bang, name: String.from(name), helpers: Vec.new(), one: Option.Some(f), two: Option.None }
}

/// `@attributeMacro`: `@name` or `@name(…)` on an item.
public func attr(name: &string, f: func(TokenStream, TokenStream) -> TokenStream) -> Macro {
    Macro { kind: Kind.Attr, name: String.from(name), helpers: Vec.new(), one: Option.None, two: Option.Some(f) }
}

/// `@deriveMacro(Name, attributes(helper, …))`.
public func derive(name: &string, helpers: &[&string], f: func(TokenStream) -> TokenStream) -> Macro {
    var hs: Vec<String> = Vec.new()
    for h in helpers {
        hs.push(String.from(*h))
    }
    Macro { kind: Kind.Derive, name: String.from(name), helpers: hs, one: Option.Some(f), two: Option.None }
}

/// Answers the compiler until its input ends.
public func serve(macros: Vec<Macro>) {
    var input = BufReader.new(stdin())
    loop {
        var line = String.new()
        match input.readLineBlocking(&mut line) {
            CoreResult.Ok(0) => return
            CoreResult.Ok(_) => {}
            CoreResult.Err(_) => return
        }
        let request = trimLine(line.asStr())
        if request == "list" {
            var out = String.from("\u{1}VSC-BEGIN\n")
            for m in &macros {
                out.pushStr(match m.kind {
                    Kind.Bang => "bang "
                    Kind.Attr => "attr "
                    Kind.Derive => "derive "
                })
                out.pushStr(m.name.asStr())
                for h in &m.helpers {
                    out.push(' ')
                    out.pushStr(h.asStr())
                }
                out.push('\n')
            }
            out.pushStr("\u{1}VSC-END\n")
            send(out)
            continue
        }
        let parts: Vec<&string> = request.split(' ').collect()
        if parts.len() != 3 || parts[0] != "expand" {
            send(String.from("\u{1}VSC-BEGIN\nerror unknown request\n\u{1}VSC-END\n"))
            continue
        }
        var found: Option<&Macro> = Option.None
        for m in &macros {
            let kind = match m.kind {
                Kind.Bang => "bang"
                Kind.Attr => "attr"
                Kind.Derive => "derive"
            }
            if kind == parts[1] && m.name.asStr() == parts[2] {
                found = Option.Some(m)
            }
        }
        let attrArgs = if parts[1] == "attr" { readStream(&mut input) } else { Option.Some(TokenStream.new()) }
        let item = readStream(&mut input)
        let (attrArgs, item) = match (attrArgs, item) {
            (Option.Some(a), Option.Some(i)) => (a, i)
            _ => return
        }
        let m = match found {
            Option.Some(m) => m
            Option.None => {
                send(String.from("\u{1}VSC-BEGIN\nerror no such macro\n\u{1}VSC-END\n"))
                continue
            }
        }
        let output = match (&m.one, &m.two) {
            (Option.Some(f), _) => f(item)
            (_, Option.Some(f)) => f(attrArgs, item)
            _ => TokenStream.new()
        }
        var out = String.from("\u{1}VSC-BEGIN\nok\n")
        writeStream(&output, &mut out)
        out.pushStr("\u{1}VSC-END\n")
        send(out)
    }
}

func send(text: String) {
    var out = stdout()
    if out.writeAllBlocking(text.asBytes()).isErr() {
        exit(1)
    }
}

func trimLine(s: &string) -> &string {
    var end = s.len()
    let b = s.asBytes()
    while end > 0 && (b[end - 1] == 10 || b[end - 1] == 13) {
        end -= 1
    }
    &s[0..end]
}

// ---------------------------------------------------------------------------
// Token streams as lines
// ---------------------------------------------------------------------------

/// Writes `stream` as lines, then `.`.
public func writeStream(stream: &TokenStream, out: &mut String) {
    writeTrees(stream.trees(), out)
    out.pushStr(".\n")
}

func writeTrees(trees: &[TokenTree], out: &mut String) {
    for t in trees {
        match t {
            TokenTree.Group(g) => {
                out.pushStr("( ")
                out.push(match g.delimiter() {
                    Delimiter.Parenthesis => 'p'
                    Delimiter.Brace => 'b'
                    Delimiter.Bracket => 'k'
                    Delimiter.None => 'n'
                })
                pushNumber(g.spanOpen().id(), out)
                pushNumber(g.spanClose().id(), out)
                pushNumber(g.span().id(), out)
                pushFlag(g.startsLine(), out)
                out.push('\n')
                writeTrees(g.trees(), out)
                out.pushStr(")")
                pushFlag(g.closeStartsLine(), out)
                out.push('\n')
            }
            TokenTree.Ident(i) => {
                out.push('i')
                pushNumber(i.span().id(), out)
                pushFlag(i.startsLine(), out)
                pushFlag(i.isRaw(), out)
                out.push(' ')
                out.pushStr(i.name())
                out.push('\n')
            }
            TokenTree.Punct(p) => {
                out.push('p')
                pushNumber(p.span().id(), out)
                pushFlag(p.startsLine(), out)
                out.pushStr(if p.spacing() == Spacing.Joint { " J " } else { " A " })
                out.push(p.asChar())
                out.push('\n')
            }
            TokenTree.Literal(l) => {
                out.push('l')
                pushNumber(l.span().id(), out)
                pushFlag(l.startsLine(), out)
                out.push(' ')
                for c in l.text().chars() {
                    match c {
                        '\n' => out.pushStr("\\n")
                        '\r' => out.pushStr("\\r")
                        '\\' => out.pushStr("\\\\")
                        c => out.push(c)
                    }
                }
                out.push('\n')
            }
        }
    }
}

func pushNumber(n: uint32, out: &mut String) {
    out.push(' ')
    out.pushStr(n.toString().asStr())
}

func pushFlag(b: bool, out: &mut String) {
    out.pushStr(if b { " 1" } else { " 0" })
}

/// Reads lines up to `.` into a stream. `None` if the input ends or is
/// malformed.
func readStream(input: &mut BufReader<Stdin>) -> Option<TokenStream> {
    // Each open group: its delimiter, spans, line break, and the trees
    // outside it so far.
    var stack: Vec<(Delimiter, Span, Span, Span, bool, Vec<TokenTree>)> = Vec.new()
    var trees: Vec<TokenTree> = Vec.new()
    loop {
        var raw = String.new()
        match input.readLineBlocking(&mut raw) {
            CoreResult.Ok(0) => return Option.None
            CoreResult.Ok(_) => {}
            CoreResult.Err(_) => return Option.None
        }
        let line = trimLine(raw.asStr())
        if line == "." {
            if !stack.isEmpty() {
                return Option.None
            }
            var s = TokenStream.new()
            for t in trees {
                s.push(t)
            }
            return Option.Some(s)
        }
        let b = line.asBytes()
        if b.isEmpty() {
            return Option.None
        }
        if b[0] == 40 {
            // ( D OPEN CLOSE WHOLE NL
            let f: Vec<&string> = line.split(' ').collect()
            if f.len() != 6 {
                return Option.None
            }
            let delimiter = match f[1] {
                "p" => Delimiter.Parenthesis
                "b" => Delimiter.Brace
                "k" => Delimiter.Bracket
                _ => Delimiter.None
            }
            let open = Span.fromId(number(f[2])?)
            let close = Span.fromId(number(f[3])?)
            let whole = Span.fromId(number(f[4])?)
            stack.push((delimiter, open, close, whole, f[5] == "1", take(&mut trees)))
            continue
        }
        if b[0] == 41 {
            let (delimiter, open, close, whole, startsLine, outer) = stack.pop()?
            var inner = TokenStream.new()
            for t in replace(&mut trees, outer) {
                inner.push(t)
            }
            let closeLine = line == ") 1"
            trees.push(TokenTree.Group(Group.withSpans(delimiter, inner, open, close, whole, startsLine, closeLine)))
            continue
        }
        // KIND SPAN NL REST
        let mut3 = splitN(line, 3)?
        let span = Span.fromId(number(mut3.1)?)
        let nl = mut3.2 == "1"
        let rest = mut3.3
        match b[0] {
            105 => {
                // i: RAW NAME
                let (raw, name) = splitOnce(rest)?
                trees.push(TokenTree.Ident(Ident.withSpan(String.from(name), raw == "1", span, nl)))
            }
            112 => {
                // p: J|A CHAR
                let (spacing, ch) = splitOnce(rest)?
                let c = ch.chars().next()?
                let sp = if spacing == "J" { Spacing.Joint } else { Spacing.Alone }
                trees.push(TokenTree.Punct(Punct.withSpan(c, sp, span, nl)))
            }
            108 => {
                trees.push(TokenTree.Literal(Literal.withSpan(unescape(rest), span, nl)))
            }
            _ => return Option.None
        }
    }
}

/// The first three space-separated fields, and the rest.
func splitN<a>(s: &a string, n: uint) -> Option<(&a string, &a string, &a string, &a string)> {
    let (k, r1) = splitOnce(s)?
    let (span, r2) = splitOnce(r1)?
    let (nl, rest) = match splitOnce(r2) {
        Option.Some(p) => p
        Option.None => (r2, "")
    }
    Option.Some((k, span, nl, rest))
}

func splitOnce<a>(s: &a string) -> Option<(&a string, &a string)> {
    let b = s.asBytes()
    var i: uint = 0
    while i < b.len() {
        if b[i] == 32 {
            return Option.Some((&s[0..i], &s[i + 1..s.len()]))
        }
        i += 1
    }
    Option.None
}

func number(s: &string) -> Option<uint32> {
    match s.parse<uint32>() {
        CoreResult.Ok(n) => Option.Some(n)
        CoreResult.Err(_) => Option.None
    }
}

func unescape(s: &string) -> String {
    var out = String.new()
    var escaped = false
    for c in s.chars() {
        if escaped {
            out.push(match c {
                'n' => '\n'
                'r' => '\r'
                c => c
            })
            escaped = false
        } else if c == '\\' {
            escaped = true
        } else {
            out.push(c)
        }
    }
    out
}
