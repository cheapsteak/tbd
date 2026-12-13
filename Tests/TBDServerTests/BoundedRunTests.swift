import Darwin
import Foundation
@testable import TBDKernel
import Testing
import TestSupport

/// The kernel's bounded child run, which TBD Server's `launchctl` calls go
/// through, against real `/bin/sh` children.
///
/// Tier 2: real children and a real scratch directory, with the limit on an
/// `EventDrivenTestClock`, so a kill comes from a virtual advance or a
/// cancellation and the child's own sleep never races anything.
@Suite("Bounded child run", .clockDriven)
struct BoundedRunTests {
    struct ChildNeverStarted: Error, CustomStringConvertible {
        let pidPath: String
        var description: String { "the child never wrote \(pidPath) within \(TestDeadlines.saturatedPass)" }
    }

    /// A scratch directory and a script that records its pid there, then
    /// sleeps far past any budget the test waits on.
    struct SleepingChild {
        let root: String
        let script: String
        let pidPath: String

        init() throws {
            root = fencedScratchRoot(prefix: "tbdbr")
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            script = root + "/child"
            pidPath = root + "/pid"
            try """
            #!/bin/sh
            echo $$ > "$(dirname "$0")/pid.tmp"
            mv "$(dirname "$0")/pid.tmp" "$(dirname "$0")/pid"
            exec sleep 300
            """.write(toFile: script, atomically: true, encoding: .utf8)
            #expect(chmod(script, 0o755) == 0)
        }

        /// The child's pid, once it has written it.
        func pid() async throws -> pid_t {
            switch await pollUntilTrue(timeout: TestDeadlines.saturatedPass, {
                FileManager.default.fileExists(atPath: pidPath)
            }) {
            case .satisfied: break
            case .cancelled: throw CancellationError()
            case .timedOut: throw ChildNeverStarted(pidPath: pidPath)
            }
            let text = try String(contentsOfFile: pidPath, encoding: .utf8)
            return try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        func remove() {
            try? FileManager.default.removeItem(atPath: root)
        }
    }

    @Test func aChildThatExitsReportsItsStatusAndStreams() async {
        let outcome = await BoundedRun.run(
            executable: "/bin/sh", arguments: ["-c", "echo out; echo err >&2; exit 3"],
            limit: .seconds(5), clock: EventDrivenTestClock())
        #expect(outcome == .exited(status: 3, output: "out\n", errorOutput: "err\n"))
    }

    @Test func aMissingExecutableIsASpawnFailure() async {
        let outcome = await BoundedRun.run(
            executable: "/nonexistent/acme", arguments: [], limit: .seconds(5), clock: EventDrivenTestClock())
        guard case .spawnFailed = outcome else {
            Issue.record("expected a spawn failure, got \(outcome)")
            return
        }
    }

    @Test func aChildStillRunningAtTheLimitIsKilled() async throws {
        let child = try SleepingChild()
        defer { child.remove() }
        let clock = EventDrivenTestClock()
        async let outcome = BoundedRun.run(executable: child.script, arguments: [], limit: .seconds(2), clock: clock)

        let pid = try await child.pid()
        // The limit's sleeper arms in a child task of the run's race, not one
        // hop from this body, so the arming wait takes the saturated-pass
        // budget.
        try await clock.requireAdvanceWhenArmed(by: .seconds(2), timeout: TestDeadlines.saturatedPass)

        #expect(await outcome == .cutOff)
        // The run returns only once the child has exited.
        #expect(kill(pid, 0) != 0)
    }

    @Test func aCancelledCallerKillsTheChild() async throws {
        let child = try SleepingChild()
        defer { child.remove() }
        let clock = EventDrivenTestClock()
        let run = Task {
            await BoundedRun.run(executable: child.script, arguments: [], limit: .seconds(2), clock: clock)
        }

        let pid: pid_t
        do {
            pid = try await child.pid()
            try await clock.requireSleeperArmed(timeout: TestDeadlines.saturatedPass)
        } catch {
            // The run is an unstructured task nothing else ends, and its
            // virtual limit is never advanced: cancelling it is what kills the
            // child, and awaiting it is what waits for that.
            run.cancel()
            _ = await run.value
            throw error
        }
        run.cancel()

        #expect(await run.value == .cutOff)
        #expect(kill(pid, 0) != 0)
    }

    @Test func systemLaunchctlReportsAKilledRunAsCutOff() async throws {
        let child = try SleepingChild()
        defer { child.remove() }
        let clock = EventDrivenTestClock()
        let launchctl = SystemLaunchctl(executable: child.script, timeout: .seconds(2), clock: clock)
        async let result = launchctl.run(["print", "gui/501/com.acme.job"])

        _ = try await child.pid()
        try await clock.requireAdvanceWhenArmed(by: .seconds(2), timeout: TestDeadlines.saturatedPass)

        let finished = await result
        #expect(finished == LaunchctlResult(status: LaunchctlResult.cutOffStatus, output: "",
                                            errorOutput: "did not finish within 2 seconds"))
        #expect(finished.wasCutOff)
    }

    @Test func systemLaunchctlPassesAnExitThrough() async {
        let launchctl = SystemLaunchctl(executable: "/bin/sh", timeout: .seconds(2), clock: EventDrivenTestClock())
        let result = await launchctl.run(["-c", "echo state = not running; exit 0"])
        #expect(result == LaunchctlResult(status: 0, output: "state = not running\n", errorOutput: ""))
        #expect(!result.wasCutOff)
    }
}
