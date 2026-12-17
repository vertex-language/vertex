/// Read-only memory-mapped files (`std/fs.Mmap`).
package fs

import { Result as CoreResult } from "core/result"
import { Send, Sync } from "core/marker"
import { Drop } from "core/ops"
import { Debug, Formatter, Result as FmtResult } from "core/fmt"
import { null, nullMut } from "core/ptr"
import { fromRawParts } from "core/slice"
import { String } from "alloc/string"
import { Error, ErrorKind, Result } from "std/io"
import { spawnBlocking } from "std/task"

@cfg(target_os = "windows")
import "std/sys"

@cfg(not(target_os = "windows"))
const PROT_READ: c_int = 1
@cfg(not(target_os = "windows"))
const MAP_PRIVATE: c_int = 2

@cfg(not(target_os = "windows"))
unsafe extern "C" {
    func mmap(addr: *mut uint8, len: uint, prot: c_int, flags: c_int, fd: c_int, offset: int64) -> *mut uint8
    func munmap(addr: *mut uint8, len: uint) -> c_int
}

@cfg(target_os = "windows")
const PAGE_READONLY: uint32 = 0x02
@cfg(target_os = "windows")
const FILE_MAP_READ: uint32 = 0x04

/// A read-only memory-mapped view of a file.
///
/// The OS demand-pages file contents on access without copying the entire file
/// into heap memory. The mapping is released automatically on `Drop`.
///
/// Callers must ensure the underlying file is not truncated or modified in
/// place while the mapping is live.
public struct Mmap {
    ptr: *const uint8
    len: uint
}

unsafe implement Send for Mmap {}
unsafe implement Sync for Mmap {}

implement Mmap {
    /// Maps the entire `file` read-only (`PROT_READ | MAP_PRIVATE` /
    /// `CreateFileMappingW` + `MapViewOfFile`).
    ///
    /// For empty (0-byte) files, returns an empty mapping without invoking the
    /// OS mapper.
    public func openBlocking(file: &File) -> Result<Mmap> {
        let meta = file.metadataBlocking()?
        let fileSize = meta.len()
        if fileSize == 0 {
            return CoreResult.Ok(Mmap { ptr: null<uint8>(), len: 0 })
        }
        if fileSize > (uint.MAX as uint64) {
            return CoreResult.Err(Error.new(ErrorKind.InvalidInput, "file too large to memory-map"))
        }
        let mapLen = fileSize as uint
        mmapFd(file.asRawFd(), mapLen)
    }

    /// Opens `path` read-only and memory-maps its entire contents, blocking
    /// the current thread.
    public func openPathBlocking(path: &string) -> Result<Mmap> {
        let file = File.openBlocking(path)?
        Mmap.openBlocking(&file)
    }

    /// Opens `path` read-only and memory-maps its entire contents on the
    /// blocking pool.
    public async func openPath(path: &string) -> Result<Mmap> {
        let owned = String.from(path)
        spawnBlocking(func() -> Result<Mmap> {
            Mmap.openPathBlocking(owned.asStr())
        }).await
    }

    /// Returns the mapped file contents as a byte slice.
    public func asBytes(&self) -> &[uint8] {
        if self.len == 0 {
            return &[]
        }
        unsafe { fromRawParts(self.ptr, self.len) }
    }

    /// Length of the mapping in bytes.
    public func len(&self) -> uint { self.len }

    /// Returns `true` if the mapped file is empty (0 bytes).
    public func isEmpty(&self) -> bool { self.len == 0 }
}

implement Drop for Mmap {
    func drop(&mut self) {
        if self.len > 0 && !self.ptr.isNull() {
            munmapPtr(self.ptr, self.len)
            self.ptr = null<uint8>()
            self.len = 0
        }
    }
}

implement Debug for Mmap {
    func fmt(&self, f: &mut Formatter) -> FmtResult {
        write(f, "Mmap {{ len: {} }}", self.len)
    }
}

@cfg(not(target_os = "windows"))
func mmapFd(fd: c_int, mapLen: uint) -> Result<Mmap> {
    let raw = unsafe { mmap(nullMut<uint8>(), mapLen, PROT_READ, MAP_PRIVATE, fd, 0) }
    let failed: uint = (0 as uint).wrappingSub(1)
    if (raw as uint) == failed {
        return CoreResult.Err(Error.lastOsError())
    }
    CoreResult.Ok(Mmap { ptr: raw as *const uint8, len: mapLen })
}

@cfg(not(target_os = "windows"))
func munmapPtr(ptr: *const uint8, len: uint) {
    let _ = unsafe { munmap(ptr as *mut uint8, len) }
}

@cfg(target_os = "windows")
func mmapFd(fd: c_int, mapLen: uint) -> Result<Mmap> {
    let mapping = unsafe {
        sys.CreateFileMappingW(fd as sys.Handle, null<uint8>(), PAGE_READONLY, 0, 0, null<uint16>())
    }
    if mapping == 0 {
        return CoreResult.Err(Error.lastOsError())
    }
    let raw = unsafe { sys.MapViewOfFile(mapping, FILE_MAP_READ, 0, 0, mapLen) }
    let _ = unsafe { sys.CloseHandle(mapping) }
    if raw.isNull() {
        return CoreResult.Err(Error.lastOsError())
    }
    CoreResult.Ok(Mmap { ptr: raw as *const uint8, len: mapLen })
}

@cfg(target_os = "windows")
func munmapPtr(ptr: *const uint8, _len: uint) {
    let _ = unsafe { sys.UnmapViewOfFile(ptr) }
}
