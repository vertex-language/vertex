//! Crate metadata (rustc's `rustc_metadata`): what a compiled crate tells
//! the crates that use it, so they don't have to parse and check it again.
//!
//! A `.vmeta` file holds a crate's definitions and packages (for name
//! resolution), each definition's types, signatures, predicates, impls and
//! attributes (for type checking), the MIR of every body (for code
//! generation and compile-time evaluation), its lang items and native
//! libraries, and its source files (for spans in messages and panics).
//!
//! vsc numbers every definition of a compilation in one table, the crate's
//! own first, then each dependency's. A loaded crate's definitions are
//! appended the same way a parsed dependency's are; the resolver turns its
//! packages into modules ([`vsc_resolve::LoadedCrate`]) and [`MetadataStore`]
//! answers the type system's queries about them.
//!
//! The format: a header (`MAGIC`, `FORMAT_VERSION`, the root's position),
//! then sections written with [`opaque`], then a root listing where each
//! section is. Per-definition data is reached through a table of fixed-size
//! entries, so a compile reads only what it uses.

mod codec;
mod decoder;
mod encoder;
mod macros;
mod opaque;

pub use decoder::{CrateMetadata, MetadataStore, load_crates};
pub use encoder::{DepInfo, encode_metadata};

/// The first bytes of every `.vmeta` file.
pub(crate) const MAGIC: &[u8] = b"VSCMETA\0";

/// Bump when the format changes: files of another version are refused.
pub(crate) const FORMAT_VERSION: u32 = 6;

/// The parts a definition's entry can have.
pub(crate) mod tag {
    pub const GENERICS: u8 = 1;
    pub const TYPE_OF: u8 = 2;
    pub const FN_SIG: u8 = 3;
    pub const PREDICATES: u8 = 4;
    pub const ITEM_BOUNDS: u8 = 5;
    pub const ADT_DEF: u8 = 6;
    pub const IMPL_TRAIT_REF: u8 = 7;
    pub const ASSOC_ITEMS: u8 = 8;
    pub const REPR: u8 = 9;
    pub const DESTRUCTOR: u8 = 10;
    pub const CODEGEN_ATTRS: u8 = 11;
    pub const MIR: u8 = 12;
    pub const UPVARS: u8 = 13;
    pub const COROUTINE_LAYOUT: u8 = 14;
    pub const OPAQUE_HIDDEN: u8 = 15;
    pub const FN_DEF_SPAN: u8 = 16;
    pub const INTRINSIC: u8 = 17;
    pub const MUST_USE: u8 = 18;
    pub const NEGATIVE_IMPL: u8 = 19;
    pub const IMPL_SELF_NAME: u8 = 20;
    pub const CONST_INT: u8 = 21;
    pub const FOREIGN_ABI: u8 = 22;
    pub const HAS_BODY: u8 = 23;
    pub const CLOSURE_KIND: u8 = 24;
}

/// A file's size and modification time (in nanoseconds), to notice edits.
pub(crate) fn file_stamp(path: &std::path::Path) -> Option<(u64, u128)> {
    let meta = std::fs::metadata(path).ok()?;
    let mtime = meta.modified().ok()?.duration_since(std::time::UNIX_EPOCH).ok()?.as_nanos();
    Some((meta.len(), mtime))
}

/// Identifies the compiler binary (its size and modification time), so
/// metadata written by another build of vsc is noticed: the format version
/// alone can't tell when a change to vsc changed what it writes.
pub fn compiler_stamp() -> String {
    std::env::current_exe()
        .ok()
        .and_then(|exe| file_stamp(&exe))
        .map_or_else(|| "unknown".to_string(), |(len, mtime)| format!("{len}-{mtime}"))
}

/// A hash of a metadata file's contents (FNV-1a, 64 bits).
pub(crate) fn fingerprint(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h = (h ^ u64::from(b)).wrapping_mul(0x0100_0000_01b3);
    }
    h
}
