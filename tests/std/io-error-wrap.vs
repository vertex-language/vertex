// `io.Error.wrap` keeps another error inside an I/O error: it prints as
// that error, and `getRef`, downcasting and `intoInner` get it back. A clone
// keeps the kind and message only.
package main

import { Error, ErrorKind } from "io"
import { Error as StdError } from "error"
import { Display, Formatter, Error as FmtError } from "fmt"

@derive(Debug)
struct Alert {
    code: uint8
}

implement Display for Alert {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("handshake failure")?
    }
}

implement StdError for Alert {}

func main() {
    let e = Error.wrap(ErrorKind.InvalidData, Alert { code: 40 })
    println("{}", e)
    println("{:?}", e)
    println("{:?}", e.kind())
    match e.getRef().andThen(func(inner) { inner.downcastRef<Alert>() }) {
        Some(a) => println("alert {}", a.code)
        None => println("no alert")
    }
    let copy = e.clone()
    println("{} {}", copy, copy.getRef().isSome())
    let plain = Error.other("plain")
    println("{}", plain.getRef().isNone())
    let inner = e.intoInner().unwrap()
    println("{}", inner)
}
