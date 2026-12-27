# Vertex usage

Vertex is **Rust with fourteen exceptions**. Programs are written, checked and compiled
with Rust's meaning: ownership, borrowing, traits, generics, errors as values and `?`,
async. The fourteen exceptions change how some of it is spelled, using syntax taken from
Go, Swift, TypeScript and Scala. Functions that can fail are spelled as in Go,
`-> (T, error)`, and checked as in Rust (see [Errors](#errors)).

This guide shows each feature as a pair: the Rust code first, then the same code in
Vertex. It covers `.vs` source files. The formal grammar is
[grammar.md](grammar.md), and Rust's own grammar is
[rust_grammar.md](rust_grammar.md).

---

## Contents

1. [The fourteen exceptions](#the-fourteen-exceptions)
2. [Hello, packages and imports](#hello-packages-and-imports)
3. [Variables and mutability](#variables-and-mutability)
4. [Types](#types)
5. [Functions](#functions)
6. [Line breaks, not semicolons](#line-breaks-not-semicolons)
7. [Control flow](#control-flow)
8. [Structs](#structs)
9. [Enums and `match`](#enums-and-match)
10. [Methods: `implement` and flat receivers](#methods-implement-and-flat-receivers)
11. [Traits](#traits)
12. [Ownership and borrowing](#ownership-and-borrowing)
13. [Lifetimes](#lifetimes)
14. [Errors](#errors)
15. [Function literals and `func` values](#function-literals-and-func-values)
16. [Classes](#classes)
17. [Collections and iterators](#collections-and-iterators)
18. [Strings and formatting](#strings-and-formatting)
19. [Attributes](#attributes)
20. [Visibility and naming](#visibility-and-naming)
21. [Threads and async](#threads-and-async)
22. [Networking](#networking)
23. [GPU kernels](#gpu-kernels)
24. [`unsafe` and C](#unsafe-and-c)
25. [Using Vertex from Rust](#using-vertex-from-rust)
26. [Built-ins](#built-ins)
27. [Macros](#macros)
28. [A complete program](#a-complete-program)
29. [Quick reference](#quick-reference)

---

## The fourteen exceptions

Everything not in this table is written as in Rust.

| # | Rust | Vertex | Source |
| --- | --- | --- | --- |
| 1 | `mod`, `use std::fs;`, `use a::B;` | `package main`, `import "fs"`, `import { B } from "a"` | Go, TypeScript |
| 2 | `i64`, `f64`, `usize`, `String`, `&str`, `!` | `int64`, `float64`, `uint`, `string`, `&string`, `never` | Go |
| 3 | `Rc<RefCell<T>>` | `class` | Swift |
| 4 | `fn` | `func` | Go, Swift |
| 5 | `let mut x` | `var x` | Swift, Go |
| 6 | `pub`, `pub(crate)` | `public`, `internal` | Swift |
| 7 | `fs::read_to_string`, `Status::Todo` | `fs.readText`, `Status.Todo` | Go, Swift |
| 8 | `impl Task { … }` | `implement Task { … }`, or flat `func (t: &Task) m()` | Rust spelled out, Go |
| 9 | `#[derive(Debug)]` | `@derive(Debug)` | Swift |
| 10 | `;`, commas after fields, variants and arms | line breaks (`;` only to share a line) | Swift, Scala, Go |
| 11 | `snake_case` | `camelCase` (`PascalCase` for types, traits, variants) | TypeScript, Swift |
| 12 | `println!`, `format!`, `vec!`, `macro_rules!` | `println`, `format`, `vec`, `macro` | Go |
| 13 | `'a`, `&'a T`, `&'static str`, `'outer:` | `a`, `&a T`, `&static string`, `outer:` | Go, Swift |
| 14 | `move \|x\| x + 1`, `Rc<dyn Fn(u32)>` | `func(x) { x + 1 }`, `func(uint32)` | Go |

---

## Hello, packages and imports

```rust
// Rust
use std::fs;

fn main() {
    let text = fs::read_to_string("notes.txt").unwrap();
    println!("{} bytes", text.len());
}
```

```vertex
// Vertex
package main

import "fs"

func main() {
    let text = fs.readTextBlocking("notes.txt").unwrap()
    println("{} bytes", text.len())
}
```

A folder is a package, and every `.vs` file in it belongs to it. `func main()` in package
`main` is the entry point. A module is a folder with a `vs.mod` and every package under
it, as in Go (Rust's crate): it's built as one unit, has one version, and is what a
dependency names.

No file name is special, so there's no `lib.vs` (Rust's `lib.rs`). The `package`
line decides what a module builds, as in Go: `package main` is a program, any other name a
library. By convention the file that documents a package is named after it
(`http/http.vs`, `io/io.vs` in std), and a program's `func main()` is in `main.vs`.

The folder holding `vs.mod` is the module's root package, and the folders under it are
its other packages. A folder whose files say `package main` is a program of its own, with
the folders under it; it imports the module's library by name. So a library can carry its
examples in `examples/<name>/`, built by `vertex build` and run with
`vertex run ./examples/<name>`.

An import path says who owns the code it names:

| Path | Names | Example |
| --- | --- | --- |
| A bare name | The Vertex project: a standard library package, or a package of an official module declared in `deps` | `"fs"`, `"sync/atomic"`, `"http"` |
| `@scope/name` | A community module's package, under its owner's scope | `"@acme/web"`, `"@acme/web/router"` |
| `./` or `../` | This module's own folders, relative to the importing package | `"./geometry"`, `"../shared"` |

There's no `std/` prefix: only the Vertex project can publish bare names, so they can't
collide with std. A module can also import its own packages by its own name.

> [!NOTE]
> Use `vertex new`, `vertex run`, `vertex build`, `vertex test`,
> `vertex add`, `vertex rm`, `vertex update`, `vertex sync`, and `vertex tree`
> to work with modules (`vs.mod` and `vs.sum`); `vertex run file.vs` runs a
> single file without a manifest.
> `vs.mod` and `vs.sum` use a static subset of Apple Pkl: `name = "geo"`,
> `version = "0.1.0"`, `kind = "macro"` for a procedural-macro module,
> `features { ... }` + `defaultFeatures { ... }` for optional features
> (unifying across the dependency graph, enabled via `-F`/`--features`,
> `--all-features`, `--no-default` or dependency blocks), `deps { ... }` /
> `devDeps { ... }` / `patch { ... }`, `links { ... }` for native libraries,
> `target { macos { ... } }` for platform-specific deps and links, and `//` comments.
> `vsc` stays available for build systems (`--extern NAME=PATH`, `--proc-macro NAME=PATH`,
> `--test`, `--module-type=lib|proc-macro`) and automatically loads `core`, `alloc` and `std`
> (`"fs"`, `"io"`, `"bytes"`, `"net"`, `"task"`, `"thread"`, `"sync"`, `"macros"`,
> `"channel"`, `"time"`, `"collections"`, …).

Imports come in three forms, and may be prefixed with `public` or `internal` to re-export
the imported items or macros (Rust's `pub use`):

1. **Package shorthand (`import "fs"`):** binds the last segment of the path (`fs`) as a package namespace. Best for free-function packages (`fs.readText`, `task.join`).
2. **Named imports (`import { HashMap } from "collections"`):** brings specific types, traits, functions or `.vsx` components directly into the file's scope, optionally renamed with `as`.
3. **Aliased package or combined (`import geo from "./geometry"`, `import http, { Error as HttpError } from "http"`):** binds the package to a name you give, alone or alongside named imports.

```rust
// Rust
mod geometry;
use std::collections::HashMap;
use std::io::{Error as IoError, Read};
use std::sync::{Arc, Mutex};
use crate::geometry::Point;
```

```vertex
// Vertex
package main

import { HashMap } from "collections"
import { Read, Error as IoError } from "io"
import { Arc, Mutex } from "sync"
import http, { Error as HttpError } from "http"
import geo, { Point } from "./geometry"

func main() {
    let scores: HashMap<string, int64> = HashMap.new()
    let shared = Arc.new(Mutex.new(0))
    let origin = Point { x: 0.0, y: 0.0 }
}
```

Rust's prelude needs no import: `Option`, `Some`, `None`, `Result`, `Ok`, `Err`, `Vec`,
`Box`, and traits such as `Clone`, `Copy`, `Default`, `Drop`, `From`, `Into`, `Iterator`
and `Fn`. Other traits (such as `Read` from `io`) are imported with `{ Read }` to call
their methods on a value. An import path can end in an enum to bring in its variants:
`import { Less, Greater } from "cmp/Ordering"`.

---

## Variables and mutability

```rust
// Rust
let x = 5;
let mut count = 0;
count += 1;

let x = x * 2;                          // shadowing

let (mut a, b) = (1, 2);
a += b;

if let Some(mut n) = parse("41") {
    n += 1;
}
```

```vertex
// Vertex
let x = 5
var count = 0
count += 1

let x = x * 2                           // shadowing

let (var a, b) = (1, 2)
a += b

if let Some(var n) = parse("41") {
    n += 1
}
```

`var` appears wherever Rust writes `mut` on a binding: `var x`, `Some(var n)`,
`func(var acc, x)`, `for var line in lines`. `var (a, b) = t` makes every binding in the
pattern mutable. `&mut`, `*mut` and `ref mut` keep their spelling, because they describe
a reference, not a binding.

---

## Types

| Rust | Vertex |
| --- | --- |
| `i8` `i16` `i32` `i64` | `int8` `int16` `int32` `int64` |
| `u8` `u16` `u32` `u64` | `uint8` `uint16` `uint32` `uint64` |
| `isize`, `usize` | `int`, `uint` |
| `f32`, `f64` | `float32`, `float64` |
| `f16` (unstable), no Rust type | `float16`, `bfloat16` |
| `bool`, `char` | `bool`, `char` |
| `String` | `string` |
| `&str` | `&string` |
| `()` | `()` |
| `!` | `never` |

```rust
// Rust
let age: u8 = 42;
let big: i64 = -9_000_000_000;
let ratio: f64 = 0.75;
let count: usize = items.len();
let name: String = "Ada".to_string();
let greeting: &str = "hello";
let pair: (i32, &str) = (1, "one");
let grid: [[u8; 3]; 2] = [[0; 3]; 2];
let part: &[u8] = &bytes[1..3];
fn fail() -> ! { panic!("stop") }
```

```vertex
// Vertex
let age: uint8 = 42
let big: int64 = -9_000_000_000
let ratio: float64 = 0.75
let count: uint = items.len()
let name: string = "Ada".toString()
let greeting: &string = "hello"
let pair: (int32, &string) = (1, "one")
let grid: [[uint8; 3]; 2] = [[0; 3]; 2]
let part: &[uint8] = &bytes[1..3]
func fail() -> never { panic("stop") }
```

Casts use `as`, as in Rust: `let n = count as int64`.

`float16` is IEEE 754 half precision (Rust's unstable `f16`). `bfloat16` is
the top 16 bits of a `float32`: the same range with 8 bits of precision, the
format ML training uses. Both are ordinary types on every target: GPUs do
them in hardware, and CPUs widen to `float32`, compute, and round back to
nearest-even, which gives the same results bit for bit. Literals take a
suffix, `0.1f16` and `0.1bf16`, or the type from context. They print with
the fewest digits that read back as the same value, so `0.1f16` shows `0.1`.
`float16`/`bfloat16` convert losslessly into `float32` and `float64`
(`From`), and have the bit-level methods and constants (`toBits`, `isNan`,
`abs`, `copysign`, `MAX`, `EPSILON`, …). For math (`sqrt`, `sin`, …),
convert to `float32` and back.

### SIMD vectors

`Simd<T, N>` (Rust's `core::simd`) holds `N` lanes of one number type and
operates on them together. The prelude names the common shapes after Rust's
(`f32x4`) with Vertex's element names: `float32x4`, `uint8x16`, `int32x3`,
`float16x8`, `bfloat16x8`, `float64x2` and so on, for 2 to 64 lanes.

```vertex
let a = float32x4.fromArray([1.0, 2.0, 3.0, 4.0])
let c = a * float32x4.splat(0.5) + a     // lane by lane: [1.5, 3.0, 4.5, 6.0]
let total = c.reduceSum()                // 15.0
let y = c[1]                             // 3.0
let m = c.min(a).reduceMax()             // 4.0
```

- `+ - * / %`, unary `-`, and for integers `& | ^ !`, work lane by lane, as
  do `+=` and the other compound assignments. Integer lanes wrap on
  overflow, like Rust's vectors; dividing by a zero lane panics.
- `min`, `max` and `clamp` lane by lane; `reduceSum`, `reduceProduct`,
  `reduceMin` and `reduceMax` across the lanes. Float `min`/`max` skip a
  NaN lane in favor of the other value.
- `splat`, `fromArray`, `toArray`, `asArray`, `v[i]`, `LEN`, `==`, `{:?}`
  (prints the lanes) and `Default`.
- A vector takes its lane count rounded up to a power of two and is aligned
  to its size, so `float32x3` is 16 bytes, as in Metal and WGSL. For a
  packed form, use `[float32; 3]`.
- The same code runs on CPUs, GPUs and in `const` evaluation. Where a
  target has the 16-byte shape natively (`float32x4`, `int32x4`, `int16x8`,
  `float64x2`), `+ - *` compile to one vector instruction; other shapes and
  operations are done lane by lane.
- Masks and lane-wise comparisons are not in yet.

---

## Functions

```rust
// Rust
fn add(a: i32, b: i32) -> i32 {
    a + b
}

fn greet(name: &str) {
    println!("hello, {name}");
}

fn largest<T: PartialOrd + Copy>(items: &[T]) -> T {
    let mut best = items[0];
    for &item in items {
        if item > best {
            best = item;
        }
    }
    best
}

fn describe<T>(value: T) -> String
where
    T: std::fmt::Debug,
{
    format!("{value:?}")
}
```

```vertex
// Vertex (with import "fmt")
func add(a: int32, b: int32) -> int32 {
    a + b
}

func greet(name: &string) {
    println("hello, {name}")
}

func largest<T: PartialOrd + Copy>(items: &[T]) -> T {
    var best = items[0]
    for &item in items {
        if item > best {
            best = item
        }
    }
    best
}

func describe<T>(value: T) -> string
where
    T: fmt.Debug,
{
    format("{value:?}")
}
```

As in Rust, a function's last expression is its return value. Parameters are positional:
`add(1, 2)`.

Explicit generic arguments in an expression are written without Rust's `::`, on functions,
methods, types and variants alike. An annotation works too, as in Rust.

```rust
// Rust
let n = "5".parse::<i64>().unwrap();
let words = line.split(' ').collect::<Vec<_>>();
let size = std::mem::size_of::<u64>();
let empty = Vec::<i32>::new();
let none = None::<i32>;
```

```vertex
// Vertex
let n = "5".parse<int64>().unwrap()
let words = line.split(' ').collect<Vec<_>>()
let size = mem.sizeOf<uint64>()
let empty = Vec<int32>.new()
let none = Option<int32>.None
```

`<` after a name starts generic arguments only where it can't be a comparison: what's
inside reads as types (`PascalCase` names, built-in types like `int32`, `&T`, `[T]`), and
the `>` is followed by `(`, `.`, `{` or the end of the expression. `a < b` and
`(a < b, c > (d))` stay comparisons, because values are `camelCase`. A constant argument
that is a bare name goes in braces: `count<{ n }>()`.

---

## Line breaks, not semicolons

A line break ends a statement, the way `;` does in Rust. A line that starts with `.` or a
binary operator continues the line before it, so method chains break before each call.

```rust
// Rust
let total = orders
    .iter()
    .filter(|o| o.paid)
    .map(|o| o.amount)
    .sum::<u64>();

let ok = has_name
    && has_email
    && age >= 18;

let a = 1; let b = 2;
```

```vertex
// Vertex
let total: uint64 = orders
    .iter()
    .filter(func(o) { o.paid })
    .map(func(o) { o.amount })
    .sum()

let ok = hasName
    && hasEmail
    && age >= 18

let a = 1; let b = 2
```

`;` is only for putting two statements on one line. The same rule separates struct fields,
enum variants and `match` arms, which Rust separates with commas:

```rust
// Rust
struct Point { x: f64, y: f64 }

enum Shape {
    Circle(f64),
    Rect { w: f64, h: f64 },
}

let area = match shape {
    Shape::Circle(r) => 3.14 * r * r,
    Shape::Rect { w, h } => w * h,
};
```

```vertex
// Vertex
struct Point { x: float64; y: float64 }

enum Shape {
    Circle(float64)
    Rect { w: float64; h: float64 }
}

let area = match shape {
    Shape.Circle(r) => 3.14 * r * r
    Shape.Rect { w, h } => w * h
}
```

Lists of values keep their commas: arguments, parameters, tuples, struct literals,
`vec[1, 2, 3]`, and the fields inside a pattern like `Shape.Rect { w, h }`.

**Block values.** A block's value is its last expression. Rust uses a trailing `;` to turn
that value into `()`. In Vertex, a block whose type is `()` simply discards the value:

```rust
// Rust
fn remember(map: &mut HashMap<u64, Task>, t: Task) {
    map.insert(t.id, t);                  // the `;` discards the Option<Task>
}
```

```vertex
// Vertex
func remember(m: &mut HashMap<uint64, Task>, t: Task) {
    m.insert(t.id, t)                     // the function returns (), so the Option<Task> is discarded
}
```

---

## Control flow

```rust
// Rust
let label = if n < 0 { "negative" } else if n == 0 { "zero" } else { "positive" };

for i in 0..10 {
    println!("{i}");
}

for i in (1..=3).rev() {
    println!("{i}");
}

let mut tries = 0;
while tries < 3 {
    tries += 1;
}

let found = loop {
    if let Some(x) = next() {
        break x;
    }
};

'outer: for row in &grid {
    for &cell in row {
        if cell == 0 {
            break 'outer;
        }
    }
}
```

```vertex
// Vertex
let label = if n < 0 { "negative" } else if n == 0 { "zero" } else { "positive" }

for i in 0..10 {
    println("{i}")
}

for i in (1..=3).rev() {
    println("{i}")
}

var tries = 0
while tries < 3 {
    tries += 1
}

let found = loop {
    if let Some(x) = next() {
        break x
    }
}

outer: for row in &grid {
    for &cell in row {
        if cell == 0 {
            break outer
        }
    }
}
```

`if`, `match`, `loop` and blocks are expressions, as in Rust. Rust has no `?:`; use `if`.

Without the `'`, `break name` reads as Rust's `break 'name` when an enclosing loop or block
is labeled `name`, and as `break name` (a value) otherwise. `break outer outer + 1` is the
label `outer` with a value. To break with a value that has the same name as an enclosing
label, parenthesize it: `break (outer)`. As in Rust, labels don't reach into function
literals.

---

## Structs

```rust
// Rust
#[derive(Debug, Clone, PartialEq)]
struct Task {
    id: u64,
    title: String,
    done: bool,
}

struct Meters(f64);                       // tuple struct
struct Marker;                            // unit struct

let id = 7;
let title = "write docs".to_string();
let t = Task { id, title, done: false };
let copy = Task { done: true, ..t.clone() };
let Task { id, title, .. } = t;
let m = Meters(3.5);
println!("{}", m.0);
```

```vertex
// Vertex
@derive(Debug, Clone, PartialEq)
struct Task {
    id: uint64
    title: string
    done: bool
}

struct Meters(float64)                    // tuple struct
struct Marker                             // unit struct

let id = 7
let title = "write docs".toString()
let t = Task { id, title, done: false }
let copy = Task { done: true, ..t.clone() }
let Task { id, title, .. } = t
let m = Meters(3.5)
println("{}", m.0)
```

Fields are one per line, or separated by `;` on one line. Struct literals keep commas,
the `id` shorthand and `..base`, as in Rust.

`Marker.hello()` names the method `hello` on the type `Marker` (exception 7), the way
`Task.new()` does, so a method taking `self` is called on a value. For a unit struct, put
the value in parentheses: `(Marker).hello()`, or bind it first: `let m = Marker`.

---

## Enums and `match`

```rust
// Rust
#[derive(Debug)]
enum Event {
    Quit,
    Key(char),
    Click { x: i32, y: i32 },
}

fn describe(e: &Event) -> String {
    match e {
        Event::Quit => "quit".to_string(),
        Event::Key(c) if c.is_ascii_digit() => format!("digit {c}"),
        Event::Key(c) => format!("key {c}"),
        Event::Click { x, y } => format!("click at {x},{y}"),
    }
}

fn bucket(n: u32) -> &'static str {
    match n {
        0 => "none",
        small @ 1..=9 if small % 2 == 0 => "small even",
        1..=9 => "small odd",
        _ => "many",
    }
}

fn ends(v: &[i32]) -> Option<(i32, i32)> {
    match v {
        [first, .., last] => Some((*first, *last)),
        [only] => Some((*only, *only)),
        [] => None,
    }
}
```

```vertex
// Vertex
@derive(Debug)
enum Event {
    Quit
    Key(char)
    Click { x: int32; y: int32 }
}

func describe(e: &Event) -> string {
    match e {
        Event.Quit => "quit".toString()
        Event.Key(c) if c.isAsciiDigit() => format("digit {c}")
        Event.Key(c) => format("key {c}")
        Event.Click { x, y } => format("click at {x},{y}")
    }
}

func bucket(n: uint32) -> &static string {
    match n {
        0 => "none"
        small @ 1..=9 if small % 2 == 0 => "small even"
        1..=9 => "small odd"
        _ => "many"
    }
}

func ends(v: &[int32]) -> Option<(int32, int32)> {
    match v {
        [first, .., last] => Some((*first, *last))
        [only] => Some((*only, *only))
        [] => None
    }
}
```

Discriminants and `if let` / `let … else` / `while let` work as in Rust:

```rust
// Rust
#[repr(i32)]
enum Whence { Set = 0, Cur = 1, End = 2 }

if let Event::Key(c) = event {
    println!("{c}");
}

let Some(user) = find(id) else {
    return Err(Error::NotFound);
};

while let Some(top) = stack.pop() {
    println!("{top}");
}
```

```vertex
// Vertex
@repr(int32)
enum Whence { Set = 0; Cur = 1; End = 2 }

if let Event.Key(c) = event {
    println("{c}")
}

let Some(user) = find(id) else {
    return Err(Error.NotFound)
}

while let Some(top) = stack.pop() {
    println("{top}")
}
```

---

## Methods: `implement` and flat receivers

Methods go in an `implement` block, which is Rust's `impl` spelled out. A type's own
methods can also be written one at a time with a Go-style receiver. Both forms mean the
same thing.

```rust
// Rust
impl Task {
    pub fn new(id: u64, title: String) -> Task {
        Task { id, title, done: false }
    }

    pub fn is_open(&self) -> bool {
        !self.done
    }

    pub fn finish(&mut self) {
        self.done = true;
    }

    pub fn into_title(self) -> String {
        self.title
    }
}

let mut t = Task::new(1, "ship".to_string());
t.finish();
```

```vertex
// Vertex: a block
implement Task {
    public func new(id: uint64, title: string) -> Task {
        Task { id, title, done: false }
    }

    public func isOpen(&self) -> bool {
        !self.done
    }

    public func finish(&mut self) {
        self.done = true
    }

    public func intoTitle(self) -> string {
        self.title
    }
}

var t = Task.new(1, "ship".toString())
t.finish()
```

```vertex
// Vertex: flat receivers, the same methods
public func (t: &Task) isOpen() -> bool { !t.done }
public func (t: &mut Task) finish() { t.done = true }
public func (t: Task) intoTitle() -> string { t.title }
```

| Rust receiver | Vertex block | Vertex flat |
| --- | --- | --- |
| `&self` | `&self` | `(t: &Task)` |
| `&mut self` | `&mut self` | `(t: &mut Task)` |
| `self` | `self` | `(t: Task)` |
| `mut self` | `var self` | `(var t: Task)` |

The usual style: flat functions for a type's own methods, and a block when you have an
associated function such as `new` or a large type. A type can mix both, but each method
name is defined once.

Generic types work the same way. In a flat receiver, naming the type parameter introduces
it, as in Go. Bounds need a block:

```rust
// Rust
struct Stack<T> {
    items: Vec<T>,
}

impl<T> Stack<T> {
    fn push(&mut self, item: T) { self.items.push(item); }
    fn pop(&mut self) -> Option<T> { self.items.pop() }
}

impl<T: std::fmt::Display> Stack<T> {
    fn show(&self) {
        for item in &self.items {
            println!("{item}");
        }
    }
}
```

```vertex
// Vertex (with import "fmt")
struct Stack<T> {
    items: Vec<T>
}

func (s: &mut Stack<T>) push(item: T) { s.items.push(item) }
func (s: &mut Stack<T>) pop() -> Option<T> { s.items.pop() }

implement<T: fmt.Display> Stack<T> {
    func show(&self) {
        for item in &self.items {
            println("{item}")
        }
    }
}
```

---

## Traits

```rust
// Rust
trait Shape {
    fn area(&self) -> f64;
    fn name(&self) -> String {
        "shape".to_string()
    }
}

struct Circle { r: f64 }

impl Shape for Circle {
    fn area(&self) -> f64 { 3.14 * self.r * self.r }
    fn name(&self) -> String { "circle".to_string() }
}

fn total_area(shapes: &[Box<dyn Shape>]) -> f64 {
    shapes.iter().map(|s| s.area()).sum()
}

fn print_area(s: &impl Shape) {
    println!("{} has area {}", s.name(), s.area());
}

fn biggest<S: Shape>(a: S, b: S) -> S {
    if a.area() >= b.area() { a } else { b }
}
```

```vertex
// Vertex
trait Shape {
    func area(&self) -> float64
    func name(&self) -> string {
        "shape".toString()
    }
}

struct Circle { r: float64 }

implement Shape for Circle {
    func area(&self) -> float64 { 3.14 * self.r * self.r }
    func name(&self) -> string { "circle".toString() }
}

func totalArea(shapes: &[Box<dyn Shape>]) -> float64 {
    shapes.iter().map(func(s) { s.area() }).sum()
}

func printArea(s: &impl Shape) {
    println("{} has area {}", s.name(), s.area())
}

func biggest<S: Shape>(a: S, b: S) -> S {
    if a.area() >= b.area() { a } else { b }
}
```

A trait is always implemented in an explicit `implement Trait for Type` block. The block is
checked against the trait, so a missing or misspelled method is an error where it's written.

Standard traits work the same way. Their method names use `camelCase`:

```rust
// Rust
use std::fmt;
use std::ops::Add;

#[derive(Clone, Copy, Debug, PartialEq)]
struct Point { x: f64, y: f64 }

impl Add for Point {
    type Output = Point;
    fn add(self, o: Point) -> Point {
        Point { x: self.x + o.x, y: self.y + o.y }
    }
}

impl fmt::Display for Point {
    fn fmt(&self, f: &mut fmt::Formatter) -> fmt::Result {
        write!(f, "({}, {})", self.x, self.y)
    }
}

impl Default for Point {
    fn default() -> Point { Point { x: 0.0, y: 0.0 } }
}

struct Countdown(u32);

impl Iterator for Countdown {
    type Item = u32;
    fn next(&mut self) -> Option<u32> {
        if self.0 == 0 { None } else { self.0 -= 1; Some(self.0 + 1) }
    }
}
```

```vertex
// Vertex
import "fmt"
import { Add } from "ops"

@derive(Clone, Copy, Debug, PartialEq)
struct Point { x: float64; y: float64 }

implement Add for Point {
    type Output = Point
    func add(self, o: Point) -> Point {
        Point { x: self.x + o.x, y: self.y + o.y }
    }
}

implement fmt.Display for Point {
    func fmt(&self, f: &mut fmt.Formatter) -> error<fmt.Error> {
        write(f, "({}, {})", self.x, self.y)?
    }
}

implement Default for Point {
    func default() -> Point { Point { x: 0.0, y: 0.0 } }
}

struct Countdown(uint32)

implement Iterator for Countdown {
    type Item = uint32
    func next(&mut self) -> Option<uint32> {
        if self.0 == 0 { None } else { self.0 -= 1; Some(self.0 + 1) }
    }
}
```

`write(f, "…", …)` and `writeln` are Rust's `write!` and `writeln!`: they call `f.writeFmt(…)`
and allocate nothing. `write` is a built-in only when its second argument is a string literal,
since ordinary functions share the name (`ptr.write`); `writeln` is reserved.

---

## Ownership and borrowing

The rules are Rust's: values move by default, `Copy` types are copied, `.clone()` makes an
explicit copy, and a value can have one `&mut` borrow or any number of `&` borrows.

```rust
// Rust
let a = String::from("hi");
let b = a;                                // moved
// println!("{a}");                       // error[E0382]: borrow of moved value: `a`
let c = b.clone();

fn len(s: &str) -> usize { s.len() }
fn shout(s: &mut String) { s.push('!'); }
fn consume(s: String) -> usize { s.len() }

let mut msg = "hello".to_string();
shout(&mut msg);
let n = len(&msg);
let m = consume(msg);                     // msg is moved

let nums = vec![1, 2, 3, 4];
let middle: &[i32] = &nums[1..3];
for n in &nums { println!("{n}"); }       // borrow each
for n in nums { println!("{n}"); }        // consume the Vec
```

```vertex
// Vertex
let a = "hi".toString()
let b = a                                 // moved
// println("{a}")                         // error[E0382]: borrow of moved value: `a`
let c = b.clone()

func len(s: &string) -> uint { s.len() }
func shout(s: &mut string) { s.push('!') }
func consume(s: string) -> uint { s.len() }

var msg = "hello".toString()
shout(&mut msg)
let n = len(&msg)
let m = consume(msg)                      // msg is moved

let nums = vec[1, 2, 3, 4]
let middle: &[int32] = &nums[1..3]
for n in &nums { println("{n}") }         // borrow each
for n in nums { println("{n}") }          // consume the Vec
```

Errors carry Rust's error codes (E0382 use after move, E0499 two `&mut` borrows, E0505
move while borrowed), and Rust's explanations for them apply.

---

## Lifetimes

Lifetimes and loop labels work exactly as in Rust, without the single quote `'`: `'a` is
`a`, `&'a T` is `&a T`, `&'static str` is `&static string`, and `'outer:` is `outer:`. As
in Rust, most functions need no lifetime annotation at all.

```rust
// Rust
fn first_word(s: &str) -> &str {                       // elided
    s.split(' ').next().unwrap_or("")
}

fn longest<'a>(a: &'a str, b: &'a str) -> &'a str {
    if a.len() >= b.len() { a } else { b }
}

fn pick_first<'a, 'b>(a: &'a str, _b: &'b str) -> &'a str {
    a
}

const GREETING: &'static str = "hello";
```

```vertex
// Vertex
func firstWord(s: &string) -> &string {                // elided
    s.split(' ').next().unwrapOr("")
}

func longest<a>(a: &a string, b: &a string) -> &a string {
    if a.len() >= b.len() { a } else { b }
}

func pickFirst<a, b>(a: &a string, _b: &b string) -> &a string {
    a
}

const greeting: &static string = "hello"
```

A type that holds a borrow declares a lifetime parameter the same way:

```rust
// Rust
struct Highlight<'a> {
    text: &'a str,
    start: usize,
    end: usize,
}

impl<'a> Highlight<'a> {
    fn part(&self) -> &'a str {
        &self.text[self.start..self.end]
    }
}

let doc = String::from("hello world");
let h = Highlight { text: &doc, start: 0, end: 5 };
println!("{}", h.part());                // hello
```

```vertex
// Vertex
struct Highlight<a> {
    text: &a string
    start: uint
    end: uint
}

implement<a> Highlight<a> {
    func part(&self) -> &a string {
        &self.text[self.start..self.end]
    }
}

let doc = string.from("hello world")
let h = Highlight { text: &doc, start: 0, end: 5 }
println("{}", h.part())                  // hello
```

| Rust | Vertex |
| --- | --- |
| `&'a T`, `&'a mut T` | `&a T`, `&a mut T` |
| `fn f<'a>(x: &'a T, y: &'a T) -> &'a T` | `func f<a>(x: &a T, y: &a T) -> &a T` |
| `struct S<'a> { r: &'a T }` | `struct S<a> { r: &a T }` |
| `impl<'a> S<'a>` | `implement<a> S<a>` |
| `'a: 'b` | `a: b` |
| `T: 'a` | `T: a` |
| `&'static str` | `&static string` |
| `for<'a> Fn(&'a T)` | `for<a> Fn(&a T)` |
| `&'_ T` | `&_ T` (or `&T`) |
| `'outer: loop { break 'outer }` | `outer: loop { break outer }` |

Lifetimes are `camelCase` (`a`, `src`), while type parameters are `PascalCase` (`T`, `Item`).

---

## Errors

Errors are values. A function that can fail says so at the end of what it returns, as in Go:

```vertex
// Vertex
package main

import "fs"

func readPort(path: &string) -> (uint16, error) {
    let text = fs.readTextBlocking(path)?
    if text.isEmpty() {
        return (nil, error("{path} is empty"))
    }
    text.trim().parse<uint16>()?
}

func main() -> error {
    let (port, err) = readPort("port.txt")
    if err != nil {
        println("using 8080: {err}")
        return
    }
    println("listening on {port}")

    let other = readPort("other.txt").context("reading the other port")?
    println("and on {other}")
}
```

| Vertex | Meaning |
| --- | --- |
| `func f() -> (T, error)` | returns a `T`, or an error |
| `func f() -> (A, B, error)` | returns an `A` and a `B`, or an error |
| `func f() -> error` | returns nothing, or an error |
| `func f() -> (T, error<E>)` | the same, where every error is an `E` |
| `value`, `return value` | succeed; in an `-> error`, reach the end or `return` |
| `return (nil, err)` | fail, with a `nil` for each value |
| `return err` | fail, in an `-> error` |
| `f()?` | take the value, or pass the error up |
| `let (x, err) = f()`, then `if err != nil { … }` | take the value, or handle the error here |
| `let err = f()`, then `if err != nil { … }` | the same, when there's no value |
| `error("no port in {path}")` | an error with a message, written like `println` |
| `f().context("loading the config")?` | say what was being done |

`error` is any error: `?` and `return (nil, err)` turn every type that implements `Error`
into one, whether it comes from `io`, `num` or your own code. `error` goes last.

**Checking an error.** `if err != nil` goes on the line right after the call. `err` exists
only in its block, and `x` only where there was no error, so leaving the block out, or
carrying on after it as if `x` were there, doesn't compile. If the block doesn't leave, use
`x` in an `else`:

```vertex
let (port, err) = readPort("port.txt")
if err != nil {
    println("no port: {err}")
} else {
    println("port {port}")
}
```

**Ignoring an error** has to be on purpose. `f()` on its own and `let (x, _) = f()` are
compile errors; `let _ = f()` isn't.

**`nil`** isn't a value, and is written only in `err != nil` and `return (nil, err)`. A
value that may be missing is an `Option`, and its `None`.

**An error type of your own.** When callers need to tell errors apart, name the type:
`error<ConfigError>`. `?` converts to it with `From`, as in Rust.

```rust
// Rust
use std::{fs, io, num::ParseIntError};

#[derive(Debug)]
enum ConfigError {
    Io(io::Error),
    Parse(ParseIntError),
    Missing(String),
}

impl From<io::Error> for ConfigError {
    fn from(e: io::Error) -> Self { ConfigError::Io(e) }
}

impl From<ParseIntError> for ConfigError {
    fn from(e: ParseIntError) -> Self { ConfigError::Parse(e) }
}

fn read_port(path: &str) -> Result<u16, ConfigError> {
    let text = fs::read_to_string(path)?;
    let Some(line) = text.lines().find(|l| l.starts_with("port=")) else {
        return Err(ConfigError::Missing("port".to_string()));
    };
    let port: u16 = line["port=".len()..].trim().parse()?;
    Ok(port)
}

fn main() -> Result<(), ConfigError> {
    let port = read_port("app.conf")?;
    println!("listening on {port}");

    let fallback = read_port("other.conf").unwrap_or(8080);
    let maybe = read_port("missing.conf").ok();
    match read_port("bad.conf") {
        Ok(p) => println!("{p}"),
        Err(ConfigError::Missing(key)) => println!("missing {key}"),
        Err(e) => return Err(e),
    }
    Ok(())
}
```

```vertex
// Vertex
package main

import "fs"
import "io"
import { ParseIntError } from "num"

@derive(Debug)
enum ConfigError {
    Io(io.Error)
    Parse(ParseIntError)
    Missing(string)
}

implement From<io.Error> for ConfigError {
    func from(e: io.Error) -> Self { ConfigError.Io(e) }
}

implement From<ParseIntError> for ConfigError {
    func from(e: ParseIntError) -> Self { ConfigError.Parse(e) }
}

func readPort(path: &string) -> (uint16, error<ConfigError>) {
    let text = fs.readTextBlocking(path)?
    let Some(line) = text.lines().find(func(l) { l.startsWith("port=") }) else {
        return (nil, ConfigError.Missing("port".toString()))
    }
    line["port=".len()..].trim().parse<uint16>()?
}

func main() -> error<ConfigError> {
    let port = readPort("app.conf")?
    println("listening on {port}")

    let fallback = readPort("other.conf").unwrapOr(8080)
    let maybe = readPort("missing.conf").ok()
    let (bad, err) = readPort("bad.conf")
    if err != nil {
        match err {
            ConfigError.Missing(key) => println("missing {key}")
            _ => return err
        }
    } else {
        println("{bad}")
    }
}
```

An `error<E>` whose `E` implements `Error` still passes up with `?` as a plain `error`. To
find out what a plain `error` is, ask it: `err.is<io.Error>()`, or
`err.downcastRef<io.Error>()`, which gives an `Option`. Both look under any `.context(…)`.

**`(T, error<E>)` is Rust's `Result<T, E>`**, wherever a type is written, and `error` alone
is the type `AnyError`. So a call without `?` has the methods of a `Result`: `unwrapOr`,
`mapErr`, `ok`. It can also be stored, as in a `Vec<(uint16, error)>`, or matched on with
`Ok` and `Err`. A function declared `-> Result<T, E>` returns its `Ok(…)` or `Err(…)` itself.

**Function types** are written the same way: `func(&string) -> (uint16, error)`,
`F: Fn(int) -> error`. So are function literals and methods, in traits and outside.

A `kernel func` can't return an `error`: a GPU thread has no caller to return it to.

`?` works on `Option` too, in a function that returns `Option`:

```rust
// Rust
fn middle_initial(name: &str) -> Option<char> {
    let middle = name.split(' ').nth(1)?;
    middle.chars().next()
}
```

```vertex
// Vertex
func middleInitial(name: &string) -> Option<char> {
    let middle = name.split(' ').nth(1)?
    middle.chars().next()
}
```

A panic (`panic("…")`, `.unwrap()` on `None`, an out-of-bounds index) exits with code 101,
as in Rust.

---

## Function literals and `func` values

A closure is written like a function without a name: `func(params) { body }`. The meaning
is Rust's closure. Parameter and return types are inferred where they can be.

```rust
// Rust
let double = |x: i64| x * 2;
let add = |a, b| a + b;
let greet = || println!("hi");

let evens: Vec<i64> = nums.iter().copied().filter(|n| n % 2 == 0).collect();
names.sort_by(|a, b| a.len().cmp(&b.len()));
let shout = |s: &str| -> String { s.to_uppercase() };
```

```vertex
// Vertex
let double = func(x: int64) { x * 2 }
let add = func(a, b) { a + b }
let greet = func() { println("hi") }

let evens: Vec<int64> = nums.iter().copied().filter(func(n) { n % 2 == 0 }).collect()
names.sortBy(func(a, b) { a.len().cmp(&b.len()) })
let shout = func(s: &string) -> string { s.toUppercase() }
```

**Captures.** There's no `move` keyword. A function literal that escapes the scope it was
created in takes ownership of what it captures: one that's stored, returned, or passed where
a `static` value is wanted (Rust's `'static`), as `thread.spawn` asks for. A literal that
doesn't escape borrows, as Rust closures do. That includes one passed to `thread.scope`'s
`spawn`, which can borrow the caller's locals because the scope waits for its threads.
`async { … }` blocks follow the same rule: one returned or passed to `task.spawn` owns its
captures (so two can't take the same value), and one awaited in place, or passed to
`task.join`, `task.select` or `task.timeout`, borrows.

```rust
// Rust
fn make_adder(n: i32) -> impl Fn(i32) -> i32 {
    move |x| x + n
}

let mut count = 0;
let mut inc = || count += 1;              // borrows `count` mutably
inc();
inc();
println!("{count}");                       // 2

let name = "Ada".to_string();
std::thread::spawn(move || println!("{name}"));
```

```vertex
// Vertex
func makeAdder(n: int32) -> impl Fn(int32) -> int32 {
    func(x) { x + n }                     // returned, so it owns `n`
}

var count = 0
var inc = func() { count += 1 }           // borrows `count` mutably
inc()
inc()
println("{count}")                         // 2

let name = "Ada".toString()
thread.spawn(func() { println("{name}") }) // spawned, so it owns `name`
```

**Function types.** Every Rust closure has its own unnameable type, so storing one means
`Box<dyn Fn>` or `Rc<dyn Fn>`. Vertex's function type `func(T) -> U` is one nameable type
for any function or literal with that signature. It means Rust's `Rc<dyn Fn(T) -> U>`:
cheap to copy, and called directly.

```rust
// Rust
use std::rc::Rc;

struct Button {
    label: String,
    on_click: Rc<dyn Fn(u32)>,
}

fn log_click(id: u32) { println!("clicked {id}"); }

let b = Button { label: "Go".to_string(), on_click: Rc::new(log_click) };
let c = Button { label: "Stop".to_string(), on_click: Rc::new(|id| println!("stop {id}")) };
(b.on_click)(1);
```

```vertex
// Vertex
struct Button {
    label: string
    onClick: func(uint32)
}

func logClick(id: uint32) { println("clicked {id}") }

let b = Button { label: "Go".toString(), onClick: logClick }
let c = Button { label: "Stop".toString(), onClick: func(id) { println("stop {id}") } }
(b.onClick)(1)
```

A `func(T)` value allocates once and calls indirectly. For zero cost, take a generic
parameter with Rust's `Fn` traits, which is specialized and inlined:

```rust
// Rust
fn apply_twice<F: Fn(i64) -> i64>(f: F, x: i64) -> i64 { f(f(x)) }
fn count_where<T, F>(items: &[T], pred: F) -> usize where F: Fn(&T) -> bool {
    items.iter().filter(|x| pred(x)).count()
}
```

```vertex
// Vertex
func applyTwice<F: Fn(int64) -> int64>(f: F, x: int64) -> int64 { f(f(x)) }
func countWhere<T, F>(items: &[T], pred: F) -> uint where F: Fn(&T) -> bool {
    items.iter().filter(func(x) { pred(x) }).count()
}
```

Async literals mirror `async func`:

```rust
// Rust
server.route("/sync", async |req| { handle(req).await });
```

```vertex
// Vertex
server.route("/sync", async func(req) { handle(req).await })
```

---

## Classes

A `class` is a shared, reference-counted object: what Rust writes as `Rc<RefCell<T>>`.
Copying a class value shares the object, and methods on `&Store` can change its fields.
Each access is checked at runtime, as with `RefCell`.

```rust
// Rust
use std::cell::RefCell;
use std::collections::HashMap;
use std::rc::Rc;

struct StoreInner {
    tasks: HashMap<u64, String>,
    next_id: u64,
}

#[derive(Clone)]
struct Store(Rc<RefCell<StoreInner>>);

impl Store {
    fn new() -> Store {
        Store(Rc::new(RefCell::new(StoreInner { tasks: HashMap::new(), next_id: 1 })))
    }

    fn add(&self, title: &str) -> u64 {
        let mut s = self.0.borrow_mut();
        let id = s.next_id;
        s.next_id += 1;
        s.tasks.insert(id, title.to_string());
        id
    }

    fn count(&self) -> usize {
        self.0.borrow().tasks.len()
    }
}

let store = Store::new();
let shared = store.clone();               // same object
shared.add("write docs");
println!("{}", store.count());            // 1
```

```vertex
// Vertex
import { HashMap } from "collections"

class Store {
    tasks: HashMap<uint64, string>
    nextId: uint64
}

implement Store {
    func new() -> Store {
        Store { tasks: HashMap.new(), nextId: 1 }
    }
}

func (s: &Store) add(title: &string) -> uint64 {
    let id = s.nextId
    s.nextId += 1
    s.tasks.insert(id, title.toString())
    id
}

func (s: &Store) count() -> uint { s.tasks.len() }

let store = Store.new()
let shared = store                        // same object
shared.add("write docs")
println("{}", store.count())              // 1
```

Weak references and cleanup work as in Rust:

```rust
// Rust
use std::rc::Weak;

struct Node {
    name: String,
    parent: RefCell<Weak<Node>>,
}

impl Drop for Node {
    fn drop(&mut self) {
        println!("dropping {}", self.name);
    }
}
```

```vertex
// Vertex
import { Weak } from "rc"

class Node {
    name: string
    parent: Weak<Node>
}

implement Drop for Node {
    func drop(&mut self) {
        println("dropping {}", self.name)
    }
}
```

A `class` is a shared, reference-counted heap object. Fields are immutable by default
(`let` or bare `name: T`); mutable fields are marked `var`, and non-owning cycle-breaking
references are marked `weak var f: Node` (stored as `Weak<Node>`). If a class has no `var`
fields and every field is `Send + Sync`, the compiler uses an atomic reference count (`Arc`)
and the class is `Send + Sync`; otherwise it uses a plain non-atomic reference count (`Rc`).
Inspect class metadata with `Class.strongCount(&c)`, `Class.weakCount(&c)`,
`Class.ptrEq(&a, &b)`, `Class.address(&c)` and `Class.downgrade(&c)` (or format any value's
type and RC mode with `{c:T}`). Classes have no inheritance; shared behavior comes from
traits.

---

## Collections and iterators

```rust
// Rust
use std::collections::HashMap;

let mut v: Vec<i32> = Vec::new();
v.push(3);
v.push(1);
v.extend([4, 1, 5]);
v.sort();
v.dedup();
let first = v.first().copied();
let has_four = v.contains(&4);

let squares: Vec<i32> = v.iter().map(|x| x * x).collect();
let total: i32 = v.iter().sum();
let (small, large): (Vec<i32>, Vec<i32>) = v.iter().copied().partition(|&x| x < 3);

let mut counts: HashMap<String, u32> = HashMap::new();
for word in "a b a c b a".split(' ') {
    *counts.entry(word.to_string()).or_insert(0) += 1;
}
let mut keys: Vec<_> = counts.keys().collect();
keys.sort();
for k in keys {
    println!("{k}: {}", counts[k]);
}

for (i, x) in v.iter().enumerate() {
    println!("{i} {x}");
}

let pairs: Vec<(i32, char)> = v.iter().copied().zip("abc".chars()).collect();
```

```vertex
// Vertex
import { HashMap } from "collections"

var v: Vec<int32> = Vec.new()
v.push(3)
v.push(1)
v.extend([4, 1, 5])
v.sort()
v.dedup()
let first = v.first().copied()
let hasFour = v.contains(&4)

let squares: Vec<int32> = v.iter().map(func(x) { x * x }).collect()
let total: int32 = v.iter().sum()
let (small, large): (Vec<int32>, Vec<int32>) = v.iter().copied().partition(func(&x) { x < 3 })

var counts: HashMap<string, uint32> = HashMap.new()
for word in "a b a c b a".split(' ') {
    *counts.entry(word.toString()).orInsert(0) += 1
}
var keys: Vec<&string> = counts.keys().collect()
keys.sort()
for k in keys {
    println("{k}: {}", counts[k])
}

for (i, x) in v.iter().enumerate() {
    println("{i} {x}")
}

let pairs: Vec<(int32, char)> = v.iter().copied().zip("abc".chars()).collect()
```

`vec[…]` builds a `Vec` the way Rust's `vec![…]` does: `vec[]`, `vec[1, 2, 3]`,
`vec[0; n]`.

---

## Strings and formatting

```rust
// Rust
let name = "Ada";
let age = 36;
let s = format!("{name} is {age}");
let padded = format!("[{:>8}]", name);
let money = format!("{:.2}", 3.14159);
let debug = format!("{:?}", vec![1, 2]);
let pretty = format!("{:#?}", point);

let mut owned = String::from("hello");
owned.push_str(", world");
let upper = owned.to_uppercase();
let words: Vec<&str> = owned.split(", ").collect();
let trimmed = "  hi  ".trim();
let has = owned.contains("world");
let first_char = owned.chars().next();
let bytes = owned.as_bytes();
let joined = ["a", "b", "c"].join("-");

println!("{s}");
eprintln!("warning: {}", upper);
```

```vertex
// Vertex
let name = "Ada"
let age = 36
let s = format("{name} is {age}")
let padded = format("[{:>8}]", name)
let money = format("{:.2}", 3.14159)
let debug = format("{:?}", vec[1, 2])
let pretty = format("{:#?}", point)

var owned = string.from("hello")
owned.pushStr(", world")
let upper = owned.toUppercase()
let words: Vec<&string> = owned.split(", ").collect()
let trimmed = "  hi  ".trim()
let has = owned.contains("world")
let firstChar = owned.chars().next()
let bytes = owned.asBytes()
let joined = ["a", "b", "c"].join("-")

println("{s}")
eprintln("warning: {}", upper)
```

Format strings are Rust's: checked when compiling, and able to capture local variables
(`{name}`). `{:?}` prints exactly as in Rust (`Ok(42)`, `Some("x")`, `[1, 2]`).

---

## Attributes

```rust
// Rust
#![allow(dead_code)]

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct Id(u64);

#[inline]
fn fast(x: u32) -> u32 { x << 1 }

#[cfg(target_os = "macos")]
fn platform() -> &'static str { "mac" }

#[cfg(not(target_os = "macos"))]
fn platform() -> &'static str { "other" }

#[deprecated(note = "use fast")]
fn slow(x: u32) -> u32 { x * 2 }

#[must_use]
fn compute() -> u32 { 42 }

#[test]
fn doubles() {
    assert_eq!(fast(2), 4);
}
```

```vertex
// Vertex
@allow(deadCode)
package main

@derive(Debug, Clone, Copy, PartialEq, Eq, Hash)
struct Id(uint64)

@inline
func fast(x: uint32) -> uint32 { x << 1 }

@cfg(target_os = "macos")
func platform() -> &static string { "mac" }

@cfg(not(target_os = "macos"))
func platform() -> &static string { "other" }

@deprecated(note = "use fast")
func slow(x: uint32) -> uint32 { x * 2 }

@mustUse
func compute() -> uint32 { 42 }

@test
func doubles() {
    assertEq(fast(2), 4)
}
```

Attributes are written with `@` and keep Rust's arguments. Rust's file-wide attributes
(`#![…]`) go on the `package` declaration (including `@noStd`, `@noCore`, `@noMain`).
So do package docs: Vertex has no `//!`, and a `///` comment above `package` documents
the package. Put it in one file of the package, the one named after it, and use `//` for
notes about a single file:

```vertex
/// HTTP clients and servers.
package http
```
Attribute names use `camelCase` (`deadCode`, `mustUse`, `exportName`, `trackCaller`,
`panicHandler`), while configuration keys such as `target_os` and `feature` keep Rust's
spelling. In expressions, `cfg(pred)` evaluates to `true` or `false` at compile time
(Rust's `cfg!`). `@derive` supports built-in `Debug`, `Clone`, `Copy`, `PartialEq`, `Eq`,
`PartialOrd`, `Ord`, `Hash` and `Default` (with `@default` on an enum variant), as well
as procedural derives from `type macro` modules. Keywords can be used as raw identifiers
with `r#name`, as in Rust.

---

## Visibility and naming

| Rust | Vertex | Visible to |
| --- | --- | --- |
| `pub` | `public` | everyone |
| `pub(crate)` | `internal` | every package in the same module |
| (nothing) | (nothing) | this package |

```rust
// Rust
pub struct User {
    id: u64,                              // private
    pub name: String,
}

impl User {
    pub fn id(&self) -> u64 { self.id }
    pub(crate) fn reset_name(&mut self) { self.name.clear(); }
    fn checksum(&self) -> u64 { self.id * 31 }
}

pub const MAX_USERS: usize = 100;
```

```vertex
// Vertex
public struct User {
    id: uint64                            // this package only
    public name: string
}

implement User {
    public func id(&self) -> uint64 { self.id }
    internal func resetName(&mut self) { self.name.clear() }
    func checksum(&self) -> uint64 { self.id * 31 }
}

public const maxUsers: uint = 100
```

Types, traits and enum variants are `PascalCase` (`User`, `Display`, `Status.Todo`).
Everything else — functions, methods, fields, variables, constants, built-ins and
attributes — is `camelCase` (`resetName`, `maxUsers`, `nextId`, `readText`, `unwrapOr`),
regardless of visibility. The keyword (`public`, `internal`) decides visibility; a lint
checks that the casing matches.

---

## Threads and async

```rust
// Rust
use std::sync::{mpsc, Arc, Mutex};
use std::thread;

let counter = Arc::new(Mutex::new(0));
let mut handles = vec![];
for _ in 0..4 {
    let counter = Arc::clone(&counter);
    handles.push(thread::spawn(move || {
        *counter.lock().unwrap() += 1;
    }));
}
for h in handles {
    h.join().unwrap();
}
println!("{}", *counter.lock().unwrap());     // 4

let (tx, rx) = mpsc::channel();
thread::spawn(move || {
    for i in 0..3 {
        tx.send(i).unwrap();
    }
});
for value in rx {
    println!("got {value}");
}
```

```vertex
// Vertex
import { Arc, Mutex } from "sync"
import "channel"
import "thread"

let counter = Arc.new(Mutex.new(0))
var handles = vec[]
for _ in 0..4 {
    let counter = Arc.clone(&counter)
    handles.push(thread.spawn(func() {
        *counter.lock() += 1                // no poisoning, so no `unwrap`
    }))
}
for h in handles {
    h.join().unwrap()
}
println("{}", *counter.lock())            // 4

let (tx, rx) = channel.unbounded()        // multi-producer, multi-consumer
thread.spawn(func() {
    for i in 0..3 {
        tx.sendBlocking(i).unwrap()
    }
})
for value in rx {
    println("got {value}")
}
```

Vertex doesn't unwind yet, so a panic on any thread ends the process (Rust
ends only that thread and hands the panic to `join`). With no unwinding,
locks can't be poisoned, so `lock` returns the guard itself. `channel`
replaces `mpsc` and allows several receivers. `thread.scope`, `thread.current`,
`thread.Builder`, `park`/`unpark`, `sync.Barrier` and `sync.Lazy` match Rust's.

`async func` and `.await` are Rust's `async fn` and `.await`. The runtime runs
`async func main`, so it needs no attribute:

```rust
// Rust
async fn fetch_len(url: &str) -> Result<usize, reqwest::Error> {
    let body = reqwest::get(url).await?.text().await?;
    Ok(body.len())
}

#[tokio::main]
async fn main() -> Result<(), reqwest::Error> {
    let (a, b) = tokio::join!(
        fetch_len("https://example.com/a"),
        fetch_len("https://example.com/b"),
    );
    println!("{} + {}", a?, b?);
    Ok(())
}
```

```vertex
// Vertex
package main

import "http"
import "task"

async func fetchLen(url: &string) -> (uint, error<http.Error>) {
    let body = http.get(url).await?.text().await?
    body.len()
}

async func main() -> error {
    let (a, b) = task.join(
        fetchLen("https://example.com/a"),
        fetchLen("https://example.com/b"),
    ).await
    println("{} + {}", a?, b?)
}
```

An async function compiles to a state machine (Rust's `Future`). `Send` and `Sync` mean
what they mean in Rust.

A task runs where it was spawned and never moves:

| Call | Runs on | Needs `Send` | Rust / Kotlin |
| --- | --- | --- | --- |
| `task.spawn(fut)` | the worker pool, one thread per core | yes | `tokio::spawn` / `Dispatchers.Default` |
| `task.spawnBlocking(f)` | the blocking pool | yes | `spawn_blocking` / `Dispatchers.IO` |
| `task.spawnMain(fut)`, `task.onMain(fut).await` | the main thread, from any thread | yes | — / `Dispatchers.Main` |
| `task.spawnLocal(fut)` | this thread (inside `blockOn` or `runLocal`) | no | `spawn_local` / — |

`async func main` runs on the main thread as `task.blockOn(main())`, and on
the main thread `blockOn` is the main executor: `spawnLocal` there and
`spawnMain` from anywhere share one queue. A host event loop such as
`window` installs itself with `task.setMainLoop`, and the main thread then
waits in it. Each spawn returns a `TaskHandle`: `.await` it for the output,
`cancel()` it to drop the task, or drop it to let the task run on.
`task.join`, `join3`, `joinAll`, `tryJoin`, `tryJoin3`, `tryJoinAll`, `race`,
`select` and `timeout` combine futures on one task; `task.scope` (and
`scopeLocal`, whose children needn't be `Send`) waits for child tasks that
may borrow. `thread.isMain()` and `thread.MainThread` say whether code is on
the main thread.

---

## Byte streams

`io.Reader` and `io.Writer` are the async stream traits (tokio's `AsyncRead`
and `AsyncWrite`, with Go's names). `io.BlockingReader` and
`io.BlockingWriter` are the blocking forms (Rust's `Read` and `Write`).

```rust
// Rust (tokio)
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

async fn relay<R: AsyncRead + Unpin, W: AsyncWrite + Unpin>(r: &mut R, w: &mut W) -> std::io::Result<u64> {
    let n = tokio::io::copy(r, w).await?;
    w.shutdown().await?;
    Ok(n)
}
```

```vertex
// Vertex
import { Reader, Writer } from "io"
import "io"

async func relay<R: Reader, W: Writer>(r: &mut R, w: &mut W) -> (uint64, error<io.Error>) {
    let n = io.copy(r, w).await?
    w.close().await?
    n
}
```

| Trait | Required | Provided |
| --- | --- | --- |
| `Reader` | `read` | `readExact`, `readToEnd`, `readText`, `readBuf`, `take`, `chain` |
| `Writer` | `write`, `flush`, `close` | `writeVectored`, `writeAll`, `writeText` |
| `Seek` | `seek` | `rewind`, `streamPosition` |

`close` flushes and ends the stream: a TCP stream sends FIN, and TLS sends
`close_notify`. It's on the trait because `drop` can't wait. `writeVectored`
takes `io.Slice` buffers and is one `writev` on a socket. `Seek` (and
`BlockingSeek`) move a stream's position with `io.SeekFrom` (`Start`, `End`,
`Current`).

They're implemented for `TcpStream` and `&TcpStream`, `fs.File` (also `Seek`
and `BlockingSeek`), a byte slice (reading takes bytes off its front),
`Vec<uint8>` (writing appends), and `io.stdin()`, `io.stdout()` and
`io.stderr()`, which run on the blocking pool. No `Unpin` bound is needed.

Both traits also work as `dyn Reader` and `dyn Writer`, which Rust can't do
with `async fn` in a trait. Calling an `async func` through `dyn` returns
its future boxed, as `Pin<Box<dyn Future<Output = T>>>` (what the
`async-trait` crate does by hand). On `dyn Trait + Send` that box is
`dyn Future + Send`, so the call can sit in a spawned task. `&mut R` and
`Box<R>` are readers and writers too, and `io.copy` takes unsized ones:

```vertex
var streams: Vec<Box<dyn Reader>> = Vec.new()
streams.push(Box.new("abc".asBytes()))
streams.push(Box.new(socket.take(512)))
for r in streams.iterMut() {
    io.copy(&mut **r, &mut out).await?
}
```

This holds for any trait: an `async func` without type parameters doesn't
stop a trait being `dyn`.

### Pipes and copying both ways

`io.pipe(n)` is a one-way in-memory stream (tokio's `simplex`, Go's
`io.Pipe`): a `PipeReader` and a `PipeWriter` with up to `n` bytes waiting
between them. `io.duplex(n)` is a connected pair of `DuplexStream`s, each
reading what the other writes, which stands in for a socket in tests.
Closing the writing side ends the other side's reads; dropping the reader
makes writes fail with `BrokenPipe`.

`io.copyBidirectional(&a, &b)` copies both ways at once until both streams
end, closing each writer when its source ends, and returns the byte counts:

```rust
// Rust (tokio)
let (up, down) = tokio::io::copy_bidirectional(&mut client, &mut upstream).await?;
```

```vertex
// Vertex
let (up, down) = io.copyBidirectional(&client, &upstream).await?
```

It takes shared references where tokio takes `&mut`: Vertex's async
traits have no `poll_read`/`poll_write` to interleave on one `&mut`, so it
needs a reader and a writer for each stream at once. `&TcpStream` and
`&DuplexStream` are both.

### Bytes and ByteBuffer

The `bytes` package has the `bytes` crate's two buffers. `Bytes` is an
immutable run of bytes whose clones and slices share one reference-counted
allocation, so cutting a request into method, path and body copies nothing.
`ByteBuffer` (the crate's `BytesMut`) is a growable buffer whose filled part
splits off, or `freeze`s into `Bytes`, without copying. Both are `Send` and
`Sync`, and read as `&[uint8]`.

```rust
// Rust (bytes)
use bytes::{Bytes, BytesMut, BufMut};
use tokio::io::AsyncReadExt;

let mut buf = BytesMut::with_capacity(4096);
stream.read_buf(&mut buf).await?;
let line: Bytes = buf.split_to(n).freeze();
let method = line.slice(..3);
```

```vertex
// Vertex
import { Bytes, ByteBuffer } from "bytes"

var buf = ByteBuffer.withCapacity(4096)
stream.readBuf(&mut buf).await?
let line: Bytes = buf.splitTo(n).freeze()
let method = line.slice(..3)
```

| `Bytes` | `ByteBuffer` |
| --- | --- |
| `new`, `fromStatic`, `copyFromSlice`, `from(Vec / String / literal)` | `new`, `withCapacity`, `fromVec`, `copyFromSlice` |
| `slice(range)`, `splitTo`, `splitOff`, `advance`, `truncate` | `extendFromSlice`, `push`, `resize`, `reserve`, `advance` |
| `toVec`, `intoBuffer` (no copy when it's the only handle) | `splitTo`, `splitOff`, `split`, `freeze` |
| `getUint8`…`getFloat64` (`Be`/`Le`), `copyToSlice`, `copyToBytes` | `putUint8`…`putFloat64` (`Be`/`Le`), `putSlice`, `putBytes`, `put` |

`Reader.readBuf` reads onto the end of a `ByteBuffer`, growing it when it's
full. A socket reads straight into the spare capacity. `Bytes` is a
`Reader`, and `ByteBuffer` a `Writer`. `Buf` (for `Bytes`, `ByteBuffer` and
`&[uint8]`) and `BufMut` (for `ByteBuffer`, `Vec<uint8>` and `&mut [uint8]`)
provide typed sequential reads and writes — network byte order (big-endian) by
default, with explicit `…Be` and `…Le` forms — and the same methods are
inherent on `Bytes` and `ByteBuffer`. `Debug` prints a byte string,
`b"GET / HTTP/1.1\r\n"`. `slice` takes any range, through `ops.RangeBounds`
as in Rust.

### Files

`fs` runs its async calls on the blocking pool (as tokio's `fs` does); the
blocking forms end in `Blocking`. `fs.File` implements `Reader`, `Writer`,
`Seek`, and their `Blocking…` traits, plus `open`, `create`, `createNew`,
`OpenOptions.open`, `setLen`, `syncAll` and `metadata`.

```vertex
import { File } from "fs"
import { Reader, Writer, Seek, SeekFrom } from "io"

var f = File.create("notes.txt").await?
f.writeText("hello\n").await?
f.syncAll().await?

var r = File.open("notes.txt").await?
r.seek(SeekFrom.Start(2)).await?
var tail = String.new()
r.readText(&mut tail).await?
```

Dropping an in-flight async call on a `File` is safe: the descriptor stays open
until the blocking-pool job finishes, and the next call waits for it. Bytes
fetched by a dropped read are kept for the next read (and rewound over before a
write or seek), and an error from a dropped write is reported by the next call
or `flush`. Free functions (`readText`, `readBytes`, `writeText`, `writeBytes`,
`exists`, `metadata`, `isFile`, `isDir`, `createDir`, `createDirAll`,
`removeFile`, `removeDir`, `removeDirAll`, `readDir`, `rename`, `copy`) all
have both async and `…Blocking` forms.

---

## Networking

```rust
// Rust
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::thread;

fn main() -> std::io::Result<()> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let addr = listener.local_addr()?;
    thread::spawn(move || {
        for stream in listener.incoming() {
            let mut stream = stream.unwrap();
            let mut buf = [0u8; 1024];
            let n = stream.read(&mut buf).unwrap();
            stream.write_all(&buf[..n]).unwrap();
        }
    });

    let mut client = TcpStream::connect(addr)?;
    client.set_nodelay(true)?;
    client.write_all(b"hello")?;
    let mut reply = String::new();
    client.read_to_string(&mut reply)?;
    println!("{reply} from {}", client.peer_addr()?);
    Ok(())
}
```

```vertex
// Vertex
package main

import { TcpListener, TcpStream } from "net"
import "io"
import { BlockingReader, BlockingWriter } from "io"
import "thread"

func main() -> error {
    let listener = TcpListener.bindBlocking("127.0.0.1:0")?
    let addr = listener.localAddress()?
    thread.spawn(func() {
        for stream in listener.incomingBlocking() {
            var stream = stream.unwrap()
            var buf: [uint8; 1024] = [0; 1024]
            let n = stream.readBlocking(&mut buf).unwrap()
            stream.writeAllBlocking(&buf[..n]).unwrap()
        }
    })

    var client = TcpStream.connectBlocking(addr)?
    client.setNoDelay(true)?
    client.writeAllBlocking("hello".asBytes())?
    var reply = String.new()
    client.readToStringBlocking(&mut reply)?
    println("{reply} from {}", client.remoteAddress()?)
}
```

`net` is Rust's `std::net`, with the names spelled out (`IpAddress`,
`SocketAddress`, `localAddress`, `remoteAddress`) and a `Blocking` suffix on
calls that wait, as in `fs`. Addresses parse and print exactly as Rust's do,
and every socket is close-on-exec and never causes a `SIGPIPE`.

| Rust | Vertex |
| --- | --- |
| `IpAddr`, `Ipv4Addr::LOCALHOST`, `SocketAddr` | `IpAddress`, `Ipv4Address.LOCALHOST`, `SocketAddress` |
| `TcpListener::bind`, `accept`, `incoming` | `TcpListener.bindBlocking`, `acceptBlocking`, `incomingBlocking` |
| `TcpStream::connect`, `connect_timeout` | `TcpStream.connectBlocking`, `connectTimeoutBlocking` |
| `UdpSocket::send_to`, `recv_from` | `UdpSocket.sendToBlocking`, `recvFromBlocking` |
| `"host:80".to_socket_addrs()` | `net.resolveBlocking("host:80")` |
| `ipnet::IpNet` (crate) | `IpPrefix`: `"10.0.0.0/8".parse()`, `contains`, `overlaps` |
| Socket keep-alive (`socket2` crate) | `stream.setKeepAlive(Some(KeepAlive.new().withIdle(d)))` |
| `dns_lookup::lookup_host` (crate) | `net.lookupBlocking(host)`, or `net.lookup(host).await` |

Anything that takes an address takes a `SocketAddress`, an `(IpAddress,
port)` pair, or text: `"example.com:443"`, `"[::1]:8080"`, or `":8080"` for
every interface. `HostPort` is that text parsed. Errors are `io.Error`, with
Rust's kinds plus `HostNotFound` and `TemporaryFailure` for lookups.

The same calls without the suffix are async, as in tokio: they wait in the
runtime's I/O reactor (kqueue on macOS and the BSDs, epoll on Linux and
Android) instead of blocking a thread.

```vertex
// Vertex
async func main() -> error {
    let listener = TcpListener.bind("127.0.0.1:8080").await?
    loop {
        let (stream, _) = listener.accept().await?
        task.spawn(async {
            var buf: [uint8; 1024] = [0; 1024]
            loop {
                let n = stream.read(&mut buf).await.unwrap()
                if n == 0 { break }
                stream.writeAll(&buf[..n]).await.unwrap()
            }
        })
    }
}
```

| Blocking | Async |
| --- | --- |
| `TcpListener.bindBlocking`, `acceptBlocking`, `incomingBlocking` | `TcpListener.bind`, `accept`, `incoming` |
| `TcpStream.connectBlocking`, `connectTimeoutBlocking` | `TcpStream.connect`, `connectTimeout` |
| `readBlocking`, `writeBlocking`, `peekBlocking` | `read`, `readExact`, `write`, `writeAll`, `peek` |
| `UdpSocket.bindBlocking`, `connectBlocking` | `UdpSocket.bind`, `connect` |
| `sendBlocking`, `recvBlocking`, `sendToBlocking`, `recvFromBlocking` | `send`, `recv`, `sendTo`, `recvFrom`, `peekFrom` |
| `net.resolveBlocking` | `net.resolve` |

`TcpStream.connect` races the addresses a name resolves to (RFC 8305): IPv6 and IPv4 take turns, a new attempt starts every 250 ms or as
soon as one fails, and the first to connect wins. `TcpStream.connectTimeout`
bounds the connect with an `io.ErrorKind.TimedOut`; for any other call, wrap it
in `task.timeout`.

`stream.split()` returns borrowed `(ReadHalf, WriteHalf)` handles for concurrent
reading and writing in one task; `stream.intoSplit()` returns owned
`(OwnedReadHalf, OwnedWriteHalf)` handles that can move to separate tasks, shut
down writing when the write half drops (unless `forget`ten), and can be put back
together with `reunite`. The async socket methods also take `&self`, so tasks
can share a stream through an `Arc`.

`net.Listener` (`accept`, `localAddress`, with `type Stream: io.Reader + io.Writer + Send` and `type Address: Display + Send`) is implemented for
`TcpListener` (and `&L`, `Box<L>`, `Arc<L>`), so servers can accept connections
generically across TCP, Unix sockets and TLS. `listener.incoming()` yields an
async stream implementing `core.async_iter.AsyncIterator` (with `.next().await`).
`Readiness` in `task` is the reactor's public face (tokio's `AsyncFd`) for other
non-blocking descriptors.

---

## GPU kernels

A `kernel func` runs on a GPU, once per thread of a launch. `import "gpu"`
says which thread this is; `import "gpu/subgroup"` exchanges values between
the lanes of a subgroup (CUDA's warp, Metal's SIMD-group).

A program launches its kernels with `launchBlocking`. `vertex run` builds
the kernels for the GPU beside the program and puts them in the executable,
so there is nothing else to install or ship:

```vertex
package main

import "gpu"

kernel func saxpy(a: float32, x: &[float32], y: &mut [float32]) {
    let i = gpu.index()
    if i < y.len() {
        y[i] = a * x[i] + y[i]
    }
}

func main() -> error {
    let x: Vec<float32> = vec[1.0; 1_000_000]
    var y: Vec<float32> = vec[2.0; 1_000_000]
    saxpy.launchBlocking(y.len(), (2.0, &x, &mut y))?
    println("{}", y[0])                       // 4
}
```

- `saxpy.launchBlocking(grid, (arguments))` runs `grid` on the default GPU
  and waits; `saxpy.launch(grid, (arguments)).await` runs asynchronously
  (submitting on first poll, waiting in `drop` if cancelled); and
  `saxpy.on(&device)` / `saxpy.on(&queue)` targets a specific device or
  queue.
  - `grid` can be a 1D thread count `n`, a 2D or 3D count `(w, h)` /
    `(w, h, d)`, a `gpu.Dim3`, or an exact CUDA-style
    `gpu.Grid.groups(count, size)`.
  - Arguments are a tuple checked at compile time against the kernel's
    parameters (`gpu.LaunchArgs`). A `&[T]` / `&mut [T]` parameter accepts
    a slice, a `&Vec<T>`, a `&[T; N]`, a `&gpu.Buffer<T>`, or a
    `gpu.BufferSlice<T>` (`buf.slice(a..b)` / `buf.sliceMut(a..b)`). Host
    slices are copied to staging memory and `&mut` ones copied back on
    success; `gpu.Buffer<T>` arguments stay on the GPU with no copy.
- `gpu.Device.default()?` (and `gpu.devices()`) opens a GPU (`name()`,
  `backend()`, `memory()`, `limits()`, `supports(gpu.Feature.*)`).
  `device.upload(&host)?` and `device.zeros<T>(n)?` create `gpu.Buffer<T>`
  (`upload`, `download().await?`, `downloadBlocking()`, `copyFrom`,
  `slice`/`sliceMut`, and zero-copy `asSlice()`/`asMutSlice()` on unified
  memory). `device.queue()?` creates ordered command queues, and
  `queue.record()?` / `queue.wait(&event)?` / `event.elapsedSince(&start)?`
  order and time work across queues.
- Threads come in groups of `@groupSize(N)` (a power of two up to 1024), or
  up to 256 by default; the last group can run past the end of the data,
  which is why kernels test `i < len`.
- `group var partial: [float32; 64]` inside a kernel declares zero-filled
  group-shared memory (`T: gpu.Plain`). `gpu.barrier()` and `gpu/subgroup`
  operations are checked by uniformity analysis: calling them under control
  flow that depends on a thread's ID or on memory is a compile error.
- Generic kernels (`kernel func scale<T: gpu.Float>(...)`) are instantiated
  from host launch sites, using `gpu.Float` (`float16`, `bfloat16`,
  `float32`, `float64`) and `gpu.Plain` (auto-derived for types where every
  bit pattern is valid; required by `group var`, `&mut` kernel buffer
  parameters, and `gpu.Buffer<T>`).
- A kernel can't be called like a function from host code, only launched.
- Where it runs:
  - macOS and iOS: Metal (Apple silicon and Intel Macs). The kernels are
    built into a `.metallib`.
  - Linux: an NVIDIA GPU, through the driver's `libcuda.so.1`. The kernels
    are built as PTX for `sm_75`, which the driver compiles for whatever GPU
    it finds (Turing and newer), so no CUDA toolkit is needed.
  - Linux: an AMD GPU, through ROCm's HIP runtime (`libamdhip64.so`). The
    kernels are built as machine code for three families, each a generic
    code object: RDNA3 (Radeon RX 7000, `gfx11`), RDNA4 (RX 9000, `gfx12`)
    and CDNA3 (Instinct MI300 and MI325X, `gfx9-4`). No ROCm compiler is
    needed, only the runtime. A kernel that can't be built for one family
    gets a warning and runs on the CPU fallback there.
  - Anywhere, or when no hardware GPU is present: the built-in CPU fallback
    (`gpu.Backend.Cpu`). Kernels are also compiled for the host CPU beside
    the program and run workgroups in parallel on a thread pool, splitting
    kernels at `gpu.barrier()` and `gpu/subgroup` operations into
    cooperative work-item loops with 32-lane subgroups.
  - `VERTEX_GPU=cpu|metal|cuda|hip` forces a backend (when unset, the
    runtime picks the hardware GPU if present and falls back to CPU
    automatically; on Linux it tries NVIDIA first, then AMD).
    `gpu.devices()` includes the CPU fallback device so host code can target
    it explicitly with `kernel.on(&cpuDevice)`.
- Checking kernels on CPU: `vertex run --gpu-check`, `vertex test --gpu-check`,
  and `vsc -Z gpu-check` instrument device-buffer and `group var` memory
  accesses with per-byte shadow memory and re-verify barrier/subgroup
  uniformity at run time on the CPU fallback, returning `Err(gpu.Error.Panic)`
  on data races or non-uniform barriers.
- The GPU libraries are loaded when the first kernel is launched, never
  linked, so the program starts on machines without them.
- A program's kernels must pass the checks below for the host's GPU even
  when it never launches them.
- `-Z dump-device-modules` writes the kernels built beside a program (the
  obsidian IR, and the `.metallib` or PTX) to the current folder.

```vertex
package kernels

import "gpu"
import "gpu/subgroup"

kernel func saxpy(a: float32, x: &[float32], y: &mut [float32]) {
    let i = gpu.index()
    if i < y.len() {
        y[i] = a * x[i] + y[i]
    }
}

kernel func subgroupSums(x: &[float32], sums: &mut [float32]) {
    let i = gpu.index()
    let s = subgroup.sum(x[i])
    if subgroup.isFirst() {
        sums[i / gpu.subgroupSize()] = s
    }
}
```

A package of kernels alone (no `main`) builds for one GPU with `--target`:

```
vsc --target air64-apple-macos14 --crate-type cdylib -O kernels.vs    # kernels.metallib, for Metal
vsc --target nvptx64-nvidia-cuda --crate-type cdylib -O kernels.vs    # kernels.ptx, for NVIDIA (sm_75; -sm80 etc. for newer)
```

Notes:

- `kernel func f` is `@kernel func f`. It must be a top-level function with
  no receiver, and `kernel` is a keyword only right before `func`.
- A slice parameter is a GPU buffer and its length, so `y.len()` and bounds
  checks work. A scalar parameter is passed by value.
- `gpu` has `index()` (the thread's index along `x`), `globalId()`,
  `localId()`, `groupId()`, `groupSize()`, `gridGroups()` and `gridSize()`
  (each a `gpu.Dim3`), `localIndex()`, `laneId()`, `subgroupId()`,
  `subgroupSize()`, `subgroups()` and `barrier()`.
- `subgroup` has `sum`, `min`, `max`, `inclusiveSum`, `exclusiveSum`,
  `shuffle`, `shuffleXor`, `shuffleUp`, `shuffleDown`, `broadcast`,
  `broadcastFirst`, `ballot`, `any`, `all`, `isFirst` and `barrier`, on
  `int32`, `uint32`, `float32`, `float16` and `bfloat16`. Every active lane
  must make the same call.
- A SIMD vector (`float32x4`, `float16x8`, …) works in a kernel as on a CPU,
  and a `&mut [float32x4]` is a buffer of 16-byte vectors.
- Everything a kernel calls is checked for its GPU before code is made, and
  an error names the path from the kernel. Metal has no `float64`,
  recursion, `dyn` methods, `func` values or inline `asm`; AMD has
  `float64` but none of the others; no GPU can call C functions or use
  thread-locals.

  ```
  error: `half`, reached from kernel `k`, uses `float64`, which Metal (air64) doesn't have
    = note: the path: `k` → `scaled` → `half`
  ```
- A GPU target builds against `core` only, as if the package said `@noStd`:
  no heap, no I/O. `@cfg(gpu = "cuda" | "metal" | "hip" | "vulkan" | "cpu")`
  and `@cfg(gpuArch = ...)` choose backend-specific code, both in standalone
  GPU builds and inside single-source host+device kernels.
- Backend drop-down packages in `core` expose hardware matrix and async-copy
  instructions (every matrix/ldmatrix op requires subgroup-uniform control
  flow):
  - `import "gpu/cuda"`: `packF16x2`, `mmaM16n8k8F32F16`, `mmaM16n8k8F16F16`,
    `mmaM16n8k16F32F16` (`sm_80+`), `ldmatrixX1`/`X2`/`X4` (and `Trans`),
    `cpAsyncCa16`, `cpAsyncCg16`, `cpAsyncCommit`, `cpAsyncWaitAll`,
    `cpAsyncWait0`, `cpAsyncWait1` (`sm_80+`).
  - `import "gpu/metal"`: `Matrix8x8F32`, `Matrix8x8F16`, `zero8x8F32`/`F16`,
    `load8x8F32`/`F16`, `mma8x8F32`/`F16`/`F16F32`, `store8x8F32`/`F16`.
- `gpu.Error` says why a launch or GPU operation failed: `NoDevice`,
  `OutOfMemory`, `Unsupported(why)`, `Driver(step)`, `Failed` (a hardware
  or driver fault), or
  `Panic { kernel, location, thread, message }`. A panic, failed bounds
  check, integer division by zero, overflow, `Option.unwrap()` on `None`,
  or `assert(...)` inside a kernel ends only that thread, claims a
  per-launch error record with an atomic exchange, and returns
  `Err(gpu.Error.Panic { ... })` on Metal, CUDA, HIP and the CPU fallback without
  poisoning the GPU for later launches.
- Every host binary also compiles its kernels for the CPU fallback
  (`VERTEX_GPU=cpu`, or automatically when no hardware GPU is available).
  `vertex run --gpu-check` and `vertex test --gpu-check` run on the CPU
  fallback with shadow-memory data-race and uniformity checking.

---

## `unsafe` and C

C's types keep Rust's names (`c_int`, `c_char`, `c_void`, …) and need no import. Sizes are
`uint` and `int` (`size_t`, `ssize_t`). C strings are `cstring` (owned, Rust's `CString`)
and `&cstring` (borrowed, Rust's `&CStr`). A `c"…"` literal is a `&cstring`.

```rust
// Rust
use std::ffi::{c_char, c_int, c_void, CString};

#[link(name = "c")]
unsafe extern "C" {
    safe fn abs(n: c_int) -> c_int;
    fn strlen(s: *const c_char) -> usize;
    fn printf(fmt: *const c_char, ...) -> c_int;
    fn qsort(base: *mut c_void, n: usize, size: usize, cmp: Compare);
    fn fopen(path: *const c_char, mode: *const c_char) -> *mut FILE;
    fn fclose(f: *mut FILE) -> c_int;
    type FILE;                            // extern types are unstable in Rust (RFC 1861)
}

type Compare = unsafe extern "C" fn(*const c_void, *const c_void) -> c_int;

extern "C" fn compare_int(a: *const c_void, b: *const c_void) -> c_int {
    let x = unsafe { *(a as *const c_int) };
    let y = unsafe { *(b as *const c_int) };
    x.cmp(&y) as c_int
}

#[repr(C)]
#[derive(Clone, Copy)]
struct Point { x: f64, y: f64 }

#[repr(C)]
union Number { i: i64, f: f64 }

#[unsafe(export_name = "vx_add")]
pub extern "C" fn add(a: c_int, b: c_int) -> c_int { a + b }

fn main() -> Result<(), std::ffi::NulError> {
    println!("{}", abs(-5));
    let n = unsafe { strlen(c"hello".as_ptr()) };
    unsafe { printf(c"%d apples\n".as_ptr(), 3) };

    let mut nums = vec![5, 2, 9, 1];
    unsafe { qsort(nums.as_mut_ptr() as *mut c_void, nums.len(), 4, compare_int) };

    let path = CString::new("notes.txt")?;
    let f = unsafe { fopen(path.as_ptr(), c"r".as_ptr()) };
    if !f.is_null() {
        unsafe { fclose(f) };
    }

    let mut num = Number { f: 1.5 };
    num.i = 42;
    println!("{}", unsafe { num.i });
    Ok(())
}
```

```vertex
// Vertex
package main

import "ffi"

@link(name = "c")
unsafe extern "C" {
    safe func abs(n: c_int) -> c_int
    func strlen(s: *const c_char) -> uint
    func printf(fmt: *const c_char, ...) -> c_int
    func qsort(base: *mut c_void, n: uint, size: uint, cmp: Compare)
    func fopen(path: *const c_char, mode: *const c_char) -> *mut FILE
    func fclose(f: *mut FILE) -> c_int
    type FILE
}

type Compare = unsafe extern "C" func(*const c_void, *const c_void) -> c_int

extern "C" func compareInt(a: *const c_void, b: *const c_void) -> c_int {
    let x = unsafe { *(a as *const c_int) }
    let y = unsafe { *(b as *const c_int) }
    x.cmp(&y) as c_int
}

@repr(c)
@derive(Clone, Copy)
struct Point { x: float64; y: float64 }

@repr(c)
union Number { i: int64; f: float64 }

@unsafe(exportName = "vx_add")
public extern "C" func add(a: c_int, b: c_int) -> c_int { a + b }

func main() -> error {
    println("{}", abs(-5))
    let n = unsafe { strlen(c"hello".asPtr()) }
    unsafe { printf(c"%d apples\n".asPtr(), 3) }

    var nums = vec[5, 2, 9, 1]
    unsafe { qsort(nums.asMutPtr() as *mut c_void, nums.len(), 4, compareInt) }

    let path = cstring.new("notes.txt")?
    let f = unsafe { fopen(path.asPtr(), c"r".asPtr()) }
    if !f.isNull() {
        unsafe { fclose(f) }
    }

    var num = Number { f: 1.5 }
    num.i = 42
    println("{}", unsafe { num.i })
}
```

Notes:

- `unsafe extern "C" { … }` is required, as in Rust 2024. `safe func` declarations can be
  called without `unsafe`.
- `func(T)` with `unsafe` or `extern` is a raw function pointer, such as a C callback.
  Without a qualifier, it's a function value (see
  [Function literals and `func` values](#function-literals-and-func-values)).
- `exportName` gives C a custom symbol name (`vx_add`).
- The idiom is Rust's: keep the raw declarations private and wrap them in a safe type
  with `implement Drop`.

---

## Using Vertex from Rust

A Vertex module can be used from Rust as a crate. Names convert to Rust's conventions:

```vertex
// Vertex: geo/geo.vs
package geo

@derive(Clone, Copy, Debug)
public struct Point {
    public x: float64
    public y: float64
}

public func distance(a: &Point, b: &Point) -> float64 {
    ((a.x - b.x).powi(2) + (a.y - b.y).powi(2)).sqrt()
}

public func parse(text: &string) -> (Vec<Point>, error<ParseError>) { … }
```

```rust
// Rust, with `geo` as a dependency
fn main() -> Result<(), geo::ParseError> {
    let pts = geo::parse("0,0;3,4")?;
    println!("{}", geo::distance(&pts[0], &pts[1]));    // 5
    Ok(())
}
```

`&Point` stays `&Point`, `-> (Vec<Point>, error<ParseError>)` is
`Result<Vec<Point>, ParseError>`, and `?` works on both sides.

---

## Built-ins

Built-ins look like ordinary calls and keep Rust's compile-time checking. Their names are
reserved.

| Rust | Vertex |
| --- | --- |
| `println!("{x}")`, `print!`, `eprintln!`, `eprint!` | `println("{x}")`, `print`, `eprintln`, `eprint` |
| `format!("{x:?}")` | `format("{x:?}")` |
| `vec![]`, `vec![1, 2, 3]`, `vec![0; n]` | `vec[]`, `vec[1, 2, 3]`, `vec[0; n]` |
| `assert!(ok)`, `assert_eq!(a, b)`, `assert_ne!(a, b)` | `assert(ok)`, `assertEq(a, b)`, `assertNe(a, b)` |
| `panic!("…")`, `todo!()`, `unreachable!()` | `panic("…")`, `todo()`, `unreachable()` |
| `asm!(…)`, `naked_asm!(…)`, `global_asm!(…)` | `asm(…)`, `nakedAsm(…)`, `globalAsm(…)` |
| `futures::join!(a, b)` | `task.join(a, b).await` (an ordinary function) |
| `matches!(x, Pat)` | `if let` or `match` |
| `write!(f, "…", x)`, `writeln!(f, "…", x)` | `write(f, "…", x)`, `writeln(f, "…", x)` |

Vertex's own macros are written with `macro`, below.

---

## Macros

```rust
// Rust
macro_rules! square {
    ($x:expr) => { $x * $x };
}

#[macro_export]
macro_rules! sum {
    () => { 0 };
    ($first:expr $(, $rest:expr)* $(,)?) => { $first + sum!($($rest),*) };
}

fn main() {
    println!("{}", square!(1 + 2));
    println!("{}", sum!(1, 2, 3));
}
```

```vertex
// Vertex
package main

macro square($x:expr) { $x * $x }

public macro sum {
    () => { 0 }
    ($first:expr $(, $rest:expr)* $(,)?) => { $first + sum($($rest),*) }
}

func main() {
    println("{}", square(1 + 2))
    println("{}", sum(1, 2, 3))
}
```

A `macro` is Rust's `macro_rules!`: the same matchers, fragments (`expr`, `ty`, `ident`,
`pat`, `stmt`, `block`, `item`, `path`, `tt`, `literal`, `lifetime`, `meta`, `vis`),
repetitions and follow-set rules. Arms are separated by line breaks, not `;`, and a macro
with one arm can be written `macro name(matcher) { output }`. A call has no `!` and looks
like an ordinary call, with `(…)`, `[…]` or `{…}`. It can go where an expression,
statement, item, type or pattern goes. Line breaks between a macro's arguments count only
where a fragment parses statements, as in `{ $($s:stmt)* }`.

Names work as they do in Rust 2.0 `macro` items, not `macro_rules!`:

- A name in a macro's body means what it means where the macro is written: its own
  package's functions, imports and private items, never the caller's. So there's no
  `$crate`; write `helper()`, not `$crate::helper()`.
- Variables, labels and items the body makes are its own. The caller can't see them, and
  they never hide the caller's. Names passed in as arguments keep the caller's meaning,
  so `newType(Meters, float64)` makes a `Meters` the caller can use.
- A variable or parameter hides a macro of the same name, and a macro defined in a block
  is seen from there to the end of the block.

Visibility is the same as for other items. A plain `macro` is seen in its package and
those inside it, an `internal` one in the whole module, and a `public` one by other
modules (Rust's `#[macro_export]`). Another module's macro is called through its package,
or imported by name:

```vertex
import "json"
import { value } from "json"

let a = json.value({ "name": name, "tags": ["x", "y"] })
let b = value([1, 2, 3])
```

An error in a macro's output points where it went wrong, with "in this macro call" at the
call. When the macro is another module's, it points at the call. A macro's output can
call macros 128 deep, as in Rust; `@recursionLimit(256)` above `package` raises that, like
`#![recursion_limit = "256"]`. Built-in names such as `println` and `vec` are reserved
and can't be defined as macros.

### Procedural macros

A module whose `vs.mod` sets `kind = "macro"` compiles to a host procedural-macro server
(Cargo's `proc-macro = true`). Its public functions take and return `macros.TokenStream`
(from the standard library's `"macros"` package, which carries `line_break_before` on each
token and also works outside a running macro, so there is no `proc-macro2`) and are marked
with one of three attributes:

- `@macro` — function-like macro (`func name(input: TokenStream) -> TokenStream`), called
  as `name(…)`, `name[…]`, or `name { … }`.
- `@attributeMacro` — attribute macro (`func name(attr: TokenStream, item: TokenStream) -> TokenStream`),
  written `@name` or `@name(…)` on an item.
- `@deriveMacro(TraitName, attributes(helper))` — derive macro
  (`func deriveTrait(input: TokenStream) -> TokenStream`), invoked via `@derive(TraitName)`.

In procedural macro output, a multi-segment path whose first segment isn't in scope
resolves as a crate or std package root (Rust's `::crate_name::Item`), including child
packages such as `serial.de.Visitor`. A library can re-export procedural macros alongside
traits of the same name using `public import { Serialize, Deserialize } from "serial_derive"`.
Use the `syntax` and `quote` packages (Vertex's ports of `syn` and `quote`) to parse
Vertex syntax and build token streams.

---

## A complete program

A small task store that reads tasks from a file, adds some, syncs from two URLs at once and
prints the open ones. It uses most of what's above.

```rust
// Rust
use std::cell::RefCell;
use std::collections::HashMap;
use std::fmt;
use std::rc::Rc;
use std::{fs, io};

#[derive(Debug, Clone, Copy, PartialEq)]
enum Status { Todo, Doing, Done }

#[derive(Debug, Clone)]
struct Task {
    id: i64,
    title: String,
    status: Status,
}

impl Task {
    pub fn new(id: i64, title: String) -> Task {
        Task { id, title, status: Status::Todo }
    }
    pub fn is_open(&self) -> bool { self.status != Status::Done }
    pub fn advance(&mut self) {
        self.status = match self.status {
            Status::Todo => Status::Doing,
            Status::Doing | Status::Done => Status::Done,
        };
    }
}

trait Renderer {
    fn render(&self) -> String;
}

impl Renderer for Task {
    fn render(&self) -> String {
        let mark = match self.status {
            Status::Todo => " ",
            Status::Doing => "~",
            Status::Done => "x",
        };
        format!("[{mark}] #{} {}", self.id, self.title)
    }
}

#[derive(Debug)]
enum StoreError {
    Io(io::Error),
    Http(reqwest::Error),
    Parse { line: i64, message: String },
    NotFound(i64),
}

impl From<io::Error> for StoreError {
    fn from(e: io::Error) -> Self { StoreError::Io(e) }
}
impl From<reqwest::Error> for StoreError {
    fn from(e: reqwest::Error) -> Self { StoreError::Http(e) }
}

fn parse_line(line: &str, n: i64) -> Result<Task, StoreError> {
    let (raw_id, title) = line.split_once('|').ok_or(StoreError::Parse {
        line: n,
        message: "expected id|title".to_string(),
    })?;
    let id: i64 = raw_id.trim().parse().map_err(|_| StoreError::Parse {
        line: n,
        message: format!("bad id {raw_id:?}"),
    })?;
    Ok(Task::new(id, title.trim().to_string()))
}

struct StoreInner {
    tasks: HashMap<i64, Task>,
    next_id: i64,
}

#[derive(Clone)]
struct Store(Rc<RefCell<StoreInner>>);

impl Store {
    pub fn open(path: &str) -> Result<Store, StoreError> {
        let text = fs::read_to_string(path)?;
        let mut tasks = HashMap::new();
        for (i, line) in text.lines().enumerate() {
            let task = parse_line(line, i as i64 + 1)?;
            tasks.insert(task.id, task);
        }
        let next_id = tasks.keys().max().copied().unwrap_or(0) + 1;
        Ok(Store(Rc::new(RefCell::new(StoreInner { tasks, next_id }))))
    }

    pub fn add(&self, title: String) -> i64 {
        let mut s = self.0.borrow_mut();
        let id = s.next_id;
        s.next_id += 1;
        s.tasks.insert(id, Task::new(id, title));
        id
    }

    pub fn advance(&self, id: i64) -> Result<(), StoreError> {
        let mut s = self.0.borrow_mut();
        let task = s.tasks.get_mut(&id).ok_or(StoreError::NotFound(id))?;
        task.advance();
        Ok(())
    }

    pub fn open_tasks(&self) -> Vec<Task> {
        let mut open: Vec<Task> = self.0.borrow().tasks.values()
            .filter(|t| t.is_open())
            .cloned()
            .collect();
        open.sort_by_key(|t| t.id);
        open
    }
}

fn print_all<T: Renderer>(items: &[T]) {
    for item in items {
        println!("{}", item.render());
    }
}

fn longest_title<'a>(a: &'a Task, b: &'a Task) -> &'a str {
    if a.title.len() >= b.title.len() { &a.title } else { &b.title }
}

async fn sync_remote(store: &Store, url: &str) -> Result<usize, StoreError> {
    let body = reqwest::get(url).await?.text().await?;
    let mut added = 0;
    for line in body.lines() {
        store.add(line.to_string());
        added += 1;
    }
    Ok(added)
}

#[tokio::main]
async fn main() -> Result<(), StoreError> {
    let store = Store::open("tasks.txt")?;
    let id = store.add("write the usage guide".to_string());
    store.advance(id)?;

    let (a, b) = tokio::join!(
        sync_remote(&store, "https://example.com/a.txt"),
        sync_remote(&store, "https://example.com/b.txt"),
    );
    println!("synced {} + {} tasks", a?, b?);

    let open = store.open_tasks();
    print_all(&open);

    let doing = open.iter().filter(|t| t.status == Status::Doing).count();
    println!("{doing} in progress");

    if let [first, second, ..] = open.as_slice() {
        println!("longest title: {}", longest_title(first, second));
    }

    match store.advance(999) {
        Ok(()) => println!("advanced"),
        Err(StoreError::NotFound(id)) => println!("no task #{id}"),
        Err(e) => return Err(e),
    }
    Ok(())
}
```

```vertex
// Vertex
package main

import { HashMap } from "collections"
import "fs"
import "io"
import "task"
import "http"

@derive(Debug, Clone, Copy, PartialEq)
enum Status { Todo; Doing; Done }

@derive(Debug, Clone)
struct Task {
    id: int64
    title: string
    status: Status
}

implement Task {
    public func new(id: int64, title: string) -> Task {
        Task { id, title, status: Status.Todo }
    }
    public func isOpen(&self) -> bool { self.status != Status.Done }
    public func advance(&mut self) {
        self.status = match self.status {
            Status.Todo => Status.Doing
            Status.Doing | Status.Done => Status.Done
        }
    }
}

trait Renderer {
    func render(&self) -> string
}

implement Renderer for Task {
    func render(&self) -> string {
        let mark = match self.status {
            Status.Todo => " "
            Status.Doing => "~"
            Status.Done => "x"
        }
        format("[{mark}] #{} {}", self.id, self.title)
    }
}

@derive(Debug)
enum StoreError {
    Io(io.Error)
    Http(http.Error)
    Parse { line: int64; message: string }
    NotFound(int64)
}

implement From<io.Error> for StoreError {
    func from(e: io.Error) -> Self { StoreError.Io(e) }
}
implement From<http.Error> for StoreError {
    func from(e: http.Error) -> Self { StoreError.Http(e) }
}

func parseLine(line: &string, n: int64) -> (Task, error<StoreError>) {
    let (rawId, title) = line.splitOnce('|').okOr(StoreError.Parse {
        line: n,
        message: "expected id|title".toString(),
    })?
    let id: int64 = rawId.trim().parse().mapErr(func(_) {
        StoreError.Parse { line: n, message: format("bad id {rawId:?}") }
    })?
    Task.new(id, title.trim().toString())
}

class Store {
    tasks: HashMap<int64, Task>
    nextId: int64
}

implement Store {
    public func open(path: &string) -> (Store, error<StoreError>) {
        let text = fs.readTextBlocking(path)?
        var tasks = HashMap.new()
        for (i, line) in text.lines().enumerate() {
            let task = parseLine(line, i as int64 + 1)?
            tasks.insert(task.id, task)
        }
        let nextId = tasks.keys().max().copied().unwrapOr(0) + 1
        Store { tasks, nextId }
    }
}

public func (s: &Store) add(title: string) -> int64 {
    let id = s.nextId
    s.nextId += 1
    s.tasks.insert(id, Task.new(id, title))
    id
}

public func (s: &Store) advance(id: int64) -> error<StoreError> {
    let task = s.tasks.getMut(&id).okOr(StoreError.NotFound(id))?
    task.advance()
}

public func (s: &Store) openTasks() -> Vec<Task> {
    var open: Vec<Task> = s.tasks.values()
        .filter(func(t) { t.isOpen() })
        .cloned()
        .collect()
    open.sortByKey(func(t) { t.id })
    open
}

func printAll<T: Renderer>(items: &[T]) {
    for item in items {
        println("{}", item.render())
    }
}

func longestTitle<a>(a: &a Task, b: &a Task) -> &a string {
    if a.title.len() >= b.title.len() { &a.title } else { &b.title }
}

async func syncRemote(store: &Store, url: &string) -> (uint, error<StoreError>) {
    let body = http.get(url).await?.text().await?
    var added = 0
    for line in body.lines() {
        store.add(line.toString())
        added += 1
    }
    added
}

async func main() -> error<StoreError> {
    let store = Store.open("tasks.txt")?
    let id = store.add("write the usage guide".toString())
    store.advance(id)?

    let (a, b) = task.join(
        syncRemote(&store, "https://example.com/a.txt"),
        syncRemote(&store, "https://example.com/b.txt"),
    ).await
    println("synced {} + {} tasks", a?, b?)

    let open = store.openTasks()
    printAll(&open)

    let doing = open.iter().filter(func(t) { t.status == Status.Doing }).count()
    println("{doing} in progress")

    if let [first, second, ..] = open.asSlice() {
        println("longest title: {}", longestTitle(first, second))
    }

    let err = store.advance(999)
    if err != nil {
        match err {
            StoreError.NotFound(id) => println("no task #{id}")
            _ => return err
        }
    }
}
```

---

## Quick reference

| Rust | Vertex |
| --- | --- |
| `mod geo;` / `use std::fs;` / `use a::B;` | folder packages / `import "fs"` / `import { B } from "a"` |
| `fn f(x: i32) -> i32` | `func f(x: int32) -> int32` |
| `let mut x = 0;` | `var x = 0` |
| `pub`, `pub(crate)` | `public`, `internal` |
| `a::b::C` | `a.b.C` |
| `"5".parse::<i64>()`, `Vec::<i32>::new()` | `"5".parse<int64>()`, `Vec<int32>.new()` |
| `impl T { … }` | `implement T { … }` or `func (t: &T) m()` |
| `impl Tr for T { … }` | `implement Tr for T { … }` |
| `T::new()` | `T.new()` |
| `&self`, `&mut self`, `self`, `mut self` | the same, and `var self` |
| `#[derive(Debug)]` | `@derive(Debug)` |
| `#![allow(dead_code)]` | `@allow(deadCode)` on `package` |
| `#![no_core]` / `#![no_std]` | `@noCore` / `@noStd` on `package` |
| `#[track_caller]` | `@trackCaller` |
| `#[panic_handler]` | `@panicHandler` |
| `assert_ne!(a, b)` | `assertNe(a, b)` |
| `debug_assert!(ok)`, `debug_assert_eq!(a, b)` | `debugAssert(ok)`, `debugAssertEq(a, b)` (checked only without `--release`) |
| `dbg!(x)` | `dbg(x)` |
| `stringify!(a + b)`, `concat!("v", 1)` | `stringify(a + b)`, `concat("v", 1)` |
| `include_str!("f.txt")`, `include_bytes!("f.bin")` | `includeStr("f.txt")`, `includeBytes("f.bin")` (relative to the file) |
| `compile_error!("…")` | `compileError("…")` |
| `#[must_use]` | `@mustUse` or `@mustUse("why")` |
| `std::any::type_name_of_val(&x)` | `typeNameOfVal(&x)` or `format("{x:T}")` |
| `TypeId::of::<T>()`, `x.downcast_ref::<T>()` | `TypeId.of<T>()`, `x.downcastRef<T>()` (`import { Any, TypeId } from "any"`) |
| `use Option::{Some, None};` | `import { Some, None } from "option/Option"` |
| `struct P { x: f64, y: f64 }` | `struct P { x: float64; y: float64 }` |
| `enum E { A, B(i32) }` | `enum E { A; B(int32) }` |
| `A => 1,` | `A => 1` |
| `fn f() -> Result<T, E>` | `func f() -> (T, error<E>)`, or `(T, error)` for any error |
| `fn f() -> Result<(), E>` | `func f() -> error<E>`, or `error` |
| `Ok(x)`, `return Err(e)` | `x`, `return (nil, e)` |
| `match f() { Ok(x) => …, Err(e) => … }` | `let (x, err) = f()`, then `if err != nil { … }` |
| `println!`, `format!`, `vec![…]` | `println`, `format`, `vec[…]` |
| `macro_rules! m { ($x:expr) => { … }; }` | `macro m($x:expr) { … }`, or arms on their own lines |
| `#[macro_export]` | `public macro` |
| `m!(x)`, `other_crate::m!(x)` | `m(x)`, `other.m(x)` or `import { m } from "other"` |
| `#![recursion_limit = "256"]` | `@recursionLimit(256)` on `package` |
| `fn f<'a>(x: &'a str) -> &'a str` | `func f<a>(x: &a string) -> &a string` |
| `struct S<'a> { r: &'a str }` | `struct S<a> { r: &a string }` |
| `&'static str` | `&static string` |
| `'outer: loop { break 'outer }` | `outer: loop { break outer }` |
| `\|x\| x + 1`, `move \|x\| …` | `func(x) { x + 1 }` |
| `async move { … }` | `async { … }` |
| `Rc<dyn Fn(u32)>` | `func(uint32)` |
| `Rc<RefCell<T>>` | `class` |
| `i64`, `usize`, `f64`, `String`, `&str`, `!` | `int64`, `uint`, `float64`, `string`, `&string`, `never` |
| `c_int`, `CString`, `&CStr` | `c_int`, `cstring`, `&cstring` |
| `unsafe extern "C" { fn f(); type T; }` | `unsafe extern "C" { func f(); type T }` |
| `#[unsafe(export_name = "x")]` | `@unsafe(exportName = "x")` |
| `snake_case` | `camelCase` (`PascalCase` for types, traits, variants) |
