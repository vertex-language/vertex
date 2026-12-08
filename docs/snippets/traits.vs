package main

trait Shape {
    func area(&self) -> float64
}

struct Square { side: float64 }
struct Circle { radius: float64 }

implement Shape for Square {
    func area(&self) -> float64 { self.side * self.side }
}

implement Shape for Circle {
    func area(&self) -> float64 { 3.14 * self.radius * self.radius }
}

func biggest<T: Shape>(a: T, b: T) -> T {
    if a.area() >= b.area() { a } else { b }
}

func main() {
    var shapes: Vec<Box<dyn Shape>> = Vec.new()
    shapes.push(Box.new(biggest(Square { side: 2.0 }, Square { side: 3.0 })))
    shapes.push(Box.new(Circle { radius: 1.0 }))
    let total: float64 = shapes.iter().map(func(s) { s.area() }).sum()
    println("{total}") // 12.14
}
