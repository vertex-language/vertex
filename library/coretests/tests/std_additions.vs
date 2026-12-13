// Tests for std additions: random, signal, encoding/hex, encoding/base64,
// AnyError (prelude), sync.OnceLock, task.Mutex/RwLock, time.interval &
// time.pause/advance/resume, process async & Child, env.currentExe,
// fs symlinks & canonicalize, io.isTerminal.

package coretests_tests

import "random"
import "signal"
import "encoding/hex"
import "encoding/base64"
import "sync"
import "task"
import "time"
import "process"
import "env"
import "fs"
import "io"
import "thread"
import { Error } from "error"
import { Debug, Display, Formatter, Result as FmtResult } from "fmt"
import { Vec } from "vec"
import { String } from "string"
import { Arc } from "sync"
import { Duration } from "time"
import { fromUtf8 } from "str"

// Sends a signal to this process (Unix only: Windows has no SIGUSR1).
@cfg(unix)
unsafe extern "C" {
    @linkName("kill")
    func testKill(pid: c_int, sig: c_int) -> c_int
}

@cfg(all(unix, not(any(target_os = "linux", target_os = "android"))))
const TEST_SIGUSR1: c_int = 30
@cfg(all(unix, any(target_os = "linux", target_os = "android")))
const TEST_SIGUSR1: c_int = 10

// ---------------------------------------------------------------------------
// 1. std/random
// ---------------------------------------------------------------------------

@test
func random_os_csprng_and_seeded() {
    let a = random.bytes(32)
    let b = random.bytes(32)
    assertEq(a.len(), 32)
    assertEq(b.len(), 32)
    assert(a != b)

    // Large fill (> 256 bytes, tests chunking in getentropy)
    var big: [uint8; 600] = [0; 600]
    random.fill(&mut big)
    var anyNonZero = false
    for byte in big.iter() {
        if *byte != 0 {
            anyNonZero = true
            break
        }
    }
    assert(anyNonZero)

    // Range & float bounds
    var i: int32 = 0
    while i < 50 {
        let v = random.int(-10..10)
        assert(v >= -10 && v < 10)
        let u = random.uint(5..15)
        assert(u >= 5 && u < 15)
        let f = random.float()
        assert(f >= 0.0 && f < 1.0)
        i += 1
    }

    // Deterministic Seeded PRNG
    var r1 = random.Seeded.new(12345)
    var r2 = random.Seeded.new(12345)
    assertEq(r1.nextU64(), r2.nextU64())
    assertEq(r1.nextU32(), r2.nextU32())
    assertEq(r1.int(-100..100), r2.int(-100..100))
    assertEq(r1.bytes(16), r2.bytes(16))

    var arr1 = [1, 2, 3, 4, 5, 6, 7, 8]
    var arr2 = [1, 2, 3, 4, 5, 6, 7, 8]
    r1.shuffle(&mut arr1)
    r2.shuffle(&mut arr2)
    assertEq(arr1, arr2)

    let empty: [int32; 0] = []
    assert(r1.choice(&empty).isNone())
    assert(r1.choice(&arr1).isSome())
}

// ---------------------------------------------------------------------------
// 2. std/encoding (hex & base64)
// ---------------------------------------------------------------------------

@test
func encoding_hex_and_base64() {
    // Hex
    let raw: [uint8; 4] = [0xDE, 0xAD, 0xBE, 0x0F]
    assertEq(hex.encode(&raw), String.from("deadbe0f"))
    assertEq(hex.encodeUpper(&raw), String.from("DEADBE0F"))
    let dec = hex.decode("DeAdBe0f").unwrap()
    assertEq(dec.asSlice(), &raw[..])
    assert(hex.decode("abc").isErr())
    assert(hex.decode("zz").isErr())

    // Base64 RFC 4648 test vectors
    assertEq(base64.encode("".asBytes()), String.from(""))
    assertEq(base64.encode("f".asBytes()), String.from("Zg=="))
    assertEq(base64.encode("fo".asBytes()), String.from("Zm8="))
    assertEq(base64.encode("foo".asBytes()), String.from("Zm9v"))
    assertEq(base64.encode("foobar".asBytes()), String.from("Zm9vYmFy"))
    assertEq(base64.encodeNoPad("f".asBytes()), String.from("Zg"))
    assertEq(base64.encodeNoPad("fo".asBytes()), String.from("Zm8"))

    assertEq(base64.decode("Zg==").unwrap().asSlice(), "f".asBytes())
    assertEq(base64.decode("Zg").unwrap().asSlice(), "f".asBytes())
    assertEq(base64.decode("Zm9vYmFy").unwrap().asSlice(), "foobar".asBytes())
    assert(base64.decode("!!!").isErr())
    assert(base64.decode("a").isErr())

    // Base64 URL-safe
    let bin: [uint8; 3] = [0xFB, 0xEF, 0xFF]
    let stdEnc = base64.encode(&bin)
    let urlEnc = base64.encodeUrl(&bin)
    assertEq(stdEnc, String.from("++//"))
    assertEq(urlEnc, String.from("--__"))
    assertEq(base64.decodeUrl(urlEnc.asStr()).unwrap().asSlice(), &bin[..])
    assertEq(base64.encodeUrlNoPad("f".asBytes()), String.from("Zg"))
}

// ---------------------------------------------------------------------------
// 3. AnyError (in prelude)
// ---------------------------------------------------------------------------

struct AppInnerErr {
    code: int32
}

implement Debug for AppInnerErr {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        write(f, "AppInnerErr({})", self.code)
    }
}

implement Display for AppInnerErr {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        write(f, "inner {}", self.code)
    }
}

implement Error for AppInnerErr {}

struct AppOuterErr {
    cause: AppInnerErr
}

implement Debug for AppOuterErr {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("AppOuterErr")
    }
}

implement Display for AppOuterErr {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        f.writeStr("outer failed")
    }
}

implement Error for AppOuterErr {
    func source(&self) -> Option<&dyn Error> {
        let e: &dyn Error = &self.cause
        Option.Some(e)
    }
}

func fallibleHelper(flag: bool) -> Result<int32, AnyError> {
    if flag {
        let _ = fs.readTextBlocking("/nonexistent_vertex_std_test_file_xyz")?
        Result.Ok(1)
    } else {
        Result.Err(AnyError.new(AppOuterErr { cause: AppInnerErr { code: 42 } }))
    }
}

@test
func any_error_prelude_downcast_and_send() {
    let e1 = fallibleHelper(true).unwrapErr()
    assert(e1.is<io.Error>())
    assertEq(e1.downcastRef<io.Error>().unwrap().kind(), io.ErrorKind.NotFound)

    let e2 = fallibleHelper(false).unwrapErr()
    assert(e2.is<AppOuterErr>())
    assert(e2.source().isSome())
    let dbgStr = format("{:?}", e2)
    assert(dbgStr.asStr().contains("outer failed"))
    assert(dbgStr.asStr().contains("inner 42"))

    let msgErr = AnyError.msg("custom failure")
    assertEq(format("{}", msgErr), String.from("custom failure"))

    // Verify Send across task.spawn
    let got = task.blockOn(async {
        let h = task.spawn(async {
            let err = AnyError.msg("from task")
            format("{}", err)
        })
        h.await
    })
    assertEq(got, String.from("from task"))
}

// ---------------------------------------------------------------------------
// 4. sync.OnceLock
// ---------------------------------------------------------------------------

@test
func sync_once_lock() {
    var cell: sync.OnceLock<int32> = sync.OnceLock.new()
    assert(cell.get().isNone())
    assert(cell.set(10).isOk())
    assertEq(cell.set(20), Result.Err(20))
    assertEq(*cell.get().unwrap(), 10)
    *cell.getMut().unwrap() = 15
    assertEq(cell.take(), Option.Some(15))
    assert(cell.get().isNone())

    // Multi-threaded getOrInit runs initializer once
    let shared: Arc<sync.OnceLock<int32>> = Arc.new(sync.OnceLock.new())
    let count: Arc<sync.Mutex<int32>> = Arc.new(sync.Mutex.new(0))
    var handles: Vec<thread.JoinHandle<int32>> = Vec.new()
    var t: int32 = 0
    while t < 4 {
        let s = shared.clone()
        let c = count.clone()
        handles.push(thread.spawn(func() -> int32 {
            let v = s.getOrInit(func() -> int32 {
                var g = c.lock()
                *g += 1
                99
            })
            *v
        }))
        t += 1
    }
    for h in handles {
        assertEq(h.join().unwrap(), 99)
    }
    assertEq(*count.lock(), 1)
}

// ---------------------------------------------------------------------------
// 5. task.Mutex & task.RwLock
// ---------------------------------------------------------------------------

@test
func task_mutex_and_rwlock() {
    task.blockOn(async {
        let mu = Arc.new(task.Mutex.new(0))
        var handles: Vec<task.TaskHandle<()>> = Vec.new()
        var i: int32 = 0
        while i < 8 {
            let m = mu.clone()
            handles.push(task.spawn(async {
                var g = m.lock().await
                let cur = *g
                task.yieldNow().await
                *g = cur + 1
            }))
            i += 1
        }
        for h in handles {
            h.await
        }
        let finalVal = *mu.lock().await
        assertEq(finalVal, 8)

        // RwLock concurrent readers + exclusive writer
        let rw = Arc.new(task.RwLock.new(10))
        {
            let r1 = rw.read().await
            let r2 = rw.tryRead().unwrap()
            assertEq(*r1, 10)
            assertEq(*r2, 10)
            assert(rw.tryWrite().isNone())
        }
        {
            var w = rw.write().await
            task.yieldNow().await
            *w = 25
            assert(rw.tryRead().isNone())
        }
        assertEq(*rw.read().await, 25)
    })
}

// ---------------------------------------------------------------------------
// 6. time.interval & time.pause / advance / resume
// ---------------------------------------------------------------------------

@test
func time_pause_advance_and_interval() {
    task.blockOn(async {
        time.pause()
        let t0 = time.Instant.now()

        let s = time.sleep(Duration.fromSecs(60))
        let sleeper = task.spawn(async {
            s.await
            true
        })

        // Advance halfway, then the rest
        time.advance(Duration.fromSecs(30))
        assertEq(t0.elapsed(), Duration.fromSecs(30))

        time.advance(Duration.fromSecs(30))
        let slept: bool = sleeper.await
        assert(slept)
        assertEq(t0.elapsed(), Duration.fromSecs(60))

        // Interval with paused clock
        var iv = time.interval(Duration.fromMillis(500))
        // First tick is immediate
        iv.tick().await
        let start = time.Instant.now()
        let tickTask = task.spawn(async {
            iv.tick().await
            iv.tick().await
            true
        })
        time.advance(Duration.fromMillis(500))
        time.advance(Duration.fromMillis(500))
        let ticked: bool = tickTask.await
        assert(ticked)
        assertEq(start.elapsed(), Duration.fromMillis(1000))

        time.resume()
    })
}

// ---------------------------------------------------------------------------
// 7. std/signal
// ---------------------------------------------------------------------------

@cfg(unix)
@test
func signal_async_and_blocking() {
    let pid = process.id() as c_int

    // Async signal wait
    task.blockOn(async {
        let waiter = task.spawn(async {
            signal.on(signal.Signal.User1).await
        })
        let _ = thread.spawn(func() {
            time.sleepBlocking(Duration.fromMillis(20))
            let _ = unsafe { testKill(pid, TEST_SIGUSR1) }
        })
        waiter.await.unwrap()
    })

    // Blocking signal wait
    let sender = thread.spawn(func() {
        time.sleepBlocking(Duration.fromMillis(20))
        let _ = unsafe { testKill(pid, TEST_SIGUSR1) }
    })
    signal.onBlocking(signal.Signal.User1).unwrap()
    sender.join().unwrap()
}

// ---------------------------------------------------------------------------
// 8. Async process & Child
// ---------------------------------------------------------------------------

@cfg(unix)
@test
func process_async_and_child() {
    task.blockOn(async {
        // Command.status().await
        var cmdTrue = process.Command.new("true")
        let st = cmdTrue.status().await.unwrap()
        assert(st.success())

        // Command.output().await
        var cmdEcho = process.Command.new("echo")
        cmdEcho.arg("hello-vertex")
        let out = cmdEcho.output().await.unwrap()
        assert(out.status.success())
        let txt = fromUtf8(out.stdout.asSlice()).unwrap()
        assertEq(txt.trim(), "hello-vertex")

        // Piped stdin -> cat -> stdout via Child
        var cmdCat = process.Command.new("cat")
        cmdCat.stdin(process.Stdio.Piped).stdout(process.Stdio.Piped)
        var child = cmdCat.spawn().unwrap()
        assert(child.id() > 0)
        var childIn = child.stdin.take().unwrap()
        childIn.writeAll("piped-async-data".asBytes()).await.unwrap()
        childIn.close().await.unwrap()
        let catOut = child.waitWithOutput().await.unwrap()
        assert(catOut.status.success())
        assertEq(fromUtf8(catOut.stdout.asSlice()).unwrap(), "piped-async-data")

        // Kill a long-running child
        var cmdSleep = process.Command.new("sleep")
        cmdSleep.arg("60")
        var sleeper = cmdSleep.spawn().unwrap()
        sleeper.kill().unwrap()
        let killedStatus = sleeper.wait().await.unwrap()
        assert(!killedStatus.success())
        assertEq(killedStatus.signal(), Option.Some(9))
    })
}

@cfg(windows)
@test
func process_async_and_child() {
    task.blockOn(async {
        // Command.status().await
        var cmdTrue = process.Command.new("cmd")
        cmdTrue.args(&["/c", "exit 0"])
        let st = cmdTrue.status().await.unwrap()
        assert(st.success())

        // Command.output().await
        var cmdEcho = process.Command.new("cmd")
        cmdEcho.args(&["/c", "echo hello-vertex"])
        let out = cmdEcho.output().await.unwrap()
        assert(out.status.success())
        let txt = fromUtf8(out.stdout.asSlice()).unwrap()
        assertEq(txt.trim(), "hello-vertex")

        // Piped stdin -> findstr (every line) -> stdout via Child
        var cmdCat = process.Command.new("findstr")
        cmdCat.arg("^")
        cmdCat.stdin(process.Stdio.Piped).stdout(process.Stdio.Piped)
        var child = cmdCat.spawn().unwrap()
        assert(child.id() > 0)
        var childIn = child.stdin.take().unwrap()
        childIn.writeAll("piped-async-data\n".asBytes()).await.unwrap()
        childIn.close().await.unwrap()
        let catOut = child.waitWithOutput().await.unwrap()
        assert(catOut.status.success())
        assertEq(fromUtf8(catOut.stdout.asSlice()).unwrap().trim(), "piped-async-data")

        // Kill a long-running child: TerminateProcess, exit code 1
        var cmdSleep = process.Command.new("ping")
        cmdSleep.args(&["-n", "60", "127.0.0.1"]).stdout(process.Stdio.Null)
        var sleeper = cmdSleep.spawn().unwrap()
        sleeper.kill().unwrap()
        let killedStatus = sleeper.wait().await.unwrap()
        assert(!killedStatus.success())
        assertEq(killedStatus.code(), Option.Some(1))
        assertEq(killedStatus.signal(), Option.None)
    })
}

// ---------------------------------------------------------------------------
// 9. env.currentExe, fs symlinks & canonicalize, io.isTerminal
// ---------------------------------------------------------------------------

@test
func env_fs_io_os_additions() {
    // env.currentExe
    let exe = env.currentExe().unwrap()
    assert(!exe.asStr().isEmpty())
    assert(fs.existsBlocking(exe.asStr()))

    // io.isTerminal (just ensure it runs cleanly and returns bool)
    let _inTty = io.stdin().isTerminal()
    let _outTty = io.stdout().isTerminal()
    let _errTty = io.stderr().isTerminal()

    // fs symlink, readLink, symlinkMetadata, canonicalize (blocking + async)
    let tmp = env.tempDir()
    let pid = process.id()
    let dirName = format("vertex_std_symlink_test_{}", pid)
    let dir = tmp.join(dirName.asStr())
    let _ = fs.removeDirAllBlocking(dir.asStr())
    fs.createDirAllBlocking(dir.asStr()).unwrap()

    let target = dir.join("target.txt")
    let link = dir.join("link.txt")
    fs.writeTextBlocking(target.asStr(), "hello symlink").unwrap()
    fs.symlinkBlocking(target.asStr(), link.asStr()).unwrap()

    let readTarget = fs.readLinkBlocking(link.asStr()).unwrap()
    assertEq(readTarget.asStr(), target.asStr())

    let lmeta = fs.symlinkMetadataBlocking(link.asStr()).unwrap()
    assert(lmeta.isSymlink())
    let meta = fs.metadataBlocking(link.asStr()).unwrap()
    assert(meta.isFile())

    let canonTarget = fs.canonicalizeBlocking(target.asStr()).unwrap()
    let canonLink = fs.canonicalizeBlocking(link.asStr()).unwrap()
    assertEq(canonTarget.asStr(), canonLink.asStr())

    // Async versions
    task.blockOn(async {
        let link2 = dir.join("link2.txt")
        fs.symlink(target.asStr(), link2.asStr()).await.unwrap()
        let rt2 = fs.readLink(link2.asStr()).await.unwrap()
        assertEq(rt2.asStr(), target.asStr())
        let lm2 = fs.symlinkMetadata(link2.asStr()).await.unwrap()
        assert(lm2.isSymlink())
        let c2 = fs.canonicalize(link2.asStr()).await.unwrap()
        assertEq(c2.asStr(), canonTarget.asStr())
    })

    fs.removeDirAllBlocking(dir.asStr()).unwrap()
}
