package main

// Linked by `-C link-self-contained` in the CLI tests (macOS): a framework
// and a dylib from the SDK's stubs, a data import, thread-locals, and
// zero-initialised data bigger than a page.

import "thread"

@link(name = "CoreFoundation", kind = "framework")
unsafe extern "C" {
    func CFAbsoluteTimeGetCurrent() -> float64
}

@link(name = "objc", kind = "dylib")
unsafe extern "C" {
    func objc_getClass(name: *const uint8) -> *mut uint8
    @linkName("_NSConcreteGlobalBlock")
    static NS_CONCRETE_GLOBAL_BLOCK: uint8
}

@threadLocal
static var COUNT: uint = 0

// Zero-initialised, and bigger than a page: it must read as zeros.
static var ZEROS: [uint64; 8192] = [0; 8192]

func bump() -> uint {
    unsafe {
        COUNT = COUNT + 1
        COUNT
    }
}

func main() {
    let now = unsafe { CFAbsoluteTimeGetCurrent() }
    println("CoreFoundation clock running: {}", now > 0.0)
    let cls = unsafe { objc_getClass("NSObject\0".asPtr()) }
    println("NSObject class found: {}", !cls.isNull())
    let block = unsafe { &NS_CONCRETE_GLOBAL_BLOCK as *const uint8 }
    println("data import resolved: {}", !block.isNull())
    bump()
    bump()
    let other = thread.spawn(func() -> uint { bump() }).join().unwrap()
    println("thread-locals: main {} other {}", bump(), other)
    var sum: uint64 = 0
    var i = 0
    while i < 8192 {
        sum = sum + unsafe { ZEROS[i] }
        i = i + 1
    }
    println("zero-initialised static sums to {}", sum)
}
