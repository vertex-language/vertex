// Which `nil`s a failed `return` has.

package main

func withNil() -> (int, error) { return (1, nil) } //~ ERROR a function succeeds with just its value
func nilAlone() -> error { return nil } //~ ERROR a function that returns only an `error` succeeds with `return`
func nilForNothing() -> error { return (nil, error("no")) } //~ ERROR this function fails with `return err`
func tooFewNils() -> (int, int, error) { return (nil, error("no")) } //~ ERROR this function fails with `return (nil, nil, err)`
func tooManyNils() -> (int, error) { return (nil, nil, error("no")) } //~ ERROR this function fails with `return (nil, err)`
func oneMissing() -> (int, int, error) { return (nil, 1, error("no")) } //~ ERROR this function fails with `return (nil, nil, err)`
func cantFail() -> int { return (nil, error("no")) } //~ ERROR this function can't fail

// Inside a literal or an `async` block, `return` leaves that.
func literal() -> (int, error) {
    let f = func() -> int { return (nil, error("no")) } //~ ERROR this function can't fail
    f()
}
