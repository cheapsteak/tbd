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

    /// Every pid the kernel lists, or nil when the listing fails.
    public static func allProcessIDs() -> [pid_t]? {
        let sizeNeeded = proc_listallpids(nil, 0)
        guard sizeNeeded > 0 else { return nil }
        // Headroom: processes may start between the sizing and filling calls.
        var pids = [pid_t](repeating: 0, count: Int(sizeNeeded) / MemoryLayout<pid_t>.size + 64)
        let bytes = pids.withUnsafeMutableBytes { raw in
            proc_listallpids(raw.baseAddress, Int32(raw.count))
        }
        guard bytes > 0 else { return nil }
        let count = min(Int(bytes) / MemoryLayout<pid_t>.size, pids.count)
        return pids.prefix(count).filter { $0 > 0 }
    }

    /// Pids other than `pid` in `pid`'s resource coalition; nil when `pid`'s own
    /// read or the listing fails. A member whose own read fails is skipped.
    public static func otherMembers(ofCoalitionOf pid: pid_t) -> [pid_t]? {
        guard let own = resourceCoalitionID(of: pid), let all = allProcessIDs() else { return nil }
        return all.filter { $0 != pid && resourceCoalitionID(of: $0) == own }
    }
}
