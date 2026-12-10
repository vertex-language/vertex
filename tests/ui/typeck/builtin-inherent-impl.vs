// Only the standard library modules can define methods for a built-in type.

package main

implement int32 { //~ ERROR cannot define inherent methods for `int32`
    func double(self) -> int32 { self * 2 }
}

implement<a> &a string { //~ ERROR cannot define inherent methods for `&a string`
    func shout(self) {}
}

func main() {}
