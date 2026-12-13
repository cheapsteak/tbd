import Darwin
import Foundation
import Testing
import TestSupport
@testable import TBDDaemonLib
import TBDKernel
import TBDShared

/// The `OrphanGC` leg that reclaims what TBD Server leaves behind: one-shot
/// launchd registrations, launch directories, and helper version directories
/// no process has used for 30 days. No test here reaches real launchd: every
/// GC is built with a `FakeLaunchctl`, or with no runner at all.
@Suite("OrphanGC reclaims TBD Server launch residue and stale helper versions")
struct OrphanGCLaunchHelperTests: ~Copyable {
    private let fm = FileManager.default
    private let clock = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 24 * 60 * 60
    let home: URL
    let helper: URL
    let launches: URL

    init() {
        home = URL(fileURLWithPath: fencedScratchRoot(prefix: "tbdgclh"), isDirectory: true)
        helper = home.appendingPathComponent("helper", isDirectory: true)
        launches = helper.appendingPathComponent("launches", isDirectory: true)
        try? FileManager.default.createDirectory(at: launches, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: home) }

    // MARK: - Doubles

    /// Plays `launchctl`: answers `list` with a scripted listing and `bootout`
    /// with a scripted status, and records every call.
    actor FakeLaunchctl: TBDKernel.LaunchctlRunning {
        private let listStatus: Int32
        private let listOutput: String
        private let bootoutStatus: Int32
        private(set) var calls: [[String]] = []

        /// `jobs` are `(pid column, label)` pairs; a pid of `-` is a job that
        /// is not running.
        init(jobs: [(pid: String, label: String)] = [], listStatus: Int32 = 0, bootoutStatus: Int32 = 0) {
            self.listStatus = listStatus
            self.bootoutStatus = bootoutStatus
            var output = "PID\tStatus\tLabel\n"
            output += "-\t0\tcom.apple.example\n"
            for job in jobs { output += "\(job.pid)\t0\t\(job.label)\n" }
            self.listOutput = output
        }

        var bootouts: [String] {
            calls.filter { $0.first == "bootout" }.compactMap { $0.count == 2 ? $0[1] : nil }
        }

        func run(_ arguments: [String]) async -> LaunchctlResult {
            calls.append(arguments)
            switch arguments.first {
            case "list":
                guard listStatus == 0 else {
                    return LaunchctlResult(status: listStatus, output: "", errorOutput: "list failed")
                }
                return LaunchctlResult(status: 0, output: listOutput, errorOutput: "")
            case "bootout":
                return LaunchctlResult(
                    status: bootoutStatus, output: "",
                    errorOutput: bootoutStatus == 0 ? "" : "Boot-out failed: 5: Input/output error")
            default:
                return LaunchctlResult(status: 64, output: "", errorOutput: "usage")
            }
        }
    }

    /// Plays `lsregister -u`: records each bundle path it is asked to
    /// unregister, and whether the version's renamed-aside directory still
    /// existed at that moment, then answers with `failure`.
    actor FakeLaunchServices: LaunchServicesUnregistering {
        private let helper: URL
        private let failure: String?
        private(set) var unregistered: [String] = []
        private(set) var asideExistedAtUnregister: [Bool] = []

        init(helper: URL, failure: String? = nil) {
            self.helper = helper
            self.failure = failure
        }

        func unregister(bundleAt path: String) async -> String? {
            unregistered.append(path)
            let names = (try? FileManager.default.contentsOfDirectory(atPath: helper.path)) ?? []
            asideExistedAtUnregister.append(names.contains { $0.hasPrefix(KernelPaths.helperReclaimPrefix) })
            return failure
        }
    }

    /// A scripted `processUse`: answers `answer`, counts its calls, and runs
    /// `onFirstCall` before answering the first one.
    final class ProcessUseScript: @unchecked Sendable {
        private let lock = NSLock()
        private let answer: HelperProcessUse
        private let onFirstCall: (@Sendable () -> Void)?
        private var count = 0

        init(_ answer: HelperProcessUse, onFirstCall: (@Sendable () -> Void)? = nil) {
            self.answer = answer
            self.onFirstCall = onFirstCall
        }

        var calls: Int { lock.lock(); defer { lock.unlock() }; return count }

        func read() -> HelperProcessUse {
            lock.lock()
            count += 1
            let first = count == 1
            lock.unlock()
            if first { onFirstCall?() }
            return answer
        }
    }

    // MARK: - Fixture

    private func makeGC(
        db: TBDDatabase,
        launchctl: FakeLaunchctl?,
        launchServices: FakeLaunchServices? = nil,
        processUse: ProcessUseScript = ProcessUseScript(.known(executablePaths: [])),
        currentVersion: Int = 999
    ) -> OrphanGC {
        let fixed = clock
        let environment = ["TBD_HOME": home.path]
        return OrphanGC(
            db: db, git: GitManager(), broadcast: { _ in },
            liveCWDsProvider: { [] },
            scratchpadBase: home.appendingPathComponent("s", isDirectory: true),
            now: { fixed },
            profileDirBase: home.appendingPathComponent("p", isDirectory: true),
            hangStackBase: home.appendingPathComponent("hs", isDirectory: true),
            processSnapshotProvider: { [] },
            holdersBase: home.appendingPathComponent("h", isDirectory: true),
            attachmentsBase: home.appendingPathComponent("a", isDirectory: true),
            remoteTranscriptsEnvironment: environment,
            reposBase: TBDConstants.reposDir(environment: environment),
            sessionsBase: TBDConstants.sessionsDir(environment: environment),
            devServersBase: home.appendingPathComponent("dev-servers", isDirectory: true),
            retainedTranscriptsBase: TBDConstants.retainedTranscriptsDir(environment: environment),
            scratchSpacesBase: TBDConstants.scratchDir(environment: environment),
            worktreesBase: TBDConstants.worktreesDir(environment: environment),
            gcKeepListPath: home.appendingPathComponent("gc-keep").path,
            helperBase: helper,
            currentHelperVersion: currentVersion,
            launchctl: launchctl,
            launchServices: launchServices,
            helperProcessUse: { processUse.read() },
            launchUserID: 501)
    }

    private func label(_ id: String) -> String { HelperLaunchJob.daemonLabelPrefix + id }

    private func setModified(_ path: String, age: TimeInterval) throws {
        try fm.setAttributes([.modificationDate: clock.addingTimeInterval(-age)], ofItemAtPath: path)
    }

    /// `launches/<id>/` holding a `job.plist`, its modification date `age` old.
    private func makeLaunchDirectory(_ id: String, age: TimeInterval) throws -> String {
        let directory = launches.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: directory.appendingPathComponent(HelperLaunchJob.jobPlistName))
        try setModified(directory.path, age: age)
        return directory.path
    }

    /// `helper/<name>/` holding a bundle, its `last-used` stamp `stampAge` old,
    /// or no stamp and its own modification date `directoryAge` old.
    private func makeVersionDirectory(
        _ name: String, stampAge: TimeInterval? = nil, directoryAge: TimeInterval = 0
    ) throws -> String {
        let directory = helper.appendingPathComponent(name, isDirectory: true)
        let macOS = directory.appendingPathComponent("TBD Server.app/Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try Data("bin".utf8).write(to: macOS.appendingPathComponent("TBDServer"))
        if let stampAge {
            let stamp = directory.appendingPathComponent(KernelPaths.helperLastUsedName).path
            try Data().write(to: URL(fileURLWithPath: stamp))
            try setModified(stamp, age: stampAge)
        }
        try setModified(directory.path, age: directoryAge)
        return directory.path
    }

    private func reclaimLeftovers() throws -> [String] {
        try fm.contentsOfDirectory(atPath: helper.path).filter { $0.hasPrefix(".reclaim-") }
    }

    // MARK: - Job arm

    @Test func noLaunchctlRunnerMeansNoJobArm() async throws {
        let db = try TBDDatabase(inMemory: true)
        let directory = try makeLaunchDirectory(UUID().uuidString, age: 2 * day)
        let result = await makeGC(db: db, launchctl: nil).sweep()
        #expect(fm.fileExists(atPath: directory))
        #expect(!result.planned.contains { $0.contains("launch-job") || $0.contains("launch-dir") })
        #expect(!result.planned.contains("KEEP launchctl-unavailable"))
    }

    @Test func aYoungLaunchDirectoryIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        let id = UUID().uuidString
        let directory = try makeLaunchDirectory(id, age: 10)
        let fake = FakeLaunchctl(jobs: [("-", label(id))])
        let result = await makeGC(db: db, launchctl: fake).sweep()
        #expect(await fake.bootouts.isEmpty)
        #expect(fm.fileExists(atPath: directory))
        #expect(result.planned.contains("KEEP grace \(label(id))"))
        #expect(result.planned.contains("KEEP grace \(directory)"))
    }

    @Test func aRunningJobIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        let id = UUID().uuidString
        let directory = try makeLaunchDirectory(id, age: 2 * day)
        let fake = FakeLaunchctl(jobs: [("123", label(id))])
        let result = await makeGC(db: db, launchctl: fake).sweep()
        #expect(await fake.bootouts.isEmpty)
        #expect(fm.fileExists(atPath: directory))
        #expect(result.planned.contains("KEEP running \(label(id))"))
    }

    @Test func aStaleJobIsBootedOutAndItsDirectoryRemoved() async throws {
        let db = try TBDDatabase(inMemory: true)
        let id = UUID().uuidString
        let directory = try makeLaunchDirectory(id, age: 2 * day)
        let fake = FakeLaunchctl(jobs: [("-", label(id))])
        let result = await makeGC(db: db, launchctl: fake).sweep()
        #expect(await fake.calls.contains(["bootout", "gui/501/com.github.cheapsteak.tbd.daemon.\(id)"]))
        #expect(!fm.fileExists(atPath: directory))
        #expect(result.planned.contains("REAP launch-job \(label(id))"))
        #expect(result.planned.contains("REAP launch-dir \(directory)"))
        #expect(result.reaped >= 2)
    }

    @Test func aStaleDirectoryWithNoJobIsRemoved() async throws {
        let db = try TBDDatabase(inMemory: true)
        let directory = try makeLaunchDirectory(UUID().uuidString, age: 2 * day)
        let fake = FakeLaunchctl()
        let result = await makeGC(db: db, launchctl: fake).sweep()
        #expect(await fake.bootouts.isEmpty)
        #expect(!fm.fileExists(atPath: directory))
        #expect(result.planned.contains("REAP launch-dir \(directory)"))
    }

    @Test func aStoppedRegistrationWithNoDirectoryIsBootedOut() async throws {
        let db = try TBDDatabase(inMemory: true)
        let id = UUID().uuidString
        let fake = FakeLaunchctl(jobs: [("-", label(id))])
        let result = await makeGC(db: db, launchctl: fake).sweep()
        #expect(await fake.bootouts == ["gui/501/\(label(id))"])
        #expect(result.planned.contains("REAP launch-job \(label(id))"))
    }

    @Test func aRunningRegistrationWithNoDirectoryIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        let id = UUID().uuidString
        let fake = FakeLaunchctl(jobs: [("123", label(id))])
        let result = await makeGC(db: db, launchctl: fake).sweep()
        #expect(await fake.bootouts.isEmpty)
        #expect(result.planned.contains("KEEP running \(label(id))"))
    }

    /// A registration never outlives its directory by GC's hand: when the
    /// bootout fails, the directory waits for the next sweep.
    @Test func aFailedBootoutKeepsTheDirectory() async throws {
        let db = try TBDDatabase(inMemory: true)
        let id = UUID().uuidString
        let directory = try makeLaunchDirectory(id, age: 2 * day)
        let fake = FakeLaunchctl(jobs: [("-", label(id))], bootoutStatus: 1)
        let result = await makeGC(db: db, launchctl: fake).sweep()
        #expect(await fake.bootouts == ["gui/501/\(label(id))"])
        #expect(fm.fileExists(atPath: directory))
        #expect(!result.planned.contains("REAP launch-job \(label(id))"))
        #expect(!result.planned.contains("REAP launch-dir \(directory)"))
    }

    @Test func aFailedListingKeepsEverything() async throws {
        let db = try TBDDatabase(inMemory: true)
        let directory = try makeLaunchDirectory(UUID().uuidString, age: 2 * day)
        let fake = FakeLaunchctl(listStatus: 1)
        let result = await makeGC(db: db, launchctl: fake).sweep()
        #expect(await fake.calls == [["list"]])
        #expect(fm.fileExists(atPath: directory))
        #expect(result.planned.contains("KEEP launchctl-unavailable"))
    }

    @Test func testLabelsAreNeverTouched() {
        let output = """
        PID\tStatus\tLabel
        123\t0\tcom.github.cheapsteak.tbd.daemon.A
        -\t0\tcom.github.cheapsteak.tbd.daemon.B
        -\t-9\tcom.github.cheapsteak.tbd.test.x
        456\t0\tcom.github.cheapsteak.tbd.test.y
        -\t0\tcom.apple.example

        """
        let parsed = LaunchHelperCollector.parseLaunchctlList(output, prefix: HelperLaunchJob.daemonLabelPrefix)
        #expect(parsed == [
            "com.github.cheapsteak.tbd.daemon.A": true,
            "com.github.cheapsteak.tbd.daemon.B": false,
        ])
    }

    // MARK: - Version arm

    @Test func aVersionInUseIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        let directory = try makeVersionDirectory("1", stampAge: 40 * day)
        let running = "\(directory)/TBD Server.app/Contents/MacOS/TBDServer"
        let result = await makeGC(
            db: db, launchctl: FakeLaunchctl(),
            processUse: ProcessUseScript(.known(executablePaths: [running]))
        ).sweep()
        #expect(fm.fileExists(atPath: directory))
        #expect(result.planned.contains("KEEP in-use \(directory)"))
    }

    @Test func aRecentlyUsedVersionIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        let directory = try makeVersionDirectory("1", stampAge: 2 * day, directoryAge: 40 * day)
        let use = ProcessUseScript(.known(executablePaths: []))
        let result = await makeGC(db: db, launchctl: FakeLaunchctl(), processUse: use).sweep()
        #expect(fm.fileExists(atPath: directory))
        #expect(result.planned.contains("KEEP recent \(directory)"))
        // Nothing was old enough to remove, so the process table was not read.
        #expect(use.calls == 0)
    }

    @Test func unreadableProcessInformationKeepsTheVersion() async throws {
        let db = try TBDDatabase(inMemory: true)
        let directory = try makeVersionDirectory("1", stampAge: 40 * day)
        let result = await makeGC(
            db: db, launchctl: FakeLaunchctl(), processUse: ProcessUseScript(.unknown)
        ).sweep()
        #expect(fm.fileExists(atPath: directory))
        #expect(result.planned.contains("KEEP unknown \(directory)"))
    }

    @Test func anOldUnusedVersionIsRemoved() async throws {
        let db = try TBDDatabase(inMemory: true)
        let directory = try makeVersionDirectory("1", stampAge: 31 * day)
        let result = await makeGC(db: db, launchctl: FakeLaunchctl()).sweep()
        #expect(!fm.fileExists(atPath: directory))
        #expect(result.planned.contains("REAP helper-version \(directory)"))
        #expect(try reclaimLeftovers().isEmpty)
        // The lock file is created for the pass and never removed.
        #expect(fm.fileExists(atPath: helper.appendingPathComponent(KernelPaths.helperVersionsLockName).path))
    }

    /// With the flag off nothing stamps the current version, so it ages like
    /// any other; it is still the one directory the arm never reclaims.
    @Test func theCurrentVersionIsKeptWhateverItsAge() async throws {
        let db = try TBDDatabase(inMemory: true)
        let current = try makeVersionDirectory("2", stampAge: 31 * day)
        let unstamped = try makeVersionDirectory("3", directoryAge: 31 * day)
        let older = try makeVersionDirectory("1", stampAge: 31 * day)
        let result = await makeGC(db: db, launchctl: FakeLaunchctl(), currentVersion: 2).sweep()
        #expect(fm.fileExists(atPath: current))
        #expect(result.planned.contains("KEEP current-version \(current)"))
        #expect(!fm.fileExists(atPath: older))
        #expect(result.planned.contains("REAP helper-version \(older)"))
        #expect(!fm.fileExists(atPath: unstamped))

        let unstampedCurrent = try makeVersionDirectory("4", directoryAge: 31 * day)
        let again = await makeGC(db: db, launchctl: FakeLaunchctl(), currentVersion: 4).sweep()
        #expect(fm.fileExists(atPath: unstampedCurrent))
        #expect(again.planned.contains("KEEP current-version \(unstampedCurrent)"))
    }

    /// An install registers each version with `lsregister -f`. The record is
    /// keyed by the version's path, which the rename has vacated by then, and
    /// it goes before the renamed directory does.
    @Test func aRemovedVersionIsUnregisteredBeforeItGoes() async throws {
        let db = try TBDDatabase(inMemory: true)
        let removed = try makeVersionDirectory("1", stampAge: 31 * day)
        let kept = try makeVersionDirectory("2", stampAge: 2 * day)
        let launchServices = FakeLaunchServices(helper: helper)
        let result = await makeGC(db: db, launchctl: FakeLaunchctl(), launchServices: launchServices).sweep()
        #expect(await launchServices.unregistered == [removed + "/TBD Server.app"])
        #expect(await launchServices.asideExistedAtUnregister == [true])
        #expect(!fm.fileExists(atPath: removed))
        #expect(fm.fileExists(atPath: kept))
        #expect(result.planned.contains("REAP helper-version \(removed)"))
        #expect(try reclaimLeftovers().isEmpty)
    }

    @Test func aFailedUnregisterStillRemovesTheVersion() async throws {
        let db = try TBDDatabase(inMemory: true)
        let directory = try makeVersionDirectory("1", stampAge: 31 * day)
        let launchServices = FakeLaunchServices(helper: helper, failure: "lsregister exited 1")
        let result = await makeGC(db: db, launchctl: FakeLaunchctl(), launchServices: launchServices).sweep()
        #expect(await launchServices.unregistered == [directory + "/TBD Server.app"])
        #expect(!fm.fileExists(atPath: directory))
        #expect(result.planned.contains("REAP helper-version \(directory)"))
        #expect(try reclaimLeftovers().isEmpty)
    }

    /// An install registers only the version it moved into place, never its
    /// temporary; a dry run and a kept version unregister nothing.
    @Test func onlyARemovedVersionIsUnregistered() async throws {
        let db = try TBDDatabase(inMemory: true)
        let temporary = try makeVersionDirectory(".install-1.999", directoryAge: 31 * day)
        let inUse = try makeVersionDirectory("1", stampAge: 31 * day)
        let old = try makeVersionDirectory("2", stampAge: 31 * day)
        let launchServices = FakeLaunchServices(helper: helper)
        let use = ProcessUseScript(.known(executablePaths: [inUse + "/TBD Server.app/Contents/MacOS/TBDServer"]))

        _ = await makeGC(db: db, launchctl: FakeLaunchctl(), launchServices: launchServices, processUse: use)
            .sweep(dryRun: true)
        #expect(await launchServices.unregistered.isEmpty)
        #expect(fm.fileExists(atPath: old))

        _ = await makeGC(db: db, launchctl: FakeLaunchctl(), launchServices: launchServices, processUse: use).sweep()
        #expect(await launchServices.unregistered == [old + "/TBD Server.app"])
        #expect(!fm.fileExists(atPath: temporary))
        #expect(fm.fileExists(atPath: inUse))
        #expect(!fm.fileExists(atPath: old))
    }

    @Test func anUnstampedVersionIsDatedByItsDirectory() async throws {
        let db = try TBDDatabase(inMemory: true)
        let old = try makeVersionDirectory("2", directoryAge: 31 * day)
        let young = try makeVersionDirectory("3", directoryAge: 2 * day)
        let result = await makeGC(db: db, launchctl: FakeLaunchctl()).sweep()
        #expect(!fm.fileExists(atPath: old))
        #expect(fm.fileExists(atPath: young))
        #expect(result.planned.contains("REAP helper-version \(old)"))
        #expect(result.planned.contains("KEEP recent \(young)"))
    }

    /// A launch holds `versions.lock` shared for its whole run. `flock` locks
    /// belong to the open file, so a descriptor this test opens conflicts with
    /// the GC's own in-process.
    @Test func aHeldLockSkipsTheArm() async throws {
        let db = try TBDDatabase(inMemory: true)
        let directory = try makeVersionDirectory("1", stampAge: 40 * day)
        let lockPath = helper.appendingPathComponent(KernelPaths.helperVersionsLockName).path
        let fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_SH) == 0)
        let result = await makeGC(db: db, launchctl: FakeLaunchctl()).sweep()
        #expect(fm.fileExists(atPath: directory))
        #expect(result.planned.contains("KEEP launch-in-progress"))
        #expect(try reclaimLeftovers().isEmpty)
    }

    /// A launch that ran between the first check and the lock touched the
    /// stamp; the re-check under the lock sees it.
    @Test func aStampTouchedBeforeTheLockKeepsTheVersion() async throws {
        let db = try TBDDatabase(inMemory: true)
        let directory = try makeVersionDirectory("1", stampAge: 40 * day)
        let stamp = URL(fileURLWithPath: directory).appendingPathComponent(KernelPaths.helperLastUsedName).path
        let fixed = clock
        let use = ProcessUseScript(.known(executablePaths: []), onFirstCall: {
            try? FileManager.default.setAttributes([.modificationDate: fixed], ofItemAtPath: stamp)
        })
        let result = await makeGC(db: db, launchctl: FakeLaunchctl(), processUse: use).sweep()
        #expect(fm.fileExists(atPath: directory))
        #expect(result.planned.contains("KEEP recent \(directory)"))
        #expect(!result.planned.contains("REAP helper-version \(directory)"))
    }

    @Test func aLeftoverReclaimDirectoryIsRemoved() async throws {
        let db = try TBDDatabase(inMemory: true)
        let leftover = helper.appendingPathComponent(".reclaim-x", isDirectory: true)
        try fm.createDirectory(
            at: leftover.appendingPathComponent("TBD Server.app", isDirectory: true),
            withIntermediateDirectories: true)
        let result = await makeGC(db: db, launchctl: FakeLaunchctl()).sweep()
        #expect(!fm.fileExists(atPath: leftover.path))
        #expect(result.planned.contains("REAP reclaim-leftover \(leftover.path)"))
        #expect(try reclaimLeftovers().isEmpty)
    }

    @Test func anAbandonedInstallTemporaryIsRemoved() async throws {
        let db = try TBDDatabase(inMemory: true)
        let old = try makeVersionDirectory(".install-1.999", directoryAge: 31 * day)
        let young = try makeVersionDirectory(".install-1.1000", directoryAge: 2 * day)
        let result = await makeGC(db: db, launchctl: FakeLaunchctl()).sweep()
        #expect(!fm.fileExists(atPath: old))
        #expect(fm.fileExists(atPath: young))
        #expect(result.planned.contains("REAP helper-version \(old)"))
    }

    // MARK: - Reading the process table

    @Test func processUseCountsOnlyThisUsersTBDServer() {
        let server = Array("TBDServer".utf8)
        let table = ProcessTableSnapshot(entries: [
            10: .init(parent: 1, startedAt: nil, command: server, realUserID: 501),
            11: .init(parent: 1, startedAt: nil, command: server, realUserID: 502),
            12: .init(parent: 1, startedAt: nil, command: Array("zsh".utf8), realUserID: 501),
        ])
        let use = HelperProcessUse.read(table: table, userID: 501) { pid in
            pid == 10 ? "/Users/acme/tbd/helper/1/TBD Server.app/Contents/MacOS/TBDServer" : nil
        }
        #expect(use == .known(executablePaths: ["/Users/acme/tbd/helper/1/TBD Server.app/Contents/MacOS/TBDServer"]))
    }

    @Test func anUnreadableTableOrServerPathIsUnknown() {
        let table = ProcessTableSnapshot(entries: [
            10: .init(parent: 1, startedAt: nil, command: Array("TBDServer".utf8), realUserID: 501),
        ])
        #expect(HelperProcessUse.read(table: nil, userID: 501) { _ in "/x" } == .unknown)
        #expect(HelperProcessUse.read(table: table, userID: 501) { _ in nil } == .unknown)
    }

    // MARK: - Gates

    @Test func bothLegsAreOffWithGCOff() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await db.config.setGCEnabled(false)
        let id = UUID().uuidString
        let launchDirectory = try makeLaunchDirectory(id, age: 2 * day)
        let version = try makeVersionDirectory("1", stampAge: 40 * day)
        let fake = FakeLaunchctl(jobs: [("-", label(id))])
        let use = ProcessUseScript(.known(executablePaths: []))
        _ = await makeGC(db: db, launchctl: fake, processUse: use).sweep()
        #expect(await fake.calls.isEmpty)
        #expect(use.calls == 0)
        #expect(fm.fileExists(atPath: launchDirectory))
        #expect(fm.fileExists(atPath: version))
    }

    @Test func aDryRunTouchesNothing() async throws {
        let db = try TBDDatabase(inMemory: true)
        let id = UUID().uuidString
        let launchDirectory = try makeLaunchDirectory(id, age: 2 * day)
        let version = try makeVersionDirectory("1", stampAge: 40 * day)
        let leftover = helper.appendingPathComponent(".reclaim-x", isDirectory: true)
        try fm.createDirectory(at: leftover, withIntermediateDirectories: true)
        let fake = FakeLaunchctl(jobs: [("-", label(id))])
        let result = await makeGC(db: db, launchctl: fake).sweep(dryRun: true)
        #expect(await fake.bootouts.isEmpty)
        #expect(fm.fileExists(atPath: launchDirectory))
        #expect(fm.fileExists(atPath: version))
        #expect(fm.fileExists(atPath: leftover.path))
        #expect(!fm.fileExists(atPath: helper.appendingPathComponent(KernelPaths.helperVersionsLockName).path))
        #expect(result.planned.contains("REAP launch-job \(label(id))"))
        #expect(result.planned.contains("REAP launch-dir \(launchDirectory)"))
        #expect(result.planned.contains("REAP helper-version \(version)"))
        #expect(result.planned.contains("REAP reclaim-leftover \(leftover.path)"))
        #expect(result.reaped == 0)
    }
}
