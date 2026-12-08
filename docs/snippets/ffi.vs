package main

unsafe extern "C" {
    safe func abs(x: c_int) -> c_int
    func strlen(s: *const c_char) -> uint
}

func main() {
    println("{}", abs(-42)) // 42

    let name = b"vertex\0"
    let len = unsafe { strlen(name.asPtr() as *const c_char) }
    println("{len}") // 6
}
