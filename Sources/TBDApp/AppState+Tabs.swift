import AppKit
import Foundation
import SwiftUI
import TBDShared
import os

private let logger = Logger(subsystem: "com.tbd.app", category: "AppState+Tabs")

/// Edge of a tab where a drop should insert the dragged tab.
enum DropEdge: Sendable, Equatable {
    case leading, trailing
}

/// What the active selection should follow when `applyStoredOrder` re-points it.
///
/// A bare `UUID?` cannot express this: it conflates "the caller omitted an
/// anchor, derive one" with "the caller captured no valid pre-mutation
/// selection". Those need opposite handling — deriving after a mutation reads
/// the already-mutated array, where a stale index has silently re-bound to
/// whatever slid into its slot, and pinning that would hand the resolver an
/// arbitrary tab it then honours as a deliberate choice.
enum ActiveTabAnchor: Sendable, Equatable {
    /// Derive the anchor from the current selection. Correct only for a pure
    /// reorder — i.e. when no tab has been added or removed since that
    /// selection was made.
    case derive
    /// Follow this tab id, captured BEFORE the caller mutated the array. `nil`
    /// means there was no explicit selection to preserve, and the selection is
    /// cleared so `resolvedActiveTabIndex`'s default applies.
    case pinned(UUID?)
}

/// The refusals one tab close has collected (`AppState.showTabCloseRefusal`),
/// so its terminals share one alert however far apart their answers land.
@MainActor
final class TabCloseRefusals {
    /// The daemon's messages the alert on screen carries.
    var messages: [String] = []
    /// The alert text this close last showed.
    var shownAlert: String?
}

extension AppState {

    // MARK: - Active tab resolution

    /// The tab index a worktree should display: the stored selection when it is
    /// still in range, otherwise 0, the first tab.
    ///
    /// Single source of truth for "which tab is showing". Every read of
    /// `activeTabIndices` that used to spell its own `?? 0` / `min(idx, count - 1)`
    /// fallback routes through here, because those spellings disagreed: a stale or
    /// oversized index clamped to `count - 1`, landing on whatever tab was last.
    /// Falling back to the first tab instead lands on the agent, matching the
    /// daemon's own "active = primary" default.
    ///
    /// Never overrides a deliberate selection: an in-range stored index is
    /// returned as-is. Returns 0 for an empty tab array too; callers must
    /// guard on `isEmpty` before indexing.
    func resolvedActiveTabIndex(worktreeID: UUID) -> Int {
        guard let stored = activeTabIndices[worktreeID],
              let arr = tabs[worktreeID], arr.indices.contains(stored) else { return 0 }
        return stored
    }

    /// The tab a worktree should display, or nil when it has no tabs.
    func resolvedActiveTab(worktreeID: UUID) -> TBDShared.Tab? {
        let arr = tabs[worktreeID] ?? []
        guard !arr.isEmpty else { return nil }
        return arr[resolvedActiveTabIndex(worktreeID: worktreeID)]
    }

    /// The tab.id of the worktree's EXPLICIT selection — nil when nothing is
    /// selected or the stored index is out of range. Deliberately does not fall
    /// back to `resolvedActiveTabIndex`: this is the identity a mutation must
    /// preserve, and "no explicit selection" has to stay "no explicit
    /// selection" so the resolver's default keeps applying dynamically.
    func explicitActiveTabID(worktreeID: UUID) -> UUID? {
        guard let arr = tabs[worktreeID],
              let idx = activeTabIndices[worktreeID],
              arr.indices.contains(idx) else { return nil }
        return arr[idx].id
    }

    /// Re-point the stored active index at `tabID`'s CURRENT position after a
    /// mutation of `tabs[worktreeID]`. A nil `tabID` — or one that no longer
    /// exists — clears the entry rather than leaving a stale index behind, so
    /// `resolvedActiveTabIndex`'s first-tab default takes over instead of a
    /// clamp that would land on whatever tab is last.
    ///
    /// Writes nothing when the entry already holds the right value — every
    /// write to `activeTabIndices` notifies every view that reads it.
    func repointActiveTab(worktreeID: UUID, to tabID: UUID?) {
        guard let tabID,
              let newIdx = tabs[worktreeID]?.firstIndex(where: { $0.id == tabID }) else {
            if activeTabIndices[worktreeID] != nil {
                activeTabIndices.removeValue(forKey: worktreeID)
            }
            return
        }
        if activeTabIndices[worktreeID] != newIdx {
            activeTabIndices[worktreeID] = newIdx
        }
    }

    // MARK: - Tab metadata loading

    /// Fetch a worktree's persisted tab state, unless it is already hydrated, a
    /// fetch is already in flight, or the attempt budget is spent.
    ///
    /// The retry this gates exists for one narrow window: the daemon inserts a
    /// new worktree's terminal rows *before* it persists tab order / active
    /// tab, so a poll landing in between answers `[]` + nil and the worktree is
    /// stranded with no stored order and no hydrated selection. One retry
    /// always suffices in practice — the daemon writes milliseconds later and
    /// the terminal poll is ~2s.
    ///
    /// Three guards, because `reconcileTabs` (the only caller) runs on every
    /// terminal-list change and `Terminal` compares unequal whenever an agent's
    /// `activityState` flips, i.e. constantly:
    ///
    /// - **hydrated** — the success latch; nothing more to fetch.
    /// - **in flight** — overlapping reconciles must not stack `Task`s for the
    ///   same worktree.
    /// - **attempt cap** — a worktree whose tab state is legitimately and
    ///   permanently empty (bare `main` rows exist in the wild), or whose
    ///   `listTabs` fails the same way every time, would otherwise re-fire the
    ///   RPC forever, with no backoff. `loadTabStates` refunds the attempt only
    ///   for a disconnect (see its `catch`), so a persistent per-worktree error
    ///   still spends the budget and stops.
    func scheduleTabStateHydration(worktreeID: UUID) {
        guard !tabStateHydratedWorktreeIDs.contains(worktreeID),
              tabStateFetchTasks[worktreeID] == nil,
              tabStateFetchAttempts[worktreeID, default: 0] < Self.maxTabStateHydrationAttempts
        else { return }
        // A click can run after we queue the fetch but before its Task starts.
        // Its persistence is asynchronous too, so even a retry can read the old
        // tab. All attempts belong to the same initial restore.
        let selectionAtStart = tabSelectionAtHydrationStart[worktreeID]
            ?? userTabSelectionCount(worktreeID: worktreeID)
        // Only scheduling can create this snapshot. If archive clears it
        // while a fetch is suspended, a late reply cannot put it back.
        tabSelectionAtHydrationStart[worktreeID] = selectionAtStart
        tabStateFetchAttempts[worktreeID, default: 0] += 1
        // The handle is stored, not discarded: it IS the in-flight marker, and
        // it lets a caller (today, only tests) await this scheduled work
        // instead of watching for a side effect. The closure is MainActor-bound
        // like its creator, so it cannot start before this assignment lands,
        // and it clears its own entry as its last act — once `value` resumes,
        // the worktree is eligible to schedule again.
        tabStateFetchTasks[worktreeID] = Task {
            await self.loadTabStates(worktreeID: worktreeID, selectionAtStart: selectionAtStart)
            if self.tabStateFetchAttempts[worktreeID, default: 0] >= Self.maxTabStateHydrationAttempts {
                self.tabSelectionAtHydrationStart.removeValue(forKey: worktreeID)
            }
            self.tabStateFetchTasks.removeValue(forKey: worktreeID)
        }
    }

    /// Pull stored label overrides and tab order from the daemon for a worktree.
    /// Called the first time a worktree's tabs appear in memory.
    ///
    /// Every state write below is guarded on an actual change: this runs on a
    /// retry path, and an unconditional write to a tracked property notifies
    /// every reader of it for a response that changed nothing.
    func loadTabStates(worktreeID: UUID) async {
        await loadTabStates(worktreeID: worktreeID, selectionAtStart: userTabSelectionCount(worktreeID: worktreeID))
    }

    private func loadTabStates(worktreeID: UUID, selectionAtStart: Int) async {
        do {
            let response = try await tabStatesFetcher(worktreeID)
            if worktreeTabOrders[worktreeID] != response.order {
                worktreeTabOrders[worktreeID] = response.order
            }
            // Only a response that actually carried persisted state counts as
            // hydrated. A poll landing between the daemon inserting the terminal
            // rows and persisting tab order / active tab answers `[]` + nil; the
            // re-fetch gate in `scheduleTabStateHydration` keeps retrying (up to
            // its cap) until the daemon has written something, and stops once it
            // has (see `tabStateHydratedWorktreeIDs`).
            if !response.order.isEmpty || response.activeTabID != nil {
                tabStateHydratedWorktreeIDs.insert(worktreeID)
                tabSelectionAtHydrationStart.removeValue(forKey: worktreeID)
            }
            // Apply stored labels to any in-memory tabs that already exist.
            if var arr = tabs[worktreeID] {
                let labelByID = Dictionary(uniqueKeysWithValues: response.tabs.map { ($0.id, $0.label) })
                var changed = false
                for i in arr.indices {
                    guard let label = labelByID[arr[i].id], arr[i].label != label else { continue }
                    arr[i].label = label
                    changed = true
                }
                if changed {
                    tabs[worktreeID] = arr
                }
                applyStoredOrder(worktreeID: worktreeID)
            }
            // Hydrate the persisted active tab. Must run AFTER applyStoredOrder
            // so the resolved index reflects the persisted order. If the stored
            // ID no longer exists (tab was deleted), gracefully fall through and
            // leave activeTabIndices unchanged (the view layer then shows the
            // first tab via `resolvedActiveTabIndex`).
            if userTabSelectionCount(worktreeID: worktreeID) == selectionAtStart,
               let activeID = response.activeTabID,
               let arr = tabs[worktreeID],
               let idx = arr.firstIndex(where: { $0.id == activeID }),
               activeTabIndices[worktreeID] != idx {
                activeTabIndices[worktreeID] = idx
            }
        } catch {
            // Only a DISCONNECT is refunded. It says nothing about whether the
            // daemon has written yet, the poll that would retry is stopped
            // anyway (`handleConnectionError` clears `isConnected`), and
            // burning the budget would strand the worktree for the session.
            //
            // Every other error consumes budget, and must: a decode failure or
            // a per-worktree RPC rejection repeats deterministically while
            // `isConnected` stays set, so the ~2s poll keeps driving
            // `refreshWorktrees` -> `reconcileTabs` -> here. Refunding those
            // would re-fire `listTabs` every poll, forever, with no backoff —
            // the exact storm the cap exists to prevent.
            if Self.isDisconnectError(error),
               let spent = tabStateFetchAttempts[worktreeID], spent > 0 {
                tabStateFetchAttempts[worktreeID] = spent - 1
            }
            logger.error("loadTabStates failed for \(worktreeID, privacy: .public): \(error, privacy: .public)")
            handleConnectionError(error)
        }
        // NOTE: the in-flight entry is cleared by the scheduler's own `Task`,
        // not here — this method is also called directly (initial load, tests),
        // and clearing from here would drop a marker belonging to a fetch that
        // is still running.
    }

    // MARK: - Active tab persistence

    /// How many times the user has explicitly selected a tab in this worktree.
    /// `loadTabStates` restores the saved selection only if this count has
    /// stayed the same throughout hydration.
    func userTabSelectionCount(worktreeID: UUID) -> Int {
        tabSelectionCounts[worktreeID] ?? 0
    }

    /// Record that the user deliberately selected a tab in this worktree, so a
    /// `loadTabStates` fetch already in flight does not revert it. Call this
    /// from every path that writes `activeTabIndices` on the user's behalf and
    /// does not go through `setActiveTab`; never from programmatic follows
    /// (primary-terminal hand-off, `repointActiveTab`, hydration itself).
    func recordExplicitTabSelection(worktreeID: UUID) {
        tabSelectionCounts[worktreeID, default: 0] += 1
    }

    /// Update the in-memory active tab index for a worktree AND persist the
    /// underlying tab.id to the daemon. Use this anywhere the UI changes the
    /// active selection so the choice survives a restart. Also auto-wakes parked
    /// resumable terminals in the newly-activated tab, so the user sees them
    /// unfrozen when they click over.
    func setActiveTab(worktreeID: UUID, tabIndex: Int) {
        recordExplicitTabSelection(worktreeID: worktreeID)
        activeTabIndices[worktreeID] = tabIndex
        guard let arr = tabs[worktreeID], arr.indices.contains(tabIndex) else { return }
        // Activating a tab clears its unread-completion bold.
        unreadTerminals.subtract(terminalIDs(in: arr[tabIndex]))

        // Auto-wake parked terminals in the activated tab (the spawn-storm fix:
        // one terminal at a time, never a parallel fan-out).
        let toWake = terminalIDsToWakeOnTabActivation(worktreeID: worktreeID, tabIndex: tabIndex)
        Task {
            for terminalID in toWake {
                _ = await wakeTerminal(terminalID: terminalID, worktreeID: worktreeID, userInitiated: false)
            }
        }

        let tabID = arr[tabIndex].id
        Task {
            do {
                try await daemonClient.setActiveTab(worktreeID: worktreeID, tabID: tabID)
            } catch {
                logger.error("setActiveTab persist failed for \(worktreeID, privacy: .public): \(error, privacy: .public)")
                handleConnectionError(error)
            }
        }
    }

    /// Sort `tabs[worktreeID]` against `worktreeTabOrders[worktreeID]`. Unknown
    /// tab IDs (e.g. newly-created since last save) go to the end, preserving
    /// their current relative order.
    ///
    /// `anchor` says which tab the selection must follow. Callers that have just
    /// ADDED or REMOVED tabs pass `.pinned(id)` with the id they captured from
    /// the array BEFORE mutating it — including `.pinned(nil)` when there was no
    /// valid selection to capture. `.derive` reads the live array and is correct
    /// only for a pure reorder; using it after a mutation would read the
    /// already-mutated array, where the stored index has silently re-bound to
    /// whatever slid into that slot.
    func applyStoredOrder(worktreeID: UUID, anchor: ActiveTabAnchor = .derive) {
        let followID: UUID?
        switch anchor {
        case .derive: followID = explicitActiveTabID(worktreeID: worktreeID)
        case .pinned(let id): followID = id
        }
        if let storedOrder = worktreeTabOrders[worktreeID], !storedOrder.isEmpty,
           let arr = tabs[worktreeID] {
            var storedIndex: [UUID: Int] = [:]
            var repairedOrder: [UUID] = []
            repairedOrder.reserveCapacity(storedOrder.count)
            for id in storedOrder where storedIndex[id] == nil {
                storedIndex[id] = repairedOrder.count
                repairedOrder.append(id)
            }
            if repairedOrder != storedOrder {
                let discardedCount = storedOrder.count - repairedOrder.count
                worktreeTabOrders[worktreeID] = repairedOrder
                logger.warning("Repaired duplicate tab order for \(worktreeID, privacy: .public); discarded \(discardedCount, privacy: .public) entries")
            }
            // Stable sort: known first (by stored position), unknown after (in input order).
            // Use enumerated original index as a tiebreaker so unknown tabs keep their input order.
            let withIndex = arr.enumerated().map { (origIdx: $0.offset, tab: $0.element) }
            let sorted = withIndex.sorted { a, b in
                switch (storedIndex[a.tab.id], storedIndex[b.tab.id]) {
                case let (ai?, bi?): return ai < bi
                case (_?, nil):      return true
                case (nil, _?):      return false
                case (nil, nil):     return a.origIdx < b.origIdx
                }
            }
            let reordered = sorted.map(\.tab)
            if arr != reordered {
                tabs[worktreeID] = reordered
            }
        }
        // Keep the active index pointing at the same tab.id — outside the sort
        // branch, because a caller that just mutated the array still needs the
        // re-point when nothing is persisted yet (the daemon writes tab order
        // after it inserts the terminal rows).
        repointActiveTab(worktreeID: worktreeID, to: followID)
    }

    // MARK: - Rename

    /// Rename a tab. Empty / whitespace-only string clears the override
    /// (tab reverts to auto-derived label). Same-as-displayed is a no-op.
    ///
    /// Synchronous so the in-memory label mutation and SwiftUI's exit-from-edit-mode
    /// re-render batch into a single frame — otherwise the tab briefly flashes the
    /// pre-rename label before the update lands. Persistence is fire-and-forget.
    func renameTab(tabID: UUID, worktreeID: UUID, newLabel: String) {
        let trimmed = newLabel.trimmingCharacters(in: .whitespaces)
        guard var arr = tabs[worktreeID],
              let idx = arr.firstIndex(where: { $0.id == tabID }) else { return }
        let newValue: String? = trimmed.isEmpty ? nil : trimmed
        // No-op if value is identical to what's stored.
        if arr[idx].label == newValue {
            return
        }
        arr[idx].label = newValue
        tabs[worktreeID] = arr
        persistTabLabel(newValue, tabID: tabID, worktreeID: worktreeID)
    }

    /// Persists a tab's label override (`tab.setLabel`; nil clears it),
    /// fire-and-forget, in the order the writes for that tab were asked for.
    ///
    /// Every RPC goes out on its own connection, so two writes for one tab
    /// sent back to back can reach the daemon in either order: a rename made
    /// just after a returning tab's label was saved could land first and be
    /// overwritten by the save. So each write waits for the one asked for
    /// before it for the same tab (`tabLabelWriteTails`), and the daemon
    /// keeps the label asked for last. A failed write is logged and does not
    /// stop the ones behind it.
    func persistTabLabel(_ label: String?, tabID: UUID, worktreeID: UUID) {
        let previous = tabLabelWriteTails[tabID]?.write
        let token = UUID()
        let write = Task {
            if let previous { await previous.value }
            do {
                try await tabLabelSetter(tabID, worktreeID, label)
            } catch {
                logger.error("tab label persist failed for \(tabID, privacy: .public): \(error, privacy: .public)")
                handleConnectionError(error)
            }
            if tabLabelWriteTails[tabID]?.token == token {
                tabLabelWriteTails.removeValue(forKey: tabID)
            }
        }
        tabLabelWriteTails[tabID] = (token: token, write: write)
    }

    /// Commit a note's rename field in the side region's strip: the note's
    /// title, when the trimmed text is not blank and differs from the note's
    /// title (`TabRename.noteTitle`), through `renameNote`. Anything else
    /// writes nothing. The tab shows the note's title, so the title is all
    /// there is to set.
    func commitSideNoteRename(noteID: UUID, worktreeID: UUID, text: String) {
        let currentTitle = notes[worktreeID]?.first(where: { $0.id == noteID })?.title
        guard let title = TabRename.noteTitle(text: text, currentNoteTitle: currentTitle) else { return }
        renameNote(noteID: noteID, worktreeID: worktreeID, title: title)
    }

    /// Ask the tab bar item showing `tabID` to open its rename field
    /// (`pendingTabRenameID`).
    func requestTabRename(tabID: UUID) {
        guard pendingTabRenameID != tabID else { return }
        pendingTabRenameID = tabID
    }

    /// Asked by the tab bar item showing `tabID` as it appears and whenever
    /// `pendingTabRenameID` changes: true when the pending rename is that
    /// tab's, which this takes, clearing the request
    /// (`TabRenamePickUp.decide`).
    func takePendingTabRename(tabID: UUID) -> Bool {
        let pickUp = TabRenamePickUp.decide(tabID: tabID, pendingID: pendingTabRenameID)
        if pendingTabRenameID != pickUp.pendingIDAfter {
            pendingTabRenameID = pickUp.pendingIDAfter
        }
        return pickUp.startsEditing
    }

    // MARK: - Close

    /// What a tab close holds for one of its terminals until the terminal is
    /// settled (`closingTerminals`).
    struct ClosingTerminal: Sendable {
        /// The worktree the terminal is in, which changes when that worktree's
        /// sessions move to a successor during the close (`moveTerminals`).
        var worktreeID: UUID
        /// The closed tab, which `panel.syncTabs` keeps listing while any of
        /// its terminals is held (`closedTabsAwaitingDeletes`).
        let tabID: UUID
        /// The closed tab's label, carried by the terminal the tab was rooted
        /// at, so the tab that terminal comes back as keeps its name.
        let tabLabel: String?
        /// Set when the delete failed without the daemon's answer — a
        /// disconnect, a receive timeout, a response cut off — and when it
        /// was refused for a terminal a list dropped mid-delete and the
        /// terminal list fetched after the refusal failed too. The next
        /// terminal list adopted for the worktree then decides
        /// (`adoptTerminalSnapshot`): a terminal it holds comes back as a
        /// tab, and one it lacks is gone. A list the daemon answered before
        /// the delete reached it can still hold a terminal it went on to
        /// delete; that tab then shows until the removal broadcast or the
        /// next list takes it away.
        var awaitingList = false
    }

    /// Close one tab and clean up resources owned by that tab. This is shared
    /// by the tab bar close button and the Cmd-W menu shortcut. The tab closes
    /// before this returns. Each of its terminals is settled on its own once
    /// its delete answers: one the daemon refuses to delete comes back as a
    /// tab of its own, with an alert (`settleTerminalClose`).
    func closeTab(worktreeID: UUID, index: Int) {
        guard var arr = tabs[worktreeID],
              arr.indices.contains(index) else { return }

        let tab = arr[index]

        // Whether the tab being closed is the one on screen decides what the
        // selection does. Both captures must happen BEFORE the array is
        // mutated. Closing the ACTIVE tab moves the selection to whichever tab
        // takes its slot; closing a BACKGROUND tab must leave the user exactly
        // where they were: a clamp would slide the selection one tab to the
        // right on every background close, onto a tab the resolver then
        // honours as a deliberate choice.
        let closingActiveTab = resolvedActiveTabIndex(worktreeID: worktreeID) == index
        let selectionToPreserve = closingActiveTab ? nil : explicitActiveTabID(worktreeID: worktreeID)

        let layout = layouts[tab.id] ?? .pane(tab.content)
        let terminalIDsInTab = Set(layout.allTerminalIDs())

        if focusedTabCloseContext?.worktreeID == worktreeID,
           focusedTabCloseContext?.tabID == tab.id {
            focusedTabCloseContext = nil
        }

        // The terminals this close deletes keep everything the app holds for
        // them — their unread bold, their composer's unsent message, its focus
        // registrations and spawn bookkeeping — until each delete answers.
        // Once one succeeds, `removeDeletedTerminalFromState` lets all of it
        // go, so none of it outlives the terminal; a terminal the daemon keeps
        // comes back as a tab with all of it (`settleTerminalClose`).
        //
        // Any other terminal the tab names is not deleted: the one a
        // `.liveTranscript` tab — the composer's own home — shows, which is
        // exactly the shape `allTerminalIDs()` does not enumerate.
        let shownTerminalIDs = terminalIDs(in: tab).subtracting(terminalIDsInTab)

        // Read before the layout goes: `panel.syncTabs` lists the tab as it
        // was while any of its terminals is still closing.
        let closedTabPayload = legacyTabPayload(for: tab)
        layouts.removeValue(forKey: tab.id)
        arr.remove(at: index)
        tabs[worktreeID] = arr
        worktreeTabOrders[worktreeID] = arr.map(\.id)

        // A terminal the closed tab only showed keeps its composer's unsent
        // message, focus registrations and spawn bookkeeping while another
        // tab still shows it — its own tab, as a rule, which is where the
        // person goes on with it — and while a tab close holds it, which
        // settles them itself. Otherwise they go with the tab. Safe from
        // eating a send in flight — the send path clears the draft itself on
        // success, and a tab cannot close while its own send is mid-flight
        // without the person closing it deliberately.
        for terminalID in shownTerminalIDs
        where closingTerminals[terminalID] == nil && !isTerminalShownInAnyTab(terminalID) {
            forgetComposerState(for: terminalID)
        }

        if !terminalIDsInTab.isEmpty {
            closedTabsAwaitingDeletes[worktreeID, default: []].append(closedTabPayload)
            var rootTerminalID: UUID?
            if case .terminal(let id) = tab.content { rootTerminalID = id }
            let refusals = TabCloseRefusals()
            // Each task starts only after this method returns, so every
            // terminal of the tab is held before any of them settles.
            for terminalID in terminalIDsInTab {
                closingTerminals[terminalID] = ClosingTerminal(
                    worktreeID: worktreeID, tabID: tab.id,
                    tabLabel: terminalID == rootTerminalID ? tab.label : nil)
                Task {
                    let outcome = await deleteTerminal(terminalID: terminalID, worktreeID: worktreeID)
                    settleTerminalClose(
                        terminalID: terminalID, worktreeID: worktreeID,
                        outcome: outcome, refusals: refusals)
                }
            }
        }
        // After the closed tab is held: the slot histories of a tab whose
        // terminals are still closing stay until the close lets go of it
        // (`prunePaneHistories`).
        prunePaneHistories()

        if closingActiveTab {
            if arr.isEmpty {
                activeTabIndices.removeValue(forKey: worktreeID)
            } else {
                activeTabIndices[worktreeID] = min(index, arr.count - 1)
            }
        } else {
            repointActiveTab(worktreeID: worktreeID, to: selectionToPreserve)
        }

        let snapshot = arr.map(\.id)
        Task {
            do {
                try await daemonClient.setTabOrder(worktreeID: worktreeID, tabIDs: snapshot)
            } catch {
                logger.error("closeTab persist order failed for \(worktreeID, privacy: .public): \(error, privacy: .public)")
                handleConnectionError(error)
            }
        }
    }

    /// Settles one terminal of a tab close once its delete has answered,
    /// whatever the close's other terminals are still waiting on.
    ///
    /// - **Deleted** – `removeDeletedTerminalFromState` has already let go of
    ///   it and everything the app held for it.
    /// - **Refused** – the daemon kept it (`deleteTerminal`). It comes back
    ///   as a tab of its own at the end of the strip, with all the close held
    ///   for it, and only it: a terminal of the same close that is still
    ///   closing, or whose delete got no answer, stays hidden. The order the
    ///   close wrote lacks that tab, which leaves it at the end on the next
    ///   load, and the next close or reorder writes it in. The close's
    ///   refusals share one alert (`showTabCloseRefusal`).
    /// - **Failed** – no answer from the daemon, which says nothing certain
    ///   about the terminal. It shows nothing, and stays hidden until the
    ///   next terminal list adopted for its worktree decides
    ///   (`ClosingTerminal.awaitingList`).
    ///
    /// A terminal list that lands while a delete is in flight can drop the
    /// terminal, since it predates the daemon's answer; the close still
    /// holds it. A refusal has put it back from the list read after the
    /// refusal (`deleteTerminal`), so it comes back like any other. One
    /// still missing — its delete got no answer, or the list after a refusal
    /// could not be read — waits for the next list
    /// (`ClosingTerminal.awaitingList`), and a refusal still shows its alert.
    ///
    /// A refused or failed terminal that has left the app's state meanwhile —
    /// its worktree was archived while the delete was in flight — has no tab
    /// to come back as and shows no alert. The removal already let go of
    /// what the close held for it: every path that takes a terminal out of
    /// `terminals` does (`recordTerminalRemoval`, `letGoOfDroppedTerminal`),
    /// and this settle lets go again in case one ever does not.
    func settleTerminalClose(
        terminalID: UUID, worktreeID: UUID,
        outcome: TerminalDeleteOutcome, refusals: TabCloseRefusals
    ) {
        if case .deleted = outcome { return }
        let worktreeID = currentWorktreeID(ofClosing: terminalID, closedIn: worktreeID)
        guard let worktreeTerminals = terminals[worktreeID],
              worktreeTerminals.contains(where: { $0.id == terminalID }) else {
            if terminals[worktreeID] != nil, closingTerminals[terminalID] != nil {
                closingTerminals[terminalID]?.awaitingList = true
                if case .refused(let message) = outcome {
                    showTabCloseRefusal(message, refusals: refusals)
                }
            } else {
                letGoOfDroppedTerminal(terminalID)
            }
            return
        }
        if case .refused(let message) = outcome {
            bringBackClosedTerminals([terminalID], worktreeID: worktreeID, terminals: worktreeTerminals)
            showTabCloseRefusal(message, refusals: refusals)
        } else {
            closingTerminals[terminalID]?.awaitingList = true
        }
    }

    /// Reconciles a worktree's tabs once the closed terminals named here,
    /// which the daemon kept, stop being held: `reconcileTabs` gives each a
    /// tab of its own at the end of the strip, and each that the closed tab
    /// was rooted at takes that tab's label, persisted under the new tab's
    /// ID — a split's tab had an ID of its own, so the label stored under it
    /// would not reach the new tab after a restart. The label moves rather
    /// than copies: when the closed tab's ID differs from the new one, the
    /// label stored under the old ID is cleared, so no row is left naming a
    /// tab that is gone. Both writes go through `persistTabLabel`, so a
    /// rename of the returning tab made after this lands after the save.
    /// A composer send each one's close held is answered now
    /// (`releaseSessionStartWaitersHeldByClose`). With no terminals named it
    /// is a plain reconcile.
    func bringBackClosedTerminals(
        _ terminalIDs: [UUID], worktreeID: UUID, terminals worktreeTerminals: [TBDShared.Terminal]
    ) {
        var labels: [UUID: (label: String, closedTabID: UUID)] = [:]
        for terminalID in terminalIDs {
            if let closing = closingTerminals[terminalID], let label = closing.tabLabel {
                labels[terminalID] = (label: label, closedTabID: closing.tabID)
            }
            finishClosingTerminal(terminalID)
            releaseSessionStartWaitersHeldByClose(terminalID: terminalID)
        }
        let tabIDsBefore = Set((tabs[worktreeID] ?? []).map(\.id))
        reconcileTabs(worktreeID: worktreeID, terminals: worktreeTerminals)
        guard !labels.isEmpty, var arr = tabs[worktreeID] else { return }
        var relabelled: [(tabID: UUID, label: String)] = []
        var vacated: [UUID] = []
        for index in arr.indices where !tabIDsBefore.contains(arr[index].id) {
            guard case .terminal(let terminalID) = arr[index].content,
                  let moved = labels[terminalID] else { continue }
            if moved.closedTabID != arr[index].id {
                vacated.append(moved.closedTabID)
            }
            guard arr[index].label != moved.label else { continue }
            arr[index].label = moved.label
            relabelled.append((tabID: arr[index].id, label: moved.label))
        }
        if !relabelled.isEmpty {
            tabs[worktreeID] = arr
        }
        for (tabID, label) in relabelled {
            persistTabLabel(label, tabID: tabID, worktreeID: worktreeID)
        }
        for closedTabID in vacated {
            persistTabLabel(nil, tabID: closedTabID, worktreeID: worktreeID)
        }
    }

    /// Lets go of each closed tab's terminal whose delete got no answer, in a
    /// worktree a full worktree list no longer holds. No terminal list for
    /// that worktree is coming to decide it (`ClosingTerminal.awaitingList`),
    /// so the close's hold, the closed tab `panel.syncTabs` keeps listing and
    /// the composer state kept for it would otherwise stay for the app's
    /// life. A terminal whose delete is still in flight is left to its
    /// delete's answer.
    func letGoOfUnansweredCloses(outside listedWorktreeIDs: Set<UUID>) {
        for (terminalID, closing) in closingTerminals
        where closing.awaitingList && !listedWorktreeIDs.contains(closing.worktreeID) {
            letGoOfDroppedTerminal(terminalID)
        }
    }

    /// Whether an open tab, in any worktree, shows the terminal
    /// (`terminalIDs(in:)`).
    func isTerminalShownInAnyTab(_ terminalID: UUID) -> Bool {
        tabs.values.contains { worktreeTabs in
            worktreeTabs.contains { terminalIDs(in: $0).contains(terminalID) }
        }
    }

    /// Ends the close's hold on one terminal (`closingTerminals`). Once no
    /// terminal of the closed tab is held, `panel.syncTabs` stops listing
    /// the tab, so the worktree's next sync omits it — or lists it in its
    /// place, if it came back — and the slot histories it kept go unless an
    /// open tab shows those panes (`prunePaneHistories`).
    func finishClosingTerminal(_ terminalID: UUID) {
        guard let closing = closingTerminals.removeValue(forKey: terminalID),
              !closingTerminals.values.contains(where: { $0.tabID == closing.tabID }),
              var closedTabs = closedTabsAwaitingDeletes[closing.worktreeID] else { return }
        closedTabs.removeAll { $0.tabID == closing.tabID }
        closedTabsAwaitingDeletes[closing.worktreeID] = closedTabs.isEmpty ? nil : closedTabs
        notePanelHeldTabsChanged(worktreeID: closing.worktreeID)
        prunePaneHistories()
    }

    /// The worktree a terminal being closed is in now. The close's hold follows
    /// it to a successor (`moveTerminals`) while its delete is in flight.
    func currentWorktreeID(ofClosing terminalID: UUID, closedIn worktreeID: UUID) -> UUID {
        closingTerminals[terminalID]?.worktreeID ?? worktreeID
    }

    /// Shows a refusal in its close's one alert. A refusal that lands while
    /// that alert is still up joins it, and the alert lists every message;
    /// one that lands after it was dismissed starts a new one.
    func showTabCloseRefusal(_ message: String, refusals: TabCloseRefusals) {
        if alertMessage != refusals.shownAlert {
            refusals.messages.removeAll()
        }
        refusals.messages.append(message)
        let text = refusals.messages.count == 1
            ? "Couldn't close terminal: \(message)"
            : "Couldn't close \(refusals.messages.count) terminals:\n\n"
                + refusals.messages.joined(separator: "\n\n")
        refusals.shownAlert = text
        showAlert(text, isError: true)
    }

    /// `closeTab(worktreeID:index:)` for the tab with this ID.
    func closeTab(worktreeID: UUID, tabID: UUID) {
        guard let arr = tabs[worktreeID],
              let index = arr.firstIndex(where: { $0.id == tabID }) else {
            if focusedTabCloseContext?.worktreeID == worktreeID,
               focusedTabCloseContext?.tabID == tabID {
                focusedTabCloseContext = nil
            }
            return
        }
        closeTab(worktreeID: worktreeID, index: index)
    }

    var canCloseFocusedTab: Bool {
        guard let context = resolvedFocusedTabCloseContext(),
              let arr = tabs[context.worktreeID] else { return false }
        return arr.contains(where: { $0.id == context.tabID })
    }

    func closeFocusedTab() {
        guard let context = resolvedFocusedTabCloseContext() else { return }
        closeTab(worktreeID: context.worktreeID, tabID: context.tabID)
    }

    // MARK: - Reorder

    /// Move `draggedID` to land next to `targetID`. `edge == .leading` inserts
    /// before the target; `.trailing` inserts after. Dropping a tab on itself
    /// is a no-op. Active selection follows the moved tab.
    func reorderTab(draggedID: UUID, in worktreeID: UUID,
                    relativeTo targetID: UUID, edge: DropEdge) {
        guard draggedID != targetID,
              var arr = tabs[worktreeID],
              let from = arr.firstIndex(where: { $0.id == draggedID }) else { return }
        // Capture which tab.id is currently active so we can re-point activeTabIndices.
        let activeID = explicitActiveTabID(worktreeID: worktreeID)
        let item = arr.remove(at: from)
        // Look up target's index *after* removal (it may have shifted left by 1).
        guard let targetIdx = arr.firstIndex(where: { $0.id == targetID }) else {
            // Target gone (rare race). Restore and bail.
            arr.insert(item, at: from)
            return
        }
        let insertAt = (edge == .trailing) ? targetIdx + 1 : targetIdx
        arr.insert(item, at: insertAt)
        tabs[worktreeID] = arr
        worktreeTabOrders[worktreeID] = arr.map(\.id)
        repointActiveTab(worktreeID: worktreeID, to: activeID)
        let snapshot = arr.map(\.id)
        Task {
            do {
                try await daemonClient.setTabOrder(worktreeID: worktreeID, tabIDs: snapshot)
            } catch {
                logger.error("reorderTab persist failed for \(worktreeID, privacy: .public): \(error, privacy: .public)")
                handleConnectionError(error)
            }
        }
    }

    // MARK: - PR tabs

    /// Where a request to show `url` should land: the index of the worktree's
    /// existing webview tab already on that URL, or nil when none is and a new
    /// tab has to be created.
    ///
    /// Pure and static so the reuse rule — the one thing that makes clicking
    /// the same PR twice idempotent instead of piling up duplicate tabs — can
    /// be asserted without a window or a running app.
    nonisolated static func webviewTabIndex(in tabs: [TBDShared.Tab], showing url: URL) -> Int? {
        tabs.firstIndex {
            if case .webview(_, let tabURL) = $0.content { return tabURL == url }
            return false
        }
    }

    /// Open one bound PR: an in-app webview tab, reusing an existing tab for the
    /// same URL, or the default browser when ⌘ is held.
    ///
    /// The status-bar chips and the sidebar row indicator open the default
    /// browser directly (`NSWorkspace.shared.open`) and are not callers here:
    /// a click on the at-a-glance strip or on a sidebar glyph is a "take me to
    /// GitHub" gesture, not one that parks a PR as a tab in the worktree. That
    /// difference is a product decision, not an oversight.
    ///
    /// `inBrowser` defaults to the ⌘ state *at the call site* (default
    /// arguments are evaluated there), which keeps the modifier check next to
    /// the click that carries it and lets tests drive both arms without
    /// synthesizing an `NSEvent` — or launching a browser.
    func openPR(
        url: URL,
        number: Int,
        worktreeID: UUID,
        inBrowser: Bool = NSEvent.modifierFlags.contains(.command)
    ) {
        if inBrowser {
            NSWorkspace.shared.open(url)
            return
        }
        recordExplicitTabSelection(worktreeID: worktreeID)
        if let existingIndex = Self.webviewTabIndex(in: tabs[worktreeID] ?? [], showing: url) {
            activeTabIndices[worktreeID] = existingIndex
        } else {
            let tab = TBDShared.Tab(
                id: UUID(),
                content: .webview(id: UUID(), url: url),
                // One tab names one request, so it speaks that request's own
                // forge, read from the very URL the tab will show: GitLab's
                // `/-/merge_requests/` marks a merge request and every other
                // shape is a pull request. The host would be the wrong
                // coordinate — see `Forge.forURL`.
                label: Forge.forURL(url.absoluteString).refLabel(number: number)
            )
            tabs[worktreeID, default: []].append(tab)
            activeTabIndices[worktreeID] = (tabs[worktreeID]?.count ?? 1) - 1
        }
    }
}
