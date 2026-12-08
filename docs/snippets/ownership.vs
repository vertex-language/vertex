package main

func shout(text: &mut string) {
    text.pushStr("!")
}

func longest<a>(x: &a string, y: &a string) -> &a string {
    if x.len() >= y.len() { x } else { y }
}

func consume(text: string) {
    println("consumed {text}")
}

func main() {
    var greeting = "hello".toString()
    shout(&mut greeting)
    println("{}", longest(&greeting, "hi"))
    consume(greeting)
    // greeting was moved: using it here is a compile error
}
