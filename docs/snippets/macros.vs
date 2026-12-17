package main

macro sum {
    () => { 0 }
    ($first:expr $(, $rest:expr)* $(,)?) => { $first + sum($($rest),*) }
}

macro newType($name:ident, $t:ty) {
    @derive(Debug, Clone, PartialEq)
    public struct $name($t)
}

newType(Meters, float64)

func main() {
    let total = sum(10, 20, 30, 40)
    let dist = Meters(42.5)
    println("total = {total}, dist = {dist:?}") // total = 100, dist = Meters(42.5)
}
