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

func setCloexec(fd: c_int) {
    let _ = unsafe { fcntl(fd, F_SETFD, FD_CLOEXEC) }
}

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

func waitPidBlocking(pid: c_int) -> Result<ExitStatus> {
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
public func id() -> uint32 {
    unsafe { getpid() as uint32 }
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
    status: Option<ExitStatus>
    /// Handle for writing to the child's standard input, if configured with `Stdio.Piped`.
    public stdin: Option<ChildStdin>
    /// Handle for reading from the child's standard output, if configured with `Stdio.Piped`.
    public stdout: Option<ChildStdout>
    /// Handle for reading from the child's standard error, if configured with `Stdio.Piped`.
    public stderr: Option<ChildStderr>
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

    /// Forces the child process to exit by sending `SIGKILL`.
    /// Does nothing if the child has already been waited on.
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
        let st = waitPidBlocking(self.pid)?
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
        let st = spawnBlocking(func() -> Result<ExitStatus> { waitPidBlocking(pid) }).await?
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
