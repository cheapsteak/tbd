import Darwin
import Foundation

/// Resource-coalition reads. A coalition is the group the kernel accounts a
/// process tree under; a process launched outside the app's coalition survives
/// the app quitting.
public enum ProcessCoalition {
    /// `PROC_PIDCOALITIONINFO` is missing from the public SDK. Flavor 20 and its
    /// layout come from xnu's `sys/proc_info.h`:
    /// `struct proc_pidcoalitioninfo { uint64_t coalition_id[COALITION_NUM_TYPES = 2]; uint64_t reserved1..3; }`,
    /// five `UInt64`s, 40 bytes. Index 0 is `COALITION_TYPE_RESOURCE`.
    private static let pidCoalitionInfoFlavor: Int32 = 20
    private static let coalitionInfoSize = 5 * MemoryLayout<UInt64>.size

    /// The resource coalition `pid` belongs to, or nil when the read fails or
    /// returns anything but the expected 40 bytes.
    public static func resourceCoalitionID(of pid: pid_t) -> UInt64? {
        coalitionRead(of: pid).coalition
    }

    /// The coalition read, and the `errno` of one that failed: 0 when the call
    /// returned a short answer, or failed without setting one.
    private static func coalitionRead(of pid: pid_t) -> (coalition: UInt64?, errno: Int32) {
        guard pid > 0 else { return (nil, EINVAL) }
        var buffer = [UInt64](repeating: 0, count: 5)
        errno = 0
        let written = buffer.withUnsafeMutableBytes { raw in
            proc_pidinfo(pid, pidCoalitionInfoFlavor, 0, raw.baseAddress, Int32(coalitionInfoSize))
        }
        let code = errno
        guard Int(written) == coalitionInfoSize else { return (nil, written <= 0 ? code : 0) }
        return (buffer[0], 0)
    }

    /// What the kernel says about one listed pid.
    enum MemberRead: Equatable {
        /// The pid's resource coalition.
        case coalition(UInt64)
        /// No answer the scan can use: the coalition read failed with
        /// anything but `ESRCH`, as for a running process the kernel will not
        /// describe, or the process has exited and the kernel will not say
        /// when, as for another user's zombie.
        case refused
        /// No running process has the pid (`ESRCH`). `exitTime` is the
        /// `mach_absolute_time` of its exit while it remains a zombie; nil once
        /// it has been reaped, or when the kernel recorded no exit.
        case exited(exitTime: UInt64?)
    }

    /// The coalition read and, for a pid no running process has, when it
    /// exited. The coalition read fails with `ESRCH` for a zombie exactly as
    /// for a process that is gone, while `proc_pid_rusage` still answers for a
    /// zombie and carries its exit time.
    static func memberRead(of pid: pid_t) -> MemberRead {
        let read = coalitionRead(of: pid)
        if let coalition = read.coalition { return .coalition(coalition) }
        return memberRead(coalitionErrno: read.errno) {
            var usage = rusage_info_v2()
            errno = 0
            let status = withUnsafeMutablePointer(to: &usage) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V2, $0)
                }
            }
            let code = errno
            return (status: status, errno: code, exitTime: usage.ri_proc_exit_abstime)
        }
    }

    /// The `MemberRead` for a coalition read that failed with
    /// `coalitionErrno`. `usage` reads `proc_pid_rusage` for the pid and
    /// returns its status, the `errno` it set and the exit time it carried;
    /// it is called only after `ESRCH`, the one failure that says no running
    /// process has the pid.
    ///
    /// A read either call refuses is `.refused`, which a scan skips. Were a
    /// refused `proc_pid_rusage` read `.exited(exitTime: nil)` instead, one
    /// zombie of another user's would leave every scan without an answer.
    static func memberRead(
        coalitionErrno: Int32, usage: () -> (status: Int32, errno: Int32, exitTime: UInt64)
    ) -> MemberRead {
        guard coalitionErrno == ESRCH else { return .refused }
        let read = usage()
        if read.status == 0 {
            return .exited(exitTime: read.exitTime == 0 ? nil : read.exitTime)
        }
        return read.errno == ESRCH ? .exited(exitTime: nil) : .refused
    }

    /// How many buffers `allProcessIDs` fills, each twice the last, before it
    /// gives up on a listing that fills every one.
    static let listingAttempts = 4

    /// Every pid the kernel lists, or nil when the listing fails or cannot be
    /// shown to be complete.
    public static func allProcessIDs() -> [pid_t]? {
        allProcessIDs { buffer, bytes in proc_listallpids(buffer, bytes) }
    }

    /// `allProcessIDs` over `list`, which behaves as `proc_listallpids` does:
    /// given no buffer it returns how many pids to make room for, and given a
    /// buffer of `bytes` bytes it fills it and returns how many pids it wrote,
    /// stopping when the buffer is full.
    ///
    /// So a listing that fills its buffer exactly may have been cut short:
    /// processes can start between the sizing call and the filling one, and a
    /// pid the kernel never wrote is one nobody can tell is missing. Such a
    /// listing is taken again into a buffer twice the size, and after
    /// `listingAttempts` full buffers the answer is nil, never a list that may
    /// leave a live process out.
    static func allProcessIDs(list: (UnsafeMutableRawPointer?, Int32) -> Int32) -> [pid_t]? {
        // libproc's wrapper takes a buffer size in bytes but returns a count of pids.
        let counted = list(nil, 0)
        guard counted > 0 else { return nil }
        // Headroom: processes may start between the sizing and filling calls.
        var capacity = Int(counted) + 64
        for _ in 0..<listingAttempts {
            var pids = [pid_t](repeating: 0, count: capacity)
            let filled = pids.withUnsafeMutableBytes { raw in
                list(raw.baseAddress, Int32(capacity * MemoryLayout<pid_t>.size))
            }
            guard filled > 0 else { return nil }
            if Int(filled) < capacity {
                return pids.prefix(Int(filled)).filter { $0 > 0 }
            }
            capacity *= 2
        }
        return nil
    }

    /// Scans `pid`'s resource coalition for the other processes in it.
    ///
    /// The pid list and each pid's coalition are separate reads, so a process
    /// can start a child after the list is taken and exit before its own read.
    /// The child is not in the list and the parent's read fails, so a scan
    /// that skipped the parent would miss the child. A scan that loses a
    /// listed process this way is no answer: `.lostProcess`.
    ///
    /// Only a process running when the listing began can have started a
    /// child the listing misses. So a zombie whose exit came before the
    /// listing is skipped, and so is a process whose read is refused. Either
    /// can last for hours, and a scan that waited on them would never answer.
    public static func otherMembers(ofCoalitionOf pid: pid_t) -> CoalitionScan {
        otherMembers(ofCoalitionOf: pid, now: { mach_absolute_time() }, listing: { allProcessIDs() },
                     read: memberRead(of:))
    }

    /// `otherMembers` over its reads: `now` is `mach_absolute_time`, `listing`
    /// is `allProcessIDs`, and `read` is `memberRead`. The time is taken before
    /// the listing, so a process that exits while the listing is taken counts
    /// as lost rather than as gone before it.
    static func otherMembers(
        ofCoalitionOf pid: pid_t, now: () -> UInt64, listing: () -> [pid_t]?, read: (pid_t) -> MemberRead
    ) -> CoalitionScan {
        guard case .coalition(let own) = read(pid) else { return .failed }
        let listingBegan = now()
        guard let all = listing() else { return .failed }
        var members: [pid_t] = []
        for other in all where other != pid {
            switch read(other) {
            case .coalition(let coalition):
                if coalition == own { members.append(other) }
            case .refused:
                continue
            case .exited(let exitTime):
                if let exitTime, exitTime < listingBegan { continue }
                return .lostProcess(other)
            }
        }
        return .members(members)
    }
}

/// How a scan of one process's resource coalition ended.
public enum CoalitionScan: Equatable, Sendable {
    /// The other processes in the coalition: every listed pid whose read
    /// found it there. A pid whose read was refused is not among them.
    case members([pid_t])
    /// No answer: this listed pid exited after the listing began, so a
    /// process it started in the meantime may be in the coalition and
    /// missing from the listing.
    case lostProcess(pid_t)
    /// No answer: the scanning process's own coalition could not be read, or
    /// the listing failed or could not be shown complete.
    case failed
}
