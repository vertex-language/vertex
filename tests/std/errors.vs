// v2 errors end to end: `raises`, `raise` and `try … except` in functions,
// literals, async code, loops and as expressions.

package main

import { ParseIntError } from "num"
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

func parsePort(text: &string) raises ParseIntError -> uint16 {
    text.trim().parse<uint16>()?
}

func readPort(path: &string) raises ConfigError -> uint16 {
    let text = fs.readTextBlocking(path)?
    let Some(line) = text.lines().find(func(l) { l.startsWith("port=") }) else {
        raise ConfigError.Missing("port".toString())
    }
    line["port=".len()..].trim().parse()?
}

// Two error types in one `try`: the clause names the type both convert to
func portSum(path: &string, extra: &string) -> int {
    try raises ConfigError {
        let a = readPort(path)?
        let b = parsePort(extra)?
        (a as int) + (b as int)
    } except err {
        println("bad config: {}", describe(&err))
        -1
    }
}

struct Noisy { name: &static string }
implement Drop for Noisy {
    func drop(&mut self) { println("drop {}", self.name) }
}

func check(n: int) raises string {
    if n < 0 { return }
    if n > 3 { raise "too big".toString() }
    println("ok {n}")
}

func dropsFirst() {
    try {
        let _a = Noisy { name: "a" }
        check(7)?
        println("unreachable")
    } except err {
        println("handler: {err}")
    }
    println("after")
}

func passThrough(xs: &[int]) -> int {
    for x in xs {
        try {
            if *x == 2 { continue }
            if *x == 5 { break }
            if *x == 9 { return 99 }
            check(*x)?
        } except e {
            println("caught {e}")
        }
    }
    0
}

func nested(n: int) raises string -> int {
    try {
        let k = try { check(n)?; n } except e { raise format("outer: {e}") }
        k * 2
    } except e {
        raise format("again: {e}")
    }
}

func literals() raises string {
    let f = func(x: int) raises string -> int { if x == 0 { raise "zero".toString() }; 10 / x }
    let g = func(x: int) raises string { check(x)? }
    println("{}", f(2)?)
    match f(0) { Ok(v) => println("{v}"); Err(e) => println("literal: {e}") }
    g(1)?
    match g(8) { Ok(()) => println("no"); Err(e) => println("g: {e}") }
}

func apply<F: Fn(int) raises string -> int>(f: F, x: int) raises string -> int { f(x)? }
func applyV(f: func(int) raises string, x: int) raises string { f(x)? }

func maybe(b: bool) raises string -> Option<int> {
    if b { return None }
    Some(3)
}

async func asyncAdd(a: int) raises string -> int {
    if a > 10 { raise "async big".toString() }
    check(a).mapErr(func(e) { e + "!" })?
    a + 1
}
async func asyncVoid(a: int) raises string {
    let v = asyncAdd(a).await?
    println("async {v}")
}

func run() raises string {
    let port = try { parsePort("eighty")? } except { 80 }
    println("{port}")
    try {
        let p = readPort("/nonexistent/app.conf")?
        println("listening on {p}, not {port}")
    } except err {
        println("bad config: {}", describe(&err))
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
    println("{}", apply(func(x) raises string -> int { x + 1 }, 4)?)
    println("{}", apply(func(x) { Ok(x + 2) }, 4)?)
    applyV(func(x) raises string { check(x)? }, 2)?
    println("{:?} {:?}", maybe(true)?, maybe(false)?)
    let r = task.blockOn(asyncAdd(2))
    println("{r:?}")
    println("{:?}", task.blockOn(asyncVoid(20)))
    println("{:?}", task.blockOn(asyncVoid(1)))
    let ok: Result<int, string> = nested(1)
    println("{ok:?}")
}

// A void body may end in any block.
func g2(n: int) raises string -> int { if n > 2 { raise "big".toString() }; n }
func a2(b: bool) raises string { if b { g2(1)? } else { println("no") } }
func b2(n: int) raises string {
    match n {
        0 => { g2(1)? }
        1 => println("one")
        _ => { raise "other".toString() }
    }
}
func c2(n: int) raises string {
    for i in 0..n { g2(i)? }
}
func d2() {
    try { g2(5)? } except e { println("{e}") }
}
func e2(v: &mut Vec<int>, b: bool) { if b { v.pop() } else { v.len() } }
func f2() raises string -> int { loop { g2(9)? } }
func h2(n: int) -> int { 1 + try { g2(n)? } except { return 5 } }
func k2() raises string { panic("x") }
func w2() raises string { while true { g2(3)? } }

func endings() {
    println("{:?} {:?}", a2(true), a2(false))
    println("{:?} {:?} {:?}", b2(0), b2(1), b2(2))
    println("{:?} {:?}", c2(2), c2(9))
    d2(); e2(&mut [1].toVec(), true)
    println("{:?} {} {} {:?}", f2(), h2(1), h2(8), w2())
}

struct Wrap { inner: Noisy }

// Temporaries and moved values are dropped once.
func make(fail: bool) raises Noisy -> Wrap {
    let inner = Noisy { name: "inner" }
    if fail { raise inner }
    Wrap { inner }
}

func moves() {
    for fail in [false, true] {
        let name = try { make(fail)?.inner.name } except err { println("caught {}", err.name); "none" }
        println("name {name}")
    }
}

// `From` runs where the error leaves.
@derive(Debug)
struct Code(int)
implement From<string> for Code { func from(s: string) -> Code { println("from {s}"); Code(s.len() as int) } }

func converts(n: int) raises Code -> int { check(n)?; n }
func raisesOther() raises Code { raise "other".toString() }
func clause() raises Code {
    try raises Code { raise "in try".toString() } except err { println("{err:?}"); raise err }
}

func main() {
    println("{:?}", run())
    endings()
    moves()
    println("{:?} {:?} {:?} {:?}", converts(1), converts(7), raisesOther(), clause())
}
