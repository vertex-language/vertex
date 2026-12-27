/// Error handling with the `Result` type (`core/result`).
///
/// `(T, error<E>)` is `Result<T, E>`, and `?`, `return (nil, err)` and
/// `if err != nil` are written in terms of this type and its `Try` and
/// `FromResidual` implementations, so the methods here make and match plain
/// `Result` values instead of using them.
package result

import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { Default } from "core/default"
import { Ordering, PartialEq, Eq, PartialOrd, Ord } from "core/cmp"
import { Hash, Hasher } from "core/hash"
import { Infallible, From } from "core/convert"
import { ControlFlow, FromResidual, Try, FnOnce, Deref, DerefMut } from "core/ops"
import { Option } from "core/option"
import { Debug } from "core/fmt"
import { unreachableUnchecked } from "core/hint"

/// `Result` is a type that represents either success (`Ok`) or failure (`Err`).
@mustUse("this `Result` may be an `Err` variant, which should be handled")
@lang("Result")
public enum Result<T, E> {
    @lang("Ok")
    Ok(T)
    @lang("Err")
    Err(E)
}

implement<T, E> Result<T, E> {
    public func isOk(&self) -> bool {
        match self {
            Result.Ok(_) => true
            Result.Err(_) => false
        }
    }

    public func isErr(&self) -> bool {
        !self.isOk()
    }

    public func isOkAnd<F: FnOnce(T) -> bool>(self, f: F) -> bool {
        match self {
            Result.Ok(x) => f(x)
            Result.Err(_) => false
        }
    }

    public func isErrAnd<F: FnOnce(E) -> bool>(self, f: F) -> bool {
        match self {
            Result.Ok(_) => false
            Result.Err(e) => f(e)
        }
    }

    public func ok(self) -> Option<T> {
        match self {
            Result.Ok(x) => Option.Some(x)
            Result.Err(_) => Option.None
        }
    }

    public func err(self) -> Option<E> {
        match self {
            Result.Ok(_) => Option.None
            Result.Err(e) => Option.Some(e)
        }
    }

    public func asRef(&self) -> Result<&T, &E> {
        match self {
            Result.Ok(x) => Result.Ok(x)
            Result.Err(e) => Result.Err(e)
        }
    }

    public func asMut(&mut self) -> Result<&mut T, &mut E> {
        match self {
            Result.Ok(x) => Result.Ok(x)
            Result.Err(e) => Result.Err(e)
        }
    }

    public func asDeref(&self) -> Result<&<T as Deref>.Target, &E> where T: Deref {
        match self {
            Result.Ok(x) => Result.Ok(x.deref())
            Result.Err(e) => Result.Err(e)
        }
    }

    public func asDerefMut(&mut self) -> Result<&mut <T as Deref>.Target, &mut E> where T: DerefMut {
        match self {
            Result.Ok(x) => Result.Ok(x.derefMut())
            Result.Err(e) => Result.Err(e)
        }
    }

    public func inspect<F: for<a> FnOnce(&a T)>(self, f: F) -> Result<T, E> {
        if let Result.Ok(x) = &self {
            f(x)
        }
        self
    }

    public func inspectErr<F: for<a> FnOnce(&a E)>(self, f: F) -> Result<T, E> {
        if let Result.Err(e) = &self {
            f(e)
        }
        self
    }

    /// Returns the contained `Ok` value without checking that the value is not an `Err`.
    public unsafe func unwrapUnchecked(self) -> T {
        match self {
            Result.Ok(t) => t
            Result.Err(_) => unsafe { unreachableUnchecked() }
        }
    }

    /// Returns the contained `Err` value without checking that the value is not an `Ok`.
    public unsafe func unwrapErrUnchecked(self) -> E {
        match self {
            Result.Ok(_) => unsafe { unreachableUnchecked() }
            Result.Err(e) => e
        }
    }

    public func map<U, F: FnOnce(T) -> U>(self, op: F) -> Result<U, E> {
        match self {
            Result.Ok(t) => Result.Ok(op(t))
            Result.Err(e) => Result.Err(e)
        }
    }

    public func mapOr<U, F: FnOnce(T) -> U>(self, default: U, f: F) -> U {
        match self {
            Result.Ok(t) => f(t)
            Result.Err(_) => default
        }
    }

    public func mapOrElse<U, D: FnOnce(E) -> U, F: FnOnce(T) -> U>(self, default: D, f: F) -> U {
        match self {
            Result.Ok(t) => f(t)
            Result.Err(e) => default(e)
        }
    }

    public func mapOrDefault<U: Default, F: FnOnce(T) -> U>(self, f: F) -> U {
        match self {
            Result.Ok(t) => f(t)
            Result.Err(_) => U.default()
        }
    }

    public func mapErr<F, O: FnOnce(E) -> F>(self, op: O) -> Result<T, F> {
        match self {
            Result.Ok(t) => Result.Ok(t)
            Result.Err(e) => Result.Err(op(e))
        }
    }

    public func and<U>(self, res: Result<U, E>) -> Result<U, E> {
        match self {
            Result.Ok(_) => res
            Result.Err(e) => Result.Err(e)
        }
    }

    public func andThen<U, F: FnOnce(T) -> Result<U, E>>(self, op: F) -> Result<U, E> {
        match self {
            Result.Ok(t) => op(t)
            Result.Err(e) => Result.Err(e)
        }
    }

    public func or<F>(self, res: Result<T, F>) -> Result<T, F> {
        match self {
            Result.Ok(v) => Result.Ok(v)
            Result.Err(_) => res
        }
    }

    public func orElse<F, O: FnOnce(E) -> Result<T, F>>(self, op: O) -> Result<T, F> {
        match self {
            Result.Ok(t) => Result.Ok(t)
            Result.Err(e) => op(e)
        }
    }


    public func unwrapOr(self, default: T) -> T {
        match self {
            Result.Ok(t) => t
            Result.Err(_) => default
        }
    }

    public func unwrapOrElse<F: FnOnce(E) -> T>(self, op: F) -> T {
        match self {
            Result.Ok(t) => t
            Result.Err(e) => op(e)
        }
    }
}

implement<T, E: Debug> Result<T, E> {
    /// The `Ok` value; panics with the error otherwise.
    @trackCaller
    public func unwrap(self) -> T {
        match self {
            Result.Ok(t) => t
            Result.Err(e) => panic("called `Result.unwrap()` on an `Err` value: {e:?}")
        }
    }

    /// The `Ok` value; panics with `msg` and the error otherwise.
    @trackCaller
    public func expect(self, msg: &string) -> T {
        match self {
            Result.Ok(t) => t
            Result.Err(e) => panic("{msg}: {e:?}")
        }
    }
}

implement<T: Debug, E> Result<T, E> {
    /// The `Err` value; panics with the `Ok` value otherwise.
    @trackCaller
    public func unwrapErr(self) -> E {
        match self {
            Result.Ok(t) => panic("called `Result.unwrapErr()` on an `Ok` value: {t:?}")
            Result.Err(e) => e
        }
    }

    /// The `Err` value; panics with `msg` and the `Ok` value otherwise.
    @trackCaller
    public func expectErr(self, msg: &string) -> E {
        match self {
            Result.Ok(t) => panic("{msg}: {t:?}")
            Result.Err(e) => e
        }
    }
}

implement<T, E> Result<Option<T>, E> {
    /// Transposes a `Result` of an `Option` into an `Option` of a `Result`.
    public func transpose(self) -> Option<Result<T, E>> {
        match self {
            Result.Ok(Option.Some(x)) => Option.Some(Result.Ok(x))
            Result.Ok(Option.None) => Option.None
            Result.Err(e) => Option.Some(Result.Err(e))
        }
    }
}

implement<T: Default, E> Result<T, E> {
    public func unwrapOrDefault(self) -> T {
        match self {
            Result.Ok(t) => t
            Result.Err(_) => T.default()
        }
    }
}

implement<T: Copy, E: Copy> Copy for Result<T, E> {}

implement<T: Clone, E: Clone> Clone for Result<T, E> {
    func clone(&self) -> Result<T, E> {
        match self {
            Result.Ok(x) => Result.Ok((*x).clone())
            Result.Err(e) => Result.Err((*e).clone())
        }
    }
}

implement<T: PartialEq<T>, E: PartialEq<E>> PartialEq<Result<T, E>> for Result<T, E> {
    func eq(&self, other: &Result<T, E>) -> bool {
        match (self, other) {
            (Result.Ok(a), Result.Ok(b)) => (*a).eq(b)
            (Result.Err(a), Result.Err(b)) => (*a).eq(b)
            _ => false
        }
    }
}

implement<T: Eq, E: Eq> Eq for Result<T, E> {}

implement<T: PartialOrd<T>, E: PartialOrd<E>> PartialOrd<Result<T, E>> for Result<T, E> {
    func partialCmp(&self, other: &Result<T, E>) -> Option<Ordering> {
        match (self, other) {
            (Result.Ok(a), Result.Ok(b)) => a.partialCmp(b)
            (Result.Err(a), Result.Err(b)) => a.partialCmp(b)
            (Result.Ok(_), Result.Err(_)) => Option.Some(Ordering.Less)
            (Result.Err(_), Result.Ok(_)) => Option.Some(Ordering.Greater)
        }
    }
}

implement<T: Ord, E: Ord> Ord for Result<T, E> {
    func cmp(&self, other: &Result<T, E>) -> Ordering {
        match (self, other) {
            (Result.Ok(a), Result.Ok(b)) => a.cmp(b)
            (Result.Err(a), Result.Err(b)) => a.cmp(b)
            (Result.Ok(_), Result.Err(_)) => Ordering.Less
            (Result.Err(_), Result.Ok(_)) => Ordering.Greater
        }
    }
}

implement<T, E> Try for Result<T, E> {
    type Output = T
    type Residual = Result<Infallible, E>

    func fromOutput(output: T) -> Result<T, E> {
        Result.Ok(output)
    }

    func branch(self) -> ControlFlow<Result<Infallible, E>, T> {
        match self {
            Result.Ok(v) => ControlFlow.Continue(v)
            Result.Err(e) => ControlFlow.Break(Result.Err(e))
        }
    }
}

implement<T, E, F: From<E>> FromResidual<Result<Infallible, E>> for Result<T, F> {
    func fromResidual(residual: Result<Infallible, E>) -> Result<T, F> {
        if let Result.Err(e) = residual {
            Result.Err(F.from(e))
        } else {
            loop {}
        }
    }
}

implement<T: Hash, E: Hash> Hash for Result<T, E> {
    func hash<H: Hasher>(&self, state: &mut H) {
        match self {
            Result.Ok(v) => {
                state.writeU8(0)
                v.hash(state)
            }
            Result.Err(e) => {
                state.writeU8(1)
                e.hash(state)
            }
        }
    }
}
