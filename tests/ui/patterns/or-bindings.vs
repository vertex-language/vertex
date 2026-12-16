//@ run-pass
// Each alternative of an or-pattern binds the same variables.

package main

enum T { A(int32); B(int32); C { n: int32; m: int32 }; D { n: int32 } }

func one(t: T) -> int32 {
    match t {
        T.A(s) | T.B(s) => s
        T.C { n, m: _ } | T.D { n } => n * 10
    }
}

func guarded(t: Option<(T, int32)>) -> int32 {
    match t {
        Option.Some((T.A(s) | T.B(s), r)) if s > 1 => s + r
        _ => 0
    }
}

func byRef(t: &T) -> &int32 {
    match t {
        T.A(s) | T.B(s) | T.D { n: s } => s
        T.C { n: _, m } => m
    }
}

func swapped(p: (int32, int32)) -> int32 {
    let ((0, x) | (x, _)) = p
    x
}

func main() {
    println("{} {} {} {}", one(T.A(1)), one(T.B(2)), one(T.C { n: 3, m: 0 }), one(T.D { n: 4 }))
    println("{} {}", guarded(Option.Some((T.B(2), 3))), guarded(Option.Some((T.A(1), 3))))
    println("{} {} {}", byRef(&T.B(5)), byRef(&T.D { n: 6 }), byRef(&T.C { n: 0, m: 7 }))
    println("{} {}", swapped((0, 8)), swapped((9, 1)))
}
