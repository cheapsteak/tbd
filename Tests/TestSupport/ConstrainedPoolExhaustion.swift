import Darwin
import Foundation

/// Holds libdispatch's constrained (non-overcommit) worker pool full for as
/// long as it lives: one block per worker slot, each parked in a `read` on a
/// pipe nobody writes to, plus a margin so the pool stays full while the
/// kernel is still spinning workers up. `release()` closes the write ends,
/// every read returns 0, and the workers go back to the pool.
///
/// The cap is `kern.wq_max_constrained_threads` (five per core: 90 on an
/// 18-core box, 15 on a 3-core CI runner), read from the kernel so the
/// fixture exhausts *this* box's pool rather than a remembered number. Every
/// `DispatchQueue.global()` block, every private concurrent queue and every
/// `DispatchIO` channel's I/O draws from that pool, which is what makes it a
/// process-wide hazard: while it is full, nothing dispatched to any of those
/// starts, at any QoS.
///
/// Hold it for milliseconds on the healthy path — the work it brackets —
/// because for that window it also starves any sibling test's global-queue
/// work in this process.
///
/// `parked` counts the blocks that have actually reached their `read`. The
/// kernel spins workers up one at a time over several milliseconds, so a
/// caller that acts the instant this returns races the fill and proves
/// nothing — a reaper test passed in 3 ms against the very queue it was
/// written to fail on. Give `parked` a moment to reach `cap` first: from then
/// on the margin's blocks are queued with no worker to run them, which is
/// what "full" means.
///
/// `parked` can legitimately stop short of `cap`, and that is the pool being
/// full *by somebody else*: in the fast pass, three whole-pass runs on a
/// 14-core box each saw only 64–67 of this kernel's 70 slots go to these
/// blockers, because sibling suites' subprocess reads already held the rest.
/// So keep the wait short and do not treat its expiry as a failure; a long
/// wait would hold every sibling's global-queue work hostage for its whole
/// duration.
///
/// The pipes are close-on-exec. A child forked while one was inheritable
/// would hold its write end, and `release()` could not end that read until
/// the child exited.
public final class ConstrainedPoolExhaustion: @unchecked Sendable {
    private let lock = NSLock()
    private var writeEnds: [Int32] = []
    private var parkedCount = 0
    /// `kern.wq_max_constrained_threads` as this kernel reports it.
    public let cap: Int
    public let workers: Int

    public var parked: Int { lock.lock(); defer { lock.unlock() }; return parkedCount }

    public init() {
        var value: Int32 = 64
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.wq_max_constrained_threads", &value, &size, nil, 0) != 0 { value = 64 }
        cap = Int(value)
        workers = cap + 16
        for _ in 0..<workers {
            var fds: [Int32] = [-1, -1]
            guard pipe(&fds) == 0 else { break }
            for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
            let readEnd = fds[0]
            writeEnds.append(fds[1])
            DispatchQueue.global().async { [self] in
                lock.lock(); parkedCount += 1; lock.unlock()
                var byte: UInt8 = 0
                _ = read(readEnd, &byte, 1)
                close(readEnd)
            }
        }
    }

    public func release() {
        lock.lock()
        let ends = writeEnds
        writeEnds.removeAll()
        lock.unlock()
        for fd in ends { close(fd) }
    }

    deinit { release() }
}
