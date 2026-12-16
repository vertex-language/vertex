//@ run-pass
// A name in a macro's body means what it means where the macro is, for
// functions as well as variables.

func secret() -> int32 { return 7 }

macro callsSecret() { secret() }

func shadowed() -> int32 {
    func secret() -> int32 { return 8 }
    return callsSecret() * 10 + secret()
}

macro declares($x:expr) {{
    let v = 100
    $x + v
}}

struct Only { x: int32 }

macro makesOnly() {
    struct Only { y: int32 }

    func fromMacro() -> int32 { return Only { y: 5 }.y }
}

makesOnly()

macro getsFive($f:ident) {
    func helper() -> int32 { return 5 }

    func $f() -> int32 { return helper() }
}

getsFive(five)
getsFive(fiveAgain)

func main() {
    let v = 1
    assert(shadowed() == 78)
    assert(declares(v) == 101)
    assert(Only { x: 3 }.x == 3)
    assert(five() + fiveAgain() == 10)
}
