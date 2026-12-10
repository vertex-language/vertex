//! The byte format underneath metadata: LEB128 integers, length-prefixed
//! strings (rustc's `rustc_serialize::opaque`).

pub struct Encoder {
    pub buf: Vec<u8>,
}

impl Encoder {
    pub fn new() -> Encoder {
        Encoder { buf: Vec::new() }
    }

    #[inline]
    pub fn position(&self) -> usize {
        self.buf.len()
    }

    #[inline]
    pub fn u8(&mut self, v: u8) {
        self.buf.push(v);
    }

    #[inline]
    pub fn bool(&mut self, v: bool) {
        self.buf.push(v as u8);
    }

    #[inline]
    pub fn u128(&mut self, mut v: u128) {
        loop {
            let byte = (v & 0x7f) as u8;
            v >>= 7;
            if v == 0 {
                self.buf.push(byte);
                return;
            }
            self.buf.push(byte | 0x80);
        }
    }

    #[inline]
    pub fn u64(&mut self, v: u64) {
        self.u128(v as u128);
    }

    #[inline]
    pub fn u32(&mut self, v: u32) {
        self.u128(v as u128);
    }

    #[inline]
    pub fn usize(&mut self, v: usize) {
        self.u128(v as u128);
    }

    /// A signed integer, zigzag-encoded so small negatives stay short.
    #[inline]
    pub fn i128(&mut self, v: i128) {
        self.u128(((v << 1) ^ (v >> 127)) as u128);
    }

    pub fn bytes(&mut self, b: &[u8]) {
        self.usize(b.len());
        self.buf.extend_from_slice(b);
    }

    pub fn str(&mut self, s: &str) {
        self.bytes(s.as_bytes());
    }
}

#[derive(Clone)]
pub struct Decoder<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Decoder<'a> {
    pub fn new(data: &'a [u8], pos: usize) -> Decoder<'a> {
        Decoder { data, pos }
    }

    #[inline]
    pub fn position(&self) -> usize {
        self.pos
    }

    #[inline]
    pub fn u8(&mut self) -> u8 {
        let b = self.data[self.pos];
        self.pos += 1;
        b
    }

    #[inline]
    pub fn bool(&mut self) -> bool {
        self.u8() != 0
    }

    #[inline]
    pub fn u128(&mut self) -> u128 {
        let mut v: u128 = 0;
        let mut shift = 0;
        loop {
            let byte = self.u8();
            v |= ((byte & 0x7f) as u128) << shift;
            if byte & 0x80 == 0 {
                return v;
            }
            shift += 7;
        }
    }

    #[inline]
    pub fn u64(&mut self) -> u64 {
        self.u128() as u64
    }

    #[inline]
    pub fn u32(&mut self) -> u32 {
        self.u128() as u32
    }

    #[inline]
    pub fn usize(&mut self) -> usize {
        self.u128() as usize
    }

    #[inline]
    pub fn i128(&mut self) -> i128 {
        let u = self.u128();
        ((u >> 1) as i128) ^ -((u & 1) as i128)
    }

    pub fn bytes(&mut self) -> &'a [u8] {
        let len = self.usize();
        let b = &self.data[self.pos..self.pos + len];
        self.pos += len;
        b
    }

    pub fn str(&mut self) -> &'a str {
        std::str::from_utf8(self.bytes()).expect("metadata strings are UTF-8")
    }
}
