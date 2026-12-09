// P1 tests for cell, option, result, cmp, atomic, time, fmt, mem, ptr, hint, and ffi.

package coretests_tests

import { Cell, RefCell, Ref, RefMut, OnceCell, LazyCell, asSliceOfCells } from "cell"
import { minBy, maxBy, minByKey, maxByKey, Ordering } from "cmp"
import {
    AtomicBool, AtomicInt8, AtomicInt16, AtomicInt32, AtomicInt64, AtomicInt,
    AtomicUint8, AtomicUint16, AtomicUint32, AtomicUint64, AtomicUint, AtomicPtr,
    Ordering as AtomicOrder
} from "sync/atomic"
import { Duration } from "time"
import { Debug, Display, Formatter, Result as FmtResult, fromFn as fmtFromFn } from "fmt"
import { MaybeUninit, zeroed, transmuteCopy, discriminant } from "mem"
import { sliceFromRawParts, addrEq, readUnaligned, writeUnaligned } from "ptr"
import { assertUnchecked, coldPath, selectUnpredictable } from "hint"
import { CStr, CString, FromBytesWithNulError } from "ffi"
import { String } from "string"
import { Vec } from "vec"

@test
func cellTypes() {
    let c = Cell.new(10 as int32)
    assertEq(c.update(func(x: int32) -> int32 { x + 5 }), 15)
    assertEq(c.get(), 15)

    var arr: [int32; 3] = [1, 2, 3]
    let cells = asSliceOfCells(arr.asMutSlice())
    cells[1].set(20)
    assertEq(arr, [1, 20, 3])

    // RefCell + Ref.map + RefMut.map + tryBorrow/tryBorrowMut.
    let rc = RefCell.new((10 as int32, 20 as int32))
    {
        let r1 = rc.borrow()
        let r2 = Ref.clone(&r1)
        assert(rc.tryBorrowMut().isErr())
        let mapped = Ref.map(r2, func(p: &(int32, int32)) -> &int32 { &p.1 })
        assertEq(*mapped, 20)
        assertEq(r1.0, 10)
    }
    {
        var rm = rc.borrowMut()
        assert(rc.tryBorrow().isErr())
        var second = RefMut.map(rm, func(p: &mut (int32, int32)) -> &mut int32 { &mut p.1 })
        *second = 99
    }
    assertEq(rc.borrow().1, 99)
    let _ = rc.replace((1, 2))
    assertEq(rc.intoInner(), (1, 2))

    // OnceCell.
    var oc: OnceCell<int32> = OnceCell.new()
    assert(oc.get().isNone())
    assertEq(*oc.getOrInit(func() -> int32 { 42 }), 42)
    assertEq(oc.set(99), Result.Err(99))
    assertEq(oc.take(), Option.Some(42))
    assert(oc.get().isNone())

    // LazyCell.
    let lc = LazyCell.new(func() -> int32 { 6 * 7 })
    assertEq(*lc, 42)
    assertEq(*LazyCell.force(&lc), 42)
}

@test
func optionResultAndCmp() {
    var o: Option<int32> = Option.None
    assert(o.isNoneOr(func(x: int32) -> bool { x > 10 }))
    assertEq(o.asSlice().len(), 0)
    *o.getOrInsertWith(func() -> int32 { 5 }) += 1
    assertEq(o, Option.Some(6))
    assertEq(o.asSlice().len(), 1)
    assertEq(o.takeIf(func(x: &mut int32) -> bool { *x == 6 }), Option.Some(6))
    assert(o.isNone())
    *o.insert(9) += 1
    assertEq(o, Option.Some(10))
    assertEq(o.mapOrDefault(func(x: int32) -> int32 { x * 2 }), 20)

    let os: Option<String> = Option.Some(String.from("hi"))
    assertEq(os.asDeref(), Option.Some("hi"))

    let orOk: Option<Result<int32, int32>> = Option.Some(Result.Ok(3))
    assertEq(orOk.transpose(), Result.Ok(Option.Some(3)))
    let orErr: Option<Result<int32, int32>> = Option.Some(Result.Err(7))
    assertEq(orErr.transpose(), Result.Err(7))

    let op: Option<(int32, char)> = Option.Some((1, 'a'))
    assertEq(op.unzip(), (Option.Some(1), Option.Some('a')))

    var sawErr: int32 = 0
    let r: Result<int32, int32> = Result.Err(4)
    let r2 = r.inspectErr(func(e: &int32) { sawErr = *e })
    assertEq(sawErr, 4)
    assertEq(r2.expectErr("must be err"), 4)
    let ro: Result<Option<int32>, int32> = Result.Ok(Option.Some(8))
    assertEq(ro.transpose(), Option.Some(Result.Ok(8)))
    let rOk: Result<int32, int32> = Result.Ok(5)
    assertEq(unsafe { rOk.unwrapUnchecked() }, 5)

    assertEq(minByKey(-5 as int32, 3, func(x: &int32) -> int32 { x.abs() }), 3)
    assertEq(maxByKey(-5 as int32, 3, func(x: &int32) -> int32 { x.abs() }), -5)
    assertEq(minBy(10 as int32, 20, func(a: &int32, b: &int32) -> Ordering { a.cmp(b) }), 10)
    assertEq(maxBy(10 as int32, 20, func(a: &int32, b: &int32) -> Ordering { a.cmp(b) }), 20)
}

@test
func atomicsAndTime() {
    let a8 = AtomicUint8.new(10)
    assertEq(a8.fetchMax(25, AtomicOrder.SeqCst), 10)
    assertEq(a8.fetchMin(15, AtomicOrder.SeqCst), 25)
    assertEq(a8.load(AtomicOrder.SeqCst), 15)

    let a16 = AtomicInt16.new(-5)
    assertEq(a16.fetchAdd(8, AtomicOrder.SeqCst), -5)
    assertEq(a16.load(AtomicOrder.SeqCst), 3)

    let ai = AtomicInt.new(100)
    let upd = ai.fetchUpdate(AtomicOrder.SeqCst, AtomicOrder.SeqCst, func(x: int) -> Option<int> {
        Option.Some(x + 23)
    })
    assertEq(upd, Result.Ok(100))
    assertEq(ai.load(AtomicOrder.SeqCst), 123)

    let ab = AtomicBool.new(false)
    assert(!ab.fetchOr(true, AtomicOrder.SeqCst))
    assert(ab.fetchNot(AtomicOrder.SeqCst))
    assert(!ab.load(AtomicOrder.SeqCst))

    var x: int32 = 1
    var y: int32 = 2
    let ap = AtomicPtr.new(&mut x as *mut int32)
    assertEq(ap.swap(&mut y as *mut int32, AtomicOrder.SeqCst) as uint, (&mut x as *mut int32) as uint)
    assertEq(unsafe { *ap.load(AtomicOrder.SeqCst) }, 2)

    // Duration constants and float conversions.
    assertEq(Duration.ZERO, Duration.zero())
    assertEq(Duration.SECOND, Duration.fromSecs(1))
    assertEq(Duration.MILLISECOND, Duration.fromMillis(1))
    assertEq(Duration.MICROSECOND, Duration.fromMicros(1))
    assertEq(Duration.NANOSECOND, Duration.fromNanos(1))
    assertEq(Duration.fromMins(2), Duration.fromSecs(120))
    assertEq(Duration.fromHours(1), Duration.fromSecs(3600))
    let d = Duration.fromSecsF64(1.5)
    assertEq(d, Duration.fromMillis(1500))
    assertEq(d.asSecsF64(), 1.5)
    assertEq(d.mulF64(2.0), Duration.fromSecs(3))
    assertEq(d.divF64(3.0), Duration.fromMillis(500))
    assertEq(Duration.fromSecs(3).divDurationF64(d), 2.0)
    assert(Duration.tryFromSecsF64(-1.0).isErr())
    assert(Duration.tryFromSecsF64(float64.NAN).isErr())
    assertEq(Duration.fromMillis(250).checkedMul(4), Option.Some(Duration.SECOND))
    assertEq(Duration.SECOND.checkedDiv(4), Option.Some(Duration.fromMillis(250)))
}

struct PartialDebug {
    a: int32
}

implement Debug for PartialDebug {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        var ds = f.debugStruct("PartialDebug")
        ds.field("a", &self.a).finishNonExhaustive()
    }
}

struct MapSetDebug

implement Debug for MapSetDebug {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        var dm = f.debugMap()
        dm.entry(&"k", &(1 as int32)).finish()?
        f.writeStr(" ")?
        var ds = f.debugSet()
        ds.entry(&(2 as int32)).entry(&(3 as int32)).finish()
    }
}

enum Color {
    Red(int32)
    Blue
}

@test
func fmtMemPtrHintFfi() {
    assertEq(format("{:?}", PartialDebug { a: 7 }), "PartialDebug { a: 7, .. }")
    assertEq(format("{:?}", MapSetDebug), "{\"k\": 1} {2, 3}")
    let custom = fmtFromFn(func(f: &mut Formatter) -> FmtResult { write(f, "v={}", 42 as int32) })
    assertEq(format("{}", custom), "v=42")

    // mem: zeroed, transmuteCopy, discriminant, MaybeUninit helpers.
    let z: uint32 = unsafe { zeroed() }
    assertEq(z, 0)
    let bits: uint32 = 0x3f800000
    let flt: float32 = unsafe { transmuteCopy(&bits) }
    assertEq(flt, 1.0 as float32)

    let r1 = Color.Red(1)
    let r2 = Color.Red(99)
    let b1 = Color.Blue
    assertEq(discriminant(&r1), discriminant(&r2))
    assertNe(discriminant(&r1), discriminant(&b1))

    var mu: MaybeUninit<int32> = MaybeUninit.zeroed()
    assertEq(unsafe { *mu.assumeInitRef() }, 0)
    unsafe { *mu.assumeInitMut() = 77 }
    assertEq(unsafe { mu.assumeInitRead() }, 77)
    unsafe { mu.assumeInitDrop() }

    // ptr methods & hint.
    var buf: [uint32; 4] = [10, 20, 30, 40]
    let p0 = buf.asSlice().asPtr()
    let p2 = unsafe { p0.add(2) }
    assertEq(unsafe { p2.offsetFrom(p0) }, 2)
    assertEq(unsafe { p2.sub(1).read() }, 20)
    assertEq(unsafe { p0.byteAdd(8).read() }, 30)
    assert(p0.isAligned())
    assert(addrEq(p0, &buf[0] as *const uint32))
    let rawSlice = sliceFromRawParts(p0, 4)
    assertEq(unsafe { (&*rawSlice).len() }, 4)

    var unaligned: [uint8; 8] = [0; 8]
    unsafe {
        writeUnaligned((&mut unaligned[1] as *mut uint8) as *mut uint32, 0x12345678 as uint32)
        assertEq(readUnaligned((&unaligned[1] as *const uint8) as *const uint32), 0x12345678 as uint32)
    }

    unsafe { assertUnchecked(true) }
    coldPath()
    assertEq(selectUnpredictable(true, 1 as int32, 2), 1)

    // ffi: CStr & CString.
    let cbytes: [uint8; 6] = [104, 101, 108, 108, 111, 0]
    let cs = CStr.fromBytesWithNul(cbytes.asSlice()).unwrap()
    assertEq(cs.countBytes(), 5)
    assertEq(cs.toStr().unwrap(), "hello")
    assertEq(cs.toBytesWithNul().len(), 6)
    assertEq(CStr.fromBytesWithNul(&cbytes[..5]).unwrapErr(), FromBytesWithNulError.NotNulTerminated)

    let badInterior: [uint8; 4] = [97, 0, 98, 0]
    assertEq(CStr.fromBytesWithNul(badInterior.asSlice()).unwrapErr(), FromBytesWithNulError.InteriorNul(1))
    let until = CStr.fromBytesUntilNul(badInterior.asSlice()).unwrap()
    assertEq(until.toStr().unwrap(), "a")

    let owned = CString.fromStr("world").unwrap()
    assertEq(owned.asCStr().toStr().unwrap(), "world")
    assertEq(owned.asBytes().len(), 5)
    assertEq(owned.asBytesWithNul().len(), 6)
    assertEq(owned.intoString().unwrap(), "world")

    let err = CString.new(badInterior.asSlice()).unwrapErr()
    assertEq(err.nulPosition(), 1)
}
