// Mistakes in an `if err != nil` that are found before types are checked.

package main

func f() -> (int, error) { 1 }
func g() -> error { }

func usedAfterwards() {
    let (x, err) = f()
    if err != nil { return }
    println("{x} {err}") //~ ERROR `err` only exists inside its `if err != nil { … }`
}

func usedInElse() {
    let err = g()
    if err != nil { return } else { println("{err}") } //~ ERROR `err` only exists inside its `if err != nil { … }`
}

func checkedLate() {
    let (x, err) = f()
    println("first")
    if err != nil { return } //~ ERROR `err != nil` has to be right after the call that sets `err`
    println("{x}")
}

func withMore(b: bool) {
    let (x, err) = f()
    if b && err != nil { return } //~ ERROR `err != nil` has to be right after the call that sets `err`
}

func equals() {
    let (x, err) = f()
    if err == nil { println("{x}") } //~ ERROR an error is checked with `if err != nil`
}

func otherName() {
    let e = 1
    let (x, err) = f()
    if e != nil { return } //~ ERROR `e != nil` has to be right after the call that sets `e`
}

func checkedTwice() {
    let (x, err) = f()
    if err != nil { return }
    if err != nil { return } //~ ERROR `err != nil` has to be right after the call that sets `err`
}
