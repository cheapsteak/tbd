import Darwin
import Foundation
import os
import Testing

@testable import TBDApp
import TBDShared
import TestSupport

/// Tier 2 throughout: `FileWatcher` runs against the real file system — a
/// real `open`, and a real `DispatchSource` on every path that exists. What
/// is virtual, wherever a test injects a clock, is the *timer* —
/// `FileWatcher` takes `clock: any Clock<Duration>`, so the 150 ms debounce
/// and the 50 ms re-open delay are asserted at exact virtual boundaries
/// instead of being waited out on a loaded runner. Those tests inject an
/// `EventDrivenTestClock` (wrapped, see `RecordingClock`) and never look at
/// wall time for the behaviour under test.
///
/// The tests split by where their *events* come from, because an exact
/// boundary on a virtual clock cannot be asserted on top of real kernel
/// events:
///
/// - **Boundary tests** – `writesWithinOneWindowCollapseToOneNotification`,
///   `nothingFiresUntilTheFullIntervalElapsed`, `lateWriteRestartsTheWindow`,
///   `separatedWritesNotifyTwice`, `reopenLandsOnlyAfterTheReopenDelay` and
///   `terminationWithAPendingDebounceStillClosesTheFD`. Each opens a real file
///   and a real dispatch source, so `open`, `resume` and teardown are real,
///   but receives its events through the fixture's `deliver`
///   (`FileWatcher.changesAndEventDelivery(for:)`, DEBUG only), which runs
///   the stream's event handler synchronously on the stream's own queue. Why
///   not real writes: a kernel event's delivery cannot be awaited. One
///   `write(2)` usually reaches the handler as two invocations (`.write`,
///   then `.extend`), nothing a test does after the write returns can prove
///   the second has been handled, and one handled after the test has moved
///   virtual time arms its timer from the later time. The expected deadline
///   then passes with no notification, or a notification too many lands
///   after it. CI recorded both: `lateWriteRestartsTheWindow` saw no
///   notification at its restarted deadline, and `separatedWritesNotifyTwice`
///   saw three notifications where two were due (#1605). `deliver` returns
///   once the handler has finished, so no event can be late.
/// - **Real-event tests** – `atomicSaveReopensAndKeepsStreamLive`, where a
///   real write reaches the debounce on a virtual clock and a real `rename(2)`
///   over the watched path re-opens it with the stream staying live; and
///   `defaultClockDeliversOneRealDebouncedNotification`, where a real write
///   reaches the debounce on the production default clock. Neither asserts
///   an exact boundary. `atomicSaveReopensAndKeepsStreamLive` asserts only
///   what stays true however late an event lands, and no notification count.
///   `defaultClockDeliversOneRealDebouncedNotification` waits for the first
///   notification on the real clock; its `== 1` read fails if a second has
///   already landed by then, and nothing bounds one that lands later.
/// - **Lifecycle tests** – these construct `FileWatcher()` with **no clock
///   argument**. That is deliberate, but it is *not* proof that the
///   production default is wired: none of them ever writes to the watched
///   file, so none of them reaches `clock.sleep`, and swapping the production
///   default for a virtual clock would leave all four green.
///   `defaultClockDeliversOneRealDebouncedNotification` is the single test
///   that closes that hole — default clock, a real write, a real ~150 ms wait.
///
/// The lifecycle assertions read DEBUG counters keyed by the watched path
/// (`liveStreamCount(forPath:)`, `closedFDCount(forPath:)`), and every test
/// watches paths it minted itself with a fresh UUID — `makeTempFile()`, a bogus
/// path, or the one `withWatchedFile` makes. So a test's counts start at zero
/// and move only with its own streams, whatever else the process is running:
/// another suite mounting a file viewer, which owns a real `FileWatcher`, or
/// another test of this one. The assertions are therefore absolute counts
/// (`== 1`) with no baseline to capture first, and
/// `streamsAreCountedAgainstTheirOwnPath` checks the attribution they rest on
/// rather than assuming it.
///
/// That is also why the suite is not `.serialized`: no test shares anything
/// with another — each owns its files, its watcher, its clock and its
/// counters — so there is nothing for an ordering to protect. `.clockDriven`
/// is the hang guard for the known virtual-time failure mode (a sleep nobody
/// advances hangs forever).
///
/// `EventDrivenTestClock.advance` does not yield: when it returns, a resumed
/// debounce or re-open task has not yet run its post-sleep code. So every
/// positive read after an advance is bounded — a `poll`, or `stepUntil`'s
/// own watch of its condition — and every negative read of the notification
/// count ("nothing notified yet", "nothing else notified") is preceded by
/// `settle()`, which hands the executor back so a yield that *would* land
/// gets the chance to before the counter is read.
///
/// ## Deadline budget
///
/// Every wait here is a **hang guard**, never a tolerance window: the healthy
/// path exits on its first probe (whole suite: ~0.6 s locally), and only a
/// genuinely broken watcher pays a deadline. A hang guard being *slow to fire*
/// is the property that distinguishes it from a wall-clock tolerance window,
/// which assertion-hygiene rule 2 forbids. The waits:
///
/// - **`poll` and `writeUntilArmed`** – `TestDeadlines.saturatedPass`: task
///   scheduling, `AsyncStream` delivery, `clock.sleep` entry.
/// - **`fdCloseTimeout`** – `TestDeadlines.saturatedPass`: `close(fd)` in a
///   GCD **cancel handler on the stream's serial utility-QoS queue**.
/// - **An arming wait right after `deliver`** –
///   `TestDeadlines.saturatedPass`: the timer task the handler created is an
///   unstructured `Task`, which has to be given a thread before it reaches
///   `sleep`.
/// - **Each `stepUntil` arming wait** – `TestDeadlines.saturatedPass`: a
///   real event's timer task reaching `sleep`, or, once nothing re-arms, the
///   awaited effect landing through the `@MainActor` consumer or the
///   utility-QoS cancel handler.
/// - **Any other arming wait** – the clock's 45 s default: the arm is at
///   most one hop from an entry to `sleep` the test has already seen.
/// - **`writeUntilArmed`'s `attemptWindow`** – 4 s, and **not a guard**: how
///   long one write is given to arm a timer before it is taken as lost to the
///   registration race and written again.
///
/// **The criterion these are sized against** is: the FIRST guard to fire must
/// get its named diagnostic out inside `.clockDriven`'s 300 s per-test limit,
/// otherwise the limit kills the test and reports an unnamed "wedged" instead
/// of observed state (rule 4). Healthy prefix ~0.6 s + the largest single
/// deadline = well under half the limit, for every test here.
///
/// It is deliberately *not* "the sum of every deadline in a test stays under
/// the limit": that is a weak criterion rather than a wrong one, and no value
/// here is sized against it. Several tests here have a paper cascade well
/// past 300 s — `atomicSaveReopensAndKeepsStreamLive` chains two armed writes
/// and three `stepUntil` calls, every step of which carries its own arming
/// guard. That is consistent with the invariant `.clockDriven`'s own doc
/// comment states: only a test that is *already* failing walks a full chain
/// of timeouts, and its first guard has recorded a named diagnostic before
/// the limit can truncate anything.
///
/// **Why this suite's guards are one shared constant rather than numbers
/// fitted per test.** A guard fitted to a per-test sum comes out below the
/// fast pass's healthy per-test latency — measured: 8 s and 25 s, fitted
/// against a 60 s limit, both sat below it. A hang guard there is not
/// competing with the work it watches but with a scheduler running ~5000
/// tests on three threads, and a guard that fires on a green run reports a
/// scheduler, not a watcher. The value is therefore
/// `TestDeadlines.saturatedPass`, derived from that pass's measured latency
/// in one place (`Tests/TestSupport/BoundedGateSupport.swift`) and re-derived
/// in one place when the population moves. `attemptWindow` keeps its own
/// 4 s because it is not a guard: it decides only when to write again, and
/// asserts nothing.
@MainActor
@Suite("FileWatcher", .clockDriven)
struct FileWatcherTests {

    /// Deadline for any poll that waits on `close(fd)`.
    ///
    /// The invariant asserted at these sites ("exactly one FD closed") is
    /// exact. *When* it becomes observable is not: `close(fd)` runs in the
    /// dispatch source's **cancel handler**, which GCD submits to the stream's
    /// own serial queue at utility QoS (`StreamState.queue`). That queue always
    /// gets a thread, but a utility-QoS thread is still the first thing macOS
    /// starves of CPU on a saturated runner, so these assertions are
    /// load-**tolerant**, not load-**independent**.
    ///
    /// The shared saturated-pass budget is that tolerance, and it is derived
    /// rather than tuned to green: it comes from the fast pass's measured
    /// per-test latency, which is the thing starving this handler. It clears
    /// the observed contention magnitude by a wide margin — in the CI run that
    /// reddened this suite at a 4 s deadline, sibling tests that are normally
    /// sub-second took 22.9 s each — and it is the same number every other
    /// bounded wait in the fast pass uses, so there is one place to re-derive.
    /// The name is kept because the call sites read better for it, and because
    /// it marks which polls wait on the utility-QoS handler.
    private static let fdCloseTimeout: Duration = TestDeadlines.saturatedPass

    // MARK: - Lifecycle (tier 2, DEFAULT clock — but they never reach the sleep; see the suite header)

    /// The counters every other lifecycle test reads are attributed to the
    /// path a stream watches, and to no other path. That attribution is what
    /// makes those tests' exact counts sound while other suites open and close
    /// watchers of their own, so it is asserted here rather than assumed.
    ///
    /// Two watchers on two paths, torn down one at a time: each path's counts
    /// move with its own stream only, which is also the factory half of the
    /// type's contract — a `FileWatcher` holds no state, so one watcher's
    /// stream neither shares nor disturbs another's. Then the first path is
    /// watched again after its live entry was removed at zero: the live count
    /// starts from zero again, and the closed count keeps accumulating.
    @Test func streamsAreCountedAgainstTheirOwnPath() async {
        let first = Self.makeTempFile()
        let second = Self.makeTempFile()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let firstPath = first.path
        let secondPath = second.path

        // `changes(for:)` counts its stream before it returns, so both streams
        // are counted before either consumer starts.
        let firstStream = FileWatcher().changes(for: firstPath)
        let secondStream = FileWatcher().changes(for: secondPath)
        let firstConsumer = Task { for await _ in firstStream {} }
        let secondConsumer = Task { for await _ in secondStream {} }
        #expect(FileWatcher.liveStreamCount(forPath: firstPath) == 1)
        #expect(FileWatcher.liveStreamCount(forPath: secondPath) == 1)

        firstConsumer.cancel()
        _ = await firstConsumer.value
        await Self.poll("the first path's live stream count back to zero",
                        observing: { FileWatcher.liveStreamCount(forPath: firstPath) }) { $0 == 0 }
        await Self.poll("exactly one FD closed for the first path",
                        timeout: Self.fdCloseTimeout,
                        observing: { FileWatcher.closedFDCount(forPath: firstPath) }) { $0 == 1 }
        // The first path's close has landed, so had it been counted against the
        // second path it would show here.
        let secondLive = FileWatcher.liveStreamCount(forPath: secondPath)
        let secondClosed = FileWatcher.closedFDCount(forPath: secondPath)
        #expect(secondLive == 1, "the first stream's teardown moved the second path's live count")
        #expect(secondClosed == 0, "the first stream's close was counted against the second path")

        let again = FileWatcher().changes(for: firstPath)
        let againConsumer = Task { for await _ in again {} }
        #expect(FileWatcher.liveStreamCount(forPath: firstPath) == 1,
                "a path watched again after its count reached zero counts from zero again")
        againConsumer.cancel()
        _ = await againConsumer.value
        await Self.poll("the re-watched path's live stream count back to zero",
                        observing: { FileWatcher.liveStreamCount(forPath: firstPath) }) { $0 == 0 }
        await Self.poll("a second FD closed for the re-watched path",
                        timeout: Self.fdCloseTimeout,
                        observing: { FileWatcher.closedFDCount(forPath: firstPath) }) { $0 == 2 }

        secondConsumer.cancel()
        _ = await secondConsumer.value
        await Self.poll("the second path's live stream count back to zero",
                        observing: { FileWatcher.liveStreamCount(forPath: secondPath) }) { $0 == 0 }
        await Self.poll("exactly one FD closed for the second path",
                        timeout: Self.fdCloseTimeout,
                        observing: { FileWatcher.closedFDCount(forPath: secondPath) }) { $0 == 1 }
    }

    /// Start a stream against a real temp file, drop the iterator, and confirm
    /// the stream's `onTermination` ran (live count back to zero) **and** that
    /// the dispatch source's cancel handler closed the FD.
    ///
    /// The second half is the one that tests the FD: `liveStreamCount(forPath:)`
    /// only observes that `onTermination` fired — it is decremented on a line
    /// independent of `box.terminate()`. `closedFDCount(forPath:)` is
    /// incremented next to `close(fd)` inside the cancel handler, so it is the
    /// only assertion here that a deleted `src?.cancel()` would break.
    @Test func liveStreamCountReturnsToZeroAfterIteratorDrops() async {
        let tmpURL = Self.makeTempFile()
        defer { try? FileManager.default.removeItem(at: tmpURL) }
        let path = tmpURL.path

        do {
            let w = FileWatcher()
            let iterator = w.changes(for: path).makeAsyncIterator()
            #expect(FileWatcher.liveStreamCount(forPath: path) == 1)
            // Dropping `iterator` here triggers continuation.onTermination
            // (no consumer left to receive yields).
            _ = iterator
        }

        await Self.poll("the watched path's live stream count back to zero",
                        observing: { FileWatcher.liveStreamCount(forPath: path) }) { $0 == 0 }
        // The live count reaching zero proves only that `onTermination` ran and
        // `terminate()` issued `src.cancel()`; the FD is closed later still, in
        // the source's cancel handler on a utility-QoS queue. Hence the longer,
        // load-tolerant deadline — a hang guard, not a latency budget.
        await Self.poll("exactly one FD closed for the watched path",
                        timeout: Self.fdCloseTimeout,
                        observing: { FileWatcher.closedFDCount(forPath: path) }) { $0 == 1 }
    }

    /// Cancelling the consuming `Task` (the SwiftUI `.task` analogue) must also
    /// drive the stream's onTermination and close the FD — that's the most
    /// common real-world cleanup path.
    @Test func cancellingConsumingTaskTerminatesStream() async {
        let tmpURL = Self.makeTempFile()
        defer { try? FileManager.default.removeItem(at: tmpURL) }

        let w = FileWatcher()
        let path = tmpURL.path
        let task = Task {
            for await _ in w.changes(for: path) {
                // Nothing to do — we just need a live consumer.
            }
        }

        // A poll, not one `await Task.yield()`: `yield()` keeps this task
        // RUNNABLE and re-enqueues it behind every other runnable task in the
        // pass, so it competes with the very task it is waiting for and one
        // turn guarantees nothing (a single yield here was a measured CI
        // flake). The poll below sleeps instead, which makes this task
        // non-runnable and hands the executor back — the same reasoning
        // `Tests/CLAUDE.md` documents for spinning `Task.yield()` against a task
        // being waited on.
        await Self.poll("consuming task reached changes(for:)",
                        observing: { FileWatcher.liveStreamCount(forPath: path) }) { $0 == 1 }

        task.cancel()
        _ = await task.value

        await Self.poll("the watched path's live stream count back to zero",
                        observing: { FileWatcher.liveStreamCount(forPath: path) }) { $0 == 0 }
        // Utility-QoS cancel handler again — see the sibling test above.
        await Self.poll("exactly one FD closed for the watched path",
                        timeout: Self.fdCloseTimeout,
                        observing: { FileWatcher.closedFDCount(forPath: path) }) { $0 == 1 }
    }

    /// Opening a non-existent path must finish the stream cleanly — no hang, no
    /// leak. The for-await loop should exit immediately, and since `open()`
    /// never succeeded there is no FD to close.
    @Test func nonExistentPathFinishesStreamImmediately() async {
        let w = FileWatcher()
        let bogus = "/definitely/does/not/exist/\(UUID().uuidString)"

        var receivedAny = false
        for await _ in w.changes(for: bogus) {
            receivedAny = true
        }
        #expect(receivedAny == false)

        await Self.poll("the bogus path's live stream count back to zero",
                        observing: { FileWatcher.liveStreamCount(forPath: bogus) }) { $0 == 0 }
        let closed = FileWatcher.closedFDCount(forPath: bogus)
        #expect(closed == 0, "open() failed, so no dispatch source and no FD to close")
    }

    // MARK: - Boundaries (tier 2: real file and source, events delivered directly, virtual timer)

    /// Tier 2. Several writes inside one window collapse to a single
    /// notification, and it lands only at the full `debounceInterval`.
    ///
    /// Three `.write` events are delivered with no virtual time between them,
    /// so every replacement timer is armed at the same virtual deadline, which
    /// is what makes the boundary assertions below unambiguous. Each `deliver`
    /// returns once the handler has cancelled the timer it supersedes and
    /// created its replacement, so no event can be handled after virtual time
    /// moves.
    ///
    /// "Exactly one timer is pending" is pinned on the clock's ledger rather
    /// than read off the notification count, because three yields at one
    /// instant can coalesce in the `.bufferingNewest(1)` stream into fewer
    /// elements. `armed.count == 3` means every timer task has entered `sleep`
    /// (`RecordingClock` records on entry, a cancelled task's included), and
    /// the arming wait after it means the surviving timer has registered.
    /// Under correct code `sleeperCount` is then exactly 1: cancelling a task
    /// that is sleeping on the clock removes its sleeper before `cancel()`
    /// returns, and a task cancelled before it ran throws at its entry to
    /// `sleep` without registering. If superseded timers were never cancelled
    /// it reads more than 1, usually 3: a superseded task that has recorded
    /// its entry but not yet registered when the read happens is not counted,
    /// so it can read 2.
    @Test func writesWithinOneWindowCollapseToOneNotification() async throws {
        try await Self.withWatchedFile { f in
            f.deliver(.write)
            f.deliver(.write)
            f.deliver(.write)

            await Self.poll("all three timer tasks entered sleep",
                            observing: { f.armed.count }) { $0 == 3 }
            try await f.clock.requireSleeperArmed()
            // `settle()` before the read gives a sleeper that registers late its
            // turn, so extra pending timers show here rather than slipping past.
            await settle()
            let pending = f.clock.sleeperCount
            #expect(pending == 1,
                    "three writes in one window must leave exactly one timer pending: observed \(pending)")

            // Discriminating by TIMING, not by yield count: `continuation.yield()`
            // has two producers — the debounce task and `performReopen()` on a
            // successful re-open — so a bare "one yield" assertion has two ways
            // to pass. 150 ms is the debounce, 50 ms the re-open; landing on the
            // 150 ms boundary is what pins the producer.
            //
            // The early assertion below and the ledger read above cover two
            // DIFFERENT production defects — they are not one belt and one brace:
            //
            // - Delete `scheduleDebouncedNotify`'s `Task.isCancelled` guard and
            //   the EARLY assertion below goes red. The first two tasks are often
            //   cancelled before they ever run, so their `sleep` throws at entry;
            //   one that was already sleeping is resumed with `CancellationError`
            //   at `cancel()` time instead. Either way `try?` swallows the error,
            //   so the guard is the only thing that stops the task: without it
            //   `yieldIfActive()` finds the stream still live, and the stale
            //   yields land before virtual time has moved at all.
            // - Delete `i.debounceTask?.cancel()` instead — never cancel a
            //   superseded debounce — and the early assertion stays green: all
            //   three sleeps simply run to the same virtual deadline. The ledger
            //   read above is what reddens then. The confirming re-assertion at
            //   the bottom is not relied on for this one, because the three
            //   yields land at one instant and can coalesce into one element.
            //
            // `settle()` before each negative read: `advance` does not yield, so
            // a yield that would land has to be given the executor first, or the
            // read passes vacuously.
            try await f.clock.requireAdvanceWhenArmed(by: FileWatcher.debounceInterval - .milliseconds(1))
            await settle()
            #expect(f.yields.count == 0, "one millisecond short of the window must not notify")

            // Plain `advance`: the debounce sleeper armed above is still in the
            // ledger at the 150 ms deadline, so nothing has to re-arm.
            await f.clock.advance(by: .milliseconds(1))
            await Self.poll("a notification landed on the debounce boundary",
                            observing: { f.yields.count }) { $0 == 1 }

            // `poll` returns on the FIRST read that satisfies its condition, so
            // the poll above proves only "the count reached 1" — a second
            // notification arriving afterwards is never looked at. The confirming
            // advance below is what upgrades that into "one fired and nothing
            // else was pending": a further full window with no yield.
            //
            // Plain `advance(by:)`, NOT `requireAdvanceWhenArmed(by:)`: the
            // debounce has already fired, so a healthy watcher has no sleeper
            // registered and the strict wait would (correctly) throw
            // `NoSleeperArmed`. Do not "fix" this to the strict form.
            await f.clock.advance(by: FileWatcher.debounceInterval)
            await settle()
            let settled = f.yields.count
            #expect(settled == 1,
                    "three writes in one window must collapse to one notification: observed \(settled)")
        }
    }

    /// Tier 2. The boundary assertion no wall-clock test can express: nothing
    /// fires at `debounceInterval - 1ms`, and the notification lands on the
    /// very next millisecond. One event, delivered directly, so its timer is
    /// the only one, armed at virtual zero.
    @Test func nothingFiresUntilTheFullIntervalElapsed() async throws {
        try await Self.withWatchedFile { f in
            f.deliver(.write)

            // The timer task `deliver` created is unstructured and still has to
            // be given a thread before it reaches `sleep`, hence the
            // saturated-pass guard (see the suite header's deadline budget).
            try await f.clock.requireAdvanceWhenArmed(by: FileWatcher.debounceInterval - .milliseconds(1),
                                                      timeout: TestDeadlines.saturatedPass)
            await settle()
            #expect(f.yields.count == 0, "the debounce must not fire early")

            await f.clock.advance(by: .milliseconds(1))
            await Self.poll("notification on the debounce boundary",
                            observing: { f.yields.count }) { $0 == 1 }

            // Confirming advance — `poll` exits on the first satisfying read, so
            // without this the test would also pass if the single write somehow
            // produced a second notification a window later. Plain `advance(by:)`
            // deliberately: the debounce has fired, no sleeper is registered, and
            // `requireAdvanceWhenArmed` would throw `NoSleeperArmed`.
            await f.clock.advance(by: FileWatcher.debounceInterval)
            await settle()
            let settled = f.yields.count
            #expect(settled == 1,
                    "one write must notify exactly once, at the boundary: observed \(settled)")
        }
    }

    /// Tier 2. Trailing edge: a write partway through the window cancels the
    /// pending deadline and arms a fresh one, so the *original* deadline must
    /// pass without a notification.
    ///
    /// The second `deliver` returns once the handler has cancelled the
    /// original timer and created its replacement. Cancelling a task that is
    /// sleeping on the clock removes its sleeper from the ledger before
    /// `cancel()` returns, so the arming wait that follows can be satisfied
    /// only by the replacement, which reads virtual 100 and sleeps until 250.
    /// The advance after it then crosses the original deadline (150) with
    /// that timer already gone. Each of two production defects reddens the
    /// negative read that follows that advance:
    ///
    /// - Delete `i.debounceTask?.cancel()` and the original stays in the
    ///   ledger, satisfies the arming wait, and fires on that advance.
    /// - Delete the `Task.isCancelled` guard and the cancelled original,
    ///   resumed with a `CancellationError` that `try?` swallows, notifies at
    ///   once.
    @Test func lateWriteRestartsTheWindow() async throws {
        try await Self.withWatchedFile { f in
            f.deliver(.write)
            try await f.clock.requireAdvanceWhenArmed(by: .milliseconds(100),
                                                      timeout: TestDeadlines.saturatedPass)
            await settle()
            #expect(f.yields.count == 0)

            f.deliver(.write)

            // Now at virtual 100 with a deadline at 250. Advancing 149 crosses
            // the ORIGINAL deadline (150) — if the window had not restarted,
            // this is where the stale notification would land. `advance` does
            // not run the woken task, so `settle()` gives a stale fire its turn
            // before the negative read; without it the read passes vacuously.
            try await f.clock.requireAdvanceWhenArmed(by: FileWatcher.debounceInterval - .milliseconds(1),
                                                      timeout: TestDeadlines.saturatedPass)
            await settle()
            #expect(f.yields.count == 0, "the superseded deadline must not fire")

            await f.clock.advance(by: .milliseconds(1))
            await Self.poll("a notification landed at the restarted deadline",
                            observing: { f.yields.count }) { $0 == 1 }

            // Confirming advance — the poll above exits on its first satisfying
            // read, so on its own it cannot distinguish "the restarted window
            // notified once" from "the superseded deadline also fired, just
            // later". Plain `advance(by:)` deliberately: the debounce has fired,
            // no sleeper is registered, and `requireAdvanceWhenArmed` would throw
            // `NoSleeperArmed`.
            await f.clock.advance(by: FileWatcher.debounceInterval)
            await settle()
            let settled = f.yields.count
            #expect(settled == 1,
                    "the restarted window must notify exactly once: observed \(settled)")
        }
    }

    /// Tier 2. Writes separated by a full window notify twice. With `Void`
    /// elements the only observable ordering is *when* each arrives, so the
    /// per-window assertions below are the ordering assertion: the count is 1
    /// after the first window closes and 2 after the second.
    ///
    /// One event per window, delivered directly, so no event can be handled
    /// late and arm a timer the test did not ask for: each window holds
    /// exactly one timer, and the counts are exact.
    @Test func separatedWritesNotifyTwice() async throws {
        try await Self.withWatchedFile { f in
            f.deliver(.write)
            try await f.clock.requireAdvanceWhenArmed(by: FileWatcher.debounceInterval,
                                                      timeout: TestDeadlines.saturatedPass)
            await Self.poll("first window notified",
                            observing: { f.yields.count }) { $0 == 1 }

            f.deliver(.write)
            try await f.clock.requireAdvanceWhenArmed(by: FileWatcher.debounceInterval,
                                                      timeout: TestDeadlines.saturatedPass)
            await Self.poll("second window notified",
                            observing: { f.yields.count }) { $0 == 2 }

            // Confirming advance, same reason as the sibling debounce tests:
            // `poll` exits on the first read that satisfies it, so on its own it
            // proves only "at least two" — a timer that re-armed after it fired
            // would pass through 2 on its way to 3. Plain `advance(by:)`
            // deliberately: both windows have fired, no sleeper is registered,
            // and `requireAdvanceWhenArmed` would throw `NoSleeperArmed`.
            await f.clock.advance(by: FileWatcher.debounceInterval)
            await settle()
            let settled = f.yields.count
            #expect(settled == 2,
                    "two separated writes must notify exactly twice: observed \(settled)")
        }
    }

    /// The event masks `handleEvent` treats as the watched inode going away,
    /// each of which schedules a re-open, as test arguments. The cases are
    /// named and the mask each stands for is computed, so the argument is
    /// `Sendable` whatever `DispatchSource.FileSystemEvent` is. Internal rather
    /// than private because the parameterized test that takes it is internal,
    /// and a function cannot take a parameter of a less visible type.
    enum ReopenTrigger: String, Sendable, CaseIterable, CustomTestStringConvertible {
        case delete
        case rename
        case revoke

        var mask: DispatchSource.FileSystemEvent {
            switch self {
            case .delete: return .delete
            case .rename: return .rename
            case .revoke: return .revoke
            }
        }

        var testDescription: String { rawValue }
    }

    /// Tier 2. Every mask `handleEvent` treats as the watched inode going away
    /// — `.delete`, `.rename` and `.revoke` — re-opens the path after
    /// `reopenDelay` and notifies once: nothing at 49 ms, one notification at
    /// 50 ms. 50 ms, not the debounce's 150 ms, is what tells the re-open
    /// producer of `yield()` from the debounce producer, so this boundary is
    /// the producer assertion. Running it for each mask is what catches a
    /// mask dropped from that condition in `handleEvent`: its event would fall
    /// through to the debounce, and nothing would land at 50 ms.
    ///
    /// Each event is delivered directly, and nothing on disk is renamed,
    /// deleted or revoked: the path still names the same file, so
    /// `performReopen()` opens it again, installs a second dispatch source and
    /// notifies. Installing the second source cancels the first, whose cancel
    /// handler closes its FD, so exactly one FD has closed for the path. An
    /// atomic save, a `rename(2)` of another file over the path, which reports
    /// `.delete` on the watched inode, is covered for liveness by
    /// `atomicSaveReopensAndKeepsStreamLive`.
    ///
    /// The confirming advance spans a full debounce window rather than one
    /// `reopenDelay`, for a trigger that also arms a debounce timer (delete
    /// the `return` after `scheduleReopen()` in `handleEvent`). If the re-open
    /// task has registered by the first advance, that debounce timer fires
    /// inside the confirming window and the count reads 2; an advance of one
    /// `reopenDelay` would stop short of it. If only the debounce task has
    /// registered by then, the re-open arms from the later virtual time and
    /// the boundary poll is what fails.
    @Test(arguments: ReopenTrigger.allCases)
    func reopenLandsOnlyAfterTheReopenDelay(_ trigger: ReopenTrigger) async throws {
        try await Self.withWatchedFile { f in
            f.deliver(trigger.mask)

            try await f.clock.requireAdvanceWhenArmed(by: FileWatcher.reopenDelay - .milliseconds(1),
                                                      timeout: TestDeadlines.saturatedPass)
            await settle()
            #expect(f.yields.count == 0,
                    "the re-open after .\(trigger.rawValue) must not land before reopenDelay")

            await f.clock.advance(by: .milliseconds(1))
            await Self.poll("the re-open after .\(trigger.rawValue) notified on its boundary",
                            observing: { f.yields.count }) { $0 == 1 }
            // `performReopen()` cancels the first source, so its FD is closed —
            // the "we never leak" half of the atomic-save story. The second
            // source stays open until teardown, so this one is the only FD
            // closed. Utility-QoS cancel handler, so the long deadline:
            // load-tolerant, not load-independent.
            await Self.poll("the first source's FD was closed after .\(trigger.rawValue), and only it",
                            timeout: Self.fdCloseTimeout,
                            observing: { FileWatcher.closedFDCount(forPath: f.path) }) { $0 == 1 }

            // Confirming advance: `poll` exits on its first satisfying read, so
            // on its own it cannot rule out a second notification. Plain
            // `advance(by:)` deliberately: the re-open has fired, no sleeper is
            // registered, and `requireAdvanceWhenArmed` would throw
            // `NoSleeperArmed`.
            await f.clock.advance(by: FileWatcher.debounceInterval)
            await settle()
            let settled = f.yields.count
            #expect(settled == 1,
                    "one re-open after .\(trigger.rawValue) must notify exactly once: observed \(settled)")
        }
    }

    /// Tier 2. Teardown while a debounce timer is **armed and pending** must
    /// still complete: `onTermination` runs (live count back to zero) and the
    /// dispatch source's cancel handler closes the FD. `deliver` and the
    /// arming wait after it establish that state exactly: the timer is
    /// registered on the clock, and virtual time never moves, so it cannot
    /// have fired. `closedFDCount(forPath:)` is the load-bearing half — deleting
    /// `src?.cancel()` from `terminate()` reddens it while leaving the live
    /// count green, since that counter is decremented on a line independent of
    /// `box.terminate()`.
    ///
    /// What this deliberately does NOT cover: "a terminated stream must not
    /// yield", i.e. the `terminated` re-check inside `yieldIfActive()`. That
    /// invariant is unobservable from outside the box, because the only observer
    /// of a yield is a consumer that by then no longer exists — cancelling it
    /// and awaiting its value is precisely what guarantees its `for await` loop
    /// has exited, so any notification counter is frozen before the assertion
    /// runs and cannot distinguish a correct drop from a stale yield into the
    /// void. Observing it would need a DEBUG counter at production's yield site,
    /// which is out of scope here.
    @Test func terminationWithAPendingDebounceStillClosesTheFD() async throws {
        try await Self.withWatchedFile { f in
            f.deliver(.write)
            try await f.clock.requireSleeperArmed(timeout: TestDeadlines.saturatedPass)

            f.consumer.cancel()
            _ = await f.consumer.value

            await Self.poll("the watched path's live stream count back to zero",
                            observing: { FileWatcher.liveStreamCount(forPath: f.path) }) { $0 == 0 }
            // Utility-QoS cancel handler, so the long deadline: the invariant is
            // exact, its observability is load-tolerant.
            await Self.poll("exactly one FD closed for the watched path",
                            timeout: Self.fdCloseTimeout,
                            observing: { FileWatcher.closedFDCount(forPath: f.path) }) { $0 == 1 }
        }
    }

    // MARK: - Real kernel events (tier 2: real write and rename, virtual timer, liveness only)

    /// Tier 2 on real kernel events. Atomic save: `rename(2)` a different file
    /// over the watched path. The watched inode is unlinked, so the source
    /// reports `.delete`; the watcher re-opens the path, which closes the
    /// pre-rename source's FD; and the stream stays live, so a real write to
    /// the re-opened file still notifies. The warm-up and final writes are
    /// also this suite's coverage of a real write reaching the debounce on a
    /// virtual clock.
    ///
    /// No exact notification count and no exact boundary is asserted here:
    /// with real events neither is load-independent, because the test cannot
    /// know when a write's last event has been handled (see the suite header).
    /// Every assertion stays true however late an event lands. Every wait for
    /// an effect of virtual time is a `stepUntil`, which advances one armed
    /// sleeper at a time until its condition holds, so an event handled late
    /// costs more steps rather than a missed deadline; the one plain advance
    /// only flushes leftover timers. The exact figures live in the boundary tests:
    /// `reopenLandsOnlyAfterTheReopenDelay` pins the re-open's 50 ms boundary
    /// and its single notification, and the debounce tests pin 150 ms and
    /// their counts.
    @Test func atomicSaveReopensAndKeepsStreamLive() async throws {
        try await Self.withWatchedFile { f in
            // Warm-up: prove the dispatch source is registered and delivering
            // before the rename. `DispatchSource.resume()` registers its kqueue
            // filter asynchronously, and unlike a write a rename cannot be
            // retried against the same temp file, so liveness is established
            // first rather than assumed.
            await Self.writeUntilArmed(f)
            try await Self.stepUntil(f, by: FileWatcher.debounceInterval,
                                     until: "the warm-up write notified") { f.yields.count >= 1 }

            // A write never re-opens, so no FD has closed for this path yet.
            let closedBeforeRename = FileWatcher.closedFDCount(forPath: f.path)
            #expect(closedBeforeRename == 0,
                    "a write must not re-open the watched path: observed \(closedBeforeRename) closed FD(s)")

            let replacement = Self.makeTempFile(contents: "replaced")
            defer { try? FileManager.default.removeItem(at: replacement) }
            // Hoisted out of `#expect` so the String-to-C-pointer conversion
            // stays in a plain call argument position.
            let renamed = rename(replacement.path, f.path)
            #expect(renamed == 0, "rename(2) over the watched path failed: errno=\(errno)")

            // The rename's `.delete` arms the re-open timer, and stepping by
            // `reopenDelay` fires it. The re-open cancels the pre-rename source,
            // whose cancel handler closes its FD. Once the re-open has fired
            // nothing is armed, so the last wait is for that close, which runs
            // on the stream's utility-QoS queue.
            try await Self.stepUntil(f, by: FileWatcher.reopenDelay,
                                     until: "the re-open closed the pre-rename FD") {
                FileWatcher.closedFDCount(forPath: f.path) >= 1
            }

            // Still live: a real write to the re-opened file still notifies.
            // First flush any timer a late warm-up event left pending, so its
            // notification cannot pass for this write's: one plain advance of a
            // full window fires every timer already in the ledger, and
            // `settle()` gives its yield the turn to land.
            await f.clock.advance(by: FileWatcher.debounceInterval)
            await settle()
            let before = f.yields.count
            // `performReopen()` built and resumed a new dispatch source, so the
            // registration race that `writeUntilArmed` writes again for applies
            // here too, as it did to the warm-up.
            await Self.writeUntilArmed(f)
            // One-sided in the passing direction: a yield that lands after
            // `before` was read without coming from this write — the re-open's
            // own, or one from a warm-up timer task that started too late for
            // the flush — satisfies "greater" too.
            try await Self.stepUntil(f, by: FileWatcher.debounceInterval,
                                     until: "the re-opened stream notified for a new write") {
                f.yields.count > before
            }
        }
    }

    // MARK: - Default clock (tier 2, real time — the only test that reaches the real sleep)

    /// Tier 2 on the **production default clock**, and the only test here that
    /// actually reaches `clock.sleep` with it: construct `FileWatcher()` with no
    /// clock argument, write (again only if the first write was lost to the
    /// registration race), and wait out the real ~150 ms window for the first
    /// notification.
    ///
    /// What it asserts is that the notification arrives. The `== 1` poll reads
    /// the count once it is nonzero, so it fails if a second notification has
    /// already landed by that read; nothing bounds a second one that lands
    /// later, so the test does not establish that exactly one is delivered.
    ///
    /// Why it earns a real wait: every other test in this suite would stay green
    /// if the production default were swapped for a virtual clock, or if the sleep
    /// were taken on some clock other than the injected one — the lifecycle
    /// tests never write, and the debounce tests inject their own clock. This is
    /// the only assertion that fails in either case. The wait is bounded polling
    /// for an event that MUST occur (assertion-hygiene rule 3), not a timing
    /// tolerance: the retry loop below is bounded by the production debounce
    /// itself, and the poll after it takes the suite's shared fast-pass hang
    /// guard — orders of magnitude above the 150 ms it is waiting on, and the
    /// cheapest budget in the suite (nothing else in this test can pay a
    /// deadline).
    @Test func defaultClockDeliversOneRealDebouncedNotification() async {
        let url = Self.makeTempFile()
        defer { try? FileManager.default.removeItem(at: url) }

        let yields = Counter()
        let watcher = FileWatcher()  // No clock argument: this is the point of the test.
        let stream = watcher.changes(for: url.path)
        let consumer = Task { for await _ in stream { yields.record() } }

        // Same `DispatchSource.resume()` registration race `writeUntilArmed`
        // exists for, but there is no arm counter behind a real clock, so the
        // retry observes the notification itself. Each attempt waits out three
        // full windows before retrying — long enough that a merely slow first
        // event has normally produced its yield before a retry is written. A
        // retry that does race a slow event can cause a second notification;
        // the `== 1` below catches it only if it has landed by the poll's
        // first read.
        for _ in 0..<4 {
            Self.appendByte(to: url.path)
            let attemptDeadline = ContinuousClock.now.advanced(by: FileWatcher.debounceInterval * 3)
            while yields.count == 0, ContinuousClock.now < attemptDeadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            if yields.count > 0 { break }
        }

        await Self.poll("the real 150 ms debounce delivered its first notification, and no second by this read",
                        observing: { yields.count }) { $0 == 1 }

        consumer.cancel()
        _ = await consumer.value
    }

    // MARK: - Fixture

    /// Everything a test on a virtual clock needs, all `Sendable` so the
    /// consuming `Task` and the polling helpers can share it.
    private struct Fixture: Sendable {
        let path: String
        /// The clock to advance. Production sees the `RecordingClock`
        /// wrapper around it; virtual time is this clock's.
        let clock: EventDrivenTestClock
        /// Number of entries to `sleep` on the clock — not of live timers: a
        /// task cancelled before it ran still enters `sleep` and counts.
        let armed: Counter
        /// Number of `AsyncStream` elements the consumer has received.
        let yields: Counter
        /// Runs the stream's event handler for one event, synchronously on the
        /// stream's own queue, and returns once the handler has finished. From
        /// `FileWatcher.changesAndEventDelivery(for:)`; see the suite header
        /// for which tests use it and why.
        let deliver: @Sendable (DispatchSource.FileSystemEvent) -> Void
        let consumer: Task<Void, Never>
    }

    /// A `Clock` that delegates to an `EventDrivenTestClock` and counts every
    /// entry to `sleep`.
    ///
    /// Why the count is needed: the clock's arming wait only answers "is
    /// *anything* suspended". It returns at once while an earlier timer is
    /// still pending, so it cannot tell the real-event test that a later
    /// write's event has been handled; and it cannot tell a boundary test that
    /// every timer task has run, because a cancelled task never registers.
    /// Counting entries turns both into positive, pollable facts:
    /// `writeUntilArmed` waits for the count to rise, and
    /// `writesWithinOneWindowCollapseToOneNotification` waits for it to reach
    /// three before it reads the ledger.
    ///
    /// The count is taken on entry, before the base clock checks for
    /// cancellation, so a task cancelled before it ran is counted too.
    ///
    /// Delegating (the `CancelOnResumeClock` shape) rather than reimplementing
    /// keeps virtual time exactly the base clock's, so `requireAdvanceWhenArmed`
    /// on the base clock sees every sleep production arms through this wrapper.
    private struct RecordingClock: Clock {
        let base: EventDrivenTestClock
        let armed: Counter

        var now: EventDrivenTestClock.Instant { base.now }
        var minimumResolution: Swift.Duration { base.minimumResolution }

        func sleep(until deadline: EventDrivenTestClock.Instant,
                   tolerance: Swift.Duration?) async throws {
            armed.record()
            try await base.sleep(until: deadline, tolerance: tolerance)
        }
    }

    /// Lock-guarded counter shared between the consuming `Task` (arbitrary
    /// executor), the dispatch queue, and the test body.
    private final class Counter: Sendable {
        private let state = OSAllocatedUnfairLock<Int>(initialState: 0)
        var count: Int { state.withLock { $0 } }
        func record() { state.withLock { $0 += 1 } }
    }

    /// Real temp file + real dispatch source + injected `EventDrivenTestClock`,
    /// torn down unconditionally, including when the body throws. The stream
    /// comes from `changesAndEventDelivery(for:)`, so a boundary test delivers
    /// its events with `f.deliver` and a real-event test writes to `f.path`,
    /// both against the same real source.
    ///
    /// Two one-sidednesses to keep in mind when reading any `yields.count`
    /// assertion in this suite — both make the counts a lower bound, never an
    /// exact figure:
    ///
    /// - The stream is `.bufferingNewest(1)`, so a burst of yields the consumer
    ///   has not drained yet collapses. Notification counts can therefore
    ///   *under*-report and never over-report, which is why
    ///   `writesWithinOneWindowCollapseToOneNotification` pins "one timer
    ///   pending" on the clock's ledger rather than on the count.
    /// - The `#expect(count == 0, "must not notify early")` checks read the
    ///   counter after `settle()`, which proves absence only up to the settle
    ///   window, so a pathologically late stale yield could arrive after the
    ///   read. They can false-PASS but never false-FAIL.
    private static func withWatchedFile(_ body: (Fixture) async throws -> Void) async throws {
        let url = makeTempFile()
        // `defer`, not a trailing call: a temp file must not survive a failing
        // body.
        defer { try? FileManager.default.removeItem(at: url) }

        let clock = EventDrivenTestClock()
        let armed = Counter()
        let yields = Counter()
        let watcher = FileWatcher(clock: RecordingClock(base: clock, armed: armed))
        // Built here, synchronously, and NOT inside the consuming Task:
        // `changesAndEventDelivery(for:)` opens the file and resumes the
        // dispatch source before it returns, so both are in place before the
        // body's first write or delivery. The stream also buffers the newest
        // element, so nothing is lost if the consumer has not started
        // iterating yet.
        let watched = watcher.changesAndEventDelivery(for: url.path)
        let stream = watched.changes
        // A `Task` inheriting `@MainActor` mirrors production, where the
        // consumer is a SwiftUI `.task`.
        let consumer = Task { for await _ in stream { yields.record() } }

        // A strict clock wait in the body throws; the teardown below must run
        // regardless, so the error is held and rethrown at the end.
        var bodyError: (any Error)?
        do {
            try await body(Fixture(path: url.path, clock: clock, armed: armed, yields: yields,
                                   deliver: watched.deliver, consumer: consumer))
        } catch {
            bodyError = error
        }

        consumer.cancel()
        _ = await consumer.value

        // No wait for the FD to close. Cancelling the consumer only *issues*
        // `src.cancel()`, so `close(fd)` may still be in flight in the source's
        // GCD cancel handler when this returns, but the close it counts is
        // counted against this fixture's own path, which no other test watches.
        // A late close therefore cannot land in another test's assertion. The
        // tests that assert the close poll for it themselves.
        if let bodyError { throw bodyError }
    }

    // MARK: - Helpers

    private static func makeTempFile(contents: String = "hi",
                                     sourceLocation: SourceLocation = #_sourceLocation) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("filewatcher-test-\(UUID().uuidString).txt")
        #expect(FileManager.default.createFile(atPath: url.path, contents: Data(contents.utf8)),
                sourceLocation: sourceLocation)
        return url
    }

    /// Appends a byte to the watched file, writing again until the armed count
    /// rises: the real-event test's way to learn that a real write has reached
    /// the watcher. `atomicSaveReopensAndKeepsStreamLive` calls it for the
    /// first write against each of the stream's two dispatch sources — the
    /// one the stream starts with, for the warm-up, and the one
    /// `performReopen()` installs after the rename — so both calls write to a
    /// freshly resumed source.
    ///
    /// Why a loop and not a single write: `DispatchSource.resume()` registers
    /// its kqueue filter asynchronously on the source's own queue, so a write
    /// issued right after a source is resumed can land before the source is
    /// watching and be lost forever — which would leave the following wait for
    /// an armed timer running out its whole hang guard. Writing again is the
    /// remedy for that race, and a write lost to it is not reported: it is how
    /// a fresh source behaves, not a defect. Only a call that arms nothing
    /// within `timeout`, however many writes it made, records an issue. This
    /// is bounded polling on real IO (assertion-hygiene rule 3), not a timing
    /// assertion. Virtual time does not move here, and the debounce is
    /// trailing-edge, so each extra write merely re-arms a timer at the same
    /// virtual deadline.
    ///
    /// **What returning establishes**: a timer task entered `sleep`
    /// (`RecordingClock` records on entry), so a real event reached the
    /// watcher's handler, which is the only creator of those tasks. It does
    /// **not** establish two things:
    ///
    /// - That this was the write's last event. Measured here, one
    ///   `appendByte` usually reaches the handler **twice**, as `.write` and
    ///   `.extend`, and the second can be handled after the caller has moved
    ///   virtual time.
    /// - That the arm came from this write. `RecordingClock` records on entry
    ///   to `sleep` even for a task that was cancelled before it ran, so a task
    ///   an earlier event created, starting late, counts just the same.
    ///
    /// Nor does the counter discriminate producers — it counts *every* entry to
    /// `sleep`, re-open sleeps included, so only "strictly more than before" is
    /// meaningful. Its callers therefore assert liveness only — conditions
    /// that stay true however late an event lands, stepped with `stepUntil` —
    /// and a test that needs an exact boundary delivers its events with
    /// `Fixture.deliver` instead.
    ///
    /// The late start in the second bullet leaves one residual: a cancelled
    /// task that starts late counts as an arm, so the helper can return for a
    /// write the source lost, and the next `stepUntil` then waits up to its
    /// own bound for a sleeper and throws `NoSleeperArmed` if none registers.
    /// The exit is not tightened with the clock's sleeper ledger, because a
    /// helper that kept writing until a sleeper registered would cancel, with
    /// each retry, the not-yet-started task it is waiting for: each write's
    /// event replaces the newest timer task, and a task cancelled before it
    /// starts never registers.
    private static func writeUntilArmed(_ f: Fixture,
                                        // Matches `poll`'s default: the arm this waits for is
                                        // recorded by a `Task` that the dispatch source's event
                                        // handler creates, so it inherits utility QoS and is starved
                                        // by the same CI contention. Shared saturated-pass budget —
                                        // see the suite header.
                                        timeout: Duration = TestDeadlines.saturatedPass,
                                        pollInterval: Duration = .milliseconds(25),
                                        sourceLocation: SourceLocation = #_sourceLocation) async {
        let before = f.armed.count
        let start = ContinuousClock.now
        let deadline = start.advanced(by: timeout)
        // Per-write settling window: how long one write is given to arm a timer
        // before it is taken as lost to the registration race and written
        // again. Exceeding it costs only another write, which the callers'
        // liveness conditions absorb, so it asserts nothing. Healthy delivery is
        // low single-digit milliseconds, but the CI contention that reddened
        // this suite inflated sub-second siblings to 22.9 s; at 4 s a merely
        // slow delivery is normally waited for rather than written over, and
        // `timeout` still affords many attempts.
        let attemptWindow: Duration = .seconds(4)
        var writes = 0
        repeat {
            appendByte(to: f.path, sourceLocation: sourceLocation)
            writes += 1
            // Each write gets its own settling window before it is taken as
            // lost. Probing `armed` synchronously right after the write would
            // always read stale — GCD delivers the event on the source's own
            // queue — so every call would write at least twice.
            let attemptDeadline = min(ContinuousClock.now.advanced(by: attemptWindow), deadline)
            while f.armed.count <= before, ContinuousClock.now < attemptDeadline {
                try? await Task.sleep(for: pollInterval)
            }
            if f.armed.count > before { return }
        } while ContinuousClock.now < deadline
        Issue.record(
            Failure("""
                FileWatcher armed no new timer within \(timeout) \
                (\(ContinuousClock.now - start) elapsed): armed count is \
                \(f.armed.count), was \(before) before \(writes) write(s) to \(f.path). \
                The dispatch source never delivered the write event.
                """),
            sourceLocation: sourceLocation
        )
    }

    /// Steps virtual time by `step`, one armed sleeper at a time, until
    /// `condition` holds — `EventDrivenTestClock.advanceUntil` with this
    /// suite's budget, for the real-event test.
    ///
    /// A fixed advance is the wrong instrument on real events: an event
    /// handled late arms its timer from a later virtual time, and one advance
    /// sized for the expected timer would leave that one unfired. Stepping
    /// fires whatever arms until the condition holds, so lateness costs steps
    /// rather than a missed deadline, and the condition is also watched
    /// between steps, so the healthy path usually costs one advance.
    ///
    /// Each arming wait is one `TestDeadlines.saturatedPass` hang guard: a real
    /// event's timer task is unstructured and has to be given a thread, and
    /// once nothing re-arms the wait is for the effect itself, which lands
    /// through the `@MainActor` consumer or the utility-QoS cancel handler.
    /// If nothing arms and the condition never holds, `advanceUntil` throws
    /// `NoSleeperArmed`. It returns `false` only under cancellation, which
    /// belongs to whatever cancelled the test, so that ends the test here
    /// rather than running its next step.
    private static func stepUntil(_ f: Fixture,
                                  by step: Duration,
                                  until what: String,
                                  sourceLocation: SourceLocation = #_sourceLocation,
                                  _ condition: @escaping @Sendable () -> Bool) async throws {
        let held = try await f.clock.advanceUntil(what,
                                                  by: step,
                                                  timeout: TestDeadlines.saturatedPass,
                                                  sourceLocation: sourceLocation) { condition() }
        if !held { throw CancellationError() }
    }

    private static func appendByte(to path: String,
                                   sourceLocation: SourceLocation = #_sourceLocation) {
        guard let handle = FileHandle(forWritingAtPath: path) else {
            Issue.record("could not open \(path) for writing", sourceLocation: sourceLocation)
            return
        }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data("x".utf8))
    }

    /// Bounded poll for a condition driven by real scheduling or real GCD
    /// teardown (cancel handlers, `onTermination`, `AsyncStream` delivery).
    ///
    /// `timeout` is a **hang guard, not a tolerance window**: the healthy path
    /// exits on the first probe, and only genuinely broken teardown ever pays
    /// the full deadline. The loops this replaces polled `10 × 20 ms = 200 ms`,
    /// which *was* a tolerance window — thin enough to lose under CI load
    /// (assertion-hygiene rule 2).
    ///
    /// The default covers the fast counters, whose producer is the consuming
    /// `Task` and the `AsyncStream` machinery. Callers waiting on `close(fd)`
    /// pass `fdCloseTimeout` instead — that one runs on the stream's serial
    /// utility-QoS queue, which a saturated runner starves harder. Both are the
    /// shared saturated-pass budget; the reasoning is in the suite header.
    ///
    /// Failure is recorded as an **error**, not as `#expect(cond, "…")` and not
    /// as `Issue.record("…")`: both of those render their message on a separate
    /// `↳` continuation line, and CI summaries quote only the primary line. That
    /// is why the real CI failure this budget was written for read
    ///
    ///     Expectation failed: condition(value → 0)
    ///
    /// which carries the observed value but names neither the counter nor what
    /// it was waiting for — two adjacent polls in the same test are then
    /// distinguishable only by column number. `Issue.record(_: some Error)`
    /// renders as `Caught error: <description>`, so description *and* observed
    /// value land in the primary line (rule 4, the `fileBytesUnmatched` shape).
    private static func poll(_ description: String,
                             timeout: Duration = TestDeadlines.saturatedPass,
                             pollInterval: Duration = .milliseconds(25),
                             sourceLocation: SourceLocation = #_sourceLocation,
                             observing observed: @escaping @Sendable () -> Int,
                             satisfies condition: @escaping @Sendable (Int) -> Bool) async {
        let start = ContinuousClock.now
        let outcome = await pollUntilTrue(timeout: timeout, pollInterval: pollInterval) { @Sendable in
            condition(observed())
        }
        // `.cancelled` means the harness ended the test; attribution is not ours.
        guard outcome == .timedOut else { return }
        // A read taken after the verdict, so it is the state that failed it.
        let value = observed()
        Issue.record(
            Failure("""
                FileWatcher: \(description) — observed \(value) after \
                \(ContinuousClock.now - start) (budget \(timeout))
                """),
            sourceLocation: sourceLocation
        )
    }

    /// Failure payload for `Issue.record(_: some Error)`, whose primary console
    /// line is `Caught error: <description>`. See `poll` for why the message
    /// has to travel as an error rather than as a comment.
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}
