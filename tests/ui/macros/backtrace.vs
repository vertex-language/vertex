// An error in code a macro made points where it went wrong, with the macro
// calls it came through, as rustc does.

macro inner {
    (@x $a:tt) => { inner() } //~ ERROR unexpected end of the arguments of macro `inner`
}

macro outer {
    ($($t:tt)+) => { inner(@x $($t)+) }
}

func main() {
    let a = outer(1)
}
