// Errors end to end: `(T, error)`, `return (nil, err)`, `?` and `if err != nil`
// in functions, literals, async code and loops.

package main

import { ParseIntError } from "num"
import { Error as StdError } from "error"
import { Display, Formatter, Error as FmtError } from "fmt"
import "io"
import "fs"
import "task"

@derive(Debug)
enum ConfigError {
    Missing(string)
    Io(io.Error)
    Parse(ParseIntError)
}

implement From<io.Error> for ConfigError {
    func from(e: io.Error) -> ConfigError { ConfigError.Io(e) }
}
implement From<ParseIntError> for ConfigError {
    func from(e: ParseIntError) -> ConfigError { ConfigError.Parse(e) }
}

// The system's own error text differs between systems; its kind doesn't.
func describe(err: &ConfigError) -> string {
    match err {
        ConfigError.Io(e) => format("Io({:?})", e.kind())
        _ => format("{err:?}")
    }
}

func parsePort(text: &string) -> (uint16, error<ParseIntError>) {
    text.trim().parse<uint16>()?
}

func readPort(path: &string) -> (uint16, error<ConfigError>) {
    let text = fs.readTextBlocking(path)?
    let Some(line) = text.lines().find(func(l) { l.startsWith("port=") }) else {
        return (nil, ConfigError.Missing("port".toString()))
    }
    line["port=".len()..].trim().parse()?
}

// Two error types, which both convert to the literal's.
func portSum(path: &string, extra: &string) -> int {
    let sum = func() -> (int, error<ConfigError>) {
        let a = readPort(path)?
        let b = parsePort(extra)?
        (a as int) + (b as int)
    }
    let (n, err) = sum()
    if err != nil {
        println("bad config: {}", describe(&err))
        return -1
    }
    n
}

struct Noisy { name: &static string }
implement Drop for Noisy {
    func drop(&mut self) { println("drop {}", self.name) }
}

func check(n: int) -> error<string> {
    if n < 0 { return }
    if n > 3 { return "too big".toString() }
    println("ok {n}")
}

func dropsFirst() {
    let work = func() -> error<string> {
        let _a = Noisy { name: "a" }
        check(7)?
        println("unreachable")
    }
    let err = work()
    if err != nil {
        println("handler: {err}")
    }
    println("after")
}

func passThrough(xs: &[int]) -> int {
    for x in xs {
        if *x == 2 { continue }
        if *x == 5 { break }
        if *x == 9 { return 99 }
        let err = check(*x)
        if err != nil {
            println("caught {err}")
        }
    }
    0
}

func inner(n: int) -> (int, error<string>) {
    let err = check(n)
    if err != nil { return (nil, format("outer: {err}")) }
    n
}

func nested(n: int) -> (int, error<string>) {
    let (k, err) = inner(n)
    if err != nil {
        return (nil, format("again: {err}"))
    }
    k * 2
}

func literals() -> error<string> {
    let f = func(x: int) -> (int, error<string>) { if x == 0 { return (nil, "zero".toString()) }; 10 / x }
    let g = func(x: int) -> error<string> { check(x)? }
    println("{}", f(2)?)
    match f(0) { Ok(v) => println("{v}"); Err(e) => println("literal: {e}") }
    g(1)?
    match g(8) { Ok(()) => println("no"); Err(e) => println("g: {e}") }
}

func apply<F: Fn(int) -> (int, error<string>)>(f: F, x: int) -> (int, error<string>) { f(x)? }
func applyV(f: func(int) -> error<string>, x: int) -> error<string> { f(x)? }

func maybe(b: bool) -> (Option<int>, error<string>) {
    if b { return None }
    Some(3)
}

async func asyncAdd(a: int) -> (int, error<string>) {
    if a > 10 { return (nil, "async big".toString()) }
    check(a).mapErr(func(e) { e + "!" })?
    a + 1
}
async func asyncVoid(a: int) -> error<string> {
    let v = asyncAdd(a).await?
    println("async {v}")
}

func run() -> error<string> {
    let port = parsePort("eighty").unwrapOr(80)
    println("{port}")
    let (p, err) = readPort("/nonexistent/app.conf")
    if err != nil {
        println("bad config: {}", describe(&err))
    } else {
        println("listening on {p}, not {port}")
    }
    let fallback = readPort("/nope").unwrapOr(8080)
    match parsePort("77") {
        Ok(p) => println("{p}")
        Err(err) => println("{err:?}, using {fallback}")
    }
    println("{}", portSum("/nope", "3"))
    dropsFirst()
    println("{}", passThrough(&[1, 2, 4, 3, 9, 1]))
    println("{}", passThrough(&[1, 5, 9]))
    println("{}", nested(2)?)
    println("{:?}", nested(8))
    literals()?
    println("{}", apply(func(x) -> (int, error<string>) { x + 1 }, 4)?)
    println("{}", apply(func(x) { Ok(x + 2) }, 4)?)
    applyV(func(x) -> error<string> { check(x)? }, 2)?
    println("{:?} {:?}", maybe(true)?, maybe(false)?)
    let r = task.blockOn(asyncAdd(2))
    println("{r:?}")
    println("{:?}", task.blockOn(asyncVoid(20)))
    println("{:?}", task.blockOn(asyncVoid(1)))
    let ok: Result<int, string> = nested(1)
    println("{ok:?}")
}

// A void body may end in any block.
func g2(n: int) -> (int, error<string>) { if n > 2 { return (nil, "big".toString()) }; n }
func a2(b: bool) -> error<string> { if b { g2(1)? } else { println("no") } }
func b2(n: int) -> error<string> {
    match n {
        0 => { g2(1)? }
        1 => println("one")
        _ => { return "other".toString() }
    }
}
func c2(n: int) -> error<string> {
    for i in 0..n { g2(i)? }
}
func d2() {
    let (_n, err) = g2(5)
    if err != nil { println("{err}") }
}
func e2(v: &mut Vec<int>, b: bool) { if b { v.pop() } else { v.len() } }
func f2() -> (int, error<string>) { loop { g2(9)? } }
func h2(n: int) -> int {
    let (v, err) = g2(n)
    if err != nil { return 5 }
    1 + v
}
func k2() -> error<string> { panic("x") }
func w2() -> error<string> { while true { g2(3)? } }

func endings() {
    println("{:?} {:?}", a2(true), a2(false))
    println("{:?} {:?} {:?}", b2(0), b2(1), b2(2))
    println("{:?} {:?}", c2(2), c2(9))
    d2(); e2(&mut [1].toVec(), true)
    println("{:?} {} {} {:?}", f2(), h2(1), h2(8), w2())
}

struct Wrap { inner: Noisy }

// Temporaries and moved values are dropped once.
func make(fail: bool) -> (Wrap, error<Noisy>) {
    let inner = Noisy { name: "inner" }
    if fail { return (nil, inner) }
    Wrap { inner }
}

func moves() {
    for fail in [false, true] {
        let (wrap, err) = make(fail)
        if err != nil {
            println("caught {}", err.name)
        } else {
            println("name {}", wrap.inner.name)
        }
    }
}

// `From` runs where the error leaves.
@derive(Debug)
struct Code(int)
implement From<string> for Code { func from(s: string) -> Code { println("from {s}"); Code(s.len() as int) } }

func converts(n: int) -> (int, error<Code>) { check(n)?; n }
func failsWithOther() -> error<Code> { return "other".toString() }
func clause() -> error<Code> {
    let f = func() -> error<Code> { return "in a literal".toString() }
    let err = f()
    if err != nil { println("{err:?}"); return err }
}

// Any error, `error("…")` and `.context(…)`.
@derive(Debug)
struct Timeout { ms: int }
implement Display for Timeout {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr(&format("timed out after {} ms", self.ms))? }
}
implement StdError for Timeout {}

func fetch(ms: int) -> (string, int, error) {
    if ms == 0 { return (nil, nil, error("no time")) }
    if ms > 100 { return (nil, nil, Timeout { ms }) }
    ("body".toString(), ms)
}

func load(ms: int) -> (string, error) {
    let (body, took) = fetch(ms).context(format("loading page {}", ms))?
    format("{body} in {took}")
}

func plain() -> error {
    let (var body, took, err) = fetch(5)
    if err != nil { return err }
    body.pushStr("!")
    println("{body} {took}")
    for ms in [0, 7, 500] {
        let (text, err) = load(ms)
        if err != nil {
            println("{err}; a timeout: {}", err.is<Timeout>())
            if let Some(t) = err.downcastRef<Timeout>() { println("{} ms", t.ms) }
            continue
        }
        println("{text}")
    }
    // An `error` as ordinary data, and a value set by either branch.
    let results: Vec<(string, error)> = vec[load(1), load(0)]
    var failed: Vec<error> = Vec.new()
    for r in results {
        let (text, err) = r
        if err != nil { failed.push(err) } else { println("{text}") }
    }
    println("{}", failed.len())
    return error("{} left, as {:?}", failed.len(), "text")
}

func main() {
    println("{:?}", plain())
    println("{:?}", run())
    endings()
    moves()
    println("{:?} {:?} {:?} {:?}", converts(1), converts(7), failsWithOther(), clause())
}
