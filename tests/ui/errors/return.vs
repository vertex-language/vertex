// What a function that returns an `error` can return.

package main

import "io"

func one() -> (int, error) { 1 }
func none() -> error { }

func errorAlone() -> (int, error) { return error("no") } //~ ERROR mismatched types
func passesOn() -> error { return none()? } //~ ERROR `return` with a value fails here
func notAnError() -> (int, error) { return (nil, 1) } //~ ERROR can't be converted to `error`
func wrongError() -> (int, error<io.Error>) { return (nil, error("no")) } //~ ERROR can't be converted to `std.io.Error`

func forwards() -> (int, error) { one() } //~ ERROR mismatched types
func returnsForward() -> (int, error) { return one() } //~ ERROR mismatched types
func endsInOk() -> (int, error) { Ok(1) } //~ ERROR mismatched types
func returnsErr() -> (int, error) { return Err(error("no")) } //~ ERROR mismatched types
func wrongType() -> (int, error) { "one" } //~ ERROR mismatched types
func noValue() -> (int, error) { } //~ ERROR mismatched types
func bareReturn() -> (int, error) { return } //~ ERROR mismatched types

func questionOutside() { one()? } //~ ERROR an error can't be passed up from a function that returns `()`
func questionInOption() -> Option<int> { Some(one()?) } //~ ERROR an error can't be passed up from a function that returns an `Option`
func optionInResult(v: Option<int>) -> (int, error) { v? } //~ ERROR `?` can't be used on an `Option`

// A function that returns a `Result` doesn't wrap.
func result() -> Result<int, string> { 1 } //~ ERROR mismatched types
