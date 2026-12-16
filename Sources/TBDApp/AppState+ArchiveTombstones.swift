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
    func removeArchivedWorktreeFromState(id: UUID) {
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
        if selectedWorktreeIDs == [id], navigateBackPastArchived(id) {
            // Selection was replaced by the applied history entry.
        } else {
            selectedWorktreeIDs.remove(id)
        }
        forgetDevServerState(worktreeID: id)
        forgetChangesSnapshot(worktreeID: id)
        // The worktree keeps its `tabs` entry, so its panel surface copy and
        // sync state are dropped here.
        forgetPanelSurfaces(worktreeID: id)
        // A restored worktree starts a fresh tab selection snapshot. Keep
        // the counter monotonic for any fetch that is still in flight.
        tabSelectionAtHydrationStart.removeValue(forKey: id)
        let removedTerminalIDs = terminals.removeValue(forKey: id)?.map(\.id) ?? []
        for terminalID in removedTerminalIDs {
            recordTerminalRemoval(terminalID: terminalID)
        }
    }
}
