package main

import "tensor"
import { Tensor } from "tensor"

func main() -> tensor.Result<()> {
    let x: Tensor<float32> = tensor.fromSlice(&[1.0, 2.0, 3.0, 4.0, 5.0, 6.0], &[2, 3])
    let w = tensor.ones<float32>(&[3, 2])
    let b = tensor.fromSlice(&[0.5f32, -0.5], &[2])

    let y = &x.matmul(&w) + &b               // [2, 2], broadcasting b
    println("{y}")
    println("{}", y.sum(..).itemBlocking()?) // 42
    Ok(())
}
