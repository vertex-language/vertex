//@ run-pass
//@ no-core-stubs
// `float16` and `bfloat16`: printing (the shortest digits that read back),
// constants, `%`, casts and the bit-level methods (`core/num/half_impl.vs`).
// This runs in the MIR interpreter; codegen's half floats are checked in
// `vsc_codegen_obsidian`'s tests.

const THIRD: float16 = 1.0 / 3.0
const B_THIRD: bfloat16 = 1.0 / 3.0

func third() -> float16 {
    let one: float16 = 1.0
    one / 3.0
}

func main() {
    // Shortest digits that read back as the half value.
    println("{} {} {:?} {:e}", 0.1f16, 3.14159bf16, 2.0f16, 65504.0f16)
    println("{} {} {}", THIRD, B_THIRD, THIRD == third())
    println("{} {}", 5.0f16 % 1.5f16, 5.0bf16 % 2.0bf16)
    // Overflow, NaN and saturating casts.
    println("{} {} {}", 65504.0f16 * 2.0f16, float16.NAN.isNan(), (70000.0f32 as float16) as int32)
    println("{} {} {}", (300.7f32 as float16), (-1.9f16 as int8), (1.0e38f32 as bfloat16))
    println("{} {} {}", float16.MAX, float16.EPSILON, bfloat16.MAX)
    println("{:#06x} {:#06x}", (1.0f16).toBits(), (1.0bf16).toBits())
    println("{} {}", (-2.5f16).abs(), (2.0f16).copysign(-0.0))
    println("{} {}", float32.from(1.5f16), float64.from(0.1bf16))
}
