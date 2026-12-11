// A function literal is `Send` or `Sync` only if what it captures is: one
// capturing an `Rc`, or an `Arc<dyn Trait>` without `+ Send + Sync`, can't
// go to another thread. `Arc<dyn Trait + Send + Sync>` can.

package main

import { Arc } from "sync"
import { Rc } from "rc"
import "thread"

trait Shape {
    func area(&self) -> int64
}

struct Square {}

implement Shape for Square {
    func area(&self) -> int64 { 1 }
}

func needSend<T: Send>(t: T) {}

func main() {
    let r = Rc.new(2)
    needSend(func() -> int64 { *r }) //~ ERROR `alloc.rc.Rc<int64>: core.marker.Sync` is not satisfied

    let shared: Arc<dyn Shape> = Arc.new(Square {})
    let h = thread.spawn(func() -> int64 { shared.area() }) //~ ERROR `dyn Shape: core.marker.Send` is not satisfied
    //~| ERROR `dyn Shape: core.marker.Sync` is not satisfied
    let _ = h.join()

    let ok: Arc<dyn Shape + Send + Sync> = Arc.new(Square {})
    let h2 = thread.spawn(func() -> int64 { ok.area() })
    let _ = h2.join()
}
