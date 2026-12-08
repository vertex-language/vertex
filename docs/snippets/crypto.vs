package main

import crypto, { ChaCha20Poly1305, Hkdf, Hmac, Sha256 } from "crypto"

func main() -> crypto.Result<()> {
    println("{}", Sha256.hash(b"hello, vertex"))

    let tag = Hmac<Sha256>.sign(b"api key", b"GET /orders")
    Hmac<Sha256>.verify(b"api key", b"GET /orders", tag.asBytes())?

    let key = Hkdf<Sha256>.deriveKey(b"shared secret", b"salt", b"chat v1", 32)?
    let aead = ChaCha20Poly1305.fromKey(&key)?
    let nonce = [0u8; 12] // one message per key here; never reuse a nonce
    let sealed = aead.seal(&nonce, b"meet at noon", b"")
    let opened = aead.open(&nonce, &sealed, b"")?
    println("{} bytes sealed, {} opened", sealed.len(), opened.len())
    Ok(())
}
