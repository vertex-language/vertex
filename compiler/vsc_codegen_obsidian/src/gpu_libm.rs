//! std's float methods (`x.exp()`, `x.tanh()`, ...) on a GPU.
//!
//! They call the C math library (`expf`, `tanh`, ...), which a GPU doesn't
//! have. Building for a GPU, a call to one of them becomes obsidian's
//! `FMath` operation for it (`exp`, `exp2`, `log`, `log2`, `sin`, `cos`,
//! `tan`, `pow`: the backends' precise forms, within an ulp of the C
//! library's), or a short sequence of those for the rest:
//!
//! - `expm1` and `log1p` use Kahan's correction (`(u - 1) * x / log(u)`), so
//!   they stay accurate near zero;
//! - `tanh`, `sinh` and `atanh` are built on them, for the same reason;
//! - `cosh` and `sinh` of large arguments use `(exp(a / 2) / 2) * exp(a / 2)`,
//!   so they don't overflow before the result does;
//! - `asinh` and `acosh` switch to `log(a) + ln 2` where `a * a` would lose
//!   the `1`;
//! - `cbrt` refines `pow(a, 1/3)` with one Newton step;
//! - `hypot` scales by the larger argument.
//!
//! Which names are covered is [`device_check::gpu_libm`], so the device check
//! and this module agree.

use obsidian::ir::{self, FloatCC, MathOp, Type, Value};
use vsc_codegen_ssa::mir::{OperandRef, OperandValue, PlaceRef};
use vsc_monomorphize::device_check::{GpuLibm, gpu_libm};
use vsc_span::def_id::DefId;

use crate::builder::{Builder, materialize_scalar};
use crate::value::ObsVal;

/// The GPU form of `def_id`, if it's a C math function a GPU computes.
pub fn lookup(cx: &crate::context::CodegenCx<'_>, def_id: DefId) -> Option<GpuLibm> {
    let tcx = cx.tcx;
    let attrs = tcx.codegen_fn_attrs(def_id);
    if !attrs.flags.contains(vsc_middle::middle::codegen_fn_attrs::CodegenFnAttrFlags::FOREIGN_ITEM) {
        return None;
    }
    let name = attrs.symbol_name.unwrap_or_else(|| tcx.item_name(def_id));
    gpu_libm(name.as_str()).map(|(op, _)| op)
}

/// Writes `op(args)` into `dest`; `false` if the arguments aren't scalars.
pub fn codegen<'a, 'tcx>(
    bx: &mut Builder<'a, 'tcx>,
    op: GpuLibm,
    args: &[OperandRef<'tcx, ObsVal>],
    dest: PlaceRef<'tcx, ObsVal>,
) -> bool {
    let mut vals = Vec::with_capacity(args.len());
    for a in args {
        match a.val {
            OperandValue::Immediate(v) => vals.push(v),
            _ => return false,
        }
    }
    // Only the C library's own signature (a user's `extern func pow` may
    // be something else).
    if vals.len() != op.arity() {
        return false;
    }
    let Some(&first) = vals.first() else { return false };
    if vals.iter().any(|v| v.as_scalar().ty() != first.as_scalar().ty()) {
        return false;
    }
    let ty = first.as_scalar().ty();
    if !matches!(ty, Type::F32 | Type::F64) {
        return false;
    }
    let res = bx.with_func(|func| {
        let xs: Vec<Value> = vals.iter().map(|v| materialize_scalar(func, v.as_scalar())).collect();
        let mut m = M { f: func, ty };
        m.eval(op, &xs)
    });
    bx.store_operand(OperandValue::Immediate(ObsVal::ssa(res, ty)), dest);
    true
}

/// Float arithmetic in one type, for writing the sequences below.
struct M<'f> {
    f: &'f mut ir::Function,
    ty: Type,
}

impl M<'_> {
    fn k(&mut self, v: f64) -> Value {
        let bits = if self.ty == Type::F32 { (v as f32).to_bits() as u64 } else { v.to_bits() };
        materialize_scalar(self.f, ObsVal::const_bits(self.ty, bits).as_scalar())
    }
    fn add(&mut self, a: Value, b: Value) -> Value {
        self.f.fadd(self.ty, a, b)
    }
    fn sub(&mut self, a: Value, b: Value) -> Value {
        self.f.fsub(self.ty, a, b)
    }
    fn mul(&mut self, a: Value, b: Value) -> Value {
        self.f.fmul(self.ty, a, b)
    }
    fn div(&mut self, a: Value, b: Value) -> Value {
        self.f.fdiv(self.ty, a, b)
    }
    fn neg(&mut self, a: Value) -> Value {
        self.f.fneg(self.ty, a)
    }
    fn abs(&mut self, a: Value) -> Value {
        self.f.abs(self.ty, a)
    }
    fn sqrt(&mut self, a: Value) -> Value {
        self.f.fsqrt(self.ty, a)
    }
    fn math(&mut self, op: MathOp, a: Value) -> Value {
        self.f.fmath(op, false, self.ty, a, None)
    }
    fn exp(&mut self, a: Value) -> Value {
        self.math(MathOp::Exp, a)
    }
    fn log(&mut self, a: Value) -> Value {
        self.math(MathOp::Log, a)
    }
    fn pow(&mut self, a: Value, b: Value) -> Value {
        self.f.fmath(MathOp::Pow, false, self.ty, a, Some(b))
    }
    fn cmp(&mut self, cc: FloatCC, a: Value, b: Value) -> Value {
        self.f.fcmp(cc, a, b)
    }
    fn sel(&mut self, c: Value, t: Value, e: Value) -> Value {
        self.f.select(self.ty, c, t, e)
    }
    /// `t` where `a == b`, else `e`.
    fn sel_eq(&mut self, a: Value, b: Value, t: Value, e: Value) -> Value {
        let c = self.cmp(FloatCC::Eq, a, b);
        self.sel(c, t, e)
    }
    /// `x` where `x` is ±0 (keeping its sign), else `r`.
    fn keep_zero(&mut self, x: Value, r: Value) -> Value {
        let zero = self.k(0.0);
        self.sel_eq(x, zero, x, r)
    }
    fn inf(&mut self) -> Value {
        self.k(f64::INFINITY)
    }
    /// `mag` with the sign bit of `sign`.
    fn copysign(&mut self, mag: Value, sign: Value) -> Value {
        let (ity, bit) = if self.ty == Type::F32 { (Type::I32, 1i64 << 31) } else { (Type::I64, i64::MIN) };
        let mb = self.f.bitcast(ity, mag);
        let sb = self.f.bitcast(ity, sign);
        let sign_mask = self.f.iconst(ity, bit);
        let rest_mask = self.f.iconst(ity, !bit);
        let m = self.f.and(ity, mb, rest_mask);
        let s = self.f.and(ity, sb, sign_mask);
        let r = self.f.or(ity, m, s);
        self.f.bitcast(self.ty, r)
    }
    /// Where `exp` of the argument overflows a little before the result of
    /// `sinh` and `cosh` would.
    fn big_exp(&self) -> f64 {
        if self.ty == Type::F32 { 88.0 } else { 709.0 }
    }
    /// Above this, `sqrt(1 + a*a)` is `a` to the last bit.
    fn big_sq(&self) -> f64 {
        if self.ty == Type::F32 { 4096.0 } else { 268_435_456.0 }
    }

    fn expm1(&mut self, x: Value) -> Value {
        let u = self.exp(x);
        let one = self.k(1.0);
        let um1 = self.sub(u, one);
        let lu = self.log(u);
        let t = self.mul(um1, x);
        let r = self.div(t, lu);
        let r = self.sel_eq(u, one, x, r);
        let m1 = self.k(-1.0);
        let r = self.sel_eq(um1, m1, m1, r);
        let inf = self.inf();
        self.sel_eq(u, inf, u, r)
    }

    fn log1p(&mut self, x: Value) -> Value {
        let one = self.k(1.0);
        let u = self.add(one, x);
        let lu = self.log(u);
        let um1 = self.sub(u, one);
        let t = self.mul(lu, x);
        let r = self.div(t, um1);
        let r = self.sel_eq(u, one, x, r);
        let inf = self.inf();
        self.sel_eq(u, inf, u, r)
    }

    /// `(exp(a / 2) / 2) * exp(a / 2)`: `exp(a) / 2` without overflowing early.
    fn half_exp_big(&mut self, a: Value) -> Value {
        let half = self.k(0.5);
        let ha = self.mul(half, a);
        let h = self.exp(ha);
        let hh = self.mul(half, h);
        self.mul(hh, h)
    }

    fn eval(&mut self, op: GpuLibm, xs: &[Value]) -> Value {
        let x = xs[0];
        match op {
            GpuLibm::Exp => self.math(MathOp::Exp, x),
            GpuLibm::Exp2 => self.math(MathOp::Exp2, x),
            GpuLibm::Log => self.math(MathOp::Log, x),
            GpuLibm::Log2 => self.math(MathOp::Log2, x),
            // sin(±0) and tan(±0) are ±0; NVIDIA's lowering returns +0
            // for -0, so a zero argument is its own result.
            GpuLibm::Sin => {
                let r = self.math(MathOp::Sin, x);
                self.keep_zero(x, r)
            }
            GpuLibm::Cos => self.math(MathOp::Cos, x),
            GpuLibm::Tan => {
                let r = self.math(MathOp::Tan, x);
                self.keep_zero(x, r)
            }
            GpuLibm::Pow => self.pow(x, xs[1]),
            GpuLibm::Log10 => {
                let l = self.log(x);
                let c = self.k(std::f64::consts::LOG10_E);
                self.mul(l, c)
            }
            GpuLibm::Expm1 => self.expm1(x),
            GpuLibm::Log1p => self.log1p(x),
            GpuLibm::Tanh => {
                // tanh(a) = -expm1(-2a) / (2 + expm1(-2a))
                let a = self.abs(x);
                let m2 = self.k(-2.0);
                let na = self.mul(m2, a);
                let e = self.expm1(na);
                let two = self.k(2.0);
                let d = self.add(two, e);
                let ne = self.neg(e);
                let t = self.div(ne, d);
                self.copysign(t, x)
            }
            GpuLibm::Sinh => {
                // sinh(a) = (e + e / (e + 1)) / 2, e = expm1(a)
                let a = self.abs(x);
                let e = self.expm1(a);
                let one = self.k(1.0);
                let e1 = self.add(e, one);
                let q = self.div(e, e1);
                let s = self.add(e, q);
                let half = self.k(0.5);
                let s = self.mul(half, s);
                let big = self.half_exp_big(a);
                let lim = self.k(self.big_exp());
                let c = self.cmp(FloatCC::Gt, a, lim);
                let s = self.sel(c, big, s);
                self.copysign(s, x)
            }
            GpuLibm::Cosh => {
                let a = self.abs(x);
                let e = self.exp(a);
                let one = self.k(1.0);
                let r = self.div(one, e);
                let s = self.add(e, r);
                let half = self.k(0.5);
                let s = self.mul(half, s);
                let big = self.half_exp_big(a);
                let lim = self.k(self.big_exp());
                let c = self.cmp(FloatCC::Gt, a, lim);
                self.sel(c, big, s)
            }
            GpuLibm::Asinh => {
                // log1p(a + a*a / (1 + sqrt(1 + a*a))), or log(a) + ln 2
                let a = self.abs(x);
                let aa = self.mul(a, a);
                let one = self.k(1.0);
                let p = self.add(one, aa);
                let sq = self.sqrt(p);
                let d = self.add(one, sq);
                let q = self.div(aa, d);
                let t = self.add(a, q);
                let small = self.log1p(t);
                let la = self.log(a);
                let ln2 = self.k(std::f64::consts::LN_2);
                let big = self.add(la, ln2);
                let lim = self.k(self.big_sq());
                let c = self.cmp(FloatCC::Gt, a, lim);
                let r = self.sel(c, big, small);
                self.copysign(r, x)
            }
            GpuLibm::Acosh => {
                // log1p(t + sqrt(2t + t*t)), t = x - 1; or log(x) + ln 2
                let one = self.k(1.0);
                let t = self.sub(x, one);
                let two = self.k(2.0);
                let t2 = self.mul(two, t);
                let tt = self.mul(t, t);
                let s = self.add(t2, tt);
                let sq = self.sqrt(s);
                let u = self.add(t, sq);
                let small = self.log1p(u);
                let lx = self.log(x);
                let ln2 = self.k(std::f64::consts::LN_2);
                let big = self.add(lx, ln2);
                let lim = self.k(self.big_sq());
                let c = self.cmp(FloatCC::Gt, x, lim);
                self.sel(c, big, small)
            }
            GpuLibm::Atanh => {
                // log1p(2a / (1 - a)) / 2
                let a = self.abs(x);
                let one = self.k(1.0);
                let d = self.sub(one, a);
                let two = self.k(2.0);
                let n = self.mul(two, a);
                let q = self.div(n, d);
                let l = self.log1p(q);
                let half = self.k(0.5);
                let r = self.mul(half, l);
                self.copysign(r, x)
            }
            GpuLibm::Cbrt => {
                let a = self.abs(x);
                let third = self.k(1.0 / 3.0);
                let y = self.pow(a, third);
                // One Newton step: y -= (y³ - a) / (3y²)
                let yy = self.mul(y, y);
                let yyy = self.mul(yy, y);
                let num = self.sub(yyy, a);
                let three = self.k(3.0);
                let den = self.mul(three, yy);
                let step = self.div(num, den);
                let y = self.sub(y, step);
                let zero = self.k(0.0);
                let y = self.sel_eq(a, zero, a, y);
                let inf = self.inf();
                let y = self.sel_eq(a, inf, a, y);
                self.copysign(y, x)
            }
            GpuLibm::Hypot => {
                let y = xs[1];
                let ax = self.abs(x);
                let ay = self.abs(y);
                let m = self.f.fmax(self.ty, ax, ay);
                let n = self.f.fmin(self.ty, ax, ay);
                let q = self.div(n, m);
                let qq = self.mul(q, q);
                let one = self.k(1.0);
                let s = self.add(one, qq);
                let sq = self.sqrt(s);
                let r = self.mul(m, sq);
                let zero = self.k(0.0);
                let r = self.sel_eq(m, zero, zero, r);
                // NaN in, NaN out; but an infinity wins, as C's hypot says.
                let nan = self.cmp(FloatCC::Uno, x, y);
                let xy = self.add(x, y);
                let r = self.sel(nan, xy, r);
                let inf = self.inf();
                let r = self.sel_eq(ax, inf, inf, r);
                self.sel_eq(ay, inf, inf, r)
            }
        }
    }
}
