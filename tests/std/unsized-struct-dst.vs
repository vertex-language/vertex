package main

import { Box } from "boxed"
import { transmute, sizeOfVal, alignOfVal } from "mem"
import { Str } from "str"

// Unsized DST wrapper struct (Rust's `#[repr(transparent)] struct RawValue { json: str }`).
struct Wrapper {
    text: Str
}

implement Wrapper {
    func fromStr<a>(s: &a string) -> &a Wrapper {
        unsafe { transmute<&a string, &a Wrapper>(s) }
    }

    func fromString(s: String) -> Box<Wrapper> {
        unsafe { transmute<Box<Str>, Box<Wrapper>>(s.intoBoxedStr()) }
    }

    func get(&self) -> &string { &self.text }
}

func main() {
    let w = Wrapper.fromStr("hello")
    println("{} {} {}", w.get(), sizeOfVal(w), alignOfVal(w))

    let b = Wrapper.fromString("world!".toString())
    println("{} {} {}", b.get(), sizeOfVal(&*b), alignOfVal(&*b))
}
