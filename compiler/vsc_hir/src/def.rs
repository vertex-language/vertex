//! What a name refers to (rustc's `rustc_hir::def`).

use std::fmt;

use vsc_ast::{Mutability, NodeId};
use vsc_span::def_id::DefId;
use vsc_span::{Symbol, sym};

/// The two namespaces names live in, as in Rust. (Rust's third, for macros,
/// isn't needed: a macro is called as a function is, so it's a value.)
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum Namespace {
    /// Packages, types, traits, type parameters.
    TypeNS,
    /// Functions, constants, statics, locals, constructors.
    ValueNS,
}

impl Namespace {
    pub fn descr(self) -> &'static str {
        match self {
            Namespace::TypeNS => "type",
            Namespace::ValueNS => "value",
        }
    }
}

/// One value per namespace.
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub struct PerNS<T> {
    pub type_ns: T,
    pub value_ns: T,
}

impl<T> PerNS<T> {
    pub fn get(&self, ns: Namespace) -> &T {
        match ns {
            Namespace::TypeNS => &self.type_ns,
            Namespace::ValueNS => &self.value_ns,
        }
    }

    pub fn get_mut(&mut self, ns: Namespace) -> &mut T {
        match ns {
            Namespace::TypeNS => &mut self.type_ns,
            Namespace::ValueNS => &mut self.value_ns,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum CtorOf {
    Struct,
    Variant,
}

/// How a constructor is called.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum CtorKind {
    /// `Meters(3.5)`
    Fn,
    /// `Marker`
    Const,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum DefKind {
    // Type namespace.
    /// A package (Rust's `mod`), including the crate root.
    Mod,
    Struct,
    /// `class` (exception 3).
    Class,
    Union,
    Enum,
    Variant,
    Trait,
    TyAlias,
    /// `type FILE` in an extern block.
    ForeignTy,
    TyParam,
    /// A lifetime parameter, `src` in `<src>` (exception 13).
    LifetimeParam,
    AssocTy,

    // Value namespace.
    Fn,
    Const,
    ConstParam,
    Static { mutability: Mutability },
    Ctor(CtorOf, CtorKind),
    AssocFn,
    AssocConst,

    // Neither.
    Impl { of_trait: bool },
    ForeignMod,
    GlobalAsm,
    /// A `macro` item. Nothing after name resolution uses it.
    Macro,
    Field,
    /// A function literal (exception 14).
    Closure,
    /// An `async` block or the inner coroutine of an `async func`.
    Coroutine,
    /// An `impl Trait` return type (including the opaque `Future` returned by an `async func`).
    OpaqueTy,
    AnonConst,
    InlineConst,
}

impl DefKind {
    pub fn descr(self) -> &'static str {
        match self {
            DefKind::Mod => "package",
            DefKind::Struct => "struct",
            DefKind::Class => "class",
            DefKind::Union => "union",
            DefKind::Enum => "enum",
            DefKind::Variant => "variant",
            DefKind::Trait => "trait",
            DefKind::TyAlias => "type alias",
            DefKind::ForeignTy => "foreign type",
            DefKind::TyParam => "type parameter",
            DefKind::LifetimeParam => "lifetime parameter",
            DefKind::AssocTy => "associated type",
            DefKind::Fn => "function",
            DefKind::Const => "constant",
            DefKind::ConstParam => "const parameter",
            DefKind::Static { .. } => "static",
            DefKind::Ctor(CtorOf::Struct, CtorKind::Fn) => "tuple struct",
            DefKind::Ctor(CtorOf::Struct, CtorKind::Const) => "unit struct",
            DefKind::Ctor(CtorOf::Variant, CtorKind::Fn) => "tuple variant",
            DefKind::Ctor(CtorOf::Variant, CtorKind::Const) => "unit variant",
            DefKind::AssocFn => "associated function",
            DefKind::AssocConst => "associated constant",
            DefKind::Impl { .. } => "implementation",
            DefKind::ForeignMod => "extern block",
            DefKind::GlobalAsm => "global asm",
            DefKind::Macro => "macro",
            DefKind::Field => "field",
            DefKind::Closure => "function literal",
            DefKind::Coroutine => "async coroutine",
            DefKind::OpaqueTy => "opaque type",
            DefKind::AnonConst => "constant expression",
            DefKind::InlineConst => "inline constant",
        }
    }

    /// The namespace a name of this kind lives in, if any.
    pub fn ns(self) -> Option<Namespace> {
        match self {
            DefKind::Mod
            | DefKind::Struct
            | DefKind::Class
            | DefKind::Union
            | DefKind::Enum
            | DefKind::Variant
            | DefKind::Trait
            | DefKind::TyAlias
            | DefKind::ForeignTy
            | DefKind::TyParam
            | DefKind::LifetimeParam
            | DefKind::AssocTy => Some(Namespace::TypeNS),
            DefKind::Macro
            | DefKind::Fn
            | DefKind::Const
            | DefKind::ConstParam
            | DefKind::Static { .. }
            | DefKind::Ctor(..)
            | DefKind::AssocFn
            | DefKind::AssocConst => Some(Namespace::ValueNS),
            _ => None,
        }
    }

    /// Kinds whose names hold other names: packages, enums (variants) and
    /// traits (associated items).
    pub fn is_module_like(self) -> bool {
        matches!(self, DefKind::Mod | DefKind::Enum | DefKind::Trait)
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum IntTy {
    /// `int`, Rust's `isize`.
    Isize,
    I8,
    I16,
    I32,
    I64,
    I128,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum UintTy {
    /// `uint`, Rust's `usize`.
    Usize,
    U8,
    U16,
    U32,
    U64,
    U128,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum FloatTy {
    /// `float16`, IEEE 754 binary16.
    F16,
    /// `bfloat16`, the top half of a `float32`.
    Bf16,
    F32,
    F64,
}

impl FloatTy {
    pub fn bit_width(self) -> u32 {
        match self {
            FloatTy::F16 | FloatTy::Bf16 => 16,
            FloatTy::F32 => 32,
            FloatTy::F64 => 64,
        }
    }

    /// `v` rounded to this format (nearest, ties to even), as its bit
    /// pattern. Rounds once, straight from `f64`.
    pub fn bits_from_f64(self, v: f64) -> u128 {
        match self {
            FloatTy::F16 => round_f64_to(v, 5, 10) as u128,
            FloatTy::Bf16 => round_f64_to(v, 8, 7) as u128,
            FloatTy::F32 => (v as f32).to_bits() as u128,
            FloatTy::F64 => v.to_bits() as u128,
        }
    }

    /// The value a bit pattern of this format holds (exact).
    pub fn f64_from_bits(self, bits: u128) -> f64 {
        match self {
            FloatTy::F16 => decode_to_f64(bits as u64, 5, 10),
            FloatTy::Bf16 => decode_to_f64(bits as u64, 8, 7),
            FloatTy::F32 => f32::from_bits(bits as u32) as f64,
            FloatTy::F64 => f64::from_bits(bits as u64),
        }
    }

    /// `v` rounded to this format, as an `f64`.
    pub fn round(self, v: f64) -> f64 {
        self.f64_from_bits(self.bits_from_f64(v))
    }
}

/// `v` as an IEEE-754 format with `exp_bits` of exponent and `man_bits` of
/// mantissa (up to 32 bits wide), rounded to nearest, ties to even. A NaN
/// keeps its sign and the top of its payload, and is made quiet, as the
/// hardware's narrowing does; values past the largest finite one become
/// infinities.
fn round_f64_to(v: f64, exp_bits: u32, man_bits: u32) -> u64 {
    let b = v.to_bits();
    let sign = (b >> 63) << (exp_bits + man_bits);
    let exp_all = (1u64 << exp_bits) - 1;
    if v.is_nan() {
        let payload = (b >> (52 - man_bits)) & ((1 << man_bits) - 1);
        return sign | (exp_all << man_bits) | payload | (1 << (man_bits - 1));
    }
    let e = ((b >> 52) & 0x7FF) as i64;
    if v.is_infinite() || e == 0 {
        // Infinity, or an `f64` subnormal (far below any half's range): zero.
        return if v.is_infinite() { sign | (exp_all << man_bits) } else { sign };
    }
    let m = (1u128 << 52) | (b & ((1 << 52) - 1)) as u128;
    let bias = (1i64 << (exp_bits - 1)) - 1;
    let et = e - 1023 + bias;
    if et >= exp_all as i64 {
        return sign | (exp_all << man_bits);
    }
    // Normal: drop the low `shift` bits. Subnormal: drop more, with no
    // implicit one in the result. A carry out of the mantissa bumps the
    // exponent (up to infinity), which is still the right answer.
    let (shift, high) = if et > 0 { (52 - man_bits, (et as u64) << man_bits) } else { (52 - man_bits + (1 - et) as u32, 0) };
    if shift >= 120 {
        return sign;
    }
    let mant = (m >> shift) as u64;
    let rem = m & ((1u128 << shift) - 1);
    let half = 1u128 << (shift - 1);
    let mant = if et > 0 { mant & ((1 << man_bits) - 1) } else { mant };
    let mut r = high | mant;
    if rem > half || (rem == half && r & 1 == 1) {
        r += 1;
    }
    sign | r
}

/// The value of an IEEE-754 bit pattern with `exp_bits` of exponent and
/// `man_bits` of mantissa (exact in `f64` for formats up to 32 bits). A
/// NaN's payload moves to the top of the `f64`'s, as widening does.
fn decode_to_f64(bits: u64, exp_bits: u32, man_bits: u32) -> f64 {
    let sign = if bits >> (exp_bits + man_bits) & 1 == 1 { -1.0 } else { 1.0 };
    let exp_all = (1u64 << exp_bits) - 1;
    let e = (bits >> man_bits) & exp_all;
    let m = bits & ((1 << man_bits) - 1);
    let bias = (1i32 << (exp_bits - 1)) - 1;
    let frac = m as f64 / (1u64 << man_bits) as f64;
    sign * if e == exp_all {
        if m == 0 {
            f64::INFINITY
        } else {
            return f64::from_bits(((bits >> (exp_bits + man_bits)) & 1) << 63 | 0x7FF << 52 | m << (52 - man_bits));
        }
    } else if e == 0 {
        frac * 2f64.powi(1 - bias)
    } else {
        (1.0 + frac) * 2f64.powi(e as i32 - bias)
    }
}

/// The built-in types, by their Vertex names (exception 2).
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum PrimTy {
    Int(IntTy),
    Uint(UintTy),
    Float(FloatTy),
    Bool,
    Char,
    /// `string`. Type lowering reads `&string` as Rust's `&str` and `string`
    /// alone as the `String` lang item.
    Str,
}

impl PrimTy {
    pub const ALL: [PrimTy; 19] = [
        PrimTy::Int(IntTy::Isize),
        PrimTy::Int(IntTy::I8),
        PrimTy::Int(IntTy::I16),
        PrimTy::Int(IntTy::I32),
        PrimTy::Int(IntTy::I64),
        PrimTy::Int(IntTy::I128),
        PrimTy::Uint(UintTy::Usize),
        PrimTy::Uint(UintTy::U8),
        PrimTy::Uint(UintTy::U16),
        PrimTy::Uint(UintTy::U32),
        PrimTy::Uint(UintTy::U64),
        PrimTy::Uint(UintTy::U128),
        PrimTy::Float(FloatTy::F16),
        PrimTy::Float(FloatTy::Bf16),
        PrimTy::Float(FloatTy::F32),
        PrimTy::Float(FloatTy::F64),
        PrimTy::Bool,
        PrimTy::Char,
        PrimTy::Str,
    ];

    pub fn name(self) -> Symbol {
        match self {
            PrimTy::Int(IntTy::Isize) => sym::int,
            PrimTy::Int(IntTy::I8) => sym::int8,
            PrimTy::Int(IntTy::I16) => sym::int16,
            PrimTy::Int(IntTy::I32) => sym::int32,
            PrimTy::Int(IntTy::I64) => sym::int64,
            PrimTy::Int(IntTy::I128) => sym::int128,
            PrimTy::Uint(UintTy::Usize) => sym::uint,
            PrimTy::Uint(UintTy::U8) => sym::uint8,
            PrimTy::Uint(UintTy::U16) => sym::uint16,
            PrimTy::Uint(UintTy::U32) => sym::uint32,
            PrimTy::Uint(UintTy::U64) => sym::uint64,
            PrimTy::Uint(UintTy::U128) => sym::uint128,
            PrimTy::Float(FloatTy::F16) => sym::float16,
            PrimTy::Float(FloatTy::Bf16) => sym::bfloat16,
            PrimTy::Float(FloatTy::F32) => sym::float32,
            PrimTy::Float(FloatTy::F64) => sym::float64,
            PrimTy::Bool => sym::bool,
            PrimTy::Char => sym::char,
            PrimTy::Str => sym::string,
        }
    }

    pub fn from_name(name: Symbol) -> Option<PrimTy> {
        PrimTy::ALL.into_iter().find(|p| p.name() == name)
    }

    /// Rust's name for the type, for diagnostics that compare with Rust.
    pub fn rust_name(self) -> &'static str {
        match self {
            PrimTy::Int(IntTy::Isize) => "isize",
            PrimTy::Int(IntTy::I8) => "i8",
            PrimTy::Int(IntTy::I16) => "i16",
            PrimTy::Int(IntTy::I32) => "i32",
            PrimTy::Int(IntTy::I64) => "i64",
            PrimTy::Int(IntTy::I128) => "i128",
            PrimTy::Uint(UintTy::Usize) => "usize",
            PrimTy::Uint(UintTy::U8) => "u8",
            PrimTy::Uint(UintTy::U16) => "u16",
            PrimTy::Uint(UintTy::U32) => "u32",
            PrimTy::Uint(UintTy::U64) => "u64",
            PrimTy::Uint(UintTy::U128) => "u128",
            PrimTy::Float(FloatTy::F16) => "f16",
            PrimTy::Float(FloatTy::Bf16) => "bf16",
            PrimTy::Float(FloatTy::F32) => "f32",
            PrimTy::Float(FloatTy::F64) => "f64",
            PrimTy::Bool => "bool",
            PrimTy::Char => "char",
            PrimTy::Str => "str",
        }
    }
}

/// What a path resolved to.
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum Res<Id = NodeId> {
    Def(DefKind, DefId),
    PrimTy(PrimTy),
    /// `Self` in a trait.
    SelfTyParam { trait_: DefId },
    /// `Self` in an impl: the impl's self type.
    SelfTyAlias { alias_to: DefId },
    /// `Self` as a constructor, in an impl of a tuple or unit struct.
    SelfCtor(DefId),
    /// A local binding: its pattern's id.
    Local(Id),
    /// A built-in call (`println`, `format`, `assert`, …), exception 12.
    Builtin(Symbol),
    /// A built-in type that isn't primitive: `cstring` and the C types
    /// (`c_int`, …). Lowering maps them to library types for the target.
    BuiltinTy(Symbol),
    /// Resolution failed and was reported.
    Err,
}

impl<Id> Res<Id> {
    /// The same resolution with locals' ids converted.
    pub fn map_id<R>(self, f: impl FnOnce(Id) -> R) -> Res<R> {
        match self {
            Res::Def(k, d) => Res::Def(k, d),
            Res::PrimTy(p) => Res::PrimTy(p),
            Res::SelfTyParam { trait_ } => Res::SelfTyParam { trait_ },
            Res::SelfTyAlias { alias_to } => Res::SelfTyAlias { alias_to },
            Res::SelfCtor(d) => Res::SelfCtor(d),
            Res::Local(id) => Res::Local(f(id)),
            Res::Builtin(s) => Res::Builtin(s),
            Res::BuiltinTy(s) => Res::BuiltinTy(s),
            Res::Err => Res::Err,
        }
    }

    pub fn def_id(&self) -> Option<DefId> {
        match *self {
            Res::Def(_, id) => Some(id),
            _ => None,
        }
    }

    pub fn descr(&self) -> &'static str {
        match self {
            Res::Def(kind, _) => kind.descr(),
            Res::PrimTy(_) => "builtin type",
            Res::SelfTyParam { .. } | Res::SelfTyAlias { .. } => "self type",
            Res::SelfCtor(_) => "self constructor",
            Res::Local(_) => "local variable",
            Res::Builtin(_) => "built-in",
            Res::BuiltinTy(_) => "builtin type",
            Res::Err => "unresolved item",
        }
    }

    pub fn ns(&self) -> Option<Namespace> {
        match self {
            Res::Def(kind, _) => kind.ns(),
            Res::PrimTy(_) | Res::SelfTyParam { .. } | Res::SelfTyAlias { .. } | Res::BuiltinTy(_) => {
                Some(Namespace::TypeNS)
            }
            Res::SelfCtor(_) | Res::Local(_) | Res::Builtin(_) => Some(Namespace::ValueNS),
            Res::Err => None,
        }
    }
}

/// A path's resolution and how many of its trailing segments it didn't
/// cover. `Task.New` gives `Task` with 1 unresolved segment (an associated
/// item, found by type checking); `self.items.Push` gives the local `self`
/// with 2 (a field, then a method), exception 7.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct PartialRes {
    pub base_res: Res,
    pub unresolved_segments: usize,
}

impl PartialRes {
    pub fn new(base_res: Res) -> PartialRes {
        PartialRes { base_res, unresolved_segments: 0 }
    }

    pub fn with_unresolved_segments(base_res: Res, unresolved_segments: usize) -> PartialRes {
        PartialRes { base_res, unresolved_segments }
    }

    /// The resolution, if the path resolved completely.
    pub fn full_res(&self) -> Option<Res> {
        (self.unresolved_segments == 0).then_some(self.base_res)
    }
}

/// What a lifetime names (exception 13).
#[derive(Clone, Copy, PartialEq, Eq, Hash, Debug)]
pub enum LifetimeRes {
    /// A lifetime parameter: `src` in `struct S<src>`.
    Param(DefId),
    /// `static`
    Static,
    /// Resolution failed and was reported.
    Err,
}

impl fmt::Display for PrimTy {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.name().as_str())
    }
}

#[cfg(test)]
mod float_tests {
    use super::FloatTy;

    /// Every `float16` and `bfloat16` bit pattern decodes and re-encodes to
    /// itself (a signaling NaN comes back quiet), and halfway cases round
    /// to even.
    #[test]
    fn half_formats_round_trip() {
        for t in [FloatTy::F16, FloatTy::Bf16] {
            for bits in 0..=u16::MAX as u128 {
                let v = t.f64_from_bits(bits);
                if v.is_nan() {
                    let quiet = 1 << (if t == FloatTy::F16 { 9 } else { 6 });
                    assert_eq!(t.bits_from_f64(v), bits | quiet, "{t:?} NaN {bits:#06x}");
                } else {
                    assert_eq!(t.bits_from_f64(v), bits, "{t:?} {bits:#06x} = {v}");
                }
            }
        }
        // 1 + 2^-11 is halfway between 1 and the next float16: ties to even (1).
        assert_eq!(FloatTy::F16.bits_from_f64(1.0 + 2f64.powi(-11)), 0x3C00);
        // 1 + 3 * 2^-11 is halfway between two: ties to the even one above.
        assert_eq!(FloatTy::F16.bits_from_f64(1.0 + 3.0 * 2f64.powi(-11)), 0x3C02);
        assert_eq!(FloatTy::F16.bits_from_f64(65504.0), 0x7BFF);
        assert_eq!(FloatTy::F16.bits_from_f64(65520.0), 0x7C00);
        assert_eq!(FloatTy::F16.bits_from_f64(-2f64.powi(-24)), 0x8001);
        assert_eq!(FloatTy::F16.bits_from_f64(2f64.powi(-25)), 0x0000);
        assert_eq!(FloatTy::Bf16.bits_from_f64(1.0), 0x3F80);
        assert_eq!(FloatTy::Bf16.bits_from_f64(3.0e38), 0x7F62);
        assert_eq!(FloatTy::F16.round(0.1), 0.0999755859375);
    }
}
