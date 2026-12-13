// Linux `io_uring` reactor backend (`std/task`, Linux 5.13+ multishot poll)
// with zero external dependencies and automatic fallback to `epoll` whenever
// `io_uring_setup` is unavailable or blocked by a container seccomp profile.

package task

import { Option } from "core/option"
import { Drop } from "core/ops"
import { AtomicUint, Ordering } from "core/sync/atomic"
import { atomicLoadAcquire, atomicStoreRelease } from "core/intrinsics"
import { Mutex as SyncMutex } from "std/sync"

@cfg(any(target_os = "linux", target_os = "android"))
unsafe extern "C" {
    func syscall(number: int, ...) -> int
    func mmap(addr: *mut uint8, len: uint, prot: c_int, flags: c_int, fd: c_int, offset: int64) -> *mut uint8
    func munmap(addr: *mut uint8, len: uint) -> c_int
}

// Unified Linux syscall numbers on x86_64 and aarch64.
@cfg(any(target_os = "linux", target_os = "android"))
const SYS_IO_URING_SETUP: int = 425
@cfg(any(target_os = "linux", target_os = "android"))
const SYS_IO_URING_ENTER: int = 426

@cfg(any(target_os = "linux", target_os = "android"))
const IORING_OFF_SQ_RING: int64 = 0
@cfg(any(target_os = "linux", target_os = "android"))
const IORING_OFF_CQ_RING: int64 = 0x8000000
@cfg(any(target_os = "linux", target_os = "android"))
const IORING_OFF_SQES: int64 = 0x10000000

@cfg(any(target_os = "linux", target_os = "android"))
const IORING_FEAT_SINGLE_MMAP: uint32 = 1
@cfg(any(target_os = "linux", target_os = "android"))
const IORING_ENTER_GETEVENTS: uint32 = 1

@cfg(any(target_os = "linux", target_os = "android"))
const IORING_OP_POLL_ADD: uint8 = 6
@cfg(any(target_os = "linux", target_os = "android"))
const IORING_OP_ASYNC_CANCEL: uint8 = 14
@cfg(any(target_os = "linux", target_os = "android"))
const IORING_POLL_ADD_MULTI: uint32 = 1
@cfg(any(target_os = "linux", target_os = "android"))
const IORING_CQE_F_MORE: uint32 = 2

@cfg(any(target_os = "linux", target_os = "android"))
const PROT_RW: c_int = 3
@cfg(any(target_os = "linux", target_os = "android"))
const MAP_SHARED: c_int = 1
@cfg(any(target_os = "linux", target_os = "android"))
const URING_ENTRIES: uint32 = 256
@cfg(any(target_os = "linux", target_os = "android"))
const SQE_SIZE: uint = 64
@cfg(any(target_os = "linux", target_os = "android"))
const CQE_SIZE: uint = 16

@cfg(any(target_os = "linux", target_os = "android"))
func u32Le(buf: &[uint8], at: uint) -> uint32 {
    (buf[at] as uint32)
        | ((buf[at + 1] as uint32) << 8)
        | ((buf[at + 2] as uint32) << 16)
        | ((buf[at + 3] as uint32) << 24)
}

@cfg(any(target_os = "linux", target_os = "android"))
func writeU32Le(ptr: *mut uint8, val: uint32) {
    unsafe {
        ptr.write(val as uint8)
        ptr.add(1).write((val >> 8) as uint8)
        ptr.add(2).write((val >> 16) as uint8)
        ptr.add(3).write((val >> 24) as uint8)
    }
}

@cfg(any(target_os = "linux", target_os = "android"))
func writeU64LePtr(ptr: *mut uint8, val: uint64) {
    var k: uint = 0
    while k < 8 {
        unsafe { ptr.add(k).write((val >> (8 * k as uint64)) as uint8) }
        k += 1
    }
}

@cfg(any(target_os = "linux", target_os = "android"))
func readU64LePtr(ptr: *const uint8) -> uint64 {
    var v: uint64 = 0
    var k: uint = 0
    while k < 8 {
        v = v | ((unsafe { ptr.add(k).read() } as uint64) << (8 * k as uint64))
        k += 1
    }
    v
}

@cfg(any(target_os = "linux", target_os = "android"))
func readU32LePtr(ptr: *const uint8) -> uint32 {
    (unsafe { ptr.read() } as uint32)
        | ((unsafe { ptr.add(1).read() } as uint32) << 8)
        | ((unsafe { ptr.add(2).read() } as uint32) << 16)
        | ((unsafe { ptr.add(3).read() } as uint32) << 24)
}

@cfg(any(target_os = "linux", target_os = "android"))
struct UringPoller {
    ringFd: c_int
    sqRingPtr: *mut uint8
    sqRingSize: uint
    cqRingPtr: *mut uint8
    cqRingSize: uint
    singleMmap: bool
    sqesPtr: *mut uint8
    sqesSize: uint

    sqHead: *const uint32
    sqTail: *mut uint32
    sqMask: uint32
    sqArray: *mut uint32

    cqHead: *mut uint32
    cqTail: *const uint32
    cqMask: uint32
    cqes: *const uint8

    sqLock: SyncMutex<()>
    pendingSubmit: AtomicUint
    /// Held while re-arming a poll for a descriptor that may be closing, and
    /// while queueing a removal, so a re-arm always lands in the ring before
    /// the removal that cancels it (see `submitPollRemove`).
    armLock: SyncMutex<()>
}

@cfg(any(target_os = "linux", target_os = "android"))
unsafe implement Send for UringPoller {}
@cfg(any(target_os = "linux", target_os = "android"))
unsafe implement Sync for UringPoller {}

@cfg(any(target_os = "linux", target_os = "android"))
implement Drop for UringPoller {
    func drop(&mut self) {
        let _ = unsafe { munmap(self.sqesPtr, self.sqesSize) }
        if !self.singleMmap {
            let _ = unsafe { munmap(self.cqRingPtr, self.cqRingSize) }
        }
        let _ = unsafe { munmap(self.sqRingPtr, self.sqRingSize) }
        if self.ringFd >= 0 {
            let _ = unsafe { close(self.ringFd) }
        }
    }
}

@cfg(any(target_os = "linux", target_os = "android"))
implement UringPoller {
    /// Probes `io_uring_setup`; returns `None` if unsupported or blocked by
    /// seccomp so the reactor falls back cleanly to `epoll`.
    func tryNew(wakeFd: c_int) -> Option<UringPoller> {
        var params: [uint8; 120] = [0; 120]
        let fd = unsafe { syscall(SYS_IO_URING_SETUP, URING_ENTRIES as int, params.asMutPtr()) }
        if fd < 0 {
            return Option.None
        }
        let ringFd = fd as c_int
        let sqEntries = u32Le(&params, 0) as uint
        let cqEntries = u32Le(&params, 4) as uint
        let features = u32Le(&params, 20)
        let singleMmap = (features & IORING_FEAT_SINGLE_MMAP) != 0

        let sqOffHead = u32Le(&params, 40) as uint
        let sqOffTail = u32Le(&params, 44) as uint
        let sqOffMask = u32Le(&params, 48) as uint
        let sqOffArray = u32Le(&params, 64) as uint

        let cqOffHead = u32Le(&params, 80) as uint
        let cqOffTail = u32Le(&params, 84) as uint
        let cqOffMask = u32Le(&params, 88) as uint
        let cqOffCqes = u32Le(&params, 100) as uint

        var sqRingSize = sqOffArray + sqEntries * 4
        let cqRingSize = cqOffCqes + cqEntries * CQE_SIZE
        if singleMmap && cqRingSize > sqRingSize {
            sqRingSize = cqRingSize
        }

        let mapFailed = (-1 as int) as uint as *mut uint8
        let sqRingPtr = unsafe { mmap(0 as *mut uint8, sqRingSize, PROT_RW, MAP_SHARED, ringFd, IORING_OFF_SQ_RING) }
        if (sqRingPtr as uint) == (mapFailed as uint) {
            let _ = unsafe { close(ringFd) }
            return Option.None
        }
        let cqRingPtr = if singleMmap {
            sqRingPtr
        } else {
            let p = unsafe { mmap(0 as *mut uint8, cqRingSize, PROT_RW, MAP_SHARED, ringFd, IORING_OFF_CQ_RING) }
            if (p as uint) == (mapFailed as uint) {
                let _ = unsafe { munmap(sqRingPtr, sqRingSize) }
                let _ = unsafe { close(ringFd) }
                return Option.None
            }
            p
        }
        let sqesSize = sqEntries * SQE_SIZE
        let sqesPtr = unsafe { mmap(0 as *mut uint8, sqesSize, PROT_RW, MAP_SHARED, ringFd, IORING_OFF_SQES) }
        if (sqesPtr as uint) == (mapFailed as uint) {
            if !singleMmap {
                let _ = unsafe { munmap(cqRingPtr, cqRingSize) }
            }
            let _ = unsafe { munmap(sqRingPtr, sqRingSize) }
            let _ = unsafe { close(ringFd) }
            return Option.None
        }

        let sqMask = readU32LePtr(unsafe { sqRingPtr.add(sqOffMask) as *const uint8 })
        let cqMask = readU32LePtr(unsafe { cqRingPtr.add(cqOffMask) as *const uint8 })

        let uring = UringPoller {
            ringFd,
            sqRingPtr,
            sqRingSize,
            cqRingPtr,
            cqRingSize,
            singleMmap,
            sqesPtr,
            sqesSize,
            sqHead: unsafe { sqRingPtr.add(sqOffHead) as *const uint32 },
            sqTail: unsafe { sqRingPtr.add(sqOffTail) as *mut uint32 },
            sqMask,
            sqArray: unsafe { sqRingPtr.add(sqOffArray) as *mut uint32 },
            cqHead: unsafe { cqRingPtr.add(cqOffHead) as *mut uint32 },
            cqTail: unsafe { cqRingPtr.add(cqOffTail) as *const uint32 },
            cqMask,
            cqes: unsafe { cqRingPtr.add(cqOffCqes) as *const uint8 },
            sqLock: SyncMutex.new(()),
            pendingSubmit: AtomicUint.new(0),
            armLock: SyncMutex.new(()),
        }

        if wakeFd >= 0 {
            let _ = uring.submitPollAdd(wakeFd, WAKE_TOKEN, EPOLLIN)
        }
        Option.Some(uring)
    }

    func pushSqe(&self, opcode: uint8, fd: c_int, addr: uint64, len: uint32, pollEvents: uint32, userData: uint64) -> c_int {
        let _g = self.sqLock.lock()
        var head = unsafe { atomicLoadAcquire(self.sqHead) }
        var tail = unsafe { *self.sqTail }
        // If SQ ring is full, flush pending SQEs to the kernel first.
        if tail.wrappingSub(head) > self.sqMask {
            let toSubmit = self.pendingSubmit.swap(0, Ordering.AcqRel) as uint32
            if toSubmit > 0 {
                let _ = unsafe { syscall(SYS_IO_URING_ENTER, self.ringFd as int, toSubmit as int, 0 as int, 0 as int, 0 as int, 0 as int) }
            }
            head = unsafe { atomicLoadAcquire(self.sqHead) }
            if tail.wrappingSub(head) > self.sqMask {
                return -1
            }
        }
        let idx = (tail & self.sqMask) as uint
        let sqe = unsafe { self.sqesPtr.add(idx * SQE_SIZE) }
        var k: uint = 0
        while k < SQE_SIZE {
            unsafe { sqe.add(k).write(0) }
            k += 1
        }
        unsafe { sqe.write(opcode) }
        writeU32Le(unsafe { sqe.add(4) }, fd as uint32)
        writeU64LePtr(unsafe { sqe.add(16) }, addr)
        writeU32Le(unsafe { sqe.add(24) }, len)
        writeU32Le(unsafe { sqe.add(28) }, pollEvents)
        writeU64LePtr(unsafe { sqe.add(32) }, userData)

        unsafe {
            self.sqArray.add(idx).write(idx as uint32)
            atomicStoreRelease(self.sqTail, tail.wrappingAdd(1))
        }
        let _ = self.pendingSubmit.fetchAdd(1, Ordering.Release)
        0
    }

    /// Arms a multishot poll (`IORING_OP_POLL_ADD | IORING_POLL_ADD_MULTI`)
    /// for `fd` with user token `token`.
    func submitPollAdd(&self, fd: c_int, token: uint64, events: uint32) -> c_int {
        self.pushSqe(IORING_OP_POLL_ADD, fd, 0, IORING_POLL_ADD_MULTI, events, token)
    }

    /// Cancels an armed multishot poll by `token`. This is
    /// `IORING_OP_ASYNC_CANCEL`, not `IORING_OP_POLL_REMOVE`: a poll that's
    /// completing as the removal arrives (always, for a writable pipe whose
    /// poll was armed in the same batch) makes `POLL_REMOVE` fail with
    /// `EALREADY` and stay armed, while a cancel marks it and the kernel
    /// ends it once that completion is done.
    ///
    /// The caller has marked the descriptor closed: under `armLock`, a
    /// re-arm in `waitAndDispatch` either saw that and stays away, or is
    /// already in the ring ahead of this removal. Otherwise the kernel could
    /// take the removal first and arm the new poll after it, and that poll
    /// would keep the file open after `close`: a pipe's reader would never
    /// see end of file.
    func submitPollRemove(&self, token: uint64) {
        let _arm = self.armLock.lock()
        let _ = self.pushSqe(IORING_OP_ASYNC_CANCEL, -1, token, 0, 0, 0)
        // Submit now: the caller closes the descriptor next.
        let toSubmit = self.pendingSubmit.swap(0, Ordering.AcqRel) as uint32
        if toSubmit > 0 {
            let _ = unsafe { syscall(SYS_IO_URING_ENTER, self.ringFd as int, toSubmit as int, 0 as int, 0 as int, 0 as int, 0 as int) }
        }
    }

    /// Submits any queued SQEs and reaps ready CQEs in a single `io_uring_enter`
    /// syscall, dispatching ready tokens directly into `IoEntry.setReady`.
    func waitAndDispatch(&self, wakeFd: c_int, block: bool) -> uint {
        let toSubmit = self.pendingSubmit.swap(0, Ordering.AcqRel) as uint32
        let minComplete: uint32 = if block { 1 } else { 0 }
        let flags: uint32 = if block { IORING_ENTER_GETEVENTS } else { 0 }
        if toSubmit > 0 || block {
            let rc = unsafe {
                syscall(
                    SYS_IO_URING_ENTER,
                    self.ringFd as int,
                    toSubmit as int,
                    minComplete as int,
                    flags as int,
                    0 as int,
                    0 as int,
                )
            }
            if rc < 0 {
                return 0
            }
        }

        var head = unsafe { *self.cqHead }
        let tail = unsafe { atomicLoadAcquire(self.cqTail) }
        var dispatched: uint = 0
        while head != tail {
            let idx = (head & self.cqMask) as uint
            let cqe = unsafe { self.cqes.add(idx * CQE_SIZE) }
            let token = readU64LePtr(cqe)
            let res = readU32LePtr(unsafe { cqe.add(8) }) as int32
            let cqeFlags = readU32LePtr(unsafe { cqe.add(12) })
            head = head.wrappingAdd(1)

            if token == WAKE_TOKEN {
                drainWake(wakeFd)
                if (cqeFlags & IORING_CQE_F_MORE) == 0 && wakeFd >= 0 {
                    let _ = self.submitPollAdd(wakeFd, WAKE_TOKEN, EPOLLIN)
                }
            } else if token != 0 && res > 0 {
                let revents = res as uint32
                var bits: uint = 0
                if (revents & (EPOLLIN | EPOLLRDHUP | EPOLLHUP | EPOLLERR)) != 0 {
                    bits = bits | READABLE
                }
                if (revents & (EPOLLOUT | EPOLLHUP | EPOLLERR)) != 0 {
                    bits = bits | WRITABLE
                }
                if bits != 0 {
                    let entry = unsafe { &*(token as uint as *const IoEntry) }
                    entry.setReady(bits)
                    dispatched += 1
                    // The poll ended (kernels < 5.13 treat POLL_ADD_MULTI as
                    // one-shot; newer ones end it when the completion queue
                    // overflows): re-arm it if the descriptor is still open.
                    if (cqeFlags & IORING_CQE_F_MORE) == 0 {
                        let _arm = self.armLock.lock()
                        if entry.closed.load(Ordering.Acquire) == 0 {
                            let _ = self.submitPollAdd(entry.fd, token, EPOLLIN | EPOLLOUT | EPOLLRDHUP)
                        }
                    }
                }
            }
        }
        unsafe { atomicStoreRelease(self.cqHead, head) }
        dispatched
    }
}
