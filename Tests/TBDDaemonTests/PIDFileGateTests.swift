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
        try await awaitPasses(startPasses(gates, handoverEnv: handoverEnv))
    }

    /// Starts every gate's pass, each on a thread of its own, without waiting.
    private func startPasses(_ gates: [PIDFileGate], handoverEnv: String?) -> [GateRun] {
        gates.map { gate -> GateRun in
            let run = GateRun()
            Thread { run.finish(Result { try gate.pass(handoverEnv: handoverEnv) }) }.start()
            return run
        }
    }

    /// Waits, bounded, for every pass `startPasses` started to return.
    private func awaitPasses(_ runs: [GateRun]) async throws -> [HandoverDecision] {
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

    /// Whether another open file description holds an exclusive `flock` on
    /// `path`: a fresh descriptor's non-blocking try fails with
    /// `EWOULDBLOCK`. A try that succeeds is released at once. `nil` when the
    /// file cannot be opened or the try fails some other way.
    private static func lockIsHeld(at path: String) -> Bool? {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK ? true : nil
    }

    /// What each gate saw from inside its `afterDecision`, and how many have
    /// got there.
    private final class DecisionProbes: @unchecked Sendable {
        private let lock = NSLock()
        private var held: [Int: Bool?] = [:]

        var arrivals: Int { lock.withLock { held.count } }
        var results: [Int: Bool?] { lock.withLock { held } }

        func record(gate index: Int, lockHeld: Bool?) {
            // `updateValue`, because assigning a nil `Bool?` through the
            // subscript would read as removing the entry.
            lock.withLock { _ = held.updateValue(lockHeld, forKey: index) }
        }
    }

    /// A late helper-started daemon and the launcher's direct fallback both
    /// carry `TBD_HANDOVER_FROM_PID` naming the same predecessor. Each gate,
    /// once it has decided, looks at the lock from a descriptor of its own and
    /// then holds still until the test releases it. Locked, every gate finds
    /// the lock held at its decision, so the second cannot read the pid file
    /// until the first has written its claim and let go, and reads the
    /// winner's pid: a live daemon that is not its predecessor. Unlocked, the
    /// probe finds the lock free whatever order the threads ran in.
    @Test func twoSuccessorsForOnePredecessorLeaveOneTakingOver() async throws {
        let dir = try makeScratchDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let pidFile = PIDFile(path: dir + "/tbdd.pid")
        let lockPath = dir + "/tbdd.pid.lock"
        try pidFile.write(pid: Self.predecessor)

        let ownPIDs: [pid_t] = [2001, 2002]
        let probes = DecisionProbes()
        let release = DispatchSemaphore(value: 0)
        let gates = ownPIDs.indices.map { index in
            PIDFileGate(
                pidFile: pidFile,
                lockPath: lockPath,
                ownPID: ownPIDs[index],
                isLiveDaemon: Self.isLiveDaemon,
                afterDecision: { _ in
                    probes.record(gate: index, lockHeld: Self.lockIsHeld(at: lockPath))
                    _ = release.waitForGate("gate \(index) held after its decision")
                })
        }

        let runs = startPasses(gates, handoverEnv: "\(Self.predecessor)")
        // Release one gate per arrival, so a locked second gate can reach its
        // decision only after the first has been let go.
        for arrival in 1...ownPIDs.count {
            let arrived = try await waitFor(
                "gate decision \(arrival) of \(ownPIDs.count)",
                observed: { "\(probes.arrivals) decided, probes \(probes.results)" }
            ) {
                probes.arrivals >= arrival
            }
            release.signal()
            try #require(arrived)
        }
        let decisions = try await awaitPasses(runs)

        let held = probes.results
        #expect(held == [0: true, 1: true], "every gate must decide under the lock, probes \(held)")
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
