import Darwin
import Foundation
import os
import Testing

@testable import TBDApp
import TBDShared
import TestSupport

/// Tier 2 throughout: a real temp file and a real `DispatchSource` deliver the
/// *event*, so this suite exercises the production kqueue path. What is virtual
/// is the *timer* — `FileWatcher` takes `clock: any Clock<Duration>`, so the
/// 150 ms debounce and the 50 ms re-open delay are asserted at exact virtual
/// boundaries instead of being waited out on a loaded runner.
///
/// Two deliberate splits:
///
/// - The debounce/re-open tests inject an `EventDrivenTestClock` (wrapped, see
///   `RecordingClock`) and never look at wall time for the behaviour under test.
/// - The lifecycle tests construct `FileWatcher()` with **no clock argument**.
///   That is deliberate, but it is *not* proof that the production default is
///   wired: none of them ever writes to the watched file, so none of them
///   reaches `clock.sleep`, and swapping the production default for a
///   virtual clock would leave all four green.
///   `defaultClockDeliversOneRealDebouncedNotification` is the single test that
///   closes that hole — default clock, a real write, a real ~150 ms wait.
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
/// positive read after an advance is a bounded `poll`, and every negative read
/// ("nothing notified yet", "nothing else notified") is preceded by `settle()`,
/// which hands the executor back so a yield that *would* land gets the chance
/// to before the counter is read.
///
/// ## Deadline budget
///
/// Every wait here is a **hang guard**, never a tolerance window: the healthy
/// path exits on its first probe (whole suite: ~0.6 s locally), and only a
/// genuinely broken watcher pays a deadline. A hang guard being *slow to fire*
/// is the property that distinguishes it from a wall-clock tolerance window,
/// which assertion-hygiene rule 2 forbids. Two tiers:
///
/// | Guard | Value | What it waits on |
/// |---|---|---|
/// | `poll` / `writeUntilArmed` default | `TestDeadlines.saturatedPass` | task scheduling, `AsyncStream` delivery, `clock.sleep` entry |
/// | `fdCloseTimeout` | `TestDeadlines.saturatedPass` | `close(fd)` in a GCD **cancel handler on the stream's serial utility-QoS queue** |
/// | `requireAdvanceWhenArmed` | 45 s | the clock's default arming guard; the arm is one hop from the recorded entry to `sleep` |
/// | `writeUntilArmed`'s `attemptWindow` | 4 s | **not a guard** — the threshold that decides "the event is gone" |
///
/// **The criterion these are sized against** is: the FIRST guard to fire must
/// get its named diagnostic out inside `.clockDriven`'s 300 s per-test limit,
/// otherwise the limit kills the test and reports an unnamed "wedged" instead
/// of observed state (rule 4). Healthy prefix ~0.6 s + the largest single
/// deadline = well under half the limit, for every test here.
///
/// It is deliberately *not* "the sum of every deadline in a test stays under
/// the limit". That framing was unachievable when the limit was 60 s and
/// `ClockTestSupport`'s handshake guard was 15 s used 2–3× per test; it is a
/// weak criterion rather than a wrong one, and it is not what these values are
/// sized against. Several of the deeper tests here — `atomicSaveReopensAndKeepsStreamLive`
/// chains three armed writes, three handshake guards, three polls and an FD
/// wait — have a paper cascade well past 300 s. That is consistent with the
/// invariant `.clockDriven`'s own doc comment states: only a test that is *already*
/// failing walks a full chain of timeouts, and its first guard has recorded a
/// named diagnostic before the limit can truncate anything.
///
/// **Why the guards are one shared constant rather than derived numbers.**
/// They used to be 8 s and 25 s, each fitted to a per-test sum against a 60 s
/// limit. Both were below the fast pass's healthy per-test latency: a hang
/// guard there is not competing with the work it watches but with a scheduler
/// running ~5000 tests on three threads, and a guard that fires on a green run
/// reports a scheduler, not a watcher. The
/// value is therefore `TestDeadlines.saturatedPass`, derived from that pass's
/// measured latency in one place
/// (`Tests/TestSupport/BoundedGateSupport.swift`) and re-derived in one place
/// when the population moves. `attemptWindow` deliberately keeps its own 4 s:
/// it is not a guard but the discriminator between "slow" and "lost", i.e. the
/// assertion itself.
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

        // `AsyncStream` runs its build closure during `init`, so both streams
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

        // This used to be a single `await Task.yield()`, which was the live
        // flake: `yield()` keeps this task RUNNABLE and re-enqueues it behind
        // every other runnable task in a 1300-test target, so it competes with
        // the very task it is waiting for and one turn guarantees nothing. The
        // poll below sleeps instead, which makes this task non-runnable and
        // hands the executor back — the same reasoning `Tests/CLAUDE.md`
        // documents for spinning `Task.yield()` against a task being waited on.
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

    // MARK: - Debounce (tier 2: real FS event, virtual timer)

    /// Tier 2. Several writes inside one window collapse to a single
    /// notification, and it lands only at the full `debounceInterval`.
    ///
    /// No virtual time elapses between the writes, so every one of them arms
    /// its timer at the same virtual deadline — which is exactly what makes the
    /// boundary assertion below unambiguous. (`writeUntilArmed` may itself
    /// write more than once; extra writes inside the same window are more of
    /// the input this test collapses, not a confound.)
    @Test func writesWithinOneWindowCollapseToOneNotification() async throws {
        try await Self.withWatchedFile { f in
            await Self.writeUntilArmed(f, firstWriteAfterResume: true)
            await Self.writeUntilArmed(f)
            await Self.writeUntilArmed(f)

            // Discriminating by TIMING, not by yield count: `continuation.yield()`
            // has two producers — the debounce task and `performReopen()` on a
            // successful re-open — so a bare "one yield" assertion has two ways
            // to pass. 150 ms is the debounce, 50 ms the re-open; landing on the
            // 150 ms boundary is what pins the producer.
            //
            // The early and the confirming assertion cover two DIFFERENT
            // production defects — they are not one belt and one brace:
            //
            // - Delete `scheduleDebouncedNotify`'s `Task.isCancelled` guard and
            //   the EARLY assertion below goes red. Cancelling a task suspended
            //   on a clock resumes it with `CancellationError` at `cancel()`
            //   time and removes its suspension, so the two superseded sleeps
            //   resume during the second and third `writeUntilArmed` above — no
            //   advance involved. `try?` swallows the error, `yieldIfActive()`
            //   finds the stream still live, and the stale yields land before
            //   virtual time has moved at all.
            // - Delete `i.debounceTask?.cancel()` instead — never cancel a
            //   superseded debounce — and the early assertion stays green: all
            //   three sleeps simply run to the same virtual deadline. The
            //   CONFIRMING re-assertion at the bottom is what reddens then, and
            //   that is the mutation it was measured against.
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
    /// very next millisecond.
    @Test func nothingFiresUntilTheFullIntervalElapsed() async throws {
        try await Self.withWatchedFile { f in
            await Self.writeUntilArmed(f, firstWriteAfterResume: true)

            try await f.clock.requireAdvanceWhenArmed(by: FileWatcher.debounceInterval - .milliseconds(1))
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
    /// The second `writeUntilArmed` is what makes this sound rather than
    /// hopeful: it waits until a *new* sleep is armed, at the restarted
    /// deadline, before the advance below crosses the original one. Production
    /// cancels the pending timer before it creates the replacement, in one
    /// critical section, so if the arm the test saw was recorded by the late
    /// write's replacement timer, the original timer was cancelled before that
    /// arm, however late the dispatch queue's thread handled the write. Virtual
    /// time is still short of the original deadline then, so the original
    /// timer has not passed its guard and cannot notify. Returning does not
    /// prove that the arm it saw is that timer's, nor that every event the late
    /// write produced has been handled; `writeUntilArmed` explains both. Either
    /// gap would fail RED here, not pass silently.
    @Test func lateWriteRestartsTheWindow() async throws {
        try await Self.withWatchedFile { f in
            await Self.writeUntilArmed(f, firstWriteAfterResume: true)
            try await f.clock.requireAdvanceWhenArmed(by: .milliseconds(100))
            await settle()
            #expect(f.yields.count == 0)

            await Self.writeUntilArmed(f)

            // Now at virtual 100 with a deadline at 250. Advancing 149 crosses
            // the ORIGINAL deadline (150) — if the window had not restarted,
            // this is where the stale notification would land. `advance` does
            // not run the woken task, so `settle()` gives a stale fire its turn
            // before the negative read; without it the read passes vacuously.
            try await f.clock.requireAdvanceWhenArmed(by: FileWatcher.debounceInterval - .milliseconds(1))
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
    @Test func separatedWritesNotifyTwice() async throws {
        try await Self.withWatchedFile { f in
            await Self.writeUntilArmed(f, firstWriteAfterResume: true)
            try await f.clock.requireAdvanceWhenArmed(by: FileWatcher.debounceInterval)
            await Self.poll("first window notified",
                            observing: { f.yields.count }) { $0 == 1 }

            await Self.writeUntilArmed(f)
            try await f.clock.requireAdvanceWhenArmed(by: FileWatcher.debounceInterval)
            await Self.poll("second window notified",
                            observing: { f.yields.count }) { $0 == 2 }

            // Confirming advance, same reason as the sibling debounce tests:
            // `poll` exits on the first read that satisfies it, so on its own it
            // proves only "at least two" — a notify-per-write regression would
            // pass through 2 on its way to 3+. Plain `advance(by:)` deliberately:
            // both windows have fired, no sleeper is registered, and
            // `requireAdvanceWhenArmed` would throw `NoSleeperArmed`.
            await f.clock.advance(by: FileWatcher.debounceInterval)
            await settle()
            let settled = f.yields.count
            #expect(settled == 2,
                    "two separated writes must notify exactly twice: observed \(settled)")
        }
    }

    /// Tier 2. Atomic save: `rename(2)` a different file over the watched path.
    /// The watched inode is unlinked, so the source reports `.delete`, and the
    /// watcher re-opens the path after `reopenDelay` — 50 ms, not 150 ms, which
    /// is what distinguishes the re-open producer of `yield()` from the
    /// debounce producer.
    @Test func atomicSaveReopensAndKeepsStreamLive() async throws {
        try await Self.withWatchedFile { f in
            // Warm-up: prove the dispatch source is registered and delivering
            // before the rename. `DispatchSource.resume()` registers its kqueue
            // filter asynchronously, and unlike a write a rename cannot be
            // retried against the same temp file, so liveness is established
            // first rather than assumed.
            await Self.writeUntilArmed(f, firstWriteAfterResume: true)
            try await f.clock.requireAdvanceWhenArmed(by: FileWatcher.debounceInterval)
            await Self.poll("watcher is live before the rename",
                            observing: { f.yields.count }) { $0 == 1 }

            let replacement = Self.makeTempFile(contents: "replaced")
            defer { try? FileManager.default.removeItem(at: replacement) }
            // Hoisted out of `#expect` so the String-to-C-pointer conversion
            // stays in a plain call argument position.
            let renamed = rename(replacement.path, f.path)
            #expect(renamed == 0, "rename(2) over the watched path failed: errno=\(errno)")

            // The rename's `.delete` event arms the re-open sleep; the strict
            // wait is what establishes the event was delivered. `settle()` then
            // gives an early re-open its turn before the negative read.
            try await f.clock.requireAdvanceWhenArmed(by: FileWatcher.reopenDelay - .milliseconds(1))
            await settle()
            #expect(f.yields.count == 1, "the re-open must not land before reopenDelay")

            await f.clock.advance(by: .milliseconds(1))
            await Self.poll("re-open notified",
                            observing: { f.yields.count }) { $0 == 2 }
            // The previous epoch's source is cancelled by the re-open, so its
            // FD is closed — the "we never leak" half of the atomic-save story.
            // It is the only FD this path has closed so far: the warm-up wrote,
            // and a write never re-opens. Utility-QoS cancel handler, so the
            // long deadline: load-tolerant, not load-independent.
            await Self.poll("the pre-rename FD was closed, and only it",
                            timeout: Self.fdCloseTimeout,
                            observing: { FileWatcher.closedFDCount(forPath: f.path) }) { $0 == 1 }

            // Still live: a write to the re-opened inode still debounces.
            // `firstWriteAfterResume: true` because `performReopen()` built and
            // resumed a BRAND NEW dispatch source, so the asynchronous kqueue
            // registration race genuinely applies again — this is the one place
            // in the suite where a retry is legitimately silent rather than
            // reported as event loss.
            await Self.writeUntilArmed(f, firstWriteAfterResume: true)
            try await f.clock.requireAdvanceWhenArmed(by: FileWatcher.debounceInterval)
            await Self.poll("re-opened stream still debounces",
                            observing: { f.yields.count }) { $0 == 3 }
        }
    }

    /// Tier 2. Teardown while a debounce timer is **armed and pending** must
    /// still complete: `onTermination` runs (live count back to zero) and the
    /// dispatch source's cancel handler closes the FD.
    /// `closedFDCount(forPath:)` is the load-bearing half — deleting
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
            await Self.writeUntilArmed(f, firstWriteAfterResume: true)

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

    // MARK: - Default clock (tier 2, real time — the only test that reaches the real sleep)

    /// Tier 2 on the **production default clock**, and the only test here that
    /// actually reaches `clock.sleep` with it: construct `FileWatcher()` with no
    /// clock argument, write once, wait out the real ~150 ms window.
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
        // event has already produced its yield, so a retry racing it would show
        // up as a second notification and redden the `== 1` below rather than
        // being absorbed.
        for _ in 0..<4 {
            Self.appendByte(to: url.path)
            let attemptDeadline = ContinuousClock.now.advanced(by: FileWatcher.debounceInterval * 3)
            while yields.count == 0, ContinuousClock.now < attemptDeadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            if yields.count > 0 { break }
        }

        await Self.poll("the real 150 ms debounce delivered exactly one notification",
                        observing: { yields.count }) { $0 == 1 }

        consumer.cancel()
        _ = await consumer.value
    }

    // MARK: - Fixture

    /// Everything a debounce test needs, all `Sendable` so the consuming `Task`
    /// and the polling helpers can share it.
    private struct Fixture: Sendable {
        let path: String
        /// The clock to advance. Production sees the `RecordingClock`
        /// wrapper around it; virtual time is this clock's.
        let clock: EventDrivenTestClock
        /// Number of sleeps production has armed on the clock.
        let armed: Counter
        /// Number of `AsyncStream` elements the consumer has received.
        let yields: Counter
        let consumer: Task<Void, Never>
    }

    /// A `Clock` that delegates to an `EventDrivenTestClock` and counts every
    /// armed sleep.
    ///
    /// Why the count is needed: the clock's arming wait only answers "is
    /// *anything* suspended", so it cannot tell a superseded debounce still
    /// being cleaned up from the fresh one a later write just armed. Counting
    /// arms turns "the FS event was delivered and the timer re-armed" into a
    /// positive, pollable fact instead of something inferred from elapsed wall
    /// time.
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
    /// torn down unconditionally, including when the body throws.
    ///
    /// Two one-sidednesses to keep in mind when reading any `yields.count`
    /// assertion in this suite — both make the counts a lower bound, never an
    /// exact figure:
    ///
    /// - The stream is `.bufferingNewest(1)`, so a burst of yields the consumer
    ///   has not drained yet collapses. Notification counts can therefore
    ///   *under*-report and never over-report.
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
        // `AsyncStream`'s build closure runs during `init`, so the FD is open
        // and the dispatch source resumed before the first write below. The
        // stream also buffers the newest element, so nothing is lost if the
        // consumer has not started iterating yet.
        let stream = watcher.changes(for: url.path)
        // A `Task` inheriting `@MainActor` mirrors production, where the
        // consumer is a SwiftUI `.task`.
        let consumer = Task { for await _ in stream { yields.record() } }

        // A strict clock wait in the body throws; the teardown below must run
        // regardless, so the error is held and rethrown at the end.
        var bodyError: (any Error)?
        do {
            try await body(Fixture(path: url.path, clock: clock, armed: armed, yields: yields, consumer: consumer))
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

    /// Appends a byte to the watched file, retrying until the watcher has armed
    /// a **new** sleep on the clock.
    ///
    /// Why a loop and not a single write: `DispatchSource.resume()` registers
    /// its kqueue filter asynchronously on the source's own queue, so a write
    /// issued right after `changes(for:)` returns can land before the source is
    /// watching and be lost forever — which would leave the following
    /// `requireAdvanceWhenArmed` waiting out its whole hang guard. This is bounded
    /// polling on real IO (assertion-hygiene rule 3), not a timing assertion.
    ///
    /// Timing-neutral by construction: virtual time does not move here, and the
    /// debounce is trailing-edge, so each extra write merely re-arms a timer at
    /// the same virtual deadline.
    ///
    /// **What returning establishes, exactly**: production entered
    /// `clock.sleep` for a *new* timer — `RecordingClock` records the arm on
    /// ENTRY to `sleep`. Production cancels the timer it replaces before it
    /// creates the new one, under one lock, so a task that records an arm was
    /// created after the timer it replaces was cancelled. Returning does
    /// **not** establish two things:
    ///
    /// - That the new arm came from this write's event. `RecordingClock`
    ///   records on entry to `sleep` even for a task that was cancelled before
    ///   it ran, so a task an earlier event created, starting late, counts just
    ///   the same.
    /// - That every event this write produces has been handled. Measured here,
    ///   one `appendByte` usually arms **twice**, because `.write` and
    ///   `.extend` arrive as two handler invocations, and the second can be
    ///   handled after the caller has moved virtual time.
    ///
    /// Nor does the counter discriminate producers — it counts *every* sleep
    /// armed on the clock, re-open sleeps included, so it conflates them the
    /// same way a raw yield count would. So this is a liveness signal, not a
    /// write count; only "strictly more than before" is meaningful.
    ///
    /// - Parameter firstWriteAfterResume: pass `true` only for the first write
    ///   against a freshly-`resume()`d dispatch source (stream start, or just
    ///   after a re-open installed a new source), where losing the event is the
    ///   documented GCD registration race above and retrying is legitimate. For
    ///   any later write the source has already proven it delivers, so a dropped
    ///   event is a production defect — see the `Issue` below. Defaults to the
    ///   strict reading so a new call site does not silently paper over one.
    private static func writeUntilArmed(_ f: Fixture,
                                        firstWriteAfterResume: Bool = false,
                                        // Matches `poll`'s default: the arm this waits for is
                                        // recorded by a `Task` that the dispatch source's event
                                        // handler creates, so it inherits utility QoS and is starved
                                        // by the same CI contention. Shared saturated-pass budget —
                                        // see the suite header.
                                        timeout: Duration = TestDeadlines.saturatedPass,
                                        pollInterval: Duration = .milliseconds(25),
                                        sourceLocation: SourceLocation = #_sourceLocation) async {
        let before = f.armed.count
        let deadline = ContinuousClock.now.advanced(by: timeout)
        // Per-write settling window, and the load-sensitive number in this
        // helper: exceeding it does not just cost a retry, it *records the
        // event-loss Issue below*. At 250 ms that made it a wall-clock tolerance
        // window on real GCD delivery (assertion-hygiene rule 2) — healthy
        // delivery is low single-digit milliseconds, but the CI contention that
        // reddened this suite inflated sub-second siblings to 22.9 s, so a merely
        // slow delivery would have been reported as production event loss. 4 s
        // is a threshold for "the event is gone", not a latency budget, and still
        // affords a second attempt inside `timeout`.
        let attemptWindow: Duration = .seconds(4)
        var writes = 0
        repeat {
            appendByte(to: f.path, sourceLocation: sourceLocation)
            writes += 1
            // Each write gets its own settling window before we consider it lost.
            // Probing `armed` synchronously right after the write would always
            // read stale — GCD delivers the event on the source's own queue — so
            // a retry would be the NORMAL path and the event-loss Issue below
            // would be pure noise. (It was, until this loop was reshaped.)
            let attemptDeadline = min(ContinuousClock.now.advanced(by: attemptWindow), deadline)
            while f.armed.count <= before, ContinuousClock.now < attemptDeadline {
                try? await Task.sleep(for: pollInterval)
            }
            if f.armed.count > before { return }
            if writes == 1, !firstWriteAfterResume {
                // Not the registration race: this source has already delivered
                // at least one event, so a lost write is production event loss —
                // exactly what this suite exists to catch. Reported once, and the
                // loop still retries, so the test fails here with a diagnosis
                // instead of wedging on the next `requireAdvanceWhenArmed`.
                Issue.record(
                    Failure("""
                        FileWatcher missed a write against an already-registered dispatch source \
                        (\(f.path)) within \(attemptWindow): armed count is still \(before). \
                        Retrying, but this is event loss, not the resume() registration race.
                        """),
                    sourceLocation: sourceLocation
                )
            }
        } while ContinuousClock.now < deadline
        Issue.record(
            Failure("""
                FileWatcher armed no new timer within \(timeout): armed count is \
                \(f.armed.count), was \(before) before \(writes) write(s) to \(f.path). \
                The dispatch source never delivered the write event.
                """),
            sourceLocation: sourceLocation
        )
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
