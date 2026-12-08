//! Filesystem manipulation operations (`std/fs`).
//!
//! Blocking operations carry the `Blocking` suffix per Vertex's stdlib
//! conventions (`readTextBlocking`, `writeTextBlocking`, `File.openBlocking`, …).
//! Async wrappers (`readText`, `writeText`, …) are provided once the `task`
//! runtime is wired in.

package fs

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { Drop } from "core/ops"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { fromUtf8 } from "core/str"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"
import {
    Error, ErrorKind, Result, BlockingReader, BlockingWriter,
    cStringBytes, cStrToString, copyBlocking as ioCopyBlocking,
} from "std/io"
import { Path } from "std/path"
import { spawnBlocking } from "std/task"

@cfg(not(any(target_os = "linux", target_os = "android")))
const O_RDONLY: c_int = 0
@cfg(not(any(target_os = "linux", target_os = "android")))
const O_WRONLY: c_int = 1
@cfg(not(any(target_os = "linux", target_os = "android")))
const O_RDWR: c_int = 2
@cfg(not(any(target_os = "linux", target_os = "android")))
const O_APPEND: c_int = 8
@cfg(not(any(target_os = "linux", target_os = "android")))
const O_CREAT: c_int = 512
@cfg(not(any(target_os = "linux", target_os = "android")))
const O_TRUNC: c_int = 1024
@cfg(not(any(target_os = "linux", target_os = "android")))
const O_EXCL: c_int = 2048

@cfg(any(target_os = "linux", target_os = "android"))
const O_RDONLY: c_int = 0
@cfg(any(target_os = "linux", target_os = "android"))
const O_WRONLY: c_int = 1
@cfg(any(target_os = "linux", target_os = "android"))
const O_RDWR: c_int = 2
@cfg(any(target_os = "linux", target_os = "android"))
const O_CREAT: c_int = 64
@cfg(any(target_os = "linux", target_os = "android"))
const O_EXCL: c_int = 128
@cfg(any(target_os = "linux", target_os = "android"))
const O_TRUNC: c_int = 512
@cfg(any(target_os = "linux", target_os = "android"))
const O_APPEND: c_int = 1024

const S_IFMT: uint32 = 0xF000
const S_IFDIR: uint32 = 0x4000
const S_IFREG: uint32 = 0x8000
const S_IFLNK: uint32 = 0xA000

const DT_DIR: uint8 = 4
const DT_REG: uint8 = 8

unsafe extern "C" {
    func open(path: *const uint8, oflag: c_int, ...) -> c_int
    func close(fd: c_int) -> c_int
    func read(fd: c_int, buf: *mut uint8, count: uint) -> int
    func write(fd: c_int, buf: *const uint8, count: uint) -> int
    func fsync(fd: c_int) -> c_int
    func access(path: *const uint8, mode: c_int) -> c_int
    func mkdir(path: *const uint8, mode: uint32) -> c_int
    func unlink(path: *const uint8) -> c_int
    func rmdir(path: *const uint8) -> c_int
    func rename(oldPath: *const uint8, newPath: *const uint8) -> c_int
    func stat(path: *const uint8, buf: *mut uint8) -> c_int
    func fstat(fd: c_int, buf: *mut uint8) -> c_int
    func opendir(path: *const uint8) -> *mut uint8
    func readdir(dir: *mut uint8) -> *const uint8
    func closedir(dir: *mut uint8) -> c_int
}

@cfg(not(any(target_os = "linux", target_os = "android")))
func decodeStatBuf(buf: &[uint8; 160]) -> Metadata {
    // macOS arm64: offsetof(st_mode) = 4 (u16), offsetof(st_size) = 96 (i64)
    let mode = (buf[4] as uint32) | ((buf[5] as uint32) << 8)
    var size: uint64 = 0
    var i: uint = 0
    while i < 8 {
        size = size | ((buf[96 + i] as uint64) << (i * 8))
        i += 1
    }
    Metadata { size, mode }
}

@cfg(any(target_os = "linux", target_os = "android"))
func decodeStatBuf(buf: &[uint8; 160]) -> Metadata {
    // Linux x86_64: offsetof(st_mode) = 24 (u32), offsetof(st_size) = 48 (i64)
    let mode = (buf[24] as uint32)
        | ((buf[25] as uint32) << 8)
        | ((buf[26] as uint32) << 16)
        | ((buf[27] as uint32) << 24)
    var size: uint64 = 0
    var i: uint = 0
    while i < 8 {
        size = size | ((buf[48 + i] as uint64) << (i * 8))
        i += 1
    }
    Metadata { size, mode }
}

@cfg(not(any(target_os = "linux", target_os = "android")))
unsafe func decodeDirent(entry: *const uint8) -> (string, uint8) {
    // macOS arm64: offsetof(d_type) = 20, offsetof(d_name) = 21
    let dtype = unsafe { *entry.add(20) }
    let name = unsafe { cStrToString(entry.add(21)) }
    (name, dtype)
}

@cfg(any(target_os = "linux", target_os = "android"))
unsafe func decodeDirent(entry: *const uint8) -> (string, uint8) {
    // Linux: offsetof(d_type) = 18, offsetof(d_name) = 19
    let dtype = unsafe { *entry.add(18) }
    let name = unsafe { cStrToString(entry.add(19)) }
    (name, dtype)
}

/// Metadata information about a file or directory.
public struct Metadata {
    size: uint64
    mode: uint32
}

implement Copy for Metadata {}
implement Clone for Metadata {
    func clone(&self) -> Metadata { *self }
}

implement Metadata {
    /// Returns the size of the file in bytes.
    public func len(&self) -> uint64 { self.size }

    /// Returns `true` if this metadata describes a regular file.
    public func isFile(&self) -> bool { (self.mode & S_IFMT) == S_IFREG }

    /// Returns `true` if this metadata describes a directory.
    public func isDir(&self) -> bool { (self.mode & S_IFMT) == S_IFDIR }

    /// Returns `true` if this metadata describes a symbolic link.
    public func isSymlink(&self) -> bool { (self.mode & S_IFMT) == S_IFLNK }

    /// Returns the raw POSIX mode bits.
    public func mode(&self) -> uint32 { self.mode }
}

implement Debug for Metadata {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("Metadata { len: ")?;
        Debug.fmt(&self.size, f)?;
        f.writeStr(", isDir: ")?;
        Debug.fmt(&self.isDir(), f)?;
        f.writeStr(" }")
    }
}

/// An entry returned by `readDirBlocking`.
public struct DirEntry {
    path: Path
    name: string
    dtype: uint8
}

implement DirEntry {
    /// Returns the full path to this directory entry.
    public func path(&self) -> Path { self.path.clone() }

    /// Returns the bare file name of this entry.
    public func fileName(&self) -> &string { self.name.asStr() }

    /// Returns `true` if this entry is a directory.
    public func isDir(&self) -> bool {
        if self.dtype == DT_DIR {
            true
        } else if self.dtype == DT_REG {
            false
        } else {
            isDirBlocking(self.path.asStr())
        }
    }

    /// Returns `true` if this entry is a regular file.
    public func isFile(&self) -> bool {
        if self.dtype == DT_REG {
            true
        } else if self.dtype == DT_DIR {
            false
        } else {
            isFileBlocking(self.path.asStr())
        }
    }
}

implement Clone for DirEntry {
    func clone(&self) -> DirEntry {
        DirEntry { path: self.path.clone(), name: self.name.clone(), dtype: self.dtype }
    }
}

implement Debug for DirEntry {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("DirEntry(")?;
        Debug.fmt(&self.path, f)?;
        f.writeChar(')')
    }
}

/// Options and flags configuring how a `File` is opened.
public struct OpenOptions {
    readFlag: bool
    writeFlag: bool
    appendFlag: bool
    truncateFlag: bool
    createFlag: bool
    createNewFlag: bool
}

implement OpenOptions {
    public func new() -> OpenOptions {
        OpenOptions {
            readFlag: false,
            writeFlag: false,
            appendFlag: false,
            truncateFlag: false,
            createFlag: false,
            createNewFlag: false,
        }
    }

    public func read(&mut self, v: bool) -> &mut OpenOptions { self.readFlag = v; self }
    public func write(&mut self, v: bool) -> &mut OpenOptions { self.writeFlag = v; self }
    public func append(&mut self, v: bool) -> &mut OpenOptions { self.appendFlag = v; self }
    public func truncate(&mut self, v: bool) -> &mut OpenOptions { self.truncateFlag = v; self }
    public func create(&mut self, v: bool) -> &mut OpenOptions { self.createFlag = v; self }
    public func createNew(&mut self, v: bool) -> &mut OpenOptions { self.createNewFlag = v; self }

    /// Opens a file at `path` with the configured options.
    public func openBlocking(&self, path: &string) -> Result<File> {
        let wantWrite = self.writeFlag || self.appendFlag
        var flags: c_int = if self.readFlag && wantWrite {
            O_RDWR
        } else if wantWrite {
            O_WRONLY
        } else if self.readFlag {
            O_RDONLY
        } else {
            return CoreResult.Err(Error.fromRawOsError(22)) // EINVAL, as Rust
        }
        if self.appendFlag { flags = flags | O_APPEND }
        if self.truncateFlag { flags = flags | O_TRUNC }
        if self.createNewFlag {
            flags = flags | O_CREAT | O_EXCL
        } else if self.createFlag {
            flags = flags | O_CREAT
        }
        let cpath = cStringBytes(path)
        let fd = if (flags & O_CREAT) != 0 {
            unsafe { open(cpath.asPtr(), flags, 420 as c_int) } // 0o644 = 420
        } else {
            unsafe { open(cpath.asPtr(), flags) }
        }
        if fd < 0 {
            CoreResult.Err(Error.lastOsError())
        } else {
            CoreResult.Ok(File { fd })
        }
    }
}

/// An open file handle on the filesystem. Automatically closed on drop.
public struct File {
    fd: c_int
}

implement Debug for File {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.debugStruct("File").field("fd", &self.fd).finish()
    }
}

implement File {
    /// Opens a file in read-only mode.
    public func openBlocking(path: &string) -> Result<File> {
        var opts = OpenOptions.new()
        opts.read(true).openBlocking(path)
    }

    /// Opens a file in write-only mode, creating it if it doesn't exist and truncating it if it does.
    public func createBlocking(path: &string) -> Result<File> {
        var opts = OpenOptions.new()
        opts.write(true).create(true).truncate(true).openBlocking(path)
    }

    /// Creates a new file in read-write mode, failing if it already exists.
    public func createNewBlocking(path: &string) -> Result<File> {
        var opts = OpenOptions.new()
        opts.read(true).write(true).createNew(true).openBlocking(path)
    }

    /// Returns a fresh `OpenOptions` builder.
    public func options() -> OpenOptions {
        OpenOptions.new()
    }

    /// Returns the raw POSIX file descriptor.
    public func asRawFd(&self) -> c_int { self.fd }

    /// Synchronizes all OS-internal metadata and data to disk (`fsync`).
    public func syncAllBlocking(&self) -> Result<()> {
        if unsafe { fsync(self.fd) } < 0 {
            CoreResult.Err(Error.lastOsError())
        } else {
            CoreResult.Ok(())
        }
    }

    /// Queries metadata about the underlying file.
    public func metadataBlocking(&self) -> Result<Metadata> {
        var buf: [uint8; 160] = [0; 160]
        if unsafe { fstat(self.fd, buf.asMutPtr()) } < 0 {
            CoreResult.Err(Error.lastOsError())
        } else {
            CoreResult.Ok(decodeStatBuf(&buf))
        }
    }
}

implement BlockingReader for File {
    func readBlocking(&mut self, buf: &mut [uint8]) -> Result<uint> {
        let n = unsafe { read(self.fd, buf.asMutPtr(), buf.len()) }
        if n < 0 {
            CoreResult.Err(Error.lastOsError())
        } else {
            CoreResult.Ok(n as uint)
        }
    }
}

implement BlockingWriter for File {
    func writeBlocking(&mut self, buf: &[uint8]) -> Result<uint> {
        let n = unsafe { write(self.fd, buf.asPtr(), buf.len()) }
        if n < 0 {
            CoreResult.Err(Error.lastOsError())
        } else {
            CoreResult.Ok(n as uint)
        }
    }

    func flushBlocking(&mut self) -> Result<()> {
        CoreResult.Ok(())
    }
}

implement Drop for File {
    func drop(&mut self) {
        if self.fd >= 0 {
            let _ = unsafe { close(self.fd) }
            self.fd = -1
        }
    }
}

/// Reads the entire contents of a file into a byte vector.
public func readBytesBlocking(path: &string) -> Result<Vec<uint8>> {
    var f = File.openBlocking(path)?
    var out: Vec<uint8> = Vec.new()
    let _ = f.readToEndBlocking(&mut out)?
    CoreResult.Ok(out)
}

/// Reads the entire contents of a file into a UTF-8 `string`.
public func readTextBlocking(path: &string) -> Result<string> {
    let bytes = readBytesBlocking(path)?
    match fromUtf8(bytes.asSlice()) {
        CoreResult.Ok(s) => CoreResult.Ok(String.from(s))
        CoreResult.Err(_) => CoreResult.Err(Error.fromStatic(ErrorKind.InvalidData, "stream did not contain valid UTF-8"))
    }
}

/// Writes a byte slice as the entire contents of a file.
public func writeBytesBlocking(path: &string, bytes: &[uint8]) -> Result<()> {
    var f = File.createBlocking(path)?
    f.writeAllBlocking(bytes)
}

/// Writes a UTF-8 string as the entire contents of a file.
public func writeTextBlocking(path: &string, text: &string) -> Result<()> {
    writeBytesBlocking(path, text.asBytes())
}

/// Returns `true` if `path` exists on the filesystem.
public func existsBlocking(path: &string) -> bool {
    let cpath = cStringBytes(path)
    unsafe { access(cpath.asPtr(), 0) == 0 }
}

/// Queries metadata for `path`.
public func metadataBlocking(path: &string) -> Result<Metadata> {
    let cpath = cStringBytes(path)
    var buf: [uint8; 160] = [0; 160]
    if unsafe { stat(cpath.asPtr(), buf.asMutPtr()) } < 0 {
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(decodeStatBuf(&buf))
    }
}

/// Returns `true` if `path` exists and is a regular file.
public func isFileBlocking(path: &string) -> bool {
    match metadataBlocking(path) {
        CoreResult.Ok(m) => m.isFile()
        CoreResult.Err(_) => false
    }
}

/// Returns `true` if `path` exists and is a directory.
public func isDirBlocking(path: &string) -> bool {
    match metadataBlocking(path) {
        CoreResult.Ok(m) => m.isDir()
        CoreResult.Err(_) => false
    }
}

/// Creates a new, empty directory at `path`.
public func createDirBlocking(path: &string) -> Result<()> {
    let cpath = cStringBytes(path)
    if unsafe { mkdir(cpath.asPtr(), 493) } < 0 { // 0o755 = 493
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(())
    }
}

/// Recursively creates a directory and all of its missing parent components.
public func createDirAllBlocking(path: &string) -> Result<()> {
    if path.isEmpty() || isDirBlocking(path) {
        return CoreResult.Ok(())
    }
    let p = Path.from(path)
    match p.parent() {
        Option.Some(parent) => {
            if !parent.isEmpty() && parent != "/" && !isDirBlocking(parent) {
                createDirAllBlocking(parent)?
            }
        }
        Option.None => {}
    }
    match createDirBlocking(path) {
        CoreResult.Ok(()) => CoreResult.Ok(())
        CoreResult.Err(e) => {
            if e.kind() == ErrorKind.AlreadyExists && isDirBlocking(path) {
                CoreResult.Ok(())
            } else {
                CoreResult.Err(e)
            }
        }
    }
}

/// Removes a file from the filesystem.
public func removeFileBlocking(path: &string) -> Result<()> {
    let cpath = cStringBytes(path)
    if unsafe { unlink(cpath.asPtr()) } < 0 {
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(())
    }
}

/// Removes an empty directory.
public func removeDirBlocking(path: &string) -> Result<()> {
    let cpath = cStringBytes(path)
    if unsafe { rmdir(cpath.asPtr()) } < 0 {
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(())
    }
}

/// Recursively removes a directory and all of its contents.
public func removeDirAllBlocking(path: &string) -> Result<()> {
    let entries = readDirBlocking(path)?
    var i: uint = 0
    while i < entries.len() {
        let ep = entries[i].path()
        if entries[i].isDir() {
            removeDirAllBlocking(ep.asStr())?
        } else {
            removeFileBlocking(ep.asStr())?
        }
        i += 1
    }
    removeDirBlocking(path)
}

/// Renames a file or directory to a new name.
public func renameBlocking(from: &string, to: &string) -> Result<()> {
    let cfrom = cStringBytes(from)
    let cto = cStringBytes(to)
    if unsafe { rename(cfrom.asPtr(), cto.asPtr()) } < 0 {
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(())
    }
}

/// Copies the contents of one file to another, returning the number of bytes copied.
public func copyBlocking(from: &string, to: &string) -> Result<uint64> {
    var src = File.openBlocking(from)?
    var dst = File.createBlocking(to)?
    ioCopyBlocking(&mut src, &mut dst)
}

/// Lists the entries in a directory (excluding `.` and `..`).
public func readDirBlocking(path: &string) -> Result<Vec<DirEntry>> {
    let cpath = cStringBytes(path)
    let dir = unsafe { opendir(cpath.asPtr()) }
    if dir.isNull() {
        return CoreResult.Err(Error.lastOsError())
    }
    let base = Path.from(path)
    var entries: Vec<DirEntry> = Vec.new()
    loop {
        let ent = unsafe { readdir(dir) }
        if ent.isNull() {
            break
        }
        let (name, dtype) = unsafe { decodeDirent(ent) }
        if name.asStr() == "." || name.asStr() == ".." {
            continue
        }
        let full = base.join(name.asStr())
        entries.push(DirEntry { path: full, name, dtype })
    }
    let _ = unsafe { closedir(dir) }
    CoreResult.Ok(entries)
}

/// Asynchronously reads the entire contents of a file into a byte vector.
public async func readBytes(path: &string) -> Result<Vec<uint8>> {
    let owned = String.from(path)
    spawnBlocking(func() -> Result<Vec<uint8>> { readBytesBlocking(owned.asStr()) }).await
}

/// Asynchronously reads the entire contents of a file into a UTF-8 `string`.
public async func readText(path: &string) -> Result<string> {
    let owned = String.from(path)
    spawnBlocking(func() -> Result<string> { readTextBlocking(owned.asStr()) }).await
}

/// Asynchronously writes a byte slice as the entire contents of a file.
public async func writeBytes(path: &string, bytes: &[uint8]) -> Result<()> {
    let ownedPath = String.from(path)
    var ownedBytes: Vec<uint8> = Vec.withCapacity(bytes.len())
    ownedBytes.extendFromSlice(bytes)
    spawnBlocking(func() -> Result<()> { writeBytesBlocking(ownedPath.asStr(), ownedBytes.asSlice()) }).await
}

/// Asynchronously writes a UTF-8 string as the entire contents of a file.
public async func writeText(path: &string, text: &string) -> Result<()> {
    let ownedPath = String.from(path)
    let ownedText = String.from(text)
    spawnBlocking(func() -> Result<()> { writeTextBlocking(ownedPath.asStr(), ownedText.asStr()) }).await
}
