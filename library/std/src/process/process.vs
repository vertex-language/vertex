//! Subprocess creation and current-process utilities (`std/process`).

package process

import { Option } from "core/option"
import { Result as CoreResult } from "core/result"
import { Copy } from "core/marker"
import { Clone } from "core/clone"
import { PartialEq, Eq } from "core/cmp"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { null } from "core/ptr"
import { Vec } from "alloc/vec"
import { String } from "alloc/string"
import { Error, ErrorKind, Result, cStringBytes } from "std/io"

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
    func pipe(fds: *mut c_int) -> c_int
    func dup2(oldfd: c_int, newfd: c_int) -> c_int
    func close(fd: c_int) -> c_int
    func read(fd: c_int, buf: *mut uint8, count: uint) -> int
    func chdir(path: *const uint8) -> c_int
    func setenv(name: *const uint8, value: *const uint8, overwrite: c_int) -> c_int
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

/// A process builder, providing fine-grained control over how a new process is spawned.
public struct Command {
    program: string
    argsList: Vec<string>
    envList: Vec<(string, string)>
    cwd: Option<string>
}

implement Command {
    /// Constructs a new `Command` for launching `program`.
    public func new(program: &string) -> Command {
        Command {
            program: String.from(program),
            argsList: Vec.new(),
            envList: Vec.new(),
            cwd: Option.None,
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

    /// Executes the command as a child process, waiting for it to finish and returning its status.
    public func statusBlocking(&self) -> Result<ExitStatus> {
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

        let pid = unsafe { fork() }
        if pid < 0 {
            return CoreResult.Err(Error.lastOsError())
        }
        if pid == 0 {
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

    /// Executes the command as a child process, waiting for it to finish and collecting its stdout and stderr.
    public func outputBlocking(&self) -> Result<Output> {
        var outPipe: [c_int; 2] = [-1, -1]
        var errPipe: [c_int; 2] = [-1, -1]
        if unsafe { pipe(outPipe.asMutPtr()) } < 0 {
            return CoreResult.Err(Error.lastOsError())
        }
        if unsafe { pipe(errPipe.asMutPtr()) } < 0 {
            let err = Error.lastOsError()
            let _ = unsafe { close(outPipe[0]) }
            let _ = unsafe { close(outPipe[1]) }
            return CoreResult.Err(err)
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

        let pid = unsafe { fork() }
        if pid < 0 {
            let err = Error.lastOsError()
            let _ = unsafe { close(outPipe[0]) }
            let _ = unsafe { close(outPipe[1]) }
            let _ = unsafe { close(errPipe[0]) }
            let _ = unsafe { close(errPipe[1]) }
            return CoreResult.Err(err)
        }
        if pid == 0 {
            let _ = unsafe { close(outPipe[0]) }
            let _ = unsafe { close(errPipe[0]) }
            let _ = unsafe { dup2(outPipe[1], 1) }
            let _ = unsafe { dup2(errPipe[1], 2) }
            let _ = unsafe { close(outPipe[1]) }
            let _ = unsafe { close(errPipe[1]) }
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

        let _ = unsafe { close(outPipe[1]) }
        let _ = unsafe { close(errPipe[1]) }

        let stdout = drainFd(outPipe[0])
        let stderr = drainFd(errPipe[0])
        let _ = unsafe { close(outPipe[0]) }
        let _ = unsafe { close(errPipe[0]) }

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
        CoreResult.Ok(Output {
            status: ExitStatus { raw: rawStatus as int32 },
            stdout,
            stderr,
        })
    }
}

func drainFd(fd: c_int) -> Vec<uint8> {
    var out: Vec<uint8> = Vec.new()
    var buf: [uint8; 4096] = [0; 4096]
    loop {
        let n = unsafe { read(fd, buf.asMutPtr(), 4096) }
        if n <= 0 {
            break
        }
        var i: uint = 0
        let count = n as uint
        while i < count {
            out.push(buf[i])
            i += 1
        }
    }
    out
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

    package func toInt32(self) -> int32 {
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
