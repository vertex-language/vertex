package main

enum T { A(int32); B(bool) }

func main() {
    match T.A(1) {
        T.A(s) | T.B(s) => println("{s}") //~ ERROR mismatched types
    }
}
