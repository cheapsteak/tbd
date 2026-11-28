import Foundation
import Testing
import TestSupport
@testable import TBDServer

/// How long `--serve` stays: until a coalition listing finds nothing in its
/// coalition but itself. Driven on a virtual clock against a scripted lister,
/// so no process is listed and no real time passes.
@Suite("Serve lifetime", .clockDriven)
struct ServeLifetimeTests {
    /// Answers each listing from a script, in order, and counts the listings.
    final class ScriptedLister: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [Int?]
        private var listings = 0

        init(_ answers: [Int?]) {
            self.answers = answers
        }

        /// How many times `--serve` has listed its coalition.
        var calls: Int { lock.withLock { listings } }

        func next() -> Int? {
            let (answer, exhausted): (Int?, Bool) = lock.withLock {
                listings += 1
                guard !answers.isEmpty else { return (nil, true) }
                return (answers.removeFirst(), false)
            }
            if exhausted {
                Issue.record("the coalition was listed more often than the test scripted")
            }
            return answer
        }
    }

    @Test func staysWhileAnotherMemberRemains() async throws {
        let lister = ScriptedLister([2, 1, 0])
        let clock = EventDrivenTestClock()
        let recorder = FireRecorder<Bool>()
        let lifetime = ServeLifetime(otherMembers: { lister.next() }, clock: clock)
        let waiting = Task {
            await lifetime.waitUntilAlone()
            recorder.record(true)
        }
        defer { waiting.cancel() }

        try await clock.requireAdvanceWhenArmed(by: .seconds(30))
        #expect(recorder.values.isEmpty)
        // Armed again: the first listing, 2, kept it.
        try await clock.requireAdvanceWhenArmed(by: .seconds(30))
        #expect(recorder.values.isEmpty)
        // Armed again: the second listing, 1, kept it too.
        try await clock.requireAdvanceWhenArmed(by: .seconds(30))

        #expect(await recorder.next() == true)
        #expect(lister.calls == 3)
    }

    @Test func exitsWhenAlone() async throws {
        let lister = ScriptedLister([0])
        let clock = EventDrivenTestClock()
        let recorder = FireRecorder<Bool>()
        let lifetime = ServeLifetime(otherMembers: { lister.next() }, clock: clock)
        let waiting = Task {
            await lifetime.waitUntilAlone()
            recorder.record(true)
        }
        defer { waiting.cancel() }

        // `--serve` never decides before the first interval: it is asleep,
        // and has neither listed its coalition nor returned.
        try await clock.requireSleeperArmed()
        #expect(lister.calls == 0)
        #expect(recorder.values.isEmpty)
        await clock.advance(by: .seconds(30))

        #expect(await recorder.next() == true)
        #expect(lister.calls == 1)
    }

    @Test func staysWhenTheListingFails() async throws {
        let lister = ScriptedLister([nil, nil, 0])
        let clock = EventDrivenTestClock()
        let recorder = FireRecorder<Bool>()
        let lifetime = ServeLifetime(otherMembers: { lister.next() }, clock: clock)
        let waiting = Task {
            await lifetime.waitUntilAlone()
            recorder.record(true)
        }
        defer { waiting.cancel() }

        try await clock.requireAdvanceWhenArmed(by: .seconds(30))
        #expect(recorder.values.isEmpty)
        // Armed again: a failed listing is not an empty coalition.
        try await clock.requireAdvanceWhenArmed(by: .seconds(30))
        #expect(recorder.values.isEmpty)
        try await clock.requireAdvanceWhenArmed(by: .seconds(30))

        #expect(await recorder.next() == true)
        #expect(lister.calls == 3)
    }
}
