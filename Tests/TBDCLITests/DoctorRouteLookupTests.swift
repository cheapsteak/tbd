import Darwin
import Foundation
import Testing
@testable import TBDCLI
import TestSupport

/// `tbd doctor sessions`' route lookup against stand-ins for `/sbin/route`.
///
/// Tier 2: real `/bin/sh` children in a scratch directory, with the lookup's
/// limit on an `EventDrivenTestClock`, so a kill comes from a virtual advance
/// and the child's own sleep never races anything.
@Suite("doctor sessions route lookup", .clockDriven)
struct DoctorRouteLookupTests {
    struct StandInNeverStarted: Error, CustomStringConvertible {
        let pidPath: String
        var description: String { "the stand-in never wrote \(pidPath) within \(TestDeadlines.saturatedPass)" }
    }

    /// A scratch directory holding a stand-in `route` built from `body`. The
    /// stand-in records its pid there before it runs `body`.
    struct StandIn {
        let root: String
        let executable: String
        let pidPath: String

        init(_ body: String) throws {
            root = fencedScratchRoot(prefix: "tbdrt")
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            executable = root + "/route"
            pidPath = root + "/pid"
            try """
            #!/bin/sh
            echo $$ > "$(dirname "$0")/pid.tmp"
            mv "$(dirname "$0")/pid.tmp" "$(dirname "$0")/pid"
            \(body)
            """.write(toFile: executable, atomically: true, encoding: .utf8)
            #expect(chmod(executable, 0o755) == 0)
        }

        /// The stand-in's pid, once it has written it.
        func pid() async throws -> pid_t {
            switch await pollUntilTrue(timeout: TestDeadlines.saturatedPass, {
                FileManager.default.fileExists(atPath: pidPath)
            }) {
            case .satisfied: break
            case .cancelled: throw CancellationError()
            case .timedOut: throw StandInNeverStarted(pidPath: pidPath)
            }
            let text = try String(contentsOfFile: pidPath, encoding: .utf8)
            return try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        func remove() {
            try? FileManager.default.removeItem(atPath: root)
        }
    }

    /// A `route` that never answers is killed at the lookup's 5-second limit,
    /// and doctor reads the cut-off as a lookup that failed, with its reason,
    /// rather than waiting on it.
    @Test func aRouteThatNeverFinishesIsKilledAtTheLimit() async throws {
        let route = try StandIn("exec sleep \(TestDeadlines.outlivingChildSeconds)")
        defer { route.remove() }
        let clock = EventDrivenTestClock()
        async let lookup = SystemSessionsProbes.routeLookup(executable: route.executable, clock: clock)

        let pid = try await route.pid()
        // The limit's sleeper arms in a child task of `BoundedRun`'s race, not
        // one hop from this body, so the arming wait takes the saturated-pass
        // budget.
        try await clock.requireAdvanceWhenArmed(by: .seconds(5), timeout: TestDeadlines.saturatedPass)

        let reason = "/sbin/route did not finish within 5 seconds"
        let result = await lookup
        #expect(result == .failed(reason))
        // The lookup returns only once the stand-in has exited.
        #expect(kill(pid, 0) != 0)

        let access = SystemSessionsProbes.localNetwork(route: result, connect: { _ in .connected })
        #expect(access == .lookupFailed(reason))
        let text = SessionsDiagnosisReport.render(SessionsDiagnosis(
            launchMode: nil, fallbackReason: nil, helperVersion: nil, daemon: nil, holders: [],
            responsibleProcess: nil, folders: [], localNetwork: access, insideTBDSession: false))
        #expect(text.contains("Local network: unknown (the default route could not be read: \(reason))"))
    }

    /// A `route` that finishes inside the limit is read from both of its
    /// streams and its status.
    @Test func aRouteThatFinishesIsReadFromItsStreams() async throws {
        let missing = try StandIn("echo 'route: writing to routing socket: not in table' >&2")
        defer { missing.remove() }
        #expect(await SystemSessionsProbes.routeLookup(executable: missing.executable, clock: EventDrivenTestClock())
            == .noDefaultRoute)

        let found = try StandIn("echo '    gateway: 10.0.0.1'")
        defer { found.remove() }
        #expect(await SystemSessionsProbes.routeLookup(executable: found.executable, clock: EventDrivenTestClock())
            == .output("    gateway: 10.0.0.1\n"))

        let socketFailure = try StandIn("echo 'route: socket: Operation not permitted' >&2; exit 71")
        defer { socketFailure.remove() }
        #expect(await SystemSessionsProbes.routeLookup(
            executable: socketFailure.executable, clock: EventDrivenTestClock())
            == .failed("/sbin/route exited 71: route: socket: Operation not permitted"))
    }

    @Test func aRouteThatCannotRunIsAFailedLookup() async {
        let result = await SystemSessionsProbes.routeLookup(
            executable: "/nonexistent/acme-route", clock: EventDrivenTestClock())
        guard case .failed(let reason) = result, reason.hasPrefix("/sbin/route could not run: ") else {
            Issue.record("expected a lookup that could not run, got \(result)")
            return
        }
    }
}
