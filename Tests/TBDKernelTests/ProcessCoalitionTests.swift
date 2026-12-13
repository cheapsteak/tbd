import Darwin
import Foundation
import Testing
@testable import TBDKernel

@Suite("Process coalition")
struct ProcessCoalitionTests {
    @Test func ownProcessHasAResourceCoalition() {
        let id = ProcessCoalition.resourceCoalitionID(of: getpid())
        #expect(id != nil)
        #expect(id != 0)
    }

    @Test func listingContainsOwnProcess() {
        #expect(ProcessCoalition.allProcessIDs()?.contains(getpid()) == true)
    }

    @Test func listingContainsLaunchd() {
        #expect(ProcessCoalition.allProcessIDs()?.contains(1) == true)
    }

    /// A process table that grew past the first buffer between the sizing call
    /// and the filling one: the full buffers are taken again, larger, until
    /// one comes back with room to spare.
    @Test func aListingThatFillsItsBufferIsTakenAgainLarger() {
        let table = FixedProcessTable(sizedAs: 10, population: 200)
        let pids = ProcessCoalition.allProcessIDs(list: table.list)
        #expect(pids == Array(1...200))
        // 74 and 148 come back full; 296 holds all 200.
        #expect(table.fillCapacities == [74, 148, 296])
    }

    @Test func aListingThatFillsEveryBufferIsNoAnswer() {
        let table = FixedProcessTable(sizedAs: 10, population: 100_000)
        let pids = ProcessCoalition.allProcessIDs(list: table.list)
        #expect(pids == nil)
        #expect(table.fillCapacities.count == ProcessCoalition.listingAttempts)
    }

    @Test func aListingWithRoomToSpareIsTakenOnce() {
        let table = FixedProcessTable(sizedAs: 50, population: 50)
        let pids = ProcessCoalition.allProcessIDs(list: table.list)
        #expect(pids == Array(1...50))
        #expect(table.fillCapacities == [114])
    }

    @Test func aListingThatFailsIsNoAnswer() {
        let noSize = ProcessCoalition.allProcessIDs { _, _ in 0 }
        #expect(noSize == nil)
        let noFill = ProcessCoalition.allProcessIDs { buffer, _ in buffer == nil ? 10 : -1 }
        #expect(noFill == nil)
    }

    @Test func anImpossiblePidReadsNil() {
        #expect(ProcessCoalition.resourceCoalitionID(of: -1) == nil)
    }

    // MARK: - Scanning a coalition

    /// A listed process that exited after the listing began may have started
    /// a child the listing missed, so the scan gives no answer, whether the
    /// process is still a zombie or has been reaped. An exit in the same tick
    /// as the listing's start counts as after it.
    @Test func aProcessThatExitsAfterTheListingBeganLeavesTheScanWithoutAnAnswer() {
        for exitTime in [ScriptedScan.listingBegan + 5, ScriptedScan.listingBegan, nil] {
            let scan = ScriptedScan(pids: [1, ScriptedScan.serve, 601, 602],
                                    reads: [601: .exited(exitTime: exitTime), 602: .coalition(ScriptedScan.coalition)])
            #expect(scan.run() == .lostProcess(601), "exit time \(String(describing: exitTime))")
        }
    }

    /// A process whose read is refused is not proof of anything, and a scan
    /// that waited on it would never answer: the scan skips it and returns the
    /// members it could read.
    @Test func aRefusedReadIsSkipped() {
        let scan = ScriptedScan(pids: [1, ScriptedScan.serve, 601, 602],
                                reads: [601: .refused, 602: .coalition(ScriptedScan.coalition)])
        #expect(scan.run() == .members([602]))
    }

    /// A zombie whose exit came before the listing began started nothing the
    /// listing could miss, however long it lingers.
    @Test func aZombieThatExitedBeforeTheListingIsSkipped() {
        let scan = ScriptedScan(pids: [1, ScriptedScan.serve, 601, 602],
                                reads: [601: .exited(exitTime: ScriptedScan.listingBegan - 1),
                                        602: .coalition(ScriptedScan.coalition)])
        #expect(scan.run() == .members([602]))
    }

    @Test func aScanCountsOnlyTheOtherProcessesInItsOwnCoalition() {
        let scan = ScriptedScan(pids: [1, ScriptedScan.serve, 601, 602, 603],
                                reads: [601: .coalition(ScriptedScan.coalition), 602: .coalition(9),
                                        603: .coalition(ScriptedScan.coalition)])
        #expect(scan.run() == .members([601, 603]))
        #expect(ScriptedScan(pids: [1, ScriptedScan.serve], reads: [:]).run() == .members([]))
    }

    @Test func aScanWithoutItsOwnCoalitionOrAListingIsNoAnswer() {
        let unreadable = ProcessCoalition.otherMembers(
            ofCoalitionOf: ScriptedScan.serve, now: { ScriptedScan.listingBegan }, listing: { [1, ScriptedScan.serve] },
            read: { _ in .refused })
        #expect(unreadable == .failed)
        let unlisted = ProcessCoalition.otherMembers(
            ofCoalitionOf: ScriptedScan.serve, now: { ScriptedScan.listingBegan }, listing: { nil },
            read: { _ in .coalition(ScriptedScan.coalition) })
        #expect(unlisted == .failed)
    }

    /// The time is taken before the listing, so a process that exits while
    /// the listing call runs is lost, not counted as gone before it.
    @Test func theScanTakesItsTimeBeforeTheListing() {
        var clock: UInt64 = 1_000
        let scan = ProcessCoalition.otherMembers(
            ofCoalitionOf: ScriptedScan.serve, now: { clock },
            listing: {
                clock = 2_000
                return [1, ScriptedScan.serve, 601]
            },
            read: { pid in
                switch pid {
                case ScriptedScan.serve: return .coalition(ScriptedScan.coalition)
                case 601: return .exited(exitTime: 1_500)
                default: return .coalition(1)
                }
            })
        #expect(scan == .lostProcess(601))
    }

    /// A zombie reads as exited at its exit time. An exit time of 0 is none.
    @Test func aZombieNotYetReapedReadsAsExitedAtItsExitTime() {
        let zombie = ProcessCoalition.memberRead(coalitionErrno: ESRCH) { (status: 0, errno: 0, exitTime: 1_234) }
        #expect(zombie == .exited(exitTime: 1_234))
        let unrecorded = ProcessCoalition.memberRead(coalitionErrno: ESRCH) { (status: 0, errno: 0, exitTime: 0) }
        #expect(unrecorded == .exited(exitTime: nil))
    }

    @Test func aReapedProcessReadsAsExitedWithoutATime() {
        let reaped = ProcessCoalition.memberRead(coalitionErrno: ESRCH) { (status: -1, errno: ESRCH, exitTime: 0) }
        #expect(reaped == .exited(exitTime: nil))
    }

    /// A coalition read refused for a running process is refused, and
    /// `proc_pid_rusage` is not asked.
    @Test func aRefusedCoalitionReadIsRefused() {
        var asked = false
        let refused = ProcessCoalition.memberRead(coalitionErrno: EPERM) {
            asked = true
            return (status: 0, errno: 0, exitTime: 1_234)
        }
        #expect(refused == .refused)
        #expect(!asked)
    }

    /// A zombie whose exit time the kernel withholds, as it does for another
    /// user's, is refused, not exited without a time: a scan skips it, so a
    /// root zombie that lingers cannot hold `--serve` forever.
    @Test func aRefusedExitTimeIsRefused() {
        let withheld = ProcessCoalition.memberRead(coalitionErrno: ESRCH) { (status: -1, errno: EPERM, exitTime: 0) }
        #expect(withheld == .refused)
    }

    /// The kernel facts the scan rests on: the coalition read fails alike for
    /// a zombie and for a reaped process, and only the zombie still answers
    /// when it exited.
    @Test func aZombieReadsAsExitedAtItsExitTimeAndAReapedProcessWithoutOne() throws {
        let own = try #require(ProcessCoalition.resourceCoalitionID(of: getpid()))
        #expect(ProcessCoalition.memberRead(of: getpid()) == .coalition(own))

        let spawned = mach_absolute_time()
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/usr/bin/true"), nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, "/usr/bin/true", nil, nil, argv, environ)
        try #require(status == 0, "posix_spawn /usr/bin/true failed: \(String(cString: strerror(status)))")
        var reaped = false
        defer {
            if !reaped {
                var waitStatus: Int32 = 0
                while waitpid(pid, &waitStatus, 0) == -1 && errno == EINTR {}
            }
        }

        // Wait for the exit and leave the child a zombie.
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
        guard case .exited(let exitTime?) = ProcessCoalition.memberRead(of: pid) else {
            Issue.record("a zombie read as \(ProcessCoalition.memberRead(of: pid)), not as exited with a time")
            return
        }
        #expect(exitTime >= spawned)
        #expect(exitTime <= mach_absolute_time())

        var waitStatus: Int32 = 0
        while waitpid(pid, &waitStatus, 0) == -1 && errno == EINTR {}
        reaped = true
        #expect(ProcessCoalition.memberRead(of: pid) == .exited(exitTime: nil))
    }

    @Test func aRealScanOfThisProcessAnswersOrLosesAProcess() {
        #expect(ProcessCoalition.otherMembers(ofCoalitionOf: getpid()) != .failed)
    }

    @Test func responsibleProcessIsReadableForSelfWhenTheSymbolExists() {
        if ResponsibleProcess.isReadable {
            #expect((ResponsibleProcess.pid(responsibleFor: getpid()) ?? 0) > 0)
        }
        #expect(ResponsibleProcess.pid(responsibleFor: -1) == nil)
    }
}

/// One scan of a scripted process table: `serve` is in coalition
/// `coalition`, the listing holds `pids` and began at `listingBegan`, and each
/// listed pid reads as `reads` says, or as launchd's coalition, 1, when it
/// says nothing.
private struct ScriptedScan {
    static let serve: pid_t = 500
    static let coalition: UInt64 = 7
    static let listingBegan: UInt64 = 1_000

    let pids: [pid_t]
    let reads: [pid_t: ProcessCoalition.MemberRead]

    func run() -> CoalitionScan {
        ProcessCoalition.otherMembers(
            ofCoalitionOf: Self.serve, now: { Self.listingBegan }, listing: { pids },
            read: { pid in pid == Self.serve ? .coalition(Self.coalition) : reads[pid] ?? .coalition(1) })
    }
}

/// A process table of `population` pids, 1 through `population`, that stays
/// fixed for the whole listing, as `proc_listallpids` sees one: the sizing
/// call answers `sizedAs`, and each fill writes as many pids as fit and
/// returns how many it wrote.
private final class FixedProcessTable: @unchecked Sendable {
    private let sizedAs: Int32
    private let population: Int
    /// The capacity, in pids, of each buffer the listing asked to fill.
    private(set) var fillCapacities: [Int] = []

    init(sizedAs: Int32, population: Int) {
        self.sizedAs = sizedAs
        self.population = population
    }

    func list(_ buffer: UnsafeMutableRawPointer?, _ bytes: Int32) -> Int32 {
        guard let buffer else { return sizedAs }
        let capacity = Int(bytes) / MemoryLayout<pid_t>.size
        fillCapacities.append(capacity)
        let written = min(capacity, population)
        let pids = buffer.bindMemory(to: pid_t.self, capacity: capacity)
        for index in 0..<written {
            pids[index] = pid_t(index + 1)
        }
        return Int32(written)
    }
}
