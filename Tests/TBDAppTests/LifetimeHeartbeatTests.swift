import Dispatch
import Foundation
import os
import TestSupport
import Testing

@testable import TBDApp

/// `LifetimeHeartbeat` keeps the activation-policy query, which can take
/// seconds to answer, away from the main thread that ticks it.
///
/// The tests run on the main actor because the production timer does. They wait
/// for each emitted line through a `FireRecorder`, so no test sleeps to let the
/// queue catch up.
@MainActor
@Suite("Lifetime heartbeat", .fastPassBounded)
struct LifetimeHeartbeatTests {
    /// Stands in for the policy query: its first call blocks until `release()`,
    /// and call N answers N.
    private final class HeldQuery: Sendable {
        private let gate = DispatchSemaphore(value: 0)
        private let started = OSAllocatedUnfairLock(initialState: 0)

        var callCount: Int { started.withLock { $0 } }

        func release() { gate.signal() }

        func callAsFunction() -> Int {
            let call = started.withLock { count in
                count += 1
                return count
            }
            if call == 1 {
                gate.waitForGate("the heartbeat's first policy query")
            }
            return call
        }
    }

    private static func state(windows: Int) -> LifetimeHeartbeat.WindowState {
        LifetimeHeartbeat.WindowState(windows: windows, active: true, keyWindow: false)
    }

    private static func line(policy: Int?, windows: Int) -> LifetimeHeartbeat.Line {
        LifetimeHeartbeat.Line(policy: policy, state: state(windows: windows))
    }

    @Test("the policy query runs off the main thread")
    func queryRunsOffTheMainThread() async {
        let lines = FireRecorder<LifetimeHeartbeat.Line>()
        let heartbeat = LifetimeHeartbeat(
            queryPolicy: { Thread.isMainThread ? 1 : 0 },
            emit: { lines.record($0) }
        )

        heartbeat.tick(Self.state(windows: 2))

        #expect(await lines.next() == Self.line(policy: 0, windows: 2))
    }

    @Test("ticks during an unanswered query return, log pending and start no query")
    func unansweredQueryDoesNotBlockOrPileUp() async {
        let query = HeldQuery()
        let lines = FireRecorder<LifetimeHeartbeat.Line>()
        let heartbeat = LifetimeHeartbeat(
            queryPolicy: { query() },
            emit: { lines.record($0) }
        )

        // The query is released only after all three ticks have returned, so a
        // tick that waited for it would hold the gate until it expires, and that
        // records an issue.
        heartbeat.tick(Self.state(windows: 1))
        heartbeat.tick(Self.state(windows: 2))
        heartbeat.tick(Self.state(windows: 3))
        query.release()

        #expect(await lines.next() == Self.line(policy: nil, windows: 2))
        #expect(await lines.next() == Self.line(policy: nil, windows: 3))
        #expect(await lines.next() == Self.line(policy: 1, windows: 1))

        // The fourth tick's query is the second call. The queue is serial, so
        // any query the pending ticks had started would have run before it.
        heartbeat.tick(Self.state(windows: 4))
        #expect(await lines.next() == Self.line(policy: 2, windows: 4))
        #expect(query.callCount == 2)
    }
}
