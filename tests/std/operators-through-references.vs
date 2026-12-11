// Arithmetic, bit and unary operators read a number through references,
// on either side: `p * 2` with `p: &int32`, `total += x` with `x: &int32`.
package main

func main() {
    let xs = vec[1, 2, 3]
    let doubled: Vec<int32> = xs.iter().map(func(p) { p * 2 }).collect()
    println("{:?}", doubled)
    let a = 7
    let b = &a
    let c = &&a
    println("{} {} {} {}", b + 1, 1 + b, b * c, c - b)
    var total = 0
    for x in xs.iter() {
        total += x
    }
    println("{}", total)
    let f = 2.5
    let g = &f
    println("{}", g * 2.0)
    let flags = true
    println("{} {}", &flags & true, &5u8 << 1)
    let sum: int32 = xs.iter().fold(0, func(acc, x) { acc + x })
    println("{}", sum)
    unary()
}

func unary() {
    let n = 5
    let m = &n
    let t = &true
    println("{} {} {}", -m, !m, !t)
}
