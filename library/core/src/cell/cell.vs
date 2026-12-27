/// Shareable mutable containers (`core/cell`).
package cell

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { PartialEq, Eq, PartialOrd, Ord, Ordering } from "core/cmp"
import { Debug, Display, Formatter, Error as FmtError } from "core/fmt"
import { Error } from "core/error"
import { Option } from "core/option"
import { Result } from "core/result"
import { Deref, DerefMut, Drop, FnOnce } from "core/ops"
import { replace as memReplace, forget } from "core/mem"
import { read as ptrRead, write as ptrWrite } from "core/ptr"
import { fromRawParts } from "core/slice"
import { panicMsg } from "core/panicking"

/// The core primitive for interior mutability in Vertex.
@lang("UnsafeCell")
public struct UnsafeCell<T> {
    value: T
}

implement<T> UnsafeCell<T> {
    public func new(value: T) -> UnsafeCell<T> {
        UnsafeCell { value }
    }

    public func intoInner(self) -> T {
        self.value
    }

    public func get(&self) -> *mut T {
        &self.value as *const T as *mut T
    }

    public func getMut(&mut self) -> &mut T {
        &mut self.value
    }
}

implement<T: Default> Default for UnsafeCell<T> {
    func default() -> UnsafeCell<T> {
        UnsafeCell.new(T.default())
    }
}

/// A mutable memory location.
public struct Cell<T> {
    value: UnsafeCell<T>
}

implement<T> Cell<T> {
    public func new(value: T) -> Cell<T> {
        Cell { value: UnsafeCell.new(value) }
    }

    public func set(&self, val: T) {
        let old = self.replace(val)
        let _ = old
    }

    public func replace(&self, val: T) -> T {
        unsafe {
            let p = self.value.get()
            let old = ptrRead(p as *const T)
            ptrWrite(p, val)
            old
        }
    }

    public func swap(&self, other: &Cell<T>) {
        if (self as *const Cell<T> as uint) == (other as *const Cell<T> as uint) {
            return
        }
        unsafe {
            let a = self.value.get()
            let b = other.value.get()
            let tmp = ptrRead(a as *const T)
            ptrWrite(a, ptrRead(b as *const T))
            ptrWrite(b, tmp)
        }
    }

    public func intoInner(self) -> T {
        self.value.intoInner()
    }

    public func asPtr(&self) -> *mut T {
        self.value.get()
    }

    public func getMut(&mut self) -> &mut T {
        self.value.getMut()
    }

    /// Returns a `&Cell<T>` from a `&mut T`.
    public func fromMut<a>(t: &a mut T) -> &a Cell<T> {
        unsafe { &*(t as *mut T as *const Cell<T>) }
    }
}

implement<T: Copy> Cell<T> {
    public func get(&self) -> T {
        unsafe { ptrRead(self.value.get() as *const T) }
    }

    /// Updates the contained value using a function and returns the new value.
    public func update<F: FnOnce(T) -> T>(&self, f: F) -> T {
        let newVal = f(self.get())
        self.set(newVal)
        newVal
    }
}

implement<T: Default> Cell<T> {
    public func take(&self) -> T {
        self.replace(T.default())
    }
}

implement<T, const N: uint> Cell<[T; N]> {
    /// Returns a `&[Cell<T>]` from a `&Cell<[T; N]>`.
    public func asSliceOfCells<a>(&a self) -> &a [Cell<T>] {
        unsafe { fromRawParts(self.asPtr() as *const Cell<T>, N) }
    }
}

/// Converts a `&mut [T]` into `&[Cell<T>]` (matching `Cell::from_mut(s).as_slice_of_cells()`).
public func asSliceOfCells<a, T>(s: &a mut [T]) -> &a [Cell<T>] {
    unsafe { fromRawParts(s.asMutPtr() as *const Cell<T>, s.len()) }
}

implement<T: Default> Default for Cell<T> {
    func default() -> Cell<T> {
        Cell.new(T.default())
    }
}

implement<T: Copy> Clone for Cell<T> {
    func clone(&self) -> Cell<T> {
        Cell.new(self.get())
    }
}

implement<T: Copy + PartialEq> PartialEq for Cell<T> {
    func eq(&self, other: &Cell<T>) -> bool {
        self.get().eq(&other.get())
    }
}

implement<T: Copy + Eq> Eq for Cell<T> {}

implement<T: Copy + Debug> Debug for Cell<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        var ds = f.debugStruct("Cell")
        let v = self.get()
        ds.field("value", &v).finish()?
    }
}

// ---------------------------------------------------------------------------
// RefCell<T>, Ref<a, T>, RefMut<a, T>
// ---------------------------------------------------------------------------

/// An error returned by `RefCell.tryBorrow`.
public struct BorrowError

implement Copy for BorrowError {}
implement Clone for BorrowError {
    func clone(&self) -> BorrowError { BorrowError }
}
implement PartialEq for BorrowError {
    func eq(&self, _other: &BorrowError) -> bool { true }
}
implement Eq for BorrowError {}
implement Debug for BorrowError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr("BorrowError")? }
}
implement Display for BorrowError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr("already mutably borrowed")? }
}
implement Error for BorrowError {}

/// An error returned by `RefCell.tryBorrowMut`.
public struct BorrowMutError

implement Copy for BorrowMutError {}
implement Clone for BorrowMutError {
    func clone(&self) -> BorrowMutError { BorrowMutError }
}
implement PartialEq for BorrowMutError {
    func eq(&self, _other: &BorrowMutError) -> bool { true }
}
implement Eq for BorrowMutError {}
implement Debug for BorrowMutError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr("BorrowMutError")? }
}
implement Display for BorrowMutError {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { f.writeStr("already borrowed")? }
}
implement Error for BorrowMutError {}

const UNUSED: int = 0
const WRITING: int = -1

/// Wraps a borrowed reference to a value in a `RefCell` box.
public struct Ref<a, T: ?Sized> {
    value: &a T
    borrow: &a Cell<int>
}

implement<a, T: ?Sized> Ref<a, T> {
    /// Copies a `Ref` (incrementing the shared borrow count).
    public func clone(orig: &Ref<a, T>) -> Ref<a, T> {
        let cur = orig.borrow.get()
        orig.borrow.set(cur + 1)
        Ref { value: orig.value, borrow: orig.borrow }
    }

    /// Makes a new `Ref` for a component of the borrowed data.
    public func map<U: ?Sized, F: FnOnce(&a T) -> &a U>(orig: Ref<a, T>, f: F) -> Ref<a, U> {
        let value = orig.value
        let borrow = orig.borrow
        forget(orig)
        Ref { value: f(value), borrow }
    }

    /// Makes a new `Ref` for an optional component of the borrowed data.
    public func filterMap<U: ?Sized, F: FnOnce(&a T) -> Option<&a U>>(orig: Ref<a, T>, f: F) -> Result<Ref<a, U>, Ref<a, T>> {
        match f(orig.value) {
            Option.Some(v) => {
                let borrow = orig.borrow
                forget(orig)
                Result.Ok(Ref { value: v, borrow })
            }
            Option.None => Result.Err(orig)
        }
    }
}

implement<a, T: ?Sized> Deref for Ref<a, T> {
    type Target = T
    func deref(&self) -> &T { self.value }
}

implement<a, T: ?Sized> Drop for Ref<a, T> {
    func drop(&mut self) {
        self.borrow.set(self.borrow.get() - 1)
    }
}

implement<a, T: ?Sized + Debug> Debug for Ref<a, T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { Debug.fmt(self.value, f)? }
}

implement<a, T: ?Sized + Display> Display for Ref<a, T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { Display.fmt(self.value, f)? }
}

/// A wrapper type for a mutably borrowed value from a `RefCell<T>`.
public struct RefMut<a, T: ?Sized> {
    value: &a mut T
    borrow: &a Cell<int>
}

implement<a, T: ?Sized> RefMut<a, T> {
    /// Makes a new `RefMut` for a component of the borrowed data.
    public func map<U: ?Sized, F: FnOnce(&a mut T) -> &a mut U>(orig: RefMut<a, T>, f: F) -> RefMut<a, U> {
        let borrow = orig.borrow
        let raw = (&*orig.value) as *const T as *mut T
        forget(orig)
        RefMut { value: f(unsafe { &mut *raw }), borrow }
    }

    /// Makes a new `RefMut` for an optional component of the borrowed data.
    public func filterMap<U: ?Sized, F: FnOnce(&a mut T) -> Option<&a mut U>>(orig: RefMut<a, T>, f: F) -> Result<RefMut<a, U>, RefMut<a, T>> {
        let borrow = orig.borrow
        let raw = (&*orig.value) as *const T as *mut T
        match f(unsafe { &mut *raw }) {
            Option.Some(v) => {
                forget(orig)
                Result.Ok(RefMut { value: v, borrow })
            }
            Option.None => Result.Err(orig)
        }
    }
}

implement<a, T: ?Sized> Deref for RefMut<a, T> {
    type Target = T
    func deref(&self) -> &T { &*self.value }
}

implement<a, T: ?Sized> DerefMut for RefMut<a, T> {
    func derefMut(&mut self) -> &mut T { &mut *self.value }
}

implement<a, T: ?Sized> Drop for RefMut<a, T> {
    func drop(&mut self) {
        self.borrow.set(UNUSED)
    }
}

implement<a, T: ?Sized + Debug> Debug for RefMut<a, T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { Debug.fmt(self.value, f)? }
}

implement<a, T: ?Sized + Display> Display for RefMut<a, T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> { Display.fmt(self.value, f)? }
}

/// A mutable memory location with dynamically checked borrow rules.
public struct RefCell<T> {
    borrow: Cell<int>
    value: UnsafeCell<T>
}

implement<T> RefCell<T> {
    /// Creates a new `RefCell` containing `value`.
    public func new(value: T) -> RefCell<T> {
        RefCell { borrow: Cell.new(UNUSED), value: UnsafeCell.new(value) }
    }

    /// Consumes the `RefCell`, returning the wrapped value.
    public func intoInner(self) -> T {
        self.value.intoInner()
    }

    /// Replaces the wrapped value with a new one, returning the old value.
    @trackCaller
    public func replace(&self, t: T) -> T {
        var r = self.borrowMut()
        memReplace(&mut *r, t)
    }

    /// Replaces the wrapped value with a new one computed from `f`, returning the old value.
    @trackCaller
    public func replaceWith<F: for<a> FnOnce(&a mut T) -> T>(&self, f: F) -> T {
        var r = self.borrowMut()
        let replacement = f(&mut *r)
        memReplace(&mut *r, replacement)
    }

    /// Swaps the wrapped value of `self` with the wrapped value of `other`.
    @trackCaller
    public func swap(&self, other: &RefCell<T>) {
        if (self as *const RefCell<T> as uint) == (other as *const RefCell<T> as uint) {
            return
        }
        var a = self.borrowMut()
        var b = other.borrowMut()
        let tmp = unsafe { ptrRead(&*a as *const T) }
        unsafe {
            ptrWrite(&mut *a as *mut T, ptrRead(&*b as *const T))
            ptrWrite(&mut *b as *mut T, tmp)
        }
    }

    /// Immutably borrows the wrapped value. Panics if currently mutably borrowed.
    @trackCaller
    public func borrow<a>(&a self) -> Ref<a, T> {
        match self.tryBorrow() {
            Result.Ok(b) => b
            Result.Err(_) => panicMsg("already mutably borrowed: BorrowError")
        }
    }

    /// Immutably borrows the wrapped value, returning an error if currently mutably borrowed.
    public func tryBorrow<a>(&a self) -> (Ref<a, T>, error<BorrowError>) {
        let cur = self.borrow.get()
        if cur < 0 {
            return (nil, BorrowError)
        }
        self.borrow.set(cur + 1)
        Ref { value: unsafe { &*self.value.get() }, borrow: &self.borrow }
    }

    /// Mutably borrows the wrapped value. Panics if currently borrowed.
    @trackCaller
    public func borrowMut<a>(&a self) -> RefMut<a, T> {
        match self.tryBorrowMut() {
            Result.Ok(b) => b
            Result.Err(_) => panicMsg("already borrowed: BorrowMutError")
        }
    }

    /// Mutably borrows the wrapped value, returning an error if currently borrowed.
    public func tryBorrowMut<a>(&a self) -> (RefMut<a, T>, error<BorrowMutError>) {
        if self.borrow.get() != UNUSED {
            return (nil, BorrowMutError)
        }
        self.borrow.set(WRITING)
        RefMut { value: unsafe { &mut *self.value.get() }, borrow: &self.borrow }
    }

    /// Returns a raw pointer to the underlying data in this cell.
    public func asPtr(&self) -> *mut T {
        self.value.get()
    }

    /// Returns a mutable reference to the underlying data.
    public func getMut(&mut self) -> &mut T {
        self.value.getMut()
    }
}

implement<T: Default> RefCell<T> {
    /// Takes the wrapped value, leaving `Default.default()` in its place.
    @trackCaller
    public func take(&self) -> T {
        self.replace(T.default())
    }
}

implement<T: Default> Default for RefCell<T> {
    func default() -> RefCell<T> { RefCell.new(T.default()) }
}

implement<T: Clone> Clone for RefCell<T> {
    func clone(&self) -> RefCell<T> { RefCell.new(self.borrow().clone()) }
}

implement<T: PartialEq> PartialEq for RefCell<T> {
    func eq(&self, other: &RefCell<T>) -> bool {
        PartialEq.eq(&*self.borrow(), &*other.borrow())
    }
}

implement<T: Eq> Eq for RefCell<T> {}

implement<T: PartialOrd> PartialOrd for RefCell<T> {
    func partialCmp(&self, other: &RefCell<T>) -> Option<Ordering> {
        PartialOrd.partialCmp(&*self.borrow(), &*other.borrow())
    }
}

implement<T: Ord> Ord for RefCell<T> {
    func cmp(&self, other: &RefCell<T>) -> Ordering {
        Ord.cmp(&*self.borrow(), &*other.borrow())
    }
}

implement<T: Debug> Debug for RefCell<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match self.tryBorrow() {
            Result.Ok(b) => {
                var ds = f.debugStruct("RefCell")
                ds.field("value", &*b).finish()?
            }
            Result.Err(_) => f.writeStr("RefCell { value: <borrowed> }")?
        }
    }
}

// ---------------------------------------------------------------------------
// OnceCell<T>
// ---------------------------------------------------------------------------

/// A cell which can nominally be written to only once.
public struct OnceCell<T> {
    inner: UnsafeCell<Option<T>>
}

implement<T> OnceCell<T> {
    /// Creates a new empty cell.
    public func new() -> OnceCell<T> {
        OnceCell { inner: UnsafeCell.new(Option.None) }
    }

    /// Gets the reference to the underlying value, or `None` if empty.
    public func get(&self) -> Option<&T> {
        unsafe { (&*self.inner.get()).asRef() }
    }

    /// Gets the mutable reference to the underlying value, or `None` if empty.
    public func getMut(&mut self) -> Option<&mut T> {
        self.inner.getMut().asMut()
    }

    /// Sets the contents of the cell to `value`. Returns `Err(value)` if already full.
    public func set(&self, value: T) -> Result<(), T> {
        let slot = unsafe { &mut *self.inner.get() }
        if slot.isSome() {
            return Result.Err(value)
        }
        *slot = Option.Some(value)
        Result.Ok(())
    }

    /// Gets the contents of the cell, initializing it with `f` if empty.
    public func getOrInit<F: FnOnce() -> T>(&self, f: F) -> &T {
        if let Option.Some(v) = self.get() {
            return v
        }
        let val = f()
        let _ = self.set(val)
        self.get().unwrap()
    }

    /// Gets the contents of the cell, initializing it with `f` if empty.
    public func getOrTryInit<E, F: FnOnce() -> (T, error<E>)>(&self, f: F) -> (&T, error<E>) {
        if let Option.Some(v) = self.get() {
            return v
        }
        let val = f()?
        let _ = self.set(val)
        self.get().unwrap()
    }

    /// Consumes the cell, returning the wrapped value.
    public func intoInner(self) -> Option<T> {
        self.inner.intoInner()
    }

    /// Takes the value out of this `OnceCell`, moving it back to an uninitialized state.
    public func take(&mut self) -> Option<T> {
        self.inner.getMut().take()
    }
}

implement<T> Default for OnceCell<T> {
    func default() -> OnceCell<T> { OnceCell.new() }
}

implement<T: Clone> Clone for OnceCell<T> {
    func clone(&self) -> OnceCell<T> {
        let cell = OnceCell.new()
        if let Option.Some(v) = self.get() {
            let _ = cell.set(v.clone())
        }
        cell
    }
}

implement<T: PartialEq> PartialEq for OnceCell<T> {
    func eq(&self, other: &OnceCell<T>) -> bool {
        self.get() == other.get()
    }
}

implement<T: Eq> Eq for OnceCell<T> {}

implement<T: Debug> Debug for OnceCell<T> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        var dt = f.debugTuple("OnceCell")
        match self.get() {
            Option.Some(v) => dt.field(v).finish()?
            Option.None => f.writeStr("OnceCell(Uninit)")?
        }
    }
}

// ---------------------------------------------------------------------------
// LazyCell<T, F>
// ---------------------------------------------------------------------------

enum LazyState<T, F> {
    Uninit(F)
    Init(T)
    Poisoned
}

/// A value which is initialized on the first access.
public struct LazyCell<T, F> {
    state: UnsafeCell<LazyState<T, F>>
}

implement<T, F> LazyCell<T, F> {
    /// Creates a new lazy value with the given initializing function.
    public func new(f: F) -> LazyCell<T, F> {
        LazyCell { state: UnsafeCell.new(LazyState.Uninit(f)) }
    }
}

implement<T, F: FnOnce() -> T> LazyCell<T, F> {
    /// Forces the evaluation of this lazy value and returns a reference to the result.
    @trackCaller
    public func force(this: &LazyCell<T, F>) -> &T {
        let statePtr = this.state.get()
        match unsafe { &*statePtr } {
            LazyState.Init(v) => return v
            LazyState.Poisoned => panicMsg("LazyCell instance has previously been poisoned")
            LazyState.Uninit(_) => {}
        }
        let prev = unsafe { memReplace(&mut *statePtr, LazyState.Poisoned) }
        match prev {
            LazyState.Uninit(f) => {
                let val = f()
                unsafe { *statePtr = LazyState.Init(val) }
                match unsafe { &*statePtr } {
                    LazyState.Init(v) => v
                    _ => unreachable()
                }
            }
            _ => unreachable()
        }
    }
}

implement<T, F: FnOnce() -> T> Deref for LazyCell<T, F> {
    type Target = T
    func deref(&self) -> &T {
        LazyCell.force(self)
    }
}

implement<T: Debug, F> Debug for LazyCell<T, F> {
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        match unsafe { &*self.state.get() } {
            LazyState.Init(v) => {
                var ds = f.debugStruct("LazyCell")
                ds.field("value", v).finish()?
            }
            _ => f.writeStr("LazyCell { <uninit> }")?
        }
    }
}
