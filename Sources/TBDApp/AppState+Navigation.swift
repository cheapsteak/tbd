import Foundation
import TBDShared

/// A single navigable view state — a worktree selection (one or more), a
/// repo selection (showing archived worktrees in the detail pane), or a
/// remote-session selection. Remote sessions are first-class here (unlike
/// scratch spaces, which keep the documented back/forward scope cut) because
/// they now render inside a repo's own sidebar section beside local
/// worktrees — a click into one that doesn't populate history reads as a
/// broken back button, not a deliberate omission.
enum NavigationEntry: Equatable, Codable {
    case worktrees([UUID])
    case repo(UUID)
    case remoteSession(RemoteSessionSelection)
}

/// Identity of a selected remote-session sidebar row: the provider's
/// registry name plus the provider-minted session id (see
/// `docs/remote-provider-contract.md` § Identity & drift — sessions have no
/// UUID, the provider mints an opaque string id). Parallel to
/// `selectedScratchSection`/`selectedRepoID` and, as of `NavigationEntry
/// .remoteSession`, fully integrated into back/forward history.
struct RemoteSessionSelection: Equatable, Hashable, Codable {
    let provider: String
    let sessionID: String
}

/// The saved form of the sidebar back/forward history
/// (`AppState.navigationHistoryKey`). Synthesized coding: an unknown entry
/// kind fails the whole decode, which loads as an empty history.
struct NavigationHistorySnapshot: Codable, Equatable {
    var entries: [NavigationEntry]
    var index: Int

    /// Mirrors the in-memory invariants: at most `cap` entries, index -1 iff
    /// empty, otherwise an in-range index.
    func isWellFormed(cap: Int) -> Bool {
        guard entries.count <= cap else { return false }
        return entries.isEmpty ? index == -1 : entries.indices.contains(index)
    }
}

// MARK: - Sidebar reveal

extension AppState {
    /// Pick which sidebar row a status-bar click should reveal.
    ///
    /// - Exactly one worktree selected → that worktree's ID.
    /// - Multiple selected → the selected worktree whose UUID string sorts
    ///   first alphabetically among those that still exist in `worktrees` or
    ///   `scratchWorktrees` (scratch spaces live only in the latter).
    ///   Returns `nil` when none of the selected IDs exist (all stale).
    /// - No worktree selected but `selectedRepoID` set → the repo ID (the repo
    ///   header row is tagged with repo.id so scrolling to it works).
    /// - Otherwise → nil.
    nonisolated static func sidebarRevealTarget(
        selectedWorktreeIDs: Set<UUID>,
        worktrees: [UUID: [Worktree]],
        scratchWorktrees: [Worktree],
        selectedRepoID: UUID?
    ) -> UUID? {
        if selectedWorktreeIDs.count == 1 {
            return selectedWorktreeIDs.first
        } else if selectedWorktreeIDs.count > 1 {
            // Sort by uuidString for a stable, deterministic pick.
            let allWorktreeIDs = Set(
                worktrees.values.flatMap { $0 }.map(\.id) + scratchWorktrees.map(\.id)
            )
            let candidates = selectedWorktreeIDs.filter { allWorktreeIDs.contains($0) }
            return candidates.min(by: { $0.uuidString < $1.uuidString })
        } else if let repoID = selectedRepoID {
            return repoID
        } else {
            return nil
        }
    }

    /// Expand the repo containing `worktreeID` (if collapsed) so its row is
    /// part of the rendered sidebar list. Updates local state synchronously
    /// (List rerender + scroll), persists via RPC fire-and-forget. No-op for
    /// unknown IDs. Intentionally repo-scoped (dict-only, not `findWorktree`):
    /// scratch spaces have no repo row to expand.
    @MainActor
    func expandRepoContaining(worktreeID: UUID) {
        guard let worktree = worktrees.values.flatMap({ $0 }).first(where: { $0.id == worktreeID }),
              let repoIdx = repos.firstIndex(where: { $0.id == worktree.repoID }),
              let repoID = worktree.repoID,
              !repos[repoIdx].expanded
        else { return }
        repos[repoIdx].expanded = true
        Task { try? await daemonClient.setRepoExpanded(id: repoID, expanded: true) }
    }

    /// Expand the repo section holding `session`'s row (if collapsed), the
    /// remote-session twin of `expandRepoContaining(worktreeID:)`. A session
    /// renders in a repo section when its `resolvedRepoID` names a repo
    /// `SidebarSessionPlacement.knownRepoIDs` counts; otherwise it renders
    /// under its provider's header, which never collapses, and this is a
    /// no-op. Groups inside the section (Remote, Exited, Ended) are opened by
    /// the sidebar's own selection reveal, not here.
    @MainActor
    func expandRepoContaining(remoteSession session: RemoteSessionInfo) {
        guard let repoID = session.resolvedRepoID,
              SidebarSessionPlacement.knownRepoIDs(repos: repos, repoFilter: repoFilter).contains(repoID),
              let repoIdx = repos.firstIndex(where: { $0.id == repoID }),
              !repos[repoIdx].expanded
        else { return }
        repos[repoIdx].expanded = true
        Task { try? await daemonClient.setRepoExpanded(id: repoID, expanded: true) }
    }
}

extension AppState {
    /// Maximum number of entries to retain in the navigation history.
    static let navigationHistoryCap = 100

    /// Refresh the toolbar flags and save the history. Every path that changes
    /// `navigationEntries` or `navigationIndex` ends here, so none can skip
    /// the save. Flag-only refreshes (data loaded, entries went stale) call
    /// `updateNavigationFlags()` directly and do not write.
    func navigationHistoryDidChange() {
        updateNavigationFlags()
        persistNavigationHistory()
    }

    private func persistNavigationHistory() {
        let snapshot = NavigationHistorySnapshot(entries: navigationEntries, index: navigationIndex)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        userDefaults.set(data, forKey: Self.navigationHistoryKey)
    }

    /// Load the saved history. Called once from `init`, before the saved
    /// selection is restored. A missing, undecodable or malformed value
    /// leaves the history empty. Does not save and does not compute flags:
    /// the worktree/repo/remote lists are still empty here, so flags are
    /// computed after they load.
    func restoreNavigationHistory() {
        guard let data = userDefaults.data(forKey: Self.navigationHistoryKey),
              let snapshot = try? JSONDecoder().decode(NavigationHistorySnapshot.self, from: data),
              snapshot.isWellFormed(cap: Self.navigationHistoryCap)
        else { return }
        navigationEntries = snapshot.entries
        navigationIndex = snapshot.index
    }

    /// A navigation the user made. It is later than any banner click still
    /// held and any archived lookup still in flight, so it drops the one
    /// (`dropHeldRemoteSessionLink`) and supersedes the other
    /// (`supersedeArchivedLookup`): neither's late answer can then replace
    /// it. Only the sites of a user's gesture call it, and `recordNavigation`
    /// lists them. A selection the app changes on its own drops a held click
    /// (`recordNavigation`) but never supersedes a lookup.
    ///
    /// A click that is only held is no navigation and calls nothing here;
    /// its replay is one, and does.
    @MainActor
    func userDidNavigate() {
        dropHeldRemoteSessionLink()
        supersedeArchivedLookup()
    }

    /// Record a new navigation entry. Does nothing while navigating
    /// (back/forward in progress), and records nothing when the entry equals
    /// the current head. Truncates any forward history when the user
    /// navigates somewhere new mid-stack.
    ///
    /// A selection change also drops a held banner click
    /// (`pendingRemoteSessionLink`), so the remote load that would answer it
    /// cannot replace the new selection. That holds when the entry equals the
    /// current head too: with a click held, a relaunch restores the history
    /// but not the selection, so selecting the head's worktree changes the
    /// selection and records nothing new. `selectionChanged` is false when
    /// the worktree selection's `didSet` re-fires with the set unchanged, as
    /// a `remove` of an id that was not selected does when an unselected
    /// worktree is archived; that keeps the click.
    ///
    /// It supersedes no archived lookup (`navigateToArchivedWorktree`): the
    /// selection's `didSet` also runs for the changes the app makes on its
    /// own, such as a finished create swapping its placeholder for the real
    /// row, a pruned multi-selection or a restored saved selection. The user
    /// made none of those, so the link the lookup answers is still the
    /// latest thing they asked for: those changes drop a held click and leave
    /// the lookup to land. A navigation the user makes says so where it
    /// happens (`userDidNavigate`), which drops the click and supersedes the
    /// lookup, and these are all of them:
    ///
    ///  - **Sidebar and dock:** every selection change the user makes in the
    ///    outline or the dock (`outlineViewSelectionDidChange`,
    ///    `tableViewSelectionDidChange`), and a click on a row there (their
    ///    `handleClick(row:at:)`), which on the row already selected changes
    ///    no selection.
    ///  - **Other gestures that select:** `navigateToActiveWorktree` (a
    ///    pinned-dock tap, among others), the jump menu
    ///    (`JumpMenuController.select`), ⌘1–9 (`selectWorktreeByIndex`),
    ///    `selectRepo`, `selectRemoteSession`, `selectScratchSection` and
    ///    `selectRemoteProvider`.
    ///  - **History:** `navigateBack` and `navigateForward`, which replay an
    ///    entry with recording off.
    ///  - **Newer clicks:** `navigateToWorktree`, and a banner click
    ///    `navigateToRemoteSession` answers at once.
    ///
    /// The click's own end drops it without superseding anything, through
    /// `dropHeldRemoteSessionLink`: the drain that takes it to answer it
    /// (whose answer then supersedes), and its expiry
    /// (`dropExpiredRemoteSessionLink`).
    ///
    /// The paths that must keep the click keep it: `restoreSavedSelection`
    /// does nothing while a click is held, the drain clears the click before
    /// its own replay runs, history entries are replayed with recording off,
    /// and an archived lookup that resolves after the click puts it back
    /// (`performArchivedNavigation`).
    func recordNavigation(_ entry: NavigationEntry, selectionChanged: Bool = true) {
        guard !isNavigating else { return }
        if selectionChanged {
            dropHeldRemoteSessionLink()
        }
        if navigationIndex >= 0 && navigationIndex < navigationEntries.count {
            if navigationEntries[navigationIndex] == entry { return }
        }
        // Truncate forward history if we're not at the head.
        if navigationIndex < navigationEntries.count - 1 {
            navigationEntries.removeSubrange((navigationIndex + 1)...)
        }
        navigationEntries.append(entry)
        navigationIndex = navigationEntries.count - 1

        // Cap history — drop oldest, keep currentIndex pointing to the same entry.
        while navigationEntries.count > Self.navigationHistoryCap {
            navigationEntries.removeFirst()
            navigationIndex -= 1
        }

        navigationHistoryDidChange()
    }

    /// Move back to the nearest usable prior entry and apply it. Skips stale
    /// entries (archived/gone worktrees, removed repos) so back never lands on
    /// a dead view. No-op if no usable prior entry exists.
    func navigateBack() {
        guard canGoBack else { return }
        guard let index = usableEntryIndex(from: navigationIndex - 1, step: -1) else {
            // Entries went stale since the flags were last computed (e.g. a
            // worktree vanished without a navigation event) — refresh them so
            // the dead button disables itself instead of staying enabled.
            updateNavigationFlags()
            return
        }
        navigationIndex = index
        // A user's navigation: it drops a held banner click and supersedes
        // an archived lookup. The replay below records nothing.
        userDidNavigate()
        withNavigating { applyNavigationEntry(navigationEntries[index]) }
        navigationHistoryDidChange()
    }

    /// Move forward to the nearest usable next entry and apply it. Skips stale
    /// entries (archived/gone worktrees, removed repos) so forward never lands
    /// on a dead view. No-op if no usable next entry exists.
    func navigateForward() {
        guard canGoForward else { return }
        guard let index = usableEntryIndex(from: navigationIndex + 1, step: 1) else {
            // See navigateBack: refresh stale flags on the dead-end path.
            updateNavigationFlags()
            return
        }
        navigationIndex = index
        // As in navigateBack.
        userDidNavigate()
        withNavigating { applyNavigationEntry(navigationEntries[index]) }
        navigationHistoryDidChange()
    }

    /// Navigate back to the most recent usable history entry after `archivedID`
    /// was archived. Walks backwards from the current index, skipping entries
    /// that reference the archived worktree or worktrees that no longer exist,
    /// and applies the first usable one. Returns `false` (leaving selection
    /// untouched) when no usable entry exists, so callers can fall back to the
    /// plain empty-selection behavior.
    func navigateBackPastArchived(_ archivedID: UUID) -> Bool {
        guard navigationIndex >= 0, !navigationEntries.isEmpty else { return false }
        let start = min(navigationIndex, navigationEntries.count - 1)
        guard let index = usableEntryIndex(from: start, step: -1, excluding: archivedID) else {
            return false
        }
        navigationIndex = index
        withNavigating { applyNavigationEntry(navigationEntries[index]) }
        navigationHistoryDidChange()
        return true
    }

    /// Put `successorID` in `id`'s place in the history and in the selection,
    /// when a worktree's sessions carry on under another one
    /// (`WorktreeIDDelta.successor`). No entry then names the archived row, so
    /// Back from the successor goes where Back from that row went. The
    /// selection keeps its order, and one without `id` is left alone.
    ///
    /// Like any selection the app changes on its own, the change drops a held
    /// banner click and supersedes no archived lookup (`recordNavigation`).
    func replaceInNavigation(_ id: UUID, with successorID: UUID) {
        var entries: [NavigationEntry] = []
        var index = navigationIndex
        for (offset, original) in navigationEntries.enumerated() {
            var entry = original
            if case .worktrees(let ids) = original {
                entry = .worktrees(Self.replacing(id, with: successorID, in: ids))
            }
            // Two neighbours the replacement made equal are one stop.
            if entry == entries.last {
                if offset <= navigationIndex { index -= 1 }
                continue
            }
            entries.append(entry)
        }
        if entries != navigationEntries {
            navigationEntries = entries
            navigationIndex = index
            navigationHistoryDidChange()
        }

        guard selectedWorktreeIDs.contains(id) else { return }
        let order = Self.replacing(id, with: successorID, in: selectionOrder)
        withNavigating {
            selectedWorktreeIDs = Set(order)
            selectionOrder = order // must come after; didSet above rebuilds from unordered Set
        }
        recordNavigation(.worktrees(order))
    }

    /// `ids` with `successorID` in `id`'s place, kept once where that makes it
    /// a repeat.
    nonisolated static func replacing(_ id: UUID, with successorID: UUID, in ids: [UUID]) -> [UUID] {
        guard ids.contains(id) else { return ids }
        var seen = Set<UUID>()
        return ids.map { $0 == id ? successorID : $0 }.filter { seen.insert($0).inserted }
    }

    /// Walk `navigationEntries` from `start` in `step` direction (+1/-1) and
    /// return the index of the first usable entry, or nil if none.
    /// Internal (not private) because `updateNavigationFlags()` lives in
    /// AppState.swift (next to its `private(set)` flags) and needs the walker
    /// to compute usability-aware values.
    ///
    /// `targets` holds what entries are checked against; a caller that walks
    /// both ways passes one so the walks share it.
    func usableEntryIndex(
        from start: Int,
        step: Int,
        excluding archivedID: UUID? = nil,
        targets: NavigationTargets? = nil
    ) -> Int? {
        let targets = targets ?? NavigationTargets(self)
        var index = start
        while index >= 0 && index < navigationEntries.count {
            if isUsableEntry(navigationEntries[index], excluding: archivedID, targets: targets) { return index }
            index += step
        }
        return nil
    }

    /// Whether a history entry is still a valid landing spot: worktree entries
    /// must not reference `archivedID` (when given) and every referenced
    /// worktree must still exist; repo entries must reference a repo we still
    /// know about; remote-session entries must still be present (and not
    /// dismissed) in the mirror.
    private func isUsableEntry(
        _ entry: NavigationEntry, excluding archivedID: UUID?, targets: NavigationTargets
    ) -> Bool {
        switch entry {
        case .worktrees(let ids):
            guard !ids.isEmpty else { return false }
            if let archivedID, ids.contains(archivedID) { return false }
            return ids.allSatisfy { targets.worktreeIDs.contains($0) }
        case .repo(let id):
            return repos.contains { $0.id == id }
        case .remoteSession(let selection):
            return targets.remoteSelections.contains(selection)
        }
    }

    /// Run `block` with `isNavigating` set so the resulting selection mutations
    /// don't get recorded as new history entries.
    private func withNavigating(_ block: () -> Void) {
        isNavigating = true
        defer { isNavigating = false }
        block()
    }

    /// Apply a navigation entry to the live selection state. Mirrors the work
    /// `selectRepo` would do for repo entries (refreshing archived worktrees).
    private func applyNavigationEntry(_ entry: NavigationEntry) {
        let leavingRepoID = selectedRepoID
        switch entry {
        case .worktrees(let ids):
            if let leavingRepoID { clearRevivingArchived(repoID: leavingRepoID) }
            selectedRepoID = nil
            selectedScratchSection = false
            selectedRemoteProvider = nil
            selectedRemoteSession = nil
            selectedWorktreeIDs = Set(ids)
            selectionOrder = ids // must come after; didSet above rebuilds from unordered Set
        case .repo(let id):
            if let leavingRepoID, leavingRepoID != id {
                clearRevivingArchived(repoID: leavingRepoID)
            }
            selectedWorktreeIDs = []
            selectedRepoID = id
            selectedScratchSection = false
            selectedRemoteProvider = nil
            selectedRemoteSession = nil
            Task { await refreshArchivedWorktrees(repoID: id) }
            Task { await refreshReapRecords(repoID: id) }
        case .remoteSession(let selection):
            // Shares `activateRemoteSession` with `selectRemoteSession` (see
            // its doc comment) rather than calling `selectRemoteSession`
            // directly — that call also records a NEW navigation entry via
            // `recordNavigation`, which happens to be a no-op here (guarded
            // by `isNavigating`, set by the caller's `withNavigating`) but
            // routing through the shared, recording-free helper keeps this
            // case symmetric with `.worktrees`/`.repo` above, which likewise
            // never call their own "select" functions and instead apply
            // state directly. Plus the same `leavingRepoID` revive-snapshot
            // cleanup those two cases do — `activateRemoteSession` alone
            // doesn't do this (a plain click never reaches this path).
            if let leavingRepoID { clearRevivingArchived(repoID: leavingRepoID) }
            activateRemoteSession(selection, reattach: false)
        }
    }

    /// Drop any lingering revive snapshots that belong to the given repo —
    /// called when the user leaves that repo's archived view, so coming back
    /// shows a fresh list without "Revived ✓" rows.
    func clearRevivingArchived(repoID: UUID) {
        revivingArchived = revivingArchived.filter { _, state in
            state.snapshot.repoID != repoID
        }
    }

}

extension AppState {
    /// Select a remote-session sidebar row: shows `RemoteSessionDetailView`
    /// (Task 10) in the content pane. Mirrors `selectScratchSection()`/
    /// `selectRepo(id:)` — clears the other three mutually-exclusive sidebar
    /// selections. Also clears this session's unread entry, mirroring
    /// `markSelectedWorktreesAsRead`'s optimistic local clear-on-select — the
    /// daemon has no per-remote-session read-state to round-trip, so this is
    /// purely a local bookkeeping clear. Records a navigation entry (see
    /// `activateRemoteSession`) so back/forward can return here — remote
    /// sessions now sit inside a repo's own sidebar section beside local
    /// worktrees, so they participate in history exactly like a worktree
    /// selection does (unlike scratch spaces, which keep the documented
    /// scope cut).
    ///
    /// - Parameter reattach: an explicit re-attach request (the context
    ///   menu's "Attach" item). `false` (the default, used by a plain row
    ///   click) leaves an already-current session's detach state alone —
    ///   see `showRemoteSessionSurface`.
    ///
    /// A navigation the user made (`userDidNavigate`). Its callers are a
    /// row's context menu, a provider desk row, an answered banner click, and
    /// the worktree selection's `didSet` for a remote session's id, which
    /// only the user's own selections write there.
    func selectRemoteSession(provider: String, sessionID: String, reattach: Bool = false) {
        userDidNavigate()
        let selection = RemoteSessionSelection(provider: provider, sessionID: sessionID)
        activateRemoteSession(selection, reattach: reattach)
        recordNavigation(.remoteSession(selection))
    }

    /// Select a provider header without attaching to a session. The desk is a
    /// read-only projection of data already mirrored in AppState.
    ///
    /// A header click is a navigation the user made (`userDidNavigate`): it
    /// drops a held banner click and supersedes an archived lookup.
    func selectRemoteProvider(_ provider: String) {
        userDidNavigate()
        highlightedArchivedWorktreeID = nil
        selectedWorktreeIDs = []
        selectedRepoID = nil
        selectedScratchSection = false
        selectedRemoteSession = nil
        selectedRemoteProvider = provider
    }

    /// Shared state transition for landing on a remote-session selection —
    /// used by both a plain click/context-menu action (`selectRemoteSession`,
    /// which additionally records a navigation entry) and back/forward
    /// replay (`applyNavigationEntry`, which must NOT record a new entry
    /// while replaying one — `recordNavigation` guards on `isNavigating`,
    /// but `selectRemoteSession` isn't reused directly there so the two
    /// call sites stay symmetric with how `.worktrees`/`.repo` apply state
    /// directly rather than through their own "select" functions).
    ///
    /// Clears the other mutually-exclusive selections and clears unread
    /// state. Browsing and history replay never request a new connection;
    /// only an explicit Attach action (`reattach`, the context menu's
    /// "Attach" item) changes attach intent.
    private func activateRemoteSession(_ selection: RemoteSessionSelection, reattach: Bool) {
        highlightedArchivedWorktreeID = nil
        selectedWorktreeIDs = []
        selectedRepoID = nil
        selectedScratchSection = false
        selectedRemoteProvider = nil
        showRemoteSessionSurface(selection, reattach: reattach)
    }

    /// Put `selection` on the remote-session surface, WITHOUT touching the
    /// four mutually-exclusive sidebar selections.
    ///
    /// Split out of `activateRemoteSession` because a session now has two
    /// sidebar rows that can lead to it, and they disagree about exactly one
    /// thing — what stays selected. A Remote-section row IS the selection, so
    /// activating it clears the worktree selection. An adopted lane's worktree
    /// row is ALSO the selection, and clearing it would deselect the very row
    /// the user clicked; that path keeps `selectedWorktreeIDs` and calls this
    /// half directly (`syncRemoteSurfaceToWorktreeSelection`).
    ///
    /// Both row kinds share the unread clear. A plain selection only browses
    /// the surface; an explicit Attach action also records connection intent,
    /// clears a clean-detach flag, and ends a transcript hide on `selection`
    /// (`remoteTranscriptHiddenSelection`).
    func showRemoteSessionSurface(
        _ selection: RemoteSessionSelection, reattach: Bool
    ) {
        selectedRemoteSession = selection
        unreadByRemoteSession[selection] = nil
        if reattach {
            touchAttachedRemoteSession(selection)
            clearRemoteSessionDetachedFlag(selection)
            endRemoteTranscriptHide(for: selection)
        }
        focusRemoteTerminalAfterSelectionChange(selection)
    }

    /// Point the remote-session surface at the selected worktree row when that
    /// row is an adopted remote lane, and clear it otherwise.
    ///
    /// Called from `selectedWorktreeIDs`'s `didSet`, where it replaces a bare
    /// `selectedRemoteSession = nil`. That clearing is load-bearing and is kept
    /// for every other case: `DetailSectionHostPager.targetTab` routes to the
    /// remote tab purely on `selectedRemoteSession`, so a stale value would
    /// leave the remote pane in front while a LOCAL row is selected.
    ///
    /// What it fixes: adoption moved remote sessions into the repo tree as
    /// worktree rows, and an adopted session is deliberately rendered by that
    /// row alone — `SidebarSessionPlacement.sessions` drops it (it resolved to
    /// a known repo) and `SidebarSessionPlacement.matchedRemoteSessionIndices`
    /// drops it (a row already stands for it). So the lane row became the ONLY
    /// way in, while the surface behind it stayed reachable only from a session
    /// row that no longer exists. Selecting the lane landed on an ordinary worktree pane
    /// for a row with no path, no tmux server and no terminals — an empty
    /// pane. The binding was on the row the whole time (`Worktree.location`);
    /// nothing performed the mapping.
    func syncRemoteSurfaceToWorktreeSelection() {
        guard let selection = AppState.remoteSurfaceSelection(
            forWorktreeSelection: selectedWorktreeIDs, in: allWorktrees)
        else {
            selectedRemoteSession = nil
            return
        }
        showRemoteSessionSurface(selection, reattach: false)
    }

    /// The provider session a worktree selection stands for, or nil when it
    /// stands for none. Pure, so the rule is testable without a view hierarchy
    /// — which matters here, because the bug this fixes was invisible to every
    /// existing unit test.
    ///
    /// Exactly one row, and that row a remote lane. The single-selection rule
    /// is a decision, not an accident: the remote surface describes ONE
    /// session, while a multi-selection means the split terminal grid. A mixed
    /// local+remote selection therefore keeps the grid (where a remote lane
    /// contributes the same empty pane it always has) rather than silently
    /// promoting one member of the selection to own the whole detail area.
    ///
    /// A creation placeholder is excluded by its empty session id: no session
    /// exists yet, so there is nothing to attach to or describe. Its row shows
    /// "Creating…" and swaps for the adopted row, which has a real binding —
    /// see `RemoteLanePlaceholder`.
    nonisolated static func remoteSurfaceSelection(
        forWorktreeSelection ids: Set<UUID>, in worktrees: [Worktree]
    ) -> RemoteSessionSelection? {
        guard ids.count == 1, let id = ids.first,
              let worktree = worktrees.first(where: { $0.id == id }),
              let binding = worktree.providerBinding,
              !binding.sessionID.isEmpty
        else { return nil }
        return RemoteSessionSelection(provider: binding.provider, sessionID: binding.sessionID)
    }
}

/// What a history walk checks entries against. Each set is built at most once,
/// so a walk stays linear, and only when an entry of its kind is reached:
/// `updateNavigationFlags()` runs on every remote refresh, and the nearest
/// entry usually settles it. Good for one synchronous walk, never stored: it
/// keeps what it first read.
@MainActor
final class NavigationTargets {
    private let appState: AppState

    init(_ appState: AppState) { self.appState = appState }

    /// `allWorktrees` includes scratch spaces, so back/forward can land on a
    /// live scratch selection instead of skipping it as stale.
    private(set) lazy var worktreeIDs = Set(appState.allWorktrees.map(\.id))

    /// A remote-session entry is usable iff the mirror still reports it AND it
    /// hasn't been dismissed. `gone` (still reported, just no longer live)
    /// stays usable, matching the detail view and context menu, which both
    /// still render a gone row (read-only) rather than treating it as absent.
    private(set) lazy var remoteSelections = Set(
        appState.remoteSessions
            .filter { !$0.dismissed }
            .map { RemoteSessionSelection(provider: $0.provider, sessionID: $0.payload.id) }
    )
}
