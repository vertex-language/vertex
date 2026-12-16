//@ run-pass
// A method that takes `self`, implemented for `&mut T`, borrows the receiver
// again instead of moving it.

package main

struct Counter { n: int32 }

trait Bump {
    func bump(self) -> int32
}

implement<a> Bump for &a mut Counter {
    func bump(self) -> int32 {
        self.n += 1
        self.n
    }
}

trait Twice {
    func twice(self) -> int32
}

implement<a> Twice for &a mut Counter {
    func twice(self) -> int32 {
        let first = self.bump()
        first + self.bump()
    }
}

// What comes back can still live as long as the receiver did.
trait Field<a> {
    func field(self) -> &a mut int32
}

implement<a> Field<a> for &a mut Counter {
    func field(self) -> &a mut int32 { &mut self.n }
}

func get<a>(c: &a mut Counter) -> &a mut int32 { c.field() }

func main() {
    var c = Counter { n: 0 }
    let r = &mut c
    let twice = r.twice()
    *get(r) += 10
    println("{twice} {}", r.n)
}
