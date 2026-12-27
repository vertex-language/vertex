/// SIMD vectors (`simd`, Rust's `core::simd`): `N` lanes of one number type,
/// operated on together.
///
/// ```vertex
/// let a = float32x4.fromArray([1.0, 2.0, 3.0, 4.0])
/// let b = float32x4.splat(0.5)
/// let c = a * b + a              // lane by lane: [1.5, 3.0, 4.5, 6.0]
/// let total = c.reduceSum()      // 15.0
/// let y = c[1]                   // 3.0
/// ```
///
/// `float32x4` is `Simd<float32, 4>`; the prelude has an alias for each
/// common shape, named as Rust's (`f32x4`) with Vertex's element names. A
/// vector takes its lane count rounded up to a power of two and is aligned
/// to its size, so `float32x3` is 16 bytes, as in Metal and WGSL; a packed
/// form is `[float32; 3]`. The same code runs on CPUs and GPUs.
package simd

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, PartialOrd } from "core/cmp"
import { Default } from "core/default"
import { Debug, Formatter, Error as FmtError } from "core/fmt"
import {
    Add, Sub, Mul, Div, Rem, Neg, Not, BitAnd, BitOr, BitXor,
    AddAssign, SubAssign, MulAssign, DivAssign, RemAssign, Index, IndexMut
} from "core/ops"

/// A number type a vector lane can hold: the integers and floats.
/// `Sealed` keeps the list closed.
public trait SimdElement: Copy + Sealed {}

/// Implemented in this package only, so `SimdElement` can't be
/// implemented elsewhere.
internal trait Sealed {}

implement Sealed for int8 {}
implement SimdElement for int8 {}
implement Sealed for int16 {}
implement SimdElement for int16 {}
implement Sealed for int32 {}
implement SimdElement for int32 {}
implement Sealed for int64 {}
implement SimdElement for int64 {}
implement Sealed for int {}
implement SimdElement for int {}
implement Sealed for uint8 {}
implement SimdElement for uint8 {}
implement Sealed for uint16 {}
implement SimdElement for uint16 {}
implement Sealed for uint32 {}
implement SimdElement for uint32 {}
implement Sealed for uint64 {}
implement SimdElement for uint64 {}
implement Sealed for uint {}
implement SimdElement for uint {}
implement Sealed for float16 {}
implement SimdElement for float16 {}
implement Sealed for bfloat16 {}
implement SimdElement for bfloat16 {}
implement Sealed for float32 {}
implement SimdElement for float32 {}
implement Sealed for float64 {}
implement SimdElement for float64 {}

/// `N` lanes of `T`. Build one with `splat` or `fromArray`; read or write a
/// lane with `v[i]`.
@repr(simd)
public struct Simd<T: SimdElement, const N: uint> {
    lanes: [T; N]
}

implement<T: SimdElement, const N: uint> Simd<T, N> {
    /// The number of lanes.
    public const LEN: uint = N

    /// Every lane set to `value`.
    @inline
    public func splat(value: T) -> Simd<T, N> {
        Simd { lanes: [value; N] }
    }

    /// The vector holding `lanes`.
    @inline
    public func fromArray(lanes: [T; N]) -> Simd<T, N> {
        Simd { lanes: lanes }
    }

    /// The lanes, as an array.
    @inline
    public func toArray(self) -> [T; N] {
        self.lanes
    }

    /// The lanes, borrowed as an array.
    @inline
    public func asArray(&self) -> &[T; N] {
        &self.lanes
    }

    /// The lanes, mutably borrowed as an array.
    @inline
    public func asMutArray(&mut self) -> &mut [T; N] {
        &mut self.lanes
    }
}

implement<T: SimdElement, const N: uint> Copy for Simd<T, N> {}

implement<T: SimdElement, const N: uint> Clone for Simd<T, N> {
    func clone(&self) -> Simd<T, N> { *self }
}

implement<T: SimdElement + Default, const N: uint> Default for Simd<T, N> {
    func default() -> Simd<T, N> {
        Simd.splat(T.default())
    }
}

/// Equal when every lane is equal.
implement<T: SimdElement + PartialEq, const N: uint> PartialEq for Simd<T, N> {
    func eq(&self, other: &Simd<T, N>) -> bool {
        var i: uint = 0
        while i < N {
            if self.lanes[i] != other.lanes[i] {
                return false
            }
            i += 1
        }
        true
    }
}

/// Written as its lanes: `[1.0, 2.0, 3.0, 4.0]`.
implement<T: SimdElement + Debug, const N: uint> Debug for Simd<T, N> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        self.lanes.fmt(f)?
    }
}

implement<T: SimdElement, const N: uint> Index<uint> for Simd<T, N> {
    type Output = T
    @inline
    func index(&self, i: uint) -> &T {
        &self.lanes[i]
    }
}

implement<T: SimdElement, const N: uint> IndexMut<uint> for Simd<T, N> {
    @inline
    func indexMut(&mut self, i: uint) -> &mut T {
        &mut self.lanes[i]
    }
}

/// Lane by lane: lane `i` is `self[i] + rhs[i]`.
implement<T: SimdElement + Add<Output = T>, const N: uint> Add for Simd<T, N> {
    type Output = Simd<T, N>
    @inline
    func add(self, rhs: Simd<T, N>) -> Simd<T, N> {
        simdAdd(self, rhs)
    }
}

/// Lane by lane: lane `i` is `self[i] - rhs[i]`.
implement<T: SimdElement + Sub<Output = T>, const N: uint> Sub for Simd<T, N> {
    type Output = Simd<T, N>
    @inline
    func sub(self, rhs: Simd<T, N>) -> Simd<T, N> {
        simdSub(self, rhs)
    }
}

/// Lane by lane: lane `i` is `self[i] * rhs[i]`.
implement<T: SimdElement + Mul<Output = T>, const N: uint> Mul for Simd<T, N> {
    type Output = Simd<T, N>
    @inline
    func mul(self, rhs: Simd<T, N>) -> Simd<T, N> {
        simdMul(self, rhs)
    }
}

/// Lane by lane: lane `i` is `self[i] / rhs[i]`.
implement<T: SimdElement + Div<Output = T>, const N: uint> Div for Simd<T, N> {
    type Output = Simd<T, N>
    @inline
    func div(self, rhs: Simd<T, N>) -> Simd<T, N> {
        simdDiv(self, rhs)
    }
}

/// Lane by lane: lane `i` is `self[i] % rhs[i]`.
implement<T: SimdElement + Rem<Output = T>, const N: uint> Rem for Simd<T, N> {
    type Output = Simd<T, N>
    @inline
    func rem(self, rhs: Simd<T, N>) -> Simd<T, N> {
        simdRem(self, rhs)
    }
}

/// Lane by lane: lane `i` is `self[i] & rhs[i]`.
implement<T: SimdElement + BitAnd<Output = T>, const N: uint> BitAnd for Simd<T, N> {
    type Output = Simd<T, N>
    @inline
    func bitand(self, rhs: Simd<T, N>) -> Simd<T, N> {
        simdAnd(self, rhs)
    }
}

/// Lane by lane: lane `i` is `self[i] | rhs[i]`.
implement<T: SimdElement + BitOr<Output = T>, const N: uint> BitOr for Simd<T, N> {
    type Output = Simd<T, N>
    @inline
    func bitor(self, rhs: Simd<T, N>) -> Simd<T, N> {
        simdOr(self, rhs)
    }
}

/// Lane by lane: lane `i` is `self[i] ^ rhs[i]`.
implement<T: SimdElement + BitXor<Output = T>, const N: uint> BitXor for Simd<T, N> {
    type Output = Simd<T, N>
    @inline
    func bitxor(self, rhs: Simd<T, N>) -> Simd<T, N> {
        simdXor(self, rhs)
    }
}

implement<T: SimdElement + Add<Output = T>, const N: uint> AddAssign for Simd<T, N> {
    @inline
    func addAssign(&mut self, rhs: Simd<T, N>) {
        *self = *self + rhs
    }
}

implement<T: SimdElement + Sub<Output = T>, const N: uint> SubAssign for Simd<T, N> {
    @inline
    func subAssign(&mut self, rhs: Simd<T, N>) {
        *self = *self - rhs
    }
}

implement<T: SimdElement + Mul<Output = T>, const N: uint> MulAssign for Simd<T, N> {
    @inline
    func mulAssign(&mut self, rhs: Simd<T, N>) {
        *self = *self * rhs
    }
}

implement<T: SimdElement + Div<Output = T>, const N: uint> DivAssign for Simd<T, N> {
    @inline
    func divAssign(&mut self, rhs: Simd<T, N>) {
        *self = *self / rhs
    }
}

implement<T: SimdElement + Rem<Output = T>, const N: uint> RemAssign for Simd<T, N> {
    @inline
    func remAssign(&mut self, rhs: Simd<T, N>) {
        *self = *self % rhs
    }
}

/// Lane by lane: lane `i` is `-self[i]`.
implement<T: SimdElement + Neg<Output = T>, const N: uint> Neg for Simd<T, N> {
    type Output = Simd<T, N>
    @inline
    func neg(self) -> Simd<T, N> {
        simdNeg(self)
    }
}

/// Lane by lane: lane `i` is `!self[i]`.
implement<T: SimdElement + Not<Output = T>, const N: uint> Not for Simd<T, N> {
    type Output = Simd<T, N>
    @inline
    func not(self) -> Simd<T, N> {
        simdNot(self)
    }
}

implement<T: SimdElement + PartialOrd, const N: uint> Simd<T, N> {
    /// Lane by lane, the smaller value. A NaN lane gives the other side's
    /// lane (IEEE `minNum`).
    @inline
    public func min(self, other: Simd<T, N>) -> Simd<T, N> {
        simdMin(self, other)
    }

    /// Lane by lane, the larger value. A NaN lane gives the other side's
    /// lane (IEEE `maxNum`).
    @inline
    public func max(self, other: Simd<T, N>) -> Simd<T, N> {
        simdMax(self, other)
    }

    /// Each lane limited to `min..=max`, lane by lane.
    @inline
    public func clamp(self, min: Simd<T, N>, max: Simd<T, N>) -> Simd<T, N> {
        self.max(min).min(max)
    }

    /// The smallest lane. NaN lanes are skipped unless every lane is NaN.
    @inline
    public func reduceMin(self) -> T {
        simdReduceMin(self)
    }

    /// The largest lane. NaN lanes are skipped unless every lane is NaN.
    @inline
    public func reduceMax(self) -> T {
        simdReduceMax(self)
    }
}

implement<T: SimdElement + Add<Output = T>, const N: uint> Simd<T, N> {
    /// The sum of the lanes, in lane order. Integers wrap on overflow.
    @inline
    public func reduceSum(self) -> T {
        simdReduceSum(self)
    }
}

implement<T: SimdElement + Mul<Output = T>, const N: uint> Simd<T, N> {
    /// The product of the lanes, in lane order. Integers wrap on overflow.
    @inline
    public func reduceProduct(self) -> T {
        simdReduceProduct(self)
    }
}

// ---- Lane operations ----
//
// Each is an intrinsic: codegen does it as one `v128` operation where the
// target has the shape natively and lane by lane otherwise, and const eval
// does it directly. The Vertex body is the fallback, and is what runs for
// integer `/` and `%`, so that dividing by zero panics as it does for a
// scalar.

@intrinsic("simd_add")
func simdAdd<T: SimdElement + Add<Output = T>, const N: uint>(a: Simd<T, N>, b: Simd<T, N>) -> Simd<T, N> {
    var out = a
    var i: uint = 0
    while i < N {
        out.lanes[i] = a.lanes[i] + b.lanes[i]
        i += 1
    }
    out
}

@intrinsic("simd_sub")
func simdSub<T: SimdElement + Sub<Output = T>, const N: uint>(a: Simd<T, N>, b: Simd<T, N>) -> Simd<T, N> {
    var out = a
    var i: uint = 0
    while i < N {
        out.lanes[i] = a.lanes[i] - b.lanes[i]
        i += 1
    }
    out
}

@intrinsic("simd_mul")
func simdMul<T: SimdElement + Mul<Output = T>, const N: uint>(a: Simd<T, N>, b: Simd<T, N>) -> Simd<T, N> {
    var out = a
    var i: uint = 0
    while i < N {
        out.lanes[i] = a.lanes[i] * b.lanes[i]
        i += 1
    }
    out
}

@intrinsic("simd_div")
func simdDiv<T: SimdElement + Div<Output = T>, const N: uint>(a: Simd<T, N>, b: Simd<T, N>) -> Simd<T, N> {
    var out = a
    var i: uint = 0
    while i < N {
        out.lanes[i] = a.lanes[i] / b.lanes[i]
        i += 1
    }
    out
}

@intrinsic("simd_rem")
func simdRem<T: SimdElement + Rem<Output = T>, const N: uint>(a: Simd<T, N>, b: Simd<T, N>) -> Simd<T, N> {
    var out = a
    var i: uint = 0
    while i < N {
        out.lanes[i] = a.lanes[i] % b.lanes[i]
        i += 1
    }
    out
}

@intrinsic("simd_and")
func simdAnd<T: SimdElement + BitAnd<Output = T>, const N: uint>(a: Simd<T, N>, b: Simd<T, N>) -> Simd<T, N> {
    var out = a
    var i: uint = 0
    while i < N {
        out.lanes[i] = a.lanes[i] & b.lanes[i]
        i += 1
    }
    out
}

@intrinsic("simd_or")
func simdOr<T: SimdElement + BitOr<Output = T>, const N: uint>(a: Simd<T, N>, b: Simd<T, N>) -> Simd<T, N> {
    var out = a
    var i: uint = 0
    while i < N {
        out.lanes[i] = a.lanes[i] | b.lanes[i]
        i += 1
    }
    out
}

@intrinsic("simd_xor")
func simdXor<T: SimdElement + BitXor<Output = T>, const N: uint>(a: Simd<T, N>, b: Simd<T, N>) -> Simd<T, N> {
    var out = a
    var i: uint = 0
    while i < N {
        out.lanes[i] = a.lanes[i] ^ b.lanes[i]
        i += 1
    }
    out
}

@intrinsic("simd_neg")
func simdNeg<T: SimdElement + Neg<Output = T>, const N: uint>(a: Simd<T, N>) -> Simd<T, N> {
    var out = a
    var i: uint = 0
    while i < N {
        out.lanes[i] = -a.lanes[i]
        i += 1
    }
    out
}

@intrinsic("simd_not")
func simdNot<T: SimdElement + Not<Output = T>, const N: uint>(a: Simd<T, N>) -> Simd<T, N> {
    var out = a
    var i: uint = 0
    while i < N {
        out.lanes[i] = !a.lanes[i]
        i += 1
    }
    out
}

@intrinsic("simd_min")
func simdMin<T: SimdElement + PartialOrd, const N: uint>(a: Simd<T, N>, b: Simd<T, N>) -> Simd<T, N> {
    var out = a
    var i: uint = 0
    while i < N {
        let (a, b) = (a.lanes[i], b.lanes[i])
        if b < a || a != a {
            out.lanes[i] = b
        }
        i += 1
    }
    out
}

@intrinsic("simd_max")
func simdMax<T: SimdElement + PartialOrd, const N: uint>(a: Simd<T, N>, b: Simd<T, N>) -> Simd<T, N> {
    var out = a
    var i: uint = 0
    while i < N {
        let (a, b) = (a.lanes[i], b.lanes[i])
        if b > a || a != a {
            out.lanes[i] = b
        }
        i += 1
    }
    out
}

@intrinsic("simd_reduce_min")
func simdReduceMin<T: SimdElement + PartialOrd, const N: uint>(a: Simd<T, N>) -> T {
    var m = a.lanes[0]
    var i: uint = 1
    while i < N {
        let x = a.lanes[i]
        if x < m || m != m {
            m = x
        }
        i += 1
    }
    m
}

@intrinsic("simd_reduce_max")
func simdReduceMax<T: SimdElement + PartialOrd, const N: uint>(a: Simd<T, N>) -> T {
    var m = a.lanes[0]
    var i: uint = 1
    while i < N {
        let x = a.lanes[i]
        if x > m || m != m {
            m = x
        }
        i += 1
    }
    m
}

@intrinsic("simd_reduce_add")
func simdReduceSum<T: SimdElement + Add<Output = T>, const N: uint>(a: Simd<T, N>) -> T {
    var s = a.lanes[0]
    var i: uint = 1
    while i < N {
        s = s + a.lanes[i]
        i += 1
    }
    s
}

@intrinsic("simd_reduce_mul")
func simdReduceProduct<T: SimdElement + Mul<Output = T>, const N: uint>(a: Simd<T, N>) -> T {
    var p = a.lanes[0]
    var i: uint = 1
    while i < N {
        p = p * a.lanes[i]
        i += 1
    }
    p
}

// ---- The common shapes ----

/// 2 lanes of `int8`.
public type int8x2 = Simd<int8, 2>

/// 4 lanes of `int8`.
public type int8x4 = Simd<int8, 4>

/// 8 lanes of `int8`.
public type int8x8 = Simd<int8, 8>

/// 16 lanes of `int8`.
public type int8x16 = Simd<int8, 16>

/// 32 lanes of `int8`.
public type int8x32 = Simd<int8, 32>

/// 64 lanes of `int8`.
public type int8x64 = Simd<int8, 64>

/// 2 lanes of `int16`.
public type int16x2 = Simd<int16, 2>

/// 3 lanes of `int16`.
public type int16x3 = Simd<int16, 3>

/// 4 lanes of `int16`.
public type int16x4 = Simd<int16, 4>

/// 8 lanes of `int16`.
public type int16x8 = Simd<int16, 8>

/// 16 lanes of `int16`.
public type int16x16 = Simd<int16, 16>

/// 32 lanes of `int16`.
public type int16x32 = Simd<int16, 32>

/// 2 lanes of `int32`.
public type int32x2 = Simd<int32, 2>

/// 3 lanes of `int32`.
public type int32x3 = Simd<int32, 3>

/// 4 lanes of `int32`.
public type int32x4 = Simd<int32, 4>

/// 8 lanes of `int32`.
public type int32x8 = Simd<int32, 8>

/// 16 lanes of `int32`.
public type int32x16 = Simd<int32, 16>

/// 2 lanes of `int64`.
public type int64x2 = Simd<int64, 2>

/// 4 lanes of `int64`.
public type int64x4 = Simd<int64, 4>

/// 8 lanes of `int64`.
public type int64x8 = Simd<int64, 8>

/// 2 lanes of `uint8`.
public type uint8x2 = Simd<uint8, 2>

/// 4 lanes of `uint8`.
public type uint8x4 = Simd<uint8, 4>

/// 8 lanes of `uint8`.
public type uint8x8 = Simd<uint8, 8>

/// 16 lanes of `uint8`.
public type uint8x16 = Simd<uint8, 16>

/// 32 lanes of `uint8`.
public type uint8x32 = Simd<uint8, 32>

/// 64 lanes of `uint8`.
public type uint8x64 = Simd<uint8, 64>

/// 2 lanes of `uint16`.
public type uint16x2 = Simd<uint16, 2>

/// 3 lanes of `uint16`.
public type uint16x3 = Simd<uint16, 3>

/// 4 lanes of `uint16`.
public type uint16x4 = Simd<uint16, 4>

/// 8 lanes of `uint16`.
public type uint16x8 = Simd<uint16, 8>

/// 16 lanes of `uint16`.
public type uint16x16 = Simd<uint16, 16>

/// 32 lanes of `uint16`.
public type uint16x32 = Simd<uint16, 32>

/// 2 lanes of `uint32`.
public type uint32x2 = Simd<uint32, 2>

/// 3 lanes of `uint32`.
public type uint32x3 = Simd<uint32, 3>

/// 4 lanes of `uint32`.
public type uint32x4 = Simd<uint32, 4>

/// 8 lanes of `uint32`.
public type uint32x8 = Simd<uint32, 8>

/// 16 lanes of `uint32`.
public type uint32x16 = Simd<uint32, 16>

/// 2 lanes of `uint64`.
public type uint64x2 = Simd<uint64, 2>

/// 4 lanes of `uint64`.
public type uint64x4 = Simd<uint64, 4>

/// 8 lanes of `uint64`.
public type uint64x8 = Simd<uint64, 8>

/// 2 lanes of `float16`.
public type float16x2 = Simd<float16, 2>

/// 3 lanes of `float16`.
public type float16x3 = Simd<float16, 3>

/// 4 lanes of `float16`.
public type float16x4 = Simd<float16, 4>

/// 8 lanes of `float16`.
public type float16x8 = Simd<float16, 8>

/// 16 lanes of `float16`.
public type float16x16 = Simd<float16, 16>

/// 32 lanes of `float16`.
public type float16x32 = Simd<float16, 32>

/// 2 lanes of `bfloat16`.
public type bfloat16x2 = Simd<bfloat16, 2>

/// 3 lanes of `bfloat16`.
public type bfloat16x3 = Simd<bfloat16, 3>

/// 4 lanes of `bfloat16`.
public type bfloat16x4 = Simd<bfloat16, 4>

/// 8 lanes of `bfloat16`.
public type bfloat16x8 = Simd<bfloat16, 8>

/// 16 lanes of `bfloat16`.
public type bfloat16x16 = Simd<bfloat16, 16>

/// 32 lanes of `bfloat16`.
public type bfloat16x32 = Simd<bfloat16, 32>

/// 2 lanes of `float32`.
public type float32x2 = Simd<float32, 2>

/// 3 lanes of `float32`.
public type float32x3 = Simd<float32, 3>

/// 4 lanes of `float32`.
public type float32x4 = Simd<float32, 4>

/// 8 lanes of `float32`.
public type float32x8 = Simd<float32, 8>

/// 16 lanes of `float32`.
public type float32x16 = Simd<float32, 16>

/// 2 lanes of `float64`.
public type float64x2 = Simd<float64, 2>

/// 4 lanes of `float64`.
public type float64x4 = Simd<float64, 4>

/// 8 lanes of `float64`.
public type float64x8 = Simd<float64, 8>
