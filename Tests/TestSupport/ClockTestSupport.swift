import Foundation
import Testing

// Shared clock seams for the test-hardening program
// (`docs/specs/2026-07-24-test-hardening-design.md` §5).
//
// §5's governing rule is **`Duration` is behavior, `Date` is data**: production
// types take `clock: any Clock<Duration> = ContinuousClock()` for delays,
// debounces, timers and deadlines, and a `now: @Sendable () -> Date` (or
// `date: Date = Date()`) parameter for timestamps that get persisted or
// compared. This file and `EventDrivenTestClock.swift`, which holds the test
// clock, are the *only* places those two seams get test-side helpers. No slice
// should roll its own test clock, advance helper, or mutable-clock date source
// — if something here is missing or wrong, change it here so all five
// consuming slices move together.

// MARK: - Hang guard

public extension Trait where Self == TimeLimitTrait {
    /// **The** hang guard for a suite or test that runs in the fast parallel
    /// pass. One dial, shared by every such site; ``clockDriven`` is this value
    /// under a name that says *why* a clock-driven suite needs it.
    ///
    /// **(a) The value is derived from the pass's measured latency, not from
    /// how long the test ought to take.** Swift Testing runs the whole
    /// population in one process with no concurrency cap, on a 3-thread CI
    /// runner, so a test's *reported* duration is mostly time suspended waiting
    /// for a thread. Mined from CI runs: fast pass 1a
    /// (`^TBDDaemonTests\.[A-O]`, ~3200 tests) reported a slowest test of
    /// 51.7–86.5 s, 86.5 s on a slow runner; fast pass 1b (the rest of the
    /// daemon target, ~3900 tests) 22.5–38.5 s; fast pass 2 (everything else,
    /// ~7200 tests), measured as one step, 67.2–94.5 s (p90 55–79 s, p99
    /// 66–93 s), with 101.7 s the worst on record. Split into 2a and 2b, pass
    /// 2's slowest tests reported 41.0 s and 37.5 s on one green run (p90
    /// 34.1 s and 29.4 s). The largest green maxima on record are pass 1's:
    /// 111.7 s in 1a and 107.4 s in 1b, on runs where every in-memory test
    /// database ran the whole migration chain. `ciSafeDeadline`'s ~18 s margin
    /// is applied to pass 2's tail, not pass 1's, because pass 1's reported
    /// time includes the wait for a test body to start, which no bound inside
    /// the body pays; this limit, which bounds a whole test, is sized against
    /// pass 1's records too. A limit of one minute sits inside pass 1a's range
    /// of slowest tests and **below the p99** of every healthy one-step pass 2
    /// measured — it is a coin flip on green runs, and it fired that way on
    /// three `TerminalLockedAccessTests` tests at the same instant, twice in
    /// five days, with no hang anywhere. Five minutes (300 s) clears the
    /// largest maximum on record, 111.7 s, by about 2.7x while staying a small
    /// fraction of the step budget.
    /// The full derivation — how 300 s composes with `ciSafeDeadline` (120 s)
    /// and the arming waits (45 s), and the invariant the three satisfy
    /// together — is on ``clockDriven`` below; re-derive all of them together
    /// when the population moves materially.
    ///
    /// **(b) The rule: a fast-pass suite uses this trait rather than a literal
    /// `.timeLimit`, unless the limit is itself the regression detector.** A
    /// hang guard asserts nothing and costs a passing run nothing, so there is
    /// no reason for two of them to carry different numbers — a per-suite
    /// literal is a second dial that nobody re-derives when the population
    /// moves, and every one of them in this tree was reasoned from a runtime
    /// measured on an idle machine. The exception is a limit the test *depends*
    /// on: where a child must outlive the limit, or a regressed drain must, the
    /// number is a mutation-verified proof and raising it disarms the proof with
    /// nothing going red. Those live in the tier-3 target, which runs
    /// `--no-parallel` on an idle machine and never sees this saturation, and
    /// they pin their own `.timeLimit(.minutes(1))` with the reason in their
    /// suite docs: `SubprocessTimeoutStarvationTests` (a `sleep 90` child must
    /// outlive the limit), `GitManagerTimeoutTests` and `SubprocessTimeoutTests`
    /// (a regressed EOF-waiting drain must outlive it). Don't tidy those to this
    /// trait; do reach for it everywhere else.
    ///
    /// An inner bounded wait keeps its own, smaller deadline — this limit is the
    /// outer backstop that lets that wait's named diagnostic land instead of
    /// being truncated into a bare "Time limit was exceeded".
    static var fastPassBounded: Self { .timeLimit(.minutes(5)) }

    /// Suite/test trait for anything driven by a virtual test clock
    /// (`EventDrivenTestClock`).
    ///
    /// The known failure mode of virtual time (§5, "Known failure mode") is
    /// that a tier-1 test awaiting a test-clock sleep nobody advances hangs
    /// **forever** — no assertion fails, no output appears, the whole `swift
    /// test` run just stops. That is far worse than a red test, because CI
    /// burns its job timeout and the failure names no suite.
    ///
    /// This bounds it. The value is not a performance budget — it is a
    /// hang-catcher, and Swift Testing expresses time limits in whole minutes,
    /// so the only dial available is an integer count of them. A clock-driven
    /// tier-1 test should still finish in milliseconds; if it takes minutes, it
    /// is wedged, and you want the failure attributed to the test rather than
    /// to the runner.
    ///
    /// **Why 5, not 1.** The floor argument (whole minutes) says the limit
    /// cannot be *smaller* than a minute; it never argued that one minute was
    /// right. What pins the value from below are the two wall-clock waits a
    /// clock-driven test can sit on: an arming wait (45 s, the default guard
    /// on `EventDrivenTestClock`'s waits) and `ciSafeDeadline` (120 s,
    /// `Tests/TBDDaemonTests/CISafeDeadline.swift`). A clock-driven suite that
    /// consumes the latter races the two values, so they must be derived
    /// together.
    ///
    /// The invariant is **not** "every chained wait in a test fits inside this
    /// limit". `waitFor` is non-throwing on timeout, so chains are real. The
    /// invariant is:
    /// **this limit must afford the first full deadline plus the rest of an
    /// ordinary test.** The first timeout's `Issue.record` fires immediately
    /// with its named diagnostic, so it survives even if this limit later
    /// truncates the test; chains beyond the first belong to a test that is
    /// already failing, and truncating those is deliberate.
    ///
    /// 5 minutes = 300 s satisfies that:
    /// - one `waitFor` (120 s) + one arming wait (45 s) = 165 s ✓
    /// - two `waitFor` = 240 s ✓
    /// - two arming waits = 90 s ✓ — this keeps the original "a test that
    ///   waits twice must afford both waits" property the one-minute pairing
    ///   was reasoned from
    /// - one gate held to `TestGate.deadline` (150 s) leaves 150 s for the rest
    ///   of the test ✓
    ///
    /// 300 s stays far above any legitimate clock-driven run, which finishes in
    /// milliseconds.
    ///
    /// **The margin is thin, and it is worth naming how thin.** Do not read
    /// "300 s" as comfortable headroom — existing chains sit near it, all
    /// consistent with the invariant (only an already-failing test
    /// ever pays a full chain of timeouts), but with nothing to spare.
    /// Count each arming wait as one full guard when you tally a chain —
    /// `requireSleeperArmed`, and `requireAdvanceWhenArmed`, which waits for a
    /// sleeper before it advances — and count each
    /// `EventDrivenTestClock.FireRecorder.next()` the same way.
    /// - The poller chains look deep on paper —
    ///   `GatedIntervalSleepTests.returnsAfterExpectedPollCount` pays six
    ///   guards (3 `requireAdvanceWhenArmed` + 2 `requireSleeperArmed` + 1
    ///   `FireRecorder.next()`) for 270 s, 30 s under this limit;
    ///   `GatedIntervalSleepTests.boundaryIsExact` pays five for 225 s — but
    ///   they are on `EventDrivenTestClock`'s strict waits, where a missed
    ///   arming throws before anything advances, so the chain stops at the
    ///   first bad step. Their one non-throwing guard, `next()`, sits last
    ///   with nothing behind it to inherit the run, so at most one 45 s guard
    ///   elapses in any single run and 270 s describes a run that cannot
    ///   happen (see "The event-driven clock" below).
    ///
    /// **If these start tripping, shorten the chain — do not raise this limit.**
    /// The limit is derived from `TestDeadlines.saturatedPass` through the
    /// invariant above and moves only when that constant does; a chain that
    /// trips it is shortened, never answered by raising the limit.
    /// `Tests/CLAUDE.md` already requires advance chains to stay in single
    /// digits, and a 5-deep chain is at the edge of that rule; injecting pacing
    /// values to cross a threshold in 2–3 advances is the remedy. Raising 300 s
    /// buys room for chains that only an already-failing test walks, and costs
    /// every genuinely wedged test that much longer to be attributed.
    ///
    /// **Scope: this is sized for the fast parallel pass.** Every input above —
    /// the pass's test population, the arming latency it inflates, the two
    /// wall-clock waits it makes expensive — is a property of the in-process
    /// parallel run. Tier-3 suites in `Tests/TBDDaemonLiveTests` execute in the
    /// quiet pass (`--filter '^TBDDaemonLiveTests\.' --no-parallel`, idle
    /// machine), where arming latency is milliseconds and none of that applies.
    ///
    /// So a tier-3 suite whose time limit is its **regression detector** rather
    /// than a hang guard must pin its own `.timeLimit` instead of inheriting
    /// this one — a raise here would silently disarm the proof, with nothing
    /// going red to say so. Precedent, all pinned to `.timeLimit(.minutes(1))`
    /// with the reasoning in their suite docs:
    /// `SubprocessTimeoutStarvationTests` (a `sleep 90` child must outlive the
    /// limit), `GitManagerTimeoutTests` and `SubprocessTimeoutTests` (a
    /// regressed EOF-waiting drain must outlive it). Don't widen those to
    /// `.clockDriven` for consistency's sake.
    ///
    /// **It is ``fastPassBounded`` under another name, and deliberately so.**
    /// Everything derived above is a property of the fast parallel pass rather
    /// than of virtual time, so a clock-driven suite and a suite that merely
    /// waits on a subprocess want the same number; keeping one dial is what
    /// stops the two drifting. The two names exist because the *reason* differs
    /// — here it is the never-advanced test-clock sleep — and the reason is
    /// what a reader needs at the call site.
    static var clockDriven: Self { .fastPassBounded }
}

// MARK: - Date

/// A mutable, thread-safe source of "now" for the `Date`-as-data seam.
///
/// Backs the `now: @Sendable () -> Date` parameter that §5 (shared contract 2)
/// standardizes for timestamps that get persisted or compared (`lastUsedAt`,
/// hibernation stamps). It replaces wall-clock freshness windows in
/// assertions — the flake shape where `resolve_success_bumpsLastUsedAt` blew a
/// 5-second tolerance by 0.11 s under CI load.
///
/// Deliberately a lock-guarded `final class`, not an `actor`: the seam it feeds
/// is a **synchronous** `() -> Date`, which an actor cannot satisfy without
/// making every timestamping call site `async`. The lock is uncontended in
/// practice (a test sets it, production code reads it).
public final class TestDateSource: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    /// - Parameter start: default is a fixed, recognizable instant
    ///   (2023-11-14T22:13:20Z) so failure output is stable and obviously
    ///   synthetic rather than "whenever CI ran".
    public init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.value = start
    }

    public var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }

    public func advance(by seconds: TimeInterval) {
        lock.withLock { value += seconds }
    }

    /// The closure to hand to the production seam. It reads through to the
    /// current value on every call, so mutations made *after* injection are
    /// observed — that is the whole point.
    public var provider: @Sendable () -> Date {
        { [self] in now }
    }
}
