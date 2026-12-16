// Mistakes in `macro` items.

macro badFollow($x:expr $y:expr) { 0 } //~ ERROR `$x` is followed by `$y`, which is not allowed for `expr` fragments

// In `{ }`, a line break ends a fragment, so anything can follow.
macro goodFollow { { $($name:ident: $t:ty)* } => {} }

macro badType { ($t:ty + $u:ty) => {} } //~ ERROR `$t` is followed by `+`, which is not allowed for `ty` fragments

macro badFragment($x:thing) { 0 } //~ ERROR invalid fragment specifier `thing`

macro noFragment($x) { 0 } //~ ERROR missing fragment specifier for `$x`

macro noArms {} //~ ERROR a macro needs at least one arm

macro noArrow { ($x:expr) { 0 } } //~ ERROR expected `=>` after a macro's matcher

macro noOutput { ($x:expr) => 0 } //~ ERROR a macro's output must be delimited

macro twice($a:expr, $a:expr) { $a } //~ ERROR duplicate matcher binding `a`

macro forever { ($($v:vis)*) => {} }
//~^ ERROR repetition matches empty token tree
//~^^ ERROR `$v` is followed by `$v`, which is not allowed for `vis` fragments

macro noKleene { ($($x:expr)) => {} } //~ ERROR expected one of: `*`, `+`, or `?` after `$( … )`

macro optional { ($($x:expr),?) => {} } //~ ERROR the `?` macro repetition operator does not take a separator

func f() {}
macro f() {} //~ ERROR the name `f` is defined multiple times
