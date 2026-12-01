import Darwin
import Foundation
import Testing
@testable import TBDApp
import TestSupport

/// Tier 2: drives `LocalPTYTerminalRepresentable.Coordinator`'s real
/// `cleanup()` against a real `PTYProcess` and a real forked child. No daemon,
/// no `~/tbd` — a bare `Coordinator()` with only `ptyProcess` set takes every
/// other branch of `cleanup()` as a nil no-op.
///
/// **This is the suite that pins the bug.** `ChildReaperTests` proves the
/// helper reaps, but it would stay green if someone deleted the
/// `ChildReaper.reap` call from `cleanup()`. These tests reproduce the
/// production sequence end to end — spawn a child that will not exit on its
/// own, tear the coordinator down, and require the child to be gone — so they
/// go red if the reap call is removed: `terminate()` has cancelled the exit
/// monitor by then, and nothing else waits on the child.
///
/// **Why `dispatchQueue: .main` and not an injected background queue.**
/// Production leaves `PTYProcess`'s `dispatchQueue` at its default, `.main`,
/// putting the exit monitor on main; `startChild` passes the same, because
/// any other queue would test a configuration TBD never uses. That is only
/// sound because this process genuinely drains the main queue
/// (`Tests/CLAUDE.md`), so the monitor is live rather than merely idle — the
/// child outlives the coordinator precisely because `cleanup()` cancels that
/// live monitor, which is the behavior under test.
///
/// **These tests are deliberately NOT `@MainActor`, and each takes exactly one
/// main-actor hop.** They need main only for the steps that are main-isolated
/// — `startProcess` (whose delegate callback asserts main isolation) and
/// `cleanup()` — so each test batches all of those into a single
/// `MainActor.run`, and everything else (every poll, every `waitpid`) happens
/// off it. Both halves were measured under full-suite load: the `@MainActor`
/// version re-acquired main at each of ~200 poll resumptions and blew the 60 s
/// limit on four tests, and a version that merely moved the polls off main but
/// still took four separate hops blew it on two. Main is contended by hundreds
/// of other main-isolated tests in that pass, so the count of hops is the
/// thing to keep small — and never wait for main-queue work while occupying
/// the main queue.
///
/// **How these tests wait: an event, not a window.** `cleanup()` registers its
/// reap synchronously with `ChildReaper` before it returns, so a drain
/// requested after `cleanup()` returns covers it —
/// `ChildReaper.drainPendingReaps` is that drain. When it fires, the reap has
/// *run to completion*, so "the child still exists" means the reap did not
/// reap, full stop. There is no poll anywhere in this suite and therefore no
/// scheduling window to mistake for a bug (nor a bug to mistake for
/// scheduling: a polling test can only report "still there after N tries").
/// The drain's own cost is bounded by the longest-lived child in the process
/// — see `ChildReaper.drainPendingReaps` for the process-wide caveat.
///
/// **The drain wait is itself bounded, and by its own guard rather than by
/// the suite limit.** It waits on `waitpid` calls `ChildReaper` documents as
/// unbounded, and neither a parked `waitpid` nor a `withCheckedContinuation`
/// awaiting a callback that never runs can be cancelled by Swift Testing — so
/// an unguarded wait would wedge the run instead of reddening one test.
/// `drainPendingReaps(within:)` in `ChildReapDrainSupport.swift` races the
/// drain against a 30 s guard, reports a stuck reap with its observed state,
/// and each call site SIGKILLs and reaps its own child on that path. That guard
/// is what the nightly ledger recorded firing in every test of this suite,
/// night after night, when the reaper still ran on a private concurrent dispatch
/// queue: with the process's ~64 constrained workers all parked by other
/// suites' subprocess reads, neither the reap nor the drain could start. The
/// reaper now runs each reap on a thread of its own and calls back from it, so
/// nothing on this path waits for a libdispatch worker.
///
/// **Why `.fastPassBounded`.** A coarse outer backstop for the ordinary case of
/// a merely slow test — not the guard that catches a stuck reap, which it
/// cannot do (above). What the limit has to afford is a test that fails through
/// the 30 s barrier guard and still gets to report: the guard plus the disposal
/// and assertions that follow it, which is ~35 s of budget. The reason that
/// budget is not simply a written-out minute is that a minute is not spare in
/// this pass — it is *below* the p90 reported duration of a healthy test in it,
/// because reported duration here is mostly time suspended behind thousands of
/// other runnable tests. So the number is the shared dial and the
/// 30 s guard is checked against it, not against a locally-invented literal.
/// See `.fastPassBounded` in `Tests/TestSupport/ClockTestSupport.swift`.
///
/// **Probe children are disposed of before anything can fail.** Assertions run
/// last, after every child this suite spawned has been ended and reaped,
/// because a `defer` registered *after* a throwing `#require` never runs at
/// all — and the probes are `sleep 120` that no production path under test
/// ends. Be precise about what that costs, since the sloppy version of this
/// claim is "they orphan to launchd" and they measurably do not: every child
/// here is on a PTY this process owns, and closing the master fd SIGHUPs it
/// (measured directly — the child goes to `Z` within half a second), so
/// process exit collects them all. What a mis-ordered disposal actually leaves
/// is a live `sleep 120` and an unreaped pid for the *rest of the run*, on
/// every failing iteration, in a process that already runs ~4500 tests. That
/// is worth ordering correctly on its own; it is not the launchd-orphan story.
/// No TBD-owned store is touched.
@Suite("Terminal teardown reaps its PTY child", .fastPassBounded)
struct TerminalTeardownReapTests {

    /// Everything a one-shot test needs out of its single main-actor hop.
    private struct OneShotRun {
        let first: StartedChild
        let probe: StartedChild
        let stillHeld: Bool
    }

    /// What the kill test needs out of its single main-actor hop: the child,
    /// and how long the synchronous `cleanup()` call alone took.
    private struct TimedTeardown {
        let child: StartedChild
        let cleanupTook: Duration
    }

    /// `OneShotRun` plus how long the first, real `cleanup()` took. The
    /// LocalPTY one-shot test owes the same promptness check as the kill test,
    /// since its first teardown is the same `sleep 120` kill.
    private struct TimedOneShotRun {
        let run: OneShotRun
        let firstCleanupTook: Duration
    }

    /// The `sleep` lifetime, in seconds, of a child that LocalPTY teardown must
    /// kill: long enough that only a kill ends it inside ``cleanupHangGuard``.
    private static let killedChildLifetimeSeconds = 120

    /// How long `cleanup()` may take before the kill it owes is reported as
    /// late: a quarter of the child's lifetime, so a child that outlived
    /// teardown cannot pass. A healthy `cleanup()` returns in milliseconds.
    ///
    /// Derived from the lifetime, not from `reapDrainHangGuard`, although both
    /// are 30 s today. The drain guard bounds an asynchronous wait, so it is
    /// sized against the suite limit and re-derived when the test population
    /// moves. This bound brackets one synchronous call inside the main hop, so
    /// it excludes the wait for main that dominates this suite's durations;
    /// the reader thread that call joins still needs CPU, which three orders
    /// of magnitude of margin absorb. What it has to stay is well under the
    /// lifetime: tied to the drain guard, a raise of that guard past 120 s
    /// would leave this check unable to fail.
    private static let cleanupHangGuard: Duration = .seconds(killedChildLifetimeSeconds / 4)

    /// The child is gone, but `cleanup()` took too long to have ended it
    /// promptly. Thrown last, after the drain and reap assertions have already
    /// passed — the child is gone and reaped by then, so there is nothing left
    /// to dispose of.
    private struct TeardownSignalledLate: Error, CustomStringConvertible {
        let pid: pid_t
        let cleanupTook: Duration
        let bound: Duration
        var description: String {
            "LocalPTYTerminalRepresentable cleanup() took \(cleanupTook) to return for PTY "
                + "child \(pid) (bound \(bound); a healthy one takes milliseconds). cleanup() "
                + "SIGTERMs the child, then PTYProcess.terminate() wakes and joins its reader "
                + "before it signals again. A figure near the child's "
                + "\(TerminalTeardownReapTests.killedChildLifetimeSeconds) s lifetime means "
                + "teardown killed nothing and the join waited for the child to exit on its "
                + "own — check that the early SIGTERM is still sent and that the reader's wake "
                + "pipe still ends its poll (PTYProcessTests pins the second directly). A figure "
                + "well short of it points to a reader stuck in a dataReceived call. Either way "
                + "the drain and reap assertions passed only because the child is gone."
        }
    }

    /// Throws ``TeardownSignalledLate`` when the real `cleanup()` took longer
    /// than ``cleanupHangGuard``. Call it last, after the reap assertions: by
    /// then the child is gone and reaped, so nothing is left to dispose of.
    private func requireSignalledPromptly(pid: pid_t, cleanupTook: Duration) throws {
        guard cleanupTook < Self.cleanupHangGuard else {
            throw TeardownSignalledLate(
                pid: pid, cleanupTook: cleanupTook, bound: Self.cleanupHangGuard)
        }
    }

    /// A child `PTYProcess` was asked to start, plus the error of a start that
    /// threw. `failure` is nil exactly when `pid > 0`.
    private struct StartedChild {
        let pid: pid_t
        let failure: (any Error)?

        /// The failed call's `errno`, or 0 for a start that did not throw.
        var failureErrno: Int32 { (failure as? PTYProcess.SpawnError)?.errnoValue ?? 0 }
    }

    /// Named diagnostic for "forkpty produced no pid", carrying the machine
    /// state that decides between the plausible causes (EAGAIN/ENOMEM vs pty
    /// exhaustion vs fd exhaustion).
    ///
    /// Thrown rather than `#expect`ed on purpose: assertion-hygiene rule 4 in
    /// `Tests/CLAUDE.md` — only `Issue.record(_: some Error)`, which a thrown
    /// error becomes, puts this text on the primary failure line; an
    /// `#expect(_, "…")` message is demoted to a `↳` line CI summaries drop,
    /// which is how the one field occurrence of this failure reached us as the
    /// bare, causeless "forkpty must have produced both pids".
    private struct ForkptyProducedNoPid: Error, CustomStringConvertible {
        let what: String
        let observedPIDs: [String]
        let failure: String
        let errnoValue: Int32
        let ttyDeviceCount: Int
        let openFileDescriptors: Int?
        let ptmxMax: Int?

        var description: String {
            let fds = openFileDescriptors.map(String.init) ?? "unavailable"
            let ptmx = ptmxMax.map(String.init) ?? "unavailable"
            return "PTYProcess.startProcess produced no pid for \(what): \(failure). "
                + "Observed pids: \(observedPIDs.joined(separator: ", ")). "
                + "errno of the failed call: "
                + "\(Self.errnoName(errnoValue)) (\(errnoValue), "
                + "\(String(cString: strerror(errnoValue)))). "
                + "/dev/ttys* entries: \(ttyDeviceCount); kern.tty.ptmx_max: \(ptmx); "
                + "open fds in this process (via /dev/fd, includes the probe's own): \(fds)."
        }

        /// Darwin has no `strerrorname_np`, so the handful of codes a failed
        /// `forkpty` can plausibly return are named here; anything else prints
        /// as its number with `strerror` text alongside.
        static func errnoName(_ value: Int32) -> String {
            switch value {
            case 0: return "none"
            case EAGAIN: return "EAGAIN"
            case ENOMEM: return "ENOMEM"
            case EMFILE: return "EMFILE"
            case ENFILE: return "ENFILE"
            case ENOENT: return "ENOENT"
            case ENXIO: return "ENXIO"
            case ENOSPC: return "ENOSPC"
            case EBUSY: return "EBUSY"
            case EINVAL: return "EINVAL"
            case EPERM: return "EPERM"
            case EACCES: return "EACCES"
            case EIO: return "EIO"
            default: return "errno \(value)"
            }
        }
    }

    private struct ChildSurvivedTeardown: Error, CustomStringConvertible {
        let pid: pid_t
        let state: String
        var description: String {
            "PTY child \(pid) still existed after cleanup() and after ChildReaper's queue "
                + "drained — observed \(state). The barrier means the reap block already ran to "
                + "completion, so teardown either enqueued no reap or reaped nothing; an "
                + "unreaped child is the <defunct> leak this fixes."
        }
    }

    /// `true` while the pid still names a process — running OR an unreaped
    /// zombie. Both are failures after teardown; the message distinguishes them.
    private func processExists(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }

    /// Distinguishes "still running" from "leaked as a zombie" for the
    /// diagnostic, using `WNOWAIT` so the probe does not itself reap.
    private func describeState(_ pid: pid_t) -> String {
        var info = siginfo_t()
        if waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG) == 0, info.si_pid == pid {
            return "an unreaped zombie (exited, still waitable)"
        }
        return processExists(pid) ? "a live process (never exited)" : "gone"
    }

    /// Ends and reaps a child that outlived teardown, given the state that was
    /// just observed for it. Only ever called on a failure path: on success the
    /// pid is already freed and signalling it could reach a recycled process.
    ///
    /// **Call only after a `drainPendingReaps` that returned `.drained`** —
    /// committing a `waitpid` while one of `ChildReaper`'s blocks may still be
    /// parked on the same pid is the two-waiter recycling hazard
    /// `ChildReaper`'s doc comment forbids. The stalled-barrier path is the one
    /// exception and is disposed of anyway: the `SIGKILL` keeps this `waitpid`
    /// bounded (an exiting child is either reaped here or returns `ECHILD` at
    /// once), and leaving a live `sleep` plus an unreaped pid behind for the
    /// rest of the run is the worse outcome.
    private func disposeSurvivor(_ pid: pid_t) {
        guard pid > 0 else { return }
        kill(pid, SIGKILL)
        ChildReaper.reapBlocking(pid: pid)
    }

    /// Starts a child on a real `PTYProcess` owned solely by `assign`, and
    /// returns its pid.
    ///
    /// The `PTYProcess` reference lives and dies inside this call: after it
    /// returns, the coordinator's own property is the only strong reference, so
    /// `deinit` fires exactly when `cleanup()` releases it — as in production,
    /// where the coordinator is likewise the only owner.
    /// `@MainActor` because `startProcess` asks the delegate for the window
    /// size, and the coordinator answers inside `MainActor.assumeIsolated` —
    /// which traps off main. Production starts every PTY from a main-isolated
    /// context, so this matches it; only the waiting below happens off main.
    ///
    /// **`ENXIO` gets a syscall retry, and nothing else does.** The two
    /// "a second cleanup() tears nothing down" tests close a pty master and
    /// immediately `forkpty` again; the kernel hands back the lowest free pty
    /// number, which is the one just closed and still being revoked, and the
    /// slave open answers `ENXIO`. The test's own diagnostic caught it in the
    /// act on run 34178198566 — `/dev/ttys* entries: 31; kern.tty.ptmx_max:
    /// 511; open fds: 118` — so nothing was exhausted and the next attempt
    /// gets a different number. A retry of the *syscall* on one named errno is
    /// not the blanket test retry `Tests/CLAUDE.md` bans under "Quarantine":
    /// it does not re-run a body or suppress a failure, every other errno
    /// falls straight through to ``ForkptyProducedNoPid``, and three attempts
    /// that all answer `ENXIO` still fail with the machine state that decides
    /// the cause.
    ///
    /// The 10 ms `usleep` between attempts is a real sleep on the main thread,
    /// which this synchronous `@MainActor` helper cannot avoid: it has no
    /// suspension point to yield at, and the revoke it is waiting out is a
    /// kernel-side transition rather than anything scheduling can hurry. It is
    /// on the failure path only, so a healthy run never reaches it.
    @MainActor
    private func startChild(
        delegate: any PTYProcessDelegate, lifetime: String, assign: @MainActor (PTYProcess) -> Void
    ) -> StartedChild {
        var started = StartedChild(pid: 0, failure: nil)
        for attempt in 1...Self.forkptyAttempts {
            // A fresh `PTYProcess` per attempt: each instance starts once.
            //
            // Production configuration (see the suite comment): exit monitor on
            // main.
            let process = PTYProcess(delegate: delegate, dispatchQueue: .main)
            do {
                try process.startProcess(executable: "/bin/sleep", args: [lifetime], environment: [])
                started = StartedChild(pid: process.shellPid, failure: nil)
            } catch {
                started = StartedChild(pid: 0, failure: error)
            }
            guard started.pid <= 0, started.failureErrno == ENXIO, attempt < Self.forkptyAttempts else {
                // Assigned only for the attempt whose result is returned, so
                // the coordinator never ends up owning a `PTYProcess` this
                // helper has already given up on.
                assign(process)
                return started
            }
            usleep(10_000)
        }
        // Unreachable: the last attempt always leaves through the `guard` above,
        // whatever it produced. Present because the loop's bound is a constant
        // the compiler will not reason about.
        return started
    }

    /// How many times a `forkpty` that answered `ENXIO` is asked again. Three,
    /// because the race it covers is one revoke wide: the number is free by the
    /// next attempt or the machine has a different problem, which the
    /// diagnostic then names.
    private static let forkptyAttempts = 3

    /// Throws ``ForkptyProducedNoPid`` when any of the named children came back
    /// without a pid, sampling the machine state that names the cause.
    ///
    /// The probes are on the failure path only, so a healthy run pays nothing
    /// for them; and callers place this call where their `#require(pid > 0)`
    /// used to be, which is always *after* every probe child has been disposed
    /// of (suite comment: a `defer` registered after a throwing `#require`
    /// never runs).
    private func requirePIDs(_ named: [(String, StartedChild)]) throws {
        let missing = named.filter { $0.1.pid <= 0 }
        guard let first = missing.first else { return }
        throw ForkptyProducedNoPid(
            what: missing.map(\.0).joined(separator: " and "),
            observedPIDs: named.map { "\($0.0)=\($0.1.pid)" },
            failure: first.1.failure.map(String.init(describing:)) ?? "no error",
            errnoValue: first.1.failureErrno,
            ttyDeviceCount: Self.ttyDeviceCount(),
            openFileDescriptors: Self.openFileDescriptorCount(),
            ptmxMax: Self.ptmxMax())
    }

    /// How many `/dev/ttys*` slave devices exist right now — the direct read on
    /// "the machine ran out of ptys", whose ceiling is `kern.tty.ptmx_max`.
    private static func ttyDeviceCount() -> Int {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return entries.filter { $0.hasPrefix("ttys") }.count
    }

    /// Open descriptors in this process, counted through `/dev/fd`, which
    /// darwin populates per-process. Nil when the directory cannot be read.
    private static func openFileDescriptorCount() -> Int? {
        try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
    }

    /// The system-wide ptmx ceiling (511 by default on this platform).
    private static func ptmxMax() -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.tty.ptmx_max", &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }

    /// Awaits the barrier, then asserts the child is gone. A barrier that did
    /// not fire is its own named failure — reported instead of the reap
    /// assertion, which it would make unsound: with a reap still parked, "the
    /// child is gone" has not been decided yet either way.
    private func requireDrainedAndReaped(_ pid: pid_t) async throws {
        try requireDrained(await drainPendingReaps(), teardownChild: pid)
        try requireReaped(pid)
    }

    /// Throws when the barrier did not fire, disposing of the teardown child
    /// first. Reported ahead of every other assertion in the test, because with
    /// a reap still parked "the child is gone" has not been decided either way
    /// — and a stalled barrier is a harness fact, not a verdict on `cleanup()`.
    private func requireDrained(_ drain: ReapDrainOutcome, teardownChild pid: pid_t) throws {
        guard let diagnostic = drain.diagnostic(pid: pid, observedState: { describeState(pid) })
        else { return }
        // End our own child even though the barrier is wedged: whatever is
        // stuck may never reap it, and a live `sleep` plus an unreaped pid
        // would outlive this test. See `disposeSurvivor`.
        if processExists(pid) { disposeSurvivor(pid) }
        throw diagnostic
    }

    /// Asserts the child is gone, disposing of it first if it is not. Disposal
    /// precedes the throw for the reason the suite comment gives: on a failure
    /// path there is a live child to account for, and nothing that can throw
    /// may sit between observing it and ending it.
    private func requireReaped(_ pid: pid_t) throws {
        guard processExists(pid) else { return }
        let state = describeState(pid)
        disposeSurvivor(pid)
        throw ChildSurvivedTeardown(pid: pid, state: state)
    }

    /// Kills and reaps a probe child whose `PTYProcess` the test already
    /// released inside its main hop (that deinit cancels the exit monitor,
    /// making us the sole waiter — `ptyProcess` is main-actor state, so the
    /// release cannot happen here off main). Probe children are `sleep 120`
    /// and nothing in the production path under test ends them, so every test
    /// that starts one must call this — before any assertion that could throw
    /// first.
    ///
    /// The `pid > 0` guard is load-bearing, not defensive: `kill(0, SIGKILL)`
    /// signals the caller's entire process group, i.e. the whole test process.
    private func disposeProbe(pid: pid_t) {
        guard pid > 0 else { return }
        kill(pid, SIGKILL)
        ChildReaper.reapBlocking(pid: pid)
    }

    /// The remote path *does* end its child: `cleanup()` sends SIGTERM itself,
    /// then calls `PTYProcess.terminate()`, which sends another. So a
    /// long-lived child is production-faithful here. `terminate()` cancels the
    /// exit monitor and zeroes the pid it would wait on, so the reap is the
    /// only thing standing between this teardown and a permanent zombie.
    ///
    /// **"Gone" does not prove "killed", so `cleanup()` is also timed.** A
    /// `sleep 120` that is gone is also what a teardown that never ended it
    /// leaves after two minutes, and the drain's 30 s guard covers only the
    /// time *after* `cleanup()` returns. `terminate()` joins its reader before
    /// it signals, and a join that waited for the child to exit would hold the
    /// main thread inside `cleanup()` for the child's whole lifetime. The
    /// hazard is measured: with a pty spawner whose join had no bound, this
    /// test passed after 120.022 s, the child's entire lifetime, in a serial CI
    /// pass (`swift test --no-parallel`, run 40151483724), while the suite's
    /// other reap tests took 0.009–0.032 s. `PTYProcess`'s wake pipe bounds
    /// the join, and `PTYProcessTests` pins that directly; this bound catches
    /// the same failure at the coordinator, where the drain and reap
    /// assertions cannot tell a natural exit from a kill. The measurement
    /// brackets the synchronous call alone, inside the single main hop, so it
    /// excludes the wait for main that dominates this test's duration in the
    /// parallel pass.
    ///
    /// **What this does not pin: which route ends the child.** Closing the
    /// master, which `PTYProcess`'s reader does as it exits once `terminate()`
    /// or `deinit` stops it, hangs up the child's controlling terminal, and
    /// `sleep` dies of that SIGHUP as promptly as of SIGTERM. Removing either
    /// SIGTERM leaves this test green while the other routes still fire.
    @Test("LocalPTYTerminalRepresentable teardown kills AND reaps its child")
    func localPTYCleanupReapsChild() async throws {
        // Coordinator constructed inside the single main hop — its
        // `TerminalEngineDelegate` conformance makes it main-actor isolated.
        let run = await MainActor.run { () -> TimedTeardown in
            let coordinator = LocalPTYTerminalRepresentable.Coordinator()
            let child = startChild(
                delegate: coordinator, lifetime: String(Self.killedChildLifetimeSeconds)
            ) {
                coordinator.ptyProcess = $0
            }
            let cleanupStarted = ContinuousClock.now
            coordinator.cleanup()
            return TimedTeardown(child: child, cleanupTook: ContinuousClock.now - cleanupStarted)
        }
        try requirePIDs([("teardown child", run.child)])

        try await requireDrainedAndReaped(run.child.pid)
        // Last, so every disposal above has already happened: the child is gone
        // and reaped by this point, and the question left is only how promptly.
        try requireSignalledPromptly(pid: run.child.pid, cleanupTook: run.cleanupTook)
    }

    // MARK: - cleanup() is one-shot
    //
    // The `guard !tornDown` guard makes `cleanup()` idempotent. **What this
    // test can and cannot pin, stated plainly:** with the current code a second
    // call is *already* harmless without the guard — the first call nils
    // `ptyProcess`, so the pid capture yields 0 and `shouldReap` rejects it,
    // and every other branch of `cleanup()` is a nil no-op. A test that merely
    // called `cleanup()` twice would therefore stay green with the guard
    // deleted, i.e. pin nothing at all.
    //
    // So this drives the guard's actual semantics — "once torn down, this
    // coordinator does no further teardown work" — by handing it fresh state
    // and requiring the second call to leave that state completely alone.
    // Production never re-assigns a coordinator after dismantle; the fresh
    // `PTYProcess` is a probe for the guard, not an endorsement of reuse.
    // Deleting the guard reds it: the second `cleanup()` releases the probe and
    // SIGTERMs its child as well.

    @Test("a second LocalPTYTerminalRepresentable cleanup() tears nothing down")
    func localPTYCleanupIsOneShot() async throws {
        let timed = await MainActor.run { () -> TimedOneShotRun in
            // Constructed and released in the single main hop — see the
            // suite comment, and `localPTYCleanupReapsChild` for the
            // coordinator's MainActor isolation.
            let coordinator = LocalPTYTerminalRepresentable.Coordinator()
            let first = startChild(
                delegate: coordinator, lifetime: String(Self.killedChildLifetimeSeconds)
            ) {
                coordinator.ptyProcess = $0
            }
            // Timed for the reason `localPTYCleanupReapsChild` gives: a child
            // that is gone does not prove teardown killed it.
            let firstCleanupStarted = ContinuousClock.now
            coordinator.cleanup()
            let firstCleanupTook = ContinuousClock.now - firstCleanupStarted
            let probe = startChild(delegate: coordinator, lifetime: "120") {
                coordinator.ptyProcess = $0
            }
            coordinator.cleanup()
            let stillHeld = coordinator.ptyProcess != nil
            coordinator.ptyProcess = nil
            return TimedOneShotRun(
                run: OneShotRun(first: first, probe: probe, stillHeld: stillHeld),
                firstCleanupTook: firstCleanupTook)
        }
        let run = timed.run
        // Observe, then dispose, then assert, with nothing that can throw in
        // between. See the suite comment: a `defer` registered after a
        // throwing `#require` never runs, and the probe is a `sleep 120`.
        let drain = await drainPendingReaps()
        let probeAlive = processExists(run.probe.pid)
        disposeProbe(pid: run.probe.pid)
        try requireDrained(drain, teardownChild: run.first.pid)

        try requirePIDs([("teardown child", run.first), ("probe child", run.probe)])
        // Without the guard this second call reaches
        // `ptyProcess?.terminate()`, so the probe would be SIGTERMed as well
        // as released.
        #expect(run.stillHeld,
                "a second cleanup() must not release state it never set up")
        #expect(probeAlive,
                "a second cleanup() must not terminate a process it never started")

        // The real teardown must still have killed and reaped its own child,
        // and killed it promptly rather than outlasted it.
        try requireReaped(run.first.pid)
        try requireSignalledPromptly(pid: run.first.pid, cleanupTook: timed.firstCleanupTook)
    }
}
