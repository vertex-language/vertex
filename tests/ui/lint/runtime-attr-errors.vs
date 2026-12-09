// `@runtime(threads = N)` requires `async func main` and `N >= 1`.

package main

@runtime(threads = 1) //~ ERROR only valid on `async func main`
func notMain() {}

@runtime(threads = 0) //~ ERROR must be at least 1
async func main() {}
