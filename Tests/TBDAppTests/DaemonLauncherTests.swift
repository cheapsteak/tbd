import Foundation
import Testing

@testable import TBDApp

/// The app's daemon auto-start: `DaemonLauncher` asks the daemon binary how
/// to launch it, then launches it directly, through TBD Server, or directly
/// with the reason TBD Server could not. Driven against `FakeLaunchRunner`,
/// which answers each question as the test scripts it and records what it was
/// asked. Tier 1: no process is started.
@Suite("The app's daemon auto-start")
struct DaemonLauncherTests {
    static let home = "/tmp/acme home"
    static let daemon = "/opt/acme/TBDDaemon"
    static let helper = "/tmp/acme home/helper/1/TBD Server.app/Contents/MacOS/TBDServer"

    @Test("a daemon that says direct is launched directly, with no fallback reason")
    func directModeLaunchesDirectly() async {
        let runner = FakeLaunchRunner(modeOutput: "direct\n", directPid: 101)
        let outcome = await DaemonLauncher(runner: runner, home: Self.home).launch(daemonPath: Self.daemon)

        #expect(outcome == .direct(pid: 101))
        #expect(runner.directCalls == [.init(daemonPath: Self.daemon, fallbackReason: nil)])
        #expect(runner.helperCalls.isEmpty)
    }

    @Test("a daemon that names TBD Server is launched through it, and the pid it prints is the daemon's")
    func helperModeLaunchesThroughTheHelper() async {
        let runner = FakeLaunchRunner(
            modeOutput: "helper \(Self.helper)\n", executable: true,
            helperRun: HelperLaunchRun(status: 0, output: "4242\n", errorOutput: ""))
        let outcome = await DaemonLauncher(runner: runner, home: Self.home).launch(daemonPath: Self.daemon)

        #expect(outcome == .helper(pid: 4242))
        #expect(runner.probes == [.init(daemonPath: Self.daemon, home: Self.home, limit: .seconds(5))])
        #expect(runner.executableChecks == [Self.helper])
        #expect(runner.helperCalls == [.init(
            helperPath: Self.helper, daemonPath: Self.daemon, logPath: "/dev/null", limit: .seconds(15))])
        #expect(runner.directCalls.isEmpty)
    }

    @Test("a helper that is not installed falls back to a direct launch that says so")
    func aMissingHelperFallsBack() async {
        let runner = FakeLaunchRunner(modeOutput: "helper \(Self.helper)\n", executable: false, directPid: 202)
        let outcome = await DaemonLauncher(runner: runner, home: Self.home).launch(daemonPath: Self.daemon)

        let reason = "no helper at \(Self.helper)"
        #expect(outcome == .fallback(pid: 202, reason: reason))
        #expect(runner.directCalls == [.init(daemonPath: Self.daemon, fallbackReason: reason)])
        #expect(runner.helperCalls.isEmpty)
    }

    struct HelperFailure: Sendable, CustomTestStringConvertible {
        let run: HelperLaunchRun
        let reason: String
        var testDescription: String { reason }
    }

    /// The reasons are the shell launcher's, word for word
    /// (`launch_daemon_for_handover` in `scripts/restart-bundle-lib.sh`), so
    /// `TBD_LAUNCH_FALLBACK_REASON` reads the same whoever launched.
    static let helperFailures: [HelperFailure] = [
        HelperFailure(
            run: HelperLaunchRun(status: 1, output: "", errorOutput: "TBDServer: launchctl bootstrap failed (exit 5): x"),
            reason: "launchctl bootstrap failed (exit 5): x"),
        HelperFailure(
            run: HelperLaunchRun(status: 0, output: "nope", errorOutput: ""),
            reason: "TBD Server printed no pid"),
        HelperFailure(
            run: HelperLaunchRun(status: nil, output: "", errorOutput: ""),
            reason: "TBD Server did not finish within 15s"),
    ]

    @Test("a helper launch that fails falls back to a direct launch carrying the shell's reason",
          arguments: helperFailures)
    func aFailedHelperLaunchFallsBack(_ failure: HelperFailure) async {
        let runner = FakeLaunchRunner(
            modeOutput: "helper \(Self.helper)\n", executable: true, helperRun: failure.run, directPid: 303)
        let outcome = await DaemonLauncher(runner: runner, home: Self.home).launch(daemonPath: Self.daemon)

        #expect(outcome == .fallback(pid: 303, reason: failure.reason))
        #expect(runner.helperCalls.count == 1)
        #expect(runner.directCalls == [.init(daemonPath: Self.daemon, fallbackReason: failure.reason)])
    }

    /// nil is a probe that failed or was cut off; the other two are answers
    /// `DaemonLaunchMode(outputLine:)` does not accept.
    @Test("a launch mode that is missing or unreadable reads as direct",
          arguments: [String?.none, "banana", "helper /x\nlog line"])
    func launchModeThatTimesOutReadsAsDirect(_ modeOutput: String?) async {
        let runner = FakeLaunchRunner(modeOutput: modeOutput, executable: true, directPid: 404)
        let outcome = await DaemonLauncher(runner: runner, home: Self.home).launch(daemonPath: Self.daemon)

        #expect(outcome == .direct(pid: 404))
        #expect(runner.directCalls == [.init(daemonPath: Self.daemon, fallbackReason: nil)])
        #expect(runner.executableChecks.isEmpty)
        #expect(runner.helperCalls.isEmpty)
    }

    @Test("a direct launch that throws is a failure, not a launch")
    func aDirectLaunchThatThrowsIsAFailure() async {
        let runner = FakeLaunchRunner(modeOutput: "direct\n", directError: SpawnRefused())
        let outcome = await DaemonLauncher(runner: runner, home: Self.home).launch(daemonPath: Self.daemon)

        guard case .failed(let message) = outcome else {
            Issue.record("expected .failed, got \(outcome)")
            return
        }
        #expect(message.contains(SpawnRefused.text))
        #expect(runner.directCalls.count == 1)
    }
}

private struct SpawnRefused: LocalizedError {
    static let text = "acme spawn refused"
    var errorDescription: String? { Self.text }
}

/// A `DaemonLaunchRunning` that answers as scripted and records every call.
private final class FakeLaunchRunner: DaemonLaunchRunning, @unchecked Sendable {
    struct Probe: Equatable {
        let daemonPath: String
        let home: String
        let limit: Duration
    }

    struct HelperCall: Equatable {
        let helperPath: String
        let daemonPath: String
        let logPath: String
        let limit: Duration
    }

    struct DirectCall: Equatable {
        let daemonPath: String
        let fallbackReason: String?
    }

    private let modeOutput: String?
    private let executable: Bool
    private let helperRun: HelperLaunchRun
    private let directPid: Int32
    private let directError: (any Error)?

    private let lock = NSLock()
    private var recordedProbes: [Probe] = []
    private var recordedExecutableChecks: [String] = []
    private var recordedHelperCalls: [HelperCall] = []
    private var recordedDirectCalls: [DirectCall] = []

    init(modeOutput: String?, executable: Bool = false,
         helperRun: HelperLaunchRun = HelperLaunchRun(status: 0, output: "", errorOutput: ""),
         directPid: Int32 = 99, directError: (any Error)? = nil) {
        self.modeOutput = modeOutput
        self.executable = executable
        self.helperRun = helperRun
        self.directPid = directPid
        self.directError = directError
    }

    var probes: [Probe] { lock.withLock { recordedProbes } }
    var executableChecks: [String] { lock.withLock { recordedExecutableChecks } }
    var helperCalls: [HelperCall] { lock.withLock { recordedHelperCalls } }
    var directCalls: [DirectCall] { lock.withLock { recordedDirectCalls } }

    func launchModeOutput(daemonPath: String, home: String, limit: Duration) async -> String? {
        lock.withLock { recordedProbes.append(Probe(daemonPath: daemonPath, home: home, limit: limit)) }
        return modeOutput
    }

    func isExecutableFile(atPath path: String) -> Bool {
        lock.withLock { recordedExecutableChecks.append(path) }
        return executable
    }

    func runHelperLaunch(helperPath: String, daemonPath: String, logPath: String,
                         limit: Duration) async -> HelperLaunchRun {
        lock.withLock {
            recordedHelperCalls.append(HelperCall(
                helperPath: helperPath, daemonPath: daemonPath, logPath: logPath, limit: limit))
        }
        return helperRun
    }

    func launchDirect(daemonPath: String, fallbackReason: String?) throws -> Int32 {
        lock.withLock { recordedDirectCalls.append(DirectCall(daemonPath: daemonPath, fallbackReason: fallbackReason)) }
        if let directError { throw directError }
        return directPid
    }
}
