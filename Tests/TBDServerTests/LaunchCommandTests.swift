import Darwin
import Foundation
import TBDKernel
import Testing
import TestSupport
@testable import TBDServer

/// `--launch` against a scripted launchctl. No test here reaches launchd or
/// spawns a process: every `launchctl` call goes to `FakeLaunchctl`, which
/// plays the part of launchd and of `--job`/`--serve` on `bootstrap`.
@Suite("Launch command", .clockDriven)
struct LaunchCommandTests {
    static let userID: uid_t = 501
    /// `launchctl print gui/<uid>/<label>` on macOS 27 for a loaded job whose
    /// process has exited.
    static let finishedOutput = "\tstate = not running\n\truns = 1\n\tlast exit code = 0\n"
    /// The same for a running job: its own state and pid, then a nested
    /// endpoint section with a `state = ` line of its own.
    static let runningOutput = "\tstate = running\n\truns = 1\n\tpid = 4025\n\t\tstate = active\n"

    /// Plays launchd. On `bootstrap` it records what the job directory looked
    /// like, then does what `--serve` would (or would not) have done.
    actor FakeLaunchctl: LaunchctlRunning {
        enum Bootstrap: Sendable {
            case writePid(pid_t)
            case writeError(String)
            /// Create `claim` as `--serve` would, then report nothing.
            case claimAsServe
            case writeNothing
            /// launchd refuses: status 5, `Input/output error`.
            case refuse
        }

        enum PrintAnswer: Sendable {
            case running
            case finished
        }

        private let bootstrapScript: Bootstrap
        private var printAnswers: [PrintAnswer]
        private let printAnswerAfterScript: PrintAnswer

        private(set) var calls: [[String]] = []
        private(set) var launchDirectory: URL?
        private(set) var directoryModeAtBootstrap: mode_t?
        private(set) var plistModeAtBootstrap: mode_t?
        private(set) var plistAtBootstrap: Data?
        private(set) var claimExistedAtBootout: Bool?

        init(bootstrap: Bootstrap, prints: [PrintAnswer] = [], thenPrint: PrintAnswer = .finished) {
            bootstrapScript = bootstrap
            printAnswers = prints
            printAnswerAfterScript = thenPrint
        }

        var verbs: [String] { calls.map { $0.first ?? "" } }

        func run(_ arguments: [String]) async -> LaunchctlResult {
            calls.append(arguments)
            let ok = LaunchctlResult(status: 0, output: "", errorOutput: "")
            switch arguments.first {
            case "bootstrap":
                guard arguments.count == 3 else { return LaunchctlResult(status: 64, output: "", errorOutput: "usage") }
                let plist = URL(fileURLWithPath: arguments[2])
                let directory = plist.deletingLastPathComponent()
                launchDirectory = directory
                directoryModeAtBootstrap = permissionBits(directory.path)
                plistModeAtBootstrap = permissionBits(plist.path)
                plistAtBootstrap = try? Data(contentsOf: plist)
                switch bootstrapScript {
                case .writePid(let pid):
                    try? LaunchDirectory.writePid(pid, in: directory)
                case .writeError(let reason):
                    try? LaunchDirectory.writeError(reason, in: directory)
                case .claimAsServe:
                    _ = LaunchDirectory.claim(in: directory)
                case .writeNothing:
                    break
                case .refuse:
                    return LaunchctlResult(status: 5, output: "", errorOutput: "Input/output error\n")
                }
                return ok
            case "bootout":
                if let launchDirectory {
                    claimExistedAtBootout = FileManager.default.fileExists(
                        atPath: launchDirectory.appendingPathComponent(LaunchDirectory.claimFileName).path)
                }
                return ok
            case "print":
                let answer = printAnswers.isEmpty ? printAnswerAfterScript : printAnswers.removeFirst()
                switch answer {
                case .running: return LaunchctlResult(status: 0, output: LaunchCommandTests.runningOutput, errorOutput: "")
                case .finished: return LaunchctlResult(status: 0, output: LaunchCommandTests.finishedOutput, errorOutput: "")
                }
            default:
                return LaunchctlResult(status: 64, output: "", errorOutput: "unexpected")
            }
        }
    }

    /// A scratch TBD home. Every path comes from an explicit environment,
    /// never the process's.
    struct Fixture {
        let root: URL
        let environment: [String: String]

        init(helperDirectory: Bool = true, versionDirectory: Bool = true) throws {
            root = URL(fileURLWithPath: fencedScratchRoot(prefix: "tbdsl"), isDirectory: true)
            environment = [
                "TBD_HOME": root.appendingPathComponent("tbd", isDirectory: true).path,
                "PATH": "/usr/bin:/bin",
                "TBD_LAUNCH_FALLBACK_REASON": "stale",
            ]
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if versionDirectory {
                try FileManager.default.createDirectory(at: self.versionDirectory, withIntermediateDirectories: true)
            } else if helperDirectory {
                try FileManager.default.createDirectory(
                    at: KernelPaths.helperDir(environment: environment), withIntermediateDirectories: true)
            }
        }

        var launches: URL { KernelPaths.helperLaunchesDir(environment: environment) }
        var versionDirectory: URL { KernelPaths.helperVersionDir(version: HelperVersion.current, environment: environment) }
        var lastUsed: URL { KernelPaths.helperLastUsedStamp(version: HelperVersion.current, environment: environment) }
        var versionsLock: URL { KernelPaths.helperVersionsLock(environment: environment) }
        var launchEntries: [String] { (try? FileManager.default.contentsOfDirectory(atPath: launches.path)) ?? [] }

        func command(launchctl: FakeLaunchctl, clock: EventDrivenTestClock, disclaimAvailable: Bool = true,
                     bootOutOnSuccess: Bool = true) -> LaunchCommand {
            LaunchCommand(daemonPath: "/acme/TBDDaemon", logPath: "/tmp/tbdd.log", environment: environment,
                          helperExecutable: "/acme/TBD Server.app/Contents/MacOS/TBDServer",
                          processContext: JobPlist.ProcessContext(workingDirectory: "/", umask: 0o022,
                                                                  softFileLimit: 256, hardFileLimit: 10240),
                          userID: LaunchCommandTests.userID, launchctl: launchctl,
                          disclaimAvailable: { disclaimAvailable }, bootOutOnSuccess: bootOutOnSuccess,
                          clock: clock)
        }

        func remove() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    // MARK: - Reading launchctl print

    @Test func jobHasFinishedReadsLaunchctlPrint() {
        #expect(LaunchCommand.jobHasFinished(LaunchctlResult(status: 0, output: Self.finishedOutput, errorOutput: "")))
        #expect(!LaunchCommand.jobHasFinished(LaunchctlResult(status: 0, output: Self.runningOutput, errorOutput: "")))
        #expect(!LaunchCommand.jobHasFinished(LaunchctlResult(status: 113, output: "", errorOutput: "")))
        #expect(!LaunchCommand.jobHasFinished(
            LaunchctlResult(status: 0, output: "\truns = 1\n\tlast exit code = 0\n", errorOutput: "")))
    }

    // MARK: - Success

    @Test func theDaemonsPidIsPrinted() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launchctl = FakeLaunchctl(bootstrap: .writePid(4242))
        let result = await fixture.command(launchctl: launchctl, clock: EventDrivenTestClock()).run()

        #expect(result == .launched(4242))
        let directory = try #require(await launchctl.launchDirectory)
        let plistData = try #require(await launchctl.plistAtBootstrap)
        let plist = try #require(try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any])
        let label = try #require(plist["Label"] as? String)
        let target = "gui/\(Self.userID)/\(label)"
        #expect(await launchctl.calls == [
            ["bootstrap", "gui/\(Self.userID)", directory.appendingPathComponent("job.plist").path],
            ["print", target],
            ["bootout", target],
        ])
        #expect(directory.deletingLastPathComponent().path == fixture.launches.path)
        #expect(label == HelperLaunchJob.daemonLabelPrefix + directory.lastPathComponent)
        #expect(await launchctl.directoryModeAtBootstrap == 0o700)
        #expect(await launchctl.plistModeAtBootstrap == 0o600)
        let environment = plist["EnvironmentVariables"] as? [String: String]
        #expect(environment?["TBD_LAUNCH_MODE"] == "helper")
        #expect(environment?["TBD_LAUNCH_FALLBACK_REASON"] == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        #expect(FileManager.default.fileExists(atPath: fixture.lastUsed.path))
    }

    @Test func aLaunchThatKeepsItsJobNeitherPrintsNorBootsOut() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launchctl = FakeLaunchctl(bootstrap: .writePid(4242))
        let result = await fixture.command(launchctl: launchctl, clock: EventDrivenTestClock(),
                                           bootOutOnSuccess: false).run()

        #expect(result == .launched(4242))
        #expect(await launchctl.verbs == ["bootstrap"])
        #expect(fixture.launchEntries.isEmpty)
    }

    @Test func aRunningJobIsBootedOutOnlyOnceItFinishes() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launchctl = FakeLaunchctl(bootstrap: .writePid(4242), prints: [.running, .running, .finished])
        let clock = EventDrivenTestClock()
        let command = fixture.command(launchctl: launchctl, clock: clock)
        let launch = Task { await command.run() }
        defer { launch.cancel() }

        // Each poll: the 2 s deadline plus the loop's 20 ms sleep.
        try await clock.requireSleepersArmed(count: 2)
        await clock.advance(by: LaunchCommand.pollInterval)
        try await clock.requireSleepersArmed(count: 2)
        await clock.advance(by: LaunchCommand.pollInterval)

        #expect(await launch.value == .launched(4242))
        #expect(await launchctl.verbs == ["bootstrap", "print", "print", "print", "bootout"])
        #expect(fixture.launchEntries.isEmpty)
    }

    @Test func aJobStillRunningAtTheDeadlineIsLeftRegistered() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launchctl = FakeLaunchctl(bootstrap: .writePid(4242), thenPrint: .running)
        let clock = EventDrivenTestClock()
        let command = fixture.command(launchctl: launchctl, clock: clock)
        let launch = Task { await command.run() }
        defer { launch.cancel() }

        try await clock.requireSleepersArmed(count: 2)
        await clock.advance(by: LaunchCommand.jobFinishWait)

        #expect(await launch.value == .launched(4242))
        let verbs = await launchctl.verbs
        #expect(verbs.first == "bootstrap")
        #expect(verbs.contains("print"))
        #expect(!verbs.contains("bootout"))
        #expect(fixture.launchEntries.isEmpty)
    }

    // MARK: - Failing before a job exists

    @Test func aMissingVersionDirectoryFails() async throws {
        let fixture = try Fixture(versionDirectory: false)
        defer { fixture.remove() }
        let launchctl = FakeLaunchctl(bootstrap: .writePid(4242))
        let result = await fixture.command(launchctl: launchctl, clock: EventDrivenTestClock()).run()

        #expect(result == .failed("the helper version directory is gone"))
        #expect(await launchctl.calls.isEmpty)
        #expect(fixture.launchEntries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.versionDirectory.path))
    }

    @Test func aMissingHelperDirectoryFailsTheSameWay() async throws {
        let fixture = try Fixture(helperDirectory: false, versionDirectory: false)
        defer { fixture.remove() }
        let launchctl = FakeLaunchctl(bootstrap: .writePid(4242))
        let result = await fixture.command(launchctl: launchctl, clock: EventDrivenTestClock()).run()

        #expect(result == .failed("the helper version directory is gone"))
        #expect(await launchctl.calls.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: KernelPaths.helperDir(environment: fixture.environment).path))
    }

    @Test func aMissingDisclaimSymbolFails() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launchctl = FakeLaunchctl(bootstrap: .writePid(4242))
        let result = await fixture.command(launchctl: launchctl, clock: EventDrivenTestClock(),
                                           disclaimAvailable: false).run()

        #expect(result == .failed("responsibility_spawnattrs_setdisclaim is unavailable"))
        #expect(await launchctl.calls.isEmpty)
        #expect(fixture.launchEntries.isEmpty)
        // Checked before anything is created, the versions lock included.
        #expect(!FileManager.default.fileExists(atPath: fixture.versionsLock.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.lastUsed.path))
    }

    // MARK: - Failing after the job is submitted

    @Test func aRefusedBootstrapFails() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launchctl = FakeLaunchctl(bootstrap: .refuse)
        let result = await fixture.command(launchctl: launchctl, clock: EventDrivenTestClock()).run()

        #expect(result == .failed("launchctl bootstrap failed (exit 5): Input/output error"))
        #expect(await launchctl.verbs == ["bootstrap", "bootout"])
        #expect(fixture.launchEntries.isEmpty)
    }

    @Test func aSpawnErrorFails() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let reason = "posix_spawn /acme/TBDDaemon failed: No such file or directory"
        let launchctl = FakeLaunchctl(bootstrap: .writeError(reason))
        let result = await fixture.command(launchctl: launchctl, clock: EventDrivenTestClock()).run()

        #expect(result == .failed(reason))
        #expect(await launchctl.verbs == ["bootstrap", "bootout"])
        #expect(fixture.launchEntries.isEmpty)
    }

    @Test func aMissedDeadlineTakesTheClaimAndFails() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launchctl = FakeLaunchctl(bootstrap: .writeNothing)
        let clock = EventDrivenTestClock()
        let command = fixture.command(launchctl: launchctl, clock: clock)
        let launch = Task { await command.run() }
        defer { launch.cancel() }

        // The 5 s deadline plus the poll's 20 ms sleep.
        try await clock.requireSleepersArmed(count: 2)
        await clock.advance(by: .seconds(5))

        #expect(await launch.value == .failed("the daemon's pid did not arrive within 5 seconds"))
        #expect(await launchctl.claimExistedAtBootout == true)
        #expect(await launchctl.verbs == ["bootstrap", "bootout"])
        #expect(fixture.launchEntries.isEmpty)
    }

    @Test func aClaimHeldByServeWaitsForItsPid() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launchctl = FakeLaunchctl(bootstrap: .claimAsServe)
        let clock = EventDrivenTestClock()
        let command = fixture.command(launchctl: launchctl, clock: clock)
        let launch = Task { await command.run() }
        defer { launch.cancel() }

        try await clock.requireSleepersArmed(count: 2)
        await clock.advance(by: .seconds(5))
        // Phase two: the further 5 s plus the poll's 20 ms sleep.
        try await clock.requireSleepersArmed(count: 2)
        let directory = try #require(await launchctl.launchDirectory)
        try LaunchDirectory.writePid(4242, in: directory)
        await clock.advance(by: .milliseconds(20))

        #expect(await launch.value == .launched(4242))
        #expect(await launchctl.verbs == ["bootstrap", "print", "bootout"])
        #expect(fixture.launchEntries.isEmpty)
    }

    @Test func aClaimHeldByServeThatReportsAnErrorFails() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launchctl = FakeLaunchctl(bootstrap: .claimAsServe)
        let clock = EventDrivenTestClock()
        let command = fixture.command(launchctl: launchctl, clock: clock)
        let launch = Task { await command.run() }
        defer { launch.cancel() }

        try await clock.requireSleepersArmed(count: 2)
        await clock.advance(by: .seconds(5))
        try await clock.requireSleepersArmed(count: 2)
        let directory = try #require(await launchctl.launchDirectory)
        try LaunchDirectory.writeError("posix_spawn failed", in: directory)
        await clock.advance(by: .milliseconds(20))

        #expect(await launch.value == .failed("posix_spawn failed"))
        #expect(await launchctl.verbs == ["bootstrap", "bootout"])
        #expect(fixture.launchEntries.isEmpty)
    }

    @Test func aClaimHeldByServeThatNeverReportsFails() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let launchctl = FakeLaunchctl(bootstrap: .claimAsServe)
        let clock = EventDrivenTestClock()
        let command = fixture.command(launchctl: launchctl, clock: clock)
        let launch = Task { await command.run() }
        defer { launch.cancel() }

        try await clock.requireSleepersArmed(count: 2)
        await clock.advance(by: .seconds(5))
        try await clock.requireSleepersArmed(count: 2)
        await clock.advance(by: .seconds(5))

        #expect(await launch.value
            == .failed("TBD Server claimed the launch but reported no result within a further 5 seconds"))
        #expect(await launchctl.claimExistedAtBootout == true)
        #expect(await launchctl.verbs == ["bootstrap", "bootout"])
        #expect(fixture.launchEntries.isEmpty)
    }
}
