// Code after a loop or block left by `break` is reachable, in the last
// expression of a body and around `if err != nil` too.

package main

func g(n: int) -> (int, error<string>) { if n > 2 { return (nil, "big".toString()) }; n }
func loopBreak() { loop { break } }
func loopBreakIf(n: int) { var i = 0; loop { i += 1; if i > n { break } } }
func loopRaises(n: int) -> error<string> { var i = 0; loop { g(i)?; i += 1; if i > n { break } } }
func nested(n: int) { if n > 0 { loop { break } } else { while true { break } } }
func checkLoop(n: int) { loop { let (_v, err) = g(n); if err != nil { println("{err}"); break }; break } }
func checkValue(n: int) -> int { let v = loop { let (v, err) = g(n); if err != nil { break -1 }; break v }; v }
func labelled(n: int) { 'a: { if n > 0 { break 'a }; println("not skipped") } }
func failedLoop() { let (_v, err) = g(5); if err != nil { loop { break } } }
func innerBreak() -> error<string> { for i in 0..5 { if i == 1 { break }; let (_v, err) = g(9); if err != nil { println("at {i}"); continue } } }
func loopThenLet() { loop { break }; let _x = 1 }
func labelThenLet(n: int) { 'l: { if n > 0 { break 'l }; return }; let _x = 1 }
func checkOrReturn(n: int) { loop { let (_v, err) = g(n); if err != nil { return }; break }; println("after {n}") }
func breakWithFailed(n: int) -> (int, error<string>) { let v = loop { let (v, err) = g(n); if err != nil { return (nil, err + "!") }; break v }; v * 10 }
func returnsFromBoth(n: int) -> int { let (v, err) = g(n); if err != nil { return -1 } else { return v } }
func lastIsCheck(n: int) -> int { let (v, err) = g(n); if err != nil { -1 } else { v + 100 } }

func main() {
    loopBreak(); loopBreakIf(3); nested(1); nested(0); labelled(1); labelled(0); failedLoop()
    println("{:?} {:?}", loopRaises(1), loopRaises(7))
    checkLoop(1); checkLoop(4)
    println("{} {} {:?}", checkValue(2), checkValue(3), innerBreak())
    labelThenLet(1)
    println("b")
    loopThenLet()
    println("a")
    checkOrReturn(1)
    checkOrReturn(5)
    println("{:?} {:?} {} {} {} {}", breakWithFailed(1), breakWithFailed(5), returnsFromBoth(1), returnsFromBoth(5), lastIsCheck(1), lastIsCheck(5))
}
