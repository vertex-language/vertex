// `Arc<T>` and `Rc<T>` unsize like `Box<T>`: to `dyn Trait` (calls go
// through the vtable, the value's own drop runs once, a value aligned past
// the count still lines up) and from `[T; N]` to `[T]`.
package main

import { Arc } from "sync"
import { Rc } from "rc"
import "thread"

trait Shape {
    func area(&self) -> int64
    func name(&self) -> string
}

struct Square {
    side: int64
}

implement Shape for Square {
    func area(&self) -> int64 { self.side * self.side }
    func name(&self) -> string { "square".toString() }
}

struct Loud {
    label: string
}

implement Shape for Loud {
    func area(&self) -> int64 { 0 }
    func name(&self) -> string { self.label.clone() }
}

implement Drop for Loud {
    func drop(&mut self) {
        println("dropped {}", self.label)
    }
}

/// Aligned to 16 bytes, so its field in `ArcInner` sits at 16, not 8.
struct Wide {
    big: uint128
}

implement Shape for Wide {
    func area(&self) -> int64 { self.big as int64 }
    func name(&self) -> string { "wide".toString() }
}

func total(shapes: &[Arc<dyn Shape>]) -> int64 {
    var sum: int64 = 0
    for s in shapes {
        sum += s.area()
    }
    sum
}

func main() {
    let a: Arc<dyn Shape> = Arc.new(Square { side: 3 })
    let b = a.clone()
    println("{} {} {}", a.name(), b.area(), Arc.strongCount(&a))
    drop(b)
    println("count {}", Arc.strongCount(&a))

    let loud: Arc<dyn Shape + Send + Sync> = Arc.new(Loud { label: "loud".toString() })
    let loud2 = loud.clone()
    drop(loud)
    println("still {}", loud2.name())
    drop(loud2)

    let w: Arc<dyn Shape> = Arc.new(Wide { big: 77 })
    println("{} {}", w.name(), w.area())

    var shapes: Vec<Arc<dyn Shape>> = Vec.new()
    shapes.push(a.clone())
    shapes.push(w.clone())
    shapes.push(Arc.new(Square { side: 2 }))
    println("total {}", total(shapes.asSlice()))

    let r: Rc<dyn Shape> = Rc.new(Loud { label: "rc".toString() })
    let r2 = r.clone()
    println("{} {}", r.name(), Rc.strongCount(&r2))
    drop(r)
    drop(r2)

    let nums: Arc<[int64]> = Arc.new([1, 2, 3, 4])
    let nums2 = nums.clone()
    println("len {} sum {} last {}", nums2.len(), nums.iter().sum<int64>(), nums[3])

    let wide_addr = Arc.asPtr(&w) as *const uint8 as uint
    println("wide aligned {}", wide_addr % 16 == 0)

    let shared: Arc<dyn Shape + Send + Sync> = Arc.new(Square { side: 5 })
    let plain: Arc<dyn Shape> = shared.clone()
    let moved = shared.clone()
    let h = thread.spawn(func() -> int64 { moved.area() })
    println("thread {} plain {} count {}", h.join().unwrap(), plain.area(), Arc.strongCount(&shared))
    println("done")
}
