//@ run-pass
// `Self.Assoc` in a trait implementation names the associated type it gives.

package main

trait Make {
    type Output
    func make(self) -> Self.Output
}

struct Wrap<T> { value: T }

implement<T> Make for Wrap<T> {
    type Output = (T, int32)
    func make(self) -> Self.Output {
        let out: Self.Output = (self.value, 7)
        out
    }
}

implement Make for int32 {
    type Output = Wrap<int32>
    func make(self) -> Self.Output { Wrap { value: self + 1 } }
}

func main() {
    let (a, b) = Wrap { value: "a" }.make()
    println("{a} {b} {}", (1 as int32).make().value)
}
