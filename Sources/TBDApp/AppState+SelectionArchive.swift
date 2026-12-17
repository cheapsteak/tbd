import Foundation
import TBDShared
import os

private let logger = Logger(subsystem: "com.tbd.app", category: "AppState+SelectionArchive")

/// One bulk-run archive call that has ended: the row as it was when the call
/// started, and the error, if the call failed.
private struct BulkArchiveCall: Sendable {
    let worktree: Worktree
    let error: (any Error)?
}

/// Archiving the sidebar selection: the row menu's Archive Selection and the
/// archive shortcut. The decisions are `SelectionArchive`'s; this wires them
/// to live state. `selectedWorktreeIDs` is the one selection source: the
/// outline and the dock both sync into it, so it holds rows of both,
/// including rows a collapsed section hides.
extension AppState {
    // MARK: - Resolving the selection

    /// The selected IDs that resolve to a row (`findWorktree(id:)`), as rows.
    /// A stale ID, one whose row has gone, is left out.
    var selectedWorktreeRows: [Worktree] {
        selectedWorktreeIDs.compactMap { findWorktree(id: $0) }
    }

    /// Each selected row's facts for `SelectionArchive.archivableIDs`. They
    /// come from `RowActionMenuActions`, the same derivations each row's own
    /// menu reads.
    private func selectionArchiveCandidates() -> [SelectionArchive.Candidate] {
        selectedWorktreeRows.map {
            RowActionMenuActions(appState: self, worktree: $0, onRename: {}).archiveCandidate()
        }
    }

    /// Whether at least one selected row can be archived with the selection.
    /// It is all the row menu reads, when it is built, to enable Archive
    /// Selection. It judges the selected rows alone, so building the menu
    /// never walks the sidebar.
    func selectionHasArchivableRow() -> Bool {
        !SelectionArchive.archivableIDs(selectionArchiveCandidates()).isEmpty
    }

    /// Every worktree row in the order a selection's archive runs them: the
    /// Scratch section, then the sidebar's own walk (`sidebarWalk`) in its
    /// children-first order, which lists each row after its nested
    /// worktrees, so a parent is archived only once its selected children
    /// are. Taken from that walk rather than sorted apart from it, so the run
    /// order cannot drift from the order the sidebar shows.
    ///
    /// Rows the walk does not reach follow in sibling order, a failed row
    /// among them: each such row whose parent the walk did reach, or that has
    /// no parent, is walked children first from there, so the active
    /// worktrees nested under a failed row still come before it. A row whose
    /// parent links loop is reached from no such row and follows last, as
    /// does a row deeper than the walk's depth cap below one of them. A row
    /// deeper than the cap below a row the walk reached comes after its
    /// ancestors; the sidebar does not draw it either.
    ///
    /// It lists every row `findWorktree(id:)` resolves, each exactly once:
    /// `allWorktrees` is that same set of rows, and every row the walk leaves
    /// out is placed once after it. So every candidate
    /// `selectionArchiveTargets` builds is in it. It walks every row, so it
    /// is read when an archive starts, never when a menu is built.
    var selectionArchiveRunOrder: [UUID] {
        let walked = scratchWorktrees + sidebarWalk(.childrenFirst)
        let walkedIDs = Set(walked.map(\.id))
        let unwalked = allWorktrees
            .filter { !walkedIDs.contains($0.id) }
            .sorted(by: Worktree.precedesSibling)
        let unwalkedIDs = Set(unwalked.map(\.id))
        // A row whose parent the walk also left out is reached, if at all,
        // from that parent.
        let starts = unwalked.filter { row in
            guard let parentID = row.parentWorktreeID else { return true }
            return !unwalkedIDs.contains(parentID)
        }
        var rest: [Worktree] = []
        for row in starts {
            appendSubtree(row, depth: 0, order: .childrenFirst, into: &rest)
        }
        let placedIDs = Set(rest.map(\.id))
        rest += unwalked.filter { !placedIDs.contains($0.id) }
        return (walked + rest).map(\.id)
    }

    /// The selection's archivable rows, in run order
    /// (`selectionArchiveRunOrder`). An ID that resolves to no row is
    /// skipped, as is every row `SelectionArchive.archivableIDs` holds back.
    /// Read when an archive starts, since the run order walks every row.
    func selectionArchiveTargets() -> [UUID] {
        SelectionArchive.targets(selectionArchiveCandidates(), runOrder: selectionArchiveRunOrder)
    }

    // MARK: - Running an archive

    /// Archive Selection, picked from the row menu. The targets are resolved
    /// from the live selection when the item is picked, in run order
    /// (`selectionArchiveTargets`); the menu, when it was built, only judged
    /// whether any could go. They run by `SelectionArchive.route`: one row
    /// through `archiveWorktree(id:)`, several through the bulk run. A
    /// selection that changed under the open menu can leave none, and that
    /// is refused with `refusalBeep`.
    func archiveSelection() {
        startArchive(SelectionArchive.route(selectionArchiveTargets()))
    }

    /// Start `route` for a gesture, the row menu's Archive Selection or the
    /// archive shortcut: a refusal plays `refusalBeep` at once, an archive
    /// runs in a task of its own (`runArchive`), and `.nothing` does nothing.
    func startArchive(_ route: SelectionArchive.Route) {
        switch route {
        case .nothing:
            return
        case .refuse:
            refusalBeep()
        case .single, .bulk:
            Task { await runArchive(route) }
        }
    }

    /// Run a selection's archive. One row takes `archiveWorktree(id:)`
    /// unchanged, so it gets the same prompts and alert as the row's own
    /// Archive; several take `archiveInBulk`, which runs their calls side by
    /// side. `.nothing` and `.refuse` archive nothing: a refusal's beep is the
    /// gesture's, played before any task starts (`startArchive`).
    func runArchive(_ route: SelectionArchive.Route) async {
        switch route {
        case .nothing, .refuse:
            return
        case .single(let id):
            await archiveWorktree(id: id)
        case .bulk(let ids):
            await archiveInBulk(ids) { worktree in
                // One call serves every row: the daemon takes a scratch row's
                // `worktree.archive` to the same body as `scratch.archive`
                // (see `archiveWorktree(id:)`).
                try await self.worktreeArchiver(worktree.id, false, false, false)
            }
        }
    }

    /// Whether a running bulk archive still owns `id`
    /// (`selectionArchivePendingIDs`), so a single-row archive must leave it
    /// to the run. When it does, this plays `refusalBeep` and the caller
    /// sends nothing; the run archives the row, or says why not, in its own
    /// turn.
    func refuseArchiveOwnedBySelectionRun(_ id: UUID) -> Bool {
        guard selectionArchivePendingIDs.contains(id) else { return false }
        logger.info("Refused archiving \(id, privacy: .public): a selection archive has yet to finish it")
        refusalBeep()
        return true
    }

    /// Archive several rows with no prompt and no per-row alert, up to
    /// `SelectionArchive.maxConcurrentArchives` calls at once. `targetIDs`
    /// come in run order (`selectionArchiveTargets`). `archive` makes one
    /// row's call: production passes `worktreeArchiver`, tests a fake. The
    /// calls overlap because each one gives up the main actor while it waits
    /// for the daemon.
    ///
    /// `SelectionArchive.BulkSchedule` decides what each row does and when,
    /// and a task group runs the calls: the run starts every row whose turn
    /// has come while a slot is free, waits for the next call to end, settles
    /// it, and then starts whatever that made ready. A row's turn comes once
    /// its selected children before it in run order are done, so a parent's
    /// call starts only after theirs end, and ready rows start in run order.
    ///
    /// One bulk run at a time: while one runs (`selectionArchiveInFlight`),
    /// another call archives nothing and plays `refusalBeep`, so the row menu
    /// and the shortcut, or the shortcut pressed twice, cannot start two runs
    /// over the same rows, and the second gesture is not dropped in silence.
    /// While a run goes, the rows it has yet to finish are in
    /// `selectionArchivePendingIDs`, and the single-row archives refuse them
    /// (`refuseArchiveOwnedBySelectionRun`), so no other path archives a row
    /// the run still owns. A row leaves the set when its own call ends, when
    /// it is skipped or found gone at its turn, or when the run gives up on
    /// it.
    ///
    /// Each success gets the single-row path's settlement,
    /// `removeArchivedWorktreeFromState`, as soon as its call returns, so rows
    /// leave the sidebar as their calls end, and the Scratch section's
    /// Archived tab is refreshed once at the end if a scratch row went. Each
    /// failure goes through `handleConnectionError`, as on the single-row
    /// path, and is collected; there is no bulk Archive anyway or discard
    /// offer. A row that was not archived holds back its parent: the parent
    /// is skipped without an RPC, since the daemon would refuse it for its
    /// active child, and collected with a reason naming that child
    /// (`SelectionArchive.nestedNotArchivedReason`), which in turn holds back
    /// the grandparent. A parent with no active or creating row under it in
    /// the app's lists by its turn (`children(of:)`), as when the user
    /// dragged the failed child out, has nothing left for the daemon to
    /// refuse it for, and starts after all. A failure that is a lost
    /// connection to the daemon stops new rows from starting: the calls
    /// already in flight finish and are counted, archived or failed, the rows
    /// never started are counted as not attempted, and the Archived tab is
    /// not refreshed, since that call would fail too. When everything is
    /// done, and only if something failed or was not attempted, one alert
    /// sums it up (`SelectionArchive.summary`), listing the failures in run
    /// order rather than the order the calls ended in, so the same outcome
    /// always reads the same. A row that has left the state by its turn is
    /// not attempted and not counted.
    ///
    /// `heldRowID` is a row the caller archives itself once the run ends:
    /// "Archive with Nested Worktrees" passes the row the user acted on. The
    /// run sends no call for it, but owns it from start to end, so the
    /// single-row archives refuse it while the run goes
    /// (`refuseArchiveOwnedBySelectionRun`), and it is released when the
    /// run returns, before the caller sends its own call. A run another one
    /// refused never owns it. When a target the run did not archive still
    /// sits below the held row when the run ends, the summary lists the held
    /// row first, so its line is never folded into the closing count, as not
    /// archived because of the first such target in run order
    /// (`SelectionArchive.nestedNotArchivedReason`), and counts it.
    /// Otherwise, when the run lost the connection to the daemon, the held
    /// row is counted among the rows not attempted. The run has lost it when
    /// one of its calls failed for it, or when the app noticed the loss
    /// after the run began (`isConnected`), as when a drag's move and the
    /// refresh after it failed for it while the run waited for the move.
    ///
    /// A run that holds a row archives only what still sits below it. A
    /// target that no longer does at its turn (`isRow(_:below:archivedParents:)`),
    /// as one the user dragged out of the subtree to keep it while the run
    /// went, is treated as a row that has left the state: not attempted, not
    /// counted, and holding back no parent. A target dragged out after it
    /// failed is still listed as a failure, but holds back neither the held
    /// row nor its reason. Either holds the held row back again if it is
    /// below it when the run ends, as a drag whose move failed puts it back.
    /// A row this run archived still counts as below the held row where it
    /// last stood in the app's lists before it left them
    /// (`noteBulkArchiveParents`), even when its archive's delta took it out
    /// before its call's reply, so a target moved under it while its call
    /// was in flight is still archived, and one moved under it after it was
    /// dragged out of the subtree is not. A run with no held row, as Archive
    /// Selection's, attempts each target wherever it sits.
    ///
    /// A drag updates the lists at once and sends `worktree.moveMany` from a
    /// task of its own (`moveWorktrees`). So before a row starts whose
    /// target child was found gone at its turn, or that starts after all
    /// because the children that held it back left it, and before the run
    /// lets the held row go, the run waits until no move of this app is in
    /// flight, one sent during the wait included
    /// (`waitForWorktreeMovesInFlight`): otherwise the daemon could take the
    /// row's archive before the drag committed and refuse it for the nested
    /// worktree that left it. After the wait it decides again, since a move
    /// that failed has put its rows back: a row with an active or creating
    /// row nested under it again is skipped, naming that row, as the daemon
    /// would refuse it, and a target back below the held row holds it back.
    ///
    /// Returns whether the caller may go on. With a held row: true when the
    /// run went, kept its connection to the daemon, and, once the moves in
    /// flight have ended, no target it did not archive sits below the held
    /// row, each having been archived or left the state or the subtree;
    /// false when one still sits below it, or when the run lost the
    /// connection, since the held row's own archive would fail too. With
    /// none: true when every target was archived or had left the state by
    /// its turn. False when another run refused this one.
    /// `archiveWithNested(id:)` archives its row only on true.
    @discardableResult
    func archiveInBulk(
        _ targetIDs: [UUID],
        heldRowID: UUID? = nil,
        archive: @escaping @Sendable @MainActor (Worktree) async throws -> Void
    ) async -> Bool {
        guard !selectionArchiveInFlight else {
            logger.info("Refused a selection archive while another is running")
            refusalBeep()
            return false
        }
        selectionArchiveInFlight = true
        selectionArchivePendingIDs.formUnion(targetIDs)
        if let heldRowID { selectionArchivePendingIDs.insert(heldRowID) }
        bulkArchiveLastParents.removeAll()
        defer {
            selectionArchiveInFlight = false
            // Whatever the run did not settle row by row, and the held row.
            selectionArchivePendingIDs.subtract(targetIDs)
            if let heldRowID { selectionArchivePendingIDs.remove(heldRowID) }
            bulkArchiveLastParents.removeAll()
        }
        let connectedAtStart = isConnected

        let targets = targetIDs.map { id in
            SelectionArchive.BulkSchedule.Target(id: id, parentID: findWorktree(id: id)?.parentWorktreeID)
        }
        var schedule = SelectionArchive.BulkSchedule(targets)
        let parentAtStart = Dictionary(
            targets.compactMap { target in target.parentID.map { (target.id, $0) } },
            uniquingKeysWith: { first, _ in first })
        var archived = 0
        var total = 0
        var notAttempted = 0
        var archivedScratch = false
        var lostConnection = false
        // Keyed by row, and listed in run order at the end.
        var failures: [UUID: SelectionArchive.Failure] = [:]
        // The parent each row this run archived last had, for
        // `isRow(_:below:archivedParents:)`.
        var archivedParents: [UUID: UUID] = [:]
        // Rows with a child found gone at its turn, or that start after all
        // because the children that held them back left them: each waits
        // until no move of this app is in flight before its own call.
        var waitsForMoves = Set<UUID>()

        await withTaskGroup(of: BulkArchiveCall.self) { group in
            while true {
                // Act on every row whose turn has come: start it while a slot
                // is free, or skip it if a nested worktree stayed.
                while !lostConnection, var turn = schedule.nextTurn() {
                    let id = turn.id
                    // Held back by a child that has left it since, as a failed
                    // child dragged out: with nothing nested under it any more,
                    // it starts after all, once a slot is free and the drags in
                    // flight have ended. With no slot free, the turn waits for
                    // a call to end and is offered again.
                    if case .skip = turn, children(of: id).isEmpty {
                        guard schedule.inFlight.count < schedule.maxConcurrent else { break }
                        turn = .start(id)
                        waitsForMoves.insert(id)
                    }
                    // A row a nested row left by a drag starts once no move is
                    // in flight. A move that failed meanwhile puts its rows
                    // back: with an active or creating row nested under it
                    // again, the daemon would refuse a local worktree, and
                    // would archive a remote lane with that row left under
                    // it, so it is skipped, naming that row, as a skip turn.
                    if case .start = turn, waitsForMoves.remove(id) != nil {
                        await waitForWorktreeMovesInFlight()
                        if let nested = children(of: id).first {
                            turn = .skip(id, nestedName: nested.displayName)
                        }
                    }
                    // Gone from the state, or, in a run that holds a row,
                    // moved out from below it: not this run's to archive.
                    guard let worktree = bulkTargetRow(id, heldRowID: heldRowID, archivedParents: archivedParents) else {
                        schedule.record(id, .vanished)
                        selectionArchivePendingIDs.remove(id)
                        if let parentID = parentAtStart[id] { waitsForMoves.insert(parentID) }
                        continue
                    }
                    total += 1
                    switch turn {
                    case .start:
                        schedule.begin(id)
                        group.addTask {
                            do {
                                try await archive(worktree)
                                return BulkArchiveCall(worktree: worktree, error: nil)
                            } catch {
                                return BulkArchiveCall(worktree: worktree, error: error)
                            }
                        }
                    case .skip(_, let nestedName):
                        logger.info(
                            "Skipped \(worktree.displayName, privacy: .public) with the selection: \(nestedName, privacy: .public) was not archived")
                        failures[id] = SelectionArchive.Failure(
                            name: worktree.displayName,
                            reason: SelectionArchive.nestedNotArchivedReason(nestedName))
                        schedule.record(id, .notArchived(name: worktree.displayName))
                        selectionArchivePendingIDs.remove(id)
                    }
                }

                // Settle the next call to end.
                guard let call = await group.next() else { break }
                let worktree = call.worktree
                if let error = call.error {
                    logger.error(
                        "Failed to archive \(worktree.displayName, privacy: .public) with the selection: \(error, privacy: .public)")
                    handleConnectionError(error)
                    failures[worktree.id] = SelectionArchive.Failure(
                        name: worktree.displayName, reason: SelectionArchive.failureReason(error))
                    schedule.record(worktree.id, .notArchived(name: worktree.displayName))
                    if Self.isDisconnectError(error), !lostConnection {
                        // Start nothing more. The calls in flight still end
                        // here and count; the rows never started are given up.
                        lostConnection = true
                        let givenUp = schedule.unstarted
                        // Counted by the rule a turn applies: a row gone, or
                        // moved out from below the held row, is not this
                        // run's.
                        notAttempted = givenUp.filter {
                            bulkTargetRow($0, heldRowID: heldRowID, archivedParents: archivedParents) != nil
                        }.count
                        total += notAttempted
                        selectionArchivePendingIDs.subtract(givenUp)
                        logger.error(
                            "Stopped the selection archive: lost the connection to the daemon, \(notAttempted, privacy: .public) row(s) not attempted")
                    }
                } else {
                    // It leaves the lists here, unless its archive's delta
                    // took it out first. Either way it is remembered where it
                    // stood just before it left them, which a drag during its
                    // call may have changed (`noteBulkArchiveParents`), or,
                    // if it left them unnoted, where it stood when it started.
                    removeArchivedWorktreeFromState(id: worktree.id)
                    let lastParent: UUID? = bulkArchiveLastParents[worktree.id] ?? worktree.parentWorktreeID
                    if let lastParent { archivedParents[worktree.id] = lastParent }
                    archived += 1
                    if worktree.isScratch { archivedScratch = true }
                    schedule.record(worktree.id, .archived)
                    logger.info("Archived \(worktree.displayName, privacy: .public) with the selection")
                }
                selectionArchivePendingIDs.remove(worktree.id)
            }
        }

        if archivedScratch && !lostConnection {
            await refreshArchivedScratch()
        }
        var failuresInRunOrder = schedule.order.compactMap { failures[$0] }
        // Only what still sits below the held row holds it back. It stays
        // for the same reason a parent the run skips stays, and is listed
        // first, ahead of the cap on the summary's lines.
        var heldRowStays = false
        if let heldRowID {
            var stayingBelow = bulkTargetStayingBelow(heldRowID, schedule: schedule, archivedParents: archivedParents)
            // A drag that took a row out from below it may still be in
            // flight, and the caller's own archive would race it. A move
            // that fails meanwhile puts its rows back, so the run decides
            // again once no move is in flight. With the connection lost, the
            // caller's archive would fail too, so the row stays without one:
            // lost by a call of the run's, or noticed by the app since the
            // run began (`isConnected`), as when a drag's move and the
            // refresh after it failed for it during the wait.
            if stayingBelow == nil, !lostConnection {
                await waitForWorktreeMovesInFlight()
                stayingBelow = bulkTargetStayingBelow(heldRowID, schedule: schedule, archivedParents: archivedParents)
                if connectedAtStart, !isConnected { lostConnection = true }
            }
            heldRowStays = stayingBelow != nil || lostConnection
            if heldRowStays, let held = findWorktree(id: heldRowID) {
                total += 1
                if let stayingBelow {
                    let nestedName = failures[stayingBelow.id]?.name ?? stayingBelow.displayName
                    failuresInRunOrder.insert(SelectionArchive.Failure(
                        name: held.displayName,
                        reason: SelectionArchive.nestedNotArchivedReason(nestedName)), at: 0)
                } else {
                    notAttempted += 1
                }
            }
        }
        if !failuresInRunOrder.isEmpty || notAttempted > 0 {
            showAlert(
                SelectionArchive.summary(
                    archived: archived, total: total, failures: failuresInRunOrder, notAttempted: notAttempted),
                isError: true)
        }
        guard heldRowID != nil else { return failuresInRunOrder.isEmpty && notAttempted == 0 }
        return !heldRowStays
    }

    /// Target `id`'s row, when a bulk run still archives it: it resolves
    /// (`findWorktree(id:)`) and, in a run that holds a row, still sits
    /// below that row (`isRow(_:below:archivedParents:)`). Nil otherwise.
    private func bulkTargetRow(_ id: UUID, heldRowID: UUID?, archivedParents: [UUID: UUID]) -> Worktree? {
        guard let row = findWorktree(id: id) else { return nil }
        guard let heldRowID else { return row }
        return isRow(row, below: heldRowID, archivedParents: archivedParents) ? row : nil
    }

    /// The row of the first target, in run order, that the run settled
    /// without archiving and that still sits below the held row
    /// (`bulkTargetRow`): one that failed or was skipped, or one found out
    /// of the subtree at its turn that is back below it, as a drag whose
    /// move failed puts it. Nil when there is none. A target never started
    /// has no outcome and is left out: the run counts those itself, as not
    /// attempted, when it loses the connection.
    private func bulkTargetStayingBelow(
        _ heldRowID: UUID, schedule: SelectionArchive.BulkSchedule, archivedParents: [UUID: UUID]
    ) -> Worktree? {
        for id in schedule.order {
            if let outcome = schedule.outcomes[id], outcome != .archived,
               let row = bulkTargetRow(id, heldRowID: heldRowID, archivedParents: archivedParents) {
                return row
            }
        }
        return nil
    }

    /// Notes where each row a running bulk archive owns
    /// (`selectionArchivePendingIDs`) stands in the app's lists now, in
    /// `bulkArchiveLastParents`. Called before a change that can take rows
    /// out of the lists: a row's archive leaving the state
    /// (`removeArchivedWorktreeFromState`), from the run or from the
    /// archive's delta, and a worktree fetch's lists being assigned
    /// (`refreshWorktrees`). Does nothing while no run goes.
    func noteBulkArchiveParents() {
        guard !selectionArchivePendingIDs.isEmpty else { return }
        for row in allWorktrees where selectionArchivePendingIDs.contains(row.id) {
            bulkArchiveLastParents.updateValue(row.parentWorktreeID, forKey: row.id)
        }
    }

    /// Whether `row` sits below row `ancestorID` now: some row on its chain
    /// of parent links is `ancestorID`. The chain is followed through
    /// `findWorktree(id:)`, and through `archivedParents` for a row that no
    /// longer resolves: a bulk run passes the parent each row it archived
    /// last had, so a row its run archived still counts where it stood.
    /// `ancestorID` itself need not resolve. A chain that reaches a row with
    /// no parent, a parent found in neither, or a row it has already
    /// passed, as parent links that loop do, ends the walk with false.
    func isRow(_ row: Worktree, below ancestorID: UUID, archivedParents: [UUID: UUID] = [:]) -> Bool {
        var visited: Set<UUID> = [row.id]
        var parentID = row.parentWorktreeID
        while let id = parentID {
            if id == ancestorID { return true }
            guard visited.insert(id).inserted else { return false }
            if let parent = findWorktree(id: id) {
                parentID = parent.parentWorktreeID
            } else if let archivedParent = archivedParents[id] {
                parentID = archivedParent
            } else {
                return false
            }
        }
        return false
    }

    // MARK: - Archiving a row with its nested worktrees

    /// The active and creating worktrees below `id`, at every depth, in the
    /// order "Archive with Nested Worktrees" runs them: the sidebar's own
    /// subtree walk (`appendSubtree`), children first, so each row comes
    /// after its nested worktrees. The row itself is left out: it goes last,
    /// through the single-row archive. Archived rows are not in the walk.
    /// Empty when `id` resolves to no row.
    func nestedArchiveRunOrder(of id: UUID) -> [UUID] {
        nestedArchiveRows(of: id).map(\.id)
    }

    /// `nestedArchiveRunOrder(of:)`'s rows.
    private func nestedArchiveRows(of id: UUID) -> [Worktree] {
        guard let row = findWorktree(id: id) else { return [] }
        var subtree: [Worktree] = []
        appendSubtree(row, depth: 0, order: .childrenFirst, into: &subtree)
        // Drops the row itself, which the walk lists last, and any repeat of
        // it that a parent chain looping back to the row would add.
        return subtree.filter { $0.id != id }
    }

    /// The first row below `id`, in run order, that "Archive with Nested
    /// Worktrees" could never archive, or nil when every one can go
    /// (`NestedArchive.blocker`). Each row's facts come from
    /// `RowActionMenuActions.archiveCandidate()`, the derivation its own menu
    /// and Archive Selection read. It walks the row's subtree, so the row
    /// menu reads it only for a row with nested worktrees.
    func nestedArchiveBlocker(of id: UUID) -> NestedArchive.Blocker? {
        let rows = nestedArchiveRows(of: id)
        let candidates = rows.map {
            RowActionMenuActions(appState: self, worktree: $0, onRename: {}).archiveCandidate()
        }
        let names = Dictionary(rows.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        return NestedArchive.blocker(nested: candidates, names: names)
    }

    /// "Archive with Nested Worktrees", from the row menu or the shortcut's
    /// chooser: archive every active or creating worktree below `id` as a
    /// bulk run (`archiveInBulk`, children first, with its one summary alert
    /// and no per-row prompt), then the row itself through
    /// `archiveWorktree(id:)`, with the prompts the plain Archive gives.
    ///
    /// It first waits until no drag of this app is in flight
    /// (`waitForWorktreeMovesInFlight`), and only then checks the subtree and
    /// reads the run's targets, so they are the rows the daemon has below
    /// the row. The row is held from the moment this starts, through that
    /// wait, and then by the run itself (`archiveInBulk`'s `heldRowID`), so
    /// no other gesture starts an archive, or archives or moves the row,
    /// while its nested rows go. The row is attempted only when every nested
    /// row is gone. A nested row the daemon refuses stays, holds back every
    /// row above it, and appears in the run's summary, which lists the row
    /// itself as not archived too; the row is not sent. A nested row the
    /// user drags out from below the row, before its turn or after it
    /// failed, is left where it went and no longer holds the row back.
    /// Before the row is sent, the run waits until no drag of this app is
    /// in flight, whether or not one took a row out from below it; a drag
    /// whose move fails puts its rows back, and a nested row back below the
    /// row holds it back again. Nor is the row sent when the run lost the
    /// connection to the daemon. While another bulk run goes, nothing runs
    /// and `refusalBeep` sounds, as `archiveInBulk` would refuse the run.
    /// While a nested row can never be archived (`nestedArchiveBlocker`),
    /// nothing runs and `refusalBeep` sounds too: the menu item is disabled
    /// then, so only a subtree that changed under an open menu reaches this.
    ///
    /// The hold keeps this app's gestures off the row, not the daemon: the
    /// CLI, say, can archive the row once its nested rows are gone. So the
    /// row is sent only if it still resolves (`findWorktree(id:)`) and is
    /// not archived when the run ends.
    func archiveWithNested(id: UUID) async {
        guard !selectionArchiveInFlight else {
            logger.info(
                "Refused archiving \(id, privacy: .public) with its nested worktrees: another archive is running, so none was attempted")
            refusalBeep()
            return
        }
        // The subtree is read once this app's drags in flight have reached
        // the daemon, so the targets are the rows it has below the row. The
        // row is held across the wait as the run will hold it, and the run
        // takes the hold over in this same turn of the main actor, so no
        // gesture gets in between.
        selectionArchiveInFlight = true
        selectionArchivePendingIDs.insert(id)
        await waitForWorktreeMovesInFlight()
        selectionArchiveInFlight = false
        selectionArchivePendingIDs.remove(id)
        if let blocker = nestedArchiveBlocker(of: id) {
            logger.info(
                "Refused archiving \(id, privacy: .public) with its nested worktrees: \(blocker.sentence, privacy: .public)")
            refusalBeep()
            return
        }
        let allGone = await archiveInBulk(nestedArchiveRunOrder(of: id), heldRowID: id) { worktree in
            try await self.worktreeArchiver(worktree.id, false, false, false)
        }
        guard allGone else {
            logger.info("Left \(id, privacy: .public) unarchived: not every nested worktree was archived")
            return
        }
        guard let row = findWorktree(id: id), row.status != .archived else {
            logger.info("Did not archive \(id, privacy: .public) after its nested worktrees: it was gone or archived by then")
            return
        }
        await archiveWorktree(id: id)
    }

    /// What the archive shortcut does about row `id`'s nested worktrees
    /// before it sends anything, or nil when it takes the plain single-row
    /// route: the row is gone, is a scratch space (whose archive leaves
    /// nested worktrees alone), has no active or creating nested worktree
    /// (`children(of:)`), or cannot be archived on its own facts
    /// (`SelectionArchive.canArchiveItself`), as a remote lane whose provider
    /// cannot archive it, since nothing done about its nested worktrees gets
    /// past that.
    ///
    /// Otherwise a row whose direct nested worktrees are all remote lanes
    /// (`NestedArchive.allRemote`) is archived with `moveNestedUp` and no
    /// question, as its row menu's plain Archive does, and any other row
    /// gets the chooser.
    func nestedArchiveShortcut(for id: UUID) -> NestedArchive.ShortcutAction? {
        guard let row = findWorktree(id: id), !row.isScratch else { return nil }
        let direct = children(of: id)
        guard !direct.isEmpty else { return nil }
        let candidate = RowActionMenuActions(appState: self, worktree: row, onRename: {}).archiveCandidate()
        guard SelectionArchive.canArchiveItself(candidate) else { return nil }
        if NestedArchive.allRemote(direct) { return .moveNestedUp }
        let directIDs = Set(direct.map(\.id))
        let deeperCount = Set(nestedArchiveRunOrder(of: id)).subtracting(directIDs).count
        return .ask(NestedArchive.alert(
            rowName: row.displayName,
            rowIsNested: nestingParentID(of: row) != nil,
            direct: direct.map { NestedArchive.NestedRow(name: $0.displayName, isRemote: !$0.location.isLocal) },
            deeperCount: deeperCount,
            blocker: nestedArchiveBlocker(of: id)))
    }

    /// The chooser the archive shortcut shows for row `id`
    /// (`nestedArchiveShortcut(for:)`), or nil when it shows none: the row
    /// takes the plain single-row route, or its nested worktrees are all
    /// remote lanes and it is archived with `moveNestedUp` unasked.
    func nestedArchivePrompt(for id: UUID) -> NestedArchive.Alert? {
        guard case .ask(let alert)? = nestedArchiveShortcut(for: id) else { return nil }
        return alert
    }

    /// The row `row`'s nested worktrees move under when it is archived with
    /// `moveNestedUp`: its parent when that resolves (`findWorktree(id:)`)
    /// to a row that is not archived, and nil, the top level, otherwise.
    /// The daemon (`WorktreeStore.moveNestedIntoPlace(of:)`) takes a row
    /// whose parent is missing or archived to the top level, so the move
    /// item's label, the chooser's button and `moveNestedIntoPlaceLocally`
    /// follow the same rule.
    func nestingParentID(of row: Worktree) -> UUID? {
        guard let parentID = row.parentWorktreeID,
              let parent = findWorktree(id: parentID),
              parent.status != .archived else { return nil }
        return parentID
    }

    /// After an archive with `moveNestedUp` succeeded, and before the row
    /// leaves the state, puts row `id`'s direct nested worktrees where the
    /// daemon moved them, with the drop's placement (`applyingMoves`): under
    /// `nestingParentID(of:)` just before the row, or at the top level, where
    /// a row from another repo goes to the end of its own repo's top level,
    /// as does every row when the row itself is not top level. Otherwise
    /// they would point at a row the app no longer lists, and leave the
    /// sidebar until the daemon's `worktreeSiblingsReordered` delta, which
    /// travels on another socket, lands and sets the daemon's numbers. A
    /// delta that came first has already moved them, and this moves nothing.
    ///
    /// The daemon committed the move before the archive replied, so this
    /// raises `worktreeFetchFence` as a drag's move does once its RPC
    /// succeeds: a worktree fetch sent before now may have read the nested
    /// rows still under the row, and its lists are discarded rather than
    /// allowed to put them back under a row the app no longer lists.
    func moveNestedIntoPlaceLocally(of id: UUID) {
        worktreeFetchFence = max(nextWorktreeFetchNumber, worktreeFetchFence)
        guard let row = findWorktree(id: id) else { return }
        let nested = children(of: id)
        guard !nested.isEmpty else { return }
        // Each destination group's rows, in their order: one group under a
        // parent, one per repo at the top level.
        let parentID = nestingParentID(of: row)
        var groups: [(repoID: UUID?, ids: [UUID])] = []
        for child in nested {
            let repoID = parentID == nil ? child.repoID : row.repoID
            if let index = groups.firstIndex(where: { $0.repoID == repoID }) {
                groups[index].ids.append(child.id)
            } else {
                groups.append((repoID: repoID, ids: [child.id]))
            }
        }
        // The row's place in the destination group, if it has one there.
        let place = parentID != nil || row.parentWorktreeID == nil ? id : nil
        let moves = groups.map { group in
            PendingWorktreeMove(
                moveID: UUID(), worktreeIDs: group.ids, newParentID: parentID,
                before: group.repoID == row.repoID ? place : nil,
                fence: nil, rpcSucceeded: false, deltaApplied: false)
        }
        assignWorktreeLists(Self.applyingMoves(moves, worktrees: worktrees, scratch: scratchWorktrees))
    }
}
