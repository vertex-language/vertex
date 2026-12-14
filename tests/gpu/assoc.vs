// A kernel's `&mut` element type can be an associated type
// (`proposed_tensor.md`'s ops): the device check decides `gpu.Plain` on what
// it normalizes to at each launch (`float32` for `AddOp`, `uint8` for
// `LessOp`).

package main
import "gpu"

trait BinaryOp<T> {
    type Out: gpu.Plain
    func apply(a: T, b: T) -> Self.Out
}
struct AddOp {}
implement BinaryOp<float32> for AddOp {
    type Out = float32
    func apply(a: float32, b: float32) -> float32 { a + b }
}
struct LessOp {}
implement BinaryOp<float32> for LessOp {
    type Out = uint8
    func apply(a: float32, b: float32) -> uint8 { if a < b { 1 } else { 0 } }
}

kernel func binary<T: gpu.Plain, Op: BinaryOp<T>>(xs: &[T], ys: &[T], out: &mut [Op.Out]) {
    let i = gpu.index()
    if i < out.len() { out[i] = Op.apply(xs[i], ys[i]) }
}

func main() -> gpu.Result<()> {
    let xs: Vec<float32> = vec[1.0, 5.0, 3.0]
    let ys: Vec<float32> = vec[4.0, 2.0, 3.5]
    var sum: Vec<float32> = vec[0.0; 3]
    binary<float32, AddOp>.launchBlocking(3, (&xs, &ys, &mut sum))?
    var less: Vec<uint8> = vec[0; 3]
    binary<float32, LessOp>.launchBlocking(3, (&xs, &ys, &mut less))?
    println("{:?} {:?}", sum, less)
    Ok(())
}
