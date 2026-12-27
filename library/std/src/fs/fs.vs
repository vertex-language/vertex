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
import { Debug, Formatter, Error as FmtError } from "core/fmt"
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
@cfg(target_os = "windows")
import { null, copyNonoverlapping } from "core/ptr"
@cfg(target_os = "windows")
import { fromRawParts } from "core/slice"
@cfg(target_os = "windows")
import { Box } from "alloc/boxed"
@cfg(target_os = "windows")
import { read, write } from "std/io"
@cfg(target_os = "windows")
import "std/sys"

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
const DT_LNK: uint8 = 10

const LOCK_SH: c_int = 1
const LOCK_EX: c_int = 2
const LOCK_NB: c_int = 4
const LOCK_UN: c_int = 8

/// `EINVAL`, or on Windows `ERROR_INVALID_PARAMETER`.
@cfg(not(target_os = "windows"))
const INVALID_ARGUMENT: int32 = 22
@cfg(target_os = "windows")
const INVALID_ARGUMENT: int32 = 87

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func open(path: *const uint8, oflag: c_int, ...) -> c_int
    func close(fd: c_int) -> c_int
    func read(fd: c_int, buf: *mut uint8, count: uint) -> int
    func write(fd: c_int, buf: *const uint8, count: uint) -> int
    func fsync(fd: c_int) -> c_int
    func flock(fd: c_int, operation: c_int) -> c_int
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

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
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

@cfg(not(any(target_os = "linux", target_os = "android", target_os = "windows")))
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
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("Metadata { len: ")?;
        Debug.fmt(&self.size, f)?;
        f.writeStr(", isDir: ")?;
        Debug.fmt(&self.isDir(), f)?;
        f.writeStr(" }")?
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
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.writeStr("DirEntry(")?;
        Debug.fmt(&self.path, f)?;
        f.writeChar(')')?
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
    fileMode: uint32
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
            fileMode: 0o644,
        }
    }

    public func read(&mut self, v: bool) -> &mut OpenOptions { self.readFlag = v; self }
    public func write(&mut self, v: bool) -> &mut OpenOptions { self.writeFlag = v; self }
    public func append(&mut self, v: bool) -> &mut OpenOptions { self.appendFlag = v; self }
    public func truncate(&mut self, v: bool) -> &mut OpenOptions { self.truncateFlag = v; self }
    public func create(&mut self, v: bool) -> &mut OpenOptions { self.createFlag = v; self }
    public func createNew(&mut self, v: bool) -> &mut OpenOptions { self.createNewFlag = v; self }
    public func mode(&mut self, mode: uint32) -> &mut OpenOptions { self.fileMode = mode; self }

    /// Opens a file at `path` with the configured options, on the blocking
    /// pool.
    public async func open(&self, path: &string) -> (File, error<Error>) {
        let opts = *self
        let owned = String.from(path)
        spawnBlocking(func() -> (File, error<Error>) { opts.openBlocking(owned.asStr())? }).await?
    }

    /// Opens a file at `path` with the configured options.
    public func openBlocking(&self, path: &string) -> (File, error<Error>) {
        let wantWrite = self.writeFlag || self.appendFlag
        var flags: c_int = if self.readFlag && wantWrite {
            O_RDWR
        } else if wantWrite {
            O_WRONLY
        } else if self.readFlag {
            O_RDONLY
        } else {
            return (nil, Error.fromRawOsError(INVALID_ARGUMENT)) // as Rust
        }
        if self.appendFlag { flags = flags | O_APPEND }
        if self.truncateFlag { flags = flags | O_TRUNC }
        if self.createNewFlag {
            flags = flags | O_CREAT | O_EXCL
        } else if self.createFlag {
            flags = flags | O_CREAT
        }
        let cpath = cStringBytes(path)
        // The mode (0o644 by default) is used only when the file is created.
        let fd = unsafe { open(cpath.asPtr(), flags, self.fileMode as c_int) }
        if fd < 0 {
            return (nil, Error.lastOsError())
        } else {
            File.fromRaw(fd)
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
    func fmt(&self, f: &mut Formatter) -> error<FmtError> {
        f.debugStruct("File").field("fd", &self.fd.raw).finish()?
    }
}

implement File {
    func fromRaw(raw: c_int) -> File {
        File { fd: Arc.new(Fd { raw }), pending: Option.None, ahead: ByteBuffer.new() }
    }

    /// Opens a file in read-only mode.
    public async func open(path: &string) -> (File, error<Error>) {
        var opts = OpenOptions.new()
        opts.read(true).open(path).await?
    }

    /// Opens a file in write-only mode, creating it if it doesn't exist and
    /// truncating it if it does.
    public async func create(path: &string) -> (File, error<Error>) {
        var opts = OpenOptions.new()
        opts.write(true).create(true).truncate(true).open(path).await?
    }

    /// Creates a new file in read-write mode, failing if it already exists.
    public async func createNew(path: &string) -> (File, error<Error>) {
        var opts = OpenOptions.new()
        opts.read(true).write(true).createNew(true).open(path).await?
    }

    /// Opens a file in read-only mode.
    public func openBlocking(path: &string) -> (File, error<Error>) {
        var opts = OpenOptions.new()
        opts.read(true).openBlocking(path)?
    }

    /// Opens a file in write-only mode, creating it if it doesn't exist and truncating it if it does.
    public func createBlocking(path: &string) -> (File, error<Error>) {
        var opts = OpenOptions.new()
        opts.write(true).create(true).truncate(true).openBlocking(path)?
    }

    /// Creates a new file in read-write mode, failing if it already exists.
    public func createNewBlocking(path: &string) -> (File, error<Error>) {
        var opts = OpenOptions.new()
        opts.read(true).write(true).createNew(true).openBlocking(path)?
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
    async func settle(&mut self) -> error<Error> {
        let done = match &mut self.pending {
            Option.Some(h) => h.await
            Option.None => return
        }
        self.pending = Option.None
        self.keep(done)?
    }

    func settleBlocking(&mut self) -> error<Error> {
        match self.pending.take() {
            Option.Some(h) => self.keep(blockOn(h))?
            Option.None => {}
        }
    }

    func keep(&mut self, done: Done) -> error<Error> {
        match done {
            Done.Read(CoreResult.Ok(v)) => {
                self.ahead = ByteBuffer.fromVec(v)
            }
            Done.Wrote(CoreResult.Err(e)) => return e
            _ => {}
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
    public async func seek(&mut self, pos: SeekFrom) -> (uint64, error<Error>) {
        self.settle().await?
        let back = self.takeAhead()
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Moved(seekFd(fd.raw, pos, back)) }).await {
            Done.Moved(r) => r?
            _ => panic("unexpected job result")
        }
    }

    /// Moves to `pos` and returns the new position from the start.
    public func seekBlocking(&mut self, pos: SeekFrom) -> (uint64, error<Error>) {
        self.settleBlocking()?
        let back = self.takeAhead()
        seekFd(self.fd.raw, pos, back)?
    }

    /// Truncates or extends the file to `len` bytes (`ftruncate`). The
    /// position doesn't move.
    public async func setLen(&mut self, len: uint64) -> error<Error> {
        self.settle().await?
        let back = self.takeAhead()
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Finished(setLenFd(fd.raw, len, back)) }).await {
            Done.Finished(r) => r?
            _ => panic("unexpected job result")
        }
    }

    /// Truncates or extends the file to `len` bytes (`ftruncate`).
    public func setLenBlocking(&mut self, len: uint64) -> error<Error> {
        self.settleBlocking()?
        let back = self.takeAhead()
        setLenFd(self.fd.raw, len, back)?
    }

    /// Writes everything to disk (`fsync`).
    public async func syncAll(&mut self) -> error<Error> {
        self.settle().await?
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Finished(syncFd(fd.raw)) }).await {
            Done.Finished(r) => r?
            _ => panic("unexpected job result")
        }
    }

    /// Synchronizes all OS-internal metadata and data to disk (`fsync`).
    public func syncAllBlocking(&self) -> error<Error> {
        syncFd(self.fd.raw)?
    }

    /// The file's metadata.
    public async func metadata(&mut self) -> (Metadata, error<Error>) {
        self.settle().await?
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Stat(statFd(fd.raw)) }).await {
            Done.Stat(r) => r?
            _ => panic("unexpected job result")
        }
    }

    /// Queries metadata about the underlying file.
    public func metadataBlocking(&self) -> (Metadata, error<Error>) {
        statFd(self.fd.raw)?
    }

    /// Acquires an exclusive advisory lock on this file, waiting until it is
    /// available (`flock(LOCK_EX)` / `LockFileEx`).
    public async func lock(&mut self) -> error<Error> {
        self.settle().await?
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Finished(flockFd(fd.raw, LOCK_EX)) }).await {
            Done.Finished(r) => r?
            _ => panic("unexpected job result")
        }
    }

    /// Acquires an exclusive advisory lock on this file, blocking the current thread.
    public func lockBlocking(&self) -> error<Error> {
        flockFd(self.fd.raw, LOCK_EX)?
    }

    /// Acquires a shared advisory lock on this file, waiting until it is
    /// available (`flock(LOCK_SH)` / `LockFileEx`).
    public async func lockShared(&mut self) -> error<Error> {
        self.settle().await?
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Finished(flockFd(fd.raw, LOCK_SH)) }).await {
            Done.Finished(r) => r?
            _ => panic("unexpected job result")
        }
    }

    /// Acquires a shared advisory lock on this file, blocking the current thread.
    public func lockSharedBlocking(&self) -> error<Error> {
        flockFd(self.fd.raw, LOCK_SH)?
    }

    /// Tries to acquire an exclusive advisory lock without blocking. Returns
    /// an error with `ErrorKind.WouldBlock` if the lock is already held.
    public async func tryLock(&mut self) -> error<Error> {
        self.settle().await?
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Finished(flockFd(fd.raw, LOCK_EX | LOCK_NB)) }).await {
            Done.Finished(r) => r?
            _ => panic("unexpected job result")
        }
    }

    /// Tries to acquire an exclusive advisory lock without blocking. Returns
    /// an error with `ErrorKind.WouldBlock` if the lock is already held.
    public func tryLockBlocking(&self) -> error<Error> {
        flockFd(self.fd.raw, LOCK_EX | LOCK_NB)?
    }

    /// Tries to acquire a shared advisory lock without blocking. Returns
    /// an error with `ErrorKind.WouldBlock` if an exclusive lock is held.
    public async func tryLockShared(&mut self) -> error<Error> {
        self.settle().await?
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Finished(flockFd(fd.raw, LOCK_SH | LOCK_NB)) }).await {
            Done.Finished(r) => r?
            _ => panic("unexpected job result")
        }
    }

    /// Tries to acquire a shared advisory lock without blocking. Returns
    /// an error with `ErrorKind.WouldBlock` if an exclusive lock is held.
    public func tryLockSharedBlocking(&self) -> error<Error> {
        flockFd(self.fd.raw, LOCK_SH | LOCK_NB)?
    }

    /// Releases any advisory lock held on this file (`flock(LOCK_UN)` / `UnlockFileEx`).
    public async func unlock(&mut self) -> error<Error> {
        self.settle().await?
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Finished(flockFd(fd.raw, LOCK_UN)) }).await {
            Done.Finished(r) => r?
            _ => panic("unexpected job result")
        }
    }

    /// Releases any advisory lock held on this file, blocking the current thread.
    public func unlockBlocking(&self) -> error<Error> {
        flockFd(self.fd.raw, LOCK_UN)?
    }
}

func readFd(fd: c_int, len: uint) -> (Vec<uint8>, error<Error>) {
    var v: Vec<uint8> = Vec.withCapacity(len)
    loop {
        let n = unsafe { read(fd, v.asMutPtr(), len) }
        if n >= 0 {
            unsafe { v.setLen(n as uint) }
            return v
        }
        let e = Error.lastOsError()
        if e.kind() != ErrorKind.Interrupted {
            return (nil, e)
        }
    }
}

/// Moves back over `back` bytes read ahead, then writes all of `bytes`.
func writeAllFd(fd: c_int, back: int64, bytes: &[uint8]) -> error<Error> {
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
            return e
        }
        if n == 0 {
            return Error.fromStatic(ErrorKind.WriteZero, "failed to write whole buffer")
        }
        done += n as uint
    }
}

/// `lseek`, counting `Current` from `back` bytes before the descriptor's
/// position (bytes read ahead that the caller hasn't seen).
func seekFd(fd: c_int, pos: SeekFrom, back: int64) -> (uint64, error<Error>) {
    let (offset, whence) = match pos {
        SeekFrom.Start(n) => (n as int64, SEEK_SET)
        SeekFrom.End(n) => (n, SEEK_END)
        SeekFrom.Current(n) => (n - back, SEEK_CUR)
    }
    let r = unsafe { lseek(fd, offset, whence) }
    if r < 0 {
        return (nil, Error.lastOsError())
    } else {
        r as uint64
    }
}

func setLenFd(fd: c_int, len: uint64, back: int64) -> error<Error> {
    if back > 0 {
        seekFd(fd, SeekFrom.Current(0), back)?
    }
    if unsafe { ftruncate(fd, len as int64) } < 0 {
        return Error.lastOsError()
    }
}

func syncFd(fd: c_int) -> error<Error> {
    if unsafe { fsync(fd) } < 0 {
        return Error.lastOsError()
    }
}

func statFd(fd: c_int) -> (Metadata, error<Error>) {
    var buf: [uint8; 160] = [0; 160]
    if unsafe { fstat(fd, buf.asMutPtr()) } < 0 {
        return (nil, Error.lastOsError())
    } else {
        decodeStatBuf(&buf)
    }
}

func flockFd(fd: c_int, op: c_int) -> error<Error> {
    loop {
        if unsafe { flock(fd, op) } == 0 {
            return
        }
        let e = Error.lastOsError()
        if e.kind() != ErrorKind.Interrupted {
            return e
        }
    }
}

implement Reader for File {
    async func read(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) {
        self.settle().await?
        if !self.ahead.isEmpty() {
            let n = min(buf.len(), self.ahead.len())
            buf[..n].copyFromSlice(&self.ahead[..n])
            self.ahead.advance(n)
            return n
        }
        if buf.len() == 0 {
            return 0
        }
        let len = min(buf.len(), MAX_BUF)
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Read(readFd(fd.raw, len)) }).await {
            Done.Read(CoreResult.Ok(v)) => {
                buf[..v.len()].copyFromSlice(v.asSlice())
                v.len()
            }
            Done.Read(CoreResult.Err(e)) => return (nil, e)
            _ => panic("unexpected job result")
        }
    }
}

implement Writer for File {
    async func write(&mut self, buf: &[uint8]) -> (uint, error<Error>) {
        self.settle().await?
        let back = self.takeAhead()
        let n = min(buf.len(), MAX_BUF)
        if n == 0 && back == 0 {
            return 0
        }
        var owned: Vec<uint8> = Vec.withCapacity(n)
        owned.extendFromSlice(&buf[..n])
        let fd = self.fd.clone()
        match self.run(func() -> Done { Done.Wrote(writeAllFd(fd.raw, back, owned.asSlice())) }).await {
            Done.Wrote(CoreResult.Ok(())) => n
            Done.Wrote(CoreResult.Err(e)) => return (nil, e)
            _ => panic("unexpected job result")
        }
    }

    /// Waits for any write a dropped call left running.
    async func flush(&mut self) -> error<Error> { self.settle().await? }

    /// Same as `flush`: a file has no half-close. Dropping it closes it.
    async func close(&mut self) -> error<Error> { self.settle().await? }
}

implement Seek for File {
    async func seek(&mut self, pos: SeekFrom) -> (uint64, error<Error>) { File.seek(self, pos).await? }
}

implement BlockingSeek for File {
    func seekBlocking(&mut self, pos: SeekFrom) -> (uint64, error<Error>) { File.seekBlocking(self, pos)? }
}

implement BlockingReader for File {
    func readBlocking(&mut self, buf: &mut [uint8]) -> (uint, error<Error>) {
        self.settleBlocking()?
        if !self.ahead.isEmpty() {
            let n = min(buf.len(), self.ahead.len())
            buf[..n].copyFromSlice(&self.ahead[..n])
            self.ahead.advance(n)
            return n
        }
        let n = unsafe { read(self.fd.raw, buf.asMutPtr(), buf.len()) }
        if n < 0 {
            return (nil, Error.lastOsError())
        } else {
            n as uint
        }
    }
}

implement BlockingWriter for File {
    func writeBlocking(&mut self, buf: &[uint8]) -> (uint, error<Error>) {
        self.settleBlocking()?
        let back = self.takeAhead()
        if back > 0 {
            seekFd(self.fd.raw, SeekFrom.Current(0), back)?
        }
        let n = unsafe { write(self.fd.raw, buf.asPtr(), buf.len()) }
        if n < 0 {
            return (nil, Error.lastOsError())
        } else {
            n as uint
        }
    }

    func flushBlocking(&mut self) -> error<Error> {
        self.settleBlocking()?
    }
}

/// Reads the entire contents of a file into a byte vector.
public func readBytesBlocking(path: &string) -> (Vec<uint8>, error<Error>) {
    var f = File.openBlocking(path)?
    var out: Vec<uint8> = Vec.new()
    let _ = f.readToEndBlocking(&mut out)?
    out
}

/// Reads the entire contents of a file into a UTF-8 `string`.
public func readTextBlocking(path: &string) -> (string, error<Error>) {
    let bytes = readBytesBlocking(path)?
    match fromUtf8(bytes.asSlice()) {
        CoreResult.Ok(s) => String.from(s)
        CoreResult.Err(_) => return (nil, Error.fromStatic(ErrorKind.InvalidData, "stream did not contain valid UTF-8"))
    }
}

/// Writes a byte slice as the entire contents of a file.
public func writeBytesBlocking(path: &string, bytes: &[uint8]) -> error<Error> {
    var f = File.createBlocking(path)?
    f.writeAllBlocking(bytes)?
}

/// Writes a UTF-8 string as the entire contents of a file.
public func writeTextBlocking(path: &string, text: &string) -> error<Error> {
    writeBytesBlocking(path, text.asBytes())?
}

/// Returns `true` if `path` exists on the filesystem.
public func existsBlocking(path: &string) -> bool {
    let cpath = cStringBytes(path)
    unsafe { access(cpath.asPtr(), 0) == 0 }
}

/// Queries metadata for `path`.
public func metadataBlocking(path: &string) -> (Metadata, error<Error>) {
    let cpath = cStringBytes(path)
    var buf: [uint8; 160] = [0; 160]
    if unsafe { stat(cpath.asPtr(), buf.asMutPtr()) } < 0 {
        return (nil, Error.lastOsError())
    } else {
        decodeStatBuf(&buf)
    }
}

/// Queries metadata for `path` without following symbolic links (`lstat`).
public func symlinkMetadataBlocking(path: &string) -> (Metadata, error<Error>) {
    let cpath = cStringBytes(path)
    var buf: [uint8; 160] = [0; 160]
    if unsafe { lstat(cpath.asPtr(), buf.asMutPtr()) } < 0 {
        return (nil, Error.lastOsError())
    } else {
        decodeStatBuf(&buf)
    }
}

/// Creates a new symbolic link at `link` pointing to `original`.
public func symlinkBlocking(original: &string, link: &string) -> error<Error> {
    let corig = cStringBytes(original)
    let clink = cStringBytes(link)
    if unsafe { cSymlink(corig.asPtr(), clink.asPtr()) } < 0 {
        return Error.lastOsError()
    }
}

/// Reads a symbolic link, returning the path that the link points to.
public func readLinkBlocking(path: &string) -> (Path, error<Error>) {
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
            return (nil, Error.lastOsError())
        }
        let len = n as uint
        if len < cap {
            match fromUtf8(&buf.asSlice()[..len]) {
                CoreResult.Ok(s) => return Path.from(s)
                CoreResult.Err(_) => {
                    return (nil, Error.fromStatic(ErrorKind.InvalidData, "symlink target is not valid UTF-8"))
                }
            }
        }
        cap *= 2
        if cap > 65536 {
            return (nil, Error.fromStatic(ErrorKind.Other, "symlink target path is too long"))
        }
    }
}

/// Returns the canonical, absolute form of `path` with all intermediate
/// components normalized and symbolic links resolved.
public func canonicalizeBlocking(path: &string) -> (Path, error<Error>) {
    let cpath = cStringBytes(path)
    let resolved = unsafe { realpath(cpath.asPtr(), nullMut<uint8>()) }
    if resolved.isNull() {
        return (nil, Error.lastOsError())
    }
    let s = unsafe { cStrToString(resolved as *const uint8) }
    unsafe { free(resolved) }
    Path.fromString(s)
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
public func createDirBlocking(path: &string) -> error<Error> {
    let cpath = cStringBytes(path)
    if unsafe { mkdir(cpath.asPtr(), 493) } < 0 { // 0o755 = 493
        return Error.lastOsError()
    }
}

/// Recursively creates a directory and all of its missing parent components.
public func createDirAllBlocking(path: &string) -> error<Error> {
    if path.isEmpty() || isDirBlocking(path) {
        return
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
    let err = createDirBlocking(path)
    if err != nil {
        if err.kind() != ErrorKind.AlreadyExists || !isDirBlocking(path) { return err }
    }
}

/// Removes a file from the filesystem.
public func removeFileBlocking(path: &string) -> error<Error> {
    let cpath = cStringBytes(path)
    if unsafe { unlink(cpath.asPtr()) } < 0 {
        return Error.lastOsError()
    }
}

/// Removes an empty directory.
public func removeDirBlocking(path: &string) -> error<Error> {
    let cpath = cStringBytes(path)
    if unsafe { rmdir(cpath.asPtr()) } < 0 {
        return Error.lastOsError()
    }
}

/// Recursively removes a directory and all of its contents.
public func removeDirAllBlocking(path: &string) -> error<Error> {
    let entries = readDirBlocking(path)?
    var i: uint = 0
    while i < entries.len() {
        let ep = entries[i].path()
        if entries[i].dtype == DT_LNK {
            // The link itself, not what it points to.
            removeLinkBlocking(ep.asStr())?
        } else if entries[i].isDir() {
            removeDirAllBlocking(ep.asStr())?
        } else {
            removeFileBlocking(ep.asStr())?
        }
        i += 1
    }
    removeDirBlocking(path)?
}

/// Removes the symbolic link `path`. On Windows a link to a directory (or a
/// junction) is removed as a directory.
@cfg(not(target_os = "windows"))
func removeLinkBlocking(path: &string) -> error<Error> {
    removeFileBlocking(path)?
}

@cfg(target_os = "windows")
func removeLinkBlocking(path: &string) -> error<Error> {
    let wide = sys.toWide(path)
    let attrs = unsafe { sys.GetFileAttributesW(wide.asPtr()) }
    if attrs != 0xFFFF_FFFF && (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0 {
        removeDirBlocking(path)?
    } else {
        removeFileBlocking(path)?
    }
}

/// Renames a file or directory to a new name.
public func renameBlocking(from: &string, to: &string) -> error<Error> {
    let cfrom = cStringBytes(from)
    let cto = cStringBytes(to)
    if unsafe { renamePath(cfrom.asPtr(), cto.asPtr()) } < 0 {
        return Error.lastOsError()
    }
}

/// Copies the contents of one file to another, returning the number of bytes copied.
public func copyBlocking(from: &string, to: &string) -> (uint64, error<Error>) {
    var src = File.openBlocking(from)?
    var dst = File.createBlocking(to)?
    ioCopyBlocking(&mut src, &mut dst)?
}

/// Lists the entries in a directory (excluding `.` and `..`).
public func readDirBlocking(path: &string) -> (Vec<DirEntry>, error<Error>) {
    let cpath = cStringBytes(path)
    let dir = unsafe { opendir(cpath.asPtr()) }
    if dir.isNull() {
        return (nil, Error.lastOsError())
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
    entries
}

/// Asynchronously reads the entire contents of a file into a byte vector.
public async func readBytes(path: &string) -> (Vec<uint8>, error<Error>) {
    let owned = String.from(path)
    spawnBlocking(func() -> (Vec<uint8>, error<Error>) { readBytesBlocking(owned.asStr())? }).await?
}

/// Asynchronously reads the entire contents of a file into a UTF-8 `string`.
public async func readText(path: &string) -> (string, error<Error>) {
    let owned = String.from(path)
    spawnBlocking(func() -> (string, error<Error>) { readTextBlocking(owned.asStr())? }).await?
}

/// Asynchronously writes a byte slice as the entire contents of a file.
public async func writeBytes(path: &string, bytes: &[uint8]) -> error<Error> {
    let ownedPath = String.from(path)
    var ownedBytes: Vec<uint8> = Vec.withCapacity(bytes.len())
    ownedBytes.extendFromSlice(bytes)
    spawnBlocking(func() -> error<Error> { writeBytesBlocking(ownedPath.asStr(), ownedBytes.asSlice())? }).await?
}

/// Asynchronously writes a UTF-8 string as the entire contents of a file.
public async func writeText(path: &string, text: &string) -> error<Error> {
    let ownedPath = String.from(path)
    let ownedText = String.from(text)
    spawnBlocking(func() -> error<Error> { writeTextBlocking(ownedPath.asStr(), ownedText.asStr())? }).await?
}

/// Returns `true` if `path` exists on the filesystem.
public async func exists(path: &string) -> bool {
    let owned = String.from(path)
    spawnBlocking(func() -> bool { existsBlocking(owned.asStr()) }).await
}

/// Queries metadata for `path`.
public async func metadata(path: &string) -> (Metadata, error<Error>) {
    let owned = String.from(path)
    spawnBlocking(func() -> (Metadata, error<Error>) { metadataBlocking(owned.asStr())? }).await?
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
public async func createDir(path: &string) -> error<Error> {
    let owned = String.from(path)
    spawnBlocking(func() -> error<Error> { createDirBlocking(owned.asStr())? }).await?
}

/// Creates a directory and any missing parents.
public async func createDirAll(path: &string) -> error<Error> {
    let owned = String.from(path)
    spawnBlocking(func() -> error<Error> { createDirAllBlocking(owned.asStr())? }).await?
}

/// Removes a file.
public async func removeFile(path: &string) -> error<Error> {
    let owned = String.from(path)
    spawnBlocking(func() -> error<Error> { removeFileBlocking(owned.asStr())? }).await?
}

/// Removes an empty directory.
public async func removeDir(path: &string) -> error<Error> {
    let owned = String.from(path)
    spawnBlocking(func() -> error<Error> { removeDirBlocking(owned.asStr())? }).await?
}

/// Removes a directory and everything in it.
public async func removeDirAll(path: &string) -> error<Error> {
    let owned = String.from(path)
    spawnBlocking(func() -> error<Error> { removeDirAllBlocking(owned.asStr())? }).await?
}

/// Lists the entries in a directory (without `.` and `..`).
public async func readDir(path: &string) -> (Vec<DirEntry>, error<Error>) {
    let owned = String.from(path)
    spawnBlocking(func() -> (Vec<DirEntry>, error<Error>) { readDirBlocking(owned.asStr())? }).await?
}

/// Renames a file or directory.
public async func rename(from: &string, to: &string) -> error<Error> {
    let ownedFrom = String.from(from)
    let ownedTo = String.from(to)
    spawnBlocking(func() -> error<Error> { renameBlocking(ownedFrom.asStr(), ownedTo.asStr())? }).await?
}

/// Copies a file's contents to another, returning how many bytes it copied.
public async func copy(from: &string, to: &string) -> (uint64, error<Error>) {
    let ownedFrom = String.from(from)
    let ownedTo = String.from(to)
    spawnBlocking(func() -> (uint64, error<Error>) { copyBlocking(ownedFrom.asStr(), ownedTo.asStr())? }).await?
}

/// Asynchronously queries metadata for `path` without following symbolic links.
public async func symlinkMetadata(path: &string) -> (Metadata, error<Error>) {
    let owned = String.from(path)
    spawnBlocking(func() -> (Metadata, error<Error>) { symlinkMetadataBlocking(owned.asStr())? }).await?
}

/// Asynchronously creates a new symbolic link at `link` pointing to `original`.
public async func symlink(original: &string, link: &string) -> error<Error> {
    let ownedOrig = String.from(original)
    let ownedLink = String.from(link)
    spawnBlocking(func() -> error<Error> { symlinkBlocking(ownedOrig.asStr(), ownedLink.asStr())? }).await?
}

/// Asynchronously reads a symbolic link, returning the path that the link points to.
public async func readLink(path: &string) -> (Path, error<Error>) {
    let owned = String.from(path)
    spawnBlocking(func() -> (Path, error<Error>) { readLinkBlocking(owned.asStr())? }).await?
}

/// Asynchronously returns the canonical, absolute form of `path` with all
/// intermediate components normalized and symbolic links resolved.
public async func canonicalize(path: &string) -> (Path, error<Error>) {
    let owned = String.from(path)
    spawnBlocking(func() -> (Path, error<Error>) { canonicalizeBlocking(owned.asStr())? }).await?
}

// ---------------------------------------------------------------------------
// Windows: the POSIX calls above, on Win32 handles
// ---------------------------------------------------------------------------
//
// A file descriptor here is the file's `HANDLE` (whose value fits in 32
// bits), as the standard streams' are in `std/io`; `read` and `write` are
// `std/io`'s. Paths are UTF-8 converted to UTF-16. `stat` fills its buffer
// with the mode at 0 and the size at 8, which `decodeStatBuf` reads back,
// and a directory entry is its type byte, then its name, NUL-terminated.

@cfg(target_os = "windows")
const GENERIC_READ: uint32 = 0x8000_0000
@cfg(target_os = "windows")
const GENERIC_WRITE: uint32 = 0x4000_0000
/// `FILE_GENERIC_WRITE` without `FILE_WRITE_DATA`: writes go to the end.
@cfg(target_os = "windows")
const APPEND_ACCESS: uint32 = 0x0012_0114
/// `FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE`, as Rust opens files.
@cfg(target_os = "windows")
const SHARE_ALL: uint32 = 7
@cfg(target_os = "windows")
const CREATE_NEW: uint32 = 1
@cfg(target_os = "windows")
const CREATE_ALWAYS: uint32 = 2
@cfg(target_os = "windows")
const OPEN_EXISTING: uint32 = 3
@cfg(target_os = "windows")
const OPEN_ALWAYS: uint32 = 4
@cfg(target_os = "windows")
const TRUNCATE_EXISTING: uint32 = 5
@cfg(target_os = "windows")
const FILE_ATTRIBUTE_READONLY: uint32 = 0x1
@cfg(target_os = "windows")
const FILE_ATTRIBUTE_DIRECTORY: uint32 = 0x10
@cfg(target_os = "windows")
const FILE_ATTRIBUTE_NORMAL: uint32 = 0x80
@cfg(target_os = "windows")
const FILE_ATTRIBUTE_REPARSE_POINT: uint32 = 0x400
/// Lets a directory be opened, to read its metadata.
@cfg(target_os = "windows")
const FILE_FLAG_BACKUP_SEMANTICS: uint32 = 0x0200_0000
/// Opens a link itself, not what it points to.
@cfg(target_os = "windows")
const FILE_FLAG_OPEN_REPARSE_POINT: uint32 = 0x0020_0000
@cfg(target_os = "windows")
const IO_REPARSE_TAG_MOUNT_POINT: uint32 = 0xA000_0003
@cfg(target_os = "windows")
const IO_REPARSE_TAG_SYMLINK: uint32 = 0xA000_000C
@cfg(target_os = "windows")
const FSCTL_GET_REPARSE_POINT: uint32 = 0x0009_00A8

@cfg(target_os = "windows")
unsafe extern "C" {
    func free(ptr: *mut uint8)
    func malloc(size: uint) -> *mut uint8
}

/// `path`, NUL-terminated UTF-8, as NUL-terminated UTF-16.
@cfg(target_os = "windows")
unsafe func widePath(path: *const uint8) -> Vec<uint16> {
    sys.toWide(unsafe { cStrToString(path) }.asStr())
}

/// A handle as a descriptor, or -1 for `INVALID_HANDLE_VALUE`.
@cfg(target_os = "windows")
func handleFd(h: sys.Handle) -> c_int {
    if h == sys.INVALID_HANDLE_VALUE { -1 } else { h as c_int }
}

@cfg(target_os = "windows")
unsafe func open(path: *const uint8, oflag: c_int, mode: c_int) -> c_int {
    let acc = oflag & 3
    let readable = acc == O_RDONLY || acc == O_RDWR
    let writable = acc == O_WRONLY || acc == O_RDWR
    var access: uint32 = if readable { GENERIC_READ } else { 0 }
    if (oflag & O_APPEND) != 0 {
        access = access | APPEND_ACCESS
    } else if writable {
        access = access | GENERIC_WRITE
    }
    let creat = (oflag & O_CREAT) != 0
    let trunc = (oflag & O_TRUNC) != 0
    let disposition = if creat && (oflag & O_EXCL) != 0 {
        CREATE_NEW
    } else if creat && trunc {
        CREATE_ALWAYS
    } else if creat {
        OPEN_ALWAYS
    } else if trunc {
        TRUNCATE_EXISTING
    } else {
        OPEN_EXISTING
    }
    let wide = unsafe { widePath(path) }
    let h = unsafe {
        sys.CreateFileW(wide.asPtr(), access, SHARE_ALL, null<uint8>(), disposition, FILE_ATTRIBUTE_NORMAL | FILE_FLAG_BACKUP_SEMANTICS, 0)
    }
    handleFd(h)
}

@cfg(target_os = "windows")
unsafe func close(fd: c_int) -> c_int {
    if unsafe { sys.CloseHandle(fd as sys.Handle) } != 0 { 0 } else { -1 }
}

@cfg(target_os = "windows")
unsafe func fsync(fd: c_int) -> c_int {
    if unsafe { sys.FlushFileBuffers(fd as sys.Handle) } != 0 { 0 } else { -1 }
}

@cfg(target_os = "windows")
unsafe func flock(fd: c_int, operation: c_int) -> c_int {
    var overlapped: [uint8; 32] = [0; 32]
    if (operation & LOCK_UN) != 0 {
        if unsafe { sys.UnlockFileEx(fd as sys.Handle, 0, 0xFFFF_FFFF, 0xFFFF_FFFF, overlapped.asMutPtr()) } != 0 { 0 } else { -1 }
    } else {
        var flags: uint32 = 0
        if (operation & LOCK_EX) != 0 {
            flags = flags | 2 // LOCKFILE_EXCLUSIVE_LOCK
        }
        if (operation & LOCK_NB) != 0 {
            flags = flags | 1 // LOCKFILE_FAIL_IMMEDIATELY
        }
        if unsafe { sys.LockFileEx(fd as sys.Handle, flags, 0, 0xFFFF_FFFF, 0xFFFF_FFFF, overlapped.asMutPtr()) } != 0 { 0 } else { -1 }
    }
}

@cfg(target_os = "windows")
unsafe func lseek(fd: c_int, offset: int64, whence: c_int) -> int64 {
    // FILE_BEGIN, FILE_CURRENT and FILE_END are SEEK_SET, SEEK_CUR and SEEK_END.
    var pos: int64 = 0
    if unsafe { sys.SetFilePointerEx(fd as sys.Handle, offset, &mut pos as *mut int64, whence as uint32) } == 0 {
        return -1
    }
    pos
}

@cfg(target_os = "windows")
unsafe func ftruncate(fd: c_int, len: int64) -> c_int {
    // FileEndOfFileInfo
    if unsafe { sys.SetFileInformationByHandle(fd as sys.Handle, 6, &len as *const int64 as *const uint8, 8) } != 0 { 0 } else { -1 }
}

@cfg(target_os = "windows")
unsafe func access(path: *const uint8, mode: c_int) -> c_int {
    let wide = unsafe { widePath(path) }
    if unsafe { sys.GetFileAttributesW(wide.asPtr()) } == 0xFFFF_FFFF { -1 } else { 0 }
}

@cfg(target_os = "windows")
unsafe func mkdir(path: *const uint8, mode: uint32) -> c_int {
    let wide = unsafe { widePath(path) }
    if unsafe { sys.CreateDirectoryW(wide.asPtr(), null<uint8>()) } != 0 { 0 } else { -1 }
}

@cfg(target_os = "windows")
unsafe func unlink(path: *const uint8) -> c_int {
    let wide = unsafe { widePath(path) }
    if unsafe { sys.DeleteFileW(wide.asPtr()) } != 0 { 0 } else { -1 }
}

@cfg(target_os = "windows")
unsafe func rmdir(path: *const uint8) -> c_int {
    let wide = unsafe { widePath(path) }
    if unsafe { sys.RemoveDirectoryW(wide.asPtr()) } != 0 { 0 } else { -1 }
}

/// Replaces `newPath` if it exists, as POSIX `rename` does.
@cfg(target_os = "windows")
unsafe func renamePath(oldPath: *const uint8, newPath: *const uint8) -> c_int {
    let from = unsafe { widePath(oldPath) }
    let to = unsafe { widePath(newPath) }
    // MOVEFILE_REPLACE_EXISTING | MOVEFILE_COPY_ALLOWED
    if unsafe { sys.MoveFileExW(from.asPtr(), to.asPtr(), 3) } != 0 { 0 } else { -1 }
}

/// Opens `path` for its metadata only, following links or not.
@cfg(target_os = "windows")
unsafe func openMeta(path: *const uint8, follow: bool) -> sys.Handle {
    let wide = unsafe { widePath(path) }
    let flags = if follow { FILE_FLAG_BACKUP_SEMANTICS } else { FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT }
    unsafe { sys.CreateFileW(wide.asPtr(), 0, SHARE_ALL, null<uint8>(), OPEN_EXISTING, flags, 0) }
}

/// Fills `buf` from the open file `h`: the mode at 0, the size at 8.
@cfg(target_os = "windows")
unsafe func statHandle(h: sys.Handle, buf: *mut uint8, follow: bool) -> c_int {
    // BY_HANDLE_FILE_INFORMATION: attributes at 0, size high/low at 32/36.
    var info: [uint8; 52] = [0; 52]
    if unsafe { sys.GetFileInformationByHandle(h, info.asMutPtr()) } == 0 {
        return -1
    }
    let attrs = uint32.fromLeBytes([info[0], info[1], info[2], info[3]])
    let high = uint32.fromLeBytes([info[32], info[33], info[34], info[35]]) as uint64
    let low = uint32.fromLeBytes([info[36], info[37], info[38], info[39]]) as uint64
    let kind = if !follow && (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
        S_IFLNK
    } else if (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0 {
        S_IFDIR
    } else {
        S_IFREG
    }
    let perm: uint32 = if (attrs & FILE_ATTRIBUTE_READONLY) != 0 { 0o444 } else { 0o666 }
    let mode = (kind | perm).toLeBytes()
    let size = ((high << 32) | low).toLeBytes()
    var i: uint = 0
    while i < 4 {
        unsafe { *buf.add(i) = mode[i] }
        i += 1
    }
    i = 0
    while i < 8 {
        unsafe { *buf.add(8 + i) = size[i] }
        i += 1
    }
    0
}

@cfg(target_os = "windows")
unsafe func statPath(path: *const uint8, buf: *mut uint8, follow: bool) -> c_int {
    let h = unsafe { openMeta(path, follow) }
    if h == sys.INVALID_HANDLE_VALUE {
        return -1
    }
    let rc = unsafe { statHandle(h, buf, follow) }
    let _ = unsafe { sys.CloseHandle(h) }
    rc
}

@cfg(target_os = "windows")
unsafe func stat(path: *const uint8, buf: *mut uint8) -> c_int {
    unsafe { statPath(path, buf, true) }
}

@cfg(target_os = "windows")
unsafe func lstat(path: *const uint8, buf: *mut uint8) -> c_int {
    unsafe { statPath(path, buf, false) }
}

@cfg(target_os = "windows")
unsafe func fstat(fd: c_int, buf: *mut uint8) -> c_int {
    unsafe { statHandle(fd as sys.Handle, buf, true) }
}

@cfg(target_os = "windows")
func decodeStatBuf(buf: &[uint8; 160]) -> Metadata {
    let mode = uint32.fromLeBytes([buf[0], buf[1], buf[2], buf[3]])
    let size = uint64.fromLeBytes([buf[8], buf[9], buf[10], buf[11], buf[12], buf[13], buf[14], buf[15]])
    Metadata { size, mode }
}

/// A link to a directory if `target` (from where the link is) is one.
/// Creating links needs Developer Mode or the right to create them.
@cfg(target_os = "windows")
unsafe func cSymlink(target: *const uint8, linkpath: *const uint8) -> c_int {
    let t = unsafe { cStrToString(target) }
    let l = unsafe { cStrToString(linkpath) }
    let wideTarget = sys.toWide(t.asStr())
    let wideLink = sys.toWide(l.asStr())
    // The target as seen from the link's directory.
    let resolved = if Path.from(t.asStr()).isAbsolute() {
        Path.from(t.asStr())
    } else {
        match Path.from(l.asStr()).parent() {
            Option.Some(dir) => Path.from(dir).join(t.asStr())
            Option.None => Path.from(t.asStr())
        }
    }
    let wideResolved = sys.toWide(resolved.asStr())
    let attrs = unsafe { sys.GetFileAttributesW(wideResolved.asPtr()) }
    // SYMBOLIC_LINK_FLAG_ALLOW_UNPRIVILEGED_CREATE, and _DIRECTORY
    var flags: uint32 = 2
    if attrs != 0xFFFF_FFFF && (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0 {
        flags = flags | 1
    }
    if unsafe { sys.CreateSymbolicLinkW(wideLink.asPtr(), wideTarget.asPtr(), flags) } != 0 { 0 } else { -1 }
}

/// The target of the symbolic link or junction `path`, as UTF-8, into
/// `buf`: its length (`bufsiz` if it didn't fit), or -1.
@cfg(target_os = "windows")
unsafe func cReadlink(path: *const uint8, buf: *mut uint8, bufsiz: uint) -> int {
    let h = unsafe { openMeta(path, false) }
    if h == sys.INVALID_HANDLE_VALUE {
        return -1
    }
    // MAXIMUM_REPARSE_DATA_BUFFER_SIZE
    var data: Vec<uint8> = vec[0 as uint8; 16384]
    var got: uint32 = 0
    let ok = unsafe {
        sys.DeviceIoControl(h, FSCTL_GET_REPARSE_POINT, null<uint8>(), 0, data.asMutPtr(), 16384, &mut got as *mut uint32, null<uint8>())
    }
    let _ = unsafe { sys.CloseHandle(h) }
    if ok == 0 {
        return -1
    }
    let u16At = func(at: uint) -> uint { (data[at] as uint) | ((data[at + 1] as uint) << 8) }
    let tag = uint32.fromLeBytes([data[0], data[1], data[2], data[3]])
    // After the 8-byte header: substitute name offset and length, print
    // name offset and length, then (for a symlink) 4 bytes of flags.
    let names = if tag == IO_REPARSE_TAG_SYMLINK {
        20
    } else if tag == IO_REPARSE_TAG_MOUNT_POINT {
        16
    } else {
        unsafe { sys.SetLastError(4390) } // ERROR_NOT_A_REPARSE_POINT
        return -1
    }
    var off = u16At(12)
    var len = u16At(14)
    var strip = false
    if len == 0 {
        // No print name: the substitute name, without its `\??\` prefix.
        off = u16At(8)
        len = u16At(10)
        strip = true
    }
    var units: Vec<uint16> = Vec.new()
    var i: uint = 0
    while i < len / 2 {
        units.push(u16At(names + off + i * 2) as uint16)
        i += 1
    }
    var text = sys.fromWide(units.asSlice())
    if strip && text.startsWith("\\??\\") {
        text = String.from(&text[4..])
    }
    let bytes = text.asBytes()
    let n = if bytes.len() < bufsiz { bytes.len() } else { bufsiz }
    unsafe { copyNonoverlapping(bytes.asPtr(), buf, n) }
    n as int
}

/// The final path of `path`, links resolved, as malloc'd UTF-8, or null.
/// Windows writes it as `\\?\C:\…`; the `\\?\` is left off unless the
/// path needs it (`\\?\UNC\…` becomes `\\server\share\…`).
@cfg(target_os = "windows")
unsafe func realpath(path: *const uint8, resolved: *mut uint8) -> *mut uint8 {
    let h = unsafe { openMeta(path, true) }
    if h == sys.INVALID_HANDLE_VALUE {
        return nullMut<uint8>()
    }
    let got = sys.fillWide(func(b: *mut uint16, size: uint32) -> uint32 {
        unsafe { sys.GetFinalPathNameByHandleW(h, b, size, 0) }
    })
    let _ = unsafe { sys.CloseHandle(h) }
    var text = match got {
        Option.Some(v) => sys.fromWide(v.asSlice())
        Option.None => return nullMut<uint8>()
    }
    if text.startsWith("\\\\?\\UNC\\") {
        var unc = String.from("\\\\")
        unc.pushStr(&text[8..])
        text = unc
    } else if text.startsWith("\\\\?\\") && text.len() < 4 + 248 {
        text = String.from(&text[4..])
    }
    let bytes = text.asBytes()
    let out = unsafe { malloc(bytes.len() + 1) }
    if out.isNull() {
        return out
    }
    unsafe {
        copyNonoverlapping(bytes.asPtr(), out, bytes.len())
        *out.add(bytes.len()) = 0
    }
    out
}

/// A directory listing in progress: the find handle, the entry
/// `FindFirstFileW` returned and `readdir` hasn't, and the last entry given
/// out (its type byte and NUL-terminated name).
@cfg(target_os = "windows")
struct DirState {
    handle: sys.Handle
    pending: bool
    data: [uint8; 592]
    entry: Vec<uint8>
}

@cfg(target_os = "windows")
unsafe func opendir(path: *const uint8) -> *mut uint8 {
    var pattern = unsafe { cStrToString(path) }
    if !pattern.isEmpty() && !pattern.endsWith("\\") && !pattern.endsWith("/") {
        pattern.push('\\')
    }
    pattern.push('*')
    let wide = sys.toWide(pattern.asStr())
    var state = Box.new(DirState { handle: 0, pending: true, data: [0; 592], entry: Vec.new() })
    state.handle = unsafe { sys.FindFirstFileW(wide.asPtr(), state.data.asMutPtr()) }
    if state.handle == sys.INVALID_HANDLE_VALUE {
        return nullMut<uint8>()
    }
    Box.intoRaw(state) as *mut uint8
}

@cfg(target_os = "windows")
unsafe func readdir(dir: *mut uint8) -> *const uint8 {
    let state = unsafe { &mut *(dir as *mut DirState) }
    if !state.pending {
        if unsafe { sys.FindNextFileW(state.handle, state.data.asMutPtr()) } == 0 {
            return null<uint8>()
        }
    }
    state.pending = false
    // WIN32_FIND_DATAW: attributes at 0, reparse tag at 36, name at 44.
    let d = &state.data
    let attrs = uint32.fromLeBytes([d[0], d[1], d[2], d[3]])
    let tag = uint32.fromLeBytes([d[36], d[37], d[38], d[39]])
    let dtype = if (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0 && (tag == IO_REPARSE_TAG_SYMLINK || tag == IO_REPARSE_TAG_MOUNT_POINT) {
        DT_LNK
    } else if (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0 {
        DT_DIR
    } else {
        DT_REG
    }
    var units: Vec<uint16> = Vec.new()
    var i: uint = 0
    while i < 260 {
        let u = (d[44 + i * 2] as uint16) | ((d[45 + i * 2] as uint16) << 8)
        if u == 0 {
            break
        }
        units.push(u)
        i += 1
    }
    let name = sys.fromWide(units.asSlice())
    state.entry.clear()
    state.entry.push(dtype)
    state.entry.extendFromSlice(name.asBytes())
    state.entry.push(0)
    state.entry.asPtr()
}

@cfg(target_os = "windows")
unsafe func closedir(dir: *mut uint8) -> c_int {
    let state = unsafe { Box.fromRaw(dir as *mut DirState) }
    let _ = unsafe { sys.FindClose(state.handle) }
    0
}

@cfg(target_os = "windows")
unsafe func decodeDirent(entry: *const uint8) -> (string, uint8) {
    (unsafe { cStrToString(entry.add(1)) }, unsafe { *entry })
}
