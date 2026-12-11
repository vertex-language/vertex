package main

// The in-process linker writes `__unwind_info` (and `__eh_frame` for frames
// a compact encoding can't describe), so the system unwinder walks every
// frame: `walk`, 21 of `deep` (whose values live in callee-saved
// registers), and on through `main`. Without it, it walks none.

unsafe extern "C" {
    func _Unwind_Backtrace(trace: extern "C" func(*mut (), *mut ()) -> c_int, arg: *mut ()) -> c_int
}

extern "C" func countFrame(ctx: *mut (), arg: *mut ()) -> c_int {
    unsafe { *(arg as *mut int32) += 1 }
    0
}

func walk() -> int32 {
    var frames: int32 = 0
    let trace: extern "C" func(*mut (), *mut ()) -> c_int = countFrame
    let _ = unsafe { _Unwind_Backtrace(trace, &mut frames as *mut int32 as *mut ()) }
    frames
}

func deep(n: int32, acc: int64) -> int64 {
    if n == 0 {
        let frames = walk()
        if frames >= 23 {
            println("walked past every frame")
        } else {
            println("walked only {frames} frames")
        }
        return acc
    }
    let below = deep(n - 1, acc * 3 + n as int64)
    below + acc + n as int64
}

func main() {
    println("{}", deep(20, 1))
}
