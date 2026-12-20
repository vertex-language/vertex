// A kernel can't return a `Result`: its `Err` would be lost.

package main

type Outcome = Result<(), int32>

func check(x: int32) raises int32 { if x < 0 { raise x } }

kernel func direct(out: &mut [int32]) -> Result<(), int32> { Ok(()) } //~ ERROR a `kernel func` can't return a `Result`

kernel func alias(out: &mut [int32]) -> Outcome { Ok(()) } //~ ERROR a `kernel func` can't return a `Result`

kernel func handles(out: &mut [int32]) {
    try { check(1)? } except { }
}
