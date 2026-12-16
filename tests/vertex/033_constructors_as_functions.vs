// A tuple struct's or variant's constructor is a function, and can be used as
// one: generic or not, from this module or the library.

package main

struct Meters(float64)
struct Pair<A, B>(A, B)

enum Shape {
    Circle(Meters)
    Named(&static string, int32)
    Empty
}

func apply<A, B, F: FnOnce(A) -> B>(x: A, f: F) -> B { f(x) }

func describe(s: &Shape) {
    match s {
        Shape.Circle(r) => println("circle {}", r.0)
        Shape.Named(name, n) => println("{name} {n}")
        Shape.Empty => println("empty")
    }
}

func main() {
    let shape = apply(apply(3.0, Meters), Shape.Circle)
    describe(&shape)
    describe(&Shape.Empty)

    let named: func(&static string, int32) -> Shape = Shape.Named
    describe(&named("square", 4))

    let pair: func(int32, &static string) -> Pair<int32, &static string> = Pair
    println("{} {}", pair(1, "one").0, pair(1, "one").1)

    println("{:?}", apply(1, Option.Some))
}
