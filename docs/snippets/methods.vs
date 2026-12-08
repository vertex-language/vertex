package main

struct Point {
    x: int32
    y: int32
}

implement Point {
    func new(x: int32, y: int32) -> Point { Point { x, y } }
}

func (p: &Point) distance() -> int32 {
    p.x.abs() + p.y.abs()
}

func (p: &mut Point) scale(by: int32) {
    p.x *= by
    p.y *= by
}

func main() {
    var p = Point.new(3, -4)
    p.scale(2)
    println("{}", p.distance()) // 14
}
