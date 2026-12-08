package main

import { ParseIntError } from "num"

func parsePort(text: &string) -> Result<uint16, ParseIntError> {
    let port = text.trim().parse<uint16>()?
    Ok(port)
}

func main() {
    match parsePort("8080") {
        Ok(port) => println("listening on {port}")
        Err(e) => println("bad port: {e}")
    }
    let port = parsePort("eighty").unwrapOr(80)
    println("falling back to {port}")
}
