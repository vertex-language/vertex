//! `core/simd`'s lane operations (`simd_*` intrinsics).
//!
//! A `Simd<T, N>` lives in memory (its layout is an array, `@repr(simd)`
//! only sizes and aligns it), so each operation reads its operands' lanes
//! and writes the destination's:
//!
//! - **`v128`:** add, sub and mul on a 16-byte vector whose lanes are a shape
//!   every obsidian backend has natively (`f32x4`, `i32x4`, `i16x8`,
//!   `f64x2`; `i64x2` and `i8x16` for add and sub) are one vector load per
//!   operand, one vector op and one store.
//! - **Lane by lane:** everything else is unrolled into scalar code, one
//!   lane at a time, with the same scalar operations as `a + b` on `T`.
//!
//! Integer `/` and `%` aren't handled here: `core`'s Vertex body runs, so
//! dividing by zero panics, as it does for a scalar.

use obsidian::ir::SimdLane;
use vsc_abi::FieldsShape;
use vsc_codegen_ssa::mir::{OperandRef, OperandValue, PlaceRef};
use vsc_middle::mir::BinOp;
use vsc_middle::ty::layout::TyAndLayout;
use vsc_middle::ty::{Ty, TyKind};

use crate::builder::{Builder, materialize_scalar};
use crate::value::ObsVal;

/// A vector's lanes: their type and layout, how many, and how far apart.
struct Shape<'tcx> {
    elem: Ty<'tcx>,
    elem_layout: TyAndLayout<'tcx>,
    lanes: u64,
    stride: u64,
}

fn shape<'tcx>(bx: &Builder<'_, 'tcx>, layout: TyAndLayout<'tcx>) -> Option<Shape<'tcx>> {
    let TyKind::Adt(adt, args) = *layout.ty.kind() else { return None };
    if !adt.repr(bx.cx.tcx).simd() {
        return None;
    }
    let field = adt.non_enum_variant().fields.first()?;
    let TyKind::Array(elem, _) = *field.ty(bx.cx.tcx, args).kind() else { return None };
    let array = bx.cx.layout_of(field.ty(bx.cx.tcx, args));
    let FieldsShape::Array { stride, count } = array.fields else { return None };
    Some(Shape { elem, elem_layout: bx.cx.layout_of(elem), lanes: count, stride: stride.bytes() })
}

/// The address of a vector operand, which is in memory.
fn address(op: &OperandRef<'_, ObsVal>) -> Option<ObsVal> {
    match op.val {
        OperandValue::Ref(place) => Some(place.llval),
        _ => None,
    }
}

/// The obsidian `v128` lane shape for `op` on `shape`, when every backend
/// does it natively.
fn v128_lanes(shape: &Shape<'_>, op: BinOp) -> Option<SimdLane> {
    if shape.lanes * shape.stride != 16 {
        return None;
    }
    use vsc_middle::ty::{FloatTy as F, IntTy as I, UintTy as U};
    let lanes = match *shape.elem.kind() {
        TyKind::Float(F::F32) => SimdLane::F32x4,
        TyKind::Float(F::F64) => SimdLane::F64x2,
        TyKind::Int(I::I32) | TyKind::Uint(U::U32) => SimdLane::I32x4,
        TyKind::Int(I::I16) | TyKind::Uint(U::U16) => SimdLane::I16x8,
        TyKind::Int(I::I64 | I::Isize) | TyKind::Uint(U::U64 | U::Usize) if op != BinOp::Mul => SimdLane::I64x2,
        TyKind::Int(I::I8) | TyKind::Uint(U::U8) if op != BinOp::Mul => SimdLane::I8x16,
        _ => return None,
    };
    matches!(op, BinOp::Add | BinOp::Sub | BinOp::Mul).then_some(lanes)
}

impl<'a, 'tcx> Builder<'a, 'tcx> {
    fn lane_place(&self, base: ObsVal, shape: &Shape<'tcx>, i: u64) -> PlaceRef<'tcx, ObsVal> {
        PlaceRef::new_sized(self.ptradd(base, i * shape.stride), shape.elem_layout)
    }

    fn load_lane(&self, base: ObsVal, shape: &Shape<'tcx>, i: u64) -> OperandRef<'tcx, ObsVal> {
        self.load_operand(self.lane_place(base, shape, i))
    }

    fn scalar_op(&self, op: BinOp, a: OperandRef<'tcx, ObsVal>, b: OperandRef<'tcx, ObsVal>, ty: Ty<'tcx>) -> OperandRef<'tcx, ObsVal> {
        let layout = if op.is_comparison() { self.cx.layout_of(self.cx.tcx.types.bool) } else { a.layout };
        OperandRef { val: self.codegen_binary_op(op, a, b, ty), layout }
    }

    /// `b` if `b` beats `a` (`b < a` for `min`, `b > a` for `max`) or `a`
    /// is NaN, else `a`: IEEE `minNum`/`maxNum`, and plain min/max on
    /// integers (where `a != a` is never true).
    fn pick(&self, a: OperandRef<'tcx, ObsVal>, b: OperandRef<'tcx, ObsVal>, ty: Ty<'tcx>, max: bool) -> OperandRef<'tcx, ObsVal> {
        let beats = self.scalar_op(if max { BinOp::Gt } else { BinOp::Lt }, b, a, ty);
        let nan = self.scalar_op(BinOp::Ne, a, a, ty);
        let (OperandValue::Immediate(beats), OperandValue::Immediate(nan)) = (beats.val, nan.val) else {
            unreachable!("comparisons are immediates")
        };
        let take_b = self.or(beats, nan);
        let (OperandValue::Immediate(av), OperandValue::Immediate(bv)) = (a.val, b.val) else {
            unreachable!("lanes are scalars")
        };
        OperandRef { val: OperandValue::Immediate(self.select(take_b, bv, av)), layout: a.layout }
    }

    /// Lowers `simd_*`; `false` leaves the call to `core`'s Vertex body.
    pub fn codegen_simd_intrinsic(
        &mut self,
        name: &str,
        args: &[OperandRef<'tcx, ObsVal>],
        dest: PlaceRef<'tcx, ObsVal>,
    ) -> bool {
        let Some(first) = args.first() else { return false };
        let Some(shape) = shape(self, first.layout) else { return false };
        let Some(ptrs) = args.iter().map(address).collect::<Option<Vec<_>>>() else { return false };
        let ty = shape.elem;
        let is_float = matches!(ty.kind(), TyKind::Float(_));
        let binop = match name {
            "simd_add" => Some(BinOp::Add),
            "simd_sub" => Some(BinOp::Sub),
            "simd_mul" => Some(BinOp::Mul),
            "simd_div" if is_float => Some(BinOp::Div),
            "simd_rem" if is_float => Some(BinOp::Rem),
            "simd_and" => Some(BinOp::BitAnd),
            "simd_or" => Some(BinOp::BitOr),
            "simd_xor" => Some(BinOp::BitXor),
            _ => None,
        };
        if let Some(op) = binop {
            if args.len() != 2 {
                return false;
            }
            if let Some(lanes) = v128_lanes(&shape, op) {
                let (a, b, d) = (ptrs[0], ptrs[1], dest.val.llval);
                self.with_func(|func| {
                    let (a, b, d) = (materialize_scalar(func, a.as_scalar()), materialize_scalar(func, b.as_scalar()), materialize_scalar(func, d.as_scalar()));
                    let (x, y) = (func.v128_load(a, 0), func.v128_load(b, 0));
                    let r = match op {
                        BinOp::Add => func.v128_add(lanes, x, y),
                        BinOp::Sub => func.v128_sub(lanes, x, y),
                        _ => func.v128_mul(lanes, x, y),
                    };
                    func.v128_store(d, r, 0);
                });
                return true;
            }
            for i in 0..shape.lanes {
                let (a, b) = (self.load_lane(ptrs[0], &shape, i), self.load_lane(ptrs[1], &shape, i));
                let r = self.scalar_op(op, a, b, ty);
                self.store_operand(r.val, self.lane_place(dest.val.llval, &shape, i));
            }
            return true;
        }
        match name {
            "simd_neg" | "simd_not" => {
                let op = if name == "simd_neg" { vsc_middle::mir::UnOp::Neg } else { vsc_middle::mir::UnOp::Not };
                for i in 0..shape.lanes {
                    let a = self.load_lane(ptrs[0], &shape, i);
                    let r = self.codegen_unary_op(op, a, ty);
                    self.store_operand(r, self.lane_place(dest.val.llval, &shape, i));
                }
                true
            }
            "simd_min" | "simd_max" => {
                for i in 0..shape.lanes {
                    let (a, b) = (self.load_lane(ptrs[0], &shape, i), self.load_lane(ptrs[1], &shape, i));
                    let r = self.pick(a, b, ty, name == "simd_max");
                    self.store_operand(r.val, self.lane_place(dest.val.llval, &shape, i));
                }
                true
            }
            "simd_reduce_add" | "simd_reduce_mul" | "simd_reduce_min" | "simd_reduce_max" => {
                let mut acc = self.load_lane(ptrs[0], &shape, 0);
                for i in 1..shape.lanes {
                    let x = self.load_lane(ptrs[0], &shape, i);
                    acc = match name {
                        "simd_reduce_add" => self.scalar_op(BinOp::Add, acc, x, ty),
                        "simd_reduce_mul" => self.scalar_op(BinOp::Mul, acc, x, ty),
                        // `x` replaces the running result: `pick` keeps the
                        // non-NaN side, so NaN lanes are skipped.
                        n => self.pick(acc, x, ty, n == "simd_reduce_max"),
                    };
                }
                self.store_operand(acc.val, dest);
                true
            }
            _ => false,
        }
    }
}
