package main

func parsePort(text: &string) -> (uint16, error) {
    text.trim().parse<uint16>()?
}

func main() {
    let (port, err) = parsePort("8080")
    if err != nil {
        println("bad port: {err}")
        return
    }
    println("listening on {port}")
    let port = parsePort("eighty").unwrapOr(80)
    println("falling back to {port}")
}
