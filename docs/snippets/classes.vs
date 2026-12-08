package main

class Counter {
    var count: int32
}

func (c: Counter) add(n: int32) {
    c.count += n
}

func main() {
    let a = Counter { count: 0 }
    let b = a
    a.add(2)
    b.add(3)
    println("{}", a.count) // 5
}
