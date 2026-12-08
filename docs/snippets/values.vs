package main

func main() {
    let pi: float64 = 3.14159
    let name: string = "Vertex".toString()
    let greeting: &string = "hello"
    let point = (3, 4)
    let grid = [[1, 2], [3, 4]]

    var count = 0
    count += 1

    let whole = pi as int64
    println("{greeting}, {name}! {} {} {count} {whole}", point.1, grid[1][0])
}
