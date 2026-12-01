import Foundation
import os
import TBDShared

private let logger = Logger(subsystem: "com.tbd.daemon", category: "holder-exit-park")

/// What one run of the holder-exit park did.
enum HolderExitParkOutcome: Sendable, Equatable {
    /// The row was parked, recorded and announced.
    case parked
    /// Nothing was written. The reason is for the log and the tests.
    case skipped(String)
}

/// Parks a holder-backed Claude or Codex row at the moment its job ends while
/// the daemon runs (`docs/specs/2026-11-30-holder-exit-park-design.md`).
///
/// **Why it exists.** `HolderRegistry.reclaimIfSessionEnded` is the one place
/// the daemon establishes that a session's job has exited, and it releases
/// the reader without writing the row. Left alone, the row stays live-looking
/// — no `hibernatedAt`, the dead pids, perhaps `working` — until the reaper,
/// on a sweep that finds the holder gone as well (every 60 s), hands it back
/// to reconcile, which parks it with `.recovery`. Every send to it meanwhile
/// routes to the courier, finds no reader and fails. Parking at the end edge
/// closes that window, and a send then takes the wake path at once.
///
/// **Why `.exited` and not `.recovery`.** Reconcile parks the same rows with
/// `.recovery`, at startup and through the reaper's hand-back, and the app's
/// focus-wake and tab-activation wake undo that on their own. A job that ends
/// while the daemon watches may have ended because the person typed `/exit`,
/// and TBD cannot tell that from a kill: Claude exits cleanly on the soft kill
/// macOS sends, so the two leave the same transcript. A deliberate exit must
/// stay exited, so this park wakes only on a gesture — the Wake button,
/// `tbd terminal wake`, or a send. It runs first, and the park clears the
/// pids the reaper sweeps by, so no later sweep hands the row back.
///
/// **Where it runs.** `Daemon.swift` installs `sessionEnded(terminalID:)`
/// behind `HolderRegistry.sessionEndedObserver`, after the dev-server
/// recorder. The observer runs before the registry releases the reader,
/// which is what lets the park freeze the session's last screen. The registry
/// sits below `Lifecycle` and cannot name this type, so the daemon hands it a
/// closure.
///
/// **What it never does.** It never parks a row another owner is changing:
/// a park, wake or profile swap in flight, or a session the registry let go
/// for a park or a teardown. It holds the coordinator's park claim
/// (`HibernationCoordinator.claimExitPark`) for its whole run, so nothing
/// else can start on the row while it works. It never parks a row whose
/// recorded job is not the one that ended, since a respawn that raced the
/// exit has a live job there, nor one whose recorded job is still running,
/// since parking would clear the pid the reaper sweeps that job by. The row
/// conditions are checked once here, to skip cheaply, and the write
/// (`TerminalStore.parkEndedHolderRow`, reconcile's own park) compares the
/// row against this read, because several suspensions separate the two. The
/// running-job check is asked last, just before the write, and not again
/// inside it.
///
/// It creates no durable resource: it writes a state on an existing row, the
/// same state reconcile writes, so no reconciler is owed.
struct HolderExitParker: Sendable {
    let db: TBDDatabase
    let hibernation: HibernationCoordinator
    let registry: HolderRegistry
    let actuationLog: ActuationLog
    let pendingQuestions: PendingPromptStore
    let subscriptions: StateSubscriptionManager?
    let now: @Sendable () -> Date

    init(
        db: TBDDatabase,
        hibernation: HibernationCoordinator,
        registry: HolderRegistry,
        actuationLog: ActuationLog,
        pendingQuestions: PendingPromptStore,
        subscriptions: StateSubscriptionManager?,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.db = db
        self.hibernation = hibernation
        self.registry = registry
        self.actuationLog = actuationLog
        self.pendingQuestions = pendingQuestions
        self.subscriptions = subscriptions
        self.now = now
    }

    /// The park step behind `HolderRegistry.sessionEndedObserver`. Runs
    /// before the registry releases the reader.
    ///
    /// The coordinator's park claim is taken first, before anything is read,
    /// and held until the park has been written and announced. It refuses a
    /// row any park, wake or profile swap holds. Held, it keeps a wake from
    /// starting between the park's write and its broadcast, whose
    /// program-status drop would otherwise refuse the woken session's first
    /// reports.
    ///
    /// A second call for the same reader does not overlap this one: the
    /// registry runs one reclaim's observer and release per reader at a time
    /// (`HolderRegistry.reclaimsInFlight`), so no second reclaim of the reader
    /// releases it, its screen or the job's pids during this run. A call for
    /// a newer reader of the same session can overlap this one, and the claim
    /// turns away whichever of the two comes second, before it reads or
    /// records anything.
    func sessionEnded(terminalID: UUID) async -> HolderExitParkOutcome {
        guard await hibernation.claimExitPark(terminalID: terminalID) else {
            return skip(terminalID, "a park, wake or profile swap of it is in flight")
        }
        // The release is an actor call, so it cannot sit in a `defer`; every
        // path out of `park` comes back through here instead.
        let outcome = await park(terminalID: terminalID)
        await hibernation.releaseExitPark(terminalID: terminalID)
        return outcome
    }

    /// The park itself, run under the claim `sessionEnded` holds. Returns on
    /// every path; it never releases the claim itself.
    private func park(terminalID: UUID) async -> HolderExitParkOutcome {
        // Either reason means somebody else owns the row: `.teardown` is
        // removing it, and `.park` ended this job on purpose and writes its
        // own park.
        if let letGo = await registry.letGo(for: terminalID) {
            return skip(terminalID, "the registry let it go (\(letGo.reason)), so that owner decides the row")
        }

        let row: TBDShared.Terminal
        do {
            guard let found = try await db.terminals.get(id: terminalID) else {
                return skip(terminalID, "its row is gone")
            }
            row = found
        } catch {
            return skip(terminalID, "its row could not be read: \(error.localizedDescription)")
        }
        guard !row.isParked else { return skip(terminalID, "it is already parked") }
        guard row.transport == .holder else {
            return skip(terminalID, "it is not on the holder transport")
        }
        // The set reconcile parks: a row with a Claude or Codex session to
        // resume. A row with nothing to resume is reconcile's to delete, once
        // the reaper hands it back.
        guard let plan = row.recoveryResumePlan else {
            return skip(terminalID, "it has no session to resume")
        }
        // The registry's own record of the job whose reader just ended. The
        // row's pid is compared against it rather than the holder's, because
        // the registry always knows the child and the kernel may decline to
        // name the holder.
        guard let endedChildPID = await registry.adoptedProcess(for: terminalID)?.childPID else {
            return skip(terminalID, "the registry names no job for it")
        }
        if let recorded = row.childPID, recorded != endedChildPID {
            return skip(terminalID, "its row names job \(recorded), not the job that ended (\(endedChildPID))")
        }

        // Read while the reader is still in its slot. An unreadable screen
        // costs the snapshot, never the park.
        let snapshot = await hibernation.holderParkSnapshot(
            terminalID: terminalID, registry: registry)

        // A job that outlived its holder keeps its row. The status that ended
        // the reader can be `exitedStatusUnknown` from an absent rendezvous:
        // the holder is dead, but nothing proves its job is. Such a job closed
        // its terminal, which is how the master reached end of file, and the
        // row's `child_pid` and `holder_child_started_at` are its last handle,
        // the ones the reaper's holder leg sweeps it by. The park would clear
        // both. So a recorded pid that is still running, and whose start time
        // does not prove it a stranger, leaves the row to reconcile and the
        // reaper, as reconcile's own verdict does (`holderRowVerdict(for:)`,
        // "job-still-running"). The check is the one every holder park asks
        // (`HolderChildDisposition`): only a pid that names nothing, a corpse
        // or a process born outside the row's start window lets the park go
        // on. An answer the kernel will not give keeps the row, as every
        // identity check here keeps when uncertain. Asked last, just before
        // anything is recorded or written.
        if let recorded = row.childPID {
            switch await hibernation.holderChildDisposition(childPID: recorded, terminal: row) {
            case .gone, .unrecorded, .unverifiable(.startTimeMismatch):
                break
            case .ours, .unverifiable:
                return skip(
                    terminalID,
                    "job-still-running: its job \(recorded) outlived its holder, so reconcile and the reaper keep the row")
            }
        }

        // This park bypasses `HibernationCoordinator`, so it records its own
        // actuation, and fails closed as the reconcile park does: no park
        // goes unrecorded.
        var request = ActuationRow(actor: .daemon(rail: ActuationRail.holderExit), kind: .hibernate)
        request.target = .local(worktree: row.worktreeID, terminal: terminalID)
        let actuationID: String
        do {
            actuationID = try await actuationLog.appendRequest(request)
        } catch {
            return skip(
                terminalID, "the actuation record is unwritable: \(error.localizedDescription)",
                warning: true)
        }

        let wrote: Bool
        do {
            // Reconcile's park, with this park's reason and screen. It
            // compares against the row as read above, pids included, so a
            // row that changed during the suspensions since is left alone.
            wrote = try await db.terminals.parkEndedHolderRow(
                id: terminalID,
                expectedState: LiveHolderRowSnapshot(terminal: row),
                sessionID: plan.identity.sessionID,
                reason: .exited,
                snapshot: snapshot,
                at: now())
        } catch {
            await actuationLog.appendOutcome(
                confirms: actuationID, result: .transportFailed, error: "\(error)")
            return skip(
                terminalID, "the park could not be written: \(error.localizedDescription)",
                warning: true)
        }
        guard wrote else {
            // The reconcile park records a row that moved under it the same
            // way: refused as not eligible, with what changed.
            await actuationLog.appendOutcome(
                confirms: actuationID, result: .refused(.notEligible),
                error: "row changed before the park")
            return skip(terminalID, "its row changed before the park")
        }
        await actuationLog.appendOutcome(confirms: actuationID, result: .dispatched)

        // Announce from the committed row, so the delta carries the
        // incarnation and keep-warm pin the row now holds; the snapshot and
        // the reason ride it because the app applies the delta in place.
        // The snapshot is the one the row keeps, not the capture alone: an
        // unreadable screen writes none and leaves the row's stored snapshot
        // in place, and a delta carrying nil would drop that backdrop in the
        // app. `snapshot ?? …` is the write's own rule, so the value is right
        // even when the re-read fails and `parked` is the row read before.
        let parked = (try? await db.terminals.get(id: terminalID)) ?? row
        await hibernation.broadcastHibernation(
            terminal: parked, hibernated: true, keepWarm: parked.keepWarm,
            suspendedSnapshot: snapshot ?? parked.suspendedSnapshot, hibernateReason: .exited)
        // A parked session is asking nothing, as the reconcile park says.
        await pendingQuestions.clear(terminalID: terminalID)
        await subscriptions?.broadcastPendingPrompts(
            terminalID: terminalID, from: pendingQuestions)

        logger.info("holder exit: parked terminal \(terminalID.uuidString, privacy: .public) — its job ended; session preserved, a person's wake resumes it")
        return .parked
    }

    private func skip(
        _ terminalID: UUID, _ reason: String, warning: Bool = false
    ) -> HolderExitParkOutcome {
        if warning {
            logger.warning("holder exit: left terminal \(terminalID.uuidString, privacy: .public) unparked — \(reason, privacy: .public)")
        } else {
            logger.debug("holder exit: left terminal \(terminalID.uuidString, privacy: .public) unparked — \(reason, privacy: .public)")
        }
        return .skipped(reason)
    }
}
