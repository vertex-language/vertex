// `let (x, err) = f()` gives `x` a value only where `f` worked.

package main

func f() -> (int, error) { 1 }

func carriesOn() {
    let (x, err) = f()
    if err != nil {
        println("{err}")
    }
    println("{x}") //~ ERROR `x` has no value if there was an error
}

func usedWhereItFailed() {
    let (x, err) = f()
    if err != nil {
        println("{x} {err}") //~ ERROR `x` has no value if there was an error
        return
    }
}

func notMutable() {
    let (x, err) = f()
    if err != nil { return }
    x = 2 //~ ERROR cannot assign twice to immutable variable `x`
}

func leavesSometimes(b: bool) {
    let (x, err) = f()
    if err != nil {
        if b { return }
    }
    println("{x}") //~ ERROR `x` has no value if there was an error
}

// Fine: every path that gets here has an `x`.
func leaves(n: int) -> (int, error) {
    for i in 0..n {
        let (x, err) = f()
        if err != nil {
            if i > 1 { return (nil, err) }
            continue
        }
        println("{x}")
    }
    var (y, err) = f()
    if err != nil { panic("{err}") }
    y += 1
    y
}

func inLiteral() {
    let g = func() {
        let (x, err) = f()
        if err != nil { println("{err}") }
        println("{x}") //~ ERROR `x` has no value if there was an error
    }
    g()
}
