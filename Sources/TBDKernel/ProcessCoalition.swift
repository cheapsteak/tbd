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
        guard pid > 0 else { return nil }
        var buffer = [UInt64](repeating: 0, count: 5)
        let written = buffer.withUnsafeMutableBytes { raw in
            proc_pidinfo(pid, pidCoalitionInfoFlavor, 0, raw.baseAddress, Int32(coalitionInfoSize))
        }
        guard Int(written) == coalitionInfoSize else { return nil }
        return buffer[0]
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

    /// Pids other than `pid` in `pid`'s resource coalition; nil when `pid`'s own
    /// read fails, or the listing fails or cannot be shown complete. A member
    /// whose own read fails is skipped.
    public static func otherMembers(ofCoalitionOf pid: pid_t) -> [pid_t]? {
        guard let own = resourceCoalitionID(of: pid), let all = allProcessIDs() else { return nil }
        return all.filter { $0 != pid && resourceCoalitionID(of: $0) == own }
    }
}
