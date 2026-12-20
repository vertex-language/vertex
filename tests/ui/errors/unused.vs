// An unused `Result` is an error where errors are raised, and a warning
// elsewhere, including as a discarded last line.

package main

func g() raises string { }
func n() raises string -> int { 1 }

func middle() raises string {
    g() //~ ERROR unused `Result`
    g()?
}

func lastLine() raises string {
    g() //~ ERROR unused `Result`
}

func branches(b: bool) raises string {
    if b { g() } else { n() } //~ ERROR unused `Result`
    //~^ ERROR unused `Result`
}

func inTry() {
    try {
        n() //~ ERROR unused `Result`
        g() //~ ERROR unused `Result`
        g()?
    } except { g() } //~ WARN unused `Result`
}

// Each function literal and `async` block goes by its own signature.
func literals() raises string {
    let a = func() -> () { g() } //~ WARN unused `Result`
    let b = func() raises string -> () { g() } //~ ERROR unused `Result`
    // Without `->`, a literal's success type is inferred: here, a `Result`.
    let c = func() raises string { g() }
    let d = async { g(); 1 } //~ WARN unused `Result`
    a()
    b()?
    c()? //~ ERROR unused `Result`
    c()??
}

func writtenErr() raises string {
    Err("no".toString()) //~ ERROR unused `Result`
    g()?
}

func writtenOk() raises string {
    g()?
    Ok(()) //~ ERROR unused `Result`
}

func writtenInBranch(b: bool) raises string {
    if b { Err("no".toString()) } //~ ERROR unused `Result`
}

func ignored() raises string {
    let _ = g()
    _ = n()
}

func warned() { g() } //~ WARN unused `Result`

func warnedV1(b: bool) -> Result<(), string> {
    if b { n() } //~ WARN unused `Result`
    g() //~ WARN unused `Result`
    Ok(())
}
