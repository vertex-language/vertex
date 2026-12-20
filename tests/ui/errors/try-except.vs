// The types and targets of `try … except`, `?` and `raise`.

package main

import { ParseIntError } from "num"
import "io"

@derive(Debug)
enum AppError { Io(io.Error); Parse(ParseIntError) }
implement From<io.Error> for AppError { func from(e: io.Error) -> AppError { AppError.Io(e) } }

func parse() raises ParseIntError -> int { 1 }
func read() raises io.Error -> string { "".toString() }

func differentErrors() {
    try {
        read()?
        parse()? //~ ERROR the errors in a `try` have different types
    } except err { println("{err:?}") }
}

func differentRaise() {
    try {
        read()?
        raise "no" //~ ERROR the errors in a `try` have different types
    } except err { println("{err:?}") }
}

func noFrom() {
    try raises AppError {
        read()?
        parse()? //~ ERROR the trait bound `AppError: core.convert.From<core.num.ParseIntError>` is not satisfied
    } except err { println("{err:?}") }
}

func blocksDisagree() -> int {
    try { parse()? } except { "zero" } //~ ERROR `try` and `except` have incompatible types
}

func optionInTry(v: Option<int>) {
    let n = try { v? } except { 0 } //~ ERROR `?` can't be used on an `Option` in a `try`
}

func optionInRaises(v: Option<int>) raises string -> int {
    v? //~ ERROR `?` can't be used on an `Option` in a function that returns a `Result`
}

func resultInOption() -> Option<int> {
    Some(parse()?) //~ ERROR an error can't be passed up from a function that returns an `Option`
}

func raiseOutside() {
    raise "no" //~ ERROR an error can't be passed up from a function that returns `()`
}

// An `except` block's errors go to whatever is around the whole `try`.
func raiseInExcept() {
    try { parse()? } except e { raise e } //~ ERROR an error can't be passed up from a function that returns `()`
}

// A literal's `?` leaves the literal, not the `try`.
func literalInTry() {
    try {
        let f = func(n: int) -> int { parse()? } //~ ERROR an error can't be passed up from a function that returns `int`
        parse()?
    } except { 0 }
}

func wrongRaise() raises AppError {
    raise "no" //~ ERROR this error, a `&string`, can't be converted to `AppError`
}
