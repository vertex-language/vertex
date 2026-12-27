// Errors in harder places: async code, macros, generics, traits, classes,
// references, drops, and values set only where a call worked.

package main

import "task"
import "io"
import "fmt"
import "fs"
import { ParseIntError } from "num"
import { Error as StdError } from "error"

macro tryOr($e:expr, $d:expr) {
    {
        let (v, err) = $e
        if err != nil { $d } else { v }
    }
}

struct Noisy { name: string }
implement Drop for Noisy { func drop(&mut self) { println("drop {}", self.name) } }

func make(ok: bool) -> (Noisy, error) {
    if !ok { return (nil, error("cannot make")) }
    Noisy { name: "n".toString() }
}

async func step(n: int) -> (int, error) {
    if n > 2 { return (nil, error("step {n}")) }
    n + 1
}

async func steps() -> (int, error) {
    var total = 0
    for i in 0..5 {
        let (v, err) = step(i).await
        if err != nil {
            println("async: {err}")
            break
        }
        total += v
        step(0).await?
    }
    total
}

func first<T: Clone>(xs: &[T]) -> (T, error) {
    let Some(x) = xs.first() else { return (nil, error("empty list")) }
    x.clone()
}

trait Load { func load(&self, key: &string) -> (string, error) }
class Cache { var hits: int }
implement Load for Cache {
    func load(&self, key: &string) -> (string, error) {
        self.hits += 1
        if key == "x" { return (nil, error("no {key} after {}", self.hits)) }
        format("<{key}>")
    }
}

func refs<a>(m: &a string) -> (&a string, &a string, error) {
    let Some((a, b)) = m.splitOnce("=") else { return (nil, nil, error("no `=` in {m:?}")) }
    (a, b)
}

func typed(s: &string) -> (int, error<ParseIntError>) { s.parse<int>()? }
func widened(s: &string) -> (int, error) { typed(s)? }
func chain(s: &string) -> (int, error) {
    let n = typed(s).context("first")?
    let m = widened("12x").context(format("second, after {n}"))?
    n + m
}

func nestedValue() -> (Option<int>, error) { None }
func reassign() -> (int, error) {
    var (n, err) = widened("4")
    if err != nil { return (nil, err) }
    n *= 2
    let (n, err) = widened("z")
    if err != nil { return -1 }
    n
}
func matchArm(k: int) -> (string, error) {
    match k {
        0 => return (nil, error("zero"))
        1 => "one".toString()
        _ => {
            let (x, err) = widened("9")
            if err != nil { return (nil, err) }
            format("{x}")
        }
    }
}
func shadow() -> error {
    let err = fs.createDirBlocking("/nope/a/b").context("making b")
    if err != nil {
        if let Some(e) = err.downcastRef<io.Error>() { println("{:?}", e.kind()) }
        return err
    }
}
func ioErr() -> error<io.Error> {
    let err = fs.createDirBlocking("/nope/a/b")
    if err != nil {
        if err.kind() == io.ErrorKind.NotFound { return }
        return err
    }
}

func main() -> error {
    println("{}", tryOr(widened("5"), 0) + tryOr(widened("?"), 100))
    let (n, err) = make(true)
    if err != nil { return err }
    let (m, err) = make(false)
    if err != nil { println("{err}, but have {}", n.name) } else { println("{}", m.name) }
    println("{}", task.blockOn(steps())?)
    println("{:?} {:?}", first(&[3, 4]), first<int>(&[]))
    let c = Cache { hits: 0 }
    let d: Box<dyn Load> = Box.new(c)
    println("{:?} {:?}", d.load("ab"), d.load("x"))
    let (a, b, err) = refs("k=v")
    if err != nil { return err }
    println("{a} {b} {:?}", refs("kv"))
    println("{:?} {:?}", chain("1"), chain("q"))
    println("{:?} {:?} {:?} {:?}", matchArm(0), matchArm(1), matchArm(2), nestedValue())
    // The system's own words after `making b: ` differ by platform.
    println("{} {:?}", format("{}", shadow().unwrapErr()).startsWith("making b: "), ioErr())
    let blocks = async {
        let (x, err) = step(9).await
        if err != nil { return -1 }
        x
    }
    println("{}", task.blockOn(blocks))
    let _ = make(true)
    let e: error = error("plain")
    let boxed: Vec<error> = vec[e, error("two"), AnyError.new(ParseLike)]
    println("{:?}", boxed)
}

@derive(Debug)
struct ParseLike
implement fmt.Display for ParseLike { func fmt(&self, f: &mut fmt.Formatter) -> error<fmt.Error> { f.writeStr("parse-like")? } }
implement StdError for ParseLike {}
