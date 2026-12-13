import Foundation
import Testing
import TestSupport
@testable import TBDKernel
@testable import TBDServer

/// How long `--serve` stays: until two coalition listings in a row find
/// nothing in its coalition but itself. Driven on a virtual clock against a scripted lister,
/// so no process is listed and no real time passes.
@Suite("Serve lifetime", .clockDriven)
struct ServeLifetimeTests {
    /// Answers each listing from a script, in order, and counts the listings.
    /// A script of counts reads nil as a failed listing and a count as that
    /// many other members.
    final class ScriptedLister: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [CoalitionScan]
        private var listings = 0

        init(_ counts: [Int?]) {
            answers = counts.map { count -> CoalitionScan in
                guard let count else { return .failed }
                return .members((0..<count).map { pid_t(600 + $0) })
            }
        }

        /// How many times `--serve` has listed its coalition.
        var calls: Int { lock.withLock { listings } }

        func next() -> CoalitionScan {
            let (answer, exhausted): (CoalitionScan, Bool) = lock.withLock {
                listings += 1
                guard !answers.isEmpty else { return (.failed, true) }
                return (answers.removeFirst(), false)
            }
            if exhausted {
                Issue.record("the coalition was listed more often than the test scripted")
            }
            return answer
        }
    }

    /// A process table in which, in each of the first two listings, a member
    /// starts a child after the pid list is taken and exits before its own
    /// read: 601 starts 602, then 602 starts 603. Each of those listings holds
    /// the parent and misses the child. By the third listing 603 has exited
    /// too, and lingers as a zombie whose exit came before the listing began,
    /// so the third and fourth listings find `--serve` alone.
    ///
    /// The listings go through `ProcessCoalition.otherMembers`, the scan
    /// `--serve` runs, so the race is played against the real decision.
    final class SpawnAndExitRace: @unchecked Sendable {
        static let serve: pid_t = 500
        static let coalition: UInt64 = 7

        private struct Listing {
            let began: UInt64
            let pids: [pid_t]
            let reads: [pid_t: ProcessCoalition.MemberRead]
        }

        private static let script: [Listing] = [
            Listing(began: 1_000, pids: [1, serve, 601], reads: [601: .exited(exitTime: 1_005)]),
            Listing(began: 31_000, pids: [1, serve, 602], reads: [602: .exited(exitTime: 31_004)]),
            Listing(began: 61_000, pids: [1, serve, 603], reads: [603: .exited(exitTime: 60_000)]),
            Listing(began: 61_100, pids: [1, serve, 603], reads: [603: .exited(exitTime: 60_000)]),
        ]

        private let lock = NSLock()
        private var taken = 0

        /// How many listings `--serve` has taken.
        var listings: Int { lock.withLock { taken } }

        func scan() -> CoalitionScan {
            let listing: Listing? = lock.withLock {
                guard taken < Self.script.count else { return nil }
                defer { taken += 1 }
                return Self.script[taken]
            }
            guard let listing else {
                Issue.record("the coalition was listed more often than the race scripted")
                return .failed
            }
            return ProcessCoalition.otherMembers(
                ofCoalitionOf: Self.serve, now: { listing.began }, listing: { listing.pids },
                read: { pid in
                    pid == Self.serve ? .coalition(Self.coalition) : listing.reads[pid] ?? .coalition(1)
                })
        }
    }

    @Test func staysWhileAnotherMemberRemains() async throws {
        let lister = ScriptedLister([2, 1, 0, 0])
        let clock = EventDrivenTestClock()
        let recorder = FireRecorder<Bool>()
        let lifetime = ServeLifetime(otherMembers: { lister.next() }, clock: clock)
        let waiting = Task {
            await lifetime.waitUntilAlone()
            recorder.record(true)
        }
        defer { waiting.cancel() }

        try await clock.requireAdvanceWhenArmed(by: .seconds(30), timeout: TestDeadlines.saturatedPass)
        #expect(recorder.values.isEmpty)
        // Armed again: the first listing, 2, kept it.
        try await clock.requireAdvanceWhenArmed(by: .seconds(30), timeout: TestDeadlines.saturatedPass)
        #expect(recorder.values.isEmpty)
        // Armed again: the second listing, 1, kept it too.
        try await clock.requireAdvanceWhenArmed(by: .seconds(30), timeout: TestDeadlines.saturatedPass)

        #expect(await recorder.next() == true)
        #expect(lister.calls == 4)
    }

    @Test func exitsWhenAlone() async throws {
        let lister = ScriptedLister([0, 0])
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
        try await clock.requireSleeperArmed(timeout: TestDeadlines.saturatedPass)
        #expect(lister.calls == 0)
        #expect(recorder.values.isEmpty)
        await clock.advance(by: .seconds(30))

        // The empty listing is confirmed by a second one at once.
        #expect(await recorder.next() == true)
        #expect(lister.calls == 2)
    }

    /// A member that started a child and exited between the pid list and its
    /// own coalition read leaves a listing that reads empty; the confirming
    /// listing finds the child, and `--serve` stays.
    @Test func staysWhenASecondListingFindsAMember() async throws {
        let lister = ScriptedLister([0, 1, 0, 0])
        let clock = EventDrivenTestClock()
        let recorder = FireRecorder<Bool>()
        let lifetime = ServeLifetime(otherMembers: { lister.next() }, clock: clock)
        let waiting = Task {
            await lifetime.waitUntilAlone()
            recorder.record(true)
        }
        defer { waiting.cancel() }

        try await clock.requireAdvanceWhenArmed(by: .seconds(30), timeout: TestDeadlines.saturatedPass)
        // Armed again: the empty listing was not confirmed.
        try await clock.requireAdvanceWhenArmed(by: .seconds(30), timeout: TestDeadlines.saturatedPass)

        #expect(await recorder.next() == true)
        #expect(lister.calls == 4)
    }

    @Test func staysWhenTheConfirmingListingFails() async throws {
        let lister = ScriptedLister([0, nil, 0, 0])
        let clock = EventDrivenTestClock()
        let recorder = FireRecorder<Bool>()
        let lifetime = ServeLifetime(otherMembers: { lister.next() }, clock: clock)
        let waiting = Task {
            await lifetime.waitUntilAlone()
            recorder.record(true)
        }
        defer { waiting.cancel() }

        try await clock.requireAdvanceWhenArmed(by: .seconds(30), timeout: TestDeadlines.saturatedPass)
        try await clock.requireAdvanceWhenArmed(by: .seconds(30), timeout: TestDeadlines.saturatedPass)

        #expect(await recorder.next() == true)
        #expect(lister.calls == 4)
    }

    /// Each of the first two listings loses the member that started the
    /// next member, so each gives no answer. A scan that skipped the lost
    /// member would read both as empty and end `--serve` beside 603.
    @Test func staysWhileEachListingLosesTheProcessThatStartedTheNext() async throws {
        let race = SpawnAndExitRace()
        let clock = EventDrivenTestClock()
        let recorder = FireRecorder<Bool>()
        let lifetime = ServeLifetime(otherMembers: { race.scan() }, clock: clock)
        let waiting = Task {
            await lifetime.waitUntilAlone()
            recorder.record(true)
        }
        defer { waiting.cancel() }

        try await clock.requireAdvanceWhenArmed(by: .seconds(30), timeout: TestDeadlines.saturatedPass)
        #expect(recorder.values.isEmpty)
        // Armed again: the first listing lost 601, which started 602.
        try await clock.requireAdvanceWhenArmed(by: .seconds(30), timeout: TestDeadlines.saturatedPass)
        #expect(recorder.values.isEmpty)
        // Armed again: the second listing lost 602, which started 603.
        try await clock.requireAdvanceWhenArmed(by: .seconds(30), timeout: TestDeadlines.saturatedPass)

        #expect(await recorder.next() == true)
        #expect(race.listings == 4)
    }

    @Test func staysWhenTheListingFails() async throws {
        let lister = ScriptedLister([nil, nil, 0, 0])
        let clock = EventDrivenTestClock()
        let recorder = FireRecorder<Bool>()
        let lifetime = ServeLifetime(otherMembers: { lister.next() }, clock: clock)
        let waiting = Task {
            await lifetime.waitUntilAlone()
            recorder.record(true)
        }
        defer { waiting.cancel() }

        try await clock.requireAdvanceWhenArmed(by: .seconds(30), timeout: TestDeadlines.saturatedPass)
        #expect(recorder.values.isEmpty)
        // Armed again: a failed listing is not an empty coalition.
        try await clock.requireAdvanceWhenArmed(by: .seconds(30), timeout: TestDeadlines.saturatedPass)
        #expect(recorder.values.isEmpty)
        try await clock.requireAdvanceWhenArmed(by: .seconds(30), timeout: TestDeadlines.saturatedPass)

        #expect(await recorder.next() == true)
        #expect(lister.calls == 4)
    }
}
