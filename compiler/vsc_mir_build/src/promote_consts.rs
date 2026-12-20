//! Constant promotion (rustc's `promote_consts`).
//!
//! A shared borrow of a temporary that holds a constant, such as `&[1, 2]` or
//! `&Point { x: 0 }`, becomes a reference to static memory, so it can be
//! returned or stored as `&static T`. The computation moves to a small body
//! of its own ([`Promoted`]), which the interpreter runs at compile time.
//!
//! Only a computation that can't fail or have an effect is promoted: no
//! calls, no division by an unknown number, nothing with a destructor and
//! nothing with interior mutability. `&mut []` is promoted too, since there
//! is nothing in it to change.
//!
//! It runs at the end of `mir_built`, so the borrow checker sees the result.

use vsc_data_structures::{FxHashMap, FxHashSet};
use vsc_hir::LangItem;
use vsc_index::IndexVec;
use vsc_middle::mir::*;
use vsc_middle::thir::PointerCoercion;
use vsc_middle::ty::{ConstKind, Mutability, Ty, TyCtxt, TyKind};

pub fn run<'tcx>(tcx: TyCtxt<'tcx>, body: &mut Body<'tcx>) {
    if body.local_decls.iter().all(|d| d.ty != tcx.types.error) {
        let temps = Temps::collect(body);
        let promoted = Promoter { tcx, body, temps: &temps }.promote_all();
        if !promoted.is_empty() {
            replace(body, &temps, promoted);
        }
    }
}

/// Where a borrow is, what replaces it, and the temporaries it was made from.
struct Promotion<'tcx> {
    block: BasicBlock,
    stmt: usize,
    constant: ConstOperand<'tcx>,
    from: Vec<Local>,
}

#[derive(Clone, Copy, Default)]
struct Temp {
    /// The only assignment to the whole temporary, if there is one.
    def: Option<(BasicBlock, usize)>,
    defs: usize,
    mut_borrows: usize,
    /// Written in parts, dropped, or reached through a raw pointer.
    other_writes: bool,
    uses: usize,
}

struct Temps(IndexVec<Local, Temp>);

impl Temps {
    fn collect(body: &Body<'_>) -> Temps {
        let mut temps = Temps(IndexVec::from_raw(vec![Temp::default(); body.local_decls.len()]));
        for (bb, data) in body.basic_blocks.iter_enumerated() {
            for (i, s) in data.statements.iter().enumerate() {
                match &s.kind {
                    StatementKind::Assign(a) => {
                        temps.write(&a.0, Some((bb, i)));
                        match &a.1 {
                            Rvalue::Ref(BorrowKind::Mut, p) if !starts_with_deref(p) => {
                                temps.0[p.local].mut_borrows += 1;
                            }
                            Rvalue::RawPtr(_, p) if !starts_with_deref(p) => temps.0[p.local].other_writes = true,
                            _ => {}
                        }
                        for_each_rvalue_local(&a.1, &mut |l| temps.0[l].uses += 1);
                    }
                    StatementKind::SetDiscriminant { place, .. } => temps.0[place.local].other_writes = true,
                    StatementKind::StorageLive(_) | StatementKind::StorageDead(_) | StatementKind::Nop => {}
                }
            }
            let mut used = |o: &Operand<'_>| for_each_operand_local(o, &mut |l| temps.0[l].uses += 1);
            match &data.terminator().kind {
                TerminatorKind::SwitchInt { discr, .. } => used(discr),
                TerminatorKind::Assert { cond, msg, .. } => {
                    used(cond);
                    match &**msg {
                        AssertKind::BoundsCheck { len: a, index: b } | AssertKind::Overflow(_, a, b) => {
                            used(a);
                            used(b);
                        }
                        AssertKind::DivisionByZero(a) | AssertKind::RemainderByZero(a) => used(a),
                    }
                }
                TerminatorKind::Call { func, args, destination, .. } => {
                    used(func);
                    args.iter().for_each(&mut used);
                    temps.write(destination, None);
                }
                TerminatorKind::Yield { value, resume_arg, .. } => {
                    used(value);
                    temps.write(resume_arg, None);
                }
                TerminatorKind::Drop { place, .. } => temps.0[place.local].other_writes = true,
                TerminatorKind::InlineAsm { operands, outputs, .. } => {
                    operands.iter().for_each(&mut used);
                    for p in operands.iter().filter_map(Operand::place) {
                        temps.0[p.local].other_writes = true;
                    }
                    for out in outputs {
                        temps.write(out, None);
                    }
                }
                TerminatorKind::Goto { .. } | TerminatorKind::Return | TerminatorKind::Unreachable => {}
            }
        }
        temps
    }

    fn write(&mut self, p: &Place<'_>, at: Option<(BasicBlock, usize)>) {
        if p.projection.is_empty() {
            self.0[p.local].defs += 1;
            self.0[p.local].def = at;
        } else {
            self.0[p.local].other_writes |= !starts_with_deref(p);
            for_each_place_local(p, &mut |l| self.0[l].uses += 1);
        }
    }
}

struct Promoter<'a, 'tcx> {
    tcx: TyCtxt<'tcx>,
    body: &'a Body<'tcx>,
    temps: &'a Temps,
}

impl<'a, 'tcx> Promoter<'a, 'tcx> {
    fn promote_all(&self) -> Vec<Promotion<'tcx>> {
        let mut out = Vec::new();
        for (block, data) in self.body.basic_blocks.iter_enumerated() {
            for (stmt, s) in data.statements.iter().enumerate() {
                if let StatementKind::Assign(a) = &s.kind
                    && let Rvalue::Ref(kind, place) = &a.1
                    && self.can_borrow(*kind, place)
                {
                    let mut builder = BodyBuilder { from: self, locals: IndexVec::new(), statements: Vec::new(), map: FxHashMap::default() };
                    let m = if *kind == BorrowKind::Mut { Mutability::Mut } else { Mutability::Not };
                    let ty = self.tcx.mk_ref(self.tcx.regions.re_static, self.place_ty(place), m);
                    builder.locals.push(LocalDecl { mutability: Mutability::Mut, ty, span: s.span, kind: LocalKind::ReturnPointer });
                    let rvalue = builder.rvalue(&a.1);
                    builder.assign(RETURN_PLACE, rvalue, s.span);
                    let from = builder.map.keys().copied().collect();
                    let mut blocks = IndexVec::new();
                    blocks.push(BasicBlockData {
                        statements: builder.statements,
                        terminator: Some(Terminator { span: s.span, kind: TerminatorKind::Return }),
                    });
                    let body = self.tcx.alloc_mir(Body {
                        source: self.body.source,
                        basic_blocks: blocks,
                        local_decls: builder.locals,
                        arg_count: 0,
                        var_debug_info: Vec::new(),
                        span: s.span,
                    });
                    let constant = ConstOperand { span: s.span, ty, value: ConstValue::Promoted(Promoted(body)) };
                    out.push(Promotion { block, stmt, constant, from });
                }
            }
        }
        out
    }

    fn def(&self, local: Local) -> Option<(&'a Rvalue<'tcx>, vsc_span::Span)> {
        let (bb, i) = self.temps.0[local].def?;
        let s = &self.body.basic_blocks[bb].statements[i];
        let StatementKind::Assign(a) = &s.kind else { return None };
        Some((&a.1, s.span))
    }

    fn place_ty(&self, p: &Place<'tcx>) -> Ty<'tcx> {
        match p.projection.last() {
            Some(PlaceElem::Field(_, ty)) => *ty,
            _ => self.body.local_decls[p.local].ty,
        }
    }

    fn can_borrow(&self, kind: BorrowKind, p: &Place<'tcx>) -> bool {
        // Only `&mut []` may be borrowed mutably, and only once.
        let empty = matches!(*self.body.local_decls[p.local].ty.kind(), TyKind::Array(_, n) if matches!(*n.kind(), ConstKind::Value(_, 0)));
        match kind {
            BorrowKind::Shared => self.can_promote_place(p, 0),
            BorrowKind::Mut => empty && p.projection.is_empty() && self.can_promote_temp(p.local, 1),
        }
    }

    fn can_promote_place(&self, p: &Place<'tcx>, mut_borrows: usize) -> bool {
        p.projection.iter().all(|e| matches!(e, PlaceElem::Field(..))) && self.can_promote_temp(p.local, mut_borrows)
    }

    fn can_promote_temp(&self, local: Local, mut_borrows: usize) -> bool {
        let t = &self.temps.0[local];
        self.body.local_decls[local].kind == LocalKind::Temp
            && t.defs == 1
            && t.mut_borrows == mut_borrows
            && !t.other_writes
            && self.def(local).is_some_and(|(r, _)| self.can_promote_rvalue(r))
    }

    fn can_promote_operand(&self, o: &Operand<'tcx>) -> bool {
        match o {
            Operand::Copy(p) | Operand::Move(p) => self.can_promote_place(p, 0),
            Operand::Constant(c) => match c.value {
                ConstValue::Scalar(_) | ConstValue::ZeroSized | ConstValue::Str(_) | ConstValue::ByteStr(_) | ConstValue::Promoted(_) => true,
                // What a named constant holds isn't known here, so go by its type.
                ConstValue::Unevaluated(..) | ConstValue::Ty(_) => self.is_plain(c.ty, &mut FxHashSet::default()),
                ConstValue::StaticRef(_) => false,
            },
        }
    }

    fn can_promote_rvalue(&self, r: &Rvalue<'tcx>) -> bool {
        match r {
            Rvalue::Use(o) | Rvalue::Repeat(o, _) | Rvalue::UnaryOp(_, o) => self.can_promote_operand(o),
            Rvalue::Ref(kind, p) => self.can_borrow(*kind, p),
            Rvalue::Cast(kind, o, ty) => {
                let fine = match kind {
                    CastKind::IntToInt | CastKind::IntToFloat | CastKind::FloatToInt | CastKind::FloatToFloat => true,
                    CastKind::PointerCoercion(PointerCoercion::Unsize) => {
                        matches!(*ty.kind(), TyKind::Ref(_, inner, _) if matches!(inner.kind(), TyKind::Slice(_)))
                    }
                    _ => false,
                };
                fine && self.can_promote_operand(o)
            }
            Rvalue::BinaryOp(op, b) | Rvalue::CheckedBinaryOp(op, b) => {
                let number = |o: &Operand<'tcx>| {
                    let ty = match o {
                        Operand::Copy(p) | Operand::Move(p) => self.place_ty(p),
                        Operand::Constant(c) => c.ty,
                    };
                    matches!(ty.kind(), TyKind::Bool | TyKind::Char | TyKind::Int(_) | TyKind::Uint(_) | TyKind::Float(_))
                };
                let float = matches!(&b.1, Operand::Constant(c) if matches!(c.ty.kind(), TyKind::Float(_)));
                let fine = match op {
                    // Dividing by zero, or the smallest number by -1, fails.
                    BinOp::Div | BinOp::Rem if !float => match &b.1 {
                        Operand::Constant(c) => {
                            matches!(c.value, ConstValue::Scalar(n) if n != 0 && (matches!(c.ty.kind(), TyKind::Uint(_)) || n == 1 || n == 2))
                        }
                        _ => false,
                    },
                    BinOp::Offset => false,
                    _ => true,
                };
                fine && number(&b.0) && number(&b.1) && self.can_promote_operand(&b.0) && self.can_promote_operand(&b.1)
            }
            Rvalue::Aggregate(kind, ops) => {
                let fine = match **kind {
                    AggregateKind::Array(_) | AggregateKind::Tuple | AggregateKind::Closure(..) => true,
                    AggregateKind::Adt { def_id, active_field, .. } => {
                        let adt = self.tcx.adt_def(def_id);
                        active_field.is_none()
                            && !adt.is_class()
                            && adt.destructor(self.tcx).is_none()
                            && !self.tcx.is_lang_item(def_id, LangItem::UnsafeCell)
                    }
                    AggregateKind::Coroutine(..) => false,
                };
                fine && ops.iter().all(|o| self.can_promote_operand(o))
            }
            Rvalue::RawPtr(..) | Rvalue::Len(_) | Rvalue::Discriminant(_) | Rvalue::ClassNew(_) => false,
        }
    }

    /// Whether no value of the type has a destructor or interior mutability.
    fn is_plain(&self, ty: Ty<'tcx>, visited: &mut FxHashSet<Ty<'tcx>>) -> bool {
        if !visited.insert(ty) {
            return true;
        }
        match *ty.kind() {
            TyKind::Bool
            | TyKind::Char
            | TyKind::Int(_)
            | TyKind::Uint(_)
            | TyKind::Float(_)
            | TyKind::Str
            | TyKind::RawPtr(..)
            | TyKind::Ref(_, _, Mutability::Not)
            | TyKind::FnDef(..)
            | TyKind::Never => true,
            TyKind::Array(t, _) | TyKind::Slice(t) => self.is_plain(t, visited),
            TyKind::Tuple(tys) => tys.iter().all(|t| self.is_plain(*t, visited)),
            TyKind::Adt(adt, args) => {
                !adt.is_class()
                    && !adt.is_union()
                    && adt.destructor(self.tcx).is_none()
                    && !self.tcx.is_lang_item(adt.did(), LangItem::UnsafeCell)
                    && !self.tcx.is_lang_item(adt.did(), LangItem::Class)
                    && adt.variants().iter().all(|v| v.fields.iter().all(|f| self.is_plain(f.ty(self.tcx, args), visited)))
            }
            _ => false,
        }
    }
}

/// Copies a borrow, and everything it is computed from, into a new body.
struct BodyBuilder<'a, 'b, 'tcx> {
    from: &'b Promoter<'a, 'tcx>,
    locals: IndexVec<Local, LocalDecl<'tcx>>,
    statements: Vec<Statement<'tcx>>,
    map: FxHashMap<Local, Local>,
}

impl<'tcx> BodyBuilder<'_, '_, 'tcx> {
    fn assign(&mut self, local: Local, rvalue: Rvalue<'tcx>, span: vsc_span::Span) {
        self.statements.push(Statement { span, kind: StatementKind::Assign(Box::new((Place::from_local(local), rvalue))) });
    }

    fn place(&mut self, p: &Place<'tcx>) -> Place<'tcx> {
        let local = match self.map.get(&p.local) {
            Some(&l) => l,
            None => {
                let (rvalue, span) = self.from.def(p.local).expect("a promoted temporary has one assignment");
                let rvalue = self.rvalue(rvalue);
                let l = self.locals.push(self.from.body.local_decls[p.local].clone());
                self.assign(l, rvalue, span);
                self.map.insert(p.local, l);
                l
            }
        };
        Place { local, projection: p.projection.clone() }
    }

    fn operand(&mut self, o: &Operand<'tcx>) -> Operand<'tcx> {
        match o {
            // A temporary may be used again in here, so nothing is moved.
            Operand::Copy(p) | Operand::Move(p) => Operand::Copy(self.place(p)),
            Operand::Constant(c) => Operand::Constant(c.clone()),
        }
    }

    fn rvalue(&mut self, r: &Rvalue<'tcx>) -> Rvalue<'tcx> {
        match r {
            Rvalue::Use(o) => Rvalue::Use(self.operand(o)),
            Rvalue::Repeat(o, n) => Rvalue::Repeat(self.operand(o), *n),
            Rvalue::UnaryOp(op, o) => Rvalue::UnaryOp(*op, self.operand(o)),
            Rvalue::Ref(k, p) => Rvalue::Ref(*k, self.place(p)),
            Rvalue::Cast(k, o, ty) => Rvalue::Cast(*k, self.operand(o), *ty),
            Rvalue::BinaryOp(op, b) => Rvalue::BinaryOp(*op, Box::new((self.operand(&b.0), self.operand(&b.1)))),
            Rvalue::CheckedBinaryOp(op, b) => Rvalue::CheckedBinaryOp(*op, Box::new((self.operand(&b.0), self.operand(&b.1)))),
            Rvalue::Aggregate(k, ops) => Rvalue::Aggregate(k.clone(), ops.iter().map(|o| self.operand(o)).collect()),
            Rvalue::RawPtr(..) | Rvalue::Len(_) | Rvalue::Discriminant(_) | Rvalue::ClassNew(_) => {
                unreachable!("never promoted")
            }
        }
    }
}

/// Puts the constants where the borrows were, then removes the assignments
/// nothing uses any more.
fn replace<'tcx>(body: &mut Body<'tcx>, temps: &Temps, promotions: Vec<Promotion<'tcx>>) {
    let mut uses: IndexVec<Local, usize> = IndexVec::from_raw(temps.0.iter().map(|t| t.uses).collect());
    let mut unused: Vec<Local> = Vec::new();
    for p in promotions {
        let StatementKind::Assign(a) = &mut body.basic_blocks[p.block].statements[p.stmt].kind else { unreachable!() };
        for_each_rvalue_local(&a.1, &mut |l| uses[l] -= 1);
        a.1 = Rvalue::Use(Operand::Constant(Box::new(p.constant)));
        unused.extend(p.from);
    }
    let mut removed = FxHashSet::default();
    loop {
        let Some(i) = unused.iter().position(|l| uses[*l] == 0) else { break };
        let local = unused.swap_remove(i);
        if !removed.insert(local) {
            continue;
        }
        let (bb, stmt) = temps.0[local].def.expect("a promoted temporary has one assignment");
        let s = &mut body.basic_blocks[bb].statements[stmt];
        if let StatementKind::Assign(a) = &s.kind {
            for_each_rvalue_local(&a.1, &mut |l| uses[l] -= 1);
        }
        s.kind = StatementKind::Nop;
    }
    for data in body.basic_blocks.iter_mut() {
        data.statements.retain(|s| !matches!(s.kind, StatementKind::Nop));
    }
}

fn starts_with_deref(p: &Place<'_>) -> bool {
    matches!(p.projection.first(), Some(PlaceElem::Deref))
}

fn for_each_place_local(p: &Place<'_>, f: &mut impl FnMut(Local)) {
    f(p.local);
    for e in &p.projection {
        if let PlaceElem::Index(l) = e {
            f(*l);
        }
    }
}

fn for_each_operand_local(o: &Operand<'_>, f: &mut impl FnMut(Local)) {
    if let Some(p) = o.place() {
        for_each_place_local(p, f);
    }
}

fn for_each_rvalue_local(r: &Rvalue<'_>, f: &mut impl FnMut(Local)) {
    match r {
        Rvalue::Use(o) | Rvalue::Repeat(o, _) | Rvalue::UnaryOp(_, o) | Rvalue::Cast(_, o, _) | Rvalue::ClassNew(o) => {
            for_each_operand_local(o, f);
        }
        Rvalue::Ref(_, p) | Rvalue::RawPtr(_, p) | Rvalue::Len(p) | Rvalue::Discriminant(p) => for_each_place_local(p, f),
        Rvalue::BinaryOp(_, b) | Rvalue::CheckedBinaryOp(_, b) => {
            for_each_operand_local(&b.0, f);
            for_each_operand_local(&b.1, f);
        }
        Rvalue::Aggregate(_, ops) => ops.iter().for_each(|o| for_each_operand_local(o, f)),
    }
}
