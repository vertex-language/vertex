// Calls that don't expand, and output that doesn't parse.

unknownThing(1, 2) //~ ERROR cannot find macro `unknownThing` in this scope

macro forever($x:expr) { forever($x) } //~ ERROR recursion limit reached while expanding `forever`

macro one($x:expr) { $x }

macro depth($($x:expr),*) { $x } //~ ERROR variable `x` is still repeating at this depth

macro pairs($($x:expr),*; $($y:expr),*) { ($($x + $y),*) } //~ ERROR meta-variable `x` repeats 2 times, but `y` repeats 1 time

macro unclear($($a:ident)* $b:ident) { 0 }

macro brokenItem() {
    func g() { 1 + } //~ ERROR expected expression, found `}`
}

brokenItem()

macro brokenExpr() { 1 2 } //~ ERROR macro expansion ignores `2` and anything after it

func f() {
    let a = forever(1)
    let b = one(1, 2) //~ ERROR no arm of macro `one` expected `,`
    let c = one() //~ ERROR unexpected end of the arguments of macro `one`
    let d = depth(1, 2)
    let e = pairs(1, 2; 3)
    let g = one(1 +) //~ ERROR expected expression, found end of macro arguments
    let h = one(let) //~ ERROR no arm of macro `one` expected keyword `let`
    let i = unclear(a b) //~ ERROR local ambiguity when calling macro `unclear`
    let j = brokenExpr()
    let k = one //~ ERROR expected value, found macro `one`
}
