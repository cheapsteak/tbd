import Darwin
import Foundation
import Testing
import TestSupport
@testable import TBDServer

/// `--serve`'s start: claim, open the log, spawn, report. The spawner is a
/// recording closure, so nothing here spawns a process.
@Suite("Serve start")
struct ServeStartTests {
    static let daemonPath = "/acme/TBDDaemon"

    /// A scratch root holding one fresh launch directory and, beside it, the
    /// daemon's log path.
    struct Scratch {
        let root: URL
        let launchDirectory: URL
        var logFile: URL { root.appendingPathComponent("tbdd.log") }
        var claimFile: URL { launchDirectory.appendingPathComponent(LaunchDirectory.claimFileName) }
        var pidFile: URL { launchDirectory.appendingPathComponent("pid") }

        init() throws {
            root = URL(fileURLWithPath: fencedScratchRoot(prefix: "tbdss"), isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            launchDirectory = try LaunchDirectory.create(
                id: UUID(), in: root.appendingPathComponent("launches", isDirectory: true))
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// Stands in for the daemon spawn. It records each call and what the
    /// launch directory held at that moment, and writes a marker through the
    /// descriptor it was handed so the test can see where that went.
    final class RecordingSpawner {
        static let marker = "acme daemon output\n"

        let result: Result<pid_t, HelperSpawnFailure>
        let claimFile: URL
        private(set) var daemonPaths: [String] = []
        private(set) var claimExistedAtSpawn: Bool?

        init(result: Result<pid_t, HelperSpawnFailure>, claimFile: URL) {
            self.result = result
            self.claimFile = claimFile
        }

        func spawn(_ daemonPath: String, _ logFD: Int32) -> Result<pid_t, HelperSpawnFailure> {
            daemonPaths.append(daemonPath)
            claimExistedAtSpawn = FileManager.default.fileExists(atPath: claimFile.path)
            _ = Self.marker.withCString { write(logFD, $0, strlen($0)) }
            return result
        }
    }

    @Test func aClaimedLaunchSpawnsNothing() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        #expect(LaunchDirectory.claim(in: scratch.launchDirectory) == .claimed)
        let spawner = RecordingSpawner(result: .success(4242), claimFile: scratch.claimFile)

        let outcome = ServeCommand.start(launchDirectory: scratch.launchDirectory, daemonPath: Self.daemonPath,
                                         logPath: scratch.logFile.path, spawn: spawner.spawn)

        #expect(outcome == .notClaimed)
        #expect(spawner.daemonPaths.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: scratch.pidFile.path))
        #expect(!FileManager.default.fileExists(atPath: scratch.logFile.path))
    }

    @Test func aGoneLaunchDirectorySpawnsNothing() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try FileManager.default.removeItem(at: scratch.launchDirectory)
        let spawner = RecordingSpawner(result: .success(4242), claimFile: scratch.claimFile)

        let outcome = ServeCommand.start(launchDirectory: scratch.launchDirectory, daemonPath: Self.daemonPath,
                                         logPath: scratch.logFile.path, spawn: spawner.spawn)

        #expect(outcome == .notClaimed)
        #expect(spawner.daemonPaths.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: scratch.logFile.path))
    }

    @Test func anUnclaimedLaunchClaimsThenSpawns() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let spawner = RecordingSpawner(result: .success(4242), claimFile: scratch.claimFile)

        let outcome = ServeCommand.start(launchDirectory: scratch.launchDirectory, daemonPath: Self.daemonPath,
                                         logPath: scratch.logFile.path, spawn: spawner.spawn)

        #expect(outcome == .spawned(4242))
        #expect(spawner.daemonPaths == [Self.daemonPath])
        #expect(spawner.claimExistedAtSpawn == true)
        #expect(permissionBits(scratch.claimFile.path) == 0o600)
        #expect(LaunchDirectory.readPid(in: scratch.launchDirectory) == .pid(4242))
        #expect(permissionBits(scratch.pidFile.path) == 0o600)
        #expect(FileManager.default.fileExists(atPath: scratch.logFile.path))
        // The descriptor the spawner got was the log, open for writing.
        #expect(try String(contentsOf: scratch.logFile, encoding: .utf8) == RecordingSpawner.marker)
    }

    @Test func aSpawnFailureIsReported() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let reason = "posix_spawn \(Self.daemonPath) failed: No such file or directory"
        let spawner = RecordingSpawner(result: .failure(HelperSpawnFailure(reason: reason)),
                                       claimFile: scratch.claimFile)

        let outcome = ServeCommand.start(launchDirectory: scratch.launchDirectory, daemonPath: Self.daemonPath,
                                         logPath: scratch.logFile.path, spawn: spawner.spawn)

        #expect(outcome == .failed(reason))
        #expect(LaunchDirectory.readPid(in: scratch.launchDirectory) == .error(reason))
    }

    /// The log is appended to, never truncated: a launch keeps what the last
    /// daemon wrote, whether its own spawn succeeds or fails.
    @Test func anExistingLogIsAppendedTo() throws {
        let previous = "the last daemon\n"
        for result: Result<pid_t, HelperSpawnFailure> in [
            .success(4242), .failure(HelperSpawnFailure(reason: "posix_spawn failed")),
        ] {
            let scratch = try Scratch()
            defer { scratch.remove() }
            try Data(previous.utf8).write(to: scratch.logFile)
            let spawner = RecordingSpawner(result: result, claimFile: scratch.claimFile)

            _ = ServeCommand.start(launchDirectory: scratch.launchDirectory, daemonPath: Self.daemonPath,
                                   logPath: scratch.logFile.path, spawn: spawner.spawn)

            let log = try String(contentsOf: scratch.logFile, encoding: .utf8)
            #expect(log == previous + RecordingSpawner.marker)
        }
    }

    @Test func aWaitStatusReadsAsAnExitOrASignal() {
        // `exit(3)` leaves 3 << 8; death by SIGKILL leaves 9.
        #expect(ServeCommand.describe(waitStatus: 3 << 8) == "exited 3")
        #expect(ServeCommand.describe(waitStatus: 0) == "exited 0")
        #expect(ServeCommand.describe(waitStatus: SIGKILL) == "killed by signal 9")
    }
}
