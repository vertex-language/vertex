//@ add-core-stubs
// The built-ins that expand to expressions check their arguments.

package main

func main() {
    compileError("unsupported target") //~ ERROR unsupported target
    let s = includeStr("no-such-file.txt") //~ ERROR couldn't read
    let b = includeBytes(42) //~ ERROR argument must be a string literal
    let dbg = 1 //~ ERROR `dbg` is a built-in name and can't be declared
}
