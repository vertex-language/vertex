package main

import { Display } from "fmt"

// `str` implements `Display` and `Debug` itself, and references to any
// type that does, sized or not, do too: so `Cow<str>` prints, and a
// generic `T: ?Sized + Display` accepts `str`.
func show<T: ?Sized + Display>(x: &T) {
    println("{}", x)
}

func main() {
    show("literal")
    let owned = String.from("owned")
    show(&owned)
    let bytes = vec[104u8, 105u8]
    println("{}", String.fromUtf8Lossy(&bytes))
    println("{:?}", String.fromUtf8Lossy(&bytes))
    let r: &&string = &"twice"
    println("{} {:?}", r, r)
}
