// An `async func`'s state can be kept in a niche of an argument, here the tag of an `Option`.
// Every argument must be read before the state is set to "running".
package main

@derive(Clone, Copy, Debug)
struct Size { w: float64; h: float64 }

@derive(Debug)
struct Options {
    title: string
    size: Size
    min: Option<Size>
    max: Option<Size>
}

func options() -> Options {
    Options { title: "a".toString(), size: Size { w: 8.0, h: 6.0 }, min: None, max: None }
}

func show(o: Options) -> (int, error) {
    if o.title.isEmpty() { return (nil, error("no title")) }
    println("{} {:?} {:?} {:?}", o.title, o.size, o.min, o.max)
    1
}

async func tick() -> int { 1 }

// `?` adds drop flags, which are set before the arguments are read.
async func tail(o: Options) -> (int, error) { show(o)? }

async func two(a: Options, b: Options) -> (int, error) { show(b)? + show(a)? }

async func late(o: Options, n: int) -> (int, error) {
    if n == 0 { return (nil, error("zero")) }
    let m = tick().await
    m + show(o)?
}

async func branch(o: Options, n: int) -> (int, error) {
    if n > 0 { println("n is {n}") }
    show(o)?
}

async func unused(_o: Options, n: int) -> (int, error) {
    if n == 0 { return (nil, error("zero")) }
    n
}

async func main() -> error {
    println("{}", tail(options()).await?)
    println("{}", two(options(), options()).await?)
    println("{}", late(options(), 1).await?)
    println("{}", branch(options(), 2).await?)
    println("{}", unused(options(), 3).await?)
    let (_, err) = late(options(), 0).await
    if err != nil { println("late: {err}") }
}
