package math

public func double(x: int32) -> int32 { x * 2 }

@test
func doublesNegatives() {
    assertEq(double(-4), -8)
}
