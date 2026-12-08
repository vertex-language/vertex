package main

import geo, { Rect } from "./geometry"

func main() {
    let r = Rect { width: 3.0, height: 4.0 }
    println("{}", geo.area(&r)) // 12
}
