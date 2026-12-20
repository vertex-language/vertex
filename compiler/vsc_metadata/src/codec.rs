//! How each type in metadata is written and read (rustc's `Encodable` and
//! `Decodable` impls, written out: vsc has no derive for them).
//!
//! [`Enc`] writes a value through an [`EncodeContext`], which turns symbols,
//! definitions and spans into crate-independent numbers. [`Dec`] reads it
//! back through a [`DecodeContext`], interning types in the `TyCtxt`.

use vsc_abi::{Align, Integer, IntegerType, ReprFlags, ReprOptions};
use vsc_ast::Mutability;
use vsc_hir::def::{CtorKind, CtorOf, DefKind, FloatTy, IntTy, Namespace, PrimTy, Res, UintTy};
use vsc_index::IndexVec;
use vsc_middle::middle::codegen_fn_attrs::{CodegenFnAttrFlags, CodegenFnAttrs, InlineAttr, Linkage, OptimizeAttr};
use vsc_middle::mir::*;
use vsc_middle::thir::PointerCoercion;
use vsc_middle::ty::*;
use vsc_span::def_id::DefId;
use vsc_span::{Span, Symbol};

use crate::decoder::DecodeContext;
use crate::encoder::EncodeContext;

pub(crate) trait Enc<'tcx> {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>);
}

pub(crate) trait Dec<'a, 'tcx>: Sized {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self;
}

// ---------------------------------------------------------------------------
// Building blocks
// ---------------------------------------------------------------------------

macro_rules! int {
    ($($t:ty => $m:ident),*) => {$(
        impl<'tcx> Enc<'tcx> for $t {
            fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
                e.opaque.$m(*self);
            }
        }
        impl<'a, 'tcx> Dec<'a, 'tcx> for $t {
            fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
                d.opaque.$m()
            }
        }
    )*};
}
int!(u8 => u8, u32 => u32, u64 => u64, u128 => u128, usize => usize, bool => bool, i128 => i128);

impl<'tcx> Enc<'tcx> for String {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        e.opaque.str(self);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for String {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        d.opaque.str().to_string()
    }
}

impl<'tcx> Enc<'tcx> for Symbol {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        e.symbol(*self);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for Symbol {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        d.symbol()
    }
}

impl<'tcx> Enc<'tcx> for DefId {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        e.def_id(*self);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for DefId {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        d.def_id()
    }
}

impl<'tcx> Enc<'tcx> for Span {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        e.span(*self);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for Span {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        d.span()
    }
}

impl<'tcx, T: Enc<'tcx>> Enc<'tcx> for Option<T> {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        match self {
            None => e.opaque.u8(0),
            Some(v) => {
                e.opaque.u8(1);
                v.enc(e);
            }
        }
    }
}
impl<'a, 'tcx, T: Dec<'a, 'tcx>> Dec<'a, 'tcx> for Option<T> {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        match d.opaque.u8() {
            0 => None,
            _ => Some(T::dec(d)),
        }
    }
}

impl<'tcx, T: Enc<'tcx>> Enc<'tcx> for [T] {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        e.opaque.usize(self.len());
        for v in self {
            v.enc(e);
        }
    }
}
impl<'tcx, T: Enc<'tcx>> Enc<'tcx> for Vec<T> {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.as_slice().enc(e);
    }
}
impl<'a, 'tcx, T: Dec<'a, 'tcx>> Dec<'a, 'tcx> for Vec<T> {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        let n = d.opaque.usize();
        (0..n).map(|_| T::dec(d)).collect()
    }
}

impl<'tcx, T: Enc<'tcx>> Enc<'tcx> for Box<T> {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        (**self).enc(e);
    }
}
impl<'a, 'tcx, T: Dec<'a, 'tcx>> Dec<'a, 'tcx> for Box<T> {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        Box::new(T::dec(d))
    }
}

impl<'tcx, A: Enc<'tcx>, B: Enc<'tcx>> Enc<'tcx> for (A, B) {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.0.enc(e);
        self.1.enc(e);
    }
}
impl<'a, 'tcx, A: Dec<'a, 'tcx>, B: Dec<'a, 'tcx>> Dec<'a, 'tcx> for (A, B) {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        let a = A::dec(d);
        (a, B::dec(d))
    }
}

impl<'tcx, I: vsc_index::Idx, T: Enc<'tcx>> Enc<'tcx> for IndexVec<I, T> {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.raw.enc(e);
    }
}
impl<'a, 'tcx, I: vsc_index::Idx, T: Dec<'a, 'tcx>> Dec<'a, 'tcx> for IndexVec<I, T> {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        IndexVec::from_raw(Vec::dec(d))
    }
}

/// A struct, field by field.
macro_rules! structs {
    ($($name:ident $(<$lt:lifetime>)? { $($field:ident),* $(,)? })*) => {$(
        impl<'tcx> Enc<'tcx> for $name $(<$lt>)? {
            fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
                $(self.$field.enc(e);)*
            }
        }
        impl<'a, 'tcx> Dec<'a, 'tcx> for $name $(<$lt>)? {
            fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
                $name { $($field: Dec::dec(d),)* }
            }
        }
    )*};
}

/// A field-less enum, by variant number.
macro_rules! fieldless {
    ($($name:ident { $($variant:ident),* $(,)? })*) => {$(
        impl<'tcx> Enc<'tcx> for $name {
            fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
                let all = [$($name::$variant),*];
                let i = all.iter().position(|v| v == self).unwrap();
                e.opaque.u8(i as u8);
            }
        }
        impl<'a, 'tcx> Dec<'a, 'tcx> for $name {
            fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
                let all = [$($name::$variant),*];
                all[d.opaque.u8() as usize]
            }
        }
    )*};
}

/// An enum with data: each arm is `Variant(fields…)` or `Variant { fields… }`.
macro_rules! enums {
    ($($name:ident $(<$lt:lifetime>)? {
        $($variant:ident $( ( $($tf:ident),* ) )? $( { $($sf:ident),* } )?),* $(,)?
    })*) => {$(
        impl<'tcx> Enc<'tcx> for $name $(<$lt>)? {
            #[allow(unused_variables, unused_assignments, irrefutable_let_patterns)]
            fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
                let mut tag = 0u8;
                $(
                    if let $name::$variant $( ( $($tf),* ) )? $( { $($sf),* } )? = self {
                        e.opaque.u8(tag);
                        $($($tf.enc(e);)*)?
                        $($($sf.enc(e);)*)?
                        return;
                    }
                    tag += 1;
                )*
                unreachable!()
            }
        }
        impl<'a, 'tcx> Dec<'a, 'tcx> for $name $(<$lt>)? {
            #[allow(unused_assignments)]
            fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
                let tag = d.opaque.u8();
                let mut i = 0u8;
                $(
                    if tag == i {
                        return $name::$variant $( ( $({ let $tf = Dec::dec(d); $tf }),* ) )? $( { $($sf: Dec::dec(d)),* } )?;
                    }
                    i += 1;
                )*
                panic!("bad tag {tag} for {} in metadata", stringify!($name))
            }
        }
    )*};
}

// ---------------------------------------------------------------------------
// Definitions and names
// ---------------------------------------------------------------------------

fieldless! {
    Mutability { Not, Mut }
    CtorOf { Struct, Variant }
    CtorKind { Fn, Const }
    Namespace { TypeNS, ValueNS }
    IntTy { Isize, I8, I16, I32, I64, I128 }
    UintTy { Usize, U8, U16, U32, U64, U128 }
    FloatTy { F32, F64, F16, Bf16 }
}

enums! {
    DefKind {
        Mod, Struct, Class, Union, Enum, Variant, Trait, TyAlias, ForeignTy, TyParam, LifetimeParam, AssocTy,
        Fn, Const, ConstParam, Static { mutability }, Ctor(of, kind), AssocFn, AssocConst,
        Impl { of_trait }, ForeignMod, GlobalAsm, Macro, Field, Closure, Coroutine, OpaqueTy, AnonConst, InlineConst,
    }
    PrimTy { Int(i), Uint(u), Float(f), Bool, Char, Str }
}

/// Only what a module's names can hold: never a local variable.
impl<'tcx> Enc<'tcx> for Res {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        match *self {
            Res::Def(kind, def) => {
                e.opaque.u8(0);
                kind.enc(e);
                def.enc(e);
            }
            Res::PrimTy(p) => {
                e.opaque.u8(1);
                p.enc(e);
            }
            Res::SelfTyParam { trait_ } => {
                e.opaque.u8(2);
                trait_.enc(e);
            }
            Res::SelfTyAlias { alias_to } => {
                e.opaque.u8(3);
                alias_to.enc(e);
            }
            Res::SelfCtor(d) => {
                e.opaque.u8(4);
                d.enc(e);
            }
            Res::Builtin(s) => {
                e.opaque.u8(5);
                s.enc(e);
            }
            Res::BuiltinTy(s) => {
                e.opaque.u8(6);
                s.enc(e);
            }
            Res::Local(_) | Res::Err => e.opaque.u8(7),
        }
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for Res {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        match d.opaque.u8() {
            0 => {
                let kind = DefKind::dec(d);
                Res::Def(kind, DefId::dec(d))
            }
            1 => Res::PrimTy(PrimTy::dec(d)),
            2 => Res::SelfTyParam { trait_: DefId::dec(d) },
            3 => Res::SelfTyAlias { alias_to: DefId::dec(d) },
            4 => Res::SelfCtor(DefId::dec(d)),
            5 => Res::Builtin(Symbol::dec(d)),
            6 => Res::BuiltinTy(Symbol::dec(d)),
            _ => Res::Err,
        }
    }
}

// ---------------------------------------------------------------------------
// Types
// ---------------------------------------------------------------------------

impl<'tcx> Enc<'tcx> for Ty<'tcx> {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        // A type seen before is a back-reference to where it was written.
        if let Some(&pos) = e.ty_shorthands.get(self) {
            e.opaque.u8(SHORTHAND);
            e.opaque.usize(pos);
            return;
        }
        let pos = e.opaque.position();
        self.kind().enc(e);
        e.ty_shorthands.insert(*self, pos);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for Ty<'tcx> {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        let start = d.opaque.position();
        if d.peek_u8() == SHORTHAND {
            d.opaque.u8();
            let pos = d.opaque.usize();
            return d.ty_at(pos);
        }
        let kind = TyKind::dec(d);
        let ty = d.tcx().mk_ty(kind);
        d.remember_ty(start, ty);
        ty
    }
}

/// The tag of a back-reference; `TyKind` has fewer variants than this.
const SHORTHAND: u8 = 0xff;

impl<'tcx> Enc<'tcx> for AdtDef<'tcx> {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.did().enc(e);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for AdtDef<'tcx> {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        let did = DefId::dec(d);
        d.tcx().adt_def(did)
    }
}

impl<'tcx> Enc<'tcx> for Region<'tcx> {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.kind().enc(e);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for Region<'tcx> {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        let kind = RegionKind::dec(d);
        d.tcx().mk_region(kind)
    }
}

impl<'tcx> Enc<'tcx> for Const<'tcx> {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.kind().enc(e);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for Const<'tcx> {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        let kind = ConstKind::dec(d);
        d.tcx().mk_const(kind)
    }
}

/// Interned slices, by the function that interns them.
macro_rules! interned_slices {
    ($($t:ty => $mk:ident),*) => {$(
        impl<'tcx> Enc<'tcx> for &'tcx [$t] {
            fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
                (**self).enc(e);
            }
        }
        impl<'a, 'tcx> Dec<'a, 'tcx> for &'tcx [$t] {
            fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
                let v: Vec<$t> = Vec::dec(d);
                d.tcx().$mk(&v)
            }
        }
    )*};
}
interned_slices!(
    GenericArg<'tcx> => mk_args,
    Ty<'tcx> => mk_type_list,
    ExistentialPredicate<'tcx> => mk_existentials,
    BoundVar => mk_bound_vars
);

impl<'tcx> Enc<'tcx> for &'tcx [(Clause<'tcx>, Span)] {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        (**self).enc(e);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for &'tcx [(Clause<'tcx>, Span)] {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        let v = Vec::dec(d);
        d.tcx().alloc_clauses(v)
    }
}

impl<'tcx> Enc<'tcx> for &'tcx [u8] {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        e.opaque.bytes(self);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for &'tcx [u8] {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        let b = d.opaque.bytes().to_vec();
        d.tcx().alloc_bytes(b)
    }
}

enums! {
    TyKind<'tcx> {
        Bool, Char, Int(i), Uint(u), Float(f), Str, Adt(def, args), Foreign(def), Array(ty, len), Slice(ty),
        RawPtr(ty, m), Ref(r, ty, m), FnDef(def, args), FnPtr(sig), Dynamic(preds, r), Closure(def, args),
        Coroutine(def, args), Opaque(def, args), Never, Tuple(tys), Alias(a), Param(p), Infer(i), Error,
    }
    InferTy { TyVar(v), IntVar(v), FloatVar(v), Fresh(v) }
    RegionKind { ReEarlyParam(p), ReBound(db, br), ReStatic, ReErased, ReError }
    ConstKind<'tcx> { Param(p), Value(ty, bits), Unevaluated(def, args), Infer(v), Error }
    GenericArg<'tcx> { Region(r), Type(t), Const(c) }
    ExistentialPredicate<'tcx> { Trait { def_id, args }, Projection { def_id, args, term } }
    Clause<'tcx> { Trait(t), Projection(a, ty), TypeOutlives(ty, r), RegionOutlives(a, b) }
    AssocKind { Const, Fn { has_self }, Type }
    GenericParamDefKind { Lifetime, Type { has_default, synthetic }, Const { has_default } }
}

fieldless! {
    Safety { Safe, Unsafe }
    AdtKind { Struct, Union, Enum }
}

structs! {
    ParamTy { index, name }
    AliasTy<'tcx> { def_id, args }
    EarlyParamRegion { index, name }
    BoundRegion { var }
    BoundVar { name }
    FnSig<'tcx> { inputs_and_output, c_variadic, safety, abi }
    ParamConst { index, name }
    TraitRef<'tcx> { def_id, args }
    GenericPredicates<'tcx> { parent, predicates }
    AssocItem { def_id, name, kind, container }
    GenericParamDef { name, def_id, index, kind }
    AdtDefData { did, kind, is_class, variants }
    VariantDef { def_id, ctor, name, discr, fields }
    FieldDef { did, name, is_var, is_weak }
}

impl<'tcx> Enc<'tcx> for DebruijnIndex {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        e.opaque.u32(self.0);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for DebruijnIndex {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        DebruijnIndex(d.opaque.u32())
    }
}

impl<'tcx, T: Enc<'tcx>> Enc<'tcx> for Binder<'tcx, T> {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.value.enc(e);
        self.bound_vars.enc(e);
    }
}
impl<'a, 'tcx, T: Dec<'a, 'tcx>> Dec<'a, 'tcx> for Binder<'tcx, T> {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        let value = T::dec(d);
        Binder { value, bound_vars: Dec::dec(d) }
    }
}

impl<'tcx> Enc<'tcx> for Generics {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.parent.enc(e);
        self.parent_count.enc(e);
        self.own_params.enc(e);
        let mut index: Vec<(DefId, u32)> = self.param_def_id_to_index.iter().map(|(&d, &i)| (d, i)).collect();
        index.sort_by_key(|&(_, i)| i);
        index.enc(e);
        self.has_self.enc(e);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for Generics {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        let parent = Dec::dec(d);
        let parent_count = Dec::dec(d);
        let own_params: Vec<GenericParamDef> = Dec::dec(d);
        let index: Vec<(DefId, u32)> = Dec::dec(d);
        let param_def_id_to_index = index.into_iter().collect();
        let has_self = Dec::dec(d);
        Generics { parent, parent_count, own_params, param_def_id_to_index, has_self }
    }
}

// ---------------------------------------------------------------------------
// Representation and codegen attributes
// ---------------------------------------------------------------------------

fieldless! {
    Integer { I8, I16, I32, I64, I128 }
    InlineAttr { None, Hint, Always, Never }
    OptimizeAttr { Default, Speed, Size, DoNotOptimize }
    Linkage { External, AvailableExternally, LinkOnceAny, LinkOnceODR, WeakAny, WeakODR, Internal, Common, ExternalWeak }
}

enums! {
    IntegerType { Pointer(signed), Fixed(i, signed) }
}

impl<'tcx> Enc<'tcx> for Align {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        e.opaque.u64(self.bytes());
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for Align {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        Align::from_bytes(d.opaque.u64()).expect("alignments in metadata are valid")
    }
}

impl<'tcx> Enc<'tcx> for ReprOptions {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.int.enc(e);
        self.align.enc(e);
        self.pack.enc(e);
        e.opaque.u8(self.flags.bits());
        self.field_shuffle_seed.enc(e);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for ReprOptions {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        ReprOptions {
            int: Dec::dec(d),
            align: Dec::dec(d),
            pack: Dec::dec(d),
            flags: ReprFlags::from_bits(d.opaque.u8()),
            field_shuffle_seed: Dec::dec(d),
        }
    }
}

impl<'tcx> Enc<'tcx> for CodegenFnAttrs {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        e.opaque.u32(self.flags.bits());
        self.inline.enc(e);
        self.optimize.enc(e);
        self.symbol_name.enc(e);
        self.link_section.enc(e);
        self.linkage.enc(e);
        self.import_linkage.enc(e);
        self.target_features.enc(e);
        e.opaque.u32(self.group_size);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for CodegenFnAttrs {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        CodegenFnAttrs {
            flags: CodegenFnAttrFlags::from_bits(d.opaque.u32()),
            inline: Dec::dec(d),
            optimize: Dec::dec(d),
            symbol_name: Dec::dec(d),
            link_section: Dec::dec(d),
            linkage: Dec::dec(d),
            import_linkage: Dec::dec(d),
            target_features: Dec::dec(d),
            group_size: d.opaque.u32(),
        }
    }
}

// ---------------------------------------------------------------------------
// MIR
// ---------------------------------------------------------------------------

impl<'tcx> Enc<'tcx> for Local {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        e.opaque.u32(self.as_u32());
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for Local {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        Local::from_u32(d.opaque.u32())
    }
}
impl<'tcx> Enc<'tcx> for BasicBlock {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        e.opaque.u32(self.as_u32());
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for BasicBlock {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        BasicBlock::from_u32(d.opaque.u32())
    }
}

impl<'tcx> Enc<'tcx> for Promoted<'tcx> {
    fn enc(&self, e: &mut EncodeContext<'_, 'tcx>) {
        self.0.enc(e);
    }
}
impl<'a, 'tcx> Dec<'a, 'tcx> for Promoted<'tcx> {
    fn dec(d: &mut DecodeContext<'a, 'tcx>) -> Self {
        let body = Body::dec(d);
        Promoted(d.tcx().alloc_mir(body))
    }
}

fieldless! {
    BinOp { Add, Sub, Mul, Div, Rem, BitXor, BitAnd, BitOr, Shl, Shr, Eq, Lt, Le, Ne, Ge, Gt, Offset }
    UnOp { Not, Neg }
    BorrowKind { Shared, Mut }
    PointerCoercion { Unsize, ReifyFnPointer, ToFunc }
}

structs! {
    Body<'tcx> { source, basic_blocks, local_decls, arg_count, var_debug_info, span }
    LocalDecl<'tcx> { mutability, ty, span, kind }
    BasicBlockData<'tcx> { statements, terminator }
    Statement<'tcx> { span, kind }
    Terminator<'tcx> { span, kind }
    SwitchTargets { values, otherwise }
    Place<'tcx> { local, projection }
    ConstOperand<'tcx> { span, ty, value }
    CoroutineLayout<'tcx> { variant_fields, has_self_borrows }
    AsmInfo { template, options, clobber_abi, operands }
    AsmOperandInfo { reg, explicit, late, input, output, writes }
}

enums! {
    LocalKind { ReturnPointer, Arg, UserVar(name), Temp }
    StatementKind<'tcx> { Assign(a), SetDiscriminant { place, variant_index }, StorageLive(l), StorageDead(l), Nop }
    UnwindAction { Continue, Unreachable, Terminate, Cleanup(bb) }
    AssertKind<'tcx> {
        BoundsCheck { len, index }, Overflow(op, a, b), DivisionByZero(a), RemainderByZero(a),
    }
    TerminatorKind<'tcx> {
        Goto { target }, SwitchInt { discr, targets }, Return, Unreachable,
        Call { func, args, destination, target, fn_span }, Assert { cond, expected, msg, target },
        Drop { place, target, unwind }, InlineAsm { operands, outputs, info, target },
        Yield { value, resume, resume_arg, drop },
    }
    PlaceElem<'tcx> {
        Deref, Field(i, ty), Index(l), ConstantIndex { offset, min_length, from_end },
        Subslice { from, to, from_end }, Downcast(v),
    }
    Operand<'tcx> { Copy(p), Move(p), Constant(c) }
    ConstValue<'tcx> { Scalar(bits), ZeroSized, Str(s), ByteStr(b), Unevaluated(def, args), Promoted(p), StaticRef(def), Ty(c) }
    CastKind {
        IntToInt, IntToFloat, FloatToInt, FloatToFloat, PtrToPtr, PointerExposeProvenance,
        PointerWithExposedProvenance, PointerCoercion(c),
    }
    AggregateKind<'tcx> {
        Array(ty), Tuple, Adt { def_id, variant_index, args, active_field }, Closure(def, args), Coroutine(def, args),
    }
    Rvalue<'tcx> {
        Use(o), Repeat(o, c), Ref(k, p), RawPtr(m, p), Len(p), Cast(k, o, ty), BinaryOp(op, ops),
        CheckedBinaryOp(op, ops), UnaryOp(op, o), Discriminant(p), Aggregate(k, ops), ClassNew(o),
    }
}
