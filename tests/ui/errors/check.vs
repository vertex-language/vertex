// `let (x, err) = f()` and the `if err != nil` right after it.

package main

func f() -> (int, error) { 1 }
func g() -> error { }
func two() -> (int, string, error) { (1, "a".toString()) }
func plain() -> int { 1 }
func pair() -> (int, int) { (1, 2) }
func maybe() -> Option<int> { Some(1) }

func neverChecked() {
    let (x, err) = f() //~ ERROR `err` has to be checked right after this
    println("{x}")
}

func dropped() {
    let (x, _) = f() //~ ERROR this drops an error
    println("{x}")
}

func cantFail() {
    let (x, err) = pair() //~ ERROR `err != nil` checks a call that can fail
    if err != nil { return }
    println("{x}")
}

func cantFailAlone() {
    let err = plain() //~ ERROR `err != nil` checks a call that can fail
    if err != nil { return }
}

func option() {
    let (x, err) = maybe() //~ ERROR `err != nil` checks a call that can fail
    if err != nil { return }
    println("{x}")
}

func forgetsTheValue() {
    let err = f() //~ ERROR this call also returns a `int`
    if err != nil { return }
}

func tooFewNames() {
    let (x, err) = two()
    if err != nil { return }
    let n: int = x //~ ERROR mismatched types
}

func tooManyNames() {
    let (a, b, err) = f() //~ ERROR mismatched types
    if err != nil { return }
    println("{a} {b}")
}
