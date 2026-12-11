// An owned `string` coerces to a string slice where one is wanted: borrowed
// directly, from a `Vec` element, or as a `for` loop's item. A method on an
// indexed slice borrows it (`name[0..n].toString()`).
package main

func takes(s: &string) -> uint {
    s.len()
}

func main() {
    let name = String.from("vertex-language")
    let n = 6
    let head = name[0..n].toString()
    println("{}", head)
    println("{}", takes(&name))
    let names: Vec<String> = vec[String.from("a"), String.from("bc")]
    println("{}", takes(&names[1]))
    for s in names.iter() {
        println("{}", takes(s))
    }
}
