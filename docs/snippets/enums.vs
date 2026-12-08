package main

enum Shape {
    Circle { radius: float64 }
    Rect { width: float64; height: float64 }
}

func area(shape: &Shape) -> float64 {
    match *shape {
        Shape.Circle { radius } => 3.14159 * radius * radius
        Shape.Rect { width, height } => width * height
    }
}

func main() {
    let shapes = vec[Shape.Circle { radius: 1.0 }, Shape.Rect { width: 3.0, height: 4.0 }]
    for s in &shapes {
        println("{:.2}", area(s))
    }
}
