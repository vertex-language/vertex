// The `Listener` trait shared by `TcpListener`, Unix sockets and TLS
// wrappers so servers can accept connections over any transport.

package net

import { Send, Sized } from "core/marker"
import { Display } from "core/fmt"
import { Box } from "alloc/boxed"
import { Arc } from "alloc/sync"
import { Reader, Writer, Error } from "std/io"

/// A socket or wrapper that accepts incoming connections (Go's `net.Listener`).
///
/// `TcpListener` implements it, and `tls.Listener` or Unix listeners can too,
/// so a server function generic over `L: Listener` serves any transport.
public trait Listener {
    type Stream: Reader + Writer + Send
    type Address: Display + Send

    /// Waits for the next connection and returns it with the peer's address.
    async func accept(&self) raises Error -> (Self.Stream, Self.Address)

    /// The address this listener is bound to.
    func localAddress(&self) raises Error -> Self.Address
}

implement<a, L: Listener + ?Sized> Listener for &a L {
    type Stream = L.Stream
    type Address = L.Address

    async func accept(&self) raises Error -> (L.Stream, L.Address) { (**self).accept().await? }
    func localAddress(&self) raises Error -> L.Address { (**self).localAddress()? }
}

implement<L: Listener + ?Sized> Listener for Box<L> {
    type Stream = L.Stream
    type Address = L.Address

    async func accept(&self) raises Error -> (L.Stream, L.Address) { (**self).accept().await? }
    func localAddress(&self) raises Error -> L.Address { (**self).localAddress()? }
}

implement<L: Listener> Listener for Arc<L> {
    type Stream = L.Stream
    type Address = L.Address

    async func accept(&self) raises Error -> (L.Stream, L.Address) { (**self).accept().await? }
    func localAddress(&self) raises Error -> L.Address { (**self).localAddress()? }
}
