package main

import "fs"
import "io"

func main() -> io.Result<()> {
    fs.writeTextBlocking("notes.txt", "buy milk\ncall mom\nship it\n")?
    let text = fs.readTextBlocking("notes.txt")?
    for (i, line) in text.lines().enumerate() {
        println("{}. {line}", i + 1)
    }
    Ok(())
}
