import Foundation
import TBDShared

extension AppState {
    /// How long a tombstone survives without daemon confirmation before it is
    /// force-evicted. Generous: a stuck or failed archive recovers its row
    /// after this window rather than vanishing permanently.
    nonisolated static let archiveTombstoneTTL: TimeInterval = 30

    /// Returns the tombstones that should still be kept. A tombstone is evicted
    /// when the daemon confirms the archive (worktree absent from the response, or
    /// present with status `.archived`) or when it has outlived `archiveTombstoneTTL`.
    ///
    /// - Parameter daemonWorktrees: the worktree list returned by the 2 s poll.
    ///   The poll now passes `excludeArchived: true`, so archived rows are omitted
    ///   and appear as absent (`.none` in `statusByID`). Both the `.archived` case
    ///   and the `.none` case below map to "daemon confirmed gone", so tombstone
    ///   semantics are identical whether the daemon returns the row with an
    ///   `.archived` status or simply omits it.
    nonisolated static func reconcileTombstones(
        _ tombstones: [UUID: Date],
        daemonWorktrees: [Worktree],
        now: Date,
        ttl: TimeInterval = AppState.archiveTombstoneTTL
    ) -> [UUID: Date] {
        var statusByID: [UUID: WorktreeStatus] = [:]
        for wt in daemonWorktrees { statusByID[wt.id] = wt.status }
        return tombstones.filter { id, createdAt in
            switch statusByID[id] {
            case .archived, .none:
                return false                          // daemon confirmed gone
            default:
                return now.timeIntervalSince(createdAt) < ttl   // keep until TTL
            }
        }
    }

    /// Filters daemon worktrees down to what the sidebar should treat as
    /// present: drops `.archived` rows and any tombstoned ID.
    nonisolated static func visibleWorktrees(
        from daemonWorktrees: [Worktree],
        tombstones: Set<UUID>
    ) -> [Worktree] {
        daemonWorktrees.filter { $0.status != .archived && !tombstones.contains($0.id) }
    }

    /// Remove an archived worktree from all state: insert tombstone, remove from
    /// all repos' worktree lists, drop from selection, and clean up terminals.
    /// This is the single place archive cleanup lives so both `archiveWorktree`
    /// and delta-handler paths stay in sync when cleanup is extended. Where
    /// each row a running bulk archive owns stands is noted first
    /// (`noteBulkArchiveParents`).
    ///
    /// With a `successor` the row's sessions did not end: they carry on under
    /// that worktree (`WorktreeIDDelta.successor`). So its terminals, tabs and
    /// selection move there first (`moveWorkspace(of:to:)`), and none is
    /// tombstoned or cleaned up after.
    func removeArchivedWorktreeFromState(id: UUID, successor: Worktree? = nil) {
        noteBulkArchiveParents()
        recentlyArchivedWorktreeIDs[id] = Date()
        for repoID in worktrees.keys {
            worktrees[repoID]?.removeAll { $0.id == id }
        }
        scratchWorktrees.removeAll { $0.id == id }
        // If the archived worktree was the *only* selection, dropping it would
        // leave an empty detail pane — instead navigate back through history
        // to the previous still-valid view. Multi-select and not-selected
        // cases keep the plain removal behavior.
        if let successor {
            moveWorkspace(of: id, to: successor)
        } else if selectedWorktreeIDs == [id], navigateBackPastArchived(id) {
            // Selection was replaced by the applied history entry.
        } else {
            selectedWorktreeIDs.remove(id)
        }
        forgetDevServerState(worktreeID: id)
        forgetChangesSnapshot(worktreeID: id)
        // The worktree keeps its `tabs` entry unless a successor took it, so
        // its panel surface copy and sync state are dropped here.
        forgetPanelSurfaces(worktreeID: id)
        // A restored worktree starts a fresh tab selection snapshot. Keep
        // the counter monotonic for any fetch that is still in flight.
        tabSelectionAtHydrationStart.removeValue(forKey: id)
        let removedTerminalIDs = terminals.removeValue(forKey: id)?.map(\.id) ?? []
        for terminalID in removedTerminalIDs {
            recordTerminalRemoval(terminalID: terminalID)
        }
    }

    /// Hands everything the app holds for an archived worktree's live sessions
    /// to `successor`, and lists `successor` so it can be shown at once.
    ///
    /// State keyed by terminal or tab ID (split layouts, composer drafts,
    /// unread bold, limit hits) needs no move. State about the archived row or
    /// its checkout (dev servers, Changes, PR status, notes) stays behind.
    private func moveWorkspace(of id: UUID, to successor: Worktree) {
        if let repoID = successor.repoID {
            if let index = worktrees[repoID]?.firstIndex(where: { $0.id == successor.id }) {
                worktrees[repoID]?[index] = successor
            } else {
                worktrees[repoID, default: []].append(successor)
            }
        }
        // A fetch sent before now may have read the daemon before the
        // successor existed, and its lists would take the row out again.
        worktreeFetchFence = max(nextWorktreeFetchNumber, worktreeFetchFence)

        moveTerminals(of: id, to: successor.id)
        moveTabs(of: id, to: successor.id)
        if let grid = gridLayouts[id] {
            gridLayouts[id] = nil
            gridLayouts[successor.id] = grid
        }
        replaceInRecencyLogs(id, with: successor.id)
        // Last: selecting the successor reads its tabs.
        replaceInNavigation(id, with: successor.id)
    }

    /// Moves the cached terminals, and the closes still holding some of them,
    /// under `successorID`. A row a fetch already listed there is the
    /// daemon's own and is kept over the cached one.
    private func moveTerminals(of id: UUID, to successorID: UUID) {
        guard let moved = terminals[id] else { return }
        let listed = terminals[successorID] ?? []
        let movedIDs = Set(moved.map(\.id))
        let rows = moved.map { row -> Terminal in
            if let fresh = listed.first(where: { $0.id == row.id }) { return fresh }
            var row = row
            row.worktreeID = successorID
            return row
        }
        var updated = terminals
        updated[id] = nil
        updated[successorID] = rows + listed.filter { !movedIDs.contains($0.id) }
        terminals = updated

        for terminalID in movedIDs where closingTerminals[terminalID]?.worktreeID == id {
            closingTerminals[terminalID]?.worktreeID = successorID
        }
        if let held = closedTabsAwaitingDeletes.removeValue(forKey: id) {
            closedTabsAwaitingDeletes[successorID, default: []] += held
        }
    }

    /// Moves the tab strip, its stored order and its active tab under
    /// `successorID`. A terminal list for the successor can land first and
    /// give each terminal a tab of its own there; the moved tabs stand for
    /// those terminals, some inside a split, so such tabs are dropped.
    private func moveTabs(of id: UUID, to successorID: UUID) {
        guard let moved = tabs[id] else { return }
        let activeTabID = explicitActiveTabID(worktreeID: moved.isEmpty ? successorID : id)
        let movedTabIDs = Set(moved.map(\.id))
        let shownTerminalIDs = Set(moved.flatMap { tab in
            (layouts[tab.id] ?? .pane(tab.content)).allTerminalIDs()
        })
        let own = (tabs[successorID] ?? []).filter { tab in
            guard !movedTabIDs.contains(tab.id) else { return false }
            guard case .terminal(let terminalID) = tab.content else { return true }
            return !shownTerminalIDs.contains(terminalID) && closingTerminals[terminalID] == nil
        }
        // One write, so the `tabs` observer never sees the moved tabs in no
        // worktree's list.
        var updated = tabs
        updated[id] = nil
        updated[successorID] = moved + own
        tabs = updated

        if let order = worktreeTabOrders.removeValue(forKey: id), !order.isEmpty {
            worktreeTabOrders[successorID] = order
        }
        if tabStateHydratedWorktreeIDs.remove(id) != nil {
            tabStateHydratedWorktreeIDs.insert(successorID)
        }
        activeTabIndices.removeValue(forKey: id)
        repointActiveTab(worktreeID: successorID, to: activeTabID)
    }
}
