// Only a written `raises` wraps the success value, always exactly once.

package main

func g() raises string -> int { 1 }

func forwards() raises string -> int { g() } //~ ERROR mismatched types

func returnsForward() raises string -> int { return g() } //~ ERROR mismatched types

func returnsErr() raises string -> int {
    return Err("no".toString()) //~ ERROR mismatched types
}

func endsInErr() raises string -> int {
    Err("no".toString()) //~ ERROR mismatched types
}

func endsInOk() raises string -> int {
    Ok(1) //~ ERROR mismatched types
}

func returnsOk() raises string {
    return Ok(()) //~ ERROR mismatched types
}

func wrongType() raises string -> int { "one" } //~ ERROR mismatched types

func noValue() raises string -> int { } //~ ERROR mismatched types

func bareReturn() raises string -> int { return } //~ ERROR mismatched types

// v1 code never wraps.
func v1() -> Result<int, string> { 1 } //~ ERROR mismatched types

func literal() {
    takes(func(n) { n }) //~ ERROR mismatched types
}
func takes(f: func(int) raises string -> int) { }
