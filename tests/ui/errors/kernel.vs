// A kernel can't return an error: it would be lost.

package main

type Outcome = Result<(), int32>

func check(x: int32) -> error<int32> { if x < 0 { return x } }

kernel func result(out: &mut [int32]) -> Result<(), int32> { Ok(()) } //~ ERROR a `kernel func` can't return a `Result`

kernel func alias(out: &mut [int32]) -> Outcome { Ok(()) } //~ ERROR a `kernel func` can't return a `Result`

kernel func handles(out: &mut [int32]) {
    let err = check(1)
    if err != nil { }
}
