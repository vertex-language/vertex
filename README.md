<p align="center">
  <img src="docs/assets/banner.png" alt="vsc — the compiler for the Vertex language" width="100%">
</p>

`vsc` compiles [Vertex](https://github.com/vertex-language/vertex-language) to
native programs. Vertex is a statically typed systems language: ownership and
borrowing make it memory safe and free of data races at compile time, with no
garbage collector and no runtime VM, and its syntax stays light, with line
breaks instead of semicolons, `camelCase` names and dot-separated paths.

[Language](https://github.com/vertex-language/vertex-language) ·
[Usage guide](src/doc/reference/usage.md) ·
[Grammar](src/doc/reference/grammar.md) ·
[Editor support](https://github.com/vertex-language/vscode-vertex)

## Getting started

`vsc` builds from two sibling checkouts: this repository and
[Obsidian](https://github.com/vertex-language/obsidian), its native backend.

```bash
mkdir vertex-src && cd vertex-src
git clone https://github.com/vertex-language/vertex
git clone https://github.com/vertex-language/obsidian
cd vertex && ./x build
```

The compiler is written to `target/debug/vsc`. A program can be a single file:

<img src="docs/assets/snippets/hello.png" alt="hello.vs: package main, with a main function that prints Hello, Vertex!" width="100%">

```bash
vsc hello.vs -o hello
./hello
```

## The language

### Values

`let` binds a value for good, and `var` lets it change. A method names its
receiver, and says whether it reads it (`&Point`) or changes it (`&mut Point`).

<img src="docs/assets/snippets/values.png" alt="A Point struct with a length method on &Point and a scale method on &mut Point, printing 10" width="100%">

### Collections

`Vec`, `HashMap` and iterators give you the usual transformations.
`vec[…]` builds a vector.

<img src="docs/assets/snippets/collections.png" alt="Counting words in a HashMap, then keeping the ones seen more than once and printing them sorted" width="100%">

### Enums

Enum variants carry data, and `match` checks that every case is handled.

<img src="docs/assets/snippets/enums.png" alt="A Shape enum with Circle and Rect variants, matched to compute an area of 12" width="100%">

### Traits and generics

A trait describes behavior, `implement` gives it to a type, and generics work
over anything that has it.

<img src="docs/assets/snippets/generics.png" alt="A Measure trait implemented for Folder, and a generic largest function, printing 50" width="100%">

### Errors

Failures are values. A function returns a `Result`, `?` passes an error up, and
the caller decides what to do with it.

<img src="docs/assets/snippets/errors.png" alt="A parsePort function returning Result, matched on Ok and Err, with unwrapOr for a fallback of 8080" width="100%">

### Ownership and borrowing

Every value has one owner. You can lend it out with any number of shared
references (`&T`) or one mutable reference (`&mut T`), and the compiler checks
every borrow. A lifetime like `a` ties a returned reference to its inputs.

<img src="docs/assets/snippets/ownership.png" alt="A string borrowed mutably, then moved, with a longest function whose lifetime a links its inputs to its result" width="100%">

### Function literals

A function literal is a `func` without a name. It captures what it uses: it
borrows when it stays local, and owns what it captures when it's stored,
returned or spawned.

<img src="docs/assets/snippets/closures.png" alt="A triple literal passed to a generic applyTwice, a counter that borrows count, and a map over a vector" width="100%">

### Classes

A `class` is a shared object. Copying it shares the same object, and its methods
can change its fields.

<img src="docs/assets/snippets/classes.png" alt="A Counter class shared between two names, with both adding to the same count of 5" width="100%">

### Threads

Threads share state through `Arc` and `Mutex`. A function literal given to
`thread.spawn` owns what it captures.

<img src="docs/assets/snippets/threads.png" alt="Four threads adding to a total inside an Arc of Mutex, printing 100" width="100%">

### Async

`async func` compiles to a state machine that keeps only what it needs across
each `.await`. `async func main` runs without any setup.

<img src="docs/assets/snippets/async.png" alt="An async fetchLen function, with two calls run together by task.join" width="100%">

## Standard packages

Packages are imported by path. `import "std/fs"` binds `fs`, and
`import { HashMap } from "std/collections"` brings in single names.
`Option`, `Result`, `Vec`, `Box` and the common traits need no import.

| | |
| :--- | :--- |
| Core | `std/fmt` · `std/ops` · `std/num` · `std/mem` |
| Data | `std/collections` · `std/rc` |
| System | `std/fs` · `std/io` · `std/ffi` |
| Concurrency | `std/thread` · `std/sync` · `std/sync/mpsc` · `std/task` |
| Networking | `net/http` |

### Files

<img src="docs/assets/snippets/files.png" alt="Writing notes.txt with fs.write, reading it back, and printing each numbered line" width="100%">

## Writing packages

A folder is a package, and every `.vs` file in it belongs to it. Nothing lists
the files. A program starts at `func main()` in package `main`.

```
geo/
├── main.vs
└── shape/
    └── shape.vs
```

<img src="docs/assets/snippets/package-shape.png" alt="shape/shape.vs: package shape, with a public hypot function" width="100%">

<img src="docs/assets/snippets/package-main.png" alt="main.vs: imports ./shape and prints shape.hypot(3.0, 4.0), which is 5" width="100%">

```bash
vsc main.vs -o geo
```

Names are private to their package unless they're marked `package` (visible
to the whole library) or `public` (visible to everyone). A library is built
once and linked into programs that use it:

```bash
vsc shape/shape.vs --crate-type=lib --crate-name=shape -o libshape.rlib
vsc main.vs --extern shape=libshape.rlib -o geo
```

## C and `unsafe`

C functions are declared in an `unsafe extern "C"` block, and C's types are
already in scope. Raw pointers and calls that can't be checked go inside
`unsafe { … }`, and a `safe func` can be called without it.

<img src="docs/assets/snippets/ffi.png" alt="Declaring abs and strlen from libc, then calling abs safely and strlen in an unsafe block" width="100%">

## Tests

A function marked `@test` is a test. `--test` builds them into a program that
runs them all.

<img src="docs/assets/snippets/tests.png" alt="A double function and a doublesNegatives test using assertEq" width="100%">

```bash
vsc math.vs --test -o math-tests
./math-tests
```

## Commands

| | |
| :--- | :--- |
| `vsc main.vs -o app` | Compile and link a program |
| `-O`, `-C opt-level=3` | Optimize |
| `-g` | Include debug information |
| `--crate-type=lib` | Build a library |
| `--extern name=path` | Use a library |
| `--test` | Build the tests |
| `--emit=metadata` | Check without generating code |
| `--emit=obj`, `--emit=asm` | Write an object file or assembly |
| `--target=TRIPLE` | Build for another target |
| `-Z run-mir` | Run `main` in the interpreter |
| `-Z unpretty=ast`, `-Z dump-mir` | Print the parsed source or MIR |

## Targets

| | |
| :--- | :--- |
| `aarch64-apple-darwin`, `x86_64-apple-darwin` | macOS |
| `x86_64-unknown-linux-gnu`, `aarch64-unknown-linux-gnu` | Linux |
| `aarch64-linux-android` | Android |
| `x86_64-pc-windows-msvc`, `aarch64-pc-windows-msvc` | Windows |

## How it works

Source is parsed line by line into a syntax tree, names and lifetimes are
resolved, and the tree is lowered and type-checked. Each body becomes MIR, where
moves, initialization and borrows are checked and `async` functions become
state machines. Generic code is specialized, and
[Obsidian](https://github.com/vertex-language/obsidian) turns the result into
native code and links the program.

## Testing

```bash
./x test
./x tidy
```

`tests/vertex/` is a ladder of small programs, each run and compared with its
expected output in `tests/expected/`. `tests/ui/` checks the compiler's
diagnostics, stage by stage.

## Documentation

- [Usage guide](src/doc/reference/usage.md)
- [Grammar](src/doc/reference/grammar.md)
- [Core library](library/core/src)

## Repositories

| | |
| :--- | :--- |
| Language | [`vertex-language`](https://github.com/vertex-language/vertex-language) · [`website`](https://github.com/vertex-language/website) · [`vscode-vertex`](https://github.com/vertex-language/vscode-vertex) |
| Compiler and core library | [`vertex`](https://github.com/vertex-language/vertex) |
| Code generation | [`obsidian`](https://github.com/vertex-language/obsidian) |

## License

Vertex is distributed under the terms of both the MIT license and the Apache
License (Version 2.0), at your option.

See [LICENSE-APACHE](LICENSE-APACHE), [LICENSE-MIT](LICENSE-MIT), and
[COPYRIGHT](COPYRIGHT) for details.
