import Darwin
import Dispatch
import Foundation
import TestSupport
import Testing
@testable import TBDDaemonLib

/// The single-instance gate as a compare-and-set: the stale-file cleanup, the
/// read, the decision and the claim's write all run under an exclusive `flock`
/// on `<pid file>.lock`, so two daemons reach the pid file one at a time.
///
/// Tier 2: a real filesystem and real threads, no clock. Every pass runs on a
/// `Thread` of its own, because a blocking `flock` must not sit on the
/// cooperative pool, and the test awaits it through a bounded poll. No real
/// process is signalled or even looked up: 1000, 2001 and 2002 are only values
/// the injected liveness check answers for.
@Suite("PID file gate", .fastPassBounded)
struct PIDFileGateTests {
    /// The daemon both successors in the race were sent to replace.
    private static let predecessor: pid_t = 1000
    private static let isLiveDaemon: @Sendable (pid_t) -> Bool = { [1000, 2001, 2002].contains($0) }

    // MARK: - Fixture

    private func makeScratchDir() throws -> String {
        let dir = fencedScratchRoot(prefix: "tbdpfg")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func fileStat(_ path: String) throws -> stat {
        var info = stat()
        try #require(lstat(path, &info) == 0, "lstat \(path) failed: errno \(errno)")
        return info
    }

    /// What one gate's pass came to, filled in by the thread that ran it.
    private final class GateRun: @unchecked Sendable {
        private let lock = NSLock()
        private var outcome: Result<HandoverDecision, any Error>?

        var result: Result<HandoverDecision, any Error>? {
            lock.lock(); defer { lock.unlock() }
            return outcome
        }

        func finish(_ result: Result<HandoverDecision, any Error>) {
            lock.lock(); defer { lock.unlock() }
            outcome = result
        }
    }

    /// Starts every gate's pass at once, each on a thread of its own, and
    /// waits, bounded, for all of them to return.
    private func passOnThreads(
        _ gates: [PIDFileGate], handoverEnv: String?
    ) async throws -> [HandoverDecision] {
        let runs = gates.map { gate -> GateRun in
            let run = GateRun()
            Thread { run.finish(Result { try gate.pass(handoverEnv: handoverEnv) }) }.start()
            return run
        }
        let returned = try await waitFor(
            "every gate's pass to return",
            observed: { "\(runs.filter { $0.result != nil }.count) of \(runs.count) returned" }
        ) {
            runs.allSatisfy { $0.result != nil }
        }
        try #require(returned)
        var decisions: [HandoverDecision] = []
        for run in runs {
            let result = try #require(run.result)
            decisions.append(try result.get())
        }
        return decisions
    }

    private func passOnThread(_ gate: PIDFileGate, handoverEnv: String?) async throws -> HandoverDecision {
        let decisions = try await passOnThreads([gate], handoverEnv: handoverEnv)
        return try #require(decisions.first)
    }

    // MARK: - The race

    /// A late helper-started daemon and the launcher's direct fallback both
    /// carry `TBD_HANDOVER_FROM_PID` naming the same predecessor. Each gate
    /// holds still after its decision until the other has decided too, or
    /// 500 ms pass. Unlocked, both read the predecessor's pid inside that
    /// window and both take over. Locked, the second cannot decide until the
    /// first has written its claim and released, so the first's wait runs out,
    /// and the second reads the winner's pid: a live daemon that is not its
    /// predecessor.
    @Test func twoSuccessorsForOnePredecessorLeaveOneTakingOver() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let pidFile = PIDFile(path: dir + "/tbdd.pid")
        try pidFile.write(pid: Self.predecessor)

        let ownPIDs: [pid_t] = [2001, 2002]
        let arrived = [DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)]
        let gates = ownPIDs.indices.map { index in
            PIDFileGate(
                pidFile: pidFile,
                lockPath: dir + "/tbdd.pid.lock",
                ownPID: ownPIDs[index],
                isLiveDaemon: Self.isLiveDaemon,
                afterDecision: { _ in
                    arrived[index].signal()
                    _ = arrived[1 - index].wait(timeout: .now() + .milliseconds(500))
                })
        }

        let decisions = try await passOnThreads(gates, handoverEnv: "\(Self.predecessor)")

        let takingOver = decisions.indices.filter { decisions[$0] == .takeOver(predecessor: Self.predecessor) }
        #expect(takingOver.count == 1, "expected exactly one gate to take over, got \(decisions)")
        let winner = try #require(takingOver.first)
        #expect(decisions[1 - winner] == .refuse(existing: ownPIDs[winner]))
        #expect(pidFile.read() == ownPIDs[winner])
    }

    // MARK: - Writes

    @Test func theGateWritesTheClaimForAnOrdinaryStart() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let pidFile = PIDFile(path: dir + "/tbdd.pid")
        let gate = PIDFileGate(pidFile: pidFile, ownPID: 2001, isLiveDaemon: Self.isLiveDaemon)

        #expect(try await passOnThread(gate, handoverEnv: nil) == .normal)
        #expect(pidFile.read() == 2001)
    }

    @Test func aRefusedGateWritesNothing() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let pidPath = dir + "/tbdd.pid"
        let pidFile = PIDFile(path: pidPath)
        try pidFile.write(pid: 2001)
        // The claim is an atomic whole-file replace, so any write, even of the
        // same pid, would leave a new inode behind.
        let before = try fileStat(pidPath)
        let gate = PIDFileGate(pidFile: pidFile, ownPID: 2002, isLiveDaemon: Self.isLiveDaemon)

        #expect(try await passOnThread(gate, handoverEnv: nil) == .refuse(existing: 2001))
        #expect(pidFile.read() == 2001)
        #expect(try fileStat(pidPath).st_ino == before.st_ino, "the refused gate rewrote the pid file")
    }

    // MARK: - The lock file

    @Test func theLockFileIsPrivateAndStays() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let pidFile = PIDFile(path: dir + "/tbdd.pid")
        let lockPath = dir + "/tbdd.pid" + PIDFileGate.lockFileSuffix

        let first = PIDFileGate(pidFile: pidFile, ownPID: 2001, isLiveDaemon: Self.isLiveDaemon)
        #expect(try await passOnThread(first, handoverEnv: nil) == .normal)
        let afterFirst = try fileStat(lockPath)
        #expect(afterFirst.st_mode & 0o777 == 0o600)

        // The first pass released the lock, or this one would never return.
        let second = PIDFileGate(pidFile: pidFile, ownPID: 2002, isLiveDaemon: Self.isLiveDaemon)
        #expect(try await passOnThread(second, handoverEnv: nil) == .refuse(existing: 2001))
        let afterSecond = try fileStat(lockPath)
        #expect(afterSecond.st_ino == afterFirst.st_ino, "the lock file was removed and recreated")
        #expect(afterSecond.st_mode & 0o777 == 0o600)
    }

    /// `open(2)`'s mode applies only to a file it creates, so a lock file that
    /// already exists with a looser mode keeps it unless the gate sets it.
    @Test func aLooseLockFileIsMadePrivate() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let pidFile = PIDFile(path: dir + "/tbdd.pid")
        let lockPath = dir + "/tbdd.pid" + PIDFileGate.lockFileSuffix
        try #require(FileManager.default.createFile(
            atPath: lockPath, contents: nil, attributes: [.posixPermissions: 0o644]))
        try #require(try fileStat(lockPath).st_mode & 0o777 == 0o644)

        let gate = PIDFileGate(pidFile: pidFile, ownPID: 2001, isLiveDaemon: Self.isLiveDaemon)
        #expect(try await passOnThread(gate, handoverEnv: nil) == .normal)
        #expect(try fileStat(lockPath).st_mode & 0o777 == 0o600)
    }

    /// Refusing to start because the lock is unavailable would leave the user
    /// with no daemon, so the gate runs as it did before the lock existed.
    @Test func aLockThatCannotBeOpenedRunsTheGateUnlocked() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let pidFile = PIDFile(path: dir + "/tbdd.pid")
        let gate = PIDFileGate(
            pidFile: pidFile,
            lockPath: dir + "/missing/tbdd.pid.lock",
            ownPID: 2001,
            isLiveDaemon: Self.isLiveDaemon)

        #expect(try await passOnThread(gate, handoverEnv: nil) == .normal)
        #expect(pidFile.read() == 2001)
    }
}
