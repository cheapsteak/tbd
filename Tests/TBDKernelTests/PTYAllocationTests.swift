import Darwin
import Testing
import TBDKernel

/// `PTYAllocation.retryingENXIO` asks again only after `ENXIO`, and only up
/// to its attempt limit. Each test scripts the allocation's answers and
/// replaces the pause with a counter, so nothing forks and nothing sleeps.
@Suite struct PTYAllocationTests {
    /// What one call of `retryingENXIO` did with a scripted allocation.
    private struct Observed {
        let result: Int32
        let errnoValue: Int32
        let calls: Int
        let pauses: Int
        let retriedAttempts: [Int]
    }

    /// Runs `retryingENXIO` against `answers`, one per call. A call past the
    /// end of the script records an issue and answers `EIO`, which the retry
    /// never repeats.
    private func retry(against answers: [(result: Int32, errno: Int32)]) -> Observed {
        var calls = 0
        var pauses = 0
        var retriedAttempts: [Int] = []
        let outcome = PTYAllocation.retryingENXIO({
            defer { calls += 1 }
            guard calls < answers.count else {
                Issue.record("allocation called \(calls + 1) times; the script has \(answers.count) answers")
                return (-1, EIO)
            }
            return answers[calls]
        }, pause: {
            pauses += 1
        }, onRetry: { attempt in
            retriedAttempts.append(attempt)
        })
        return Observed(
            result: outcome.result, errnoValue: outcome.errno,
            calls: calls, pauses: pauses, retriedAttempts: retriedAttempts)
    }

    @Test func aFirstAttemptThatSucceedsIsNotRepeated() {
        let observed = retry(against: [(4242, 0)])
        #expect(observed.result == 4242)
        #expect(observed.calls == 1)
        #expect(observed.pauses == 0)
        #expect(observed.retriedAttempts.isEmpty)
    }

    /// The child `forkpty` makes gets 0, and `openpty` answers 0 on success:
    /// both must leave at once, with no pause and no report.
    @Test func zeroIsASuccess() {
        let observed = retry(against: [(0, 0)])
        #expect(observed.result == 0)
        #expect(observed.calls == 1)
        #expect(observed.pauses == 0)
        #expect(observed.retriedAttempts.isEmpty)
    }

    @Test func enxioThenSuccessRetriesAndReturnsTheSuccess() {
        let observed = retry(against: [(-1, ENXIO), (4242, 0)])
        #expect(observed.result == 4242)
        #expect(observed.calls == 2)
        #expect(observed.pauses == 1)
        #expect(observed.retriedAttempts == [1])
    }

    @Test func enxioOnEveryAttemptFailsWithENXIOAfterExactlyTheLimit() {
        let limit = PTYAllocation.attempts
        #expect(limit == 3)
        let observed = retry(against: Array(repeating: (-1, ENXIO), count: limit))
        #expect(observed.result == -1)
        #expect(observed.errnoValue == ENXIO)
        #expect(observed.calls == limit)
        #expect(observed.pauses == limit - 1)
        #expect(observed.retriedAttempts == Array(1..<limit))
    }

    @Test(arguments: [EAGAIN, ENOMEM, EMFILE, ENFILE, EIO, ENOENT])
    func anyOtherErrnoFailsOnTheFirstAttempt(errnoValue: Int32) {
        let observed = retry(against: [(-1, errnoValue)])
        #expect(observed.result == -1)
        #expect(observed.errnoValue == errnoValue)
        #expect(observed.calls == 1)
        #expect(observed.pauses == 0)
        #expect(observed.retriedAttempts.isEmpty)
    }

    /// An `ENXIO` followed by another errno stops at that errno: the retry
    /// covers only the revoke, and anything after it fails as it would have.
    @Test func anotherErrnoAfterAnENXIOEndsTheRetry() {
        let observed = retry(against: [(-1, ENXIO), (-1, EAGAIN)])
        #expect(observed.result == -1)
        #expect(observed.errnoValue == EAGAIN)
        #expect(observed.calls == 2)
        #expect(observed.pauses == 1)
        #expect(observed.retriedAttempts == [1])
    }
}
