package geometry

public struct Rect {
    public width: float64
    public height: float64
}

public func area(r: &Rect) -> float64 {
    r.width * r.height
}
