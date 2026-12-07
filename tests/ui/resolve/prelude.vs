//@ check-pass
// The prelude: `Option`, `Some`, `None`, `Result`, `Ok`, `Err` and the
// common traits and functions need no import, as in Rust. An import can
// also name a public enum's variants (`"cmp/Ordering"`).

package main

import { Less, Greater } from "cmp/Ordering"

struct Meters { n: int64 }

implement Clone for Meters {
    func clone(&self) -> Meters { Meters { n: self.n } }
}

func half(n: int64) -> Option<int64> {
    if n % 2 == 0 { Some(n / 2) } else { None }
}

func parse(n: int64) -> Result<int64, bool> {
    match half(n) {
        Some(h) => Ok(h)
        None => Err(false)
    }
}

func sign(n: int64) -> int64 {
    match n.cmp(&0) {
        Less => -1
        Greater => 1
        _ => 0
    }
}

func main() {
    let m = Meters { n: 3 }
    let copy = m.clone()
    drop(m)
    let _ = (copy.n, parse(4), sign(-2), sizeOf<int64>())
}
