// Advisory file locks (`File.lock`, `tryLock`, `lockShared`, `unlock`,
// blocking and async) and `OpenOptions.mode`.
package main

import { File, Metadata, OpenOptions, removeFileBlocking, metadataBlocking } from "fs"
import { ErrorKind } from "io"
import "env"
import "process"
import "task"

@cfg(not(target_os = "windows"))
func checkMode(meta: &Metadata) -> bool {
    (meta.mode() & 0o777) == 0o600
}

@cfg(target_os = "windows")
func checkMode(meta: &Metadata) -> bool {
    meta.isFile()
}

func testBlocking(lockPath: &string, modePath: &string) {
    var f1 = OpenOptions.new().read(true).write(true).create(true).openBlocking(lockPath).unwrap()
    var f2 = OpenOptions.new().read(true).write(true).openBlocking(lockPath).unwrap()

    f1.lockBlocking().unwrap()
    match f2.tryLockBlocking() {
        Err(e) => println("contended: {:?}", e.kind())
        Ok(()) => panic("expected WouldBlock while f1 holds exclusive lock")
    }
    match f2.tryLockSharedBlocking() {
        Err(e) => println("shared contended: {:?}", e.kind())
        Ok(()) => panic("expected WouldBlock for shared lock while exclusive held")
    }

    f1.unlockBlocking().unwrap()

    f1.lockSharedBlocking().unwrap()
    f2.tryLockSharedBlocking().unwrap()
    println("shared ok")
    f1.unlockBlocking().unwrap()
    f2.unlockBlocking().unwrap()

    let _secret = OpenOptions.new().write(true).create(true).truncate(true).mode(0o600).openBlocking(modePath).unwrap()
    let meta = metadataBlocking(modePath).unwrap()
    println("mode ok: {}", checkMode(&meta))
}

async func testAsync(lockPath: string) {
    var f1 = OpenOptions.new().read(true).write(true).open(lockPath.asStr()).await.unwrap()
    var f2 = OpenOptions.new().read(true).write(true).open(lockPath.asStr()).await.unwrap()

    f1.lock().await.unwrap()
    match f2.tryLock().await {
        Err(e) => println("async contended: {:?}", e.kind())
        Ok(()) => panic("expected WouldBlock on async tryLock")
    }
    f1.unlock().await.unwrap()
    f2.tryLock().await.unwrap()
    f2.unlock().await.unwrap()
    println("async ok")
}

func main() {
    let dir = env.tempDir()
    let pid = process.id()
    let lockPath = dir.join(format("vertex-fs-lock-test-{pid}.lock").asStr())
    let modePath = dir.join(format("vertex-fs-mode-test-{pid}.secret").asStr())

    let _ = removeFileBlocking(lockPath.asStr())
    let _ = removeFileBlocking(modePath.asStr())

    testBlocking(lockPath.asStr(), modePath.asStr())
    task.blockOn(testAsync(lockPath.intoString()))

    let _ = removeFileBlocking(dir.join(format("vertex-fs-lock-test-{pid}.lock").asStr()).asStr())
    let _ = removeFileBlocking(modePath.asStr())
}
