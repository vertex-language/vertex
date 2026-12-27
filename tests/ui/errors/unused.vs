// An unused `Result` is an error, wherever it is.

package main

func g() -> error<string> { }
func n() -> (int, error) { 1 }

func middle() -> error<string> {
    g() //~ ERROR this drops an error
    g()?
}

func lastLine() -> error<string> {
    g() //~ ERROR this drops an error
}

func branches(b: bool) {
    if b { g() } else { n() } //~ ERROR this drops an error
    //~^ ERROR this drops an error
}

func afterCheck() {
    let err = g()
    if err != nil {
        n() //~ ERROR this drops an error
    }
}

func literals() {
    let a = func() -> () { g() } //~ ERROR this drops an error
    let b = func() -> error<string> { g() } //~ ERROR this drops an error
    let d = async { g(); 1 } //~ ERROR this drops an error
}

func writtenErr() -> error<string> {
    Err("no".toString()) //~ ERROR this drops an error
    g()?
}

func writtenOk() -> error<string> {
    g()?
    Ok(()) //~ ERROR this drops an error
}

func ignored() {
    let _ = g()
    _ = n()
}
