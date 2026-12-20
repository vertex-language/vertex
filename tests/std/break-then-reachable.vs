// Code after a loop or block left by `break` is reachable, in the last
// expression of a body and around `try … except` too.

package main

func g(n: int) raises string -> int { if n > 2 { raise "big".toString() }; n }
func loopBreak() { loop { break } }
func loopBreakIf(n: int) { var i = 0; loop { i += 1; if i > n { break } } }
func loopRaises(n: int) raises string { var i = 0; loop { g(i)?; i += 1; if i > n { break } } }
func nested(n: int) { if n > 0 { loop { break } } else { while true { break } } }
func tryLoop(n: int) { try { loop { g(n)?; break } } except e { println("{e}") } }
func tryValue(n: int) -> int { let v = try { loop { break g(n)? } } except { -1 }; v }
func labelled(n: int) { 'a: { if n > 0 { break 'a }; println("not skipped") } }
func exceptLoop() { try { g(5)? } except { loop { break } } }
func innerBreak() raises string { for i in 0..5 { try { if i == 1 { break }; g(9)? } except { println("at {i}"); continue } } }
func loopThenLet() { loop { break }; let _x = 1 }
func labelThenLet(n: int) { 'l: { if n > 0 { break 'l }; return }; let _x = 1 }
func tryLoopOrReturn(n: int) { try { loop { g(n)?; break } } except { return }; println("after {n}") }
func breakWithRaised(n: int) raises string -> int { let v = try { loop { break g(n)? } } except e { raise e + "!" }; v * 10 }
func returnsFromBoth(n: int) -> int { try { return g(n)? } except { return -1 } }
func exceptReturns(n: int) -> int { let v: int = try { g(n)? } except { return -1 }; v + 100 }

func main() {
    loopBreak(); loopBreakIf(3); nested(1); nested(0); labelled(1); labelled(0); exceptLoop()
    println("{:?} {:?}", loopRaises(1), loopRaises(7))
    tryLoop(1); tryLoop(4)
    println("{} {} {:?}", tryValue(2), tryValue(3), innerBreak())
    labelThenLet(1)
    println("b")
    loopThenLet()
    println("a")
    tryLoopOrReturn(1)
    tryLoopOrReturn(5)
    println("{:?} {:?} {} {} {} {}", breakWithRaised(1), breakWithRaised(5), returnsFromBoth(1), returnsFromBoth(5), exceptReturns(1), exceptReturns(5))
}
