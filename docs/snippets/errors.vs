package main

import { ParseIntError } from "num"

func parsePort(text: &string) raises ParseIntError -> uint16 {
    text.trim().parse<uint16>()?
}

func main() {
    try {
        let port = parsePort("8080")?
        println("listening on {port}")
    } except e {
        println("bad port: {e}")
    }
    let port = parsePort("eighty").unwrapOr(80)
    println("falling back to {port}")
}
