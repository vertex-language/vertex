//! Library functions the interpreter carries out itself: those marked
//! `@intrinsic("name")`, and the lang items for printing, formatting,
//! panicking and building vectors. Until `library/` can be built, these
//! stand in for code that will call the operating system or manage memory.

use std::rc::Rc;

use vsc_hir::LangItem;
use vsc_middle::ty::{GenericArg, GenericArgsRef, Ty};
use vsc_span::def_id::DefId;

use super::*;

impl<'a, 'tcx> Interpreter<'a, 'tcx> {
    /// Runs `def` natively if it's an intrinsic; `None` if it isn't.
    pub fn call_intrinsic(&mut self, def: DefId, args: GenericArgsRef<'tcx>, vals: &[Value<'tcx>]) -> InterpResult<Option<Value<'tcx>>> {
        if let Some(item) = self.tcx.lang_items().from_def_id(def) {
            if let Some(v) = self.lang_item(item, args, vals)? {
                return Ok(Some(v));
            }
        }
        let Some(name) = self.intrinsic_name(def) else { return Ok(None) };
        let ty_arg = |i: usize| -> Option<Ty<'tcx>> {
            args.iter().filter_map(|a| if let GenericArg::Type(t) = a { Some(*t) } else { None }).nth(i)
        };
        let last_ty = args.iter().rev().find_map(|a| if let GenericArg::Type(t) = a { Some(*t) } else { None });
        let v = match name.as_str() {
            "format_new_const" => {
                let pieces = self.read_str_slice(&vals[0])?;
                Value::FmtArgs(Rc::new(FmtArgs { pieces, args: Vec::new(), placeholders: None }))
            }
            "format_new_v1" | "format_new_v1_formatted" => {
                let pieces = self.read_str_slice(&vals[0])?;
                let args = self.read_slice(&vals[1])?.into_iter().map(|a| match a {
                    Value::FmtArg(f) => Ok(f),
                    _ => self.ub("a format argument that isn't one"),
                });
                let args = args.collect::<InterpResult<Vec<_>>>()?;
                let placeholders = if name.as_str() == "format_new_v1_formatted" {
                    let ps = self.read_slice(&vals[2])?.into_iter().map(|p| match p {
                        Value::Placeholder(p) => Ok(p),
                        _ => self.ub("a placeholder that isn't one"),
                    });
                    Some(ps.collect::<InterpResult<Vec<_>>>()?)
                } else {
                    None
                };
                Value::FmtArgs(Rc::new(FmtArgs { pieces, args, placeholders }))
            }
            n if n.starts_with("format_arg_") => {
                let trait_ = match &n["format_arg_".len()..] {
                    "display" => FmtTrait::Display,
                    "debug" => FmtTrait::Debug,
                    "lower_exp" => FmtTrait::LowerExp,
                    "upper_exp" => FmtTrait::UpperExp,
                    "octal" => FmtTrait::Octal,
                    "pointer" => FmtTrait::Pointer,
                    "binary" => FmtTrait::Binary,
                    "lower_hex" => FmtTrait::LowerHex,
                    "upper_hex" => FmtTrait::UpperHex,
                    _ => FmtTrait::Usize,
                };
                let ty = if trait_ == FmtTrait::Usize { self.tcx.types.usize } else { last_ty.unwrap_or(self.tcx.types.error) };
                Value::FmtArg(Rc::new(FmtArg { trait_, value: vals[0].clone(), ty }))
            }
            "format_placeholder_new" => {
                let count = |v: &Value<'tcx>| -> InterpResult<Count> {
                    match v {
                        Value::Adt { variant: 0, fields } => Ok(Count::Is(self.as_usize(&fields[0])?)),
                        Value::Adt { variant: 1, fields } => Ok(Count::Param(self.as_usize(&fields[0])?)),
                        _ => Ok(Count::Implied),
                    }
                };
                let align = match &vals[2] {
                    Value::Adt { variant, .. } => *variant as u8,
                    _ => 3,
                };
                let fill = match &vals[1] {
                    Value::Char(c) => *c,
                    _ => ' ',
                };
                Value::Placeholder(Placeholder {
                    position: self.as_usize(&vals[0])?,
                    fill,
                    align,
                    flags: self.as_usize(&vals[3])? as u32,
                    precision: count(&vals[4])?,
                    width: count(&vals[5])?,
                })
            }
            "vec_len" => {
                let v = self.read(&self.deref_value(&vals[0])?)?;
                match v {
                    Value::Vec(xs) => self.usize(xs.len()),
                    _ => return self.ub("`len` of a value that isn't a vector"),
                }
            }
            "vec_push" => {
                let loc = self.deref_value(&vals[0])?;
                let mut v = self.read(&loc)?;
                let Value::Vec(xs) = &mut v else { return self.ub("`push` onto a value that isn't a vector") };
                xs.push(vals[1].clone());
                self.write(&loc, v)?;
                Value::unit()
            }
            "vec_pop" => {
                let loc = self.deref_value(&vals[0])?;
                let mut v = self.read(&loc)?;
                let Value::Vec(xs) = &mut v else { return self.ub("`pop` from a value that isn't a vector") };
                let popped = xs.pop();
                self.write(&loc, v)?;
                self.option(popped)
            }
            "vec_index" | "vec_index_mut" => {
                // A pointer to the element, after Rust's bounds check.
                let loc = self.deref_value(&vals[0])?;
                let len = match self.read(&loc)? {
                    Value::Vec(xs) => xs.len(),
                    _ => return self.ub("indexing a value that isn't a vector"),
                };
                let i = self.as_usize(&vals[1])?;
                if i >= len {
                    return self.panic(format!("index out of bounds: the len is {len} but the index is {i}"));
                }
                let mut path = loc.path.clone();
                path.push(i);
                Value::Ptr(Pointer { alloc: loc.alloc, path })
            }
            "read_via_copy" | "volatile_load" => {
                let loc = self.deref_value(&vals[0])?;
                self.read(&loc)?
            }
            "write_via_move" | "volatile_store" => {
                let loc = self.deref_value(&vals[0])?;
                self.write(&loc, vals[1].clone())?;
                Value::unit()
            }
            // A `&string` is its bytes' slice here, as natively.
            "str_as_bytes" | "str_from_bytes" => vals[0].clone(),
            // A slice's first element: its array, one step in.
            "slice_as_ptr" => match &vals[0] {
                Value::SlicePtr { array, start, .. } => {
                    let mut path = array.path.clone();
                    path.push(*start);
                    Value::Ptr(Pointer { alloc: array.alloc, path })
                }
                _ => return self.ub("`asPtr` of a value that isn't a slice"),
            },
            // A pointer to an array element and a length make a slice of it.
            "slice_from_raw_parts" => match &vals[0] {
                Value::Ptr(p) if !p.path.is_empty() => {
                    let mut path = p.path.clone();
                    let start = path.pop().unwrap();
                    Value::SlicePtr { array: Pointer { alloc: p.alloc, path }, start, len: self.as_usize(&vals[1])? }
                }
                _ => return self.ub("`fromRawParts` of a pointer that isn't into an array"),
            },
            // Every pointer the interpreter makes points somewhere.
            "ptr_is_null" => Value::Bool(match &vals[0] {
                Value::Int(i) => i.bits == 0,
                _ => false,
            }),
            // An element pointer moves along its array.
            "ptr_add" => match &vals[0] {
                Value::Ptr(p) if !p.path.is_empty() => {
                    let mut path = p.path.clone();
                    *path.last_mut().unwrap() += self.as_usize(&vals[1])?;
                    Value::Ptr(Pointer { alloc: p.alloc, path })
                }
                _ => return self.ub("pointer arithmetic outside an array"),
            },
            // `Location.caller()`, called from the current frame.
            "caller_location" => {
                let span = self.caller_span();
                self.caller_location_value(span)
            }
            "slice_len" => match &vals[0] {
                Value::SlicePtr { len, .. } => self.usize(*len),
                _ => return self.ub("`sliceLen` of a value that isn't a slice"),
            },
            "range_next" => {
                // `Range { start, end }`: yields `start` and moves it on.
                let loc = self.deref_value(&vals[0])?;
                let Value::Adt { fields, .. } = self.read(&loc)? else { return self.ub("`next` of a value that isn't a range") };
                let (Value::Int(start), Value::Int(end)) = (&fields[0], &fields[1]) else {
                    return self.unsupported("iterating a range of a type other than an integer");
                };
                if start.to_i128() < end.to_i128() {
                    let next = Int::from_bits(start.bits.wrapping_add(1), start.size, start.signed);
                    let mut start_loc = loc.clone();
                    start_loc.path.push(0);
                    self.write(&start_loc, Value::Int(next))?;
                    self.option(Some(Value::Int(*start)))
                } else {
                    self.option(None)
                }
            }
            "range_inclusive_next" => {
                // `RangeInclusive { start, end, exhausted }`: yields `start`
                // until it passes `end`; `exhausted` marks that `end` was
                // yielded, as in Rust, so `0..=MAX` ends without overflow.
                let loc = self.deref_value(&vals[0])?;
                let Value::Adt { fields, .. } = self.read(&loc)? else { return self.ub("`next` of a value that isn't a range") };
                let (Value::Int(start), Value::Int(end), Value::Bool(exhausted)) = (&fields[0], &fields[1], &fields[2]) else {
                    return self.unsupported("iterating a range of a type other than an integer");
                };
                if *exhausted || start.to_i128() > end.to_i128() {
                    self.option(None)
                } else {
                    let (field, value) = if start.to_i128() < end.to_i128() {
                        (0, Value::Int(Int::from_bits(start.bits.wrapping_add(1), start.size, start.signed)))
                    } else {
                        (2, Value::Bool(true))
                    };
                    let mut field_loc = loc.clone();
                    field_loc.path.push(field);
                    self.write(&field_loc, value)?;
                    self.option(Some(Value::Int(*start)))
                }
            }
            "type_id" => {
                let Some(ty) = ty_arg(0) else {
                    return self.ub("`type_id` missing type argument");
                };
                let id = self.tcx.type_id_hash(ty);
                Value::Int(Int::from_bits(id, 128, false))
            }
            "discriminant_value" => {
                let Some(ty) = ty_arg(0) else {
                    return self.ub("`discriminant_value` missing type argument");
                };
                let bits: u128 = if let Some(arg) = vals.first() {
                    let loc = self.deref_value(arg)?;
                    let v = self.read(&loc)?;
                    if let (TyKind::Adt(adt, _), Value::Adt { variant, .. }) = (ty.kind(), v) {
                        vsc_mir_build::builder::discriminant_value(self.tcx, *adt, variant) as u128
                    } else {
                        0
                    }
                } else {
                    0
                };
                Value::Int(Int::from_bits(bits, 64, false))
            }
            "size_of" => {
                let Some(ty) = ty_arg(0) else {
                    return self.ub("`size_of` missing type argument");
                };
                let Ok(layout) = self.tcx.layout_of(ty) else {
                    return self.ub("`size_of` on type without layout");
                };
                self.usize(layout.size.bytes() as usize)
            }
            "align_of" => {
                let Some(ty) = ty_arg(0) else {
                    return self.ub("`align_of` missing type argument");
                };
                let Ok(layout) = self.tcx.layout_of(ty) else {
                    return self.ub("`align_of` on type without layout");
                };
                self.usize(layout.align.bytes() as usize)
            }
            "size_of_val" => {
                let ty = match vals.first() {
                    Some(Value::DynPtr { concrete_ty, .. }) => *concrete_ty,
                    _ => match ty_arg(0) {
                        Some(t) => t,
                        None => return self.ub("`size_of_val` missing type argument"),
                    },
                };
                if let Some(Value::SlicePtr { len, .. }) = vals.first() {
                    match *ty.kind() {
                        TyKind::Str => return Ok(Some(self.usize(*len))),
                        TyKind::Slice(elem) => {
                            if let Ok(el) = self.tcx.layout_of(elem) {
                                let stride = el.size.align_to(el.align).bytes() as usize;
                                return Ok(Some(self.usize(len * stride)));
                            }
                        }
                        _ => {}
                    }
                }
                let Ok(layout) = self.tcx.layout_of(ty) else {
                    return self.ub("`size_of_val` on type without layout");
                };
                self.usize(layout.size.bytes() as usize)
            }
            "align_of_val" => {
                let ty = match vals.first() {
                    Some(Value::DynPtr { concrete_ty, .. }) => *concrete_ty,
                    _ => match ty_arg(0) {
                        Some(t) => t,
                        None => return self.ub("`align_of_val` missing type argument"),
                    },
                };
                if let TyKind::Str = *ty.kind() {
                    return Ok(Some(self.usize(1)));
                }
                if let TyKind::Slice(elem) = *ty.kind() {
                    if let Ok(el) = self.tcx.layout_of(elem) {
                        return Ok(Some(self.usize(el.align.bytes() as usize)));
                    }
                }
                let Ok(layout) = self.tcx.layout_of(ty) else {
                    return self.ub("`align_of_val` on type without layout");
                };
                self.usize(layout.align.bytes() as usize)
            }
            "is_copy" => {
                let Some(ty) = ty_arg(0) else {
                    return self.ub("`is_copy` missing type argument");
                };
                let env = vsc_trait_selection::ParamEnv::default();
                Value::Bool(vsc_mir_dataflow::move_paths::type_is_copy(self.tcx, &env, ty))
            }
            "needs_drop" => {
                let Some(ty) = ty_arg(0) else {
                    return self.ub("`needs_drop` missing type argument");
                };
                Value::Bool(self.tcx.needs_drop_raw(ty))
            }
            "wrapping_add" | "wrapping_sub" | "wrapping_mul" => {
                let op = match name.as_str() {
                    "wrapping_add" => BinOp::Add,
                    "wrapping_sub" => BinOp::Sub,
                    _ => BinOp::Mul,
                };
                let (v, _) = self.checked_op(op, vals[0].clone(), vals[1].clone())?;
                v
            }
            "add_with_overflow" | "sub_with_overflow" | "mul_with_overflow" => {
                let op = match name.as_str() {
                    "add_with_overflow" => BinOp::Add,
                    "sub_with_overflow" => BinOp::Sub,
                    _ => BinOp::Mul,
                };
                let (v, ovf) = self.checked_op(op, vals[0].clone(), vals[1].clone())?;
                Value::Tuple(vec![v, Value::Bool(ovf)])
            }
            "black_box" => vals[0].clone(),
            "spin_loop" | "spin_hint" => Value::unit(),
            "abort" => return self.panic("explicit abort".to_string()),
            "unreachable" => return self.ub("entered unreachable code"),
            "ctpop" => match vals[0] {
                Value::Int(i) => {
                    let count = (i.bits & Int::mask(i.size)).count_ones() as u128;
                    Value::Int(Int::from_bits(count, 32, false))
                }
                _ => return self.ub("`ctpop` on non-integer"),
            },
            "ctlz" | "ctlz_nonzero" => match vals[0] {
                Value::Int(i) => {
                    let bits = i.size;
                    let v = i.bits & Int::mask(bits);
                    let lz = v.leading_zeros() - (128 - bits);
                    Value::Int(Int::from_bits(lz as u128, 32, false))
                }
                _ => return self.ub("`ctlz` on non-integer"),
            },
            "cttz" | "cttz_nonzero" => match vals[0] {
                Value::Int(i) => {
                    let bits = i.size;
                    let v = i.bits & Int::mask(bits);
                    let tz = if v == 0 { bits } else { v.trailing_zeros() };
                    Value::Int(Int::from_bits(tz as u128, 32, false))
                }
                _ => return self.ub("`cttz` on non-integer"),
            },
            "bswap" => match vals[0] {
                Value::Int(i) => {
                    let swapped = match i.size {
                        8 => i.bits & 0xff,
                        16 => (i.bits as u16).swap_bytes() as u128,
                        32 => (i.bits as u32).swap_bytes() as u128,
                        64 => (i.bits as u64).swap_bytes() as u128,
                        128 => i.bits.swap_bytes(),
                        _ => i.bits,
                    };
                    Value::Int(Int::from_bits(swapped, i.size, i.signed))
                }
                _ => return self.ub("`bswap` on non-integer"),
            },
            "bitreverse" => match vals[0] {
                Value::Int(i) => {
                    let rev = match i.size {
                        8 => (i.bits as u8).reverse_bits() as u128,
                        16 => (i.bits as u16).reverse_bits() as u128,
                        32 => (i.bits as u32).reverse_bits() as u128,
                        64 => (i.bits as u64).reverse_bits() as u128,
                        128 => i.bits.reverse_bits(),
                        _ => i.bits,
                    };
                    Value::Int(Int::from_bits(rev, i.size, i.signed))
                }
                _ => return self.ub("`bitreverse` on non-integer"),
            },
            "rotate_left" => match (&vals[0], &vals[1]) {
                (Value::Int(i), Value::Int(amt)) => {
                    let n = amt.bits as u32;
                    let rot = match i.size {
                        8 => (i.bits as u8).rotate_left(n) as u128,
                        16 => (i.bits as u16).rotate_left(n) as u128,
                        32 => (i.bits as u32).rotate_left(n) as u128,
                        64 => (i.bits as u64).rotate_left(n) as u128,
                        128 => i.bits.rotate_left(n),
                        _ => i.bits,
                    };
                    Value::Int(Int::from_bits(rot, i.size, i.signed))
                }
                _ => return self.ub("`rotate_left` on non-integer"),
            },
            "rotate_right" => match (&vals[0], &vals[1]) {
                (Value::Int(i), Value::Int(amt)) => {
                    let n = amt.bits as u32;
                    let rot = match i.size {
                        8 => (i.bits as u8).rotate_right(n) as u128,
                        16 => (i.bits as u16).rotate_right(n) as u128,
                        32 => (i.bits as u32).rotate_right(n) as u128,
                        64 => (i.bits as u64).rotate_right(n) as u128,
                        128 => i.bits.rotate_right(n),
                        _ => i.bits,
                    };
                    Value::Int(Int::from_bits(rot, i.size, i.signed))
                }
                _ => return self.ub("`rotate_right` on non-integer"),
            },
            "sqrtf32" => match vals[0] {
                Value::F32(f) => Value::F32(f.sqrt()),
                _ => return self.ub("`sqrtf32` on non-float32"),
            },
            "sqrtf64" => match vals[0] {
                Value::F64(f) => Value::F64(f.sqrt()),
                _ => return self.ub("`sqrtf64` on non-float64"),
            },
            "fabsf32" => match vals[0] {
                Value::F32(f) => Value::F32(f.abs()),
                _ => return self.ub("`fabsf32` on non-float32"),
            },
            "fabsf64" => match vals[0] {
                Value::F64(f) => Value::F64(f.abs()),
                _ => return self.ub("`fabsf64` on non-float64"),
            },
            "floorf32" => match vals[0] {
                Value::F32(f) => Value::F32(f.floor()),
                _ => return self.ub("`floorf32` on non-float32"),
            },
            "floorf64" => match vals[0] {
                Value::F64(f) => Value::F64(f.floor()),
                _ => return self.ub("`floorf64` on non-float64"),
            },
            "ceilf32" => match vals[0] {
                Value::F32(f) => Value::F32(f.ceil()),
                _ => return self.ub("`ceilf32` on non-float32"),
            },
            "ceilf64" => match vals[0] {
                Value::F64(f) => Value::F64(f.ceil()),
                _ => return self.ub("`ceilf64` on non-float64"),
            },
            "truncf32" => match vals[0] {
                Value::F32(f) => Value::F32(f.trunc()),
                _ => return self.ub("`truncf32` on non-float32"),
            },
            "truncf64" => match vals[0] {
                Value::F64(f) => Value::F64(f.trunc()),
                _ => return self.ub("`truncf64` on non-float64"),
            },
            "roundevenf32" => match vals[0] {
                Value::F32(f) => Value::F32(f.round_ties_even()),
                _ => return self.ub("`roundevenf32` on non-float32"),
            },
            "roundevenf64" => match vals[0] {
                Value::F64(f) => Value::F64(f.round_ties_even()),
                _ => return self.ub("`roundevenf64` on non-float64"),
            },
            // Reinterpreting one scalar as another of the same size
            // (`float64.toBits`); anything else is beyond this memory model.
            "transmute" => {
                let bits = match vals[0] {
                    Value::Int(i) => Some((i.bits, i.size)),
                    Value::F32(f) => Some((f.to_bits() as u128, 32)),
                    Value::F64(f) => Some((f.to_bits() as u128, 64)),
                    Value::Half(_, b) => Some((b as u128, 16)),
                    Value::Char(c) => Some((c as u128, 32)),
                    Value::Bool(b) => Some((b as u128, 8)),
                    _ => None,
                };
                let dst = last_ty.unwrap_or(self.tcx.types.error);
                let dst_size = match *dst.kind() {
                    ty::TyKind::Float(ty::FloatTy::F32) | ty::TyKind::Char => Some(32),
                    ty::TyKind::Float(ty::FloatTy::F64) => Some(64),
                    ty::TyKind::Float(_) => Some(16),
                    ty::TyKind::Bool => Some(8),
                    _ => self.int_size(dst).map(|(size, _)| size),
                };
                match (bits, dst_size) {
                    (Some((bits, size)), Some(d)) if size == d => {
                        if matches!(dst.kind(), ty::TyKind::Char) && char::from_u32(bits as u32).is_none() {
                            return self.ub("transmuting an invalid `char`");
                        }
                        self.scalar(bits, dst)
                    }
                    _ => return self.unsupported("`transmute` other than between scalars of one size"),
                }
            }
            // `core/simd`'s lane operations, as codegen does them; `None`
            // runs the Vertex body (integer `/` and `%`).
            n if n.starts_with("simd_") => match self.simd_intrinsic(n, ty_arg(0), vals)? {
                Some(v) => v,
                None => return Ok(None),
            },
            other => {
                let _ = ty_arg;
                return self.unsupported(format!("the intrinsic `{other}`"));
            }
        };
        Ok(Some(v))
    }

    fn lang_item(&mut self, item: LangItem, args: GenericArgsRef<'tcx>, vals: &[Value<'tcx>]) -> InterpResult<Option<Value<'tcx>>> {
        Ok(Some(match item {
            LangItem::Print | LangItem::Eprint => {
                let text = self.format_value_args(&vals[0])?;
                if item == LangItem::Print {
                    self.out.stdout(&text);
                } else {
                    self.out.stderr(&text);
                }
                Value::unit()
            }
            LangItem::Format => Value::Str(self.format_value_args(&vals[0])?),
            LangItem::PanicFmt => {
                let text = self.format_value_args(&vals[0])?;
                return self.panic(text);
            }
            LangItem::AssertFailed => {
                let tys: Vec<Ty<'tcx>> = args.iter().filter_map(|a| if let GenericArg::Type(t) = a { Some(*t) } else { None }).collect();
                let op = match &vals[0] {
                    Value::Adt { variant: 1, .. } => "!=",
                    _ => "==",
                };
                let left = self.debug_string(&vals[1], self.tcx.mk_ref(self.tcx.regions.re_erased, tys[0], ty::Mutability::Not))?;
                let right = self.debug_string(&vals[2], self.tcx.mk_ref(self.tcx.regions.re_erased, tys[1], ty::Mutability::Not))?;
                let msg = match &vals[3] {
                    Value::Adt { fields, .. } if !fields.is_empty() => format!(": {}", self.format_value_args(&fields[0])?),
                    _ => String::new(),
                };
                return self.panic(format!("assertion `left {op} right` failed{msg}\n  left: {left}\n right: {right}"));
            }
            LangItem::VecNew => Value::Vec(Vec::new()),
            LangItem::VecFromArray => match &vals[0] {
                Value::Array(xs) => Value::Vec(xs.clone()),
                _ => return self.ub("`vec[…]` of a value that isn't an array"),
            },
            LangItem::VecFromElem => {
                let n = self.as_usize(&vals[1])?;
                Value::Vec(vec![vals[0].clone(); n])
            }
            _ => return Ok(None),
        }))
    }

    /// The C math library functions `std`'s float methods call (`sin`,
    /// `pow`, ...), by link name: `None` if `def` isn't one.
    pub fn call_libm(&mut self, def: DefId, vals: &[Value<'tcx>]) -> InterpResult<Option<Value<'tcx>>> {
        let tcx = self.tcx;
        if !tcx.opt_parent(def).is_some_and(|p| tcx.def_kind(p) == DefKind::ForeignMod) {
            return Ok(None);
        }
        let name = tcx.codegen_fn_attrs(def).symbol_name.unwrap_or_else(|| tcx.item_name(def));
        let name = name.as_str();
        // No function below ends in `f` but for its `float32` form.
        let (base, f32) = match name.strip_suffix('f') {
            Some(b) => (b, true),
            None => (name, false),
        };
        let mut xs = [0f64; 3];
        for (i, v) in vals.iter().enumerate().take(3) {
            xs[i] = match *v {
                Value::F64(x) => x,
                Value::F32(x) => x as f64,
                _ => return Ok(None),
            };
        }
        let [x, a, b] = xs;
        // An `f32` function computes in `f32`, as the C library's does.
        let r32 = |g: fn(f32) -> f32| g(x as f32) as f64;
        let r = match (base, f32) {
            ("fma", false) => x.mul_add(a, b),
            ("fma", true) => (x as f32).mul_add(a as f32, b as f32) as f64,
            ("pow", false) => x.powf(a),
            ("pow", true) => (x as f32).powf(a as f32) as f64,
            ("hypot", false) => x.hypot(a),
            ("hypot", true) => (x as f32).hypot(a as f32) as f64,
            ("atan2", false) => x.atan2(a),
            ("atan2", true) => (x as f32).atan2(a as f32) as f64,
            ("exp", false) => x.exp(),
            ("exp", true) => r32(f32::exp),
            ("exp2", false) => x.exp2(),
            ("exp2", true) => r32(f32::exp2),
            ("expm1", false) => x.exp_m1(),
            ("expm1", true) => r32(f32::exp_m1),
            ("log", false) => x.ln(),
            ("log", true) => r32(f32::ln),
            ("log2", false) => x.log2(),
            ("log2", true) => r32(f32::log2),
            ("log10", false) => x.log10(),
            ("log10", true) => r32(f32::log10),
            ("log1p", false) => x.ln_1p(),
            ("log1p", true) => r32(f32::ln_1p),
            ("cbrt", false) => x.cbrt(),
            ("cbrt", true) => r32(f32::cbrt),
            ("sin", false) => x.sin(),
            ("sin", true) => r32(f32::sin),
            ("cos", false) => x.cos(),
            ("cos", true) => r32(f32::cos),
            ("tan", false) => x.tan(),
            ("tan", true) => r32(f32::tan),
            ("asin", false) => x.asin(),
            ("asin", true) => r32(f32::asin),
            ("acos", false) => x.acos(),
            ("acos", true) => r32(f32::acos),
            ("atan", false) => x.atan(),
            ("atan", true) => r32(f32::atan),
            ("sinh", false) => x.sinh(),
            ("sinh", true) => r32(f32::sinh),
            ("cosh", false) => x.cosh(),
            ("cosh", true) => r32(f32::cosh),
            ("tanh", false) => x.tanh(),
            ("tanh", true) => r32(f32::tanh),
            ("asinh", false) => x.asinh(),
            ("asinh", true) => r32(f32::asinh),
            ("acosh", false) => x.acosh(),
            ("acosh", true) => r32(f32::acosh),
            ("atanh", false) => x.atanh(),
            ("atanh", true) => r32(f32::atanh),
            _ => return Ok(None),
        };
        Ok(Some(if f32 { Value::F32(r as f32) } else { Value::F64(r) }))
    }

    /// The operator traits' methods for the primitive types, which the
    /// compiler provides: `None` if `def` isn't one of them.
    pub fn call_builtin_op(&mut self, def: DefId, args: GenericArgsRef<'tcx>, vals: &[Value<'tcx>]) -> InterpResult<Option<Value<'tcx>>> {
        use vsc_middle::mir::{BinOp, UnOp};
        let tcx = self.tcx;
        let Some(parent) = tcx.opt_parent(def) else { return Ok(None) };
        if vsc_trait_selection::op_trait(tcx, parent).is_none() {
            return Ok(None);
        }
        let Some(GenericArg::Type(self_ty)) = args.first() else { return Ok(None) };
        if !matches!(self_ty.kind(), ty::TyKind::Int(_) | ty::TyKind::Uint(_) | ty::TyKind::Float(_) | ty::TyKind::Bool | ty::TyKind::Char) {
            return Ok(None);
        }
        let name = tcx.item_name(def);
        let name = name.as_str();
        let (base, assign) = match name.strip_suffix("Assign") {
            Some(b) => (b, true),
            None => (name, false),
        };
        let arith = |b: &str| -> Option<BinOp> {
            Some(match b {
                "add" => BinOp::Add,
                "sub" => BinOp::Sub,
                "mul" => BinOp::Mul,
                "div" => BinOp::Div,
                "rem" => BinOp::Rem,
                "bitand" => BinOp::BitAnd,
                "bitor" => BinOp::BitOr,
                "bitxor" => BinOp::BitXor,
                "shl" => BinOp::Shl,
                "shr" => BinOp::Shr,
                _ => return None,
            })
        };
        let apply = |this: &Self, op: BinOp, l: Value<'tcx>, r: Value<'tcx>| -> InterpResult<Value<'tcx>> {
            if matches!(op, BinOp::Add | BinOp::Sub | BinOp::Mul) {
                let (v, overflow) = this.checked_op(op, l, r)?;
                if overflow {
                    let what = match op {
                        BinOp::Add => "add",
                        BinOp::Sub => "subtract",
                        _ => "multiply",
                    };
                    return this.panic(format!("attempt to {what} with overflow"));
                }
                Ok(v)
            } else {
                this.binary_op(op, l, r)
            }
        };
        if let Some(op) = arith(base) {
            if assign {
                let loc = self.deref_value(&vals[0])?;
                let cur = self.read(&loc)?;
                let v = apply(self, op, cur, vals[1].clone())?;
                self.write(&loc, v)?;
                return Ok(Some(Value::unit()));
            }
            return apply(self, op, vals[0].clone(), vals[1].clone()).map(Some);
        }
        let v = match name {
            "neg" => self.unary_op(UnOp::Neg, vals[0].clone())?,
            "not" => self.unary_op(UnOp::Not, vals[0].clone())?,
            "eq" | "ne" | "lt" | "le" | "gt" | "ge" | "partialCmp" => {
                let l = self.read(&self.deref_value(&vals[0])?)?;
                let r = self.read(&self.deref_value(&vals[1])?)?;
                let op = match name {
                    "eq" => BinOp::Eq,
                    "ne" => BinOp::Ne,
                    "lt" => BinOp::Lt,
                    "le" => BinOp::Le,
                    "gt" => BinOp::Gt,
                    "ge" => BinOp::Ge,
                    _ => {
                        // `Option<Ordering>`: `None` only for NaN.
                        let less = matches!(self.binary_op(BinOp::Lt, l.clone(), r.clone())?, Value::Bool(true));
                        let equal = matches!(self.binary_op(BinOp::Eq, l.clone(), r.clone())?, Value::Bool(true));
                        let greater = matches!(self.binary_op(BinOp::Gt, l, r)?, Value::Bool(true));
                        let name = if less { "Less" } else if equal { "Equal" } else if greater { "Greater" } else { return Ok(Some(self.option(None))) };
                        let Some(ordering) = tcx.lang_items().get(LangItem::Ordering) else { return self.unsupported("`partialCmp` without the `Ordering` lang item") };
                        let variant = tcx.adt_def(ordering).variants().iter().position(|v| v.name.as_str() == name).unwrap_or(0);
                        return Ok(Some(self.option(Some(Value::Adt { variant, fields: Vec::new() }))));
                    }
                };
                self.binary_op(op, l, r)?
            }
            _ => return Ok(None),
        };
        Ok(Some(v))
    }

    /// `Some(v)` or `None`, for the `Option` lang items.
    pub fn option(&self, v: Option<Value<'tcx>>) -> Value<'tcx> {
        let tcx = self.tcx;
        let li = tcx.lang_items();
        let variant_of = |item| {
            li.get(item).and_then(|d| {
                let adt = tcx.adt_def(tcx.parent(d));
                adt.variants().iter().position(|v| v.def_id == d)
            })
        };
        match v {
            Some(x) => Value::Adt { variant: variant_of(LangItem::OptionSome).unwrap_or(1), fields: vec![x] },
            None => Value::Adt { variant: variant_of(LangItem::OptionNone).unwrap_or(0), fields: Vec::new() },
        }
    }

    /// The elements a slice pointer covers.
    pub fn read_slice(&self, v: &Value<'tcx>) -> InterpResult<Vec<Value<'tcx>>> {
        match v {
            Value::SlicePtr { array, start, len } => match self.read(&Location { alloc: array.alloc, path: array.path.clone(), slice: None })? {
                Value::Array(xs) => Ok(xs[*start..*start + *len].to_vec()),
                Value::Vec(xs) => Ok(xs[*start..*start + *len].to_vec()),
                _ => self.ub("a slice pointer that doesn't point into an array"),
            },
            Value::Ptr(p) => match self.read(&Location { alloc: p.alloc, path: p.path.clone(), slice: None })? {
                Value::Array(xs) => Ok(xs),
                _ => self.ub("expected a slice"),
            },
            _ => self.ub("expected a slice"),
        }
    }

    fn read_str_slice(&self, v: &Value<'tcx>) -> InterpResult<Vec<String>> {
        self.read_slice(v)?.iter().map(|s| self.read_str(s)).collect()
    }
}

/// A `Simd<T, N>` value's lanes.
fn simd_lanes<'v, 'tcx>(v: &'v Value<'tcx>) -> Option<&'v [Value<'tcx>]> {
    match v {
        Value::Adt { fields, .. } => match fields.first() {
            Some(Value::Array(lanes)) => Some(lanes),
            _ => None,
        },
        _ => None,
    }
}

impl<'a, 'tcx> Interpreter<'a, 'tcx> {
    /// `b` if it beats `a` (`b < a`, or `b > a` for `max`) or `a` is NaN,
    /// else `a`: IEEE `minNum`/`maxNum`, as codegen picks.
    fn simd_pick(&self, a: &Value<'tcx>, b: &Value<'tcx>, max: bool) -> InterpResult<Value<'tcx>> {
        use vsc_middle::mir::BinOp;
        let beats = self.binary_op(if max { BinOp::Gt } else { BinOp::Lt }, b.clone(), a.clone())?;
        let nan = self.binary_op(BinOp::Ne, a.clone(), a.clone())?;
        Ok(if matches!(beats, Value::Bool(true)) || matches!(nan, Value::Bool(true)) { b.clone() } else { a.clone() })
    }

    /// `core/simd`'s `simd_*` intrinsics on `Simd<elem, N>` values; `None`
    /// leaves the call to the Vertex body.
    fn simd_intrinsic(&mut self, name: &str, elem: Option<Ty<'tcx>>, vals: &[Value<'tcx>]) -> InterpResult<Option<Value<'tcx>>> {
        use vsc_middle::mir::{BinOp, UnOp};
        let Some(elem) = elem else { return Ok(None) };
        let is_float = matches!(elem.kind(), ty::TyKind::Float(_));
        let Some(a) = vals.first().and_then(simd_lanes) else { return self.ub("a SIMD operation on a non-vector") };
        let vector = |lanes: Vec<Value<'tcx>>| Value::Adt { variant: 0, fields: vec![Value::Array(lanes)] };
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
        let second = || vals.get(1).and_then(simd_lanes);
        Ok(Some(match name {
            _ if binop.is_some() => {
                let Some(b) = second() else { return self.ub("a SIMD operation on a non-vector") };
                let lanes = a.iter().zip(b).map(|(x, y)| self.binary_op(binop.unwrap(), x.clone(), y.clone()));
                vector(lanes.collect::<InterpResult<Vec<_>>>()?)
            }
            // Integer lanes wrap: `-int32.MIN` is `int32.MIN`, as `0 - x`
            // gives (`x - x` is the zero of `x`'s type).
            "simd_neg" if !is_float => {
                let neg = |x: &Value<'tcx>| self.binary_op(BinOp::Sub, self.binary_op(BinOp::Sub, x.clone(), x.clone())?, x.clone());
                vector(a.iter().map(neg).collect::<InterpResult<Vec<_>>>()?)
            }
            "simd_neg" | "simd_not" => {
                let op = if name == "simd_neg" { UnOp::Neg } else { UnOp::Not };
                vector(a.iter().map(|x| self.unary_op(op, x.clone())).collect::<InterpResult<Vec<_>>>()?)
            }
            "simd_min" | "simd_max" => {
                let Some(b) = second() else { return self.ub("a SIMD operation on a non-vector") };
                let lanes = a.iter().zip(b).map(|(x, y)| self.simd_pick(x, y, name == "simd_max"));
                vector(lanes.collect::<InterpResult<Vec<_>>>()?)
            }
            "simd_reduce_add" | "simd_reduce_mul" | "simd_reduce_min" | "simd_reduce_max" => {
                let mut acc = a[0].clone();
                for x in &a[1..] {
                    acc = match name {
                        "simd_reduce_add" => self.binary_op(BinOp::Add, acc, x.clone())?,
                        "simd_reduce_mul" => self.binary_op(BinOp::Mul, acc, x.clone())?,
                        n => self.simd_pick(&acc, x, n == "simd_reduce_max")?,
                    };
                }
                acc
            }
            _ => return Ok(None),
        }))
    }
}
