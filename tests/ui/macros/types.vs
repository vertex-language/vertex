// Type errors in a macro's output say which call it was.

macro length($x:expr) {{
    let n: uint = $x.len() //~ ERROR no method named `len` found
    n
}}

macro wrong() {{
    let s: int32 = "text" //~ ERROR mismatched types
    s
}}

func f() {
    let a = length(5)
    let b = wrong()
    let c = length("ok")
}
