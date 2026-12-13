<p align="center">
  <img src="docs/assets/banner.png" alt="The compiler for Vertex. vsc checks every type, move and borrow, then builds a native program." width="100%">
</p>

**vsc** is the compiler for [Vertex](https://github.com/vertex-language/vertex-language),
a general-purpose language for AI, cloud, systems and apps. It checks every type,
move and borrow, then builds a fast, native program for macOS, Linux, Windows
and Android. This repository also holds Vertex's core, alloc and standard libraries.

> [!NOTE]
> New to Vertex? Start with the language tour in
> [vertex-language/vertex-language](https://github.com/vertex-language/vertex-language).

### Install

```bash
curl -fsSL https://vertex-language.github.io/install.sh | sh
```

That installs `vertex`, `vsc` and the standard library into `~/.vertex` and puts
`~/.vertex/bin` on your `PATH`. Check it with `vertex --version`. On Linux,
programs link through the system C compiler, so install `cc` too (Debian or
Ubuntu: `sudo apt install build-essential`). On Windows, run the command in
[WSL](https://learn.microsoft.com/windows/wsl/install) for now: `vsc` can't
link Windows programs yet.
See [more install options](#install-vertex), or [build from source](#build-from-source).

### What's inside

1. [**Compiler**](compiler): the `vsc` driver and every stage from parsing to code generation
1. [**Module tool**](src/tools/vertex): the `vertex` command (`new`, `build`, `run`, `test`, `add`, `update`)
1. [**Standard libraries**](library): `core`, `alloc` and `std` (`io`, `fs`, `bytes`, `net`, `task`, `thread`, `sync`, `channel`, `time`, `collections`, …)
1. [**Build tool**](src/bootstrap): `./x`, which builds, tests and formats the workspace
1. [**Tests**](tests): diagnostics checked stage by stage, and programs checked against Rust
1. [**Reference**](src/doc/reference): the usage guide and the grammar

## Quickstart

### Install Vertex

The installer downloads the
[latest release](https://github.com/vertex-language/vertex/releases/latest) for
your platform, checks it against the release's `SHA256SUMS.txt`, installs it and
builds the standard library's metadata:

```bash
curl -fsSL https://vertex-language.github.io/install.sh | sh
```

On Windows, use [WSL](https://learn.microsoft.com/windows/wsl/install) for now.
Once `vsc` links Windows programs, releases will include Windows builds and
`irm https://vertex-language.github.io/install.ps1 | iex` will install them.

To read the script before running it:

```bash
curl -fsSL https://vertex-language.github.io/install.sh -o install.sh
less install.sh && sh install.sh
```

Set `VERTEX_VERSION=v0.1.0` to install a particular release, `VERTEX_HOME=DIR`
to install somewhere other than `~/.vertex`, or `VERTEX_NO_MODIFY_PATH=1` to
leave your shell profile alone:

```bash
curl -fsSL https://vertex-language.github.io/install.sh | VERTEX_VERSION=v0.1.0 sh
```

Everything Vertex installs or caches lives in that one folder:

| | |
| :--- | :--- |
| `~/.vertex/bin` | `vertex` and `vsc` |
| `~/.vertex/lib/vsc/library` | The sources of `core`, `alloc` and `std` |
| `~/.vertex/lib/vsc/cache` | Compiled metadata for the standard library, built at install |
| `~/.vertex/git` | Git modules that `vertex add --git` fetches, shared by every project |

To update, run the installer again: it replaces the binaries and the library
and keeps `~/.vertex/git`. To uninstall, delete `~/.vertex` and the line the
installer added to your shell profile.

### Build from source

You need [rustup](https://rustup.rs) and `git`. Cargo fetches
[`obsidian`](https://github.com/vertex-language/obsidian), the native backend,
at the commit in `Cargo.lock`. On Linux, `vsc` links through the system C
compiler, so install `cc` first (on Debian or Ubuntu:
`sudo apt install build-essential`).

```bash
git clone https://github.com/vertex-language/vertex
cd vertex && ./x install
```

On Windows, run `.\x.ps1 install` instead. `rustup` picks the right Rust
toolchain for you. `./x install` builds a release `vsc` and `vertex` and
installs them, with the standard library, into the same `~/.vertex` layout as
the installer. Set `VERTEX_HOME` or pass `./x install --prefix DIR` to install
somewhere else. The installed toolchain doesn't need the checkout: you can move
or delete it afterwards.

> [!NOTE]
> Why not `cargo install`? It installs only a binary, and `vsc` also needs the
> standard library's sources and a writable cache beside them. `./x install`
> installs all three together.

### Build for compiler work

`./x build` builds `vertex` and `vsc` into `target/release` without
installing them. `./x build --debug` builds unoptimized binaries in
`target/debug` instead; they compile Vertex code about 14 times slower.

To build against a local checkout of obsidian while you change both, override
the git dependency in a `.cargo/config.toml` outside this repository (Cargo
reads it from any parent folder, such as the one holding both checkouts):

```toml
[patch."https://github.com/vertex-language/obsidian"]
obsidian = { path = "obsidian" }
```

Once your obsidian change is pushed, remove the override and run
`cargo update -p obsidian` to lock the new commit in `Cargo.lock`.

### Set up your editor

[`vscode-vertex`](https://github.com/vertex-language/vscode-vertex) adds
syntax highlighting to VS Code for `.vs` files and ` ```vertex ` blocks in
Markdown. Package and install it from its checkout:

```bash
git clone https://github.com/vertex-language/vscode-vertex
cd vscode-vertex
npx @vscode/vsce package
code --install-extension vscode-vertex-*.vsix
```

### Run your first program

Create a file called `hello.vs`:

<img src="docs/assets/snippets/hello.png" alt="hello.vs: package main, with a main function that prints Hello, Vertex!" width="100%">

Then run it with `vertex`:

```bash
vertex run hello.vs
```

Or create a module, a folder with a `vs.mod` manifest:

```bash
vertex new hello
cd hello
vertex run
```

## Learn the language

A short tour of what `vsc` compiles. The
[full tour](https://github.com/vertex-language/vertex-language#learn-the-language)
lives in vertex-language.

### Define values and methods

`let` binds a value for good, and `var` lets it change. A method names its
receiver, which says whether it reads it (`&Point`) or changes it
(`&mut Point`).

<img src="docs/assets/snippets/methods.png" alt="A Point struct with a new function, a distance method on &Point and a scale method on &mut Point, printing 14" width="100%">

### Transform collections

`Vec`, `HashMap` and iterators come with the usual transformations, and
`vec[…]` builds a vector.

<img src="docs/assets/snippets/collections.png" alt="Counting words in a HashMap, then keeping the ones seen more than once, sorted" width="100%">

### Model data with enums

Enum variants carry data, and `match` checks that you handle every case.

<img src="docs/assets/snippets/enums.png" alt="A Shape enum with Circle and Rect variants, matched to compute each area" width="100%">

### Share behavior with traits

A trait describes behavior, `implement … for` gives it to a type, and generics
work over any type that has it. `dyn` picks the implementation at run time.

<img src="docs/assets/snippets/traits.png" alt="A Shape trait implemented for Square and Circle, a generic biggest function, and a total over boxed shapes, printing 12.14" width="100%">

### Handle errors

Failures are values. A function returns a `Result`, `?` passes an error up, and
the caller decides what to do with it.

<img src="docs/assets/snippets/errors.png" alt="A parsePort function returning Result, matched on Ok and Err, with unwrapOr for a fallback of 80" width="100%">

### Own and borrow memory

Every value has one owner. You can lend it to any number of readers (`&T`) or
to one writer (`&mut T`), and the compiler checks every borrow. A lifetime like
`a` ties a returned reference to its inputs.

<img src="docs/assets/snippets/ownership.png" alt="A string lent mutably to shout, compared with longest, whose lifetime a links its inputs to its result, then moved into consume" width="100%">

### Pass functions as values

A function literal is a `func` without a name. It borrows what it uses while it
stays local, and owns what it captures when it's stored, returned or spawned.

<img src="docs/assets/snippets/closures.png" alt="A triple literal passed to a generic applyTwice, a counter literal that borrows count, and a makeAdder that returns a literal" width="100%">

### Share objects with classes

A `class` is a shared object. Copying it shares the same object, and its
methods can change its fields.

<img src="docs/assets/snippets/classes.png" alt="A Counter class shared between two names, with both adding to the same count of 5" width="100%">

### Run work on threads

Threads share state through `Arc` and `Mutex`. A function literal given to
`thread.spawn` owns what it captures, so the compiler rules out data races.
`thread.scope` runs threads that borrow the caller's locals instead, and
`sync` adds `RwLock`, `Condition`, `Barrier`, `Once` and `Lazy`.

<img src="docs/assets/snippets/threads.png" alt="Four threads adding to a total inside an Arc of Mutex, printing 100" width="100%">

### Write async code

`async func` compiles to a state machine that keeps only what it needs across
each `.await`. `async func main` runs without any setup: `task.spawn` runs
tasks on a worker thread per CPU, and `task.scope` runs child tasks that
borrow, cancelling the rest when one fails. Timers (`time.sleep`,
`task.timeout`), async channels and `task.spawnBlocking` come with it.

<img src="docs/assets/snippets/async.png" alt="An async brew function that sleeps, with two calls run together by task.join, finishing in 300ms rather than 500" width="100%">

## Use the standard library

> [!NOTE]
> **In progress.** Native builds automatically load `core`, `alloc` and `std`:
> `println`/`eprintln`, `format`, `Box`, `Vec`, `string`, `class` reference
> counting (`Arc`/`Rc` + `Weak`), `@derive`, `dyn Trait` trait objects and
> `core`'s packages (`"option"`, `"cmp"`, `"mem"`, `"iter"`, `"ops"`, `"fmt"`,
> `"sync/atomic"`, `"future"`, …) all work natively, as do `collections`,
> `fs`, `thread`, `sync`, `channel`, `time`, the `task` runtime and `net`'s
> addresses, lookups and TCP and UDP sockets, blocking or async on the
> runtime's I/O reactor (kqueue or epoll; POSIX systems for now: macOS, Linux
> and Android); `-Z run-mir` also runs examples in the interpreter.

Import packages by path. `import "fs"` binds `fs`, and
`import { HashMap } from "collections"` brings in single names. `Option`,
`Result`, `Vec`, `Box` and the common traits need no import.

| | |
| :--- | :--- |
| Core | `fmt` · `ops` · `num` · `mem` |
| Data | `collections` · `rc` |
| System | `fs` · `io` · `ffi` |
| Concurrency | `thread` · `sync` · `channel` · `task` |
| Networking | `net` |

### Read and write files

<img src="docs/assets/snippets/files.png" alt="Writing notes.txt with fs.writeTextBlocking, reading it back, and printing each numbered line" width="100%">

## Use the official modules

Modules the Vertex project publishes have bare names, like std's, and are
added with `vertex add`. They're written in Vertex, with no C underneath.

| | |
| :--- | :--- |
| [`http`](https://github.com/vertex-language/http) | HTTP/1.1 clients and servers on std's async runtime |
| [`crypto`](https://github.com/vertex-language/crypto) | SHA-2, HMAC, HKDF and ChaCha20-Poly1305, constant-time where it matters |

### Serve HTTP

```bash
vertex add http --git https://github.com/vertex-language/http
```

<img src="docs/assets/snippets/http.png" alt="An async handle function routing / and /hello/name with Response.fromText, and a main that runs http.serve on port 8080" width="100%">

### Hash, sign and encrypt

```bash
vertex add crypto --git https://github.com/vertex-language/crypto
```

<img src="docs/assets/snippets/crypto.png" alt="Hashing with Sha256, signing and verifying with Hmac, deriving a key with Hkdf, then sealing and opening a message with ChaCha20Poly1305" width="100%">

## Organize code into packages and modules

A folder is a package, and every `.vs` file in it belongs to it, with no list
of files to keep. A program starts at `func main()` in package `main`.

A module is a folder with a `vs.mod` and every package under it, as in Go.
A module is built as one unit, has one version, and is what `vertex add`
adds as a dependency.

```
geo/
├── vs.mod
├── main.vs
└── geometry/
    └── geometry.vs
```

<img src="docs/assets/snippets/package-geometry.png" alt="geometry/geometry.vs: package geometry, with a public Rect struct and a public area function" width="100%">

<img src="docs/assets/snippets/package-main.png" alt="main.vs: imports ./geometry as geo along with Rect, and prints the area of a 3 by 4 Rect, 12" width="100%">

```bash
vertex run
```

No file name is special: the `package` line decides what a folder builds.
`package main` is a program, and any other name is a library.

The folder holding `vs.mod` is the module's root package. A library module can
carry programs too: any folder under it whose files say `package main`, such
as `examples/hello/`, is a program of its own that imports the library by
name. `vertex build` builds the library and every program, and
`vertex run ./examples/hello` runs one.

Names are private to their package unless you mark them `internal` (visible to
the whole module) or `public` (visible to everyone).

An import path says who owns what it names: a bare name (`"fs"`, `"http"`) is
the Vertex project's, `"@acme/web"` is a community module under its owner's
scope, and `"./geometry"` or `"../shared"` is one of your own module's folders.

### Manage dependencies

Add other modules as git or path dependencies:

```bash
vertex add sample --git https://github.com/vertex-language/sample --tag v0.1.0
vertex add @acme/log --path ../log
vertex build --release
vertex update
```

`vs.mod` is one directive per line, as in Go's `go.mod`, with `//` comments.
`vertex add` and `vertex remove` change only the `require` lines:

```
module geo
version 0.1.0
vertex 0.1

require sample git https://github.com/vertex-language/sample tag v0.1.0
require @acme/log path ../log
```

`require ( … )` groups several, one per line. A git dependency takes `tag`,
`branch`, `rev` or `dir` after its URL. `vs.sum` locks each git dependency to a
commit and a SHA-256 checksum, one line per module; path dependencies are read
from disk as they are.

A dependency or native library that only some platforms need takes the same
`@cfg(...)` as source does, on its line, on a line of its own above it, or on a
`require (` block:

```
@cfg(target_os = "macos") require darwin git https://github.com/vertex-language/darwin
@cfg(target_os = "windows") require windows git https://github.com/vertex-language/windows
@cfg(target_os = "macos") link AppKit
```

A build fetches and compiles only the dependencies for its target, and the
code importing them carries the same `@cfg`. `vs.sum` still locks all of
them, so it's the same file on every platform: `vertex add NAME … --cfg
'target_os = "windows"'` writes such a line.

## Call C code

Declare C functions in an `unsafe extern "C"` block. C's types are already in
scope. Raw pointers and calls the compiler can't check go inside
`unsafe { … }`, and a `safe func` can be called without it.

<img src="docs/assets/snippets/ffi.png" alt="Declaring abs and strlen from libc, then calling abs safely and strlen in an unsafe block" width="100%">

## Write tests

Mark a function with `@test` to make it a test (sync or `async`). `vertex test`
builds every test into a runner and runs them all (or filter by name):

<img src="docs/assets/snippets/tests.png" alt="math.vs: package math, with a public double function and a doublesNegatives test using assertEq" width="100%">

```bash
vertex test
vertex test doubles
```

## Command-line options

Use `vertex` for day-to-day development (`new`, `init`, `build`, `run`, `test`,
`add`, `remove`, `update`, `clean`). Build systems and debugging tools can call
`vsc` directly:

| | |
| :--- | :--- |
| `vsc main.vs -o app` | Compile and link a program |
| `-O`, `-C opt-level=3` | Optimize |
| `-g` | Include debug information |
| `--module-type=lib` | Build a library |
| `--extern name=path` | Use a library |
| `--test` | Build the tests |
| `--emit=metadata` | Check without generating code |
| `--emit=obj`, `--emit=asm` | Write an object file or assembly |
| `--target=TRIPLE` | Build for another target |
| `-Z run-mir` | Run `main` in the interpreter |
| `-Z unpretty=ast`, `-Z dump-mir` | Print the parsed source or MIR |

## Supported targets

| | |
| :--- | :--- |
| macOS | `aarch64-apple-darwin`, `x86_64-apple-darwin` |
| Linux | `x86_64-unknown-linux-gnu`, `aarch64-unknown-linux-gnu` |
| Windows | `x86_64-pc-windows-msvc`, `aarch64-pc-windows-msvc` |
| Android | `aarch64-linux-android` |

## How it works

`vsc` parses source line by line into a syntax tree, resolves names and
lifetimes, then lowers and type-checks the tree. Each function body becomes MIR,
where moves, initialization and borrows are checked and `async` functions become
state machines. Generic code is specialized, and
[Obsidian](https://github.com/vertex-language/obsidian) turns the result into
native code and links the program.

## Contributing

Share bug reports and feature requests through
[GitHub issues](https://github.com/vertex-language/vertex/issues).

### Run the tests

```bash
./x test
./x tidy
```

`tests/ui/` checks the compiler's diagnostics, stage by stage. `tests/vertex/`
is a ladder of small programs, each a translation of a Rust program in
`tests/rust/`, and each must print what the Rust program prints.

The code pictures in this README and in vertex-language are real programs in
[`docs/snippets`](docs/snippets). `docs/snippets/check.sh` builds and runs
them all, and `node docs/snippets/render.js` draws the cards.

## Docs

- [**Language tour**](https://github.com/vertex-language/vertex-language): the language, feature by feature
- [**Usage guide**](src/doc/reference/usage.md): every feature, side by side with Rust
- [**Grammar**](src/doc/reference/grammar.md): Rust's grammar, with each change marked
- [**Core library**](library/core/src): the source of the core library

## Repositories

| | |
| :--- | :--- |
| [`vertex-language`](https://github.com/vertex-language/vertex-language) | The language: tour, examples and home page |
| [`vertex`](https://github.com/vertex-language/vertex) | The compiler, `vsc`, and the core library |
| [`obsidian`](https://github.com/vertex-language/obsidian) | The native backend: code generation and linking |
| [`http`](https://github.com/vertex-language/http) | The official HTTP module |
| [`crypto`](https://github.com/vertex-language/crypto) | The official cryptography module |
| [`vscode-vertex`](https://github.com/vertex-language/vscode-vertex) | Editor support |
| [`website`](https://github.com/vertex-language/website) | The website |

## License

Vertex is dual-licensed under the MIT license and the Apache License
(Version 2.0), at your option. See [LICENSE-APACHE](LICENSE-APACHE),
[LICENSE-MIT](LICENSE-MIT) and [COPYRIGHT](COPYRIGHT) for details.
