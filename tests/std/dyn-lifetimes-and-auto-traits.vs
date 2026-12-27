// A `dyn` type's default lifetime isn't an input lifetime for elision, so
// `func f(e: &dyn Error) -> &dyn Error` needs none written. A trait object
// coerces to the same one without its auto traits (`Send`, `Sync`).
package main

import { Error } from "error"
import { Display, Formatter, Error as FmtError } from "fmt"

@derive(Debug)
struct Bad {
    code: int32
}

implement Display for Bad {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("bad")?
    }
}

implement Error for Bad {}

func same(e: &dyn Error) -> &dyn Error {
    e
}

func view(b: &Box<dyn Error + Send + Sync>) -> &dyn Error {
    &**b
}

func main() {
    let b: Box<dyn Error + Send + Sync> = Box.new(Bad { code: 7 })
    let e = same(view(&b))
    println("{} {:?}", e, e)
    let plain: Box<dyn Error> = b
    println("{}", plain.downcastRef<Bad>().map(func(x) { x.code }).unwrapOr(0))
}
