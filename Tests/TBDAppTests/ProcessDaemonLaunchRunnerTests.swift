import Darwin
import Foundation
import TBDShared
import Testing

@testable import TBDApp
import TestSupport

/// The real runner's `--launch-mode` probe against a stand-in for a daemon
/// binary from before `--launch-mode`: one that ignores the arguments and
/// starts serving. The probe has to run it fenced, kill it at the limit, and
/// leave nothing behind.
///
/// Tier 2: a real `/bin/sh` child and a real fence directory, with the limit
/// on an `EventDrivenTestClock`, so the kill comes from a virtual advance and
/// the child's own sleep never races anything.
@Suite("The real daemon launch runner", .clockDriven)
struct ProcessDaemonLaunchRunnerTests {

    struct ProbeChildNeverStarted: Error, CustomStringConvertible {
        let envPath: String
        let elapsed: Duration
        var description: String {
            "the stand-in daemon had not written \(envPath) after \(elapsed) "
                + "(budget \(TestDeadlines.saturatedPass))"
        }
    }

    struct ProbeChildOutlivedTheLimit: Error, CustomStringConvertible {
        let pid: Int32
        let elapsed: Duration
        var description: String {
            "pid \(pid), the probe killed at its limit, still ran after \(elapsed) "
                + "(budget \(TestDeadlines.saturatedPass))"
        }
    }

    @Test("a probe that never answers runs in a short fence, is killed at its limit, and leaves no fence")
    func theProbeFenceIsShortAndRemoved() async throws {
        let root = fencedScratchRoot(prefix: "tbdlr")
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }

        // Records its environment and pid beside itself, then serves forever
        // as far as the probe can tell. The pid goes first and the environment
        // lands by rename, so a visible env file means both are complete. The
        // sleep outlasts the saturated-pass budget of the wait for its pid to
        // go, so only the probe's kill can satisfy that wait.
        let script = root + "/tbdd"
        let envPath = root + "/env"
        let pidPath = root + "/pid"
        try """
        #!/bin/sh
        here=$(dirname "$0")
        echo $$ > "$here/pid"
        env > "$here/env.tmp"
        mv "$here/env.tmp" "$here/env"
        exec sleep 300
        """.write(toFile: script, atomically: true, encoding: .utf8)
        #expect(chmod(script, 0o755) == 0)

        let clock = EventDrivenTestClock()
        let runner = ProcessDaemonLaunchRunner(
            fenceParent: root,
            baseEnvironment: {
                ["PATH": "/usr/bin:/bin", "TBD_HANDOVER_FROM_PID": "77",
                 "TBD_MOD_SOCKET_PATH": "/tmp/acme-mod.sock"]
            },
            clock: clock)
        async let probed = runner.launchModeOutput(
            daemonPath: script, home: "/tmp/acme home", limit: DaemonLaunchMode.probeTimeLimit)

        let startWait = ContinuousClock.now
        switch await pollUntilTrue(timeout: TestDeadlines.saturatedPass, {
            FileManager.default.fileExists(atPath: envPath)
        }) {
        case .satisfied: break
        case .cancelled: return
        case .timedOut: throw ProbeChildNeverStarted(envPath: envPath, elapsed: ContinuousClock.now - startWait)
        }
        // The limit's sleeper arms in a child task of the runner's race, not
        // one hop from this body, so the arming wait takes the saturated-pass
        // budget.
        try await clock.requireAdvanceWhenArmed(by: .seconds(5), timeout: TestDeadlines.saturatedPass)
        let output = await probed
        #expect(output == nil)

        let recorded = Self.environment(in: try String(contentsOfFile: envPath, encoding: .utf8))
        let fence = try #require(recorded["HOME"])
        #expect((fence as NSString).deletingLastPathComponent == root)
        #expect((fence as NSString).lastPathComponent.hasPrefix("tbd-probe."))
        #expect(recorded["CFFIXED_USER_HOME"] == fence)
        #expect(recorded["TBD_HOME"] == fence + "/tbd")
        let socketPath = try #require(recorded["TBD_SOCKET_PATH"])
        #expect(socketPath == fence + "/s")
        #expect(socketPath.utf8.count < 104)
        let modSocketPath = try #require(recorded["TBD_MOD_SOCKET_PATH"])
        #expect(modSocketPath == fence + "/m")
        #expect(modSocketPath.utf8.count < 104)
        #expect(recorded["TBD_HANDOVER_FROM_PID"] == nil)

        let pidText = try String(contentsOfFile: pidPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try #require(Int32(pidText))
        let exitWait = ContinuousClock.now
        switch await pollUntilTrue(timeout: TestDeadlines.saturatedPass, { kill(pid, 0) != 0 }) {
        case .satisfied: break
        case .cancelled: return
        case .timedOut: throw ProbeChildOutlivedTheLimit(pid: pid, elapsed: ContinuousClock.now - exitWait)
        }

        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root)
            .filter { $0.hasPrefix("tbd-probe.") }
        #expect(leftovers.isEmpty)
    }

    /// `env` output as a dictionary. Every value the test reads is one line.
    private static func environment(in text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(separator: "\n") {
            guard let equals = line.firstIndex(of: "=") else { continue }
            result[String(line[..<equals])] = String(line[line.index(after: equals)...])
        }
        return result
    }
}
