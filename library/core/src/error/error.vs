/// Interfaces for working with errors (`core/error`).
package error

import { Debug, Display, Error as FmtError } from "core/fmt"
import { Option } from "core/option"
import { TypeId } from "core/any"

/// `Error` is a trait representing the basic expectations for error values.
public trait Error: Debug + Display {
    /// Returns the lower-level source of this error, if any.
    func source(&self) -> Option<&dyn Error> {
        Option.None
    }

    /// Returns the `TypeId` of this error for `dyn Error` downcasting.
    func errorTypeId(&self) -> TypeId where Self: static {
        TypeId.of<Self>()
    }
}

implement dyn Error {
    /// Returns `true` if the inner type is the same as `T`.
    public func is<T: Error + static>(&self) -> bool {
        self.errorTypeId() == TypeId.of<T>()
    }

    /// Returns some reference to the inner value if it is of type `T`, or `None`.
    public func downcastRef<T: Error + static>(&self) -> Option<&T> {
        if self.is<T>() {
            Option.Some(unsafe { &*(self as *const dyn Error as *const T) })
        } else {
            Option.None
        }
    }

    /// Returns some mutable reference to the inner value if it is of type `T`, or `None`.
    public func downcastMut<T: Error + static>(&mut self) -> Option<&mut T> {
        if self.is<T>() {
            Option.Some(unsafe { &mut *(self as *mut dyn Error as *mut T) })
        } else {
            Option.None
        }
    }
}

implement Error for FmtError {}
