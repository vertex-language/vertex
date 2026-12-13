/// Subprocess creation and current-process utilities (`std/process`).
package process

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Copy, Send, Sync } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Drop } from "core/ops"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { null } from "core/ptr"
import { join2 } from "core/future"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"
import {
    Error, ErrorKind, Result,
    Reader, Writer, BlockingReader, BlockingWriter,
    cStringBytes,
} from "std/io"
import { Readiness, Interest, spawnBlocking } from "std/task"
import { spawn as spawnThread, JoinHandle } from "std/thread"
@cfg(target_os = "windows")
import { read, write } from "std/io"
@cfg(target_os = "windows")
import { nullMut } from "core/ptr"
@cfg(target_os = "windows")
import { AtomicBool, Ordering } from "core/sync/atomic"
@cfg(target_os = "windows")
import { vars as envVars } from "std/env"
@cfg(target_os = "windows")
import "std/sys"

const F_SETFD: c_int = 2
const F_GETFL: c_int = 3
const F_SETFL: c_int = 4
const FD_CLOEXEC: c_int = 1

@cfg(not(any(target_os = "linux", target_os = "android")))
const O_NONBLOCK: c_int = 0x0004
@cfg(any(target_os = "linux", target_os = "android"))
const O_NONBLOCK: c_int = 0x0800

const O_RDONLY: c_int = 0
const O_WRONLY: c_int = 1

const WNOHANG: c_int = 1
const SIGKILL: c_int = 9

const POLLIN: int16 = 0x0001
const POLLOUT: int16 = 0x0004

@repr(C)
struct PollFd {
    fd: c_int
    events: int16
    revents: int16
}

unsafe extern "C" {
    @linkName("exit")
    func cExit(code: c_int) -> never
    @linkName("_exit")
    func cRawExit(code: c_int) -> never
    @linkName("abort")
    func cAbort() -> never
}

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func getpid() -> c_int
    func fork() -> c_int
    func execvp(file: *const uint8, argv: *const *const uint8) -> c_int
    func waitpid(pid: c_int, status: *mut c_int, options: c_int) -> c_int
    @linkName("kill")
    func cKill(pid: c_int, sig: c_int) -> c_int
    func open(path: *const uint8, oflag: c_int, ...) -> c_int
    func pipe(fds: *mut c_int) -> c_int
    func dup2(oldfd: c_int, newfd: c_int) -> c_int
    func close(fd: c_int) -> c_int
    func read(fd: c_int, buf: *mut uint8, count: uint) -> int
    func write(fd: c_int, buf: *const uint8, count: uint) -> int
    func fcntl(fd: c_int, cmd: c_int, ...) -> c_int
    func poll(fds: *mut PollFd, nfds: uint, timeout: c_int) -> c_int
    func chdir(path: *const uint8) -> c_int
    func setenv(name: *const uint8, value: *const uint8, overwrite: c_int) -> c_int
}

@cfg(not(target_os = "windows"))
func setCloexec(fd: c_int) {
    let _ = unsafe { fcntl(fd, F_SETFD, FD_CLOEXEC) }
}

@cfg(not(target_os = "windows"))
func setNonBlocking(fd: c_int) -> Result<()> {
    let flags = unsafe { fcntl(fd, F_GETFL) }
    if flags < 0 {
        return CoreResult.Err(Error.lastOsError())
    }
    if (flags & O_NONBLOCK) == 0 {
        if unsafe { fcntl(fd, F_SETFL, flags | O_NONBLOCK) } < 0 {
            return CoreResult.Err(Error.lastOsError())
        }
    }
    CoreResult.Ok(())
}

@cfg(not(target_os = "windows"))
func waitPoll(fd: c_int, events: int16) -> Result<()> {
    var pfd = PollFd { fd, events, revents: 0 }
    loop {
        let rc = unsafe { poll(&mut pfd as *mut PollFd, 1, -1) }
        if rc >= 0 {
            return CoreResult.Ok(())
        }
        let err = Error.lastOsError()
        if err.kind() != ErrorKind.Interrupted {
            return CoreResult.Err(err)
        }
    }
}

@cfg(not(target_os = "windows"))
func waitPidBlocking(pid: c_int, handle: int) -> Result<ExitStatus> {
    var rawStatus: c_int = 0
    loop {
        let w = unsafe { waitpid(pid, &mut rawStatus as *mut c_int, 0) }
        if w < 0 {
            let err = Error.lastOsError()
            if err.kind() == ErrorKind.Interrupted {
                continue
            }
            return CoreResult.Err(err)
        }
        break
    }
    CoreResult.Ok(ExitStatus { raw: rawStatus as int32 })
}

/// Terminates the current process with the specified exit code.
public func exit(code: int32) -> never {
    unsafe { cExit(code as c_int) }
}

/// Immediately aborts the current process without running destructors.
public func abort() -> never {
    unsafe { cAbort() }
}

/// Returns the OS-assigned process identifier of the current process.
@cfg(not(target_os = "windows"))
public func id() -> uint32 {
    unsafe { getpid() as uint32 }
}

@cfg(target_os = "windows")
public func id() -> uint32 {
    unsafe { sys.GetCurrentProcessId() }
}

/// Describes what to do with a standard I/O stream for a child process.
@derive(Clone, Copy, PartialEq, Eq, Debug)
public enum Stdio {
    /// Inherit the parent process's corresponding standard I/O descriptor.
    Inherit
    /// Connect the child stream to a new pipe accessible from `Child`.
    Piped
    /// Redirect the child stream to the OS null device (`/dev/null`).
    Null
}

/// Describes the result of a process after it has terminated.
public struct ExitStatus {
    raw: int32
}

implement Copy for ExitStatus {}
implement Clone for ExitStatus {
    func clone(&self) -> ExitStatus { *self }
}
implement PartialEq for ExitStatus {
    func eq(&self, other: &ExitStatus) -> bool { self.raw == other.raw }
}
implement Eq for ExitStatus {}

@cfg(not(target_os = "windows"))
implement ExitStatus {
    /// Returns `true` if the process exited normally with status code 0.
    public func success(&self) -> bool {
        (self.raw & 0x7F) == 0 && ((self.raw >> 8) & 0xFF) == 0
    }

    /// Returns the exit code of the process, if it terminated normally.
    public func code(&self) -> Option<int32> {
        if (self.raw & 0x7F) == 0 {
            Option.Some((self.raw >> 8) & 0xFF)
        } else {
            Option.None
        }
    }

    /// If the process was terminated by a signal, returns that signal number.
    public func signal(&self) -> Option<int32> {
        let sig = self.raw & 0x7F
        if sig != 0 && sig != 0x7F {
            Option.Some(sig)
        } else {
            Option.None
        }
    }
}

implement Debug for ExitStatus {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        match self.code() {
            Option.Some(c) => {
                f.writeStr("ExitStatus(code=")?;
                Debug.fmt(&c, f)?;
                f.writeChar(')')
            }
            Option.None => {
                f.writeStr("ExitStatus(raw=")?;
                Debug.fmt(&self.raw, f)?;
                f.writeChar(')')
            }
        }
    }
}

/// Captured output of a finished child process.
public struct Output {
    public status: ExitStatus
    public stdout: Vec<uint8>
    public stderr: Vec<uint8>
}

implement Debug for Output {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("Output { status: ")?;
        Debug.fmt(&self.status, f)?;
        f.writeStr(", stdoutLen: ")?;
        let outLen = self.stdout.len()
        Debug.fmt(&outLen, f)?;
        f.writeStr(", stderrLen: ")?;
        let errLen = self.stderr.len()
        Debug.fmt(&errLen, f)?;
        f.writeStr(" }")
    }
}

// ---------------------------------------------------------------------------
// Child pipe handles (async + blocking)
// ---------------------------------------------------------------------------

struct PipeReader {
    fd: c_int
    ready: Option<Readiness>
}

unsafe implement Send for PipeReader {}
unsafe implement Sync for PipeReader {}

implement PipeReader {
    func new(fd: c_int) -> PipeReader {
        PipeReader { fd, ready: Option.None }
    }

    @cfg(not(target_os = "windows"))
    func ensureReady(&mut self) -> Result<()> {
        if self.ready.isNone() {
            setNonBlocking(self.fd)?
            self.ready = Option.Some(Readiness.register(self.fd)?)
        }
        CoreResult.Ok(())
    }

    func readBlocking(&mut self, buf: &mut [uint8]) -> Result<uint> {
        if buf.len() == 0 {
            return CoreResult.Ok(0)
        }
        loop {
            let n = unsafe { read(self.fd, buf.asMutPtr(), buf.len()) }
            if n >= 0 {
                return CoreResult.Ok(n as uint)
            }
            let err = Error.lastOsError()
            if err.kind() == ErrorKind.Interrupted {
                continue
            }
            if err.kind() == ErrorKind.WouldBlock {
                waitPoll(self.fd, POLLIN)?
                continue
            }
            return CoreResult.Err(err)
        }
    }

    @cfg(not(target_os = "windows"))
    async func readAsync(&mut self, buf: &mut [uint8]) -> Result<uint> {
        if buf.len() == 0 {
            return CoreResult.Ok(0)
        }
        self.ensureReady()?
        let fd = self.fd
        let ptr = buf.asMutPtr()
        let len = buf.len()
        match &self.ready {
            Option.Some(r) => {
                r.io(Interest.Read, func() -> Result<uint> {
                    loop {
                        let n = unsafe { read(fd, ptr, len) }
                        if n >= 0 {
                            return CoreResult.Ok(n as uint)
                        }
                        let err = Error.lastOsError()
                        if err.kind() == ErrorKind.Interrupted {
                            continue
                        }
                        return CoreResult.Err(err)
                    }
                }).await
            }
            Option.None => panic("missing readiness")
        }
    }
}

implement Drop for PipeReader {
    func drop(&mut self) {
        self.ready = Option.None
        if self.fd >= 0 {
            let _ = unsafe { close(self.fd) }
            self.fd = -1
        }
    }
}

/// Handle to a child process's standard input (`stdin`).
public struct ChildStdin {
    fd: c_int
    ready: Option<Readiness>
}

unsafe implement Send for ChildStdin {}
unsafe implement Sync for ChildStdin {}

implement ChildStdin {
    func new(fd: c_int) -> ChildStdin {
        ChildStdin { fd, ready: Option.None }
    }

    /// Returns the raw POSIX file descriptor, or `-1` if already closed.
    public func asRawFd(&self) -> c_int { self.fd }

    @cfg(not(target_os = "windows"))
    func ensureReady(&mut self) -> Result<()> {
        if self.fd < 0 {
            return CoreResult.Err(Error.fromStatic(ErrorKind.BrokenPipe, "child stdin is closed"))
        }
        if self.ready.isNone() {
            setNonBlocking(self.fd)?
            self.ready = Option.Some(Readiness.register(self.fd)?)
        }
        CoreResult.Ok(())
    }

    func closeNow(&mut self) {
        self.ready = Option.None
        if self.fd >= 0 {
            let _ = unsafe { close(self.fd) }
            self.fd = -1
        }
    }
}

implement Drop for ChildStdin {
    func drop(&mut self) {
        self.closeNow()
    }
}

implement Debug for ChildStdin {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.debugStruct("ChildStdin").field("fd", &self.fd).finish()
    }
}

implement BlockingWriter for ChildStdin {
    func writeBlocking(&mut self, buf: &[uint8]) -> Result<uint> {
        if self.fd < 0 {
            return CoreResult.Err(Error.fromStatic(ErrorKind.BrokenPipe, "child stdin is closed"))
        }
        if buf.len() == 0 {
            return CoreResult.Ok(0)
        }
        loop {
            let n = unsafe { write(self.fd, buf.asPtr(), buf.len()) }
            if n >= 0 {
                return CoreResult.Ok(n as uint)
            }
            let err = Error.lastOsError()
            if err.kind() == ErrorKind.Interrupted {
                continue
            }
            if err.kind() == ErrorKind.WouldBlock {
                waitPoll(self.fd, POLLOUT)?
                continue
            }
            return CoreResult.Err(err)
        }
    }

    func flushBlocking(&mut self) -> Result<()> { CoreResult.Ok(()) }
}

implement Writer for ChildStdin {
    @cfg(target_os = "windows")
    async func write(&mut self, buf: &[uint8]) -> Result<uint> {
        self.writeAsync(buf).await
    }

    @cfg(not(target_os = "windows"))
    async func write(&mut self, buf: &[uint8]) -> Result<uint> {
        if self.fd < 0 {
            return CoreResult.Err(Error.fromStatic(ErrorKind.BrokenPipe, "child stdin is closed"))
        }
        if buf.len() == 0 {
            return CoreResult.Ok(0)
        }
        self.ensureReady()?
        let fd = self.fd
        let ptr = buf.asPtr()
        let len = buf.len()
        match &self.ready {
            Option.Some(r) => {
                r.io(Interest.Write, func() -> Result<uint> {
                    loop {
                        let n = unsafe { write(fd, ptr, len) }
                        if n >= 0 {
                            return CoreResult.Ok(n as uint)
                        }
                        let err = Error.lastOsError()
                        if err.kind() == ErrorKind.Interrupted {
                            continue
                        }
                        return CoreResult.Err(err)
                    }
                }).await
            }
            Option.None => panic("missing readiness")
        }
    }

    async func flush(&mut self) -> Result<()> { CoreResult.Ok(()) }

    async func close(&mut self) -> Result<()> {
        self.closeNow()
        CoreResult.Ok(())
    }
}

/// Handle to a child process's standard output (`stdout`).
public struct ChildStdout {
    inner: PipeReader
}

implement ChildStdout {
    /// Returns the raw POSIX file descriptor.
    public func asRawFd(&self) -> c_int { self.inner.fd }
}

implement Debug for ChildStdout {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.debugStruct("ChildStdout").field("fd", &self.inner.fd).finish()
    }
}

implement BlockingReader for ChildStdout {
    func readBlocking(&mut self, buf: &mut [uint8]) -> Result<uint> {
        self.inner.readBlocking(buf)
    }
}

implement Reader for ChildStdout {
    async func read(&mut self, buf: &mut [uint8]) -> Result<uint> {
        self.inner.readAsync(buf).await
    }
}

/// Handle to a child process's standard error (`stderr`).
public struct ChildStderr {
    inner: PipeReader
}

implement ChildStderr {
    /// Returns the raw POSIX file descriptor.
    public func asRawFd(&self) -> c_int { self.inner.fd }
}

implement Debug for ChildStderr {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.debugStruct("ChildStderr").field("fd", &self.inner.fd).finish()
    }
}

implement BlockingReader for ChildStderr {
    func readBlocking(&mut self, buf: &mut [uint8]) -> Result<uint> {
        self.inner.readBlocking(buf)
    }
}

implement Reader for ChildStderr {
    async func read(&mut self, buf: &mut [uint8]) -> Result<uint> {
        self.inner.readAsync(buf).await
    }
}

async func drainReaderAsync<R: Reader>(opt: Option<R>) -> Result<Vec<uint8>> {
    var out: Vec<uint8> = Vec.new()
    match opt {
        Option.Some(r) => {
            var reader = r
            let _ = reader.readToEnd(&mut out).await?
        }
        Option.None => {}
    }
    CoreResult.Ok(out)
}

/// Representation of a running or exited child process.
public struct Child {
    pid: c_int
    /// The process handle on Windows; 0 elsewhere.
    handle: int
    status: Option<ExitStatus>
    /// Handle for writing to the child's standard input, if configured with `Stdio.Piped`.
    public stdin: Option<ChildStdin>
    /// Handle for reading from the child's standard output, if configured with `Stdio.Piped`.
    public stdout: Option<ChildStdout>
    /// Handle for reading from the child's standard error, if configured with `Stdio.Piped`.
    public stderr: Option<ChildStderr>
}

implement Drop for Child {
    func drop(&mut self) {
        closeProcessHandle(self.handle)
        self.handle = 0
    }
}

@cfg(not(target_os = "windows"))
func closeProcessHandle(h: int) {}

@cfg(target_os = "windows")
func closeProcessHandle(h: int) {
    if h != 0 {
        let _ = unsafe { sys.CloseHandle(h) }
    }
}

implement Debug for Child {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        let pid = self.pid as uint32
        f.debugStruct("Child").field("id", &pid).finish()
    }
}

implement Child {
    /// Returns the OS-assigned process identifier associated with this child.
    public func id(&self) -> uint32 { self.pid as uint32 }

    /// Forces the child process to exit by sending `SIGKILL` (on Windows,
    /// `TerminateProcess`). Does nothing if the child has already been
    /// waited on.
    @cfg(not(target_os = "windows"))
    public func kill(&mut self) -> Result<()> {
        if self.status.isSome() {
            return CoreResult.Ok(())
        }
        if unsafe { cKill(self.pid, SIGKILL) } < 0 {
            CoreResult.Err(Error.lastOsError())
        } else {
            CoreResult.Ok(())
        }
    }

    /// Attempts to collect the exit status of the child if it has already exited,
    /// without blocking.
    @cfg(not(target_os = "windows"))
    public func tryWait(&mut self) -> Result<Option<ExitStatus>> {
        match self.status {
            Option.Some(st) => return CoreResult.Ok(Option.Some(st))
            Option.None => {}
        }
        var rawStatus: c_int = 0
        let w = unsafe { waitpid(self.pid, &mut rawStatus as *mut c_int, WNOHANG) }
        if w < 0 {
            return CoreResult.Err(Error.lastOsError())
        }
        if w == 0 {
            return CoreResult.Ok(Option.None)
        }
        let st = ExitStatus { raw: rawStatus as int32 }
        self.status = Option.Some(st)
        CoreResult.Ok(Option.Some(st))
    }

    /// Waits for the child to exit completely, returning the status that it exited with.
    public func waitBlocking(&mut self) -> Result<ExitStatus> {
        match self.status {
            Option.Some(st) => return CoreResult.Ok(st)
            Option.None => {}
        }
        let st = waitPidBlocking(self.pid, self.handle)?
        self.status = Option.Some(st)
        CoreResult.Ok(st)
    }

    /// Asynchronously waits for the child to exit completely, returning its exit status.
    public async func wait(&mut self) -> Result<ExitStatus> {
        match self.tryWait()? {
            Option.Some(st) => return CoreResult.Ok(st)
            Option.None => {}
        }
        let pid = self.pid
        let handle = self.handle
        let st = spawnBlocking(func() -> Result<ExitStatus> { waitPidBlocking(pid, handle) }).await?
        self.status = Option.Some(st)
        CoreResult.Ok(st)
    }

    /// Simultaneously waits for the child to exit and collects all remaining output
    /// on its `stdout` and `stderr` handles (blocking).
    public func waitWithOutputBlocking(var self) -> Result<Output> {
        self.stdin = Option.None
        let outOpt = self.stdout.take()
        let errOpt = self.stderr.take()

        var stderrHandle: Option<JoinHandle<Result<Vec<uint8>>>> = Option.None
        var stdout: Vec<uint8> = Vec.new()
        var stderr: Vec<uint8> = Vec.new()

        match errOpt {
            Option.Some(e) => {
                if outOpt.isSome() {
                    stderrHandle = Option.Some(spawnThread(func() -> Result<Vec<uint8>> {
                        var er = e
                        var buf: Vec<uint8> = Vec.new()
                        let _ = er.readToEndBlocking(&mut buf)?
                        CoreResult.Ok(buf)
                    }))
                } else {
                    var er = e
                    let _ = er.readToEndBlocking(&mut stderr)?
                }
            }
            Option.None => {}
        }

        match outOpt {
            Option.Some(o) => {
                var or = o
                let _ = or.readToEndBlocking(&mut stdout)?
            }
            Option.None => {}
        }

        match stderrHandle {
            Option.Some(h) => {
                match h.join() {
                    CoreResult.Ok(res) => { stderr = res? }
                    CoreResult.Err(_) => {
                        return CoreResult.Err(Error.fromStatic(ErrorKind.Other, "stderr reader thread panicked"))
                    }
                }
            }
            Option.None => {}
        }

        let status = self.waitBlocking()?
        CoreResult.Ok(Output { status, stdout, stderr })
    }

    /// Asynchronously waits for the child to exit and collects all remaining output
    /// on its `stdout` and `stderr` handles concurrently.
    public async func waitWithOutput(var self) -> Result<Output> {
        self.stdin = Option.None
        let outOpt = self.stdout.take()
        let errOpt = self.stderr.take()

        let (outRes, errRes) = join2(drainReaderAsync(outOpt), drainReaderAsync(errOpt)).await
        let stdout = outRes?
        let stderr = errRes?
        let status = self.wait().await?
        CoreResult.Ok(Output { status, stdout, stderr })
    }
}

// ---------------------------------------------------------------------------
// Command builder
// ---------------------------------------------------------------------------

/// A process builder, providing fine-grained control over how a new process is spawned.
public struct Command {
    program: string
    argsList: Vec<string>
    envList: Vec<(string, string)>
    cwd: Option<string>
    stdinCfg: Stdio
    stdoutCfg: Stdio
    stderrCfg: Stdio
}

implement Command {
    /// Constructs a new `Command` for launching `program`.
    public func new(program: &string) -> Command {
        Command {
            program: String.from(program),
            argsList: Vec.new(),
            envList: Vec.new(),
            cwd: Option.None,
            stdinCfg: Stdio.Inherit,
            stdoutCfg: Stdio.Inherit,
            stderrCfg: Stdio.Inherit,
        }
    }

    /// Adds an argument to pass to the program.
    public func arg(&mut self, arg: &string) -> &mut Command {
        self.argsList.push(String.from(arg))
        self
    }

    /// Adds multiple arguments to pass to the program.
    public func args(&mut self, args: &[&string]) -> &mut Command {
        var i: uint = 0
        while i < args.len() {
            self.argsList.push(String.from(args[i]))
            i += 1
        }
        self
    }

    /// Inserts or updates an environment variable mapping for the child process.
    public func env(&mut self, key: &string, value: &string) -> &mut Command {
        self.envList.push((String.from(key), String.from(value)))
        self
    }

    /// Sets the working directory for the child process.
    public func currentDir(&mut self, dir: &string) -> &mut Command {
        self.cwd = Option.Some(String.from(dir))
        self
    }

    /// Configuration for the child process's standard input (`stdin`) handle.
    public func stdin(&mut self, cfg: Stdio) -> &mut Command {
        self.stdinCfg = cfg
        self
    }

    /// Configuration for the child process's standard output (`stdout`) handle.
    public func stdout(&mut self, cfg: Stdio) -> &mut Command {
        self.stdoutCfg = cfg
        self
    }

    /// Configuration for the child process's standard error (`stderr`) handle.
    public func stderr(&mut self, cfg: Stdio) -> &mut Command {
        self.stderrCfg = cfg
        self
    }

    @cfg(not(target_os = "windows"))
    func spawnWith(&self, stdinCfg: Stdio, stdoutCfg: Stdio, stderrCfg: Stdio) -> Result<Child> {
        var inPipe: [c_int; 2] = [-1, -1]
        var outPipe: [c_int; 2] = [-1, -1]
        var errPipe: [c_int; 2] = [-1, -1]

        if stdinCfg == Stdio.Piped {
            if unsafe { pipe(inPipe.asMutPtr()) } < 0 {
                return CoreResult.Err(Error.lastOsError())
            }
            setCloexec(inPipe[1])
        }
        if stdoutCfg == Stdio.Piped {
            if unsafe { pipe(outPipe.asMutPtr()) } < 0 {
                let err = Error.lastOsError()
                closePair(&inPipe)
                return CoreResult.Err(err)
            }
            setCloexec(outPipe[0])
        }
        if stderrCfg == Stdio.Piped {
            if unsafe { pipe(errPipe.asMutPtr()) } < 0 {
                let err = Error.lastOsError()
                closePair(&inPipe)
                closePair(&outPipe)
                return CoreResult.Err(err)
            }
            setCloexec(errPipe[0])
        }

        let progC = cStringBytes(self.program.asStr())
        var argBufs: Vec<Vec<uint8>> = Vec.withCapacity(self.argsList.len() + 1)
        argBufs.push(progC)
        var i: uint = 0
        while i < self.argsList.len() {
            argBufs.push(cStringBytes(self.argsList[i].asStr()))
            i += 1
        }
        var argvPtrs: Vec<*const uint8> = Vec.withCapacity(argBufs.len() + 1)
        i = 0
        while i < argBufs.len() {
            argvPtrs.push(argBufs[i].asPtr())
            i += 1
        }
        argvPtrs.push(null<uint8>())

        var envBufs: Vec<(Vec<uint8>, Vec<uint8>)> = Vec.withCapacity(self.envList.len())
        i = 0
        while i < self.envList.len() {
            envBufs.push((cStringBytes(self.envList[i].0.asStr()), cStringBytes(self.envList[i].1.asStr())))
            i += 1
        }
        let cwdBuf: Option<Vec<uint8>> = match &self.cwd {
            Option.Some(d) => Option.Some(cStringBytes(d.asStr()))
            Option.None => Option.None
        }
        let devNullC = cStringBytes("/dev/null")

        let pid = unsafe { fork() }
        if pid < 0 {
            let err = Error.lastOsError()
            closePair(&inPipe)
            closePair(&outPipe)
            closePair(&errPipe)
            return CoreResult.Err(err)
        }
        if pid == 0 {
            // Configure stdin
            match stdinCfg {
                Stdio.Piped => {
                    let _ = unsafe { close(inPipe[1]) }
                    let _ = unsafe { dup2(inPipe[0], 0) }
                    let _ = unsafe { close(inPipe[0]) }
                }
                Stdio.Null => {
                    let nfd = unsafe { open(devNullC.asPtr(), O_RDONLY) }
                    if nfd >= 0 {
                        let _ = unsafe { dup2(nfd, 0) }
                        let _ = unsafe { close(nfd) }
                    }
                }
                Stdio.Inherit => {}
            }
            // Configure stdout
            match stdoutCfg {
                Stdio.Piped => {
                    let _ = unsafe { close(outPipe[0]) }
                    let _ = unsafe { dup2(outPipe[1], 1) }
                    let _ = unsafe { close(outPipe[1]) }
                }
                Stdio.Null => {
                    let nfd = unsafe { open(devNullC.asPtr(), O_WRONLY) }
                    if nfd >= 0 {
                        let _ = unsafe { dup2(nfd, 1) }
                        let _ = unsafe { close(nfd) }
                    }
                }
                Stdio.Inherit => {}
            }
            // Configure stderr
            match stderrCfg {
                Stdio.Piped => {
                    let _ = unsafe { close(errPipe[0]) }
                    let _ = unsafe { dup2(errPipe[1], 2) }
                    let _ = unsafe { close(errPipe[1]) }
                }
                Stdio.Null => {
                    let nfd = unsafe { open(devNullC.asPtr(), O_WRONLY) }
                    if nfd >= 0 {
                        let _ = unsafe { dup2(nfd, 2) }
                        let _ = unsafe { close(nfd) }
                    }
                }
                Stdio.Inherit => {}
            }

            match &cwdBuf {
                Option.Some(dirC) => {
                    if unsafe { chdir(dirC.asPtr()) } < 0 {
                        unsafe { cRawExit(127) }
                    }
                }
                Option.None => {}
            }
            var j: uint = 0
            while j < envBufs.len() {
                let _ = unsafe { setenv(envBufs[j].0.asPtr(), envBufs[j].1.asPtr(), 1) }
                j += 1
            }
            let _ = unsafe { execvp(argBufs[0].asPtr(), argvPtrs.asPtr()) }
            unsafe { cRawExit(127) }
        }

        // Parent closes child-side fds
        if inPipe[0] >= 0 { let _ = unsafe { close(inPipe[0]) } }
        if outPipe[1] >= 0 { let _ = unsafe { close(outPipe[1]) } }
        if errPipe[1] >= 0 { let _ = unsafe { close(errPipe[1]) } }

        let childStdin = if inPipe[1] >= 0 { Option.Some(ChildStdin.new(inPipe[1])) } else { Option.None }
        let childStdout = if outPipe[0] >= 0 { Option.Some(ChildStdout { inner: PipeReader.new(outPipe[0]) }) } else { Option.None }
        let childStderr = if errPipe[0] >= 0 { Option.Some(ChildStderr { inner: PipeReader.new(errPipe[0]) }) } else { Option.None }

        CoreResult.Ok(Child {
            pid,
            handle: 0,
            status: Option.None,
            stdin: childStdin,
            stdout: childStdout,
            stderr: childStderr,
        })
    }

    /// Executes the command as a child process, returning a handle to it without waiting.
    public func spawn(&self) -> Result<Child> {
        self.spawnWith(self.stdinCfg, self.stdoutCfg, self.stderrCfg)
    }

    /// Executes the command as a child process, asynchronously waiting for it to finish
    /// and returning its exit status.
    public async func status(&self) -> Result<ExitStatus> {
        var child = self.spawn()?
        child.wait().await
    }

    /// Executes the command as a child process, waiting for it to finish and returning its status.
    public func statusBlocking(&self) -> Result<ExitStatus> {
        var child = self.spawn()?
        child.waitBlocking()
    }

    /// Executes the command as a child process, asynchronously waiting for it to finish
    /// and collecting its stdout and stderr.
    public async func output(&self) -> Result<Output> {
        let child = self.spawnWith(self.stdinCfg, Stdio.Piped, Stdio.Piped)?
        child.waitWithOutput().await
    }

    /// Executes the command as a child process, waiting for it to finish and collecting its stdout and stderr.
    public func outputBlocking(&self) -> Result<Output> {
        let child = self.spawnWith(self.stdinCfg, Stdio.Piped, Stdio.Piped)?
        child.waitWithOutputBlocking()
    }
}

func closePair(fds: &[c_int; 2]) {
    if fds[0] >= 0 { let _ = unsafe { close(fds[0]) } }
    if fds[1] >= 0 { let _ = unsafe { close(fds[1]) } }
}

/// The status a program exits with (Rust's `ExitCode`): `ExitCode.SUCCESS`,
/// `ExitCode.FAILURE`, or `ExitCode.from(n)`.
public struct ExitCode {
    raw: int32
}

implement ExitCode {
    /// Exit status 0.
    public const SUCCESS: ExitCode = ExitCode { raw: 0 }
    /// Exit status 1.
    public const FAILURE: ExitCode = ExitCode { raw: 1 }

    /// The exit status `code`.
    public func from(code: uint8) -> ExitCode {
        ExitCode { raw: code as int32 }
    }

    /// Exits the process now with this status.
    public func exitProcess(self) -> never {
        exit(self.raw)
    }

    internal func toInt32(self) -> int32 {
        self.raw
    }
}

implement Copy for ExitCode {}
implement Clone for ExitCode {
    func clone(&self) -> ExitCode { *self }
}
implement PartialEq for ExitCode {
    func eq(&self, other: &ExitCode) -> bool { self.raw == other.raw }
}
implement Debug for ExitCode {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("ExitCode(")?
        Debug.fmt(&self.raw, f)?
        f.writeStr(")")
    }
}

/// What `main` may return (Rust's `Termination`): `()`, `ExitCode`, an
/// `int32` exit status, or a `Result` whose error is printed as
/// `Error: {err:?}` before the program exits with status 1.
public trait Termination {
    /// The exit status this value stands for.
    func report(self) -> ExitCode
}

implement Termination for () {
    func report(self) -> ExitCode { ExitCode.SUCCESS }
}

implement Termination for ExitCode {
    func report(self) -> ExitCode { self }
}

implement Termination for int32 {
    func report(self) -> ExitCode { ExitCode { raw: self } }
}

implement<T: Termination, E: Debug> Termination for CoreResult<T, E> {
    func report(self) -> ExitCode {
        match self {
            CoreResult.Ok(v) => v.report()
            CoreResult.Err(e) => {
                eprintln("Error: {e:?}")
                ExitCode.FAILURE
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Windows
// ---------------------------------------------------------------------------
//
// A child is a `CreateProcessW` process; its pipes are anonymous pipes,
// which Windows can't poll, so their async reads and writes run on the
// blocking pool. An exit status is the exit code.

@cfg(target_os = "windows")
implement ExitStatus {
    /// Returns `true` if the process exited with status code 0.
    public func success(&self) -> bool { self.raw == 0 }

    /// Returns the exit code of the process.
    public func code(&self) -> Option<int32> { Option.Some(self.raw) }

    /// Windows has no signals: always `None`.
    public func signal(&self) -> Option<int32> { Option.None }
}

@cfg(target_os = "windows")
func waitPidBlocking(pid: c_int, handle: int) -> Result<ExitStatus> {
    if unsafe { sys.WaitForSingleObject(handle, sys.INFINITE) } != sys.WAIT_OBJECT_0 {
        return CoreResult.Err(Error.lastOsError())
    }
    exitStatusOf(handle)
}

@cfg(target_os = "windows")
func exitStatusOf(handle: int) -> Result<ExitStatus> {
    var code: uint32 = 0
    if unsafe { sys.GetExitCodeProcess(handle, &mut code as *mut uint32) } == 0 {
        return CoreResult.Err(Error.lastOsError())
    }
    CoreResult.Ok(ExitStatus { raw: code as int32 })
}

@cfg(target_os = "windows")
implement Child {
    /// Forces the child process to exit (`TerminateProcess`, exit code 1).
    /// Does nothing if the child has already been waited on.
    public func kill(&mut self) -> Result<()> {
        if self.status.isSome() {
            return CoreResult.Ok(())
        }
        if unsafe { sys.TerminateProcess(self.handle, 1) } == 0 {
            // It may have exited already, which isn't an error.
            if self.tryWait()?.isSome() {
                return CoreResult.Ok(())
            }
            return CoreResult.Err(Error.lastOsError())
        }
        CoreResult.Ok(())
    }

    /// Attempts to collect the exit status of the child if it has already exited,
    /// without blocking.
    public func tryWait(&mut self) -> Result<Option<ExitStatus>> {
        match self.status {
            Option.Some(st) => return CoreResult.Ok(Option.Some(st))
            Option.None => {}
        }
        match unsafe { sys.WaitForSingleObject(self.handle, 0) } {
            sys.WAIT_OBJECT_0 => {
                let st = exitStatusOf(self.handle)?
                self.status = Option.Some(st)
                CoreResult.Ok(Option.Some(st))
            }
            sys.WAIT_TIMEOUT => CoreResult.Ok(Option.None)
            _ => CoreResult.Err(Error.lastOsError())
        }
    }
}

@cfg(target_os = "windows")
implement PipeReader {
    async func readAsync(&mut self, buf: &mut [uint8]) -> Result<uint> {
        if buf.len() == 0 {
            return CoreResult.Ok(0)
        }
        let fd = self.fd
        let len = buf.len()
        let got = spawnBlocking(func() -> Result<Vec<uint8>> {
            var tmp: Vec<uint8> = vec[0 as uint8; len]
            let n = unsafe { read(fd, tmp.asMutPtr(), len) }
            if n < 0 {
                return CoreResult.Err(Error.lastOsError())
            }
            tmp.truncate(n as uint)
            CoreResult.Ok(tmp)
        }).await?
        var i: uint = 0
        while i < got.len() {
            buf[i] = got[i]
            i += 1
        }
        CoreResult.Ok(got.len())
    }
}

@cfg(target_os = "windows")
implement ChildStdin {
    async func writeAsync(&mut self, buf: &[uint8]) -> Result<uint> {
        if self.fd < 0 {
            return CoreResult.Err(Error.fromStatic(ErrorKind.BrokenPipe, "child stdin is closed"))
        }
        if buf.len() == 0 {
            return CoreResult.Ok(0)
        }
        let fd = self.fd
        var owned: Vec<uint8> = Vec.withCapacity(buf.len())
        owned.extendFromSlice(buf)
        spawnBlocking(func() -> Result<uint> {
            let n = unsafe { write(fd, owned.asPtr(), owned.len()) }
            if n < 0 { CoreResult.Err(Error.lastOsError()) } else { CoreResult.Ok(n as uint) }
        }).await
    }
}

/// Pipes and handles never block on a "would block" on Windows: these are
/// never reached.
@cfg(target_os = "windows")
func waitPoll(fd: c_int, events: int16) -> Result<()> { CoreResult.Ok(()) }

@cfg(target_os = "windows")
unsafe func close(fd: c_int) -> c_int {
    if unsafe { sys.CloseHandle(fd as sys.Handle) } != 0 { 0 } else { -1 }
}

/// Held while pipes are made and a child is created, so a child started on
/// another thread doesn't inherit this one's pipe ends (Rust does the same).
@cfg(target_os = "windows")
static SPAWN_LOCK: AtomicBool = AtomicBool.new(false)

/// `SECURITY_ATTRIBUTES` with `bInheritHandle`.
@cfg(target_os = "windows")
@repr(C)
struct SecurityAttributes {
    length: uint32
    descriptor: *const uint8
    inherit: c_int
}

/// An inheritable pipe: (read end, write end). The parent's end, `keep`
/// (0 for the read end, 1 for the write end), isn't inherited.
@cfg(target_os = "windows")
func makePipe(keep: uint) -> Result<[c_int; 2]> {
    let sa = SecurityAttributes { length: 24, descriptor: null<uint8>(), inherit: 1 }
    var r: sys.Handle = 0
    var w: sys.Handle = 0
    if unsafe { sys.CreatePipe(&mut r as *mut sys.Handle, &mut w as *mut sys.Handle, &sa as *const SecurityAttributes as *const uint8, 0) } == 0 {
        return CoreResult.Err(Error.lastOsError())
    }
    let fds: [c_int; 2] = [r as c_int, w as c_int]
    // HANDLE_FLAG_INHERIT off for the parent's end.
    let _ = unsafe { sys.SetHandleInformation(fds[keep] as sys.Handle, 1, 0) }
    CoreResult.Ok(fds)
}

/// The `NUL` device, inheritable, for reading or writing.
@cfg(target_os = "windows")
func openNul(writing: bool) -> Result<c_int> {
    let sa = SecurityAttributes { length: 24, descriptor: null<uint8>(), inherit: 1 }
    let name = sys.toWide("NUL")
    let access: uint32 = if writing { 0x4000_0000 } else { 0x8000_0000 }
    // FILE_SHARE_READ | FILE_SHARE_WRITE, OPEN_EXISTING
    let h = unsafe { sys.CreateFileW(name.asPtr(), access, 3, &sa as *const SecurityAttributes as *const uint8, 3, 0, 0) }
    if h == sys.INVALID_HANDLE_VALUE {
        return CoreResult.Err(Error.lastOsError())
    }
    CoreResult.Ok(h as c_int)
}

/// Appends `arg` to a command line, quoted so the C runtime's parser (and
/// `env.args()`) reads it back as it is: in quotes if it is empty or has a
/// space, tab or quote, with each quote and the backslashes before a quote
/// or the closing quote doubled.
@cfg(target_os = "windows")
func appendArg(line: &mut Vec<uint16>, arg: &string) {
    let quote = arg.isEmpty() || arg.contains(' ') || arg.contains('\t') || arg.contains('"')
    if quote {
        line.push(0x22)
    }
    var backslashes: uint = 0
    for unit in arg.encodeUtf16() {
        if unit == 0x5C {
            backslashes += 1
        } else {
            if unit == 0x22 {
                // The backslashes before a quote, doubled, then the quote escaped.
                var k: uint = 0
                while k < backslashes + 1 {
                    line.push(0x5C)
                    k += 1
                }
            }
            backslashes = 0
        }
        line.push(unit)
    }
    if quote {
        // Backslashes before the closing quote, doubled.
        var k: uint = 0
        while k < backslashes {
            line.push(0x5C)
            k += 1
        }
        line.push(0x22)
    }
}

/// The child's environment block: this process's, with the command's
/// variables set (names compared without case, as Windows does).
@cfg(target_os = "windows")
func environmentBlock(overrides: &Vec<(string, string)>) -> Vec<uint16> {
    var all: Vec<(string, string)> = envVars()
    for (k, v) in overrides.iter() {
        var found = false
        var i: uint = 0
        while i < all.len() {
            if all[i].0.eqIgnoreAsciiCase(k.asStr()) {
                all[i].1 = v.clone()
                found = true
            }
            i += 1
        }
        if !found {
            all.push((k.clone(), v.clone()))
        }
    }
    var block: Vec<uint16> = Vec.new()
    for (k, v) in all.iter() {
        for u in k.encodeUtf16() { block.push(u) }
        block.push(0x3D)
        for u in v.encodeUtf16() { block.push(u) }
        block.push(0)
    }
    if block.isEmpty() {
        block.push(0)
    }
    block.push(0)
    block
}

@cfg(target_os = "windows")
implement Command {
    func spawnWith(&self, stdinCfg: Stdio, stdoutCfg: Stdio, stderrCfg: Stdio) -> Result<Child> {
        var line: Vec<uint16> = Vec.new()
        appendArg(&mut line, self.program.asStr())
        for a in self.argsList.iter() {
            line.push(0x20)
            appendArg(&mut line, a.asStr())
        }
        line.push(0)
        var env: Vec<uint16> = Vec.new()
        if !self.envList.isEmpty() {
            env = environmentBlock(&self.envList)
        }
        let cwd: Option<Vec<uint16>> = match &self.cwd {
            Option.Some(d) => Option.Some(sys.toWide(d.asStr()))
            Option.None => Option.None
        }

        while SPAWN_LOCK.compareExchange(false, true, Ordering.Acquire, Ordering.Relaxed).isErr() {
            let _ = unsafe { sys.SwitchToThread() }
        }
        let result = self.spawnLocked(stdinCfg, stdoutCfg, stderrCfg, &mut line, &env, &cwd)
        SPAWN_LOCK.store(false, Ordering.Release)
        result
    }

    func spawnLocked(&self, stdinCfg: Stdio, stdoutCfg: Stdio, stderrCfg: Stdio, line: &mut Vec<uint16>, env: &Vec<uint16>, cwd: &Option<Vec<uint16>>) -> Result<Child> {
        // Each stream: (the child's handle, the parent's end or -1, whether
        // the child's handle is ours to close).
        var ends: [(c_int, c_int, bool); 3] = [(-1, -1, false); 3]
        let cfgs = [stdinCfg, stdoutCfg, stderrCfg]
        let stdIds = [sys.STD_INPUT_HANDLE, sys.STD_OUTPUT_HANDLE, sys.STD_ERROR_HANDLE]
        var i: uint = 0
        while i < 3 {
            let made = match cfgs[i] {
                Stdio.Piped => {
                    // stdin: the parent keeps the write end; others the read end.
                    match makePipe(if i == 0 { 1 } else { 0 }) {
                        CoreResult.Ok(p) => CoreResult.Ok(if i == 0 { (p[0], p[1], true) } else { (p[1], p[0], true) })
                        CoreResult.Err(e) => CoreResult.Err(e)
                    }
                }
                Stdio.Null => match openNul(i != 0) {
                    CoreResult.Ok(h) => CoreResult.Ok((h, -1, true))
                    CoreResult.Err(e) => CoreResult.Err(e)
                }
                Stdio.Inherit => CoreResult.Ok((unsafe { sys.GetStdHandle(stdIds[i]) } as c_int, -1, false))
            }
            match made {
                CoreResult.Ok(e) => ends[i] = e
                CoreResult.Err(e) => {
                    closeEnds(&ends, true)
                    return CoreResult.Err(e)
                }
            }
            i += 1
        }

        // STARTUPINFOW (104 bytes): cb, flags at 60, then the three handles at 80.
        var si: [uint8; 104] = [0; 104]
        putU32(&mut si, 0, 104)
        putU32(&mut si, 60, 0x100) // STARTF_USESTDHANDLES
        putU64(&mut si, 80, ends[0].0 as int as uint64)
        putU64(&mut si, 88, ends[1].0 as int as uint64)
        putU64(&mut si, 96, ends[2].0 as int as uint64)
        // PROCESS_INFORMATION: process, thread, process id, thread id.
        var pi: [uint8; 24] = [0; 24]
        let envPtr = if env.isEmpty() { null<uint16>() } else { env.asPtr() }
        let cwdPtr = match cwd {
            Option.Some(d) => d.asPtr()
            Option.None => null<uint16>()
        }
        // CREATE_UNICODE_ENVIRONMENT
        let ok = unsafe {
            sys.CreateProcessW(null<uint16>(), line.asMutPtr(), null<uint8>(), null<uint8>(), 1, 0x400, envPtr as *const uint8, cwdPtr, si.asPtr(), pi.asMutPtr())
        }
        if ok == 0 {
            let e = Error.lastOsError()
            closeEnds(&ends, true)
            return CoreResult.Err(e)
        }
        closeEnds(&ends, false)
        let process = int64.fromLeBytes([pi[0], pi[1], pi[2], pi[3], pi[4], pi[5], pi[6], pi[7]]) as int
        let thread = int64.fromLeBytes([pi[8], pi[9], pi[10], pi[11], pi[12], pi[13], pi[14], pi[15]]) as int
        let pid = uint32.fromLeBytes([pi[16], pi[17], pi[18], pi[19]])
        let _ = unsafe { sys.CloseHandle(thread) }

        let childStdin = if ends[0].1 >= 0 { Option.Some(ChildStdin.new(ends[0].1)) } else { Option.None }
        let childStdout = if ends[1].1 >= 0 { Option.Some(ChildStdout { inner: PipeReader.new(ends[1].1) }) } else { Option.None }
        let childStderr = if ends[2].1 >= 0 { Option.Some(ChildStderr { inner: PipeReader.new(ends[2].1) }) } else { Option.None }
        CoreResult.Ok(Child {
            pid: pid as c_int,
            handle: process,
            status: Option.None,
            stdin: childStdin,
            stdout: childStdout,
            stderr: childStderr,
        })
    }
}

/// Closes the child's handles that are ours, and with `parentsToo` the
/// parent's pipe ends as well (when spawning failed).
@cfg(target_os = "windows")
func closeEnds(ends: &[(c_int, c_int, bool); 3], parentsToo: bool) {
    var i: uint = 0
    while i < 3 {
        if ends[i].2 && ends[i].0 != -1 {
            let _ = unsafe { close(ends[i].0) }
        }
        if parentsToo && ends[i].1 != -1 {
            let _ = unsafe { close(ends[i].1) }
        }
        i += 1
    }
}

@cfg(target_os = "windows")
func putU32(b: &mut [uint8; 104], at: uint, v: uint32) {
    let le = v.toLeBytes()
    var i: uint = 0
    while i < 4 {
        b[at + i] = le[i]
        i += 1
    }
}

@cfg(target_os = "windows")
func putU64(b: &mut [uint8; 104], at: uint, v: uint64) {
    let le = v.toLeBytes()
    var i: uint = 0
    while i < 8 {
        b[at + i] = le[i]
        i += 1
    }
}
