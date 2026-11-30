import Dispatch
import Foundation
import Testing

// Thread-blocking gates in tests, and the two things they need to be safe.
//
// Several suites hold a piece of production work still at a chosen instant —
// freeze a date provider on its first call, hold a receive loop mid-loop, hold
// a teardown mid-stop — while the test observes the world around it. The seam
// they reach is a *synchronous* closure, so the only way to hold it is to
// block the thread running it: `DispatchSemaphore.wait()`, released by the
// test.
//
// WHICH THREAD gets blocked is the whole safety question, and it is decided by
// the caller, not by the gate.
//
// ## 1. Never block a cooperative-pool thread — `gateHoldingTask`
//
// A blocked thread is gone until the gate is released. When that thread
// belongs to Swift's cooperative pool the loss is shared: the pool is only as
// wide as the machine has cores (CI's `macos-26-arm64` runner has 3), every
// suspended task in the process needs a thread from it, and the statement that
// would release the gate is itself async work needing one. Park as many gates
// as the pool is wide and no thread can reach any `signal()`; the process
// stops making progress permanently.
//
// That is not hypothetical: it turned `main` red. All ~4050 tests run in one
// process with no concurrency cap, and on the 3-thread runner the pass went
// silent for ~23 minutes and died on the step's 30-minute `timeout-minutes`
// having reported zero test failures. No per-test `.timeLimit` fired either —
// a blocked thread is exactly where cooperative cancellation cannot reach.
//
// Bounding the wait does not fix that. A bounded wait still owns its thread
// for the whole deadline, so the gates stop wedging the process and instead
// starve it: on the first bounded run the four date-seam suites held pool
// threads for their full 120 s while ~43 innocent tests in suites with no gate
// of their own blew their own 90 s and 120 s hang-catchers. The cure is to
// keep the blocking OFF the pool entirely — start the task that will hold a
// gate with `gateHoldingTask`, which pins it (and every default-actor hop it
// makes) to threads these tests own.
//
// Gates reached from a dedicated `Thread` never had the problem and need
// nothing: `FDVendingServer` delivers to its sinks from a dedicated receive
// thread. `WorktreeDeletionQueue` reaches its gates from dispatch queues,
// which keeps them off the cooperative pool but does NOT give them dedicated
// threads. Its small fixed counts keep a plain bounded
// `waitForGate`; the executor below cannot share libdispatch workers with them,
// because many simultaneous gate tasks can consume every such worker.
//
// ## 2. Bound every wait anyway — `waitForGate`
//
// The bound is the safety net under the rule above, not a substitute for it.
// An author who adds a gate and starts it with a plain `Task` gets a named
// failing test naming the gate instead of an anonymous 30-minute job timeout —
// the same reason `test.yml`'s own `timeout-minutes` comment gives for
// existing. Every gate in this repo goes through `waitForGate` so there is one
// seam to find and one deadline to re-derive.

/// Runs jobs on threads the test process owns rather than on Swift's
/// cooperative pool, so a task that blocks inside a gate cannot starve
/// unrelated tests.
///
/// Task executor preference is inherited by child tasks and — per SE-0417 —
/// also carries into *default* actors, so a handler that hops through
/// `RPCRouter`, a store actor and `CodexTranscriptActivityTracker` keeps
/// running here for the whole call. TBD declares no custom `unownedExecutor`
/// anywhere in `Sources/`, so there is no actor along these paths that would
/// pull the job back onto the pool.
///
/// Every enqueued task job gets a real `Thread`, not a concurrent dispatch
/// queue. Dispatch queues do not own threads; enough blocking jobs on one can
/// consume libdispatch's workers and starve unrelated queue work. A task job is
/// one synchronous continuation: its thread exits when that continuation
/// completes or suspends, and the next continuation gets another thread. Gate
/// tasks follow finite test-only RPC paths, so this bounded resumption churn is
/// preferable to sharing either of the process-wide worker pools they test.
///
/// **Its threads run at `.userInitiated` (25), above the pool's medium (21),
/// because what runs here must run promptly whatever the pool is doing.** A
/// gate's holder, the hand-off that releases it, a latch's run and a reply a
/// fake daemon holds open come here precisely so that a saturated pool cannot
/// delay them; `gateHoldingTask`'s pattern for a releasing hand-off that must
/// complete "whatever the pool is doing" depends on it. A gate holder spends
/// its time blocked, so the priority costs the pool almost nothing. Long
/// CPU-bound work at this QoS is a different matter — it takes the pool's
/// cores outright — so it goes to ``BatchExecutor`` instead.
public final class GateExecutor: TaskExecutor, @unchecked Sendable {
    /// One per process. The executor holds no state; the shared instance
    /// exists so `gateHoldingTask` does not mint a queue per call site.
    public static let shared = GateExecutor()

    /// The name every job thread carries. Exposed so a test can tell "on a
    /// thread these tests own" from "on the cooperative pool" — which is the
    /// only way to pin SE-0417's inheritance rule rather than remember it.
    public static let threadName = "com.tbd.tests.gate-executor"

    /// The QoS every job thread runs at; see the type's comment for why.
    public static let qualityOfService: QualityOfService = .userInitiated

    private init() {}

    public func enqueue(_ job: consuming ExecutorJob) {
        runOnThreadOfItsOwn(
            UnownedJob(job), on: asUnownedTaskExecutor(),
            threadName: Self.threadName, qualityOfService: Self.qualityOfService)
    }
}

/// Runs CPU-heavy test work on threads the test process owns, below the
/// cooperative pool's priority, so the rest of the pass keeps its cores and
/// this work fills the CPU they leave idle.
///
/// It is ``GateExecutor``'s mechanism — a task executor preference that
/// carries into child tasks and default actors, and a new `Thread` for every
/// job — at `.utility` QoS (17) instead of `.userInitiated` (25). Every task
/// in a pass runs at medium priority (21) on the pool
/// (`TaskPriorityParityTests`), and macOS runs a runnable thread of higher QoS
/// ahead of it. So a test body that computes for seconds without suspending
/// belongs here, not on the pool, where it holds one of the few threads, and
/// not on ``GateExecutor``, where it outranks the pool.
///
/// The evidence is three runs of fast pass 2b on CI's 3-core runner, with
/// three libghostty-against-SwiftTerm corpus suites running on
/// `.userInitiated` threads: about 4,400 tests finished in the first ~15 s,
/// then only 4–30 per 10 s for 20–55 s, until the longest corpus suite ended,
/// then about 1,700 in a burst. A completion rate near zero, rather than a
/// slower one, is strict priority at work, not merely too few cores. On a slow
/// runner that stall failed tests with timing of their own:
/// `MacNotificationManagerClickTests`' held-click tests at about 72 s and
/// `SessionHistoryTailFirstOpenTests`' 45 s wait.
///
/// **Nothing that must run promptly comes here.** A thread below the pool can
/// wait for the pool to go idle, so a gate's holder or hand-off, a measured
/// duration, or a side that must run alongside another thread stays on
/// ``GateExecutor``. Work here is still timed by its test's `.timeLimit`, which
/// keeps running while the pool goes first. A suite that uses this executor
/// is `.serialized`, because every job gets a thread of its own: in parallel,
/// every case would get one.
public final class BatchExecutor: TaskExecutor, @unchecked Sendable {
    /// One per process. The executor holds no state.
    public static let shared = BatchExecutor()

    /// The name every job thread carries, so a test can check from inside its
    /// work that the preference reached it, rather than quietly running on the
    /// pool.
    public static let threadName = "com.tbd.tests.batch-executor"

    /// The QoS every job thread runs at: below the pool's medium (21).
    public static let qualityOfService: QualityOfService = .utility

    private init() {}

    public func enqueue(_ job: consuming ExecutorJob) {
        runOnThreadOfItsOwn(
            UnownedJob(job), on: asUnownedTaskExecutor(),
            threadName: Self.threadName, qualityOfService: Self.qualityOfService)
    }
}

/// Runs one task job on a new `Thread`, named and prioritized as given, until
/// the job completes or suspends; then the thread exits. Both executors above
/// enqueue this way and differ only in the name and the QoS.
private func runOnThreadOfItsOwn(
    _ job: UnownedJob, on executor: UnownedTaskExecutor,
    threadName: String, qualityOfService: QualityOfService
) {
    let thread = Thread {
        job.runSynchronously(on: executor)
    }
    thread.name = threadName
    thread.qualityOfService = qualityOfService
    thread.start()
}

/// Starts a task that is expected to block on a `waitForGate`, on threads that
/// are not Swift's cooperative pool.
///
/// Ordinarily use this for the ONE side that gets held. The other side — the
/// work the test runs while the gate is closed, and the `signal()` that
/// releases it — stays on the pool, which is the point: it needs a thread,
/// and this call is what guarantees one is left.
///
/// **That assumes the pool can be reached.** When a suite shares the test
/// process with one that deliberately saturates the pool —
/// `BoundedGateWaitTests`'s whole subject, which parks every cooperative
/// thread for up to ``TestGate/deadline`` — a releasing side left on the pool
/// may not run at all, and the hand-off that releases the gate needs
/// `gateHoldingTask` too, not just the held side. The sanctioned pattern for
/// that case runs both the held side and the `signal()`-equivalent hand-off
/// through `gateHoldingTask`, so the hand-off completes whatever the pool is
/// doing.
///
/// **The preference stops at an unstructured task.** SE-0417 carries a task
/// executor preference into child tasks (`async let`, task groups) and into
/// default actors, and *not* into `Task {}` or `Task.detached`. So this call
/// covers the operation's own frames and the actors it hops through, but not
/// work a callee hands to an unstructured task — `ShutdownLatch` does exactly
/// that, deliberately, so a cancelled signal handler cannot abandon a shutdown
/// other callers are awaiting. Work beyond such a hop is scheduled on the
/// cooperative pool however its caller was started, so a gate released from
/// there is subject to the pass's scheduling latency and must be bounded by
/// ``TestDeadlines/saturatedPass`` rather than by a snappier number. It is not
/// pinning a thread, and no call-site change can move it. What can move it is
/// the callee taking the executor itself: `ShutdownLatch(executor:)` exists
/// for tests, and `ServerShutdownLatchTests` builds a latch on
/// `GateExecutor.shared` so nothing it waits on touches the pool. A server
/// whose internal init forwards the executor — `SocketServer`'s
/// `shutdownExecutor:` — gives a test that reaches the latch through `stop()`
/// the same handle, as `SocketServerSocketOwnershipTests` uses it. On the app
/// side, `DaemonClient(rpcExecutor:)` is the handle for a fake daemon that
/// holds a reply: the client waits for every reply in `recv` on a detached
/// task, so a held reply blocks that task's thread, and `HistoryPaneActionTests`
/// passes `GateExecutor.shared` to keep it off the pool. Where a
/// server builds its latch with the default, there is no such handle, and the
/// bound is still the only thing yours to get right. `BoundedGateWaitTests`
/// pins the rule.
public func gateHoldingTask<Success: Sendable>(
    _ operation: @escaping @Sendable () async -> Success
) -> Task<Success, Never> {
    Task(executorPreference: GateExecutor.shared) { await operation() }
}

/// The handshake budget a bounded wait gets in a saturated pass.
///
/// One literal, two typed accessors, because the value is consumed as a
/// `Duration` by the poll-loop helpers and as a `TimeInterval` by the
/// `Date`-arithmetic ones. It lives here, next to ``TestGate/deadline``, for
/// two reasons: it is the value that deadline must dominate — so a change to
/// either that is not checked against the other is a bug, and adjacency is
/// what makes that checkable — and it is reachable from both
/// `Tests/TBDDaemonTests` and `Tests/TBDDaemonLiveTests`, which is what keeps
/// `ciSafeDeadline` and `ProviderEventsSupervisorTests.saturatedWaitDeadline`
/// one constant rather than two that can drift apart unnoticed.
///
/// The derivation itself — why 120 s, and what re-derives it — stays with
/// `ciSafeDeadline` in `Tests/TBDDaemonTests/CISafeDeadline.swift`,
/// which is where the reasoning about population and contention lives.
public enum TestDeadlines {
    /// 120 s, as a `TimeInterval` for `Date`-based waits.
    public static let saturatedPassSeconds: TimeInterval = 120

    /// The same 120 s, as a `Duration` for poll-loop waits.
    public static let saturatedPass: Duration = .seconds(saturatedPassSeconds)

    /// How long, in whole seconds, a test's child process sleeps when it must
    /// outlive every wait that checks it: five `saturatedPass` budgets, so a
    /// child that is gone inside such a wait was ended rather than having
    /// finished its sleep, and one that has to be alive afterwards still is.
    /// Derived from `saturatedPassSeconds`, so it moves with it. The lifetime is
    /// a backstop: ending the child is still the spawning test's job.
    public static let outlivingChildSeconds: Int = Int(saturatedPassSeconds) * 5
}

/// Carries a bounded wait's OBSERVED state on the primary failure line
/// (assertion-hygiene rule 4: `#expect(cond, "…")` and `Issue.record(String)`
/// both demote the message to a trailing `↳` line that CI summaries drop; only
/// `Issue.record(_: some Error)` survives). `observed` is nil when the caller
/// supplied no reporter — the text then matches the no-reporter wording exactly.
public struct BoundedWaitTimeout: Error, CustomStringConvertible {
    public let what: String
    public let observed: String?
    public let deadline: Duration

    public init(what: String, observed: String?, deadline: Duration) {
        self.what = what
        self.observed = observed
        self.deadline = deadline
    }

    public var description: String {
        let seen = observed.map { " — observed \($0)" } ?? ""
        return "timed out waiting for \(what)\(seen) after polling up to \(deadline)"
    }
}

/// Poll every 10 ms until `condition`, recording an Issue at the caller's
/// source location after `deadline`. A final post-deadline re-check absorbs
/// sleep slices that overshoot the deadline AFTER the condition became true
/// (observed live as `timedOut(got: N, want: N)` at loadavg ~40).
///
/// It lives here, beside ``TestDeadlines`` whose value it defaults to, for the
/// same reason that constant does: `Tests/TBDDaemonTests` and
/// `Tests/TBDDaemonLiveTests` both need it, and neither can import the other.
///
/// `observed` renders what the waiter actually saw at the moment it gave up; it
/// is evaluated only on the failing path. Supply it for any wait whose
/// condition is uninformative on its own ("2 health events" says nothing about
/// how many arrived).
///
/// **The diagnostic reports the state that decided the failure, not the state
/// at report time** (assertion-hygiene rule 4 — the
/// `fileBytesMismatch(expected: 6150, actual: 6150)` shape). `observed` and
/// `condition` are two closures over the same growing state, so reading
/// `observed` *after* the last `condition()` lets an event that lands in the
/// gap print the self-contradictory `timed out waiting for 2 health events —
/// observed 2`. The order below closes that: `observed` is captured first, and
/// the condition is then re-checked once more, so anything that arrived while
/// the diagnostic was being composed makes this a PASS rather than a
/// contradictory failure. The counters these waits watch are monotone, so a
/// condition that is false after the capture was false at the capture too —
/// the reported state and the verdict are consistent by construction.
///
/// Returns whether the condition was met (false on timeout) so callers that
/// index into results afterwards can abort via `#require` instead of trapping
/// out of range; count/equality-checking callers may ignore the result.
@discardableResult
public func waitFor(
    _ what: String, deadline: Duration = TestDeadlines.saturatedPass,
    observed: (@Sendable () async -> String)? = nil,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @Sendable () async -> Bool
) async throws -> Bool {
    let end = ContinuousClock.now + deadline
    while ContinuousClock.now < end {
        if await condition() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    if await condition() { return true }
    // Capture BEFORE deciding to fail, then re-check: see the doc comment.
    let seen = await observed?()
    if await condition() { return true }
    Issue.record(
        BoundedWaitTimeout(what: what, observed: seen, deadline: deadline),
        sourceLocation: sourceLocation)
    return false
}

/// How long a bounded gate wait tolerates before it reports itself.
///
/// **Sized to dominate the longest legitimate hold, not to be snappy.** A gate
/// is held for as long as the test's own observation takes, and the outer
/// observations are themselves hang-catchers sized against a loaded runner:
/// a gate can be held across a `waitUntil` bounded by
/// ``TestDeadlines/saturatedPass``, the value `ciSafeDeadline` carries. A
/// gate deadline below that would go red on a merely slow machine, and a
/// spuriously red CI is worse than the bug this bound exists to report. 150 s
/// clears `saturatedPass`'s 120 s by 30 s while staying a small fraction of
/// the 30-minute step budget, so a wedge reports in minutes instead of
/// consuming the job.
///
/// It also stays inside the shared fast-pass suite limit,
/// `.fastPassBounded` / `.clockDriven` (`.timeLimit(.minutes(5))`, 300 s),
/// leaving 150 s for the rest of an ordinary test after one full gate timeout
/// — the same invariant `Tests/CLAUDE.md` derives for `ciSafeDeadline` and the
/// clock's arming waits. Re-derive it together with those two when the test
/// population moves materially.
public enum TestGate {
    public static let deadline: Duration = .seconds(150)
}

/// Thrown-shaped diagnostic for an expired gate.
///
/// `Issue.record(_: some Error)` is the only form that puts this text on the
/// **primary** failure line; `Issue.record(String)` and `#expect(_, "…")`
/// demote it to a trailing `↳` line that CI summaries drop. See
/// `Tests/CLAUDE.md`, "Timeout errors must report observed state".
public struct TestGateTimeout: Error, CustomStringConvertible {
    public let gate: String
    public let after: Duration

    public init(gate: String, after: Duration) {
        self.gate = gate
        self.after = after
    }

    public var description: String {
        """
        test gate "\(gate)" was never signalled within \(after) — the releasing \
        statement did not run in time. Three causes, and they need different \
        fixes. (1) The holding side was started with a plain `Task` rather than \
        `gateHoldingTask`, so it blocked a cooperative-pool thread the release \
        needed: move it. (2) The release runs on the pool beyond an unstructured \
        `Task` in a callee the test constructs — SE-0417 does not carry an \
        executor preference into `Task {}`, so `gateHoldingTask` at the call \
        site does not reach it: inject the executor into the callee instead, as \
        `ShutdownLatch(executor:)` allows. (3) The hop sits inside production \
        code the test does not construct, so nothing can move it and it was \
        merely starved: size the bound at `TestDeadlines.saturatedPass`. \
        See Tests/TestSupport/BoundedGateSupport.swift.
        """
    }
}

extension DispatchSemaphore {
    /// Waits for this gate, giving up after `timeout` and recording a named
    /// test issue instead of parking the thread forever.
    ///
    /// On a healthy machine the gate is signalled long before the deadline, so
    /// the ordering guarantee the gate provides is exactly what it was with a
    /// bare `wait()` — nothing this call does weakens it. The deadline is a
    /// hang-catcher: it asserts nothing and costs a passing run nothing.
    ///
    /// - Parameters:
    ///   - name: What is being held, in enough detail to identify the site
    ///     from a CI log alone.
    ///   - timeout: Defaults to ``TestGate/deadline``; override only with a
    ///     reason.
    /// - Returns: `true` if the gate was signalled, `false` if it expired.
    ///   Ignorable — the recorded issue is the report — but returned so a
    ///   caller that can act on the distinction may.
    ///
    /// Note: a gate reached from a plain dispatch queue or `Thread` has
    /// neither `Test.current` nor `Configuration.current` — both are
    /// task-locals. Swift Testing then names the failure «unknown» and, rather
    /// than lose an event it cannot route, posts it to *every* registered
    /// event handler, so one expiry prints as several identical lines. Where
    /// the test owns the thread, reach the gate from `gateHoldingTask`
    /// instead: it is still off the cooperative pool, and being a task it
    /// carries the context that attributes the failure to the test. Where
    /// production code owns the thread — a receive loop, a dispatch callback —
    /// «unknown» is the price. The process unwedging is the point; the test's
    /// own downstream assertions then fail with their own names.
    @discardableResult
    public func waitForGate(
        _ name: String,
        timeout: Duration = TestGate.deadline,
        sourceLocation: SourceLocation = #_sourceLocation
    ) -> Bool {
        let seconds = Double(timeout.components.seconds)
            + Double(timeout.components.attoseconds) / 1e18
        guard wait(timeout: .now() + seconds) == .success else {
            Issue.record(
                TestGateTimeout(gate: name, after: timeout),
                sourceLocation: sourceLocation)
            return false
        }
        return true
    }
}
