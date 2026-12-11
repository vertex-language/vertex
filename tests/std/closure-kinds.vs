package main

import "iter"

// A literal that only changes or copies what it captures is `FnMut`, so it
// can be called repeatedly: by `iter.fromFn`, here. Copying covers integer
// literals whose type isn't chosen yet and `@derive(Copy)` structs.
@derive(Clone, Copy)
struct Point {
    x: int32
    y: int32
}

func main() {
    var count = 0
    let xs: Vec<int32> = iter.fromFn(func() {
        count += 1
        if count <= 3 { Some(count) } else { None }
    }).collect()
    println("{:?}", xs)

    let p = Point { x: 1, y: 2 }
    var steps = 0
    let walk: Vec<int32> = iter.fromFn(func() {
        steps += 1
        let q = p
        if steps <= 2 { Some(q.x + q.y + steps) } else { None }
    }).collect()
    println("{:?}", walk)
}
