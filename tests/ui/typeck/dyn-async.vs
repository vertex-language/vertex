// An `async func` in a trait is callable through `dyn`: its future comes
// back boxed, and is `Send` only when the object is `dyn Trait + Send`.
// An async method with type parameters still keeps the trait off `dyn`.

package main

import { Future } from "future"

trait Source {
    async func next(&mut self) -> uint
}

trait Generic {
    async func get<T>(&self, t: T) -> uint
}

struct Count { n: uint }

implement Source for Count {
    async func next(&mut self) -> uint {
        self.n += 1
        self.n
    }
}

implement Generic for Count {
    async func get<T>(&self, t: T) -> uint { self.n }
}

func needsSend<F: Future + Send>(f: F) -> F { f }

async func sendable(s: &mut (dyn Source + Send)) -> uint {
    needsSend(s.next()).await
}

async func local(s: &mut dyn Source) -> uint {
    needsSend(s.next()).await //~ ERROR is not satisfied
}

async func main() {
    var c = Count { n: 0 }
    let s: &mut dyn Source = &mut c
    s.next().await
    let g: &dyn Generic = &c //~ ERROR the trait `Generic` is not dyn compatible
}
