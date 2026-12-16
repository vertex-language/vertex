//@ run-pass
// An operator's literal can fit several implementations. It gets its usual
// type, `int32` or `float64`, unless something else decides.

package main

struct Value { n: int64 }

implement PartialEq<int32> for Value {
    func eq(&self, other: &int32) -> bool { self.n == *other as int64 }
}

implement PartialEq<uint8> for Value {
    func eq(&self, other: &uint8) -> bool {
        println("uint8")
        self.n == *other as int64
    }
}

implement PartialEq<float64> for Value {
    func eq(&self, other: &float64) -> bool { self.n as float64 == *other }
}

implement PartialEq<float32> for Value {
    func eq(&self, other: &float32) -> bool {
        println("float32")
        self.n as float32 == *other
    }
}

implement Mul<int32> for Value {
    type Output = int32
    func mul(self, by: int32) -> int32 { self.n as int32 * by }
}

implement Mul<uint8> for Value {
    type Output = uint8
    func mul(self, by: uint8) -> uint8 { self.n as uint8 * by }
}

func main() {
    let v = Value { n: 7 }
    println("{} {} {}", v == 7, v != 7, v == 7.5)
    println("{}", v == (7 as uint8))
    let n = 7
    println("{}", v == n)
    let u: uint8 = n
    println("{u} {}", v * 2)
}
