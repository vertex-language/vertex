/// Filesystem manipulation operations (`std/fs`).
///
/// The async calls have the plain names (`fs.readText`, `File.open`,
/// `file.read`) and run on the blocking pool, as tokio's `fs` does; the
/// blocking forms end in `Blocking` (`fs.readTextBlocking`).
package fs

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { Drop } from "core/ops"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { fromUtf8 } from "core/str"
import { nullMut } from "core/ptr"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"
import {
    Error, ErrorKind, Result, BlockingReader, BlockingWriter, Reader, Writer,
    Seek, BlockingSeek, SeekFrom,
    cStringBytes, cStrToString, copyBlocking as ioCopyBlocking,
} from "std/io"
import { Path } from "std/path"
import { spawnBlocking, blockOn, TaskHandle } from "std/task"
import { Arc } from "alloc/sync"
import { ByteBuffer } from "std/bytes"
import { min } from "core/cmp"
import { FnOnce } from "core/ops"
import { Send } from "core/marker"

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

const SEEK_SET: c_int = 0
const SEEK_CUR: c_int = 1
const SEEK_END: c_int = 2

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
    func lseek(fd: c_int, offset: int64, whence: c_int) -> int64
    func ftruncate(fd: c_int, len: int64) -> c_int
    func access(path: *const uint8, mode: c_int) -> c_int
    func mkdir(path: *const uint8, mode: uint32) -> c_int
    func unlink(path: *const uint8) -> c_int
    func rmdir(path: *const uint8) -> c_int
    @linkName("rename")
    func renamePath(oldPath: *const uint8, newPath: *const uint8) -> c_int
    func stat(path: *const uint8, buf: *mut uint8) -> c_int
    func lstat(path: *const uint8, buf: *mut uint8) -> c_int
    func fstat(fd: c_int, buf: *mut uint8) -> c_int
    @linkName("symlink")
    func cSymlink(target: *const uint8, linkpath: *const uint8) -> c_int
    @linkName("readlink")
    func cReadlink(path: *const uint8, buf: *mut uint8, bufsiz: uint) -> int
    func realpath(path: *const uint8, resolved: *mut uint8) -> *mut uint8
    func free(ptr: *mut uint8)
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

/// An entry returned by `readDir` or `readDirBlocking`.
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
@derive(Clone, Copy, Debug)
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

    /// Opens a file at `path` with the configured options, on the blocking
    /// pool.
    public async func open(&self, path: &string) -> Result<File> {
        let opts = *self
        let owned = String.from(path)
        spawnBlocking(func() -> Result<File> { opts.openBlocking(owned.asStr()) }).await
    }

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
            CoreResult.Ok(File.fromRaw(fd))
        }
    }
}

/// The descriptor. Blocking-pool jobs hold it too, so a file whose async
/// call was dropped mid-way stays open until that job ends.
struct Fd {
    raw: c_int
}

implement Drop for Fd {
    func drop(&mut self) {
        let _ = unsafe { close(self.raw) }
    }
}

/// What an async call's job on the blocking pool produced.
enum Done {
    Read(Result<Vec<uint8>>)
    Wrote(Result<()>)
    Moved(Result<uint64>)
    Finished(Result<()>)
    Stat(Result<Metadata>)
}

/// The most one async read or write moves per call (as tokio's).
const MAX_BUF: uint = 2 * 1024 * 1024

/// An open file, closed when dropped. Its async calls (`read`, `write`,
/// `seek`, …) run on the blocking pool; the `…Blocking` forms run on the
/// caller's thread.
///
/// A dropped async call is safe: its job finishes on the pool, and the next
/// call on the file waits for it, so a read's bytes come back from the next
/// read rather than being lost.
public struct File {
    fd: Arc<Fd>
    /// The job of an async call whose future was dropped.
    pending: Option<TaskHandle<Done>>
    /// What a dropped read fetched, for the next read.
    ahead: ByteBuffer
}

implement Debug for File {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.debugStruct("File").field("fd", &self.fd.raw).finish()
    }
}

implement File {
    func fromRaw(raw: c_int) -> File {
        File { fd: Arc.new(Fd { raw }), pending: Option.None, ahead: ByteBuffer.new() }
    }

    /// Opens a file in read-only mode.
    public async func open(path: &string) -> Result<File> {
        var opts = OpenOptions.new()
        opts.read(true).open(path).await
    }

    /// Opens a file in write-only mode, creating it if it doesn't exist and
    /// truncating it if it does.
    public async func create(path: &string) -> Result<File> {
        var opts = OpenOptions.new()
        opts.write(true).create(true).truncate(true).open(path).await
    }

    /// Creates a new file in read-write mode, failing if it already exists.
    public async func createNew(path: &string) -> Result<File> {
        var opts = OpenOptions.new()
        opts.read(true).write(true).createNew(true).open(path).await
    }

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
    public func asRawFd(&self) -> c_int { self.fd.raw }

    /// Runs `job` on the blocking pool. If this call is dropped, the job
    /// stays in `pending` for the next call to collect.
    async func run<F: FnOnce() -> Done + Send + static>(&mut self, job: F) -> Done {
        self.pending = Option.Some(spawnBlocking(job))
        let done = match &mut self.pending {
            Option.Some(h) => h.await
            Option.None => panic("no pending job")
        }
        self.pending = Option.None
        done
    }

    /// Waits for the job of a dropped call, keeping what a read fetched.
    /// A dropped write's error is returned here.
    async func settle(&mut self) -> Result<()> {
        let done = match &mut self.pending {
            Option.Some(h) => h.await
            Option.None => return CoreResult.Ok(())
        }
        self.pending = Option.None
        self.keep(done)
    }

    func settleBlocking(&mut self) -> Result<()> {
        match self.pending.take() {
            Option.Some(h) => self.keep(blockOn(h))
            Option.None => CoreResult.Ok(())
        }
    }

    func keep(&mut self, done: Done) -> Result<()> {
        match done {
            Done.Read(CoreResult.Ok(v)) => {
                self.ahead = ByteBuffer.fromVec(v)
                CoreResult.Ok(())
            }
            Done.Wrote(CoreResult.Err(e)) => CoreResult.Err(e)
            _ => CoreResult.Ok(())
        }
    }

    /// How many bytes were read ahead but not returned, so a write or seek
    /// can move back over them; forgets them.
    func takeAhead(&mut self) -> int64 {
        let n = self.ahead.len() as int64
        self.ahead.clear()
        n
    }

    /// Moves to `pos` and returns the new position from the start.
    public async func seek(&mut self, pos: SeekFrom) -> Result<uint64> {
        self.settle().await?
        let back = self.takeAhead()
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Moved(seekFd(fd.raw, pos, back)) }).await {
            Done.Moved(r) => r
            _ => panic("unexpected job result")
        }
    }

    /// Moves to `pos` and returns the new position from the start.
    public func seekBlocking(&mut self, pos: SeekFrom) -> Result<uint64> {
        self.settleBlocking()?
        let back = self.takeAhead()
        seekFd(self.fd.raw, pos, back)
    }

    /// Truncates or extends the file to `len` bytes (`ftruncate`). The
    /// position doesn't move.
    public async func setLen(&mut self, len: uint64) -> Result<()> {
        self.settle().await?
        let back = self.takeAhead()
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Finished(setLenFd(fd.raw, len, back)) }).await {
            Done.Finished(r) => r
            _ => panic("unexpected job result")
        }
    }

    /// Truncates or extends the file to `len` bytes (`ftruncate`).
    public func setLenBlocking(&mut self, len: uint64) -> Result<()> {
        self.settleBlocking()?
        let back = self.takeAhead()
        setLenFd(self.fd.raw, len, back)
    }

    /// Writes everything to disk (`fsync`).
    public async func syncAll(&mut self) -> Result<()> {
        self.settle().await?
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Finished(syncFd(fd.raw)) }).await {
            Done.Finished(r) => r
            _ => panic("unexpected job result")
        }
    }

    /// Synchronizes all OS-internal metadata and data to disk (`fsync`).
    public func syncAllBlocking(&self) -> Result<()> {
        syncFd(self.fd.raw)
    }

    /// The file's metadata.
    public async func metadata(&mut self) -> Result<Metadata> {
        self.settle().await?
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Stat(statFd(fd.raw)) }).await {
            Done.Stat(r) => r
            _ => panic("unexpected job result")
        }
    }

    /// Queries metadata about the underlying file.
    public func metadataBlocking(&self) -> Result<Metadata> {
        statFd(self.fd.raw)
    }
}

func readFd(fd: c_int, len: uint) -> Result<Vec<uint8>> {
    var v: Vec<uint8> = Vec.withCapacity(len)
    loop {
        let n = unsafe { read(fd, v.asMutPtr(), len) }
        if n >= 0 {
            unsafe { v.setLen(n as uint) }
            return CoreResult.Ok(v)
        }
        let e = Error.lastOsError()
        if e.kind() != ErrorKind.Interrupted {
            return CoreResult.Err(e)
        }
    }
}

/// Moves back over `back` bytes read ahead, then writes all of `bytes`.
func writeAllFd(fd: c_int, back: int64, bytes: &[uint8]) -> Result<()> {
    if back > 0 {
        seekFd(fd, SeekFrom.Current(0), back)?
    }
    var done: uint = 0
    while done < bytes.len() {
        let n = unsafe { write(fd, bytes.asPtr().add(done), bytes.len() - done) }
        if n < 0 {
            let e = Error.lastOsError()
            if e.kind() == ErrorKind.Interrupted {
                continue
            }
            return CoreResult.Err(e)
        }
        if n == 0 {
            return CoreResult.Err(Error.fromStatic(ErrorKind.WriteZero, "failed to write whole buffer"))
        }
        done += n as uint
    }
    CoreResult.Ok(())
}

/// `lseek`, counting `Current` from `back` bytes before the descriptor's
/// position (bytes read ahead that the caller hasn't seen).
func seekFd(fd: c_int, pos: SeekFrom, back: int64) -> Result<uint64> {
    let (offset, whence) = match pos {
        SeekFrom.Start(n) => (n as int64, SEEK_SET)
        SeekFrom.End(n) => (n, SEEK_END)
        SeekFrom.Current(n) => (n - back, SEEK_CUR)
    }
    let r = unsafe { lseek(fd, offset, whence) }
    if r < 0 {
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(r as uint64)
    }
}

func setLenFd(fd: c_int, len: uint64, back: int64) -> Result<()> {
    if back > 0 {
        seekFd(fd, SeekFrom.Current(0), back)?
    }
    if unsafe { ftruncate(fd, len as int64) } < 0 {
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(())
    }
}

func syncFd(fd: c_int) -> Result<()> {
    if unsafe { fsync(fd) } < 0 {
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(())
    }
}

func statFd(fd: c_int) -> Result<Metadata> {
    var buf: [uint8; 160] = [0; 160]
    if unsafe { fstat(fd, buf.asMutPtr()) } < 0 {
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(decodeStatBuf(&buf))
    }
}

implement Reader for File {
    async func read(&mut self, buf: &mut [uint8]) -> Result<uint> {
        self.settle().await?
        if !self.ahead.isEmpty() {
            let n = min(buf.len(), self.ahead.len())
            buf[..n].copyFromSlice(&self.ahead[..n])
            self.ahead.advance(n)
            return CoreResult.Ok(n)
        }
        if buf.len() == 0 {
            return CoreResult.Ok(0)
        }
        let len = min(buf.len(), MAX_BUF)
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Read(readFd(fd.raw, len)) }).await {
            Done.Read(CoreResult.Ok(v)) => {
                buf[..v.len()].copyFromSlice(v.asSlice())
                CoreResult.Ok(v.len())
            }
            Done.Read(CoreResult.Err(e)) => CoreResult.Err(e)
            _ => panic("unexpected job result")
        }
    }
}

implement Writer for File {
    async func write(&mut self, buf: &[uint8]) -> Result<uint> {
        self.settle().await?
        let back = self.takeAhead()
        let n = min(buf.len(), MAX_BUF)
        if n == 0 && back == 0 {
            return CoreResult.Ok(0)
        }
        var owned: Vec<uint8> = Vec.withCapacity(n)
        owned.extendFromSlice(&buf[..n])
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Wrote(writeAllFd(fd.raw, back, owned.asSlice())) }).await {
            Done.Wrote(CoreResult.Ok(())) => CoreResult.Ok(n)
            Done.Wrote(CoreResult.Err(e)) => CoreResult.Err(e)
            _ => panic("unexpected job result")
        }
    }

    /// Waits for any write a dropped call left running.
    async func flush(&mut self) -> Result<()> { self.settle().await }

    /// Same as `flush`: a file has no half-close. Dropping it closes it.
    async func close(&mut self) -> Result<()> { self.settle().await }
}

implement Seek for File {
    async func seek(&mut self, pos: SeekFrom) -> Result<uint64> { File.seek(self, pos).await }
}

implement BlockingSeek for File {
    func seekBlocking(&mut self, pos: SeekFrom) -> Result<uint64> { File.seekBlocking(self, pos) }
}

implement BlockingReader for File {
    func readBlocking(&mut self, buf: &mut [uint8]) -> Result<uint> {
        self.settleBlocking()?
        if !self.ahead.isEmpty() {
            let n = min(buf.len(), self.ahead.len())
            buf[..n].copyFromSlice(&self.ahead[..n])
            self.ahead.advance(n)
            return CoreResult.Ok(n)
        }
        let n = unsafe { read(self.fd.raw, buf.asMutPtr(), buf.len()) }
        if n < 0 {
            CoreResult.Err(Error.lastOsError())
        } else {
            CoreResult.Ok(n as uint)
        }
    }
}

implement BlockingWriter for File {
    func writeBlocking(&mut self, buf: &[uint8]) -> Result<uint> {
        self.settleBlocking()?
        let back = self.takeAhead()
        if back > 0 {
            seekFd(self.fd.raw, SeekFrom.Current(0), back)?
        }
        let n = unsafe { write(self.fd.raw, buf.asPtr(), buf.len()) }
        if n < 0 {
            CoreResult.Err(Error.lastOsError())
        } else {
            CoreResult.Ok(n as uint)
        }
    }

    func flushBlocking(&mut self) -> Result<()> {
        self.settleBlocking()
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

/// Queries metadata for `path` without following symbolic links (`lstat`).
public func symlinkMetadataBlocking(path: &string) -> Result<Metadata> {
    let cpath = cStringBytes(path)
    var buf: [uint8; 160] = [0; 160]
    if unsafe { lstat(cpath.asPtr(), buf.asMutPtr()) } < 0 {
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(decodeStatBuf(&buf))
    }
}

/// Creates a new symbolic link at `link` pointing to `original`.
public func symlinkBlocking(original: &string, link: &string) -> Result<()> {
    let corig = cStringBytes(original)
    let clink = cStringBytes(link)
    if unsafe { cSymlink(corig.asPtr(), clink.asPtr()) } < 0 {
        CoreResult.Err(Error.lastOsError())
    } else {
        CoreResult.Ok(())
    }
}

/// Reads a symbolic link, returning the path that the link points to.
public func readLinkBlocking(path: &string) -> Result<Path> {
    let cpath = cStringBytes(path)
    var cap: uint = 256
    loop {
        var buf: Vec<uint8> = Vec.withCapacity(cap)
        var i: uint = 0
        while i < cap {
            buf.push(0)
            i += 1
        }
        let n = unsafe { cReadlink(cpath.asPtr(), buf.asMutPtr(), cap) }
        if n < 0 {
            return CoreResult.Err(Error.lastOsError())
        }
        let len = n as uint
        if len < cap {
            match fromUtf8(&buf.asSlice()[..len]) {
                CoreResult.Ok(s) => return CoreResult.Ok(Path.from(s))
                CoreResult.Err(_) => {
                    return CoreResult.Err(Error.fromStatic(ErrorKind.InvalidData, "symlink target is not valid UTF-8"))
                }
            }
        }
        cap *= 2
        if cap > 65536 {
            return CoreResult.Err(Error.fromStatic(ErrorKind.Other, "symlink target path is too long"))
        }
    }
}

/// Returns the canonical, absolute form of `path` with all intermediate
/// components normalized and symbolic links resolved.
public func canonicalizeBlocking(path: &string) -> Result<Path> {
    let cpath = cStringBytes(path)
    let resolved = unsafe { realpath(cpath.asPtr(), nullMut<uint8>()) }
    if resolved.isNull() {
        return CoreResult.Err(Error.lastOsError())
    }
    let s = unsafe { cStrToString(resolved as *const uint8) }
    unsafe { free(resolved) }
    CoreResult.Ok(Path.fromString(s))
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
    if unsafe { renamePath(cfrom.asPtr(), cto.asPtr()) } < 0 {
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

/// Returns `true` if `path` exists on the filesystem.
public async func exists(path: &string) -> bool {
    let owned = String.from(path)
    spawnBlocking(func() -> bool { existsBlocking(owned.asStr()) }).await
}

/// Queries metadata for `path`.
public async func metadata(path: &string) -> Result<Metadata> {
    let owned = String.from(path)
    spawnBlocking(func() -> Result<Metadata> { metadataBlocking(owned.asStr()) }).await
}

/// Returns `true` if `path` exists and is a regular file.
public async func isFile(path: &string) -> bool {
    let owned = String.from(path)
    spawnBlocking(func() -> bool { isFileBlocking(owned.asStr()) }).await
}

/// Returns `true` if `path` exists and is a directory.
public async func isDir(path: &string) -> bool {
    let owned = String.from(path)
    spawnBlocking(func() -> bool { isDirBlocking(owned.asStr()) }).await
}

/// Creates a new, empty directory at `path`.
public async func createDir(path: &string) -> Result<()> {
    let owned = String.from(path)
    spawnBlocking(func() -> Result<()> { createDirBlocking(owned.asStr()) }).await
}

/// Creates a directory and any missing parents.
public async func createDirAll(path: &string) -> Result<()> {
    let owned = String.from(path)
    spawnBlocking(func() -> Result<()> { createDirAllBlocking(owned.asStr()) }).await
}

/// Removes a file.
public async func removeFile(path: &string) -> Result<()> {
    let owned = String.from(path)
    spawnBlocking(func() -> Result<()> { removeFileBlocking(owned.asStr()) }).await
}

/// Removes an empty directory.
public async func removeDir(path: &string) -> Result<()> {
    let owned = String.from(path)
    spawnBlocking(func() -> Result<()> { removeDirBlocking(owned.asStr()) }).await
}

/// Removes a directory and everything in it.
public async func removeDirAll(path: &string) -> Result<()> {
    let owned = String.from(path)
    spawnBlocking(func() -> Result<()> { removeDirAllBlocking(owned.asStr()) }).await
}

/// Lists the entries in a directory (without `.` and `..`).
public async func readDir(path: &string) -> Result<Vec<DirEntry>> {
    let owned = String.from(path)
    spawnBlocking(func() -> Result<Vec<DirEntry>> { readDirBlocking(owned.asStr()) }).await
}

/// Renames a file or directory.
public async func rename(from: &string, to: &string) -> Result<()> {
    let ownedFrom = String.from(from)
    let ownedTo = String.from(to)
    spawnBlocking(func() -> Result<()> { renameBlocking(ownedFrom.asStr(), ownedTo.asStr()) }).await
}

/// Copies a file's contents to another, returning how many bytes it copied.
public async func copy(from: &string, to: &string) -> Result<uint64> {
    let ownedFrom = String.from(from)
    let ownedTo = String.from(to)
    spawnBlocking(func() -> Result<uint64> { copyBlocking(ownedFrom.asStr(), ownedTo.asStr()) }).await
}

/// Asynchronously queries metadata for `path` without following symbolic links.
public async func symlinkMetadata(path: &string) -> Result<Metadata> {
    let owned = String.from(path)
    spawnBlocking(func() -> Result<Metadata> { symlinkMetadataBlocking(owned.asStr()) }).await
}

/// Asynchronously creates a new symbolic link at `link` pointing to `original`.
public async func symlink(original: &string, link: &string) -> Result<()> {
    let ownedOrig = String.from(original)
    let ownedLink = String.from(link)
    spawnBlocking(func() -> Result<()> { symlinkBlocking(ownedOrig.asStr(), ownedLink.asStr()) }).await
}

/// Asynchronously reads a symbolic link, returning the path that the link points to.
public async func readLink(path: &string) -> Result<Path> {
    let owned = String.from(path)
    spawnBlocking(func() -> Result<Path> { readLinkBlocking(owned.asStr()) }).await
}

/// Asynchronously returns the canonical, absolute form of `path` with all
/// intermediate components normalized and symbolic links resolved.
public async func canonicalize(path: &string) -> Result<Path> {
    let owned = String.from(path)
    spawnBlocking(func() -> Result<Path> { canonicalizeBlocking(owned.asStr()) }).await
}
