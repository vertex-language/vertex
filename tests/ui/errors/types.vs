// Where `error` can be written.

package main

import "io"

func first() -> (error, int) { 1 } //~ ERROR `error` goes last
func middle() -> (int, error, int) { 1 } //~ ERROR `error` goes last
func twice() -> (int, error, error) { 1 } //~ ERROR `error` goes last
func inType(v: Vec<(error, int)>) { } //~ ERROR `error` goes last
func parameter(e: error<io.Error>) { } //~ ERROR `error<…>` isn't the type of a value
kernel func failing(out: &mut [int32]) -> error { } //~ ERROR a `kernel func` can't return an `error`
