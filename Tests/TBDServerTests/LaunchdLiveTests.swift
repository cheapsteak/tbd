import Darwin
import Foundation
import TBDKernel
import Testing
import TestSupport
@testable import TBDServer

/// TBD Server's launch path against real launchd: the claims the spec's
/// "Live tests" list makes, measured on this machine rather than against a
/// scripted `launchctl`.
///
/// Opt-in with `TBD_LIVE_LAUNCHD=1`, run from a terminal in the GUI login
/// session (`gui/<uid>` must be reachable). Each test launches the built
/// `TBDServer` beside this bundle as `--launch`, with a stand-in daemon
/// (`/bin/sh` exec'ing `/bin/sleep 600`) and a scratch home. Every job it
/// registers is labelled under `HelperLaunchJob.testLabelPrefix`, so the live
/// install's `OrphanGC` never touches one, and `GuardedLaunchctl` refuses any
/// `launchctl` call that would reach a label outside that prefix.
///
/// Teardown kills only the stand-in and `--serve` pids this suite captured,
/// each after checking that the pid still names the process it captured, and
/// boots out the test label. It runs even when an assertion throws.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TBD_LIVE_LAUNCHD"] == "1"))
struct LaunchdLiveTests {
    /// Every wait for a state a test is about to assert on, such as the job's
    /// process exiting, is bounded by `TestDeadlines.saturatedPass`. These
    /// two are observation windows instead: how long a test watches for
    /// something that must not happen, which is the assertion itself.
    static let survivalWindow: Duration = .seconds(2)
    static let restartWindow: Duration = .seconds(3)
    static let pollInterval: Duration = .milliseconds(50)

    // MARK: - Tests

    @Test func aDirectSpawnStaysInTheCallersCoalition() throws {
        let ours = try #require(ProcessCoalition.resourceCoalitionID(of: getpid()))
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup("/bin/sleep"), strdup("600"), nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, "/bin/sleep", nil, nil, argv, environ)
        try #require(status == 0, "posix_spawn /bin/sleep failed: \(String(cString: strerror(status)))")
        defer {
            kill(pid, SIGKILL)
            var waitStatus: Int32 = 0
            while waitpid(pid, &waitStatus, 0) == -1 && errno == EINTR {}
        }

        #expect(ProcessCoalition.resourceCoalitionID(of: pid) == ours)
    }

    @Test func aHelperLaunchLeavesTheCoalition() async throws {
        try await withFixture { fixture in
            let ours = try #require(ProcessCoalition.resourceCoalitionID(of: getpid()))
            let launched = try await fixture.launch()

            let theirs = try #require(ProcessCoalition.resourceCoalitionID(of: launched.standIn.pid))
            #expect(theirs != ours, "the stand-in shares the test process's coalition \(ours)")
        }
    }

    @Test func aFinishedJobIsListedWithoutAPid() async throws {
        try await withFixture { fixture in
            _ = try await fixture.launch()
            let label = try await fixture.label()

            try await fixture.waitForListedPid(of: label, toShow: "-")

            let print = await fixture.launchctl.run(["print", fixture.serviceTarget(label)])
            #expect(LaunchCommand.jobHasFinished(print), "launchctl print \(label): \(print)")
        }
    }

    @Test func theDefaultLaunchBootsOutAndLeavesServeAndTheDaemonRunning() async throws {
        try await withFixture { fixture in
            let launched = try await fixture.launch(bootOutOnSuccess: true)
            let serve = try #require(launched.serve, "no --serve found as the stand-in's parent")
            let label = try await fixture.label()

            let listed = await fixture.listedPid(of: label)
            let calls = await fixture.launchctl.calls
            #expect(listed == nil, "\(label) is still in launchctl list (pid column \(listed ?? "")); calls: \(calls)")

            try await requireRunning(["the stand-in": launched.standIn, "--serve": serve],
                                     throughout: Self.survivalWindow, after: "the bootout")
        }
    }

    @Test func launchdDoesNotRestartTheJob() async throws {
        try await withFixture { fixture in
            let launched = try await fixture.launch()
            let label = try await fixture.label()
            let directory = try #require(await fixture.launchctl.launchDirectory)
            let pidFile = directory.appendingPathComponent(HelperLaunchJob.pidFileName)
            // The job must have finished before the stand-in is killed.
            try await fixture.waitForListedPid(of: label, toShow: "-")

            #expect(kill(launched.standIn.pid, SIGTERM) == 0)
            try await requireGone(launched.standIn, named: "the stand-in")

            // `--launch` removed the launch directory once it had the pid, so a
            // restarted `--serve` would find it gone and write nothing; the pid
            // file and the listing are corroboration.
            try await fixture.requireNoRestart(of: label, pidFile: pidFile, throughout: Self.restartWindow)
            // The direct evidence: launchd counts every run of a job.
            let print = await fixture.launchctl.run(["print", fixture.serviceTarget(label)])
            #expect(Self.runs(in: print.output) == 1, "launchctl print \(label): \(print)")
        }
    }

    @Test func bootingOutTheFinishedJobLeavesServeAndTheDaemonRunning() async throws {
        try await withFixture { fixture in
            let launched = try await fixture.launch()
            let serve = try #require(launched.serve, "no --serve found as the stand-in's parent")
            let label = try await fixture.label()
            let target = fixture.serviceTarget(label)
            // Booting out a job still running would not test a finished one.
            try await fixture.waitForJobToFinish(target: target)
            let printBefore = await fixture.launchctl.run(["print", target])

            let bootout = await fixture.launchctl.run(["bootout", target])
            #expect(bootout.status == 0, "launchctl bootout \(target): \(bootout)")

            try await requireRunning(["the stand-in": launched.standIn, "--serve": serve],
                                     throughout: Self.survivalWindow,
                                     after: "the bootout; launchctl print before it: \(printBefore.output)")
        }
    }

    @Test func serveExitsAfterItsLastOtherMember() async throws {
        try await withFixture { fixture in
            let launched = try await fixture.launch()
            let serve = try #require(launched.serve, "no --serve found as the stand-in's parent")

            #expect(kill(launched.standIn.pid, SIGTERM) == 0)

            // `--serve` lists its coalition every 30 seconds.
            try await requireGone(serve, named: "--serve", pollInterval: .milliseconds(250))
        }
    }

    @Test(.enabled(if: ResponsibleProcess.isReadable))
    func serveIsItsOwnResponsibleProcessAndTheDaemons() async throws {
        try await withFixture { fixture in
            let launched = try await fixture.launch()
            let serve = try #require(launched.serve, "no --serve found as the stand-in's parent")

            #expect(ResponsibleProcess.pid(responsibleFor: serve.pid) == serve.pid)
            #expect(ResponsibleProcess.pid(responsibleFor: launched.standIn.pid) == serve.pid)
        }
    }

    // MARK: - Fixture

    /// One process this suite started, identified by pid and start time, so
    /// teardown never signals a pid the kernel has since handed to another.
    struct CapturedProcess: Sendable {
        let pid: pid_t
        let startTime: Date

        init?(pid: pid_t) {
            guard pid > 1, let startTime = ProcessStartTime.startTime(pid: pid) else { return nil }
            self.pid = pid
            self.startTime = startTime
        }

        /// Whether the pid still names the process captured.
        var isRunning: Bool {
            kill(pid, 0) == 0 && ProcessStartTime.startTime(pid: pid) == startTime
        }
    }

    struct Launched {
        let standIn: CapturedProcess
        /// `--serve`, found as the stand-in's parent; nil when the parent is
        /// not the built `TBDServer`.
        let serve: CapturedProcess?
    }

    /// Forwards to `SystemLaunchctl`, refusing any call that could reach a job
    /// outside `HelperLaunchJob.testLabelPrefix`, and records what it ran. At
    /// `bootstrap` it reads the job's label and launch directory from the plist,
    /// which is how the test learns the label `--launch` generated.
    actor GuardedLaunchctl: LaunchctlRunning {
        private let system = SystemLaunchctl(timeout: LaunchCommand.launchctlTimeout)
        private let testTargetPrefix = HelperLaunchJob.serviceTarget(label: HelperLaunchJob.testLabelPrefix,
                                                                     userID: getuid())
        private(set) var calls: [[String]] = []
        private(set) var label: String?
        private(set) var launchDirectory: URL?

        func run(_ arguments: [String]) async -> LaunchctlResult {
            calls.append(arguments)
            switch (arguments.first, arguments.count) {
            case ("list", 1):
                break
            case ("print", 2), ("bootout", 2):
                guard arguments[1].hasPrefix(testTargetPrefix) else { return refuse(arguments) }
            case ("bootstrap", 3):
                let plist = URL(fileURLWithPath: arguments[2])
                guard arguments[1] == HelperLaunchJob.domain(userID: getuid()),
                      let label = Self.label(ofPlistAt: plist),
                      label.hasPrefix(HelperLaunchJob.testLabelPrefix) else { return refuse(arguments) }
                self.label = label
                launchDirectory = plist.deletingLastPathComponent()
            default:
                return refuse(arguments)
            }
            return await system.run(arguments)
        }

        private func refuse(_ arguments: [String]) -> LaunchctlResult {
            LaunchctlResult(status: -1, output: "", errorOutput: "refused by LaunchdLiveTests: launchctl \(arguments)")
        }

        private static func label(ofPlistAt url: URL) -> String? {
            guard let data = try? Data(contentsOf: url),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { return nil }
            return plist["Label"] as? String
        }
    }

    /// A scratch TBD home holding the helper's version directory and the
    /// stand-in daemon, plus the built `TBDServer`.
    final class Fixture: @unchecked Sendable {
        let root: URL
        let environment: [String: String]
        let standInPath: URL
        let logPath: URL
        let helper: URL
        let launchctl = GuardedLaunchctl()

        private let lock = NSLock()
        private var captured: [CapturedProcess] = []

        private final class BundleMarker {}

        init() throws {
            helper = try #require(Self.locateHelper(), "the built TBDServer is not beside the test bundle")
            root = URL(fileURLWithPath: fencedScratchRoot(prefix: "tbdlive"), isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var environment = ProcessInfo.processInfo.environment
            environment["TBD_HOME"] = root.appendingPathComponent("tbd", isDirectory: true).path
            self.environment = environment
            try FileManager.default.createDirectory(
                at: KernelPaths.helperVersionDir(version: HelperVersion.current, environment: environment),
                withIntermediateDirectories: true)

            standInPath = root.appendingPathComponent("standin-daemon")
            try Data("#!/bin/sh\nexec /bin/sleep 600\n".utf8).write(to: standInPath)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: standInPath.path)
            logPath = root.appendingPathComponent("standin-daemon.log")
        }

        /// The built `TBDServer`, found the way `HolderFixture.locateExecutable`
        /// finds `TBDHolder`.
        static func locateHelper() -> URL? {
            let bundleURL = Bundle(for: BundleMarker.self).bundleURL
            var candidates = [bundleURL.deletingLastPathComponent(), bundleURL]
            if let main = Bundle.main.executableURL?.deletingLastPathComponent() {
                candidates.append(main)
            }
            for directory in candidates {
                let candidate = directory.appendingPathComponent(KernelPaths.helperExecutableName)
                if FileManager.default.isExecutableFile(atPath: candidate.path) {
                    return candidate
                }
            }
            return nil
        }

        func serviceTarget(_ label: String) -> String {
            HelperLaunchJob.serviceTarget(label: label, userID: getuid())
        }

        func label() async throws -> String {
            try #require(await launchctl.label, "--launch never bootstrapped a job")
        }

        /// Runs `--launch`'s sequence with the test label prefix and requires
        /// `.launched(pid)`. The stand-in and its parent are captured for
        /// teardown before anything else is asserted.
        func launch(bootOutOnSuccess: Bool = false) async throws -> Launched {
            var limits = rlimit()
            let haveLimits = getrlimit(RLIMIT_NOFILE, &limits) == 0
            // Fixed values, never `currentProcessContext()`: reading the umask
            // sets it, and no test may change the process umask.
            let context = JobPlist.ProcessContext(
                workingDirectory: root.path, umask: 0o022,
                softFileLimit: haveLimits ? limits.rlim_cur : 256,
                hardFileLimit: haveLimits ? limits.rlim_max : JobPlist.unlimited)
            let command = LaunchCommand(
                daemonPath: standInPath.path, logPath: logPath.path, environment: environment,
                helperExecutable: helper.path, processContext: context,
                labelPrefix: HelperLaunchJob.testLabelPrefix, launchctl: launchctl,
                bootOutOnSuccess: bootOutOnSuccess)

            let result = await command.run()
            guard case .launched(let pid) = result else {
                throw LiveLaunchFailure(description: "TBD Server --launch did not launch: \(result)")
            }
            let standIn = try #require(CapturedProcess(pid: pid), "the stand-in \(pid) is not running")
            record(standIn)
            let serve = captureServe(parentOf: standIn.pid)
            return Launched(standIn: standIn, serve: serve)
        }

        /// The stand-in's parent, through `sysctl KERN_PROC_PID`'s `e_ppid`,
        /// captured only when it is the built `TBDServer`, so a stand-in that
        /// launchd has adopted can never point teardown at launchd.
        private func captureServe(parentOf pid: pid_t) -> CapturedProcess? {
            guard let parent = LaunchdLiveTests.parentPid(of: pid),
                  let executable = LaunchdLiveTests.executablePath(of: parent),
                  executable == helper.resolvingSymlinksInPath().path,
                  let serve = CapturedProcess(pid: parent) else { return nil }
            record(serve)
            return serve
        }

        private func record(_ process: CapturedProcess) {
            lock.withLock { captured.append(process) }
        }

        /// The pid column `launchctl list` shows for `label`, or nil when it
        /// does not list the label.
        func listedPid(of label: String) async -> String? {
            let list = await launchctl.run(["list"])
            for line in list.output.split(whereSeparator: \.isNewline) {
                let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
                if columns.count >= 3, columns[2] == label { return String(columns[0]) }
            }
            return nil
        }

        /// Polls `launchctl list` until it shows `expected` in the pid column
        /// for `label`. Throws `LiveWaitTimedOut`, with the column the last
        /// probe read, when the shared deadline passes, and
        /// `CancellationError` when the test is cancelled.
        func waitForListedPid(of label: String, toShow expected: String) async throws {
            var last: String?
            let start = ContinuousClock.now
            switch await pollUntilTrue(timeout: TestDeadlines.saturatedPass,
                                       pollInterval: LaunchdLiveTests.pollInterval, {
                last = await self.listedPid(of: label)
                return last == expected
            }) {
            case .satisfied: return
            case .cancelled: throw CancellationError()
            case .timedOut:
                throw LiveWaitTimedOut(what: "launchctl list showing pid column \(expected) for \(label)",
                                       observed: "pid column \(last ?? "<not listed>")",
                                       elapsed: ContinuousClock.now - start)
            }
        }

        /// Polls `launchctl print` until it says the job has no running process,
        /// by the rule `--launch` waits on. Throws as `waitForListedPid` does,
        /// with the last print's output.
        func waitForJobToFinish(target: String) async throws {
            var last: LaunchctlResult?
            let start = ContinuousClock.now
            switch await pollUntilTrue(timeout: TestDeadlines.saturatedPass,
                                       pollInterval: LaunchdLiveTests.pollInterval, {
                let print = await self.launchctl.run(["print", target])
                last = print
                return LaunchCommand.jobHasFinished(print)
            }) {
            case .satisfied: return
            case .cancelled: throw CancellationError()
            case .timedOut:
                throw LiveWaitTimedOut(what: "launchctl print reporting \(target) finished",
                                       observed: last.map { "\($0)" } ?? "no print",
                                       elapsed: ContinuousClock.now - start)
            }
        }

        /// Watches for `window` that launchd does not start the job again: no
        /// new pid file, and no pid in the listing's pid column. Throws
        /// `ObservedTooEarly`, naming what it saw and when, and
        /// `CancellationError` when the test is cancelled.
        func requireNoRestart(of label: String, pidFile: URL, throughout window: Duration) async throws {
            var listed: String?
            var pidFileExists = false
            let start = ContinuousClock.now
            switch await pollUntilTrue(timeout: window, pollInterval: .milliseconds(250), {
                pidFileExists = FileManager.default.fileExists(atPath: pidFile.path)
                listed = await self.listedPid(of: label)
                return pidFileExists || listed.flatMap { Int32($0) } != nil
            }) {
            case .timedOut: return
            case .cancelled: throw CancellationError()
            case .satisfied:
                throw ObservedTooEarly(
                    what: "no restart of \(label) within \(window)",
                    observed: "pid file at \(pidFile.path) \(pidFileExists ? "exists" : "absent"), "
                        + "pid column \(listed ?? "<not listed>")",
                    elapsed: ContinuousClock.now - start)
            }
        }

        /// Kills each captured process that is still the one captured, boots
        /// out the test label, and removes the scratch home.
        func tearDown() async {
            for process in lock.withLock({ captured }) where process.isRunning {
                kill(process.pid, SIGKILL)
            }
            if let label = await launchctl.label {
                _ = await launchctl.run(["bootout", serviceTarget(label)])
            }
            try? FileManager.default.removeItem(at: root)
        }
    }

    struct LiveLaunchFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// A bounded wait for a state that did not arrive.
    struct LiveWaitTimedOut: Error, CustomStringConvertible {
        let what: String
        /// What the last probe saw.
        let observed: String
        let elapsed: Duration
        var description: String {
            "no \(what) within \(TestDeadlines.saturatedPass): the last probe saw \(observed), after \(elapsed)"
        }
    }

    /// An observation window that saw what must not happen in it.
    struct ObservedTooEarly: Error, CustomStringConvertible {
        let what: String
        let observed: String
        let elapsed: Duration
        var description: String { "expected \(what), but saw \(observed) after \(elapsed)" }
    }

    /// Waits, bounded by the shared deadline, until `process` is no longer
    /// the process captured.
    private func requireGone(_ process: CapturedProcess, named name: String,
                             pollInterval: Duration = LaunchdLiveTests.pollInterval) async throws {
        let start = ContinuousClock.now
        switch await pollUntilTrue(timeout: TestDeadlines.saturatedPass, pollInterval: pollInterval, {
            !process.isRunning
        }) {
        case .satisfied: return
        case .cancelled: throw CancellationError()
        case .timedOut:
            throw LiveWaitTimedOut(what: "exit of \(name) \(process.pid)",
                                   observed: "it running, kill(0) \(signalZero(process.pid))",
                                   elapsed: ContinuousClock.now - start)
        }
    }

    /// Watches `processes` for `window` and throws, naming each one gone and
    /// when, if any stops being the process captured.
    private func requireRunning(_ processes: [String: CapturedProcess], throughout window: Duration,
                                after context: String) async throws {
        var gone: [String] = []
        let start = ContinuousClock.now
        switch await pollUntilTrue(timeout: window, pollInterval: LaunchdLiveTests.pollInterval, {
            gone = processes.filter { !$0.value.isRunning }
                .map { "\($0.key) \($0.value.pid) (kill(0) \(signalZero($0.value.pid)))" }
                .sorted()
            return !gone.isEmpty
        }) {
        case .timedOut: return
        case .cancelled: throw CancellationError()
        case .satisfied:
            throw ObservedTooEarly(what: "every process still running \(window) after \(context)",
                                   observed: "gone: \(gone.joined(separator: ", "))",
                                   elapsed: ContinuousClock.now - start)
        }
    }

    /// Runs `body` with a fresh fixture and tears it down whether or not
    /// `body` throws.
    private func withFixture(_ body: (Fixture) async throws -> Void) async throws {
        let fixture = try Fixture()
        do {
            try await body(fixture)
        } catch {
            await fixture.tearDown()
            throw error
        }
        await fixture.tearDown()
    }

    // MARK: - Process and launchd reads

    /// `kinfo_proc.kp_eproc.e_ppid` for `pid`, or nil when the read fails.
    static func parentPid(of pid: pid_t) -> pid_t? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    /// `proc_pidpath` for `pid`, or nil when the pid is gone.
    static func executablePath(of pid: pid_t) -> String? {
        // PROC_PIDPATHINFO_MAXSIZE, which Swift does not import.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The job's `runs = <n>` count from `launchctl print`.
    static func runs(in printOutput: String) -> Int? {
        for line in printOutput.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("runs = ") { return Int(trimmed.dropFirst("runs = ".count)) }
        }
        return nil
    }
}

/// `kill(pid, 0)`: 0 when it succeeds, otherwise the errno it failed with
/// (`ESRCH`, 3, once the process is gone), read before anything can change it.
private func signalZero(_ pid: pid_t) -> Int32 {
    kill(pid, 0) == 0 ? 0 : errno
}
