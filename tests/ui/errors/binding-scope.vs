// `except err` binds a new name, visible only in its block.

package main

func parse() raises string -> int { 1 }

func main() {
    let err = 1
    try { parse()? } except err { println("{err}"); 0 }
    let shadowed: int = err
    try { parse()? } except caught { println("{caught}"); 0 }
    println("{caught}") //~ ERROR cannot find value `caught` in this scope
    try { let local = parse()? } except e { println("{e} {local}") } //~ ERROR cannot find value `local` in this scope
}
