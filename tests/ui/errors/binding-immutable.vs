// The name `except` binds is immutable.

package main

func parse() raises string -> int { 1 }

func main() {
    let n = try { parse()? } except err {
        err = "other".toString() //~ ERROR cannot assign twice to immutable variable `err`
        0
    }
}
