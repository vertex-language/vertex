package main

import { HashMap } from "collections"

func main() {
    let text = "the cat and the dog and the bird"
    var counts = HashMap.new()
    for word in text.split(" ") {
        *counts.entry(word).orInsert(0) += 1
    }

    var repeated: Vec<&string> = counts.iter()
        .filter(func(e) { *e.1 > 1 })
        .map(func(e) { *e.0 })
        .collect()
    repeated.sort()
    println("{:?}", repeated) // ["and", "the"]
}
