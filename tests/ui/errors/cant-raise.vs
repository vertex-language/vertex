//@ check-pass
// An `except` that can't run is warned about.

package main

func f() raises string -> int { 1 }

func nothingRaises() -> int {
    try { 1 } except { 2 } //~ WARN this `except` can't run
}

func errIsNever() -> int {
    try { 1 } except err { err } //~ WARN this `except` can't run
}

func errHasTheClauseType() -> string {
    try raises string { "a".toString() } except err { err } //~ WARN this `except` can't run
}

func onlyInLiteral() {
    try { let g = func() raises string { f()? } } except { } //~ WARN this `except` can't run
}

func onlyInInnerTry() -> int {
    try { try { f()? } except { 2 } } except { 3 } //~ WARN this `except` can't run
}

func innerExceptRaises() -> int {
    try { try { f()? } except e { raise e } } except { 3 }
}
