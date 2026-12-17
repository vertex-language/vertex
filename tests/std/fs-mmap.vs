// Read-only memory-mapped files (`std/fs.Mmap`).
package main

import { File, Mmap, writeBytesBlocking, removeFileBlocking } from "fs"
import "env"
import "process"
import "task"

func main() {
    let dir = env.tempDir()
    let pid = process.id()
    let p1 = dir.join(format("vertex-fs-mmap-test-{pid}.bin").asStr())
    let pEmpty = dir.join(format("vertex-fs-mmap-empty-{pid}.bin").asStr())

    let payload = b"hello safetensors mmap 0123456789"
    writeBytesBlocking(p1.asStr(), &payload[..]).unwrap()
    writeBytesBlocking(pEmpty.asStr(), &[]).unwrap()

    // Map via openPathBlocking.
    let m1 = Mmap.openPathBlocking(p1.asStr()).unwrap()
    assertEq(m1.len(), payload.len())
    assert(!m1.isEmpty())
    assertEq(m1.asBytes(), &payload[..])

    // Map via openBlocking(&File), then drop the File while mapping stays live.
    let m2 = {
        let f = File.openBlocking(p1.asStr()).unwrap()
        Mmap.openBlocking(&f).unwrap()
    }
    assertEq(m2.asBytes(), &payload[..])

    // Empty file maps cleanly without EINVAL.
    let mEmpty = Mmap.openPathBlocking(pEmpty.asStr()).unwrap()
    assertEq(mEmpty.len(), 0)
    assert(mEmpty.isEmpty())
    assertEq(mEmpty.asBytes().len(), 0)

    // Async openPath.
    let m3 = task.blockOn(Mmap.openPath(p1.asStr())).unwrap()
    assertEq(m3.asBytes(), &payload[..])

    let _ = removeFileBlocking(p1.asStr())
    let _ = removeFileBlocking(pEmpty.asStr())
    println("mmap ok")
}
