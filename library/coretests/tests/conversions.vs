// The conversions that Rust's `alloc` gives its own types.

package coretests_tests

import { Arc } from "sync"
import { Cow } from "borrow"
import { Rc } from "rc"
import { Str } from "str"

@test
func strings() {
    assertEq(string.from("abc"), "abc")
    assertEq(string.from('é'), "é")
    let s: string = "abc".into()
    assertEq(s, "abc")
    let parsed: string = "abc".parse().unwrap()
    assertEq(parsed, "abc")
    let borrowed: Cow<Str> = "abc".into()
    assertEq(string.from(borrowed), "abc")
    let owned: Cow<Str> = string.from("abc").into()
    assertEq(&*owned, "abc")
    let bytes: Vec<uint8> = "ab".into()
    assertEq(bytes, [97, 98])
    assertEq(Vec.from(string.from("ab")), [97, 98])
}

@test
func vecsAndPointers() {
    let slice: &[int32] = &[1, 2]
    assertEq(Vec.from(slice), [1, 2])
    assertEq(Vec.from([1, 2, 3]), [1, 2, 3])
    let names: Vec<string> = Vec.from([string.from("a"), string.from("b")])
    assertEq(names.len(), 2)
    let b: Box<int32> = 5.into()
    assertEq(*b, 5)
    assertEq(*Rc.from(6), 6)
    assertEq(*Arc.from(7), 7)
}
