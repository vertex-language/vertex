// A tuple struct's or variant's constructor is a function, and can be used as
// one: generic or not, from this module or the library.

struct Meters(f64);
struct Pair<A, B>(A, B);

enum Shape {
    Circle(Meters),
    Named(&'static str, i32),
    Empty,
}

fn apply<A, B, F: FnOnce(A) -> B>(x: A, f: F) -> B { f(x) }

fn describe(s: &Shape) {
    match s {
        Shape::Circle(r) => println!("circle {}", r.0),
        Shape::Named(name, n) => println!("{name} {n}"),
        Shape::Empty => println!("empty"),
    }
}

fn main() {
    let shape = apply(apply(3.0, Meters), Shape::Circle);
    describe(&shape);
    describe(&Shape::Empty);

    let named: fn(&'static str, i32) -> Shape = Shape::Named;
    describe(&named("square", 4));

    let pair: fn(i32, &'static str) -> Pair<i32, &'static str> = Pair;
    println!("{} {}", pair(1, "one").0, pair(1, "one").1);

    println!("{:?}", apply(1, Some));
}
