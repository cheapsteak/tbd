import AppKit
import Combine
import Foundation
import SwiftUI
import TBDShared
import os

private let logger = Logger(subsystem: "com.tbd.app", category: "AppState")
/// Dedicated channel for RPC/poll-cadence observability (storm diagnostics).
/// Silent by default; activate with `log stream --level debug`.
private let perfRPCLogger = Logger(subsystem: "com.tbd.app", category: "perf-rpc")
private let perfRPCSignposter = OSSignposter(subsystem: "com.tbd.app", category: "perf-rpc")
/// The holder claim sweep (`sweepHolderClaims`). Same category as the
/// daemon's take-back lines, so one predicate streams both sides.
private let holderClaimSweepLogger = Logger(subsystem: "com.tbd.app", category: "holder")

/// Transition state for a worktree being revived from the archived view.
/// Holds a snapshot of the `Worktree` so the row can keep rendering even
/// after the daemon removes it from `archivedWorktrees`.
enum ReviveState: Equatable {
    case inFlight(snapshot: Worktree)
    case done(snapshot: Worktree)

    var snapshot: Worktree {
        switch self {
        case .inFlight(let s), .done(let s): return s
        }
    }
}

struct TabCloseContext: Equatable {
    let worktreeID: UUID
    let tabID: UUID
}

/// In-memory limit-hit state for a terminal (app-local, not persisted).
/// Built from a `TerminalLimitHitDelta` and used to render the limit banner
/// in `TerminalPanelView`.
struct TerminalLimitHit: Equatable {
    let profileID: UUID?
    let resetsAt: Date
    let limitType: String
    let suggestedProfileID: UUID?
    let receivedAt: Date
}

/// One remote selection's attach-pane restart generation, plus when the child
/// mounted under it was spawned.
///
/// `startedAt` is nil until the pager's terminal reports the spawn
/// (`AppState.markRemoteAttachStarted`), goes back to nil on every generation
/// bump because the replacement child re-reports for itself, and goes back to
/// nil again the moment that child stops being live — either its exit is
/// recorded (`AppState.markRemoteSessionDetached`), or the pager reports its
/// tab's unmount (`AppState.markRemoteAttachUnmounted`), the teardown that
/// terminates the child with its exit callback suppressed. A spawn time must
/// never outlive the child it dates.
/// `AppState.handleNetworkChange` compares it against the change time to skip
/// children that are already running on the new path.
struct RemoteAttachGeneration: Equatable {
    var generation: Int
    var startedAt: Date?
}

@MainActor
@Observable
final class AppState {
    /// Reference to the global appearance settings, wired by `TBDAppMain`
    /// after both root-owned objects are constructed. Used by
    /// `mainAreaTerminalSize()` to compute initial terminal dimensions
    /// from the user's current font, before any `TBDTerminalView` exists.
    /// Plain (non-weak) optional — `AppState` and `AppearanceSettings` share
    /// the app's lifetime, so this reference cannot outlive its target.
    ///
    /// `@ObservationIgnored`: no view body reads it — the one consumer is
    /// `mainAreaTerminalSize()` — and it is assigned from the root scene's
    /// `onAppear`, where an observed write would land inside a view update.
    @ObservationIgnored var appearance: AppearanceSettings? {
        didSet {
            if let appearance {
                appearance.themeStore = themeStore
                setupAppearanceSubscriptions(appearance)
            }
        }
    }
    /// Subscription to themeStore.$userThemes changes for reconciling the active scheme.
    @ObservationIgnored private var themeStoreSubscription: AnyCancellable?

    var repos: [Repo] = []
    var worktrees: [UUID: [Worktree]] = [:] {
        didSet {
            childrenIndexCache = nil
            allWorktreesCache = nil
            sidebarRemoteSnapshotCache = nil
            sidebarParentRemoteGroupsCache.removeAll()
            sidebarHibernationCache.removeAll()
            sidebarRegistryFilterCache.removeAll()
        }
    }
    /// Repo-less scratch spaces (`Worktree.isScratch`), surfaced separately
    /// in the sidebar's Scratch section rather than under any repo group.
    var scratchWorktrees: [Worktree] = [] {
        // `childrenIndex()` is dict-only because scratch rows cannot be children.
        // The shelf and ownership snapshot also read Scratch parents.
        didSet {
            allWorktreesCache = nil
            sidebarRemoteSnapshotCache = nil
            sidebarParentRemoteGroupsCache.removeAll()
            sidebarHibernationCache.removeAll()
        }
    }

    // MARK: - Derived worktree caches
    //
    // Both are `@ObservationIgnored`: their getters fill them lazily, and an
    // observed write from inside a SwiftUI `body` evaluation would fault with
    // "Modifying state during view update" — and, because the getters are
    // themselves called from `body`, would also close a self-invalidation
    // loop. `AppState` is `@MainActor`, so plain storage is race-free here.
    //
    // Invalidation is the two `didSet`s above. Every mutation site in the app
    // goes through these stored properties — including in-place element writes
    // like `worktrees[key]?[idx].pinSortOrder = order`, which are a
    // get-modify-set on the stored property and therefore fire `didSet` too —
    // so there is no bypassing path.
    //
    // THE WARM-CACHE DEPENDENCY TRAP. Untracked storage means a cache hit
    // reads nothing observable, and under Observation SwiftUI rebuilds a
    // view's dependency set from what each `body` evaluation actually read.
    // A body served entirely from a warm cache would therefore *drop* its
    // dependency on `worktrees`, and the next write to it would not
    // invalidate that view — the sidebar going stale until some other
    // property it reads happens to change. Both getters below defeat this by
    // touching their tracked source unconditionally, before consulting the
    // cache, so every evaluation re-registers the dependency whether it hits
    // or misses. The touch costs a retain, not a copy.
    //
    // `AppStateWarmCacheDependencySourceTests` pins this: it warms the cache
    // through a re-evaluation it proves happened, then asserts a `worktrees`
    // write still reaches the view. Delete either touch and it fails.

    /// Memoized parent-keyed child index; see `childrenIndex()`.
    @ObservationIgnored private var childrenIndexCache: [UUID: [Worktree]]?
    /// Memoized flattening for `allWorktrees`.
    @ObservationIgnored private var allWorktreesCache: [Worktree]?

    /// Every active/creating worktree bucketed by `parentWorktreeID`, in
    /// sibling order (`Worktree.precedesSibling`). Backs `children(of:)`,
    /// which the sidebar calls once per row while rendering — recomputing the
    /// O(N) flatMap/filter/sort per call made a render pass O(N²) (measured
    /// 79.5 ms at 127 worktrees; the index costs 1.68 ms cold and ~0 warm).
    ///
    /// Deliberately dict-only, never `allWorktrees`: scratch spaces can never
    /// be children (see `children(of:)`).
    func childrenIndex() -> [UUID: [Worktree]] {
        // Re-register the `worktrees` dependency on every call, including
        // cache hits — see "THE WARM-CACHE DEPENDENCY TRAP" above.
        _ = worktrees
        if let cached = childrenIndexCache { return cached }
        let index = SidebarOrder.childrenIndex(worktrees.values.joined())
        childrenIndexCache = index
        return index
    }
    var terminals: [UUID: [Terminal]] = [:] {
        didSet { sidebarHibernationCache.removeAll() }
    }
    /// Per-terminal limit-hit state (app-local, not persisted). Maps terminal
    /// ID to the limit hit information. Cleared when the terminal starts working,
    /// changes profile, is removed, or the user dismisses. Used to render the
    /// limit banner.
    var limitHits: [UUID: TerminalLimitHit] = [:]
    /// Session identity ordering is independent of the published Terminal row
    /// so a pushed SessionStart can fence an older list response even in the
    /// brief interval before its activity delta arrives.
    @ObservationIgnored var terminalSessionOrderObservedAt: [UUID: Date] = [:]
    /// Monotonic app-local generation for provider-replacement observations.
    /// Each terminal records the generation of its latest `terminalReplaced`
    /// adoption so an already-running terminal.list response cannot put the
    /// superseded provider back after the pushed replacement commits.
    @ObservationIgnored var terminalReplacementObservationGeneration: UInt64 = 0
    @ObservationIgnored var terminalReplacementObservedGeneration: [UUID: UInt64] = [:]
    /// Polled note METADATA — never content. `note.list` touches no file (see
    /// `NoteStore`); a pane that needs content reads it off disk with
    /// `noteContent(noteID:worktreeID:)`. A worktree's entry is nil until a
    /// notes poll covers it, then its notes, empty included (`adoptNotes`).
    var notes: [UUID: [NoteSummary]] = [:]
    /// Each note's latest rename still persisting (`renameNote`), which the
    /// next rename of that note waits for, so the daemon commits a note's
    /// titles in the order they were typed. An entry goes once its rename has
    /// persisted and no later one is queued behind it.
    @ObservationIgnored var noteRenameTails: [UUID: NoteRenameTail] = [:]
    /// Note ID → registration token → how to land the save one open editor
    /// of that note still holds on its debounce (`registerNoteSaveFlusher`,
    /// `flushPendingNoteSave`). Each `NotePaneModel` registers a flusher for
    /// the note it loads, holding the model weakly, so the registry never
    /// keeps a model alive. Several editors of one note have one entry each.
    @ObservationIgnored var noteSaveFlushers: [UUID: [UUID: @MainActor () async -> Void]] = [:]
    /// Worktrees whose Notes toggle is creating their first note
    /// (`toggleNotesPanel`). A press while that create is in flight sends
    /// nothing, so a double click makes one note, not two.
    @ObservationIgnored var notesButtonCreatesInFlight: Set<UUID> = []
    /// Whether a selection's bulk archive is running (`archiveInBulk`). Set
    /// for the whole run; another bulk trigger meanwhile, from the row menu
    /// or the archive shortcut, archives nothing and plays `refusalBeep`. No
    /// view reads it.
    @ObservationIgnored var selectionArchiveInFlight = false
    /// The rows a running bulk archive still owns (`archiveInBulk`): all of
    /// its targets at the start, each removed once its own call ends, or once
    /// the run skips it, finds it gone or gives up on it after a lost
    /// connection, and any left removed when the run ends.
    /// `archiveWorktree(id:)` and `archiveScratch(id:)` refuse an ID in it
    /// with `refusalBeep` and send nothing, so no other path archives a row
    /// the run has yet to finish. No view reads it.
    @ObservationIgnored var selectionArchivePendingIDs: Set<UUID> = []
    var focusedTabCloseContext: TabCloseContext?
    /// Unread notification summaries keyed by worktree ID. The cmd-K jump
    /// menu sorts by `mostRecentAt`; the sidebar consumes `.type` for the
    /// severity dot. While TBD is active, worktrees the user is viewing
    /// (`attendedWorktreeIDs`) are excluded from this dictionary because
    /// `refreshNotifications` auto-marks them read on every poll; while TBD is
    /// in the background, a selected or pinned worktree can hold an entry here.
    var unreadByWorktree: [UUID: UnreadSummary] = [:] {
        didSet { sidebarParentRemoteGroupsCache.removeAll() }
    }
    /// Unread notification summaries for remote sessions, keyed by
    /// `RemoteSessionSelection` (provider + provider-minted session id —
    /// remote sessions have no UUID). Mirrors `unreadByWorktree`: written by
    /// `handleRemoteSessionAttentionDelta` when an attention delta arrives,
    /// cleared by `selectRemoteSession`. App-local and in-memory only, same
    /// as `unreadByWorktree` — not persisted across restarts.
    var unreadByRemoteSession: [RemoteSessionSelection: UnreadSummary] = [:] {
        didSet { sidebarParentRemoteGroupsCache.removeAll() }
    }
    /// Terminal IDs that fired a `.responseComplete` notification while their
    /// tab was NOT the active tab of a focused worktree. Drives the bold tab
    /// label in `TabBar`, mirroring the worktree-row bold. App-local and
    /// in-memory only — cleared when the user activates the tab (or focuses the
    /// worktree on that tab); intentionally not persisted across app restarts.
    var unreadTerminals: Set<UUID> = []
    var selectedWorktreeIDs: Set<UUID> = [] {
        didSet {
            if selectedWorktreeIDs != oldValue { invalidateSidebarRegistryFilterForSelection() }
            // A repo ID in the set (not a worktree) is a repo selection:
            // remove it from the worktree set.
            let repoIDs = Set(repos.map(\.id))
            let selectedRepoIDs = selectedWorktreeIDs.intersection(repoIDs)
            if !selectedRepoIDs.isEmpty {
                selectedWorktreeIDs.subtract(selectedRepoIDs)
                // selectRepo() already handles this; avoid overriding it
                return
            }

            // The sidebar's selection bridge (`SidebarSelectionBridge`)
            // writes a selected remote session row's ID into this same Set,
            // whether the row was reached by click or by keyboard. A remote
            // selection never rests here: every other consumer of
            // `selectedWorktreeIDs` assumes every member is a real
            // `Worktree.id` (keyboard shortcuts, the jump menu, navigation
            // history, persisted restore, `newTerminalTab()` reading `.first`
            // unguarded, the detail pane's empty-state check), so the remote
            // ID(s) are stripped here before any of that runs. A PURE remote
            // selection (the remote ID(s) were the entire selection) then
            // routes the stripped ID through `selectRemoteSession`, so
            // `selectedRemoteSession` stays the single source of truth; the
            // outline reads it back to keep that row selected.
            //
            // A MIXED selection (real worktree ids survive after stripping
            // the remote ID(s) — e.g. shift+↓ extending from a local
            // worktree row onto a remote row, or a shift-range crossing a
            // repo section's appended remote rows) must NOT route through
            // `selectRemoteSession`: that call unconditionally sets
            // `selectedWorktreeIDs = []`, which would silently wipe every
            // local id this same gesture just selected. The `subtract` call
            // below is itself an assignment to `selectedWorktreeIDs`, so it
            // re-invokes this same `didSet` (nested, synchronously, before
            // `subtract` returns) with the remote ID(s) already gone — that
            // nested invocation runs the ordinary worktree-selection
            // bookkeeping below for whatever local ids survived (or, if
            // none survived, is a no-op, since the bottom bookkeeping is
            // itself gated on `!selectedWorktreeIDs.isEmpty`). This
            // invocation must therefore `return` unconditionally right
            // after, exactly like the repo branch above — falling through
            // here as well would re-run that bookkeeping a SECOND time
            // (double `recordNavigation`/`recentWorktreeIDs` entries).
            let remoteIDs = Set(remoteSessions.map(\.id))
            let selectedRemoteIDs = selectedWorktreeIDs.intersection(remoteIDs)
            if !selectedRemoteIDs.isEmpty {
                selectedWorktreeIDs.subtract(selectedRemoteIDs)
                // Only a PURE remote selection (nothing local survived the
                // subtract) routes through `selectRemoteSession` — a mixed
                // selection already got its local-id bookkeeping from the
                // nested `didSet` triggered by the subtract above.
                if selectedWorktreeIDs.isEmpty,
                   let remoteID = selectedRemoteIDs.first,
                   let session = remoteSessions.first(where: { $0.id == remoteID }) {
                    selectRemoteSession(provider: session.provider, sessionID: session.payload.id)
                }
                return
            }

            // Rebuild the order in a local, then assign to `selectionOrder`
            // EXACTLY ONCE. `selectionOrder`'s own `didSet` runs a full
            // JSONEncoder + UserDefaults write, so mutating it in place — one
            // `removeAll` plus one `append` per newly-selected id — cost N+1
            // encodes and writes for a single selection change. The `Set`
            // membership test also replaces an O(n) `Array.contains` inside
            // the loop.
            //
            // Order semantics are unchanged: surviving ids keep their existing
            // relative order and newly-selected ids are appended after them.
            // The append loop still iterates `selectedWorktreeIDs`, a `Set`,
            // so the relative order of several ids added by one gesture stays
            // as nondeterministic as it always was — deliberately not
            // stabilized here.
            var newOrder = selectionOrder
            // Remove deselected items from order
            newOrder.removeAll { !selectedWorktreeIDs.contains($0) }
            // Append newly selected items (maintains insertion order for cmd+click)
            let alreadyOrdered = Set(newOrder)
            for id in selectedWorktreeIDs where !alreadyOrdered.contains(id) {
                newOrder.append(id)
            }
            // Skip the write entirely when nothing moved.
            if newOrder != selectionOrder { selectionOrder = newOrder }
            // Another worktree on screen: load its Changes list now if the
            // cache's is missing or old, so its Changes toggle is current.
            changesListPoller.worktreesOnScreenChanged()
            // When a single worktree becomes the focused selection, the user is
            // now viewing its active tab — clear that tab's unread-completion
            // bold. Single-select only: tab bars only render in single-select.
            if selectedWorktreeIDs.count == 1, let only = selectedWorktreeIDs.first {
                clearUnreadForActiveTab(worktreeID: only)
            }

            // Clear repo selection when a worktree is selected
            if !selectedWorktreeIDs.isEmpty {
                // Re-selecting a row must reveal a manually collapsed group.
                // Count only the final worktree selection, after tag routing.
                sidebarSelectionGeneration &+= 1
                if let leaving = selectedRepoID { clearRevivingArchived(repoID: leaving) }
                selectedRepoID = nil
                selectedScratchSection = false
                selectedRemoteProvider = nil
                // Was a bare `selectedRemoteSession = nil`, which is still
                // what happens for a local row or a multi-selection. A single
                // ADOPTED REMOTE LANE is the exception: that row IS its
                // provider session, so it points the remote surface at itself
                // instead of clearing it — otherwise selecting the only row
                // that leads to a remote session lands on an empty worktree
                // pane. See `syncRemoteSurfaceToWorktreeSelection`.
                syncRemoteSurfaceToWorktreeSelection()
                recordNavigation(.worktrees(selectionOrder), selectionChanged: selectedWorktreeIDs != oldValue)
                // Feed the jump menu's Recent section. Insertion-order LRU,
                // most-recent-first; capped at 32 to bound memory. Only the
                // most-recently-added worktree ID is recorded per selection
                // event — multi-select doesn't make sense for "the worktree
                // I just looked at". Intentionally not gated on
                // `isNavigating`: cmd+[ / cmd+] are real visits and should
                // reorder the jump menu Recents (Slack-style).
                if let id = selectionOrder.last {
                    recentWorktreeIDs.removeAll { $0 == id }
                    recentWorktreeIDs.insert(id, at: 0)
                    if recentWorktreeIDs.count > Self.recentWorktreeCap {
                        recentWorktreeIDs.removeLast(recentWorktreeIDs.count - Self.recentWorktreeCap)
                    }
                }
            }
        }
    }
    /// Tracks the order of selected worktrees for split view rendering (cmd+click order).
    /// Persists to UserDefaults on every change (gated on `isInitialStateLoaded`) so the
    /// final, correctly-ordered value is always what gets saved — regardless of whether
    /// the change came from a user selection, back/forward navigation, or startup restore.
    var selectionOrder: [UUID] = [] {
        didSet { persistSelectionOrder() }
    }
    /// A one-shot request to reveal a specific section of a repo's detail pane.
    /// Set by `revealPreSessionHookEditor`, cleared by `RepoDetailView` once
    /// applied so navigating back does not replay it.
    enum RepoDetailReveal: Equatable {
        case preSessionHook(repoID: UUID)
    }

    var repoDetailReveal: RepoDetailReveal?

    /// Selected repo ID — set when a repo header is clicked, shows archived worktrees in content pane.
    var selectedRepoID: UUID? = nil {
        didSet {
            if let old = oldValue, old != selectedRepoID {
                clearRevivingArchived(repoID: old)
            }
            guard selectedRepoID != oldValue, let id = selectedRepoID else { return }
            recordNavigation(.repo(id))
        }
    }
    /// When set, the next `RepoDetailView` to appear selects this tab instead
    /// of its default (`.archived`). Consumed (cleared) by the view on apply.
    /// Drives the toolbar repo-name dropdown → repo detail tab navigation.
    var pendingRepoDetailTab: RepoDetailTab?
    /// Selected — set when the "Scratch" sidebar section header is clicked,
    /// shows `ScratchDetailView` (Archived/Instructions/Settings tabs) in the
    /// content pane. Parallel to `selectedRepoID` but with no `NavigationEntry`
    /// integration for v1 (documented scope cut — see `selectScratchSection()`).
    var selectedScratchSection: Bool = false
    /// Selected provider header, showing its read-only Provider Desk. This is
    /// mutually exclusive with worktree, repo, scratch, and remote-session
    /// selection, but intentionally stays out of back/forward history for the
    /// first desk slice.
    var selectedRemoteProvider: String?
    /// Selected — set when a sidebar remote session row is selected, shows
    /// `RemoteSessionDetailView` (Task 10) in the content pane. Parallel to
    /// `selectedScratchSection` but keyed by the provider/session composite id
    /// rather than a UUID (see `RemoteSessionSelection` in
    /// `AppState+Navigation.swift`). UNLIKE `selectedScratchSection`, this one
    /// DOES participate in back/forward history — `selectRemoteSession`
    /// records a `.remoteSession` `NavigationEntry` — since remote sessions
    /// now sit inside a repo's own sidebar section beside local worktrees
    /// (see `selectRemoteSession`'s doc comment).
    var selectedRemoteSession: RemoteSessionSelection? = nil {
        didSet {
            if selectedRemoteSession != oldValue { invalidateSidebarRegistryFilterForSelection() }
            // Adopted lanes already signal through their worktree selection.
            // Clearing a target changes the reveal signature without a nonce.
            if selectedRemoteSession != nil && selectedWorktreeIDs.isEmpty {
                sidebarSelectionGeneration &+= 1
            }
            // Leaving a session ends its transcript hide; reselecting the
            // same session keeps it (`remoteTranscriptHiddenSelection`).
            if let old = oldValue, old != selectedRemoteSession {
                endRemoteTranscriptHide(for: old)
            }
        }
    }

    // MARK: - Navigation history (back/forward)

    /// Back/forward state. Mutated only by the helpers in `AppState+Navigation.swift` —
    /// any change to `navigationIndex` or `navigationEntries` must be followed by
    /// `navigationHistoryDidChange()`, which refreshes the published toolbar flags
    /// and saves the history to UserDefaults (`navigationHistoryKey`).

    /// Published flags driving the toolbar back/forward buttons.
    private(set) var canGoBack: Bool = false
    private(set) var canGoForward: Bool = false
    /// Recorded navigation entries (most recent at the end).
    @ObservationIgnored var navigationEntries: [NavigationEntry] = []
    /// Index into `navigationEntries` of the currently-displayed view state, or -1 if none.
    @ObservationIgnored var navigationIndex: Int = -1
    /// True while applying a back/forward entry, to suppress recording the resulting selection change.
    @ObservationIgnored var isNavigating: Bool = false

    /// Refresh the tracked `canGoBack` / `canGoForward` flags from the index.
    /// Usability-aware: a flag is only true when an actually-usable entry exists
    /// in that direction, so the toolbar buttons don't render enabled when
    /// back/forward would skip-walk past every remaining entry and no-op.
    /// Lives in the same file as those properties so the `private(set)`
    /// setters are reachable.
    func updateNavigationFlags() {
        let back = usableEntryIndex(from: navigationIndex - 1, step: -1) != nil
        let forward = navigationIndex >= 0
            && usableEntryIndex(from: navigationIndex + 1, step: 1) != nil
        if back != canGoBack { canGoBack = back }
        if forward != canGoForward { canGoForward = forward }
    }
    /// Archived worktrees keyed by repo ID, fetched on demand.
    var archivedWorktrees: [UUID: [Worktree]] = [:]

    /// Archived scratch spaces (repo-less), fetched on demand by
    /// `ScratchArchivedView`. Unlike `archivedWorktrees`, this is a flat list —
    /// scratch archive volume is expected to be low, so no pagination for v1.
    var archivedScratchWorktrees: [Worktree] = []

    /// Whether there are more archived worktrees to load beyond what's in `archivedWorktrees`.
    var archivedWorktreesHasMore: [UUID: Bool] = [:]
    /// Guards against concurrent loadMoreArchivedWorktrees calls (double-tap, race with refresh).
    var isLoadingMoreArchived: [UUID: Bool] = [:]

    // MARK: Archived-worktree search
    //
    // The archived list is paginated (50/page), so a purely client-side filter
    // would silently miss older, unloaded archives — and fetching every
    // remaining page is unaffordable (`handleWorktreeList` enriches each
    // archived row with a `~/.claude/projects` scan; full enrichment measured
    // ~19 s). So search is a daemon-side SQL filter with its OWN paginated
    // result set, held separately from the unsearched `archivedWorktrees`
    // pages so clearing the query restores them without a refetch.

    /// The query whose search RPC is currently IN FLIGHT for a repo, stamped
    /// before the await so a superseded response can be dropped.
    ///
    /// This is deliberately NOT the query the stored rows answer — that lives
    /// inside `ArchivedSearchResults`. Deciding what to *display* from this
    /// value would render the previous query's rows as if they were the answer
    /// for the new one during the whole in-flight window.
    var archivedSearchQuery: [UUID: String] = [:]
    /// Daemon-side search results (page-accumulated) and the query they answer,
    /// keyed by repo ID. Absent until some response has landed.
    var archivedSearchResults: [UUID: ArchivedSearchResults] = [:]
    /// Repos whose most recent archived-search RPC failed. Set only for the
    /// query that was in flight, cleared when the next search starts or the
    /// search is cleared. The rail reads it so a failed search degrades to a
    /// *labelled* client-side view rather than silently claiming the loaded
    /// rows are the whole answer.
    var archivedSearchFailed: [UUID: Bool] = [:]
    /// Guards against concurrent `loadMoreArchivedSearchResults` calls.
    var isLoadingMoreArchivedSearch: [UUID: Bool] = [:]

    /// Orphan-GC reap records (History → Reclaimed), keyed by repo ID and
    /// fetched on demand alongside `archivedWorktrees`.
    var reapRecords: [UUID: [ReapRecord]] = [:]

    /// Every registered remote-agent provider's negotiated contract + health,
    /// fetched by `refreshRemote()`. See `AppState+Remote.swift`.
    var remoteProviders: [RemoteProviderStatus] = [] {
        didSet {
            sidebarRemoteSnapshotCache = nil
            sidebarParentRemoteGroupsCache.removeAll()
        }
    }
    /// Whether `remoteProviders` holds a roster the daemon actually reported
    /// (set by a successful `refreshRemote()`, cleared when remote backends are
    /// unavailable), so an empty list at launch is not read as "no providers".
    var remoteProvidersLoaded = false
    /// Whether a `refreshRemote()` has had the daemon's answer since launch:
    /// the roster and mirror arrived, or the daemon said the feature is off,
    /// which also answers (there are no sessions). A failed refresh leaves it
    /// as it was, and nothing clears it. Unlike `remoteProvidersLoaded`, the
    /// feature being off counts. `navigateToRemoteSession` holds a banner
    /// click until it is set (`pendingRemoteSessionLink`).
    @ObservationIgnored var remoteMirrorLoaded = false
    /// The daemon's remote-session mirror across all providers, fetched by
    /// `refreshRemote()`. See `AppState+Remote.swift`.
    var remoteSessions: [RemoteSessionInfo] = [] {
        didSet {
            sidebarRemoteSnapshotCache = nil
            sidebarParentRemoteGroupsCache.removeAll()
            // A sighting that moves only `lastSeen`, `gone` or row state keeps
            // the match memo: its indices still name the same sessions.
            if !remoteSessions.elementsEqual(oldValue, by: SidebarSessionPlacement.sameMatchInputs) {
                sidebarMatchedSessionsCache.removeAll()
                // The registry filter reads only match inputs: membership, provider, id.
                sidebarRegistryFilterCache.removeAll()
            }
        }
    }
    /// Every retain/import receipt the daemon holds, fetched by
    /// `refreshRemote()`.
    ///
    /// Read by the archived list, where a lane whose remote session was
    /// destroyed is revived by reseeding from its receipt rather than by
    /// unarchiving a session that no longer exists — so the Revive button has
    /// to know whether the transcript behind it is still good. Small by
    /// construction: one row per key a human deliberately created.
    var retainedTranscripts: [RetainedTranscript] = []
    /// TBD-owned display-name overrides for remote sessions, keyed by
    /// `AppState.remoteSessionKey(provider:sessionID:)`. Mirrors the
    /// worktree pattern (`Worktree.displayName` living in TBD's own DB
    /// rather than being derived from git) — except a remote session has no
    /// TBD-owned DB row of its own (the daemon's `remote_session` table is
    /// explicitly a drift-tracking mirror of provider-owned state, never
    /// authoritative — see `docs/remote-provider-contract.md` § Identity &
    /// drift), so this lives client-side in UserDefaults instead of a new
    /// daemon column. Emoji has no separate field, same as `Worktree` — the
    /// user types `:emoji:` inline via `RenameableLabel` and it ends up as
    /// plain leading characters in the stored string. This map is the
    /// source of truth even for a provider that declares the `rename`
    /// capability (contract v1 amendment): `renameRemoteSession(provider:
    /// sessionID:displayName:)` writes here first, then fires the provider
    /// push (`pushRemoteRenameIfSupported`) fire-and-forget, so a rename is
    /// never gated on — or rolled back by — whether that push lands.
    var remoteSessionDisplayNames: [String: String] = [:] {
        didSet { persistRemoteSessionDisplayNames() }
    }

    /// Set briefly when a deep link lands on an archived worktree. The
    /// ArchivedWorktreesView observes this and scrolls/flashes the matching
    /// row, then clears the value after the flash animation completes.
    var highlightedArchivedWorktreeID: UUID?

    // MARK: - Toast (deep-link feedback)

    /// The single visible in-app toast; nil when hidden. See AppState+Toast.swift.
    var activeToast: Toast?
    /// One auto-dismiss tick. Tests shrink this to milliseconds.
    @ObservationIgnored var toastTickDuration: Duration = .seconds(1)
    /// In-flight auto-dismiss task for `activeToast`.
    @ObservationIgnored var toastDismissTask: Task<Void, Never>?

    /// Request-generation token for archived deep-link lookups. Stamped fresh
    /// for every lookup (by `navigateToWorktree`, or by
    /// `navigateToArchivedWorktree(_:requestID:)` when called without one); a
    /// lookup that resolves after a newer deep link superseded it is dropped.
    /// Guards out-of-order RPC resolution (deep link A then B, A resolves
    /// late). Any other navigation the user makes supersedes a lookup by
    /// clearing it (`userDidNavigate`, through `supersedeArchivedLookup`).
    @ObservationIgnored var deepLinkRequestID: UUID?

    /// The task running the archived lookup `navigateToWorktree` started
    /// last. Nothing in the app reads it; a test awaits it to know that
    /// lookup has resolved, since a superseded resolution changes nothing a
    /// test could wait on instead.
    @ObservationIgnored var archivedLookupTask: Task<Void, Never>?

    /// Set briefly when external navigation (notification click, deep link,
    /// jump menu) lands on an active worktree. `SidebarView` observes this
    /// to scroll the worktree row into view, then clears the value.
    var pendingScrollToWorktreeID: UUID?

    /// Set by `requestCloneRepository()` until the native sidebar takes it:
    /// its outline reads and clears it at the top of a rebuild, then asks its
    /// sheet presenter for `CloneRepositorySheet`, so every caller shows the
    /// sheet through that one presenter.
    var cloneRepositoryRequested = false

    /// Expanded workflow-group disclosures. Polling preserves the user's
    /// choices, and every change is written to `sidebarExpandedGroupsKey` so
    /// a restart reopens the same groups; `init` restores it.
    var expandedSidebarGroups: Set<SidebarGroupID> = [] {
        didSet {
            guard expandedSidebarGroups != oldValue else { return }
            persistExpandedSidebarGroups()
        }
    }
    /// Repos whose sidebar section hides registry-provider remote sessions
    /// (everything but cloud). Observed: the outline rebuilds on it. A mirror
    /// of the repos whose `Repo.registryRemoteHidden` is `true`, set from the
    /// repo list after each fetch and by a toggle at once; the daemon's repo
    /// row holds the setting. Until the one-time copy of the old
    /// `UserDefaults` set settles, a repo that set lists with no value of its
    /// own is in it too. See `AppState+SidebarRegistryFilter.swift` and
    /// docs/specs/2026-11-22-phone-remote-session-filter-design.md.
    var sidebarRegistryRemoteHiddenRepoIDs: Set<UUID> = [] {
        didSet {
            guard sidebarRegistryRemoteHiddenRepoIDs != oldValue else { return }
            sidebarRegistryFilterCache.removeAll()
            sidebarParentRemoteGroupsCache.removeAll()
        }
    }
    /// This app's `repo.setRegistryRemoteHidden` calls not yet retired, the
    /// latest per repo. `refreshRepos()` lays them over each fetched list, so
    /// a fetch that read the daemon before a toggle committed cannot flip
    /// the button back. See `AppState+SidebarRegistryFilter.swift`.
    @ObservationIgnored var pendingRegistryFilterToggles: [UUID: PendingRegistryFilterToggle] = [:]
    /// Tells a toggle from a later one of the same repo.
    @ObservationIgnored var nextRegistryFilterToggleToken: UInt64 = 0
    /// The number the next `refreshRepos()` fetch gets when it is sent.
    @ObservationIgnored var nextRepoFetchNumber: UInt64 = 0
    /// The number of the newest `refreshRepos()` fetch whose result was
    /// applied. A result numbered below it is dropped: the newer list read
    /// the daemon later and already stands.
    @ObservationIgnored var lastAppliedRepoFetchNumber: UInt64?
    /// Where the one-time copy of the old `UserDefaults` set stands.
    @ObservationIgnored var registryFilterLegacyCopy: RegistryFilterLegacyCopy = .pending
    /// The task running the one-time copy, started by `refreshRepos()` and
    /// kept so a test can await it.
    @ObservationIgnored var registryFilterLegacyCopyTask: Task<Void, Never>?
    /// The one-time copy's `repo.setRegistryRemoteHidden` call in flight, by
    /// repo. A toggle of that repo sends after it returns, as it does after
    /// an earlier toggle.
    @ObservationIgnored var registryFilterCopySends: [UUID: Task<(any Error)?, Never>] = [:]
    /// The repos the old `UserDefaults` key lists, read on first use. Until
    /// the one-time copy has settled, a listed repo with no value of its own
    /// shows the filter on; then it is emptied.
    @ObservationIgnored lazy var registryFilterLegacySeed: Set<UUID> =
        AppState.restoredSidebarRegistryRemoteHiddenRepoIDs(defaults: userDefaults)
    /// The number the next repo fetch would get when the one-time copy
    /// succeeded. Once a fetch numbered at or above it is applied, the
    /// daemon's values cover every copied repo and the seed is emptied.
    @ObservationIgnored var registryFilterLegacySeedFence: UInt64?
    /// How many times `startSubscription()` has run. A failed one-time copy
    /// runs again only once this has moved on, so a daemon that refuses the
    /// call is asked once per subscription rather than on every refresh.
    @ObservationIgnored var stateSubscriptionStarts: UInt64 = 0
    /// An explicit re-selection must reveal a manually collapsed group too.
    var sidebarSelectionGeneration: UInt64 = 0
    @ObservationIgnored var sidebarRemoteSnapshotCache: SidebarRemoteGroups.Snapshot?
    /// Per-repo memo of the filtered, sorted indices into `remoteSessions`;
    /// see `sidebarMatchedRemoteSessions(repoID:)` in `AppState+SidebarGroups.swift`.
    @ObservationIgnored var sidebarMatchedSessionsCache: [UUID: SidebarMatchedSessionsMemo] = [:]
    /// Test seam: counts every recompute of a repo's matched-session sort, so a
    /// test can assert that a sighting which changes no match input re-sorts nothing.
    @ObservationIgnored var sidebarMatchedSessionsSortCount = 0
    /// Parent partitions share the snapshot and survive unrelated row renders.
    @ObservationIgnored var sidebarParentRemoteGroupsCache: [UUID: SidebarRemoteGroups] = [:]
    /// Per-repo registry filter, filled by `sidebarRegistryRemoteFilter(repoID:)`
    /// and cleared when `worktrees`, the match inputs of `remoteSessions` or
    /// the saved set change. A selection change clears only the filtered
    /// repos' entries.
    @ObservationIgnored var sidebarRegistryFilterCache: [UUID: SidebarRegistryRemoteFilter] = [:]
    @ObservationIgnored var sidebarHibernationCache: [SidebarGroupID.Owner: SidebarHibernationPartition] = [:]

    /// Test seam: when set, replaces the daemon roundtrip for archived
    /// lookups in `navigateToArchivedWorktree(_:)`. Production code leaves
    /// this nil; tests assign a closure returning a deterministic worktree
    /// list — or one that throws, to exercise the RPC-failure toast branch.
    @ObservationIgnored var archivedLookupOverride: ((UUID) async throws -> [Worktree])?

    /// Test seam: when set, replaces the daemon rename RPC in
    /// `renameWorktree(id:displayName:)`. Production code leaves this nil;
    /// tests assign a closure to observe the RPC path (or throw from it to
    /// exercise the rollback branch) without a live daemon.
    @ObservationIgnored var renameRPCOverride: (@MainActor (UUID, String) async throws -> Void)?

    /// True once `connectAndLoadInitialState()` has finished, connected or
    /// not; a connected launch has run its initial `refreshAll()` by then.
    /// Used by `navigateToWorktree(_:)` to detect cold-start clicks that
    /// arrive before the daemon RPC has returned.
    var isInitialStateLoaded: Bool = false

    /// Whether `refreshRepos()` has succeeded since launch. A launch that
    /// could not connect sets `isInitialStateLoaded` without loading any list,
    /// so a remote banner click checks this, with `worktreesLoaded`, before
    /// it is answered (`remoteSessionLinkCanBeAnswered`).
    @ObservationIgnored var reposLoaded = false

    /// Whether an unscoped `refreshWorktrees()` has fetched the worktree list
    /// since launch. See `reposLoaded`.
    @ObservationIgnored var worktreesLoaded = false

    /// Buffers a deep-link target UUID when `.onOpenURL` fires before the
    /// initial state load completes. Drained at the end of
    /// `connectAndLoadInitialState()`. Internal-only — never written from
    /// outside the AppState extension that consumes it.
    @ObservationIgnored var pendingDeepLinkID: UUID?

    /// Companion to `pendingDeepLinkID`: buffers the originating terminal so
    /// cold-start clicks land on the right tab after the drain. Drained
    /// alongside `pendingDeepLinkID` at the end of
    /// `connectAndLoadInitialState()`. Internal-only — never written from
    /// outside the AppState extension that consumes it.
    @ObservationIgnored var pendingDeepLinkTerminalID: UUID?

    /// Buffers a remote session's banner click until it can be answered: until
    /// the initial state load has finished and the repos, the worktrees and,
    /// unless the session has an active lane, the remote mirror have each
    /// loaded (`remoteSessionLinkCanBeAnswered`). Checked any earlier, against
    /// lists not yet loaded, it would answer "not found" for a session that
    /// may exist, or miss the lane that stands for it.
    ///
    /// A failed load keeps it. A launch that cannot connect, or whose list or
    /// remote load fails, leaves the click held, and the load that completes
    /// the set replays it (`drainPendingRemoteSessionLink`), whether a later
    /// `connectAndLoadInitialState()` run or the poll loads it; the poll
    /// retries a failed remote load while a click is held
    /// (`retryRemoteLoadForHeldClick`). While it is held, and once a drain
    /// has selected its session, `restoreSavedSelection` does not restore the
    /// saved selection over it. Holds one click; a later one, of either kind,
    /// replaces it (`navigateToRemoteSession`, `navigateToWorktree`), and any
    /// later navigation the user makes (`userDidNavigate`) or selection change
    /// the app makes (`recordNavigation`, which lists the callers and the
    /// exceptions) drops it, so the load cannot replay it over that change.
    ///
    /// While a click is held, a progress toast says so
    /// (`pendingRemoteSessionLinkToastID`). Every drop goes through
    /// `dropHeldRemoteSessionLink`, which takes that toast down with the
    /// click. A click held longer than `heldRemoteSessionLinkLifetime` is
    /// dropped unanswered by the next poll tick, drain or retry, with an
    /// error toast in place of its progress toast, so a load that succeeds
    /// much later cannot move the selection or bring TBD forward.
    @ObservationIgnored var pendingRemoteSessionLink: RemoteSessionSelection?

    /// When `navigateToRemoteSession` held `pendingRemoteSessionLink`, read
    /// from `now`. Meaningful only while a click is held.
    @ObservationIgnored var pendingRemoteSessionLinkHeldAt: Date?

    /// The ID of the progress toast `navigateToRemoteSession` showed when it
    /// held `pendingRemoteSessionLink`, so dropping the click dismisses that
    /// toast and never one that has replaced it
    /// (`dropHeldRemoteSessionLink`). Meaningful only while a click is held.
    @ObservationIgnored var pendingRemoteSessionLinkToastID: UUID?

    /// Profile IDs with an "Open login session" spawn currently in flight.
    /// Guards rapid repeat clicks: the first click spawns, subsequent clicks
    /// during the RPC are dropped, and once the terminal lands in state the
    /// dedupe path in `openLoginSession` focuses it instead of spawning again.
    @ObservationIgnored var loginSessionSpawnsInFlight: Set<UUID> = []

    /// Terminal IDs with a wake RPC in flight, so a rapid re-focus (or a menu
    /// "Wake" racing the auto-wake-on-focus) doesn't fire a second `terminal.wake`
    /// while the first is still respawning. The daemon singleflights too; this
    /// is the app-side first line so we don't even round-trip twice.
    @ObservationIgnored var wakeInFlight: Set<UUID> = []

    /// The first selected worktree, if any.
    var selectedWorktree: Worktree? {
        guard let id = selectedWorktreeIDs.first else { return nil }
        return findWorktree(id: id)
    }

    /// The current selection, when it has files on this machine. Views that
    /// operate on a directory bind to this instead of `selectedWorktree`, so
    /// they cannot render against a worktree with no local checkout — the
    /// optimistic `.creating` placeholder (`path: ""`) included.
    var selectedLocalWorktree: LocalWorktree? {
        selectedWorktree.flatMap(LocalWorktree.init)
    }

    /// All pinned terminals across all worktrees, sorted by pinnedAt.
    var pinnedTerminals: [Terminal] {
        terminals.values.flatMap { $0 }
            .filter { $0.pinnedAt != nil }
            .sorted { ($0.pinnedAt ?? .distantPast) < ($1.pinnedAt ?? .distantPast) }
    }

    /// Worktree IDs that have at least one terminal currently visible on screen.
    /// Includes selected worktrees (active tab visible) and worktrees with pinned terminals
    /// (always visible in either the active tab or the pinned dock).
    var visibleWorktreeIDs: Set<UUID> {
        var ids = selectedWorktreeIDs
        for terminal in pinnedTerminals {
            ids.insert(terminal.worktreeID)
        }
        return ids
    }

    /// Whether TBD is the frontmost app. Production reads `NSApp.isActive`;
    /// tests inject a value, because under `swift test` `NSApp` is nil (or,
    /// once something has touched `NSApplication.shared`, never active).
    @ObservationIgnored var isAppActive: @MainActor () -> Bool = { NSApp?.isActive ?? false }

    /// The system alert sound a refused command plays, such as ⌘⇧E on a tab
    /// that renders legacy (`toggleChangesPanel`). Injectable so a test can
    /// count beeps without playing any.
    @ObservationIgnored var refusalBeep: @MainActor () -> Void = { NSSound.beep() }

    /// Worktree IDs the user is actually looking at: `visibleWorktreeIDs`
    /// while TBD is active, and none while it is in the background. A selected
    /// or pinned worktree is not being watched while the user is in another
    /// app, so its notifications must still post a banner and stay unread.
    var attendedWorktreeIDs: Set<UUID> {
        isAppActive() ? visibleWorktreeIDs : []
    }

    /// Worktree IDs with at least one terminal currently in the `.working`
    /// activity state (an agent is actively running). These must not have their
    /// view trees torn down by keep-alive eviction — unmounting detaches the
    /// on-screen viewer mid-run, and the next mount pays a fresh attach.
    var workingWorktreeIDs: Set<UUID> {
        var ids = Set<UUID>()
        for (worktreeID, terminalList) in terminals
        where terminalList.contains(where: { $0.activityState == .working }) {
            ids.insert(worktreeID)
        }
        return ids
    }

    /// Worktrees that must never be evicted from the keep-alive mount set:
    /// open (selected) plus actively working. Consumed by `keepAliveWorktreeIDs`.
    ///
    /// Pinned terminals are deliberately NOT force-protected here: `PinnedTerminalDock`
    /// already keeps a pinned terminal's view alive independently. A worktree can
    /// still be protected here for being selected or working even when its
    /// active-tab terminal is pinned — the would-be double-mount of that terminal
    /// (dock cell + kept-alive pager) is prevented structurally by the
    /// `dockedTerminalIDs` dedup in `PanePlaceholder`, so the two viewers never
    /// fight over the session's one holder attach.
    var protectedWorktreeIDs: Set<UUID> {
        selectedWorktreeIDs.union(workingWorktreeIDs)
    }

    /// Terminal IDs rendered in the active-tab layouts of the currently selected
    /// worktree(s) — the terminals showing in the main content area. Single
    /// source of truth shared by the dock filter (`dockedTerminalIDs`) and the
    /// pager dedup. (Moved off `TerminalContainerView` so both consumers agree.)
    var visibleTerminalIDs: Set<UUID> {
        var ids = Set<UUID>()
        for worktreeID in selectedWorktreeIDs {
            guard let tab = resolvedActiveTab(worktreeID: worktreeID) else { continue }
            let layout = layouts[tab.id] ?? .pane(tab.content)
            for id in layout.allTerminalIDs() {
                ids.insert(id)
            }
        }
        return ids
    }

    /// Pinned terminal IDs that are NOT already visible in the main content area
    /// — i.e. exactly the terminals `PinnedTerminalDock` renders. The keep-alive
    /// pager must skip these (see `AppState.shouldSuppressTerminalInLayout` /
    /// `PanePlaceholder`) so a docked terminal is never mounted a second time;
    /// two `TerminalPanelView`s for one terminal would fight over the
    /// session's one holder attach and thrash it.
    var dockedTerminalIDs: Set<UUID> {
        let visible = visibleTerminalIDs
        return Set(pinnedTerminals.map(\.id).filter { !visible.contains($0) })
    }

    /// Whether a terminal rendered in a worktree-layout pane should be
    /// suppressed (replaced by a lightweight placeholder) because it is already
    /// owned by `PinnedTerminalDock`. Pure so the dedup decision is testable
    /// without a view tree. Applies ONLY to the layout/pager path — the dock
    /// cell renders `TerminalPanelView` directly and never routes through here.
    static func shouldSuppressTerminalInLayout(
        terminalID: UUID,
        dockedTerminalIDs: Set<UUID>
    ) -> Bool {
        dockedTerminalIDs.contains(terminalID)
    }

    var dockRatio: CGFloat = 0.3 {
        didSet { userDefaults.set(Double(dockRatio), forKey: Self.dockRatioKey) }
    }
    /// "Use default without asking": when true, the plain "Claude" action
    /// spawns silently on the global default profile instead of opening the
    /// spawn-time account picker. Toggleable from the picker itself and
    /// Settings → Model Profiles. Persisted per-user.
    ///
    /// An unchanged value is not written back: each write is a synchronous
    /// `cfprefsd` round trip, and `init` restores this from the same key, so
    /// constructing an `AppState` over an absent or `false` key writes nothing.
    /// A stored `true` is still written back once per `init`, because the
    /// property starts at `false` and the restore changes it; that is one write
    /// per launch for anyone who turned the setting on.
    ///
    /// The guard compares with `oldValue`, not with the stored value. Reading
    /// the stored value with `bool(forKey:)` searches every defaults domain —
    /// launch arguments, global and registered defaults — so a value from one
    /// of those would make a real choice look already saved and leave it
    /// unwritten. Against `oldValue`, every real change is saved.
    var skipAccountPicker: Bool = false {
        didSet {
            guard skipAccountPicker != oldValue else { return }
            userDefaults.set(skipAccountPicker, forKey: Self.skipAccountPickerKey)
        }
    }
    /// The remote session whose transcript the toolbar toggle has hidden, or
    /// nil when no transcript is hidden. In memory only and never persisted:
    /// the transcript opens by default, every time.
    ///
    /// A hide ends when a person acts: it lasts until the user leaves the
    /// session, reattaches, or asks for a reconnect. A connection the app
    /// restarts on its own keeps it, so the terminal never narrows without a
    /// gesture behind it.
    ///
    /// - **Leaving** – `selectedRemoteSession` moves to any other session, or
    ///   to none. Reselecting the same session keeps the hide.
    /// - **Reattaching** – the Attach or Reattach button
    ///   (`reattachRemoteSession`) or the context menu's Attach
    ///   (`selectRemoteSession(provider:sessionID:reattach:)`).
    /// - **A reconnect the user asks for** – the toolbar's or the context
    ///   menu's Reconnect, or the CLI's `remote.reconnect`
    ///   (`reconnectRemoteSession`).
    ///
    /// Everything else keeps it: an exit, an unmount, and the restart after a
    /// network change or a wake (`restartRemoteAttachChildren(startedBefore:)`).
    /// While the session is not attached its transcript shows regardless of
    /// the hide, because the pane applies a hide only while attached.
    ///
    /// Set only by `toggleRemoteTranscript`. Cleared only by
    /// `endRemoteTranscriptHide(for:)`, which writes only when the value
    /// changes.
    var remoteTranscriptHiddenSelection: RemoteSessionSelection? = nil
    /// Pixel size of the main terminal area (the SingleWorktreeView slot
    /// inside DockSplitView, excluding the pinned dock).
    /// Default matches the typical window: 1200 wide window − sidebar (~280) ≈ 920;
    /// 800 tall window − toolbar (~24) ≈ 776. Conservative fallback for the
    /// first RPC before the GeometryReader publishes a real value.
    var mainAreaSize: CGSize = CGSize(width: 1120, height: 776) {
        didSet {
            guard mainAreaSize != oldValue else { return }
            scheduleMainAreaSizeBroadcast()
        }
    }
    /// Debounce token for broadcasting `mainAreaSize` changes to the daemon.
    /// Cancelled and re-scheduled on every change so we send one RPC per
    /// resize gesture rather than per AppKit layout pass.
    @ObservationIgnored private var mainAreaSizeBroadcastTask: Task<Void, Never>?
    @ObservationIgnored private var lastBroadcastCols: Int = 0
    @ObservationIgnored private var lastBroadcastRows: Int = 0
    /// Whether the app is connected to the daemon. Losing the connection
    /// forgets the phone status, which belongs to the daemon that is gone
    /// (`phoneConnectionLost`).
    var isConnected: Bool = false {
        didSet {
            if oldValue, !isConnected { phoneConnectionLost() }
        }
    }
    var layouts: [UUID: LayoutNode] = [:] {
        didSet {
            persistLayouts()
            // Never read `oldValue` here: it copies the whole dictionary on
            // every in-place edit. The observer keeps its own snapshot.
            notePanelLayoutsChanged()
        }
    }
    /// Multi-worktree grid layouts, keyed by WORKTREE ID. Presentation-only
    /// (spec C §3.12): never persisted, never mirrored, never part of the
    /// panel surface. Kept separate from `layouts` (tab-ID-keyed) so the two
    /// keying schemes can't collide in one dictionary.
    var gridLayouts: [UUID: LayoutNode] = [:]
    /// Back/forward history per viewer-class slot pane, keyed by the slot's
    /// paneID (stable across in-place content replacements).
    var paneHistories: [UUID: PaneHistory] = [:] {
        didSet { persistPaneHistories() }
    }
    /// Workspace tabs per worktree. The one observer below is how a tab created,
    /// closed, reordered, relabelled or re-pointed anywhere in the app reaches
    /// the daemon's `panel.syncTabs` (`AppState+PanelSurface.swift`). It never
    /// reads `oldValue`, which would copy the whole dictionary on every
    /// in-place edit; it compares against `panelTabSignatures` instead.
    var tabs: [UUID: [TBDShared.Tab]] = [:] {
        didSet { notePanelTabsChanged() }
    }
    /// The app's copy of the daemon-owned panel surfaces: worktree → workspace
    /// tab → surface. Filled by `panel.get` and kept current by
    /// `panelSurfaceChanged` deltas. Carries no tab order — the renderer looks
    /// tabs up by ID.
    /// Written only when a value actually changes, because every reader of a
    /// dictionary-keyed tracked property is notified on any write.
    var panelSurfaces: [UUID: [WorkspaceTabID: WorkspaceTabSurface]] = [:]
    /// Worktrees whose workspace tabs changed since their last `panel.syncTabs`.
    @ObservationIgnored var panelSyncDirty: Set<UUID> = []
    /// Each worktree's tab list — every field the sync sends: IDs, order,
    /// labels and contents — as the `tabs` observer last marked it. The
    /// observer compares `tabs` against this rather than against `oldValue`.
    /// It shares each worktree's array with `tabs`, never the dictionary
    /// itself, so an in-place edit copies at most that worktree's tabs.
    @ObservationIgnored var panelTabSignatures: [UUID: [TBDShared.Tab]] = [:]
    /// The legacy layouts of the tabs in `panelSyncSkippedTabIDs`, as the
    /// `layouts` observer last saw them; empty when nothing is skipped.
    @ObservationIgnored var panelSkippedTabLayouts: [UUID: LayoutNode] = [:]
    /// The converter's verdict for each tab the render branch asked about
    /// while the copy held no surface for it, with the content and layout it
    /// was computed from, so a view body runs the converter again only when
    /// one of them changes (`workspaceRenderPath`). Pruned to the tabs the
    /// worktrees' lists hold when a list changes. A cache no view observes.
    @ObservationIgnored var legacyConverterVerdicts: [UUID: LegacyConverterVerdict] = [:]
    /// A tab-sync flush is scheduled or running; later changes join it rather
    /// than scheduling another.
    @ObservationIgnored var panelSyncFlushScheduled = false
    /// The flush that is sending, if one is. Syncs go out one at a time, so
    /// the daemon applies a worktree's tab lists in the order the app built
    /// them; a later flush awaits this one before it starts.
    @ObservationIgnored var panelSyncFlushTask: Task<Void, Never>?
    /// Worktree → how many of its `panel.syncTabs` in a row have failed. Only
    /// the first failure of a run logs at `.error`; the poll's retries
    /// (`retryPendingPanelTabSyncs`) log the rest at `.debug`. A success
    /// removes the entry, and so does archiving the worktree.
    @ObservationIgnored var panelSyncConsecutiveFailures: [UUID: Int] = [:]
    /// Worktrees whose tab list is complete enough to sync: their tabs have
    /// been reconciled against a fetch since the current subscription. A sync
    /// deletes the surface of every tab it does not list, so a list sent
    /// before then would delete the panels of the tabs it lacks. Cleared on
    /// resubscribe.
    @ObservationIgnored var panelSyncReadyWorktrees: Set<UUID> = []
    /// Workspace tabs the last `panel.syncTabs` of their worktree left without
    /// a surface (`PanelSyncTabsResult.skippedTabIDs`): the daemon could not
    /// import their legacy layout. A change to one of these tabs' layouts is
    /// the only layout change that sends a sync. Each sync result replaces the
    /// members among the tabs it listed. Tracked, because a detail view's
    /// load key reads it (`panelSurfaceLoadKey`), and written only when its
    /// value changes, because every reader is notified on any write. Each
    /// write retakes `panelSkippedTabLayouts` for the new set.
    var panelSyncSkippedTabIDs: Set<UUID> = [] {
        didSet { snapshotPanelSkippedTabLayouts() }
    }
    /// `panel.get` calls awaiting their reply. While any is, every delta and
    /// adopted apply reply records the tab IDs it touched in
    /// `panelTabsTouchedInFlight`, so a reply can tell what changed under it.
    @ObservationIgnored var panelLoadsInFlight = 0
    /// Orders those touches against each load's issue point.
    @ObservationIgnored var panelTouchSequence: UInt64 = 0
    /// Tab ID → the `panelTouchSequence` of its latest touch, kept only while a
    /// load is in flight and emptied when the last one lands.
    @ObservationIgnored var panelTabsTouchedInFlight: [WorkspaceTabID: UInt64] = [:]
    /// Worktree → its Changes list as the last load left it, with when that
    /// load began and finished (`loadChangesSnapshot`). The list is made
    /// anew whenever it comes to the front or another workspace tab is
    /// selected, so it shows this at once, and loads again on appearing only
    /// when this is missing or old (`ChangesSnapshotCache.needsLoad`). In
    /// memory only.
    /// Dropped when the worktree is archived or removed with its repo
    /// (`forgetChangesSnapshot`). A cache no view observes: the list reads it
    /// when it is made and when it appears.
    @ObservationIgnored var changesSnapshots: [UUID: ChangesSnapshotCache.Entry] = [:]
    /// Worktree → whether its last loaded Changes list had no file in it;
    /// absent before any load of it has finished. Observed, unlike
    /// `changesSnapshots`, so the Changes toggle comes and goes with it
    /// (`TabRowEdgeControls.showsChanges`), and written only when the answer
    /// changes, so a poll that finds what the last one found redraws nothing.
    var changesListIsEmpty: [UUID: Bool] = [:]
    /// Worktree → how many loads of its Changes list are reading git now
    /// (`loadChangesSnapshot`), so the poller never starts a second one
    /// (`changesPollNeedsLoad`).
    @ObservationIgnored var changesLoadsInFlight: [UUID: Int] = [:]
    /// Keeps the Changes list of the worktree on screen fresh while TBD is
    /// active, so the Changes toggle shows whether it has changes
    /// (`ChangesListPoller`). Its host is this state, set in `init`.
    @ObservationIgnored let changesListPoller = ChangesListPoller()
    /// The current time, as `loadChangesSnapshot` stamps a load as it begins
    /// and finishes and `changesSnapshotNeedsLoad` ages a cached one, and as
    /// a held banner click is stamped and aged
    /// (`pendingRemoteSessionLinkHeldAt`). Injectable so a test can set how
    /// old a cached list or a held click is and the order loads began in.
    @ObservationIgnored var now: @Sendable () -> Date = { Date() }
    /// How `loadChangesSnapshot` reads a worktree's Changes list, given the
    /// checkout and the default branch its branch diff compares against: git
    /// on background queues (`ChangesSnapshot.load`). Injectable so a test
    /// can hold a load in flight without a checkout.
    @ObservationIgnored var changesLoader: @MainActor (LocalWorktree, String) async -> ChangesSnapshot =
        { worktree, defaultBranch in
            await ChangesSnapshot.load(worktree: worktree, defaultBranch: defaultBranch)
        }
    /// EXPLICIT per-worktree tab selection. Absent (or out of range) means "no
    /// deliberate selection" — read it through `resolvedActiveTabIndex` rather
    /// than defaulting to 0 or clamping at the call site.
    var activeTabIndices: [UUID: Int] = [:]
    var worktreeTabOrders: [UUID: [UUID]] = [:]
    /// Terminals of a closed tab that the close still holds: their
    /// `terminal.delete` has not answered yet, or it failed without the
    /// daemon's answer and waits on the next terminal list
    /// (`ClosingTerminal.awaitingList`). They are still in `terminals`, so
    /// `reconcileTabs` skips them rather than give each a tab of its own
    /// while it is being torn down (`settleTerminalClose` and
    /// `finishClosingTerminal` let them go).
    @ObservationIgnored var closingTerminals: [UUID: ClosingTerminal] = [:]
    /// Per worktree, in close order, each closed tab one of whose terminals
    /// `closingTerminals` still holds. `panel.syncTabs` keeps listing it
    /// after the open tabs, so the sync does not delete the surface a
    /// terminal the daemon keeps comes back to (`buildPanelSyncParams`).
    @ObservationIgnored var closedTabsAwaitingDeletes: [UUID: [LegacyTabPayload]] = [:]
    /// Per tab, the last label write `persistTabLabel` started and not yet
    /// finished, which the next write for that tab waits on, so the daemon
    /// keeps the label asked for last. The token tells a finishing write
    /// whether a later one has replaced it here.
    @ObservationIgnored var tabLabelWriteTails: [UUID: (token: UUID, write: Task<Void, Never>)] = [:]
    /// Worktrees whose persisted tab order / active tab has been hydrated from
    /// the daemon with actual content. Distinct from `worktreeTabOrders[id] != nil`,
    /// which is also true for the empty response a poll gets while the daemon is
    /// still mid-create — treating that as loaded stranded the worktree without
    /// its persisted "active = agent" selection for the rest of the session.
    @ObservationIgnored var tabStateHydratedWorktreeIDs: Set<UUID> = []
    /// `listTabs` fetches already spent trying to hydrate a worktree, capped at
    /// `maxTabStateHydrationAttempts`. Without a cap, a worktree whose tab state
    /// is legitimately and permanently empty re-fires the RPC on every
    /// `reconcileTabs` — which is every terminal-list change — forever.
    @ObservationIgnored var tabStateFetchAttempts: [UUID: Int] = [:]
    /// The in-flight hydration `Task` per worktree, so overlapping reconciles
    /// can't stack `Task`s for the same worktree. Holding the handle rather than
    /// a bare `Set<UUID>` marker means the completion of that work is directly
    /// awaitable — tests observe it with `await task.value` instead of polling
    /// wall time for the flag to clear, and only the scheduler's own `Task`
    /// clears the entry, so a direct `loadTabStates(worktreeID:)` call can no
    /// longer clear an in-flight marker it does not own.
    @ObservationIgnored var tabStateFetchTasks: [UUID: Task<Void, Never>] = [:]
    /// Hydration attempt budget. The gap this covers is one poll wide — the
    /// daemon persists tab order milliseconds after inserting the terminal
    /// rows — so a single retry is always enough; the extra one is slack.
    static let maxTabStateHydrationAttempts = 3
    var draggingTabID: UUID? = nil
    /// The workspace tab whose rename field should open: set where the tab
    /// bar asks for a rename (a double-click or Rename Tab, through
    /// `requestTabRename`), and taken by the tab bar item showing that tab
    /// (`takePendingTabRename`) as it appears or as this changes. Held here
    /// rather than in the item, because selecting the tab can move the bar
    /// between `SingleWorktreeView` and `PanelSurfaceWorkspaceView` —
    /// closing Session History, or moving between a skipped tab and a
    /// daemon-path tab — which rebuilds every item and would drop an editing
    /// flag set on the old one. Written only when it changes: every item
    /// reads it.
    var pendingTabRenameID: UUID? = nil
    var repoFilter: UUID? = nil
    var pendingWorktreeIDs: Set<UUID> = []
    /// Remote lanes drawn optimistically while `remote.create` is in flight,
    /// one entry per placeholder row (whose id is also in `pendingWorktreeIDs`,
    /// so a poll landing mid-create preserves the row like any other
    /// placeholder). `@ObservationIgnored` — no view reads it; it is the bookkeeping
    /// `AppState+Remote`'s create path uses to retire each placeholder on the
    /// `(provider, sessionID)` pair. See `PendingRemoteLane`.
    @ObservationIgnored var pendingRemoteLanes: [PendingRemoteLane] = []
    /// Worktree IDs optimistically removed by an archive that has not yet been
    /// confirmed by daemon data. `refreshWorktrees` filters these out so a
    /// `listWorktrees` poll issued before the daemon flipped the status cannot
    /// resurrect the row. Value is the time the tombstone was created, used for
    /// TTL-based eviction when an archive fails or stalls.
    @ObservationIgnored var recentlyArchivedWorktreeIDs: [UUID: Date] = [:]
    /// This app's `worktree.moveMany` calls that are applied locally and not
    /// yet retired, in drop order. `refreshWorktrees` and the move deltas
    /// re-apply them over whatever they assign, so a fetch that read the
    /// daemon before a commit, or another writer's delta, cannot snap the rows
    /// back. See `AppState+WorktreeMoves.swift`.
    @ObservationIgnored var pendingWorktreeMoves: [PendingWorktreeMove] = []
    /// The number the next `refreshWorktrees` fetch gets when it is sent.
    @ObservationIgnored var nextWorktreeFetchNumber: UInt64 = 0
    /// A fetch numbered below this was sent before a move's RPC succeeded, so
    /// it may have read the daemon before that commit; `refreshWorktrees`
    /// discards its result.
    @ObservationIgnored var worktreeFetchFence: UInt64 = 0
    /// Weak terminal views keyed by terminal UUID, used to restore AppKit first
    /// responder after worktree navigation.
    @ObservationIgnored var terminalFocusTargets: [UUID: TerminalFocusTarget] = [:]
    /// The remote-session analogue of `terminalFocusTargets`: the mounted
    /// `attach` terminal for each remote selection, so selecting a session
    /// again can hand its kept-alive pane first responder. Keyed by selection
    /// because a remote pane has no terminal id.
    @ObservationIgnored var remoteTerminalFocusTargets: [RemoteSessionSelection: TerminalFocusTarget] = [:]
    /// The remote selection whose attach slot `RemoteSessionDetailView` is
    /// currently showing, or nil when it shows the log fallback, a detached or
    /// auth prompt, or nothing. The pager stays in its window at zero opacity in
    /// all of those, so window membership alone cannot tell a visible pane
    /// from a hidden one; this is what keeps a focus claim out of a pane the
    /// user cannot see. Written by the view (`setRemoteAttachSlotShown`).
    @ObservationIgnored var remoteAttachSlotShownSelection: RemoteSessionSelection?
    /// Where a daemon injection for a holder-backed session goes: the panel
    /// that currently owns that session's pty. Registered by
    /// `TerminalPanelView.Coordinator` for as long as its holder attach is
    /// live, and consulted by the sidecar's injection handler
    /// (`installInjectionHandler`).
    @ObservationIgnored let terminalInjections = TerminalInjectionRouter()
    /// Where a daemon screen request for a holder-backed session goes: the
    /// panel whose terminal is that session's live store. Registered by
    /// `TerminalPanelView.Coordinator` for as long as its holder attach is
    /// live, and consulted by the sidecar's screen-request handler
    /// (`installScreenRequestHandler`).
    ///
    /// A sibling of `terminalInjections` rather than a second closure on it:
    /// answering a screen needs no write descriptor, so a panel that runs
    /// read-only can still serve reads. `TerminalScreenRouter`'s doc argues it.
    @ObservationIgnored let terminalScreens = TerminalScreenRouter()
    /// The holder handbacks in flight, keyed by terminal ID. A panel that is
    /// replacing another panel for the same holder-backed terminal waits here
    /// for its predecessor's `pane.detach` before attaching, because the
    /// daemon refuses an attach while the previous viewer claim stands.
    @ObservationIgnored let holderHandbackLedger = HolderHandbackLedger()
    /// Tab-close ownership keyed by terminal UUID for views that belong to a
    /// visible tab, used to resolve the currently focused closable tab.
    @ObservationIgnored var terminalTabCloseContexts: [UUID: TabCloseContext] = [:]
    /// Composer drafts, keyed by target. `@ObservationIgnored` because each
    /// `ComposerDraft` is itself `@Observable` — an observable registry would
    /// republish every composer in the app whenever any one of them appeared.
    @ObservationIgnored var composerDrafts: [ComposerKey: ComposerDraft] = [:]
    /// The last `pushComposerDrafts` report, which the next one waits on.
    @ObservationIgnored var composerDraftsPush: Task<Void, Never>?
    /// How `pushComposerDrafts` reports to the daemon — injectable for the
    /// same reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var composerDraftsSetter: @MainActor ([UUID]) async throws -> Void =
        { [daemonClient] ids in try await daemonClient.setComposerDrafts(terminalIDs: ids) }
    /// Weak composer text views keyed by target, so Cmd+/ can move focus into
    /// one. `@ObservationIgnored` for the same reason `terminalFocusTargets` is:
    /// focus is not state anything renders from.
    @ObservationIgnored var composerFocusTargets: [ComposerKey: ComposerFocusTarget] = [:]
    /// Weak transcript tables keyed by composer target, so Escape in the composer can
    /// hand focus back to what the person was reading.
    @ObservationIgnored var transcriptFocusTargets: [ComposerKey: ComposerFocusTarget] = [:]
    /// The sync driver behind each remote transcript pane on screen, held
    /// weakly — the pane owns it — so a composer send can ask for an
    /// immediate sync without a reference to the pane.
    @ObservationIgnored var remoteTranscriptSyncDrivers: [RemoteSessionSelection: WeakRemoteTranscriptSyncDriver] = [:]
    /// Suspended callers waiting for one spawn's `SessionStart`, keyed by
    /// terminal. `@ObservationIgnored` for the same reason as the two above:
    /// nothing renders from it.
    @ObservationIgnored var sessionStartWaiters: [UUID: [SessionStartWaiter]] = [:]
    /// The most recent incarnation each terminal's `SessionStart` reported,
    /// latched by `noteSessionStart` independent of whether anyone was waiting
    /// at the time. Closes the gap between `wakeTerminalForComposer` minting an
    /// incarnation and the caller registering an `awaitSessionStart` waiter for
    /// it: a `SessionStart` that lands in that window would otherwise reach
    /// `noteSessionStart` with no waiter to release and be dropped on the
    /// floor, stalling the send to its timeout. `awaitSessionStart` checks this
    /// latch before registering, so a already-arrived start is a same-frame
    /// `true` rather than a wait.
    @ObservationIgnored var lastStartedIncarnation: [UUID: UUID] = [:]
    /// Every incarnation whose `SessionStart` landed while a tab close held
    /// the terminal (`closingTerminals`), keyed by terminal. The latch above
    /// keeps only the latest, and a close answers every send it held: a
    /// terminal the daemon kept releases each waiter one of these matches as
    /// it comes back (`releaseSessionStartWaitersHeldByClose`), and a deletion
    /// drops them with the waiters (`releaseSessionStartWaiters`).
    @ObservationIgnored var sessionStartsDuringClose: [UUID: Set<UUID>] = [:]
    /// Terminals whose account "Switch account" is changing in place, keyed by
    /// terminal id. Set by `swapTerminalProfile` before the RPC, for a row the
    /// cache holds awake and only by the first swap to claim it, and cleared
    /// when that swap returns, on success or error. While set, the pane rides the swap's
    /// park and wake without reading them as a hibernation — see
    /// `SwitchingAccount` and `TerminalPanePresentation`.
    var switchingAccountTerminals: [UUID: SwitchingAccount] = [:]
    /// Per-terminal part of a terminal view's SwiftUI identity, advanced once
    /// per successful switch: by the wake's delta when it un-parks a switching
    /// row, or by the swap's reply when nothing did (`applySwitchedTerminalWake`). A switching pane's identity leaves
    /// out the parked state, so this is what rebuilds it into a fresh attach —
    /// once. Never reset: dropping back to zero when the record clears would
    /// rebuild the pane a second time. Absent reads as zero.
    var terminalAttachEpochs: [UUID: Int] = [:]
    /// Per-terminal part of a terminal view's SwiftUI identity, advanced by
    /// each Retry on the attach-failed placard (`retryTerminalAttach`).
    ///
    /// Separate from `terminalAttachEpochs` on purpose: an in-place account
    /// switch reads that epoch to decide whether it still owes the pane its
    /// one rebuild, and a Retry landing mid-switch must not answer that
    /// question for it. Absent reads as zero; a terminal's entry goes with
    /// the terminal (`recordTerminalRemoval`).
    var terminalAttachRetries: [UUID: Int] = [:]
    /// The engine a person switched each terminal to with Switch Terminal
    /// Engine, keyed by terminal id. Part of a terminal view's SwiftUI
    /// identity, so a switch rebuilds the panel on the other engine.
    ///
    /// Memory only, on purpose: a relaunch drops every override, so a terminal
    /// opens on the engine `useGhosttyTerminalEngine` gives it. It counts only
    /// while that flag is on and only for a holder panel
    /// (`TerminalEngineFactory.requestedKind`). A terminal's entry goes with
    /// the terminal (`recordTerminalRemoval`).
    var terminalEngineOverrides: [UUID: TerminalEngineKind] = [:]
    /// The engine each mounted terminal panel was actually built on, which a
    /// failed libghostty start makes SwiftTerm whatever was asked for. What the
    /// tab's engine label names. Written a main-queue turn after the panel is
    /// made and after it is dismantled, by `noteTerminalEngineInUse` and
    /// `forgetTerminalEngineInUse`, each scoped to the panel that wrote it.
    var terminalEnginesInUse: [UUID: TerminalEngineInUse] = [:]
    /// Each mounted terminal panel's Switch Terminal Engine handler, keyed by
    /// terminal id and scoped to the panel that registered it, so a successor
    /// panel's registration survives its predecessor's teardown.
    @ObservationIgnored var terminalEngineSwitchers: [UUID: TerminalEngineSwitcher] = [:]
    /// `ghosttyTerminalEngineEnabled`, held where a view can observe it: the
    /// tab's engine label, the Terminal menu and the Settings toggle read
    /// this, never `@AppStorage`, so they follow the store this AppState was
    /// built with, as every holder panel and local PTY deciding its engine
    /// does. Refreshed by `ghosttyTerminalEngineFlagObservation` and written
    /// only when it changes. A panel deciding its engine reads the store
    /// itself.
    private(set) var ghosttyTerminalEngineFlag = false
    /// Key-value observation of `useGhosttyTerminalEngineKey` in
    /// `userDefaults`. Unlike `UserDefaults.didChangeNotification`, which only
    /// this process's writes post, it also catches writes from outside the
    /// app, such as `defaults write`, so those reach the tabs, the menu and
    /// the Settings toggle too.
    @ObservationIgnored private var ghosttyTerminalEngineFlagObservation: NSKeyValueObservation?
    /// Where each change of `ghosttyTerminalEngineFlag` is reported:
    /// `TerminalEngineNotice.log` in the app, a recorder in a test.
    private let onEngineNotice: @MainActor (TerminalEngineNotice) -> Void

    /// The attach-failed placard's Retry: rebuild this terminal's panel so it
    /// attaches again from scratch.
    ///
    /// Advancing the retry count changes the panel's SwiftUI identity — a
    /// pane's and the pinned dock's both carry it — so the failed panel is torn
    /// down and a fresh one built, and the fresh one waits out anything the old
    /// one still has in flight for this terminal before it asks. Unlike closing
    /// the tab, it leaves the session alone.
    func retryTerminalAttach(terminalID: UUID) {
        terminalAttachRetries[terminalID, default: 0] += 1
    }

    var editingWorktreeID: UUID? = nil
    var prStatuses: [UUID: PRStatus] = [:]
    /// The outcome of the daemon's last attempt to learn each worktree's PR
    /// state. Kept beside `prStatuses`, never merged into it: a worktree absent
    /// from `prStatuses` has no PR only when this says `.none`, and a worktree
    /// present in it may be showing a value the last attempt could not
    /// reconfirm. A missing key means no attempt is on record.
    var prObservations: [UUID: PRObservation] = [:]
    /// Every live PR bound to each worktree, in bind order — the multi-PR
    /// surface behind the status-bar chips. `prStatuses` remains the single
    /// worst-of summary the daemon writes to `Worktree.prStatus`; this is the
    /// full set, and the two are refreshed together.
    var prBindings: [UUID: [PRBinding]] = [:]
    /// Each worktree's dev servers as shown: the newest `server.list` result
    /// with the last-known `status` command answers laid over it. Fetched for
    /// the selected worktree on selection and on `devServersChanged` (without
    /// `status` commands), and after every Start/Stop/Restart and "Refresh
    /// status" (with them). See `AppState+DevServers.swift`.
    var devServerLists: [UUID: DevServerListResult] = [:]
    /// The newest `server.list` result per worktree, as the daemon sent it —
    /// what `devServerLists` is rebuilt from when a `status` answer lands.
    @ObservationIgnored var devServerFetchedLists: [UUID: DevServerListResult] = [:]
    /// Per worktree, the servers whose state the last `status`-command run
    /// decided (`statusCommandStates`), with the ended TBD tab each had then.
    /// Replaced by each such run; refreshes without `status` commands keep
    /// it, minus servers that are gone or no longer declare a `status`
    /// command. Dropped when the worktree leaves app state: archived, gone
    /// from the daemon's worktree list, or removed with its repo
    /// (`forgetDevServerState`).
    @ObservationIgnored var devServerLastStatus: [UUID: [String: DevServerRememberedStatus]] = [:]
    /// The newest `status`-command refresh started per worktree.
    @ObservationIgnored var devServerStatusGenerations: [UUID: UInt64] = [:]
    /// The newest `status`-command refresh that answered per worktree, so an
    /// older run's answers never replace a newer run's, while a newer run
    /// that failed does not discard an older one's.
    @ObservationIgnored var devServerLandedStatusGenerations: [UUID: UInt64] = [:]
    /// The newest `server.list` started per worktree. Refreshes are not
    /// awaited by their triggers and can overlap; a result whose generation
    /// is no longer the newest is discarded, so an older read never lands
    /// over a newer one. This and the two `status` generations outlive a
    /// forgotten worktree, so a refresh still in flight for it cannot land.
    @ObservationIgnored var devServerListGenerations: [UUID: UInt64] = [:]
    /// The newest `server.summary` started. The periodic refresh and the
    /// action-triggered ones overlap the same way list refreshes do; only the
    /// newest started summary's answer is published.
    @ObservationIgnored var devServerSummaryGeneration: UInt64 = 0
    /// Worktrees with a dev server running by a live running file or a live
    /// TBD server tab (`server.summary`) — the sidebar's green dot.
    var devServerRunningWorktreeIDs: Set<UUID> = []
    /// Phone control's status from `phone.status`: the settings, the relay,
    /// the connected phones and any pairing offer. Nil until the first read
    /// after a connect succeeds; a failed read keeps the last one, and losing
    /// the daemon connection clears it. See `AppState+Phone.swift`.
    var phoneStatus: PhoneStatusResult?
    /// The paired phones, from `phone.devices`. Emptied when the daemon
    /// connection is lost.
    var phoneDevices: [PhoneDevice] = []
    /// Why the last phone read failed, in the daemon's words; nil once one
    /// succeeds.
    var phoneStatusError: String?
    /// Why the last Allow or Deny failed, in the daemon's words, for the
    /// pairing sheet; nil once one succeeds or a new offer starts.
    var phonePairingError: String?
    /// Why the last Revoke failed, in the daemon's words, for the Phone pane;
    /// nil once one succeeds or the pane appears again.
    var phoneRevokeError: String?
    /// The Settings window's selected tab, so the Phone menu item and the
    /// status-bar chip can open it on Phone.
    var settingsTab: SettingsTab = .general
    /// Set by "Set Up Phone Relay…": the Phone pane presents its relay setup
    /// sheet and clears the flag.
    var phoneRelaySetupRequested = false
    /// The newest phone refresh started. Refreshes overlap (a delta, an
    /// action, the pane appearing); an answer from an older one is dropped.
    @ObservationIgnored var phoneRefreshGeneration: UInt64 = 0
    /// The connect-time phone refresh, its first read and its retries. A
    /// disconnect and the next connect's refresh cancel it. See
    /// `refreshPhoneAtConnect`.
    @ObservationIgnored var phoneConnectRefreshTask: Task<Void, Never>?
    /// The clock the connect-time refresh's retries wait on, an init
    /// parameter so a test's clock is in place before any retry can start.
    let phoneRetryClock: any Clock<Duration>
    /// Failures from the last Start/Stop/Restart per worktree, shown at the
    /// bottom of the Servers menu.
    var devServerActionMessages: [UUID: [String]] = [:]
    /// How many of each worktree's bindings are tombstoned, for the worktrees
    /// that have any (a worktree with none is absent, not zero). Refreshed in
    /// the same call as `prBindings` and kept separately because it outlives
    /// them: detaching a worktree's last PR empties `prBindings` and leaves this
    /// non-zero, which is precisely the signal that suppresses the
    /// legacy-status fallback below.
    var prDetachedCounts: [UUID: Int] = [:]
    /// Start order for `refreshPRBindings`: every call takes the next ticket
    /// before it fetches, so the two counters below can be compared to tell an
    /// older snapshot from a newer one.
    @ObservationIgnored private var prBindingsRefreshSeq = 0
    /// The highest ticket that has actually PUBLISHED. Deliberately not the
    /// same fact as the one above — a call that started later and then failed
    /// put nothing on screen, so it must not silence an earlier call whose
    /// fetch succeeded. Only a publish moves this.
    @ObservationIgnored private var prBindingsPublishedSeq = 0
    /// What every PR surface — sidebar row indicator, status-bar chips — must
    /// read, so they cannot disagree about a worktree.
    /// Bindings when there are any; otherwise the legacy single `prStatuses`
    /// entry lifted into one synthetic binding, which is what keeps the control
    /// on screen when `gh` cannot resolve a repo (offline or unauthenticated)
    /// or before the first successful poll after upgrade — unless the worktree
    /// has tombstones, in which case the empty list is the user's own decision
    /// and the fallback would resurrect what they detached. See
    /// `PRBindingPresentation.effectiveBindings`.
    func effectivePRBindings(worktreeID: UUID) -> [PRBinding] {
        PRBindingPresentation.effectiveBindings(
            prBindings[worktreeID] ?? [],
            legacyStatus: prStatuses[worktreeID],
            worktreeID: worktreeID,
            detachedCount: prDetachedCounts[worktreeID] ?? 0
        )
    }

    var modelProfiles: [ModelProfileWithUsage] = []
    var defaultProfileID: UUID? = nil
    /// Ephemeral one-shot Codex account/usage snapshot loaded when the
    /// worktree picker opens. It is intentionally neither polled nor persisted.
    var codexUsage: CodexUsageResult?
    var isLoadingCodexUsage = false
    var primaryAgentPreference: PrimaryAgentPreference = .defaultValue
    /// Global free-form env overrides (config scope). Loaded from the daemon
    /// alongside `defaultProfileID` via `loadModelProfiles()`.
    var globalEnvOverrides: [String: String] = [:]
    /// Machine-wide remote create-param defaults (config scope), keyed by the
    /// provider's own `create_params` field names. The fall-through level
    /// beneath `Repo.remoteCreateDefaults`. Loaded from the daemon alongside
    /// `globalEnvOverrides` via `loadModelProfiles()`.
    var globalRemoteCreateDefaults: [String: String] = [:]
    /// Global default for auto-archive-on-PR-merge. Loaded from the daemon
    /// alongside `globalEnvOverrides` via `loadModelProfiles()`.
    var autoArchiveOnMergeDefault: Bool = false
    /// Global default for auto-hibernate-on-PR-merge. Loaded from the daemon
    /// alongside `autoArchiveOnMergeDefault` via `loadModelProfiles()`.
    var autoHibernateOnMergeDefault: Bool = false
    /// Orphan-GC master switch (Config mirror, default true to match
    /// `Config.gcEnabled`). Loaded from the daemon alongside
    /// `autoArchiveOnMergeDefault` via `loadModelProfiles()`.
    var gcEnabled: Bool = true
    /// Opt-in orphan-GC collectors (Config mirrors, each read on top of
    /// `gcEnabled` by the daemon). Loaded via `loadGCConfig()`.
    var gcOrphanProcessesEnabled: Bool = Config.gcOrphanProcessesEnabledDefault
    var gcProfileDirsEnabled: Bool = Config.gcProfileDirsEnabledDefault
    var gcRetainedTranscriptsEnabled: Bool = Config.gcRetainedTranscriptsEnabledDefault
    var gcHangStacksEnabled: Bool = Config.gcHangStacksEnabledDefault
    /// Bumped by each `loadGCConfig()` before it fetches, so a load whose
    /// fetch returns after a newer one started applies nothing.
    @ObservationIgnored var gcConfigLoadGeneration: UInt64 = 0
    /// Auto-hibernate master switch. Loaded from the daemon `Config` via
    /// `loadHibernationConfig()`.
    var autoHibernateEnabled: Bool = false
    /// Auto-hibernate idle timeout in minutes. Loaded from `Config`.
    var hibernateIdleMinutes: Int = Config.defaultHibernateIdleMinutes
    /// Daemon-persisted gate for session-limit auto-resume (default OFF).
    /// Daemon-side (not @AppStorage) because the daemon must act while the
    /// app is closed.
    var autoResumeOnLimitReset: Bool = false
    /// Daemon-persisted gate for transient-API-error auto-continue (default
    /// OFF). Daemon-side (not @AppStorage) because the daemon must act while
    /// the app is closed.
    var autoResumeOnApiError: Bool = false
    /// Terminals where the user has dismissed the proxy-unreachable banner.
    /// Cleared on app relaunch (in-memory only — banners are advisory).
    var dismissedProxyWarnings: Set<UUID> = []
    /// Non-nil when the connected daemon reports an executable path that
    /// doesn't belong to this app's build (another worktree's restart.sh won
    /// the shared daemon). Rendered as a persistent, non-blocking banner in
    /// ContentView. Set by `checkDaemonBuildIdentity()` on every connect, so
    /// it self-clears once a matching daemon is connected.
    var daemonBuildMismatchMessage: String?
    /// User dismissed the build-mismatch banner. In-memory only (advisory);
    /// reset whenever the mismatch message changes.
    var daemonBuildMismatchDismissed = false
    /// The daemon's build identity, as of the last `daemon.status`. Feeds the
    /// update notice's "from" commit.
    var daemonBuildIdentity: BuildIdentity?
    /// The daemon's last update observation, as of the last `daemon.status`.
    /// Nil when the daemon runs no checker (`update_mode` off) or has not
    /// finished a check.
    var daemonUpdateStatus: UpdateStatus?
    /// Latest commit whose update notice the user dismissed. Dismissal is
    /// **per commit**, not per session: a notice the user waved away should not
    /// come back for the same commit, and should come back when `main` moves.
    /// In-memory only — the banner is advisory, and a relaunch is a cheap
    /// second chance to notice an update worth taking.
    var dismissedUpdateCommit: String?
    var historyActiveWorktrees: Set<UUID> = []
    var historyLoadStates: [UUID: HistoryLoadState] = [:]
    /// Only the latest refresh for a worktree may publish or invalidate history.
    @ObservationIgnored var historyRefreshRequests: [UUID: UUID] = [:]
    var selectedSessionIDs: [UUID: String] = [:]       // worktreeID → SessionSummary.id
    var sessionTranscripts: [String: [TranscriptItem]] = [:]  // live native ID or history identity.cacheKey → items
    var sessionTranscriptLoading: Set<String> = []
    /// Cached tails whose full read has not succeeded. Unmarked cache entries
    /// are complete snapshots; missing entries always need a new read.
    @ObservationIgnored var incompleteHistoryTranscripts: Set<String> = []
    /// Request ownership is separate from the spinner, which ends at the tail.
    @ObservationIgnored var historyTranscriptRequests: [String: UUID] = [:]
    // Closed-terminal history (Session History → Closed Terminals).
    var closedTerminalHistories: [UUID: [TerminalHistoryEntry]] = [:]  // worktreeID → entries
    var selectedClosedTerminalIDs: [UUID: UUID] = [:]                  // worktreeID → entry id
    /// Captured text of the currently selected closed terminal only —
    /// deliberately a one-entry cache so large scrollbacks never accumulate.
    var closedTerminalContents: [UUID: String] = [:]                   // entry id → text

    /// Raw most-recent-first log of recently-visited worktrees, the recency
    /// input to the keep-alive policy. Bounded by `touchVisitedWorktree`, which
    /// drops the oldest NON-protected entries past `keepAliveLimit`. The actual
    /// mount set the view consumes is the computed `keepAliveWorktreeIDs`, which
    /// re-merges the live protection set; do not feed this raw log to the pager
    /// directly.
    private(set) var recentlyVisitedWorktreeIDs: [UUID] = []

    /// LRU of recently-selected worktrees consumed by the cmd-K jump menu.
    /// Distinct from `recentlyVisitedWorktreeIDs` (which has a much smaller
    /// cap and drives the SingleWorktreeView keep-alive cache). In-memory
    /// only — resets on app relaunch, matching Slack's "Recent" semantics.
    private(set) var recentWorktreeIDs: [UUID] = []

    private static let recentWorktreeCap = 32

    private let keepAliveLimit = 8

    // MARK: - Remote attach lifecycle (see `AppState+RemoteAttach.swift`)

    /// Bounded most-recent-first log of explicit attachment requests. Plain
    /// browsing does not add entries. This records connection intent rather
    /// than live connections: eligibility, detach and reconnect state still
    /// determine the mount set, and the selected requested session is protected.
    private(set) var recentlyAttachedRemoteSessions: [RemoteSessionSelection] = []

    /// Sessions whose local viewer ended cleanly and must stay detached
    /// through browsing or history navigation. An explicit Attach or Reattach
    /// action clears this flag. It also prevents a selected connection from
    /// respawning indefinitely when its provider attach process exits.
    private(set) var explicitlyDetachedRemoteSessions: [RemoteSessionSelection: RemoteAttachDetachInfo] = [:]

    /// Sessions whose attach terminal ended UNEXPECTEDLY (nonzero/unreadable
    /// exit — `RemoteAttachTerminalView.isUnexpectedExit`) — the transport's
    /// fault, not a user detach. Distinct from `explicitlyDetachedRemoteSessions`
    /// in how it clears: instead of requiring a user gesture, entries here
    /// clear THEMSELVES the moment `RemoteReconnectPolicy.isBlocked` stops
    /// excluding them — i.e. once their provider reports healthy again and
    /// this entry's own backoff window has elapsed (see that type's doc
    /// comment). `AppState.attachedRemoteSelections` recomputes this
    /// evaluation on every read, driven by the app's existing provider-health
    /// poll cycle — no dedicated timer. Still respects every other
    /// constraint `explicitlyDetached` does (capability gating, `gone`/
    /// `dismissed` exclusion, and above all `remoteAttachKeepAliveLimit`),
    /// so a laptop waking from a long outage can't reattach more than the
    /// cap at once even with many pending entries at once.
    private(set) var pendingReconnectRemoteSessions: [RemoteSessionSelection: RemotePendingReconnect] = [:]

    /// Per-selection restart generation for the attach terminal, bumped by
    /// `reconnectRemoteSession`. `RemoteAttachPager` keys each tab item on
    /// `RemoteAttachMountKey` (selection + generation), so a bump makes the
    /// old key fall out of the mount set — tearing down its `attach` child
    /// through the normal dismantle path — and a fresh key mount a new one.
    /// Absent means generation 0. The generation is also how a late exit
    /// from a superseded child is told apart from the live one's exit; see
    /// `markRemoteSessionDetached(_:exitCode:generation:)`.
    ///
    /// Each entry also carries when its child was spawned
    /// (`RemoteAttachGeneration.startedAt`), which is what lets
    /// `handleNetworkChange` restart only the children that predate a network
    /// change rather than every pane at once.
    private(set) var remoteAttachGenerations: [RemoteSessionSelection: RemoteAttachGeneration] = [:]

    /// Cap on how many WARM BACKGROUND remote sessions may keep a live
    /// attach terminal around at once. The current selection, if previously
    /// requested, is separately force-protected (see `RemoteAttachLifecycle`)
    /// and does NOT consume this budget, so the real ceiling on concurrent provider `attach`
    /// processes is `remoteAttachKeepAliveLimit + 1` — 4 at the constant's
    /// current value of 3 — which matters because this is exactly the
    /// billed, concurrency-limited resource the rest of this comment is
    /// about. Deliberately SMALLER than `keepAliveLimit` (the local
    /// worktree cap, 8) even though both share the same protected-selection
    /// + capped-recency shape: a warm LOCAL attach is free (the session's
    /// holder keeps it running regardless), but a warm
    /// REMOTE attach is a real, live connection to another machine — for an
    /// SSM- or ssh-backed provider, a billed and concurrency-limited
    /// resource — that buys nothing the user can see, since awareness of a
    /// remote session's state rides the provider's shared events/poll
    /// channel, not its per-session attach. A smaller cap only costs
    /// reattach latency (a fresh spawn instead of an already-warm one) when
    /// switching back to a session evicted past the cap. Easy
    /// single-constant tuning point if the maintainer wants it different
    /// after soaking — but remember any change moves the REAL ceiling by
    /// the same amount, one more than this constant's value.
    let remoteAttachKeepAliveLimit = 3

    /// Move `selection` to the front of the attach-recency log, trimming it
    /// so it never grows unbounded over a long-running app session. Mirrors
    /// `touchVisitedWorktree`'s shape; unlike that function this trim is
    /// purely a bound on the stored log's length (there's no "working"-style
    /// force-protection budget to interact with here — only the current
    /// selection is ever force-protected by `RemoteAttachLifecycle`, and it
    /// doesn't consume this log's slots any more than a worktree's
    /// protection consumes `recentlyVisitedWorktreeIDs`'s).
    func touchAttachedRemoteSession(_ selection: RemoteSessionSelection) {
        recentlyAttachedRemoteSessions.removeAll { $0 == selection }
        recentlyAttachedRemoteSessions.insert(selection, at: 0)
        let cap = remoteAttachKeepAliveLimit + 1 // +1 headroom for "selected but not yet re-touched"
        if recentlyAttachedRemoteSessions.count > cap {
            recentlyAttachedRemoteSessions.removeLast(recentlyAttachedRemoteSessions.count - cap)
        }
    }

    /// Records that `selection`'s attach terminal ended — called from the
    /// pager's `onDetached` bridge. Per the contract
    /// (`docs/remote-provider-contract.md` § `attach`), this NEVER means the
    /// remote session died, only that the local viewer process stopped;
    /// `remoteSessions`/`gone` remain the only authoritative source for the
    /// session's actual fate.
    ///
    /// Branches on `RemoteAttachExitClass.classify(exitCode:)` — the
    /// three-way split of the contract's error model — to decide which
    /// "don't respawn yet" mechanism applies:
    ///
    /// - **Clean exit** (0 or unreadable, the user deliberately detached) →
    ///   `explicitlyDetachedRemoteSessions`, cleared only by an explicit
    ///   gesture (see `activateRemoteSession` in `AppState+Navigation.swift`,
    ///   and `reattachRemoteSession` below).
    /// - **Unexpected exit** (a network drop or crashed shim, not a user
    ///   choice) → `pendingReconnectRemoteSessions`, which clears ITSELF once
    ///   the provider is healthy again and this entry's backoff window has
    ///   elapsed (`RemoteReconnectPolicy`) — no Reattach click required. Any
    ///   pre-existing pending entry for this selection has its `attempts`
    ///   incremented (a session that keeps failing immediately after each
    ///   automatic retry backs off further each time).
    /// - **Auth-needed exit** (exit class 4 — the provider can't
    ///   authenticate) → the SAME escalating `pendingReconnectRemoteSessions`
    ///   entry as an unexpected exit, so it self-clears once health recovers
    ///   with no user gesture. In the normal flow the escalation never
    ///   actually bites: there is exactly one auth exit, because
    ///   `RemoteReconnectPolicy.isBlocked` then refuses every retry while
    ///   health is `.needsAuth`, so `attempts` stays 1 and re-authentication
    ///   is followed by a prompt reattach. It only climbs in the
    ///   pathological case where `list` authenticates but `attach` doesn't —
    ///   which is exactly the respawn loop that needs a bound. See
    ///   `RemoteReconnectPolicy.nextPending`.
    ///
    ///   Only this class additionally reports the exit to the daemon
    ///   (fire-and-forget) so provider health picks up the auth state
    ///   without waiting for the next 60s poll. The two classes stay
    ///   distinct in every OTHER respect — an auth exit is never worded as
    ///   an unexpected session exit (see
    ///   `RemoteAttachTerminalView.isUnexpectedExit`).
    ///
    /// Either way `selection` is excluded from `attachedRemoteSelections`
    /// until its respective clearing condition is met — the rule that
    /// prevents a respawn loop while the row stays selected.
    ///
    /// `generation` is the restart generation the exiting child was mounted
    /// under (`RemoteAttachMountKey.generation`). An exit from a generation
    /// `reconnectRemoteSession` has since superseded is dropped: that child
    /// was killed on purpose, and recording its exit would detach — or put
    /// into backoff — the fresh child that replaced it. `nil` skips the check.
    ///
    /// `now` is the instant the backoff window is measured from — the date
    /// seam, defaulted so no production call site changes, so a test can
    /// place an entry's `nextEligibleAt` on either side of an instant it
    /// chose without sleeping.
    func markRemoteSessionDetached(
        _ selection: RemoteSessionSelection,
        exitCode: Int32?,
        generation: Int? = nil,
        now: Date = Date()
    ) {
        if let generation, generation != remoteAttachGeneration(for: selection) {
            return
        }
        // The child that reported this exit is gone, so its spawn time must
        // not outlive it. `handleNetworkChange` reads a recorded start as "a
        // live child has been running since then" and restarts the pane; an
        // unexpected exit re-enters `attachedRemoteSelections` the moment its
        // backoff elapses, so a start left behind here would make the very
        // next network change bump the generation of a selection whose
        // replacement child has not spawned yet — a restart of nothing, and
        // one that skips the pane again on the change after it. The
        // generation itself is kept: it still names the mount key a
        // replacement spawns under, and no child was superseded here.
        remoteAttachGenerations[selection]?.startedAt = nil
        switch RemoteAttachExitClass.classify(exitCode: exitCode) {
        case .unexpected:
            pendingReconnectRemoteSessions[selection] = RemoteReconnectPolicy.nextPending(
                exitCode: exitCode, previous: pendingReconnectRemoteSessions[selection], now: now
            )
        case .authNeeded:
            pendingReconnectRemoteSessions[selection] = RemoteReconnectPolicy.nextPending(
                exitCode: exitCode, previous: pendingReconnectRemoteSessions[selection], now: now
            )
            reportRemoteAttachExit(selection, exitCode: exitCode)
        case .clean:
            explicitlyDetachedRemoteSessions[selection] = RemoteAttachDetachInfo(exitCode: exitCode)
            // A clean detach always wins over any stale pending-reconnect
            // bookkeeping from an earlier flapping run — the user's clean
            // exit is the more recent, more authoritative signal.
            pendingReconnectRemoteSessions.removeValue(forKey: selection)
        }
    }

    /// Explicit Attach/Reattach button action. Records connection intent and
    /// clears both clean-detach and pending-reconnect state, bypassing the
    /// backoff window. Provider eligibility still gates the resulting mount.
    /// A deliberate gesture, so it also ends a transcript hide on `selection`
    /// (`remoteTranscriptHiddenSelection`).
    func reattachRemoteSession(_ selection: RemoteSessionSelection) {
        explicitlyDetachedRemoteSessions.removeValue(forKey: selection)
        pendingReconnectRemoteSessions.removeValue(forKey: selection)
        touchAttachedRemoteSession(selection)
        endRemoteTranscriptHide(for: selection)
    }

    /// The restart generation `selection`'s attach terminal is currently
    /// mounted under — 0 until the first `reconnectRemoteSession`.
    func remoteAttachGeneration(for selection: RemoteSessionSelection) -> Int {
        remoteAttachGenerations[selection]?.generation ?? 0
    }

    /// When the attach child that is currently running for `selection` was
    /// spawned, or nil when no such child exists: none has reported a spawn
    /// under the current generation (it has not started yet, or a reconnect
    /// just superseded the one that had), or the one that did has since
    /// exited and been recorded by `markRemoteSessionDetached`. Non-nil
    /// therefore means a live child, which is what `handleNetworkChange`
    /// relies on — it reads nil as "nothing to restart; whatever spawns next
    /// spawns on the new path" and leaves such a selection alone.
    ///
    /// An unmount that is not an exit — cap eviction, an explicit detach, the
    /// session vanishing, a superseded generation — terminates the child with
    /// its own exit callback suppressed, so the pager reports the teardown
    /// separately through `markRemoteAttachUnmounted`, which clears the start
    /// the same way. Without that report a cap-evicted selection would carry a
    /// start with no child behind it, and the first network change after it
    /// was re-admitted would restart a pane that has nothing to restart.
    func remoteAttachStartedAt(for selection: RemoteSessionSelection) -> Date? {
        remoteAttachGenerations[selection]?.startedAt
    }

    /// Records that the attach child for `selection` mounted under
    /// `generation` was spawned at `date` — reported by the pager's terminal
    /// the moment `LocalProcess.startProcess` returns.
    ///
    /// A report for a generation that is no longer current is dropped, for
    /// the same reason a superseded exit is in `markRemoteSessionDetached`:
    /// that child is already being torn down, and letting its start time land
    /// on the replacement's entry would date the new child by the old one.
    func markRemoteAttachStarted(_ selection: RemoteSessionSelection, generation: Int, at date: Date = Date()) {
        guard generation == remoteAttachGeneration(for: selection) else { return }
        remoteAttachGenerations[selection] = RemoteAttachGeneration(generation: generation, startedAt: date)
    }

    /// Records that the pane mounted for `selection` under `generation` was
    /// torn down without its child's exit being reported — cap eviction, an
    /// explicit detach, the session vanishing, or a superseded generation. The
    /// pager's dismantle terminates the child with its exit callback
    /// suppressed, so this is the only way `startedAt` learns the child is
    /// gone. A report for a generation that is no longer current is dropped,
    /// so the old key's removal after a reconnect cannot clear the replacement
    /// child's start. The generation itself is kept.
    func markRemoteAttachUnmounted(_ selection: RemoteSessionSelection, generation: Int) {
        guard generation == remoteAttachGeneration(for: selection) else { return }
        remoteAttachGenerations[selection]?.startedAt = nil
    }

    /// Moves back to `date` every pending-reconnect deadline that still lies
    /// in the future AND belongs to a failure that predates `date`, keeping
    /// each entry's `exitCode` and `attempts`. Returns how many entries moved.
    ///
    /// Lives here rather than beside `handleNetworkChange` in
    /// `AppState+RemoteAttach.swift` because `pendingReconnectRemoteSessions`
    /// is `private(set)` and Swift's `private` is file-scoped: every direct
    /// mutator of that dictionary has to sit in this file.
    ///
    /// **Only an EARLIER failure is stale.** A child that died at or after
    /// `date` died on the path the change installed, so pulling its cool-off
    /// back would respawn it straight into whatever just killed it — and the
    /// gap between the raw event and the debounced handling is exactly wide
    /// enough for that to happen. `RemotePendingReconnect` records no creation
    /// time, but it is derivable: an entry is written with
    /// `nextEligibleAt = failedAt + backoffInterval(attempts:)`, so
    /// subtracting that interval recovers `failedAt`. That recovery is a
    /// `Double` round trip through `TimeInterval`, not an exact one, so a
    /// failure landing precisely at `date` can come out either side of the
    /// `<=` and be read as predating the change or as following it. The edge
    /// is not load-bearing: at an instant that coincides exactly with the
    /// change, both answers are defensible, and no caller can tell them apart.
    ///
    /// **`attempts` is deliberately preserved.** Escalation is what bounds
    /// retries *between* network changes (see
    /// `RemoteReconnectPolicy.nextPending`), so a flapping VPN must not reset
    /// it — what a network change makes stale is the *wait*, not the count.
    /// Across repeated changes the retry cadence is the change cadence itself,
    /// bounded by the watcher's debounce rather than by escalation. The health
    /// gate (`RemoteReconnectPolicy.isBlocked`) is untouched too, so a selection
    /// under a `.needsAuth`/`.error`/`.stale` provider stays blocked.
    @discardableResult
    func expireRemoteReconnectBackoff(at date: Date) -> Int {
        var moved = 0
        for (selection, pending) in pendingReconnectRemoteSessions
        where pending.nextEligibleAt > date
            && pending.nextEligibleAt.addingTimeInterval(
                -RemoteReconnectPolicy.backoffInterval(attempts: pending.attempts)) <= date {
            pendingReconnectRemoteSessions[selection] = RemotePendingReconnect(
                exitCode: pending.exitCode,
                attempts: pending.attempts,
                nextEligibleAt: date
            )
            moved += 1
        }
        return moved
    }

    /// Kills `selection`'s `attach` child and re-execs it immediately — the
    /// recourse for a pane whose transport died without the child exiting,
    /// which no exit-driven path (auto-reconnect, Reattach) can see.
    ///
    /// Bumps the restart generation, so `RemoteAttachPager` drops the old tab
    /// item (its dismantle terminates and reaps the child, and suppresses
    /// that child's own exit callback) and mounts a fresh one on the next
    /// update. The killed child's exit is never routed through
    /// `markRemoteSessionDetached` as an unexpected exit, so it neither
    /// detaches the session nor starts a backoff window.
    ///
    /// A session that has already detached behaves like Reattach: both
    /// detach flags clear, and so does any pending-reconnect backoff — this
    /// is an explicit request to connect now. Clearing is also right for a
    /// live session, whose pending entry (if any) is a leftover from an
    /// earlier flap and would otherwise escalate the backoff of a pane that
    /// was deliberately restarted.
    ///
    /// Returns false, changing nothing, when there is no pane to reconnect:
    /// the session is neither mounted nor detached (never viewed, evicted
    /// past the keep-alive cap, or unknown). A reconnect must not quietly
    /// open a new provider connection for a session nobody is looking at.
    ///
    /// Also returns false, changing nothing, when the session is not
    /// attach-eligible (`attachEligibleRemoteSelections`: gone, provider
    /// unregistered or `.needsAuth`). No pane would mount for it, so
    /// clearing its detach and backoff state would discard real bookkeeping
    /// for zero effect.
    ///
    /// - Parameter keepsTranscriptHide: whether a transcript hide on
    ///   `selection` survives the reconnect (`remoteTranscriptHiddenSelection`).
    ///   `false`, the default, is a reconnect the user asks for — the
    ///   toolbar's or the context menu's Reconnect, or the CLI's
    ///   `remote.reconnect` — and ends the hide when the reconnect goes ahead.
    ///   `true` is a restart the app makes on its own, which keeps it
    ///   (`restartRemoteAttachChildren(startedBefore:)`).
    @discardableResult
    func reconnectRemoteSession(_ selection: RemoteSessionSelection, keepsTranscriptHide: Bool = false) -> Bool {
        guard attachEligibleRemoteSelections.contains(selection) else { return false }
        let wasDetached = explicitlyDetachedRemoteSessions[selection] != nil
            || pendingReconnectRemoteSessions[selection] != nil
        guard wasDetached || remoteSessionIsAttached(selection) else { return false }
        explicitlyDetachedRemoteSessions.removeValue(forKey: selection)
        pendingReconnectRemoteSessions.removeValue(forKey: selection)
        // `startedAt: nil` — the replacement child reports its own spawn time
        // through `markRemoteAttachStarted`.
        remoteAttachGenerations[selection] = RemoteAttachGeneration(
            generation: remoteAttachGeneration(for: selection) + 1, startedAt: nil)
        touchAttachedRemoteSession(selection)
        if !keepsTranscriptHide {
            endRemoteTranscriptHide(for: selection)
        }
        return true
    }

    /// Restarts every attached selection whose child has a recorded spawn time
    /// before `date` — the network-change path's step 1 — and returns how many.
    ///
    /// Each restart is a `reconnectRemoteSession`, so a live child's
    /// leftover pending-reconnect entry is dropped, exactly as for the manual
    /// Reconnect: that entry predates the child that is running now, and
    /// carrying it would re-arm the health gate
    /// (`RemoteReconnectPolicy.isBlocked` blocks on any non-`.ok` health,
    /// deadline or not) so that a provider going `.stale` during the very
    /// network change would unmount the pane this just restarted. The bound on
    /// a respawn loop is re-established by the first failure after the
    /// restart; the restart cadence itself is bounded by the watcher's
    /// debounce.
    ///
    /// Unlike the manual Reconnect, each restart keeps a transcript hide
    /// (`keepsTranscriptHide: true`): nobody asked for it, so it must not
    /// bring the transcript back and narrow the terminal
    /// (`remoteTranscriptHiddenSelection`).
    ///
    /// `recentlyAttachedRemoteSessions` is restored to its prior order
    /// afterwards: every restart ends in `touchAttachedRemoteSession`, which
    /// would otherwise reorder the recency list — reversing it when every pane
    /// restarts, and demoting a skipped (already-on-the-new-path) pane to the
    /// tail when only some do. A network change says nothing about what the
    /// user looked at last. That restore carries a second job — the spec's
    /// "re-evaluate now" effect — described at the write itself.
    ///
    /// Lives here rather than beside `handleNetworkChange` in
    /// `AppState+RemoteAttach.swift` for the same reason
    /// `expireRemoteReconnectBackoff(at:)` does: `recentlyAttachedRemoteSessions`
    /// is `private(set)` and Swift's `private` is file-scoped.
    @discardableResult
    func restartRemoteAttachChildren(startedBefore date: Date) -> Int {
        let order = recentlyAttachedRemoteSessions
        var restarted = 0
        for selection in attachedRemoteSelections {
            guard let startedAt = remoteAttachStartedAt(for: selection), startedAt < date else { continue }
            if reconnectRemoteSession(selection, keepsTranscriptHide: true) { restarted += 1 }
        }
        // Unconditional, and load-bearing beyond the order restore: this is
        // the spec's third effect, "re-evaluate now"
        // (`docs/specs/2026-09-21-remote-attach-network-recovery-design.md`).
        // `attachedRemoteSelections` is computed on read, so a pending entry
        // whose deadline elapsed while the machine slept — restarted by
        // nothing (its child never spawned) and moved by nothing (its deadline
        // is already past, so the expiry pass skips it) — is re-admitted only
        // when some property that computation reads notifies its observers.
        // This write is that notification, and it has to fire even when the
        // order is identical, so it must NOT be guarded by an equality check.
        //
        // It goes through `_modify` rather than a whole-property assignment
        // for exactly that reason: the toolchain drops the notification for an
        // assignment of an equal `Equatable` value, and
        // `[RemoteSessionSelection]` is `Equatable`. That exemption is pinned
        // by `AppStateObservationContractTests`, and a plain
        // `recentlyAttachedRemoteSessions = order` here would land inside it
        // and silently cost the handler its third effect.
        let replaced = recentlyAttachedRemoteSessions.startIndex..<recentlyAttachedRemoteSessions.endIndex
        recentlyAttachedRemoteSessions.replaceSubrange(replaced, with: order)
        return restarted
    }

    /// Clears a clean-detach flag for an explicit Attach tab/menu request.
    /// This path retains pending reconnect backoff; the explicit Reattach
    /// button above is the existing override for that backoff.
    func clearRemoteSessionDetachedFlag(_ selection: RemoteSessionSelection) {
        explicitlyDetachedRemoteSessions.removeValue(forKey: selection)
    }

    /// Drops attach-lifecycle bookkeeping for sessions the daemon no longer
    /// reports — called from `pruneRemoteSessionState` alongside its other
    /// maps, for the same reason: without this, `explicitlyDetachedRemoteSessions`,
    /// `pendingReconnectRemoteSessions`, and `recentlyAttachedRemoteSessions`
    /// would accumulate dead entries for the lifetime of the app.
    func pruneRemoteAttachState(toKnownSelections selections: Set<RemoteSessionSelection>) {
        explicitlyDetachedRemoteSessions = explicitlyDetachedRemoteSessions.filter { selections.contains($0.key) }
        pendingReconnectRemoteSessions = pendingReconnectRemoteSessions.filter { selections.contains($0.key) }
        recentlyAttachedRemoteSessions = recentlyAttachedRemoteSessions.filter { selections.contains($0) }
        remoteAttachGenerations = remoteAttachGenerations.filter { selections.contains($0.key) }
    }

    /// Move `id` to the front of `recentlyVisitedWorktreeIDs`, then trim the LRU
    /// so it never grows unbounded. Protected worktrees (`protectedWorktreeIDs`)
    /// are never evicted here — only the oldest NON-protected entries past
    /// `keepAliveLimit` are dropped. The live mount set is computed separately
    /// by `keepAliveWorktreeIDs` (which re-merges the protection set), so this
    /// trim only bounds the stored recency log. Idempotent.
    func touchVisitedWorktree(_ id: UUID) {
        recentlyVisitedWorktreeIDs.removeAll { $0 == id }
        recentlyVisitedWorktreeIDs.insert(id, at: 0)
        let protected = protectedWorktreeIDs
        var nonProtectedKept = 0
        recentlyVisitedWorktreeIDs.removeAll { entry in
            if protected.contains(entry) { return false }
            nonProtectedKept += 1
            return nonProtectedKept > keepAliveLimit
        }
    }

    /// The worktree IDs whose view trees should be kept mounted, most-recent
    /// first. This is what `WorktreePager` consumes.
    ///
    /// Semantics: protected worktrees (`protectedWorktreeIDs` — open/selected
    /// or actively working) are ALWAYS kept, regardless of age, and do NOT
    /// consume the non-protected budget. In addition, up to `keepAliveLimit`
    /// most-recently-visited NON-protected worktrees are kept as a warm cache.
    /// Decoupling the budgets means a burst of working background worktrees can
    /// never starve the recency cache, and a freshly-protected worktree that had
    /// aged out of the recency log is re-mounted. Because this is a computed
    /// property, it is re-evaluated on every render, so eviction always reflects
    /// the live protection set (a worktree that starts/stops working, or is
    /// selected/deselected, is re-protected/released without needing an explicit
    /// visit). Pinned-only worktrees are intentionally NOT protected here — see
    /// `protectedWorktreeIDs` for why.
    var keepAliveWorktreeIDs: [UUID] {
        Self.keepAliveWorktreeIDs(
            recentlyVisited: recentlyVisitedWorktreeIDs,
            protected: protectedWorktreeIDs,
            limit: keepAliveLimit
        )
    }

    /// Pure keep-alive policy (see `keepAliveWorktreeIDs`). Extracted as a
    /// static function so the eviction decision is unit-testable without an
    /// AppKit/SwiftUI view tree.
    static func keepAliveWorktreeIDs(
        recentlyVisited: [UUID],
        protected: Set<UUID>,
        limit: Int
    ) -> [UUID] {
        var result: [UUID] = []
        var seen = Set<UUID>()
        var nonProtectedKept = 0
        for id in recentlyVisited {
            guard !seen.contains(id) else { continue }
            if protected.contains(id) {
                result.append(id)
                seen.insert(id)
            } else if nonProtectedKept < limit {
                result.append(id)
                seen.insert(id)
                nonProtectedKept += 1
            }
            // Older non-protected entries beyond the cap are dropped (evicted).
        }
        // Protected worktrees that were never visited (or aged out of the
        // recency log before becoming protected) must still be mounted.
        for id in protected where !seen.contains(id) {
            result.append(id)
            seen.insert(id)
        }
        return result
    }

    /// Insertion/access order for `sessionTranscripts`. The most recently
    /// touched sessionID is at the END. Evict from the FRONT when the cap
    /// is exceeded.
    @ObservationIgnored private var sessionTranscriptOrder: [String] = []
    private let sessionTranscriptCap = 50

    /// Touch a sessionID — moves it to most-recently-used, evicts the LRU
    /// entry if we're over the cap. Call this whenever an entry in
    /// sessionTranscripts is added or updated.
    func touchSessionTranscript(_ sessionID: String) {
        if let existingIdx = sessionTranscriptOrder.firstIndex(of: sessionID) {
            sessionTranscriptOrder.remove(at: existingIdx)
        }
        sessionTranscriptOrder.append(sessionID)
        while sessionTranscriptOrder.count > sessionTranscriptCap {
            let evict = sessionTranscriptOrder.removeFirst()
            invalidateHistoryTranscript(evict)
        }
    }

    /// Invalidate pending reads as well as completion. A changed summary may
    /// retain its visible snapshot until a replacement full read succeeds.
    func invalidateHistoryTranscript(_ key: String, retainingMessages: Bool = false) {
        historyTranscriptRequests.removeValue(forKey: key)
        if sessionTranscriptLoading.contains(key) { sessionTranscriptLoading.remove(key) }
        if retainingMessages, sessionTranscripts[key] != nil {
            incompleteHistoryTranscripts.insert(key)
        } else {
            incompleteHistoryTranscripts.remove(key)
            sessionTranscripts.removeValue(forKey: key)
            sessionTranscriptOrder.removeAll { $0 == key }
        }
    }

    /// The pending `AskUserQuestion` captures for whichever terminal owns
    /// `sessionID`, or an empty array.
    ///
    /// The poll scheduler is keyed on the Claude session id while the daemon
    /// keys its store on terminal id, so the terminal collection is the join.
    /// The empty store — overwhelmingly the common case — short-circuits
    /// before any scan.
    func pendingQuestionsForSession(_ sessionID: String) -> [PendingAskUserQuestion] {
        pendingQuestionCaptureForSession(sessionID)?.entries ?? []
    }

    /// As `pendingQuestionsForSession`, but keeps the owning terminal id.
    ///
    /// The app-side read path needs it: the daemon's store is keyed on
    /// terminal, so telling it which captures the JSONL has satisfied means
    /// naming the terminal the session belongs to.
    func pendingQuestionCaptureForSession(
        _ sessionID: String
    ) -> (terminalID: UUID, entries: [PendingAskUserQuestion])? {
        guard !pendingQuestions.isEmpty else { return nil }
        for rows in terminals.values {
            for terminal in rows where terminal.claudeSessionID == sessionID {
                if let entries = pendingQuestions[terminal.id], !entries.isEmpty {
                    return (terminal.id, entries)
                }
            }
        }
        return nil
    }

    /// Selected archived worktree per repo (left rail of the archived view's nested master-detail).
    var selectedArchivedWorktreeIDs: [UUID: UUID] = [:]

    /// Selected "Reclaimed" (orphan-GC reap record) row per repo, in the same
    /// left rail as `selectedArchivedWorktreeIDs`. The two are mutually
    /// exclusive per repo — use `selectArchivedWorktree(_:repoID:)` /
    /// `selectReapRecord(_:repoID:)` (AppState+Worktrees.swift) to change
    /// either, which keep that invariant instead of mutating these
    /// dictionaries directly.
    var selectedReapRecordIDs: [UUID: UUID] = [:]

    /// Worktrees the user just revived from the archived view. Keeps the row
    /// visible with a status indicator until the user navigates away from the
    /// archived section. Cleared by `AppState+Navigation` when the active
    /// sidebar selection moves elsewhere.
    var revivingArchived: [UUID: ReviveState] = [:]

    /// Terminal IDs currently being recreated — prevents duplicate RPC calls.
    @ObservationIgnored var recreatingTerminalIDs: Set<UUID> = []

    /// Terminal deletions waiting for an already-dispatched recreation RPC to
    /// finish. This set is bounded by `recreatingTerminalIDs` and is cleared
    /// when the matching recreation completes.
    @ObservationIgnored var terminalDeletionsAwaitingRecreationCompletion: Set<UUID> = []

    /// Short-lived guard against daemon responses that were already in flight
    /// when a terminal was deleted. Pruned on every mutation and adoption.
    @ObservationIgnored var recentlyDeletedTerminalIDs: [UUID: Date] = [:]

    // Alert state for user feedback
    var alertMessage: String? = nil {
        didSet { if alertMessage == nil { alertRevealPath = nil } }
    }
    var alertIsError: Bool = false
    /// A file the current alert is about. When set, the alert offers Copy
    /// Path and Reveal in Finder beside OK. Cleared whenever the alert is, so
    /// a later plain alert can never inherit buttons for an earlier file.
    var alertRevealPath: String? = nil

    let themeStore = ThemeStore()

    let daemonClient: DaemonClient
    /// The app's own transcript reader. Constructed unconditionally — it costs
    /// nothing until a pane registers, and it stats no file until then.
    let transcriptSource = TranscriptSource()
    /// In-flight `AskUserQuestion` captures by terminal, mirrored from the
    /// daemon's `PendingPromptStore` over `.terminalPendingQuestionsChanged`.
    /// Merged into that terminal's session transcript so a question renders
    /// before its `tool_use` line reaches the JSONL — the job the daemon's
    /// `terminal.transcript` handler did before the app read transcripts
    /// itself. Mirrored, never derived: the daemon is the only writer.
    var pendingQuestions: [UUID: [PendingAskUserQuestion]] = [:]
    /// Last `TerminalPendingQuestionsDelta.revision` applied per terminal.
    ///
    /// The daemon publishes in two hops — mutate the store, then read it back
    /// and send — so two deltas for one terminal can reach the wire, and this
    /// `MainActor` hop, out of order; without ordering a late `set` would
    /// resurrect a question a `clear` already retracted. Bookkeeping, not UI
    /// state, so it stays out of Observation: a view that renders
    /// `pendingQuestions` must not also re-render on this.
    @ObservationIgnored var pendingQuestionRevisions: [UUID: UInt64] = [:]
    /// The daemon's Program Status Protocol (OSC 7501) snapshot per terminal,
    /// keyed by terminal id. Mirrored, never derived: seeded from
    /// `terminal.programStatusList` and kept current by
    /// `.terminalProgramStatusChanged`. Memory only — `title` and `msg` can
    /// carry content from the user's work.
    var programStatusSnapshots: [UUID: ProgramStatusSnapshot] = [:]
    /// Last `ProgramStatusSnapshot.revision` applied per terminal, so a late
    /// snapshot cannot overwrite a newer one. Bookkeeping, not UI state, so it
    /// stays out of Observation — same reasoning as `pendingQuestionRevisions`.
    @ObservationIgnored var programStatusRevisions: [UUID: UInt64] = [:]
    /// The latest OSC 7501 report forwarded per terminal, for a terminal the
    /// app caches, so `resendLastProgramStatusReports()` can forward it again
    /// when the daemon subscription reconnects. Memory only, never persisted.
    /// Bookkeeping, not UI state.
    @ObservationIgnored var lastForwardedProgramStatusReports: [UUID: TerminalProgramStatusReportParams] = [:]
    /// How `hydrateProgramStatus()` lists the daemon's snapshots — injectable
    /// for the same reason as `daemonCapabilitiesFetcher`, so tests can seed
    /// the mirror without a daemon.
    @ObservationIgnored lazy var programStatusListFetcher: @MainActor () async throws -> [ProgramStatusSnapshot] =
        { [daemonClient] in try await daemonClient.terminalProgramStatusList() }
    /// How `startSubscription()` opens the daemon's delta stream: calls
    /// `onConnected` once the daemon answers, which also means it has
    /// registered the subscription, `onDelta` for each delta, and returns when
    /// the stream ends (`DaemonClient.subscribe`). Injectable so tests can
    /// drive failed and successful connects, and say when the daemon registers
    /// the subscription, without a daemon. Main-actor isolated so a stub that
    /// answers without suspending keeps the whole subscribe chain on the main
    /// actor, where handing it back is all a test needs to drain it.
    @ObservationIgnored lazy var deltaSubscriber: @MainActor (
        _ onConnected: @escaping @Sendable () -> Void,
        _ onDelta: @escaping DaemonClient.DeltaHandler
    ) async -> Void = { [daemonClient] onConnected, onDelta in
        await daemonClient.subscribe(onDelta: onDelta, onConnected: onConnected)
    }
    /// Open Claude Code dialogs (`AskUserQuestion` pickers and tool permission
    /// prompts) by terminal, mirrored from the daemon's store over
    /// `.terminalPendingPromptsChanged`. Mirrored, never derived: the daemon
    /// is the only writer. Unrelated to `PendingPromptCoordinator`'s queued
    /// first messages.
    var pendingPrompts: [UUID: [PendingPromptPayload]] = [:]
    /// Last `TerminalPendingPromptsDelta.revision` applied per terminal, for
    /// the same out-of-order reason as `pendingQuestionRevisions`.
    @ObservationIgnored var pendingPromptRevisions: [UUID: UInt64] = [:]
    /// Prompt cards held on screen after their dialog closed, until the tool
    /// result reaches the transcript or a bounded timeout passes. Shared by
    /// the local and remote transcript panes; itself `@Observable`.
    @ObservationIgnored let promptCardRetention = PromptCardRetention()
    /// Sends prompt-card answers and keeps each card's draft and delivery
    /// state by prompt id. Itself `@Observable`. Lazy because its senders
    /// capture `self`; settable so tests install fake senders.
    ///
    /// Built by `makePromptAnswerController()` rather than inline: Swift
    /// checks a lazy property's initializer expression like a default
    /// argument, and one expression mixing `@MainActor` callbacks with
    /// closures that call the `DaemonClient` actor is refused as "both main
    /// actor-isolated and actor-isolated". A method body has one isolation.
    @ObservationIgnored lazy var promptAnswers: PromptAnswerController = makePromptAnswerController()

    private func makePromptAnswerController() -> PromptAnswerController {
        let daemonClient = self.daemonClient
        return PromptAnswerController(
            local: { terminalID, promptID, answer in
                try await daemonClient.promptAnswer(
                    terminalID: terminalID, promptID: promptID, answer: answer)
            },
            remote: { provider, sessionID, promptID, answer in
                try await daemonClient.remoteAnswer(
                    provider: provider, sessionID: sessionID, promptID: promptID, answer: answer)
            },
            onDelivered: { [weak self] prompt, summary in
                self?.promptCardRetention.markAnswered(prompt, summary: summary)
            },
            onRemoteDelivered: { [weak self] selection in
                self?.requestRemoteTranscriptSync(selection)
            })
    }
    /// Reports app-observed satisfied captures back to the daemon, which owns
    /// the store. The app is the party that parses the JSONL, so it is the one
    /// that sees a capture become satisfied and must say so. Lazy so an app
    /// that never opens a transcript pane never builds it.
    @ObservationIgnored lazy var askUserQuestionSatisfaction =
        AskUserQuestionSatisfactionReporter { [daemonClient] terminalID, toolUseIDs in
            try? await daemonClient.terminalAskUserQuestionSatisfied(
                terminalID: terminalID, toolUseIDs: toolUseIDs)
        }
    /// Drives `transcriptSource` at the cadence each registered pane declares.
    /// Lazy so the (equally inert) scheduler is not built for app launches that
    /// never open a transcript pane.
    @ObservationIgnored lazy var transcriptPollScheduler =
        TranscriptPollScheduler(source: transcriptSource)
    /// Feature flags fetched from the daemon at connect time. Nil until the
    /// first successful fetch. The app cannot derive these locally: it is
    /// launched via `open`, which drops shell env. Published so a Settings
    /// toggle re-renders after its setter refreshes it.
    var daemonCapabilities: DaemonCapabilitiesResult?
    /// Whether the daemon reports transcript streaming as on — the resolved
    /// `transcript_streaming_enabled` flag, which spawns sessions with the
    /// session mod's `transcript-stream` feature.
    ///
    /// `Config.transcriptStreamingDefault` until capabilities have been
    /// fetched: that is what every install that never touched the toggle
    /// resolves to, so a pane mounted before the first fetch keys its stream
    /// file the way the fetch will, and only an explicit off flips it.
    var transcriptStreamingEnabled: Bool {
        daemonCapabilities?.transcriptStreamingEnabled ?? Config.transcriptStreamingDefault
    }
    /// Whether question and permission prompts can be answered from the
    /// transcript, as the daemon reports it. `Config.transcriptPromptAnswerDefault`
    /// until capabilities have been fetched, the value an install that never
    /// chose resolves to. The daemon stays the authority: with the flag off it
    /// refuses an answer sent before the fetch corrected the card.
    var transcriptPromptAnswerEnabled: Bool {
        daemonCapabilities?.transcriptPromptAnswerEnabled ?? Config.transcriptPromptAnswerDefault
    }
    /// Whether composer drafts are saved and restored, as the daemon reports
    /// it. `Config.composerDraftDefault` until capabilities have been fetched.
    var composerDraftEnabled: Bool {
        daemonCapabilities?.composerDraftEnabled ?? Config.composerDraftDefault
    }
    /// Whether automatic parking holds composer drafts on, as the daemon
    /// reports it, which greys the Settings toggle. False until capabilities
    /// have been fetched.
    var composerDraftRequiredByAutoPark: Bool {
        daemonCapabilities?.composerDraftRequiredByAutoPark ?? false
    }
    /// The caption under the composer-draft toggle while automatic parking
    /// holds the feature on.
    static let composerDraftRequiredByAutoParkCaption = "On while auto-hibernation is on"
    /// Whether session usage is recorded, as the daemon reports it. False
    /// until capabilities have been fetched.
    var sessionModUsageEnabled: Bool {
        daemonCapabilities?.sessionModUsageEnabled ?? false
    }
    /// How `loadModelProfiles()` fetches its config-bearing response.
    /// Injectable because `DaemonClient` is concrete, matching the other
    /// settings seams below.
    @ObservationIgnored lazy var modelProfilesFetcher: @MainActor () async throws -> ModelProfileListResult =
        { [daemonClient] in try await daemonClient.listModelProfiles() }
    /// How `refreshDaemonCapabilities()` fetches — injectable because
    /// `DaemonClient` is concrete (no protocol), so state-level tests stub the
    /// RPC here. Production default asks the daemon; nil result = fetch failed.
    @ObservationIgnored lazy var daemonCapabilitiesFetcher: @MainActor () async -> DaemonCapabilitiesResult? =
        { [daemonClient] in try? await daemonClient.daemonCapabilities() }
    /// How `reviveConversationOnFreshBranch` asks the daemon to create the
    /// destination worktree and resume its selected session. Injectable so
    /// AppState tests can exercise the action without a live daemon.
    @ObservationIgnored lazy var freshConversationReviver:
        @MainActor (UUID, AgentSessionIdentity, Int?, Int?) async throws
            -> WorktreeReviveConversationFreshResult = { [daemonClient] worktreeID, identity, cols, rows in
                try await daemonClient.reviveConversationOnFreshBranch(
                    worktreeID: worktreeID,
                    identity: identity,
                    cols: cols,
                    rows: rows
                )
            }
    /// How `setAutoCloseSetupEnabled` persists the flag — injectable for the
    /// same reason as `daemonCapabilitiesFetcher` (`DaemonClient` is concrete,
    /// no protocol), so the Settings-toggle tests can exercise the success
    /// branch.
    @ObservationIgnored lazy var autoCloseSetupSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in try await daemonClient.setAutoCloseSetup(enabled: enabled) }
    /// How `setUpdateMode` persists the setting — injectable for the same
    /// reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var updateModeSetter: @MainActor (UpdateMode) async throws -> Void =
        { [daemonClient] mode in try await daemonClient.setUpdateMode(mode) }
    /// How `checkForUpdatesNow` asks the daemon to check — injectable for the
    /// same reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var updateCheckRunner: @MainActor () async throws -> UpdateStatus =
        { [daemonClient] in try await daemonClient.checkForUpdate() }
    /// How `setAutoTrustWorktrees` persists the flag — injectable for the
    /// same reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var autoTrustWorktreesSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in try await daemonClient.setAutoTrustWorktrees(enabled: enabled) }
    /// How `setGCCollectorEnabled` persists one opt-in GC collector's switch —
    /// injectable for the same reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var gcCollectorSetter: @MainActor (GCCollector, Bool) async throws -> Void =
        { [daemonClient] collector, enabled in
            let mapping = collector.mapping
            try await daemonClient.setGCCollectorEnabled(method: mapping.rpcMethod, params: mapping.params(enabled))
        }
    /// How `fetchConfig` reads the daemon's resolved `Config` — injectable so
    /// the config loaders are testable without a real daemon.
    @ObservationIgnored lazy var configFetcher: @MainActor () async throws -> Config =
        { [daemonClient] in try await daemonClient.getConfig() }
    /// How `setQueuedPromptEnabled` persists the queued-prompt soak flag —
    /// injectable for the same reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var queuedPromptFlagSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in try await daemonClient.setQueuedPrompt(enabled: enabled) }
    /// How `setSessionRestoreEnabled` persists the session restore flag —
    /// injectable for the same reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var sessionRestoreFlagSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in try await daemonClient.setSessionRestore(enabled: enabled) }
    /// How `setHolderClaimReconcileEnabled` persists the holder claim-reconcile
    /// soak flag — injectable for the same reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var holderClaimReconcileFlagSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in try await daemonClient.setHolderClaimReconcileEnabled(enabled) }
    /// How `sweepHolderClaims` sends `holder.reconcileClaims` — injectable for
    /// the same reason as `autoCloseSetupSetter`, so the sweep's cadence and its
    /// answers are testable without a daemon.
    @ObservationIgnored
    lazy var holderClaimSweepSender:
        @MainActor (HolderReconcileClaimsParams) async throws -> HolderReconcileClaimsResult =
        { [daemonClient] params in
            try await daemonClient.reconcileHolderClaims(
                held: params.held, throughSeq: params.throughSeq, appPID: params.appPID)
        }
    /// How `hibernateTerminals` reaches the daemon — injectable so the batch
    /// and its failure alert are testable without a daemon.
    @ObservationIgnored
    lazy var terminalHibernateSender: @MainActor (UUID) async throws -> Void =
        { [daemonClient] terminalID in
            try await daemonClient.terminalHibernate(terminalID: terminalID)
        }
    /// How `wakeTerminalOutcome` reaches the daemon — injectable for the same
    /// reason as `autoCloseSetupSetter`, so the wake's prompt plumbing and its
    /// failure branches are testable without a running daemon.
    @ObservationIgnored
    lazy var terminalWakeSender:
        @MainActor (UUID, Int?, Int?, Bool, String?) async throws -> Void =
        { [daemonClient] terminalID, cols, rows, fallback, prompt in
            try await daemonClient.terminalWake(
                terminalID: terminalID, cols: cols, rows: rows,
                fallbackToDefaultProfile: fallback, prompt: prompt)
        }
    /// How `swapTerminalProfile` reaches the daemon — injectable for the same
    /// reason as `autoCloseSetupSetter`, so the switching record's lifetime is
    /// testable across both the reply and the error without a running daemon.
    @ObservationIgnored
    lazy var terminalProfileSwapper:
        @MainActor (UUID, UUID?, TerminalSwapMode, Int?, Int?) async throws -> Terminal =
        { [daemonClient] terminalID, newProfileID, mode, cols, rows in
            try await daemonClient.swapTerminalProfile(
                terminalID: terminalID, newProfileID: newProfileID,
                mode: mode, cols: cols, rows: rows)
        }
    /// How the transport-migration actions reach the daemon — injectable for the
    /// same reason as `terminalProfileSwapper`: the veil's lifetime and the
    /// result's presentation are testable without a running daemon.
    ///
    /// One session per call, never the daemon's `--all`: the app's fleet run is
    /// composed from this, so a long run cannot outrun the receive deadline and
    /// every row gets its own veil (`migrateAllTerminalsToHolder`).
    @ObservationIgnored
    lazy var terminalTransportMigrator:
        @MainActor (UUID) async throws -> TerminalMigrateTransportResult =
        { [daemonClient] terminalID in
            try await daemonClient.migrateTerminalTransport(terminalID: terminalID)
        }
    /// Clock for the bounded wait that holds a transport-move veil until the
    /// migrated row is adopted (see `awaitTransportMoveAdoption`).
    @ObservationIgnored var transportMoveClock: any Clock<Duration> = ContinuousClock()
    /// How the composer's wake reaches the daemon — the result-returning sibling
    /// of `terminalWakeSender`, injectable for the same reason, so the wake's
    /// three replies are statable in a test without a running daemon.
    @ObservationIgnored
    lazy var composerWakeSender:
        @MainActor (UUID, Int?, Int?, String) async throws -> TerminalWakeResult =
        { [daemonClient] terminalID, cols, rows, prompt in
            try await daemonClient.terminalWakeReporting(
                terminalID: terminalID, cols: cols, rows: rows, prompt: prompt)
        }
    /// How the composer's completion inventory is fetched — injectable for the
    /// same reason as `composerWakeSender`, so a mounted composer can open its
    /// menu with real rows in a test, with no daemon on the other end of the
    /// socket.
    @ObservationIgnored
    lazy var composerCompletionsFetcher:
        @MainActor (UUID) async throws -> TerminalCompletionsResult =
        { [daemonClient] terminalID in
            try await daemonClient.terminalCompletions(terminalID: terminalID)
        }
    /// How a remote transcript pane runs `remote.transcriptSync` — injectable
    /// so the pane can be driven in a test with no daemon.
    @ObservationIgnored
    lazy var remoteTranscriptSyncer:
        @MainActor (RemoteSessionSelection) async throws -> RemoteTranscriptSyncResult =
        { [daemonClient] selection in
            try await daemonClient.remoteTranscriptSync(
                provider: selection.provider, sessionID: selection.sessionID)
        }
    /// How a remote transcript pane runs `remote.transcriptLoadEarlier` —
    /// injectable for the same reason as `remoteTranscriptSyncer`.
    @ObservationIgnored
    lazy var remoteTranscriptEarlierLoader:
        @MainActor (RemoteSessionSelection) async throws -> RemoteTranscriptLoadEarlierResult =
        { [daemonClient] selection in
            try await daemonClient.remoteTranscriptLoadEarlier(
                provider: selection.provider, sessionID: selection.sessionID)
        }
    /// How `setTranscriptStreamingEnabled` persists the streaming gate —
    /// injectable for the same reason as `autoCloseSetupSetter`.
    @ObservationIgnored
    lazy var transcriptStreamingFlagSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in
            try await daemonClient.setTranscriptStreamingEnabled(enabled: enabled)
        }
    /// How `setProfileBalancingEnabled` persists the profile-balancing soak flag —
    /// injectable for the same reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var profileBalancingFlagSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in try await daemonClient.setProfileBalancing(enabled: enabled) }
    /// How `setProfilePoolOptOut` persists a profile's pool opt-out —
    /// injectable for the same reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var profilePoolOptOutSetter: @MainActor (UUID, Bool) async throws -> Void =
        { [daemonClient] profileID, optOut in try await daemonClient.setProfilePoolOptOut(id: profileID, optOut: optOut) }
    /// How `setPRPollScheduleEnabled` persists the schedule-based PR polling
    /// gate — injectable for the same reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var prPollScheduleFlagSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in try await daemonClient.setPRPollSchedule(enabled: enabled) }
    /// Carries OSC 7501 reports an attached panel read off a holder pty to the
    /// daemon, one at a time and in order — see `forwardProgramStatusReport`.
    /// Replaceable for the same reason as `autoCloseSetupSetter`, so a test can
    /// record what would have been sent without a daemon.
    @ObservationIgnored lazy var programStatusForwarder: ProgramStatusForwarder =
        ProgramStatusForwarder(send: { [daemonClient] params in
            try? await daemonClient.terminalProgramStatusReport(
                terminalID: params.terminalID, incarnationID: params.incarnationID,
                payload: params.payload, observedAt: params.observedAt)
        })
    /// How `setTranscriptPromptAnswerEnabled` persists the transcript
    /// prompt-answer gate — injectable for the same reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var transcriptPromptAnswerFlagSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in try await daemonClient.setTranscriptPromptAnswer(enabled: enabled) }
    /// How `setComposerDraftEnabled` persists the composer draft gate —
    /// injectable for the same reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var composerDraftFlagSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in try await daemonClient.setComposerDraft(enabled: enabled) }
    /// How `setSessionModUsageEnabled` persists the session usage gate —
    /// injectable for the same reason as `autoCloseSetupSetter`.
    @ObservationIgnored lazy var sessionModUsageFlagSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in try await daemonClient.setSessionModUsage(enabled: enabled) }
    /// How `setRemoteTranscriptLiveSyncEnabled` persists the live remote
    /// transcript sync gate — injectable for the same reason as
    /// `autoCloseSetupSetter`.
    @ObservationIgnored lazy var remoteTranscriptLiveSyncFlagSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in try await daemonClient.setRemoteTranscriptLiveSync(enabled: enabled) }
    /// How `setClaudeCloudEnabled` persists the Claude cloud gate — injectable
    /// for the same reason as `autoCloseSetupSetter`, so the Settings toggle's
    /// success and failure branches are testable without a real daemon.
    @ObservationIgnored lazy var claudeCloudFlagSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in try await daemonClient.setClaudeCloud(enabled: enabled) }
    /// The worktree a queued prompt is being composed for, driving
    /// `ContentView`'s `.sheet(item:)`. Non-nil only while the modal is up, and
    /// only ever set when the daemon reports `queuedPromptEnabled`
    /// (design 2026-08-10). Setting it to nil is what Escape does — and parks
    /// nothing.
    ///
    /// Never assigned directly by a creation path: `presentQueuedPrompt` owns
    /// it, so a second Cmd+N cannot replace a modal the operator is typing in.
    /// The observer is on the *property* rather than on a dismissal method
    /// because `.sheet(item:)` writes the nil itself when the sheet closes —
    /// submit, Cancel and Escape all arrive that way and none of them can be
    /// asked to call something first.
    var queuedPromptTarget: QueuedPromptTarget? {
        didSet {
            if let closed = oldValue, closed !== queuedPromptTarget {
                composerTargetsByWorktreeID = composerTargetsByWorktreeID.filter { $0.value !== closed }
            }
            if queuedPromptTarget == nil { advanceQueuedPromptBacklog() }
        }
    }
    /// Creation targets waiting for the presented modal to close, oldest first.
    ///
    /// Two rapid Cmd+N presses create two worktrees, and each deserves its own
    /// first message. Replacing `queuedPromptTarget` in place would orphan the
    /// first — `.sheet(item:)` swapping a live item is unreliable on macOS, so
    /// the operator can be left typing into a modal bound to the *previous*
    /// target. They queue instead.
    @ObservationIgnored var queuedPromptBacklog: [QueuedPromptTarget] = []
    /// Composers on screen or queued, keyed by their daemon worktree ID once
    /// `worktree.create` has returned it. `git worktree add` runs after that
    /// return, so its failure arrives later as a
    /// `.worktreeArchived(creationFailed: true)` delta, and this is how the
    /// delta finds the composer whose draft would otherwise go with the row.
    /// An entry leaves when its composer closes and on any archive of its row.
    @ObservationIgnored var composerTargetsByWorktreeID: [UUID: QueuedPromptTarget] = [:]
    /// The parked prompt being read back, sharing `ContentView`'s single
    /// prompt `.sheet(item:)` with the compose modal. A prompt that could not
    /// be delivered stays in the `worktree.pending_prompt` column; this is how
    /// the operator gets it back (design 2026-08-10, "Undeliverable prompts").
    ///
    /// Closing it frees the shared sheet slot, so a creation that queued behind
    /// it can open — the same observer `queuedPromptTarget` carries, for the
    /// same reason.
    var parkedPromptReadback: ParkedPromptReadback? {
        didSet {
            if parkedPromptReadback == nil { advanceQueuedPromptBacklog() }
        }
    }
    /// True while a Deliver-now RPC is outstanding, disabling the button.
    /// Parking is not idempotent from the agent's point of view — a second
    /// click parks the same text again, and the daemon delivers what it is
    /// told, so the operator's message arrives twice.
    var parkedPromptDeliveryInFlight = false
    /// How the read-back's Copy button reaches the pasteboard. Injectable so
    /// tests never write to the developer's real pasteboard.
    @ObservationIgnored lazy var pasteboardWriter: @MainActor (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    /// How `createWorktree` dispatches `worktree.create` — injectable for the
    /// same reason as `daemonCapabilitiesFetcher` (`DaemonClient` is concrete,
    /// no protocol), so the queued-prompt tests can pin the RPC ordering
    /// without a live daemon.
    @ObservationIgnored lazy var worktreeCreator: @MainActor (WorktreeCreateRequest) async throws -> Worktree =
        { [daemonClient] request in
            try await daemonClient.createWorktree(
                repoID: request.repoID,
                branch: request.branch,
                displayName: request.displayName,
                cols: request.cols,
                rows: request.rows,
                parentWorktreeID: request.parentWorktreeID,
                useExistingBranch: request.useExistingBranch,
                profileID: request.profileID,
                model: request.model,
                primaryAgentPreference: request.primaryAgentPreference,
                prNumber: request.prNumber,
                checkoutPRHead: request.checkoutPRHead
            )
        }
    /// Where a first message that never reached its worktree is written —
    /// `UnsentPromptFile` under `~/tbd/repos/<repoID>/unsent-prompts/`.
    /// Returns the path written. Injectable so tests never write under the
    /// process-global `TBD_HOME`, and can make the write fail.
    @ObservationIgnored lazy var unsentPromptWriter:
        @MainActor (_ repoID: UUID, _ worktreeName: String, _ text: String) throws -> String =
            { repoID, worktreeName, text in
                try UnsentPromptFile.write(
                    text: text,
                    worktreeName: worktreeName,
                    directory: TBDConstants.unsentPromptsDir(repoID: repoID),
                    date: Date())
            }
    /// How `submitQueuedPrompt` parks the composed text — injectable for the
    /// same reason as `worktreeCreator`.
    /// A `nil` text unparks — the daemon clears the column and disarms any
    /// wait — which is how the composer's Discard reaches the store without a
    /// verb of its own.
    @ObservationIgnored lazy var pendingPromptSetter:
        @MainActor (UUID, String?, Bool) async throws -> WorktreeSetPendingPromptResult =
            { [daemonClient] worktreeID, text, submit in
                try await daemonClient.setPendingPrompt(
                    worktreeID: worktreeID, text: text, submit: submit)
            }
    /// Where a note's content file lives. Injectable for the same reason
    /// `NoteStore` takes `notesDir` — so a test can round-trip a real file
    /// without depending on the process-global `TBD_HOME`, which
    /// concurrently-running suites mutate (see `Tests/CLAUDE.md`).
    @ObservationIgnored lazy var noteContentPathResolver: @MainActor (UUID, UUID) -> String =
        { worktreeID, noteID in
            TBDConstants.noteContentPath(worktreeID: worktreeID, noteID: noteID)
        }
    /// How the legacy-column fallback fetches a note's text when its content
    /// file is missing (`noteContent`). Injectable for the same reason as
    /// `prBindingsFetcher` — `DaemonClient` is concrete, no protocol.
    @ObservationIgnored lazy var noteLegacyContentFetcher: @MainActor (UUID) async throws -> String =
        { [daemonClient] noteID in try await daemonClient.getNote(noteID: noteID).content }
    /// How a non-empty save writes a note's content file
    /// (`saveNoteContent`): given the text and the file's path, off the main
    /// thread, throwing on failure. Injectable so a test can hold a write in
    /// flight.
    @ObservationIgnored lazy var noteContentWriter: @MainActor (String, String) async throws -> Void =
        { content, path in
            try await Task.detached(priority: .userInitiated) {
                try NotesFileStore().writeOrThrow(content, to: path)
            }.value
        }
    /// How an emptying save is handed back to the daemon, which deletes the
    /// content file and clears the legacy column together. Injectable so a
    /// test can prove that ordinary (non-empty) saves never reach it.
    @ObservationIgnored lazy var noteEmptier: @MainActor (UUID) async throws -> Note =
        { [daemonClient] noteID in try await daemonClient.updateNote(noteID: noteID, content: "") }
    /// How a note's new title reaches the daemon (`renameNote`).
    /// Injectable so a test can drive a rename that persists and one that
    /// fails, without a daemon.
    @ObservationIgnored lazy var noteTitleUpdater: @MainActor (UUID, String) async throws -> Note =
        { [daemonClient] noteID, title in try await daemonClient.updateNote(noteID: noteID, title: title) }
    /// How a note's row is deleted on the daemon (`deleteNote`). Injectable so
    /// a test can tell the closes that delete a note from the ones that keep
    /// it.
    @ObservationIgnored lazy var noteDeleter: @MainActor (UUID) async throws -> Void =
        { [daemonClient] noteID in try await daemonClient.deleteNote(noteID: noteID) }
    /// How a note is created in a worktree on the daemon (`createNote`),
    /// given the worktree and the title to create it with, or nil for the
    /// daemon's default. Injectable so a test can drive the Notes toggle's
    /// create without a daemon.
    @ObservationIgnored lazy var noteCreator: @MainActor (UUID, String?) async throws -> Note =
        { [daemonClient] worktreeID, title in
            try await daemonClient.createNote(worktreeID: worktreeID, title: title) }
    /// Asks the user to confirm closing a note's side-panel tab, or the Notes
    /// pill's Delete Note…, when the note has content — either hard-deletes
    /// the note row (`closeSidePanel`, `deleteNoteAsking` → `deleteNote`). Injectable so tests can exercise both branches without
    /// a real modal NSAlert.
    ///
    /// Takes the content-file path rather than deriving one: the alert
    /// advertises where the text is kept, and `noteContentPathResolver` is the
    /// single answer to that question — so the caller resolves it once and the
    /// advertised path cannot disagree with the written one.
    @ObservationIgnored lazy var noteCloseConfirmer: @MainActor (NoteSummary, String) -> Bool = { note, contentPath in
        let filePath = contentPath
            .replacingOccurrences(of: NSHomeDirectory(), with: "~")
        let alert = NSAlert()
        alert.alertStyle = .warning
        // Worded for both places that ask: a note tab's ×, which closes the
        // tab, and the Notes pill's Delete Note…, which may have no tab.
        alert.messageText = "Delete note \u{201C}\(note.title)\u{201D}?"
        alert.informativeText = "This removes the note from TBD. Its contents are kept on disk at \(filePath)."
        alert.addButton(withTitle: "Delete Note")
        alert.addButton(withTitle: "Cancel")
        // HIG: destructive action shouldn't be the Return-key default (same
        // pattern as LegacyHooksCoordinator's migrate dialog).
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"
        return alert.runModal() == .alertFirstButtonReturn
    }
    /// How `refreshPRBindings` fetches the whole fleet's PR bindings —
    /// injectable for the same reason as `daemonCapabilitiesFetcher`
    /// (`DaemonClient` is concrete, no protocol), so a poll can be driven
    /// without a daemon.
    @ObservationIgnored lazy var prBindingsFetcher: @MainActor () async throws -> PRBindingsAllResult =
        { [daemonClient] in try await daemonClient.listAllPRBindings() }
    @ObservationIgnored lazy var devServerListFetcher: @MainActor (UUID, Bool) async throws -> DevServerListResult =
        { [daemonClient] id, runStatus in
            try await daemonClient.listDevServers(worktreeID: id, runStatusCommands: runStatus) }
    @ObservationIgnored lazy var devServerSummaryFetcher: @MainActor () async throws -> DevServerSummaryResult =
        { [daemonClient] in try await daemonClient.devServerSummary() }
    /// The phone control RPCs, behind a protocol so tests drive them without
    /// a daemon.
    @ObservationIgnored lazy var phoneClient: any PhoneControlClient = daemonClient
    /// Opens the Settings window. The main window's root view replaces this
    /// with the `\.openSettings` action on appear. Until then it only logs:
    /// since macOS 14 SwiftUI ignores the `showSettingsWindow:` selector for a
    /// `Settings` scene, so sending it could never open anything. Tests
    /// replace this to see that it was asked.
    @ObservationIgnored var settingsWindowOpener: @MainActor () -> Void = {
        logger.notice("Settings opener not installed yet; ignoring request to open Settings")
    }
    @ObservationIgnored lazy var devServerActionSender: @MainActor (DevServerAction, UUID, [String]) async throws -> DevServerActionResult =
        { [daemonClient] action, id, names in
            switch action {
            case .start: return try await daemonClient.startDevServers(worktreeID: id, names: names)
            case .stop: return try await daemonClient.stopDevServers(worktreeID: id, names: names)
            }
        }
    /// "Show last output" routes through these two, so tests can see which
    /// one a server's state chose without a daemon or a window.
    @ObservationIgnored lazy var devServerLastOutputOpener: @MainActor (UUID, UUID) async -> Void =
        { [weak self] worktreeID, entryID in
            await self?.openClosedTerminalEntry(worktreeID: worktreeID, entryID: entryID) }
    @ObservationIgnored lazy var devServerTabFocuser: @MainActor (UUID, UUID) -> Void =
        { [weak self] worktreeID, terminalID in
            self?.focusDevServerTab(worktreeID: worktreeID, terminalID: terminalID) }
    /// How `detachPR` untracks one PR — injectable for the same reason as
    /// `prBindingsFetcher`, so the status bar's untrack gesture and each of its
    /// outcomes can be driven without a daemon.
    @ObservationIgnored lazy var prDetacher: @MainActor (UUID, String?, Int) async throws -> PRDetachResult =
        { [daemonClient] worktreeID, url, number in
            try await daemonClient.detachPR(worktreeID: worktreeID, url: url, number: number)
        }
    /// How `loadTabStates` fetches a worktree's persisted tab order / labels /
    /// active tab — injectable for the same reason as `daemonCapabilitiesFetcher`
    /// (`DaemonClient` is concrete, no protocol), so hydration tests can drive
    /// the sequence of responses without a daemon.
    @ObservationIgnored lazy var tabStatesFetcher: @MainActor (UUID) async throws -> TabListResponse =
        { [daemonClient] worktreeID in try await daemonClient.listTabs(worktreeID: worktreeID) }
    /// How the app fetches a worktree's daemon-owned panel surfaces
    /// (`panel.get`, every tab) — injectable for the same reason as
    /// `daemonCapabilitiesFetcher` (`DaemonClient` is concrete, no protocol),
    /// so tests can drive the replies without a real daemon.
    @ObservationIgnored lazy var panelGetFetcher: @MainActor (UUID) async throws -> PanelGetResult =
        { [daemonClient] worktreeID in try await daemonClient.panelGet(worktreeID: worktreeID) }
    /// How the app sends one panel operation (`panel.apply`) — injectable for
    /// the same reason as `panelGetFetcher`, so tests can record envelopes and
    /// script replies or failures.
    @ObservationIgnored lazy var panelApplyTrigger: @MainActor (PanelOperationEnvelope) async throws -> PanelApplyResult =
        { [daemonClient] envelope in try await daemonClient.panelApply(envelope) }
    /// How the app sends a worktree's workspace tabs to the daemon
    /// (`panel.syncTabs`) — injectable for the same reason as
    /// `panelGetFetcher`, so tests can count syncs without a real daemon.
    @ObservationIgnored lazy var panelSyncTrigger: @MainActor (PanelSyncTabsParams) async throws -> PanelSyncTabsResult =
        { [daemonClient] params in try await daemonClient.panelSyncTabs(params) }
    /// How `refreshRepos()` fetches the repo list — injectable for the same
    /// reason as `remoteProvidersFetcher`, so tests can prove a failed fetch
    /// prunes no remembered sidebar group.
    @ObservationIgnored lazy var reposFetcher: @MainActor () async throws -> [Repo] =
        { [daemonClient] in try await daemonClient.listRepos() }
    /// How `removeRepo` asks the daemon to remove a repo (`id`, `force`) —
    /// injectable so tests can drive the removal without a daemon.
    @ObservationIgnored lazy var repoRemover: @MainActor (UUID, Bool) async throws -> Void =
        { [daemonClient] id, force in try await daemonClient.removeRepo(repoID: id, force: force) }
    /// How the registry filter's toggle and its one-time copy send
    /// `repo.setRegistryRemoteHidden` (`id`, `hidden`) — injectable so a
    /// test decides when the call returns and whether it fails.
    @ObservationIgnored lazy var registryRemoteHiddenSender: @MainActor (UUID, Bool) async throws -> Void =
        { [daemonClient] id, hidden in try await daemonClient.setRepoRegistryRemoteHidden(id: id, hidden: hidden) }
    /// How `refreshWorktrees(repoID:)` fetches the non-archived worktree
    /// list — injectable for the same reason as `reposFetcher`, so tests can
    /// drive the list merge without a real daemon.
    @ObservationIgnored lazy var worktreesFetcher: @MainActor (UUID?) async throws -> [Worktree] =
        { [daemonClient] repoID in
            try await daemonClient.listWorktrees(repoID: repoID, excludeArchived: true)
        }
    /// How `refreshWorktrees(repoID:)` fetches every terminal — injectable for
    /// the same reason as `worktreesFetcher`, so a test can see the terminal
    /// half of a poll apply without a real daemon.
    @ObservationIgnored lazy var terminalsListFetcher: @MainActor () async throws -> [TBDShared.Terminal] =
        { [daemonClient] in try await daemonClient.listTerminals() }
    /// How `moveWorktrees` sends `worktree.moveMany` — injectable for the same
    /// reason as `terminalHibernateSender`, so a test decides when the RPC
    /// returns and can drive the overlay, the fence and the failure restore
    /// without a daemon.
    @ObservationIgnored
    lazy var worktreeMoveManySender: @MainActor (WorktreeMoveManyParams) async throws -> Void =
        { [daemonClient] params in
            try await daemonClient.moveWorktrees(params)
        }
    /// How `archiveWorktree(id:)` and a selection's bulk run send
    /// `worktree.archive` — injectable for the same reason as
    /// `worktreeMoveManySender`, so tests can count archive calls and script
    /// refusals without a daemon. `moveNestedUp` asks the daemon to move the
    /// row's direct nested worktrees into its place after the guards that
    /// refuse the row before it changes anything; a later failure, including
    /// a Closed Terminals mark that cannot be written, leaves them moved and
    /// the row active. Only the single-row archive ever sets it.
    @ObservationIgnored
    lazy var worktreeArchiver: @MainActor (
        _ id: UUID, _ force: Bool, _ discardUncommittedChanges: Bool, _ moveNestedUp: Bool
    ) async throws -> Void =
        { [daemonClient] id, force, discardUncommittedChanges, moveNestedUp in
            try await daemonClient.archiveWorktree(
                id: id, force: force, discardUncommittedChanges: discardUncommittedChanges,
                moveNestedUp: moveNestedUp)
        }
    /// How the archive shortcut asks what to do with a row's nested
    /// worktrees (`archiveSelectedWorktree()`) — injectable so a test picks
    /// the answer without a modal. Production runs an `NSAlert` with one
    /// button per choice, in order: the first takes Return, and AppKit gives
    /// the button titled "Cancel" Escape.
    @ObservationIgnored
    lazy var nestedArchiveChooser: @MainActor (NestedArchive.Alert) -> NestedArchive.Choice = { prompt in
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = prompt.title
        alert.informativeText = prompt.body
        for choice in prompt.choices {
            alert.addButton(withTitle: prompt.buttonTitle(choice))
        }
        let index = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return prompt.choices.indices.contains(index) ? prompt.choices[index] : .cancel
    }
    /// How `archiveScratch(id:)` sends `scratch.archive` — injectable for the
    /// same reason as `worktreeArchiver`.
    @ObservationIgnored lazy var scratchArchiver: @MainActor (UUID) async throws -> Void =
        { [daemonClient] id in try await daemonClient.archiveScratch(worktreeID: id) }
    /// How `deleteTerminal` sends `terminal.delete` — injectable for the same
    /// reason as `worktreeArchiver`, so a test can hold a tab close's deletes
    /// and script the daemon keeping a terminal.
    @ObservationIgnored lazy var terminalDeleter: @MainActor (UUID) async throws -> Void =
        { [daemonClient] terminalID in try await daemonClient.deleteTerminal(terminalID: terminalID) }
    /// How `deleteTerminal` reads one worktree's terminals back after the
    /// daemon answered a `terminal.delete` with an error, to tell a refusal
    /// from a delete that failed after the row was gone — injectable for the
    /// same reason as `terminalDeleter`.
    @ObservationIgnored lazy var worktreeTerminalsFetcher: @MainActor (UUID) async throws -> [TBDShared.Terminal] =
        { [daemonClient] worktreeID in try await daemonClient.listTerminals(worktreeID: worktreeID) }
    /// How a tab's label override reaches the daemon (`tab.setLabel`): a
    /// rename, and the label a closed tab's terminal takes back when the
    /// daemon keeps it — injectable for the same reason as `terminalDeleter`,
    /// so a test can see which labels were persisted.
    @ObservationIgnored lazy var tabLabelSetter: @MainActor (
        _ tabID: UUID, _ worktreeID: UUID, _ label: String?
    ) async throws -> Void =
        { [daemonClient] tabID, worktreeID, label in
            try await daemonClient.setTabLabel(tabID: tabID, worktreeID: worktreeID, label: label)
        }
    /// How `refreshArchivedScratch()` lists the archived scratch spaces —
    /// injectable for the same reason as `worktreesFetcher`, so a test can
    /// tell whether an archive asked for the refresh.
    @ObservationIgnored lazy var archivedScratchFetcher: @MainActor () async throws -> [Worktree] =
        { [daemonClient] in
            try await daemonClient.listWorktrees(status: .archived, scratchOnly: true)
        }
    /// How `refreshRemote()` fetches the provider roster — injectable for the
    /// same reason as `daemonCapabilitiesFetcher` (`DaemonClient` is concrete,
    /// no protocol), so tests can exercise the disabled-refusal and
    /// genuine-error branches without a real daemon.
    @ObservationIgnored lazy var remoteProvidersFetcher: @MainActor () async throws -> RemoteProvidersResult =
        { [daemonClient] in try await daemonClient.remoteProviders() }
    /// How `refreshRemote()` fetches the session mirror — injectable for the
    /// same reason as `remoteProvidersFetcher`.
    @ObservationIgnored lazy var remoteSessionsFetcher: @MainActor () async throws -> RemoteSessionsResult =
        { [daemonClient] in try await daemonClient.remoteSessions() }
    /// How `refreshRemote()` fetches the retained-transcript receipts —
    /// injectable for the same reason as `remoteProvidersFetcher`.
    @ObservationIgnored lazy var retainedTranscriptsFetcher: @MainActor () async throws -> [RetainedTranscript] =
        { [daemonClient] in try await daemonClient.remoteRetainedList() }
    /// How `pushRemoteRenameIfSupported` pushes a rename to the provider —
    /// injectable for the same reason as `remoteProvidersFetcher` (`DaemonClient`
    /// is concrete, no protocol), so tests can assert whether it fires per
    /// capability without a real daemon.
    @ObservationIgnored lazy var remoteRenamePusher: @MainActor (String, String, String) async throws -> Void =
        { [daemonClient] provider, sessionID, title in
            try await daemonClient.remoteRename(provider: provider, sessionID: sessionID, title: title)
        }
    /// How `setRemoteBackendsEnabled` persists the remote-backends master
    /// switch — injectable for the same reason as `autoCloseSetupSetter`
    /// (`DaemonClient` is concrete, no protocol), so the Settings toggle
    /// tests can exercise the success branch without a real daemon.
    @ObservationIgnored lazy var remoteBackendsSetter: @MainActor (Bool) async throws -> Void =
        { [daemonClient] enabled in try await daemonClient.setRemoteBackends(enabled: enabled) }
    /// How `setRemoteSessionPinned` pins/unpins a remote session for the
    /// sidebar dock — injectable for the same reason as `remoteRenamePusher`,
    /// so the pin action's success and failure branches are testable without
    /// a real daemon.
    @ObservationIgnored lazy var remoteSessionPinSetter: @MainActor (String, String, Bool) async throws -> Void =
        { [daemonClient] provider, sessionID, pinned in
            try await daemonClient.setRemoteSessionPin(
                provider: provider, sessionID: sessionID, pinned: pinned)
        }

    /// How `deleteRemoteSession` destroys a provider session — injectable for
    /// the same reason as `remoteSessionPinSetter` (`DaemonClient` is concrete,
    /// no protocol), so both outcomes of a delete are testable without a real
    /// daemon and without anything actually being destroyed. Arguments are
    /// `(provider, sessionID, retain)`.
    @ObservationIgnored lazy var remoteSessionDeleter: @MainActor (String, String, Bool) async throws -> RemoteDeleteResult =
        { [daemonClient] provider, sessionID, retain in
            try await daemonClient.remoteDelete(
                provider: provider, sessionID: sessionID, retain: retain)
        }

    /// How `deleteRemoteSession` asks the user before destroying something.
    /// A seam rather than a direct `NSAlert` call for two reasons: the success
    /// path is otherwise untestable, and a headless test that reached
    /// `runModal()` would not fail — it would hang the whole suite waiting for
    /// a click nobody is there to make. Returns whether the user confirmed;
    /// a state that has gone away confirms nothing.
    @ObservationIgnored lazy var remoteDeleteConfirmer: @MainActor (String) -> Bool =
        { [weak self] message in self?.confirmRemoteDelete(message: message) ?? false }

    /// How `createRemoteLane` starts a provider session — injectable for the
    /// same reason as `remoteRenamePusher` (`DaemonClient` is concrete, no
    /// protocol), so the optimistic-placeholder paths are testable without a
    /// real daemon (tests must never touch `~/tbd`).
    @ObservationIgnored lazy var remoteSessionCreator: @MainActor (String, String, UUID?) async throws -> RemoteSessionPayload =
        { [daemonClient] provider, paramsJSON, parentWorktreeID in
            try await daemonClient.remoteCreate(
                provider: provider, paramsJSON: paramsJSON, parentWorktreeID: parentWorktreeID)
        }
    /// How `createRemoteLane` re-reads the worktree list once `remote.create`
    /// has answered. A plain refresh in production; a seam because a test that
    /// exercises the placeholder swap must be able to decide whether the
    /// adopted row shows up, without a daemon to adopt anything.
    @ObservationIgnored lazy var remoteLaneRowsRefresher: @MainActor () async -> Void =
        { [weak self] in await self?.refreshWorktrees() }

    /// How `reportRemoteAttachExit` tells the daemon an app-spawned `attach`
    /// exited — injectable for the same reason as `remoteSessionPinSetter`
    /// (`DaemonClient` is concrete, no protocol), so the auth-exit routing
    /// tests can assert the report fires without a real daemon (tests must
    /// never touch `~/tbd`).
    @ObservationIgnored lazy var remoteAttachExitReporter: @MainActor (String, String, Int32) async throws -> Void =
        { [daemonClient] provider, sessionID, exitCode in
            try await daemonClient.reportRemoteAttachExit(
                provider: provider, sessionID: sessionID, exitCode: exitCode)
        }

    /// Best-effort re-fetch of `daemonCapabilities` (R7-minor). Used by the
    /// `.modelProfilesChanged` delta handler so a flag toggled from ANOTHER
    /// client propagates here without waiting for a reconnect. Keeps the last
    /// known value on failure: the delta fires for many config changes, and a
    /// transient RPC hiccup must not nil out good capabilities.
    func refreshDaemonCapabilities() async {
        if let capabilities = await daemonCapabilitiesFetcher() {
            daemonCapabilities = capabilities
        }
    }

    /// The capability fetch `connectAndLoadInitialState` makes before its
    /// first `refreshAll`. Keeps the last known value on failure, as
    /// `refreshDaemonCapabilities` does: a transient hiccup at connect must
    /// not switch every capability flag off for the session. A failure with
    /// nothing to keep is retried on the poll
    /// (`retryDaemonCapabilitiesIfMissing`).
    func fetchDaemonCapabilitiesAtConnect() async {
        guard let capabilities = await daemonCapabilitiesFetcher() else {
            logger.warning("Daemon capabilities fetch failed at connect; keeping the last known value")
            return
        }
        daemonCapabilities = capabilities
    }

    /// Run on each poll cycle: while the app is connected and holds no
    /// capabilities, because every fetch so far failed, fetch them again.
    /// Without this a failed connect-time fetch would leave every capability
    /// flag reading off until some later `.modelProfilesChanged`.
    func retryDaemonCapabilitiesIfMissing() async {
        guard isConnected, daemonCapabilities == nil else { return }
        await refreshDaemonCapabilities()
    }
    @ObservationIgnored lazy var cliInstallerCoordinator = CLIInstallerCoordinator(daemonClient: daemonClient, userDefaults: userDefaults)
    @ObservationIgnored lazy var legacyHooksCoordinator = LegacyHooksCoordinator(daemonClient: daemonClient, userDefaults: userDefaults)
    @ObservationIgnored private var pollTimer: Timer?
    @ObservationIgnored private var pollCycle = 0
    /// True while a poll refresh cycle (the list RPCs) is running. The 2s poll
    /// timer skips its refresh when this is set, so overlapping cycles can't
    /// stack into an RPC storm when the daemon is slow (Layer A guard).
    @ObservationIgnored private var pollCycleInFlight = false
    /// Count of poll ticks skipped because a previous cycle was still in flight.
    /// Storm indicator for observability and tests.
    @ObservationIgnored private(set) var skippedPollCycles = 0
    /// True while a holder claim sweep waits on the daemon. A sweep is skipped
    /// while it is set, so a stalled daemon never collects one more open
    /// connection per tick.
    @ObservationIgnored private(set) var holderClaimSweepInFlight = false
    /// Set when the daemon answered `holder.reconcileClaims` with "unknown
    /// method", as a daemon older than the RPC does. Sweeps stop until the next
    /// connect or the next state subscription starts, either of which may
    /// reach a newer daemon.
    @ObservationIgnored private(set) var holderClaimSweepUnsupported = false
    @ObservationIgnored private var subscriptionTask: Task<Void, Never>?
    let macNotificationManager = MacNotificationManager()
    /// How `handleNotificationDelta` posts a macOS banner, given the delta and
    /// the worktree's resolved display name — injectable because
    /// `postIfEnabled` returns early on the unbundled test executable, so tests
    /// replace this with a recorder to observe which arrivals post.
    @ObservationIgnored lazy var postNotificationBanner: @MainActor (NotificationDelta, String?) -> Void =
        { [macNotificationManager] notification, worktreeName in
            macNotificationManager.postIfEnabled(
                worktreeID: notification.worktreeID,
                message: notification.message,
                worktreeName: worktreeName,
                type: notification.type,
                terminalID: notification.terminalID
            )
        }

    private static let layoutsKey = "com.tbd.app.layouts"
    private static let paneHistoriesKey = "com.tbd.app.paneHistories"
    static let navigationHistoryKey = "com.tbd.app.navigationHistory"
    private static let dockRatioKey = "com.tbd.app.dockRatio"
    private static let selectionOrderKey = "com.tbd.app.selectionOrder"
    private static let skipAccountPickerKey = "com.tbd.app.accountPicker.useDefaultWithoutAsking"
    private static let remoteSessionDisplayNamesKey = "com.tbd.app.remoteSessionDisplayNames"

    /// Emits a debounced event when the network path changes or the machine
    /// wakes — the two events that most often kill a live `attach` child's
    /// transport without the child noticing. Wired to `handleNetworkChange`
    /// in `init`, and only outside tests: starting a real `NWPathMonitor` per
    /// test-constructed `AppState` would put thousands of monitors on the
    /// main queue. `@ObservationIgnored` because nothing renders it.
    @ObservationIgnored private let remoteAttachNetworkWatcher = RemoteAttachNetworkWatcher()

    @ObservationIgnored private var memoryPressureSource: DispatchSourceMemoryPressure?
    @ObservationIgnored private var focusObservers: [NSObjectProtocol] = []

    /// UserDefaults domain this AppState reads instance-level preferences from.
    /// Production uses `.standard`; tests inject the defaults of a per-test
    /// `TestDefaultsSuite` so they never clobber the developer's running app
    /// preferences.
    let userDefaults: UserDefaults

    /// The chrome geometry the panes' top rows read (`WindowChromeState`),
    /// as the toolbar controller measures it.
    let windowChrome: WindowChromeState

    init(
        userDefaults: UserDefaults = .standard,
        onEngineNotice: @escaping @MainActor (TerminalEngineNotice) -> Void = TerminalEngineNotice.log,
        phoneRetryClock: any Clock<Duration> = ContinuousClock(),
        daemonClient: DaemonClient = DaemonClient()
    ) {
        self.daemonClient = daemonClient
        self.userDefaults = userDefaults
        self.onEngineNotice = onEngineNotice
        self.phoneRetryClock = phoneRetryClock
        self.windowChrome = WindowChromeState()
        RetiredFilePanelDefaults.remove(from: userDefaults)
        restoreLayouts()
        restorePaneHistories()
        restoreNavigationHistory()
        restoreRemoteSessionDisplayNames()
        if let saved = userDefaults.object(forKey: Self.dockRatioKey) as? Double {
            dockRatio = max(0.1, min(0.6, CGFloat(saved)))
        }
        skipAccountPicker = userDefaults.bool(forKey: Self.skipAccountPickerKey)
        expandedSidebarGroups = Self.restoredSidebarGroups(defaults: userDefaults)
        startMemoryPressureMonitor()
        registerFocusObservers()
        watchGhosttyTerminalEngineFlag()
        installInjectionHandler()
        installScreenRequestHandler()
        // Give the notification manager a back-reference so banner clicks
        // can call navigateToWorktree. All stored properties are now
        // initialized, so `self` is fully usable here.
        macNotificationManager.configure(appState: self)
        changesListPoller.host = self
        if isAppActive() {
            changesListPoller.appBecameActive()
        }
        // A card retired on its timeout is never reported settled, so its
        // drafts and delivery state are dropped here instead.
        promptCardRetention.onRetire = { [weak self] promptID in
            self?.promptAnswers.forget([promptID])
        }
        themeStore.reloadFromDisk()
        themeStore.startWatching()
        // Under `swift test`, the per-test `AppState()` instances would each
        // spawn a subscription Task that blocks indefinitely in `recv()` on
        // the daemon socket. With enough tests the Swift cooperative thread
        // pool saturates and the test runner deadlocks. Production is
        // unbundled (no .xctest in args), so this guard is a no-op there.
        if !Self.isRunningUnderTests {
            remoteAttachNetworkWatcher.onChange = { [weak self] change in
                self?.handleNetworkChange(change)
            }
            remoteAttachNetworkWatcher.start()
            Task {
                await connectAndLoadInitialState()
                // Eager ensure: a macOS-driven relaunch (reboot + Spotlight, OS
                // "quit and reopen") often finds the daemon dead with stale
                // socket/pid files. `connectAndLoadInitialState`'s plain connect
                // can't clear those, so recovery would otherwise wait for the
                // 2s poll to route to the cleanup-aware spawn. Run it now.
                if !isConnected {
                    await startDaemonAndConnect()
                }
                startPolling()
            }
        }
    }

    /// True when this process is a SwiftPM / XCTest test harness. Detected by
    /// looking for a `.xctest` bundle path in the process arguments, which
    /// both XCTest and Swift Testing (via `swiftpm-testing-helper`) pass.
    private static let isRunningUnderTests: Bool = {
        ProcessInfo.processInfo.arguments.contains { $0.contains(".xctest") }
    }()

    // Note: AppState is singleton-lifetime in this app, so we deliberately
    // omit a deinit that removes the focus observers — Swift 6 concurrency
    // would require Sendable on the observer tokens to touch them from a
    // nonisolated deinit, and the leak is bounded by app lifetime.

    /// Forward macOS app focus changes to the daemon. The daemon uses this to
    /// pause/resume the Claude usage poller and to pick the git polling
    /// cadence (fast foreground / slow background) while the app is inactive.
    /// `NotificationCenter.addObserver` does not require a bundle ID, so this
    /// is safe to call from an unbundled SPM executable.
    private func registerFocusObservers() {
        let center = NotificationCenter.default
        let active = center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            // Dismiss banners for any worktree that is already visible so
            // stale Notification Center entries are cleared when TBD comes
            // to the foreground. The observer runs on .main, but the closure
            // is Sendable from Swift 6's view — hop via assumeIsolated.
            MainActor.assumeIsolated {
                self.macNotificationManager.dismissDelivered(worktreeIDs: self.visibleWorktreeIDs)
                self.changesListPoller.appBecameActive()
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.daemonClient.setAppForegroundState(isForeground: true)
                } catch {
                    logger.warning("setAppForegroundState(true) failed: \(error)")
                }
            }
        }
        let resigned = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            MainActor.assumeIsolated {
                self.changesListPoller.appResignedActive()
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.daemonClient.setAppForegroundState(isForeground: false)
                } catch {
                    logger.warning("setAppForegroundState(false) failed: \(error)")
                }
            }
        }
        focusObservers = [active, resigned]
    }

    /// Observe system memory pressure. Currently only flushes window bitmap
    /// caches and drains the autorelease pool — it deliberately does NOT tear
    /// down terminal sessions or app caches.
    private nonisolated func startMemoryPressureMonitor() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard self != nil else { return }
            Task { @MainActor in
                logger.notice("Memory pressure detected — flushing window bitmap caches; terminal sessions left intact")
                // Flush bitmap caches on all windows
                for window in NSApp.windows {
                    window.displaysWhenScreenProfileChanges = true
                }
                // Trigger a GC pass on ObjC autoreleased objects
                autoreleasepool {}
            }
        }
        source.activate()
        // Store must happen on MainActor
        Task { @MainActor in
            self.memoryPressureSource = source
        }
    }

    // MARK: - Appearance Subscriptions

    /// Subscribe to theme-store reloads for `appearance`. Called when
    /// `appearance` is set via didSet.
    @MainActor
    private func setupAppearanceSubscriptions(_ appearance: AppearanceSettings) {
        // When the theme store reloads (external file add/delete/edit), reconcile
        // the active schemeID so a deleted theme falls back to the default rather
        // than leaving the UI pointing at an unknown id.
        themeStoreSubscription = themeStore.$userThemes
            .dropFirst()  // skip the emission a new subscriber gets on subscribing
            .sink { [weak appearance] _ in
                appearance?.reconcileWithStore()
            }
    }

    // MARK: - Layout Persistence

    private func persistLayouts() {
        guard let data = try? JSONEncoder().encode(layouts) else { return }
        userDefaults.set(data, forKey: Self.layoutsKey)
    }

    private func restoreLayouts() {
        guard let data = userDefaults.data(forKey: Self.layoutsKey),
              let restored = try? JSONDecoder().decode([UUID: LayoutNode].self, from: data) else { return }
        layouts = restored
    }

    private func persistPaneHistories() {
        guard let data = try? JSONEncoder().encode(paneHistories) else { return }
        userDefaults.set(data, forKey: Self.paneHistoriesKey)
    }

    private func restorePaneHistories() {
        guard let data = userDefaults.data(forKey: Self.paneHistoriesKey),
              let restored = try? JSONDecoder().decode([UUID: PaneHistory].self, from: data) else { return }
        // Corrupt/skewed persisted data with an out-of-range cursor would
        // crash entries[cursor] lookups in the pane header's view body.
        paneHistories = restored.filter { $0.value.isWellFormed }
    }

    private func persistRemoteSessionDisplayNames() {
        guard let data = try? JSONEncoder().encode(remoteSessionDisplayNames) else { return }
        userDefaults.set(data, forKey: Self.remoteSessionDisplayNamesKey)
    }

    private func restoreRemoteSessionDisplayNames() {
        guard let data = userDefaults.data(forKey: Self.remoteSessionDisplayNamesKey),
              let restored = try? JSONDecoder().decode([String: String].self, from: data) else { return }
        remoteSessionDisplayNames = restored
    }

    /// Composite key into `remoteSessionDisplayNames`. `\u{0}` separates the
    /// two components so a provider name/session id containing `::` (or any
    /// other printable separator) can't collide two distinct sessions onto
    /// the same key.
    nonisolated static func remoteSessionKey(provider: String, sessionID: String) -> String {
        "\(provider)\u{0}\(sessionID)"
    }

    /// The name a remote-session row should render: the local TBD-owned
    /// override when the user has renamed it, else the provider's reported
    /// `title`, else the raw session id. Mirrors `Worktree.displayName`
    /// falling back to git-derived `name` — a TBD-owned name always wins
    /// over an externally-sourced one.
    func remoteSessionDisplayName(provider: String, sessionID: String, providerTitle: String?) -> String {
        remoteSessionDisplayNames[Self.remoteSessionKey(provider: provider, sessionID: sessionID)]
            ?? providerTitle ?? sessionID
    }

    /// Rename a remote session. TBD-owned: the local override below is
    /// always the source of truth for this client, and is additionally
    /// pushed to the provider when it declares the `rename` capability (see
    /// `remoteSessionDisplayNames` doc comment and `pushRemoteRenameIfSupported`).
    /// A blank name
    /// (`RenameableLabel`'s `allowsEmptyCommit`) REMOVES the override rather
    /// than storing an empty string, so `remoteSessionDisplayName` falls back
    /// to the provider's `title` again — the same "clear to default"
    /// affordance a blank tab rename has (`AppState+Tabs.renameTab`).
    func renameRemoteSession(provider: String, sessionID: String, displayName: String) {
        let key = Self.remoteSessionKey(provider: provider, sessionID: sessionID)
        let trimmed = displayName.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            remoteSessionDisplayNames.removeValue(forKey: key)
        } else {
            remoteSessionDisplayNames[key] = trimmed
        }
        // Fire-and-forget: the local override above is already the source of
        // truth for this client regardless of whether the provider push
        // lands (see `pushRemoteRenameIfSupported`'s doc comment). Wrapped in
        // a Task so the synchronous rename-commit path
        // (`RenameableLabel.onCommit`) never blocks on network I/O.
        Task { await pushRemoteRenameIfSupported(provider: provider, sessionID: sessionID, title: trimmed) }
    }

    /// Pushes the outgoing content of an in-place slot replacement onto that
    /// slot's history (see `ViewerRouteResult.replaced`).
    func recordPaneReplacement(_ replacement: ViewerRouteResult.Replacement) {
        paneHistories[replacement.paneID, default: PaneHistory()]
            .recordReplacement(outgoing: replacement.outgoing, incoming: replacement.incoming)
    }

    /// Resolves the removal side of a viewer route (transcript toggle-off).
    /// A reused slot keeps its pre-transcript content in history: jump the
    /// cursor to the nearest non-transcript entry (older side first — that's
    /// what the transcript replaced — then newer) and return it to restore in
    /// place. Skipping transcript entries means chained
    /// transcript-for-another-terminal swaps never resurrect another
    /// terminal's transcript. With no non-transcript entry the pane is
    /// really going away, so forget its history.
    func popHistoryForRemovedPane(_ paneID: UUID) -> PaneContent? {
        if var history = paneHistories[paneID] {
            let older = Array((history.cursor + 1)..<history.entries.count)
            let newer = Array(stride(from: history.cursor - 1, through: 0, by: -1))
            for index in older + newer {
                if case .liveTranscript = history.entries[index] { continue }
                guard let restored = history.go(to: index) else { continue }
                paneHistories[paneID] = history
                return restored
            }
        }
        paneHistories.removeValue(forKey: paneID)
        return nil
    }

    /// Drops histories for slot panes no longer present in any tab layout or
    /// tab root — closed panes and panes dropped by reconciliation. Keyed off
    /// live TAB IDs (mirrors the `visibleTerminalIDs` fix, #478) rather than
    /// `layouts.values` — the persisted `layouts` blob can carry stale
    /// worktree-keyed entries left over from pre-#478 installs, which are not
    /// tabs and must not keep their slot histories alive forever (#477).
    /// `gridLayouts` (presentation-only, never persisted) is scanned
    /// separately since its entries are legitimately live but not tab-keyed.
    /// A closed tab one of whose terminals a close still holds
    /// (`closedTabsAwaitingDeletes`) keeps its slot histories too, as
    /// `panel.syncTabs` keeps listing it: its delete has not answered, and
    /// the daemon may keep its terminal. The close prunes once it lets go of
    /// the tab (`finishClosingTerminal`), which drops them unless an open tab
    /// shows those panes.
    func prunePaneHistories() {
        guard !paneHistories.isEmpty else { return }
        var liveIDs = Set<UUID>()
        for tabList in tabs.values {
            for tab in tabList {
                liveIDs.insert(tab.content.paneID)
                if let layout = layouts[tab.id] {
                    liveIDs.formUnion(layout.allPaneIDs())
                }
            }
        }
        for closedTab in closedTabsAwaitingDeletes.values.joined() {
            liveIDs.formUnion((closedTab.layout ?? .pane(closedTab.content)).allPaneIDs())
        }
        for layout in gridLayouts.values { liveIDs.formUnion(layout.allPaneIDs()) }
        let pruned = paneHistories.filter { liveIDs.contains($0.key) }
        if pruned.count != paneHistories.count {
            paneHistories = pruned
        }
    }

    // MARK: - Panel tab sync payload

    /// Builds the `panel.syncTabs` payload for one worktree from AppState's
    /// current in-memory tab/layout/history state: every workspace tab in
    /// tab-bar order (the order `tabs[worktreeID]` holds after
    /// `applyStoredOrder`), each with its label, content and legacy layout.
    ///
    /// Returns nil when the worktree's tab list has not been loaded. A sync
    /// deletes the surface of every tab it does not list, so "not loaded yet"
    /// must never be sent as an empty list; a loaded but empty list is sent
    /// as `tabs: []`.
    ///
    /// Grid-layout entries — the persisted `layouts` blob's stale
    /// worktree-keyed rows from pre-#478 installs — are excluded BY
    /// CONSTRUCTION: only `layouts[tab.id]` is ever consulted, never
    /// `layouts.values`. `paneHistories` is filtered to pane IDs that actually
    /// appear in the included tabs, absorbing the #477 over-retention concern
    /// at the sync boundary rather than trusting the caller.
    ///
    /// A closed tab one of whose terminals is still closing is listed after
    /// the open tabs, as it was when it closed (`closedTabsAwaitingDeletes`),
    /// so the sync keeps its surface. A terminal the daemon refuses to delete
    /// comes back as a tab whose ID is the terminal's, which is the closed
    /// tab's own whenever the tab was made for that terminal, so the tab
    /// comes back to its surface. Once open again it is listed in its place
    /// among the open tabs, and only there.
    func buildPanelSyncParams(worktreeID: UUID) -> PanelSyncTabsParams? {
        guard let wtTabs = tabs[worktreeID] else { return nil }
        var includedPaneIDs = Set<UUID>()
        var legacyTabs: [LegacyTabPayload] = wtTabs.map { tab in
            let payload = legacyTabPayload(for: tab)
            includedPaneIDs.insert(tab.content.paneID)
            if let layout = payload.layout { includedPaneIDs.formUnion(layout.allPaneIDs()) }
            return payload
        }
        let openTabIDs = Set(wtTabs.map(\.id))
        for closed in closedTabsAwaitingDeletes[worktreeID] ?? [] where !openTabIDs.contains(closed.tabID) {
            legacyTabs.append(closed)
            includedPaneIDs.formUnion((closed.layout ?? .pane(closed.content)).allPaneIDs())
        }
        let includedPaneHistories = paneHistories.filter { includedPaneIDs.contains($0.key) }
        return PanelSyncTabsParams(
            worktreeID: worktreeID,
            tabs: legacyTabs,
            paneHistories: includedPaneHistories
        )
    }

    /// One tab as `panel.syncTabs` sends it: its label, content and legacy
    /// layout.
    func legacyTabPayload(for tab: TBDShared.Tab) -> LegacyTabPayload {
        LegacyTabPayload(tabID: tab.id, label: tab.label, content: tab.content, layout: layouts[tab.id])
    }

    // MARK: - Selection Persistence

    /// Persist the current `selectionOrder` to UserDefaults.
    /// Gated on `isInitialStateLoaded` so startup does not clobber a
    /// previously-saved value before the restore has run.
    private func persistSelectionOrder() {
        guard isInitialStateLoaded else { return }
        let strings = selectionOrder.map(\.uuidString)
        guard let data = try? JSONEncoder().encode(strings) else { return }
        userDefaults.set(data, forKey: Self.selectionOrderKey)
    }

    /// Restore the persisted worktree selection, retaining only IDs that are
    /// still present in `validWorktreeIDs` and preserving their saved order.
    ///
    /// No-op when:
    /// - `pendingDeepLinkID` or `pendingRemoteSessionLink` is set (a held
    ///   deep link or banner click wins over persisted selection). After a
    ///   launch that could not connect, a click held then means no later load
    ///   restores the saved selection, and if the click expires unanswered
    ///   nothing is selected.
    /// - the current selection is already non-empty
    /// - there are no valid IDs left after filtering stale ones
    ///
    /// Call this from `connectAndLoadInitialState()` after `refreshAll()` so
    /// the UI reflects the real restored selection.
    func restoreSavedSelection(validWorktreeIDs: [UUID]) {
        // A selected remote session is a selection too: a held banner click
        // that a `refreshAll()` answered before this runs keeps its answer.
        guard selectedWorktreeIDs.isEmpty, selectedRemoteSession == nil,
              pendingDeepLinkID == nil, pendingRemoteSessionLink == nil else { return }
        guard let data = userDefaults.data(forKey: Self.selectionOrderKey),
              let savedStrings = try? JSONDecoder().decode([String].self, from: data) else { return }
        let savedIDs = savedStrings.compactMap { UUID(uuidString: $0) }
        let validSet = Set(validWorktreeIDs)
        let filteredIDs = savedIDs.filter { validSet.contains($0) }
        guard !filteredIDs.isEmpty else { return }
        // Suppress navigation recording while mutating state: the
        // selectedWorktreeIDs didSet would call recordNavigation with
        // Set-iteration order before we fix selectionOrder. Gate on
        // isNavigating to block that scrambled entry.
        isNavigating = true
        // Set the IDs — didSet rebuilds selectionOrder in Set-iteration order.
        selectedWorktreeIDs = Set(filteredIDs)
        // Explicitly restore the saved order, overriding the non-deterministic
        // Set-iteration order that the didSet produced.
        // The selectionOrder.didSet will persist this corrected order.
        selectionOrder = filteredIDs
        // Re-enable recording before the explicit recordNavigation call below.
        isNavigating = false
        // Record exactly one entry with the correct saved order so cmd+[ can
        // return to the restored selection after the user navigates elsewhere.
        recordNavigation(.worktrees(filteredIDs))
    }

    /// Start listening for real-time state deltas from the daemon.
    func startSubscription() {
        subscriptionTask?.cancel()
        resetDeltaOrdering()
        // A new subscription is the visible sign of a possibly new daemon. RPCs
        // ride one-shot connections, so a daemon replaced under a running app
        // may never register as a disconnect, and an "unknown method" from the
        // daemon it replaced would otherwise keep claim sweeps off for good.
        // That verdict belongs to the old daemon, so it goes here as on a
        // connect.
        holderClaimSweepUnsupported = false
        // The same holds for a failed one-time copy of the registry filter:
        // the next applied repo refresh runs it again. The launch's connect
        // starts a subscription, and the poll starts one once a dropped
        // subscription has ended, so this also covers a reconnect.
        stateSubscriptionStarts &+= 1
        // Same reason for program status: the daemon's `ProgramStatusStore` is
        // memory-only and counts revisions from zero after a restart. Re-seed
        // from the list; deltas from the new subscription keep it current.
        programStatusSnapshots.removeAll()
        programStatusRevisions.removeAll()
        Task { [weak self] in await self?.hydrateProgramStatus() }
        // And for panel surfaces: deltas sent while no subscription was up
        // were missed, so every worktree with a tab list is refetched — once
        // the daemon has registered the new subscription, so that no change
        // can fall between a refetch's reply and the first delta.
        resetPanelSurfacesForResubscribe()
        subscriptionTask = Task { [weak self] in
            guard let self else { return }
            await self.deltaSubscriber(
                { [weak self] in
                    // The daemon has registered the subscription, so panel
                    // surfaces are refetched now (see above).
                    //
                    // A report forwarded while the daemon was unreachable was
                    // lost, while the agent reports again only on its next
                    // change. Re-sent once the daemon answers: the poll loop
                    // starts a subscription every cycle during an outage, and
                    // an attempt that never connects sends nothing.
                    //
                    // Every answered subscription also re-reports the whole
                    // composer-draft set. The daemon keeps the last set across
                    // a dropped subscription and loses it to a restart, so
                    // this report is what brings it back in line either way.
                    //
                    // And the phone status is read again: a new daemon's
                    // phones are not the old one's, and the app may have seen
                    // no disconnect to clear them.
                    Task { @MainActor [weak self] in
                        self?.panelSubscriptionRegistered()
                        self?.resendLastProgramStatusReports()
                        self?.pushComposerDrafts()
                        self?.refreshPhoneAtConnect()
                    }
                    // An answered subscription may come from a new daemon,
                    // and the app may never have seen a disconnect. Record the
                    // CLI install if it is current; this never prompts.
                    // `scripts/restart.sh` re-links the CLI before it hands
                    // over to the new daemon, so this finds it current.
                    // `scripts/update.sh` re-links after its handover, so with
                    // the app left open (`tbd update --no-app`) this can miss
                    // it; the next launch records it, or prompts if a rebuild
                    // has made it stale by then. Not in a test process, where
                    // init skips the CLI check too and a stubbed subscription
                    // answers with no daemon.
                    Task { @MainActor [weak self] in
                        guard !AppState.isRunningUnderTests else { return }
                        await self?.cliInstallerCoordinator.recordCurrentInstall()
                    }
                },
                { [weak self] delta in
                    Task { @MainActor [weak self] in
                        self?.handleDelta(delta)
                    }
                })
            // Subscription disconnected — nil out so poll loop restarts it
            await MainActor.run { self.subscriptionTask = nil }
        }
    }

    /// Forgets the revision high-water marks, because a new subscription is a
    /// new ordering domain. The daemon's `PendingPromptStore` is memory-only,
    /// so a restarted daemon counts from zero again; keeping the old marks
    /// would make the app drop every delta it then sends.
    func resetDeltaOrdering() {
        pendingQuestionRevisions.removeAll()
        pendingPromptRevisions.removeAll()
    }

    func stopSubscription() {
        subscriptionTask?.cancel()
        subscriptionTask = nil
    }

    func handleDelta(_ delta: StateDelta) {
        switch delta {
        case .notificationReceived(let notification):
            handleNotificationDelta(notification)
        case .modelProfileUsageUpdated(let usage):
            applyModelProfileUsageDelta(usage)
        case .modelProfilesChanged:
            Task { [weak self] in
                await self?.loadModelProfiles()
                await self?.loadHibernationConfig()
                await self?.loadGCConfig()
                // The daemon reuses this delta for config changes, so
                // refresh capabilities too — a toggle from ANOTHER client
                // must reach this one without waiting for a reconnect
                // (R7-minor). Best-effort: failure keeps the last value.
                await self?.refreshDaemonCapabilities()
            }
        case .terminalSessionUpdated(let d):
            // Ahead of the row update, and outside it: `applyTerminalSessionDelta`
            // returns early for a terminal this app has not cached, and a wake's
            // hold must release whether or not the row happens to be in the map.
            noteSessionStart(terminalID: d.terminalID, incarnationID: d.sessionIncarnationID)
            applyTerminalSessionDelta(d)
        case .terminalCreated(let d):
            applyTerminalCreatedDelta(d)
        case .terminalReplaced(let terminal):
            applyTerminalReplacedDelta(terminal)
        case .terminalRemoved(let d):
            applyTerminalRemovedDelta(d)
        case .terminalActivityUpdated(let d):
            applyTerminalActivityDelta(d)
        case .terminalAwaitingInputChanged(let d):
            applyTerminalAwaitingInputDelta(d)
        case .terminalPendingQuestionsChanged(let d):
            // An older daemon still sends this; a current one sends
            // `.terminalPendingPromptsChanged` instead.
            applyPendingQuestionsDelta(d)
        case .terminalProgramStatusChanged(let snapshot):
            applyProgramStatusSnapshot(snapshot)
        case .terminalPendingPromptsChanged(let d):
            applyPendingPromptsDelta(d)
        case .terminalProfileChanged(let d):
            applyTerminalProfileDelta(d)
        case .terminalHibernationChanged(let d):
            applyTerminalHibernationDelta(d)
        case .worktreeMoved(let d):
            applyWorktreeMovedDelta(d)
        case .worktreeSiblingsReordered(let d):
            applyWorktreeSiblingsReorderedDelta(d)
        case .worktreeArchived(let d):
            applyWorktreeArchivedDelta(d)
        case .worktreeRevived(let d):
            recentlyArchivedWorktreeIDs.removeValue(forKey: d.worktreeID)
            // A revived row must leave the Scratch section's Archived tab, not
            // just rejoin the sidebar. `refreshWorktrees` fetches with
            // `excludeArchived: true` and never touches
            // `archivedScratchWorktrees`, so without this a row revived from
            // the CLI stays listed there while also showing as active, and
            // that stale row's Delete button trashes the folder of a scratch
            // space that is now live.
            archivedScratchWorktrees.removeAll { $0.id == d.worktreeID }
            Task { [weak self] in await self?.refreshWorktrees() }
        case .reapRecordsChanged:
            if let repoID = selectedRepoID {
                Task { [weak self] in await self?.refreshReapRecords(repoID: repoID) }
            }
        case .remoteSessionsChanged:
            Task { [weak self] in await self?.refreshRemote() }
        case .remoteSessionAttention(let d):
            handleRemoteSessionAttentionDelta(d)
        case .remoteSessionReconnectRequested(let d):
            reconnectRemoteSession(RemoteSessionSelection(provider: d.provider, sessionID: d.sessionID))
        case .terminalLimitHit(let d):
            limitHits[d.terminalID] = TerminalLimitHit(
                profileID: d.profileID,
                resetsAt: d.resetsAt,
                limitType: d.limitType,
                suggestedProfileID: d.suggestedProfileID,
                receivedAt: Date()
            )
        case .devServersChanged:
            Task { [weak self] in await self?.refreshDevServersAfterChange() }
        case .phoneStatusChanged:
            Task { [weak self] in await self?.refreshPhone() }
        case .panelSurfaceChanged(let delta):
            applyPanelSurfaceDelta(delta)
        default:
            break
        }
    }

    /// Apply a worktree move (new parent + sortOrder) directly to the in-memory
    /// model so the sidebar reflects the change without waiting for the next
    /// `worktree.list` poll. Searches all repos for the worktree — moves
    /// across repos aren't supported by the daemon today, so we mutate in
    /// place once we find it.
    ///
    /// This app's moves still in flight are re-applied on top, so a
    /// `worktree.move` from elsewhere cannot undo one the daemon has not
    /// answered yet (see `pendingWorktreeMoves`).
    private func applyWorktreeMovedDelta(_ delta: WorktreeMovedDelta) {
        var updated = worktrees
        for (repoID, rows) in worktrees {
            if let idx = rows.firstIndex(where: { $0.id == delta.worktreeID }) {
                updated[repoID]?[idx].parentWorktreeID = delta.newParentID
                updated[repoID]?[idx].sortOrder = delta.newSortOrder
                break
            }
        }
        assignWorktreeLists(
            Self.applyingMoves(pendingWorktreeMoves, worktrees: updated, scratch: scratchWorktrees))
    }

    /// Daemon confirmed a worktree was archived (possibly from the CLI or another
    /// client). Tombstone it and drop the row so it cannot be resurrected by a
    /// poll snapshot that predates the archive.
    private func applyWorktreeArchivedDelta(_ delta: WorktreeIDDelta) {
        // Look the row up before it gets removed so we can name it in the alert.
        let worktree = findWorktree(id: delta.worktreeID)
        let failureMessage = creationFailureAlert(
            worktree, delta: delta,
            composer: composerTargetsByWorktreeID.removeValue(forKey: delta.worktreeID))

        removeArchivedWorktreeFromState(id: delta.worktreeID)

        // The mirror of the `.worktreeRevived` case: an archive that originated
        // elsewhere (the CLI, a hook, a script) must ADD the row to the Scratch
        // section's Archived tab, or an archived scratch space looks deleted:
        // gone from the sidebar and absent from the only view that lists it.
        // Cheap because the listing is small and unpaginated.
        if worktree?.isScratch == true {
            Task { [weak self] in await self?.refreshArchivedScratch() }
        }

        // The daemon tells us whether creation actually failed; we never infer
        // it from `.creating` status. A deliberate archive of a still-creating
        // row — e.g. `tbd worktree archive <id>` to bail out of a stuck
        // pre-session hook — arrives with creationFailed == false and must stay
        // silent, even though the row is `.creating` at this moment.
        //
        // Nil when the open composer will raise the alert itself — replacing
        // an alert while it is on screen is not reliable on macOS, so there is
        // only ever one.
        if let message = failureMessage {
            showAlert(message.text, isError: true, revealPath: message.revealPath)
        }
    }

    /// The alert for a creation-failure archive, and the composer side of it.
    ///
    /// Names the file the daemon saved the row's parked first message to, if
    /// it saved one. Tells this row's composer the creation failed: an open
    /// one saves its draft, closes and raises the alert itself — so this
    /// returns nil for it — while a queued one, never on screen and so
    /// holding no draft, is dropped from the queue and this alert stands. A
    /// deliberate archive (`creationFailed == false`) returns nil and leaves
    /// the composer alone.
    ///
    /// "Open" is exact because of what the map holds: a composer leaves it
    /// when it closes (`queuedPromptTarget`'s observer) and when it submits
    /// (`submitQueuedPrompt`), so an entry that is also the presented target
    /// is a live, unsubmitted sheet whose `onChange(of: hasFailed)` will run.
    /// A daemon-saved (or daemon-lost) message is the one exception: that
    /// alert is the only place its fate is named, so it stands regardless.
    private func creationFailureAlert(
        _ worktree: Worktree?, delta: WorktreeIDDelta, composer: QueuedPromptTarget?
    ) -> (text: String, revealPath: String?)? {
        guard delta.creationFailed else { return nil }
        let named = Self.creationFailureMessage(
            worktree, creationFailed: true, reason: delta.failureReason)
        let unnamed = delta.failureReason.map { "Worktree creation failed: \($0)" }
            ?? "Worktree creation failed."
        guard let failure = named
            ?? ((composer != nil || delta.unsentPromptPath != nil || delta.unsentPromptLost)
                ? unnamed : nil)
        else { return nil }
        if let composer {
            composer.failAfterCreate(reason: failure)
            queuedPromptBacklog.removeAll { $0 === composer }
            if queuedPromptTarget === composer, delta.unsentPromptPath == nil,
               !delta.unsentPromptLost { return nil }
        }
        if delta.unsentPromptLost {
            // "If one was queued": the daemon sets the flag when it could not
            // even read the row, so a message is possible, not certain.
            return ("\(failure) Its first message, if one was queued, could not be saved.", nil)
        }
        guard let path = delta.unsentPromptPath else { return (failure, nil) }
        let shown = (path as NSString).abbreviatingWithTildeInPath
        return ("\(failure) Its first message was saved to \(shown).", path)
    }

    /// Returns a failure alert message when the daemon reported that this
    /// worktree's *creation* failed, or nil otherwise (deliberate archive, or
    /// an unknown row we can't name).
    ///
    /// `creationFailed` comes from the daemon via `WorktreeIDDelta`; status is
    /// deliberately NOT consulted, because a `.creating` row can also be
    /// archived on purpose from the CLI and the two are indistinguishable by
    /// status alone.
    ///
    /// `reason` is the delta's `failureReason`: git's verdict, with a hint
    /// where one applies. When it is there the alert says it. A daemon that
    /// predates it sends none, and the alert points at the daemon's log.
    ///
    /// Pure static helper for testability — every branch is unit-testable
    /// without a daemon or SwiftUI, following the pattern of `archiveFailureSurface`.
    nonisolated static func creationFailureMessage(
        _ worktree: Worktree?, creationFailed: Bool, reason: String? = nil
    ) -> String? {
        guard creationFailed, let worktree else {
            return nil
        }
        if let reason {
            return "Couldn't create worktree \"\(worktree.displayName)\": \(reason)"
        }
        return "Couldn't create worktree \"\(worktree.displayName)\" — the git worktree add failed. " +
               // Absolute path deliberately: `log` is a zsh builtin that eats
               // the arguments and prints nothing, so the bare command reads
               // as "there was nothing logged".
               "See Console (/usr/bin/log show --predicate 'subsystem == \"com.tbd.daemon\"') for details."
    }

    /// Apply a Claude session rollover (post-`/clear` / `/compact` / startup)
    /// directly to the in-memory Terminal so TableTranscriptPaneView re-targets
    /// without waiting for the next 2s `terminal.list` poll. Silently ignores
    /// terminals we don't know about — the next refresh will reconcile.
    private func applyTerminalSessionDelta(_ delta: TerminalSessionDelta) {
        guard let idx = terminals[delta.worktreeID]?.firstIndex(where: { $0.id == delta.terminalID }) else {
            return
        }
        guard terminals[delta.worktreeID]![idx].isCodexTerminal else {
            // Claude and shell: the last arriving session delta wins, and nil
            // path keeps the current path. The session-order watermark is
            // Codex-only.
            let currentTerminal = terminals[delta.worktreeID]![idx]
            var terminal = currentTerminal
            terminal.claudeSessionID = delta.sessionID
            if let transcriptPath = delta.transcriptPath {
                terminal.transcriptPath = transcriptPath
            }
            terminal.sessionOrderObservedAt = nil
            terminalSessionOrderObservedAt.removeValue(forKey: delta.terminalID)
            if terminal != currentTerminal {
                terminals[delta.worktreeID]?[idx] = terminal
            }
            return
        }
        let currentTerminal = terminals[delta.worktreeID]![idx]
        var terminal = currentTerminal
        if let incomingOrder = delta.sessionOrderObservedAt,
           let currentOrder = terminalSessionOrderObservedAt[delta.terminalID],
           incomingOrder <= currentOrder {
            return
        }
        let effectiveTranscriptPath = delta.transcriptPath ?? terminal.transcriptPath
        let identityChanged = terminal.claudeSessionID != delta.sessionID
            || terminal.transcriptPath != effectiveTranscriptPath
        terminal.claudeSessionID = delta.sessionID
        // Mirror TerminalStore.updateSession's preserve-on-nil: a delta with
        // nil transcriptPath means the SessionStart payload didn't carry a
        // path even though sessionID rolled. Keep the previous value so the
        // in-memory model doesn't drift from the DB.
        if let tp = delta.transcriptPath {
            terminal.transcriptPath = tp
        }
        if let incomingOrder = delta.sessionOrderObservedAt {
            terminal.sessionOrderObservedAt = incomingOrder
        } else if identityChanged {
            terminal.sessionOrderObservedAt = nil
        }
        if let incomingOrder = delta.sessionOrderObservedAt {
            terminalSessionOrderObservedAt[delta.terminalID] = incomingOrder
        } else if identityChanged {
            terminalSessionOrderObservedAt.removeValue(forKey: delta.terminalID)
        }
        if terminal != currentTerminal {
            terminals[delta.worktreeID]?[idx] = terminal
        }
    }

    private func applyTerminalActivityDelta(_ delta: TerminalActivityDelta) {
        guard let idx = terminals[delta.worktreeID]?.firstIndex(where: { $0.id == delta.terminalID }) else {
            return
        }
        // Ordered by the stamp on every row, not applied on arrival: the
        // program status store has two ingest paths — the daemon's own reader
        // and the reports the app forwards — whose broadcasts can arrive out
        // of commit order, so a delta older than the cached row's is dropped.
        var terminal = terminals[delta.worktreeID]![idx]
        let applied = terminal.applyActivityDelta(delta)
        // Clear any limit hit when the terminal works again (design 2026-09-05
        // §7.1): on a `working` observed after the hit arrived, whether or not
        // the ordering applied it — a post-limit `working` that arrives behind
        // its own `idle` is dropped, and still says the session ran again. A
        // `working` observed before the hit says nothing about now. A delta
        // with no stamp, from an older daemon, clears it only when applied.
        if delta.activityState == .working, let limitHit = limitHits[delta.terminalID] {
            let observedAt = delta.activityStateOrderObservedAt ?? delta.activityStateObservedAt
            let observedAfterHit = observedAt.map { $0 > limitHit.receivedAt }
            if observedAfterHit ?? applied {
                limitHits.removeValue(forKey: delta.terminalID)
            }
        }
        if !terminal.isCodexTerminal {
            // The session-order rail is Codex-only.
            terminalSessionOrderObservedAt.removeValue(forKey: delta.terminalID)
        }
        // A dropped delta left the row as it was. Writing it back would still
        // notify every reader of `terminals`, for each stale delta the two
        // ingest paths deliver.
        guard applied else { return }
        terminals[delta.worktreeID]?[idx] = terminal
    }

    /// Mirror the daemon's awaiting-input columns onto the cached terminal.
    ///
    /// Deliberately writes ONLY those two fields: the program status store
    /// writes the reason and `activityState` together, but announces the state
    /// with its own activity delta. The sidebar reads this instead of the
    /// `.attentionNeeded` notification because notifications are unread mail —
    /// they are marked read as soon as the worktree is selected, so the row
    /// the user is looking at is exactly the one that would lose the signal.
    private func applyTerminalAwaitingInputDelta(_ delta: TerminalAwaitingInputDelta) {
        guard let idx = terminals[delta.worktreeID]?.firstIndex(
            where: { $0.id == delta.terminalID }) else { return }
        var terminal = terminals[delta.worktreeID]![idx]
        guard terminal.awaitingInputReason != delta.reason
            || terminal.awaitingInputObservedAt != delta.observedAt else { return }
        terminal.awaitingInputReason = delta.reason
        terminal.awaitingInputObservedAt = delta.observedAt
        // One write-back through the tracked dictionary, not two: each
        // assignment is a full copy-on-write plus a notification to every view
        // that read `terminals`, and this delta arrives with every change of
        // wait an agent reports.
        terminals[delta.worktreeID]?[idx] = terminal
    }

    /// Mirror one terminal's pending-question set, newest revision wins.
    ///
    /// Each delta carries the daemon's whole set, so applying an out-of-order
    /// one is not a merge error but a rollback: a `clear` that overtakes an
    /// earlier `set` would be undone by that `set` landing second, and the
    /// answered question renders forever. The revision is the daemon's
    /// per-terminal mutation counter, so "older" is decidable here.
    ///
    /// A terminal with no recorded revision accepts its first delta whatever
    /// the revision — the counters restart with the daemon's memory-only
    /// store, and `startSubscription` clears this map for the same reason.
    /// A `nil` revision (a daemon that predates the field) is always applied.
    func applyPendingQuestionsDelta(_ delta: TerminalPendingQuestionsDelta) {
        if let revision = delta.revision {
            if let applied = pendingQuestionRevisions[delta.terminalID], revision < applied {
                return
            }
            pendingQuestionRevisions[delta.terminalID] = revision
        }
        if delta.pending.isEmpty {
            pendingQuestions.removeValue(forKey: delta.terminalID)
        } else {
            pendingQuestions[delta.terminalID] = delta.pending.map {
                PendingAskUserQuestion(
                    toolUseID: $0.toolUseID,
                    inputJSON: $0.inputJSON,
                    timestamp: $0.timestamp)
            }
        }
    }

    /// Mirror one terminal's pending prompts and legacy question captures,
    /// newest revision wins (see `applyPendingQuestionsDelta` for why order
    /// matters). The revision is checked once for both sets, since the daemon
    /// reads both from one store at one revision. An empty array removes its
    /// key.
    func applyPendingPromptsDelta(_ delta: TerminalPendingPromptsDelta) {
        if let revision = delta.revision {
            if let applied = pendingPromptRevisions[delta.terminalID], revision < applied {
                return
            }
            pendingPromptRevisions[delta.terminalID] = revision
        }
        if delta.captures.isEmpty {
            pendingQuestions.removeValue(forKey: delta.terminalID)
        } else {
            pendingQuestions[delta.terminalID] = delta.captures.map {
                PendingAskUserQuestion(
                    toolUseID: $0.toolUseID,
                    inputJSON: $0.inputJSON,
                    timestamp: $0.timestamp)
            }
        }
        if delta.prompts.isEmpty {
            pendingPrompts.removeValue(forKey: delta.terminalID)
        } else {
            pendingPrompts[delta.terminalID] = delta.prompts
        }
    }

    /// Seamless in-place "Switch account": the terminal row is unchanged except
    /// its `profileID`, so update it in place and the account chip re-renders.
    private func applyTerminalProfileDelta(_ delta: TerminalProfileDelta) {
        guard let idx = terminals[delta.worktreeID]?.firstIndex(where: { $0.id == delta.terminalID }) else {
            return
        }
        terminals[delta.worktreeID]?[idx].profileID = delta.newProfileID
        // Clear any limit hit when the profile changes (design 2026-09-05 §7.1)
        if limitHits[delta.terminalID] != nil { limitHits.removeValue(forKey: delta.terminalID) }
    }

    /// Hibernate / wake / keep-warm change: update `hibernatedAt`, `keepWarm`,
    /// `suspendedSnapshot`, `hibernateReason` and, when the delta carries them,
    /// `sessionIncarnationID` and the activity columns on the row in place so the
    /// whisper indicator and action menu re-render without a full terminal
    /// refetch. Snapshot and reason must land WITH the `hibernated` flip: the
    /// parked TerminalPanelView materializes the instant `isParked` flips
    /// (identity `id-tmuxWindowID-isParked`) and reads `initialSnapshot` from
    /// this cached row once at creation — a snapshot arriving only in the
    /// later refetch shows a blank parked pane — and wake-on-focus filters on
    /// the cached `hibernateReason`, so a focus event in the delta-to-refetch
    /// gap must not auto-wake a just-manually-parked session. On wake the
    /// reason is cleared but the snapshot is KEPT, matching the daemon's
    /// `clearHibernated` (the woken view shows the frozen pane while the live
    /// attach comes up).
    func applyTerminalHibernationDelta(_ delta: TerminalHibernationDelta) {
        guard let idx = terminals[delta.worktreeID]?.firstIndex(where: { $0.id == delta.terminalID }) else {
            return
        }
        // Apply fresh tmux ids, when the delta carries them, together with
        // the un-park flip. The pane's identity includes `tmuxWindowID`, so
        // ids that landed only in a later refetch would rebuild the pane a
        // second time.
        if let windowID = delta.tmuxWindowID {
            terminals[delta.worktreeID]?[idx].tmuxWindowID = windowID
        }
        if let paneID = delta.tmuxPaneID {
            terminals[delta.worktreeID]?[idx].tmuxPaneID = paneID
        }
        // The in-place account switch's wake: the one flip a switching pane
        // rebuilds on, since its identity ignores the parked state. Only a
        // real un-park counts — a wake delta for a row the cache already holds
        // awake is not the swap's, and rebuilding on it would tear down a live
        // attach for nothing.
        // A transport move does not bump here: this wake lands while the cached
        // row still reads tmux, so a bump would rebuild against the window the
        // migration retires. The replaced row's new window id is its rebuild.
        if !delta.hibernated,
           let veil = switchingAccountTerminals[delta.terminalID], !veil.isTransportMove,
           terminals[delta.worktreeID]?[idx].isParked == true {
            terminalAttachEpochs[delta.terminalID, default: 0] += 1
        }
        terminals[delta.worktreeID]?[idx].hibernatedAt = delta.hibernated ? Date() : nil
        terminals[delta.worktreeID]?[idx].keepWarm = delta.keepWarm
        // The incarnation the park or wake minted, with the flip: the woken
        // view's first Program Status reports are forwarded under the cached
        // row's incarnation, and the daemon refuses one it no longer runs.
        if let incarnationID = delta.sessionIncarnationID {
            terminals[delta.worktreeID]?[idx].sessionIncarnationID = incarnationID
        }
        // The activity columns the park (`.idle`) or wake (`.unknown`) wrote,
        // which no activity delta announces. Ordered like one, so a report the
        // woken agent made after the read-back is not undone by it.
        if let activity = delta.activity {
            terminals[delta.worktreeID]?[idx].applyActivityDelta(activity)
        }
        if delta.hibernated {
            // Parked: the delta carries the just-captured snapshot + reason
            // (nil from an older daemon — same blank-pane behavior as before).
            terminals[delta.worktreeID]?[idx].suspendedSnapshot = delta.suspendedSnapshot
            terminals[delta.worktreeID]?[idx].hibernateReason = delta.hibernateReason
            // Parking implies cancellation: the daemon's setHibernated cancels
            // any scheduled auto-resume in the same write, so nil the mirror
            // here too — otherwise the tab's ⏳ glyph / "Cancel Scheduled
            // Resume" item keep advertising a resume that won't happen for
            // the delta-to-refetch window. No delta field needed.
            terminals[delta.worktreeID]?[idx].pendingResumeAt = nil
            // Parking also implies retraction, for the same reason and by the
            // same write: `setHibernated` nils the awaiting-input columns
            // because a parked session's agent is dead and is waiting for
            // nothing. Mirroring it here is what makes that true on WAKE too —
            // `Terminal.hasPromptOnScreen` masks a stale reason only while the
            // row is parked, so a reason left cached through a park would
            // resurface as a raised hand on a woken session with no prompt.
            terminals[delta.worktreeID]?[idx].awaitingInputReason = nil
            terminals[delta.worktreeID]?[idx].awaitingInputObservedAt = nil
        } else {
            // Woken: clear the reason, keep the snapshot (clearHibernated
            // semantics — reconnect backdrop, overwritten on the next park).
            terminals[delta.worktreeID]?[idx].hibernateReason = nil
            terminals[delta.worktreeID]?[idx].suspendedAt = nil
            // A successful wake ends any held-wake note (the daemon's
            // `clearHibernated` clears the same columns).
            terminals[delta.worktreeID]?[idx].startHeldReason = nil
            terminals[delta.worktreeID]?[idx].startHeldAt = nil
        }
    }

    /// Update the in-place usage entry for a single profile. If no match,
    /// silently ignore — the next full refresh will pick it up.
    private func applyModelProfileUsageDelta(_ usage: ModelProfileUsage) {
        guard let idx = modelProfiles.firstIndex(where: { $0.profile.id == usage.profileID }) else {
            return
        }
        let existing = modelProfiles[idx]
        modelProfiles[idx] = ModelProfileWithUsage(profile: existing.profile, usage: usage)
    }

    /// The terminal ID(s) a `Tab` renders. A tab with a stored split layout in
    /// `layouts[tab.id]` can render multiple terminals across its panes; a tab
    /// without one renders the single surface in `tab.content`. Both `.terminal`
    /// and `.liveTranscript` panes reference a terminal; everything else (notes,
    /// webviews, code viewers) has none.
    ///
    /// Consults the split layout first via the same resolution the close path
    /// uses (`layouts[tab.id] ?? .pane(tab.content)` then `allTerminalIDs()`),
    /// then unions the `tab.content` terminal so `.liveTranscript` tabs — whose
    /// IDs `allTerminalIDs()` does not enumerate — stay covered.
    func terminalIDs(in tab: TBDShared.Tab) -> Set<UUID> {
        let layout = layouts[tab.id] ?? .pane(tab.content)
        var ids = Set(layout.allTerminalIDs())
        switch tab.content {
        case .terminal(let tid):
            ids.insert(tid)
        case .liveTranscript(_, let tid):
            ids.insert(tid)
        default:
            break
        }
        return ids
    }

    /// True iff `worktreeID` is the single selection AND its active tab renders
    /// `terminalID`. Used to decide whether a `.responseComplete` arrival should
    /// be recorded as unread — a completion on the tab the user is already
    /// looking at must never bold.
    func isActiveTabTerminal(_ terminalID: UUID, inFocusedWorktree worktreeID: UUID) -> Bool {
        guard selectedWorktreeIDs == [worktreeID] else { return false }
        guard let tab = resolvedActiveTab(worktreeID: worktreeID) else { return false }
        return terminalIDs(in: tab).contains(terminalID)
    }

    /// Remove the active tab's terminal(s) from `unreadTerminals` for the given
    /// worktree. Called when the user activates a tab or focuses a worktree so
    /// the surface they're now looking at clears its bold.
    func clearUnreadForActiveTab(worktreeID: UUID) {
        guard let tab = resolvedActiveTab(worktreeID: worktreeID) else { return }
        let tids = terminalIDs(in: tab)
        guard !tids.isEmpty else { return }
        unreadTerminals.subtract(tids)
    }

    private func handleNotificationDelta(_ notification: NotificationDelta) {
        // Loud focus push: foreground + select the originating tab immediately,
        // regardless of what the user is currently looking at. Done before any
        // unread/bold bookkeeping (we're navigating there, so it's moot).
        if notification.activate {
            navigateToWorktree(notification.worktreeID, terminalID: notification.terminalID)
            return
        }

        // Record a background-tab arrival so its tab label bolds. Fires for any
        // terminal-stamped delta (any type — response completions, errors, focus
        // pushes, etc.), as long as it isn't the tab the user is already looking
        // at. Done BEFORE the attended-worktree early-return because a worktree
        // can be attended (selected while TBD is active) while the stamped
        // terminal lives on a background tab.
        if let tid = notification.terminalID,
           !isActiveTabTerminal(tid, inFocusedWorktree: notification.worktreeID) {
            unreadTerminals.insert(tid)
        }

        // Only a worktree the user is actually looking at skips the summary
        // and the banner; a visible one does not while TBD is in the background.
        guard !attendedWorktreeIDs.contains(notification.worktreeID) else { return }

        // Update local unread summary state. The delta doesn't carry a
        // timestamp so we use "now" — close enough for the jump menu's
        // recency-based sort. Merge with any existing summary so a lower-
        // severity arrival (e.g. responseComplete) doesn't downgrade a
        // higher-severity unread (e.g. error) until the next DB poll.
        let incoming = UnreadSummary(type: notification.type, mostRecentAt: Date())
        if let existing = unreadByWorktree[notification.worktreeID] {
            let winnerType = incoming.type.severity > existing.type.severity
                ? incoming.type : existing.type
            unreadByWorktree[notification.worktreeID] = UnreadSummary(
                type: winnerType,
                mostRecentAt: incoming.mostRecentAt
            )
        } else {
            unreadByWorktree[notification.worktreeID] = incoming
        }

        // Post the macOS notification. Its sound rides on the notification,
        // so Focus and Do Not Disturb silence both together.
        postNotificationBanner(
            notification,
            // Resolve the name here (scratch-aware) instead of handing over
            // the whole materialized allWorktrees array for one lookup.
            findWorktree(id: notification.worktreeID)?.displayName
        )
    }

    /// Every worktree the app knows about: the repo-grouped dict flattened,
    /// plus repo-less scratch spaces (which live only in `scratchWorktrees`).
    /// Use this instead of re-flattening `worktrees.values` whenever a lookup
    /// must also resolve scratch spaces (e.g. notification banner titles,
    /// startup selection restore).
    ///
    /// Memoized (`allWorktreesCache`, invalidated by the `worktrees` /
    /// `scratchWorktrees` `didSet`s): `SidebarView` reads it twice per body
    /// evaluation, and each read was a full copy of every row.
    var allWorktrees: [Worktree] {
        // Re-register both dependencies on every read, including cache hits —
        // see "THE WARM-CACHE DEPENDENCY TRAP" above.
        _ = worktrees
        _ = scratchWorktrees
        if let cached = allWorktreesCache { return cached }
        let flattened = worktrees.values.flatMap { $0 } + scratchWorktrees
        allWorktreesCache = flattened
        return flattened
    }

    /// Runs `body` only if no poll cycle is currently in flight. Returns true if
    /// it ran, false if skipped because a previous cycle was still running.
    ///
    /// This is the Layer A storm guard: the 2s poll timer frees the main actor
    /// whenever its refresh `await`s a slow daemon RPC, so without this guard the
    /// next tick (and the next, and the next) would each spawn another overlapping
    /// refresh cycle — a positive-feedback RPC storm. Holding a single in-flight
    /// flag collapses every tick that fires mid-cycle into a cheap skip.
    @discardableResult
    func runPollCycleIfIdle(_ body: () async -> Void) async -> Bool {
        if pollCycleInFlight {
            skippedPollCycles += 1
            perfRPCLogger.debug(
                "poll cycle skipped (in-flight); totalSkipped=\(self.skippedPollCycles, privacy: .public)"
            )
            return false
        }
        pollCycleInFlight = true
        defer { pollCycleInFlight = false }
        let signpostID = perfRPCSignposter.makeSignpostID()
        let interval = perfRPCSignposter.beginInterval("rpc.pollCycle", id: signpostID)
        await body()
        perfRPCSignposter.endInterval("rpc.pollCycle", interval)
        return true
    }

    /// Tells the daemon which holder sessions this app holds, so it can take
    /// back the viewer claims this app owns on every other session: the
    /// reconciler for a handback or an attach reply lost in transit
    /// (docs/specs/2026-10-25-holder-claim-reconcile-design.md). Sent on every
    /// poll tick and once right after a connect, while connected.
    ///
    /// The app never reads `holder_claim_reconcile_enabled`; the daemon decides
    /// whether to act. A failed call is ignored, and the next tick sends again.
    /// An "unknown method" answer means a daemon older than the RPC, so sweeps
    /// stop until the next connect or the next state subscription. One sweep
    /// at a time: while one waits on the daemon, the next returns at once.
    ///
    /// Nothing is sent before this app has numbered its first attach: a sweep
    /// through `throughSeq` 0 covers only claims with a seq at or below 0, and
    /// every seq is 1 or more, so it could take nothing back. An app that has
    /// never attached a holder session sends nothing at all.
    func sweepHolderClaims() async {
        guard isConnected, !holderClaimSweepInFlight, !holderClaimSweepUnsupported else { return }
        // The snapshot and the params are built in one main-actor step, before
        // the first suspension: every attach numbered at or below `throughSeq`
        // whose attempt has not ended is in `held`.
        let snapshot = holderHandbackLedger.reconcileSnapshot()
        guard snapshot.throughSeq > 0 else { return }
        let params = HolderReconcileClaimsParams(
            appPID: getpid(), held: snapshot.held, throughSeq: snapshot.throughSeq)
        holderClaimSweepInFlight = true
        defer { holderClaimSweepInFlight = false }
        do {
            let result = try await holderClaimSweepSender(params)
            if !result.takenBack.isEmpty || !result.wouldTakeBack.isEmpty {
                holderClaimSweepLogger.debug("""
                    holder claim sweep: takenBack=\(result.takenBack.count, privacy: .public) \
                    wouldTakeBack=\(result.wouldTakeBack.count, privacy: .public) \
                    held=\(params.held.count, privacy: .public) \
                    throughSeq=\(params.throughSeq, privacy: .public)
                    """)
            }
        } catch DaemonClientError.rpcError(let message, _) where message.hasPrefix("Unknown method:") {
            holderClaimSweepUnsupported = true
            holderClaimSweepLogger.notice("""
                The daemon has no holder.reconcileClaims; claim sweeps stop until the next connect \
                or state subscription
                """)
        } catch {
            holderClaimSweepLogger.debug(
                "holder claim sweep failed; the next tick sends again: \(error, privacy: .public)")
        }
    }

    /// What a successful connect does for the holder claim sweep. The new
    /// connection may reach a newer daemon than one that answered "unknown
    /// method", so sweeps are allowed again. `startSubscription` allows them
    /// again too, for a daemon replaced without a disconnect the app noticed.
    ///
    /// - Parameter sweepNow: Send a sweep at once. `connectAndLoadInitialState`
    ///   passes true. The poll tick's reconnect passes false, because the same
    ///   tick's own sweep follows, and one tick never sends two.
    func holderClaimSweepDidConnect(sweepNow: Bool) async {
        holderClaimSweepUnsupported = false
        if sweepNow { await sweepHolderClaims() }
    }

    /// What the poll tick does once its plain reconnect succeeds, a connect
    /// that loads no initial state: claim sweeps are allowed again (this
    /// tick's own sweep follows), the spawn preferences and foreground state
    /// go to the daemon, which may be a new one, and the phone status is read
    /// again in a task of its own.
    ///
    /// When no remote load has succeeded yet (`remoteMirrorLoaded`), as after
    /// a launch that never connected, the remote list is loaded here too, so
    /// a banner click held for it is answered by this tick rather than on the
    /// next unrelated `.remoteSessionsChanged`. The answer waits for the
    /// tick's `refreshAll()`, which loads the repos and worktrees it is also
    /// checked against (`remoteSessionLinkCanBeAnswered`).
    func pollTickDidReconnect() async {
        await holderClaimSweepDidConnect(sweepNow: false)
        pushClaudeSpawnPreferences()
        pushForegroundState()
        refreshPhoneAtConnect()
        if !remoteMirrorLoaded {
            await refreshRemote()
        }
    }

    /// Poll daemon for state changes every 2 seconds.
    private func startPolling() {
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // First, and whatever the connection state: while the daemon
                // cannot be reached, nothing else expires a held banner click.
                self.pollTickDidFire()
                // Whether this tick connected through `startDaemonAndConnect`,
                // whose `connectAndLoadInitialState` sends a claim sweep of its
                // own. This tick's sweep then stays out, so one tick never
                // sends two.
                var connectSentSweep = false
                // Connection/reconnection stays OUTSIDE the in-flight guard so a
                // dropped socket is retried every tick even while a slow refresh
                // is still draining; only the refresh (the list RPCs) is guarded.
                if !self.isConnected {
                    // Try to start the daemon if socket doesn't exist
                    if !FileManager.default.fileExists(atPath: TBDConstants.socketPath) {
                        await self.startDaemonAndConnect()
                        connectSentSweep = true
                    } else {
                        let didConnect = await self.daemonClient.connect()
                        self.isConnected = didConnect
                        if didConnect {
                            await self.pollTickDidReconnect()
                        } else if !AppState.pidFilePointsAtLiveDaemon() {
                            // The socket file exists but nothing accepted the
                            // connection, and the pid file doesn't name a live
                            // TBDDaemon — stale leftovers (e.g. after a
                            // reboot). Let startDaemonAndConnect clean them up
                            // and respawn. A live daemon is never touched:
                            // transient connect failures with a healthy pid
                            // stay on the plain retry path above.
                            await self.startDaemonAndConnect()
                            connectSentSweep = true
                        }
                    }
                    if !self.isConnected { return }
                }
                // The block above runs only while `isConnected` is false, so it
                // never sees a sidecar that dropped on its own while the app
                // stayed connected. This does, and it is paced inside — free
                // while the sidecar is up, and backed off so a second app
                // instance cannot make the two take it from each other every
                // tick.
                await self.daemonClient.reconnectSidecarIfDown(.poll)
                // The holder claim sweep runs beside the refresh, outside its
                // guard and under its own single-flight flag: a slow refresh
                // cannot starve it, and a slow sweep cannot hold up the
                // refresh.
                if !connectSentSweep {
                    Task { @MainActor [weak self] in await self?.sweepHolderClaims() }
                }
                // Guard the whole refresh cycle (refreshAll + the every-15th
                // pr.list) so a slow daemon can never stack overlapping cycles or
                // run them concurrently. pollCycle is advanced only when a cycle
                // actually RUNS — skipped ticks don't burn the PR counter, so the
                // expensive pr.list still lands ~every 15 executed cycles rather
                // than drifting earlier off wall-clock ticks that did no work.
                await self.runPollCycleIfIdle {
                    await self.retryDaemonCapabilitiesIfMissing()
                    self.retryPendingPanelTabSyncs()
                    await self.refreshAll()
                    await self.retryRemoteLoadForHeldClick()
                    if self.subscriptionTask == nil || self.subscriptionTask?.isCancelled == true {
                        self.startSubscription()
                    }
                    self.pollCycle += 1
                    if self.pollCycle % 15 == 0 {
                        await self.refreshPRStatuses()
                        await self.refreshDevServerSummary()
                    }
                    // ~every 150 executed cycles (~5 minutes at the ~2s tick).
                    // The daemon's checker runs hourly, so polling it faster
                    // would only re-read the same cached observation; slower
                    // and a notice could sit unseen for most of an hour.
                    if self.pollCycle % 150 == 0 {
                        await self.checkDaemonBuildIdentity()
                    }
                }
            }
        }
    }

    // MARK: - Connection

    /// Connect to the daemon and fetch initial state.
    /// The daemon client will attempt to auto-start tbdd if not running.
    func connectAndLoadInitialState() async {
        let didConnect = await daemonClient.connect()
        isConnected = didConnect
        if didConnect {
            // Fetch capabilities BEFORE refreshAll: terminal views are created
            // as soon as worktree/terminal state lands, and they should see the
            // daemon's flags rather than nil.
            await fetchDaemonCapabilitiesAtConnect()
            await refreshAll()
            // Restore persisted selection before notifying the daemon — the RPC
            // below captures `selectedWorktreeIDs` so the daemon learns the real
            // selection from the previous session. `allWorktrees` includes
            // scratch spaces (populated by refreshAll() above), so a persisted
            // scratch selection survives relaunch instead of being filtered out.
            restoreSavedSelection(validWorktreeIDs: allWorktrees.map(\.id))
            // Expand any repo whose worktree is now selected but was collapsed,
            // so the restored row is visible in the sidebar.
            for id in selectedWorktreeIDs {
                expandRepoContaining(worktreeID: id)
            }
            await loadModelProfiles()
            await loadHibernationConfig()
            await loadGCConfig()
            await refreshRemote()
            startSubscription()
            await refreshPRStatuses()
            await refreshDevServerSummary()
            refreshPhoneAtConnect()
            pushClaudeSpawnPreferences()
            pushForegroundState()
            // Last, so the initial load never waits on it.
            await holderClaimSweepDidConnect(sweepNow: true)
        } else {
            logger.warning("Could not connect to daemon — is tbdd running?")
        }
        isInitialStateLoaded = true
        if let pendingID = pendingDeepLinkID {
            let pendingTerminalID = pendingDeepLinkTerminalID
            pendingDeepLinkID = nil
            pendingDeepLinkTerminalID = nil
            navigateToWorktree(pendingID, terminalID: pendingTerminalID)
        }
        // Replays a held banner click only if the lists and `refreshRemote()`
        // above all loaded. After a failed connect or load the click stays
        // held until a later load completes them.
        drainPendingRemoteSessionLink()
        if didConnect {
            Task { [weak self] in
                guard let self else { return }
                await self.checkDaemonBuildIdentity()
            }
            Task { [weak self] in
                guard let self else { return }
                await self.cliInstallerCoordinator.checkOnLaunch()
            }
            Task { [weak self] in
                guard let self else { return }
                await self.legacyHooksCoordinator.checkOnLaunch()
            }
        }
    }

    /// Menu entry point — install or refresh the `tbd` CLI symlink.
    func installCLITool() async {
        await cliInstallerCoordinator.runFromMenu()
    }

    /// Menu entry point — review and (optionally) remove TBD's legacy
    /// hook entries from the user's `~/.claude/settings.json`.
    func migrateClaudeHooks() async {
        await legacyHooksCoordinator.runFromMenu()
    }

    /// Launch the daemon process and connect.
    func startDaemonAndConnect() async {
        // Check if daemon is already running. The pid file alone can't be
        // trusted: it survives reboots and the recorded pid can be recycled
        // by an unrelated process, which made the app skip spawning and fail
        // to connect to a dead socket forever. Validate that the pid is a
        // live TBDDaemon before skipping the spawn.
        let pidPath = TBDConstants.pidFilePath
        if let pidStr = try? String(contentsOfFile: pidPath, encoding: .utf8),
           let pid = DaemonLiveness.pid(fromPidFileContents: pidStr) {
            if DaemonLiveness.isLiveTBDDaemon(pid: pid) {
                // Daemon is running, just connect
                await connectAndLoadInitialState()
                return
            }
            // Stale pid file — dead pid, or pid recycled by another process
            // (e.g. after a reboot). Remove it so the spawn below starts from
            // a clean slate.
            //
            // The socket file is deliberately left where it is. Clearing the
            // rendezvous path is the job of whoever is about to bind it, and
            // the daemon spawned below does exactly that in its own
            // `SocketServer.start()`.
            //
            // What removing it here can cost is a live daemon's rendezvous:
            // the pid file reads as stale for as long as a successor has bound
            // the socket without having rewritten the pid file yet, and
            // deleting the socket there leaves that successor accepting on a
            // listener no client can reach.
            //
            // What it buys, against that, is bounded. It is not true that the
            // bind below always eventually runs: this method returns early
            // when no TBDDaemon binary is found and when `process.run()`
            // throws, and even on the spawned path `Daemon.start()` can throw
            // between its own pid-file cleanup and the socket bind hundreds of
            // lines later. So a stale socket file can outlive this branch. It
            // is left anyway, because an unbound socket file behaves to a
            // client exactly like a missing one — `connect(2)` fails either
            // way — while an unlinked live one silently strands a working
            // daemon.
            logger.warning("""
            Stale daemon pid file: pid \(pid, privacy: .public) is not a live \
            TBDDaemon — removing the pid file before spawning
            """)
            try? FileManager.default.removeItem(atPath: pidPath)
        }

        // Find TBDDaemon binary using sibling and source-worktree candidates
        let sourceWorktreePath = SourceWorktreePathResolver.resolve(
            bundleURL: Bundle.main.bundleURL,
            executablePath: Bundle.main.executablePath
        )
        let candidates = DaemonCandidateFinder.daemonCandidatePaths(
            appExecutablePath: Bundle.main.executablePath,
            sourceWorktreePath: sourceWorktreePath
        )

        var tbddPath: String?
        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                tbddPath = path
                break
            }
        }

        guard let path = tbddPath else {
            let candidateList = candidates.isEmpty
                ? "no candidates found"
                : "tried: " + candidates.joined(separator: ", ")
            let message = "Could not find TBDDaemon binary (\(candidateList)). "
                + "Try running scripts/restart.sh from your worktree."
            showAlert(message, isError: true)
            return
        }

        logger.info("Starting daemon from: \(path)")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.standardOutput = FileHandle(forWritingAtPath: "/tmp/tbdd.log") ?? .nullDevice
        process.standardError = FileHandle(forWritingAtPath: "/tmp/tbdd.log") ?? .nullDevice
        do {
            try process.run()
        } catch {
            showAlert("Failed to start daemon: \(error)", isError: true)
            return
        }

        // Wait for socket
        for _ in 0..<20 {
            // swiftlint:disable:next no_raw_task_sleep - legacy sleep, see docs/specs/2026-07-24-test-hardening-design.md
            try? await Task.sleep(for: .milliseconds(200))
            if FileManager.default.fileExists(atPath: TBDConstants.socketPath) {
                break
            }
        }

        await connectAndLoadInitialState()
    }

    /// True when the daemon pid file exists and names a live TBDDaemon
    /// process. Used by the reconnect poll to distinguish "daemon busy /
    /// transient connect failure" (retry) from "stale socket + pid file left
    /// behind by a reboot or crash" (clean up and respawn).
    nonisolated static func pidFilePointsAtLiveDaemon(
        pidFilePath: String = TBDConstants.pidFilePath
    ) -> Bool {
        guard let contents = try? String(contentsOfFile: pidFilePath, encoding: .utf8),
              let pid = DaemonLiveness.pid(fromPidFileContents: contents)
        else { return false }
        return DaemonLiveness.isLiveTBDDaemon(pid: pid)
    }

    // MARK: - Refresh

    /// Refresh all state from the daemon.
    ///
    /// Ends by replaying a held remote banner click, which may have been
    /// waiting for these lists: after a launch that could not connect, the
    /// poll's reconnect can load the remote mirror before the first list load
    /// succeeds (`drainPendingRemoteSessionLink`).
    func refreshAll() async {
        await refreshRepos()
        await refreshWorktrees()
        await refreshNotifications()
        drainPendingRemoteSessionLink()
    }

    /// Refresh the repo list. Only updates if data changed.
    ///
    /// Refreshes overlap: the poll, adding or relocating a repo and the
    /// initial load each send one. Each fetch is numbered when sent, and a
    /// result that lands after a later fetch's result has been applied is
    /// dropped whole, since the later list read the daemon after it did.
    ///
    /// The registry filter's toggles still in flight, or committed after this
    /// fetch was sent, are laid over the fetched list, and the filter's
    /// mirror is set from the result; then the one-time copy of the old
    /// `UserDefaults` set is started in a task of its own, so this refresh
    /// and the rest of `refreshAll()` do not wait for its calls
    /// (`AppState+SidebarRegistryFilter.swift`).
    func refreshRepos() async {
        let fetchNumber = nextRepoFetchNumber
        nextRepoFetchNumber += 1
        do {
            let fetchedRepos = try await reposFetcher()
            if let applied = lastAppliedRepoFetchNumber, fetchNumber < applied {
                logger.debug("Dropping repo fetch \(fetchNumber, privacy: .public): fetch \(applied, privacy: .public) was sent later and is already applied")
                return
            }
            lastAppliedRepoFetchNumber = fetchNumber
            let merged = mergingRegistryFilterToggles(into: fetchedRepos, fetchNumber: fetchNumber)
            if merged != repos {
                repos = merged
                updateNavigationFlags()
            }
            reposLoaded = true
            pruneExpandedSidebarGroups(repoIDs: Set(fetchedRepos.map(\.id)))
            retireRegistryFilterLegacySeedIfSettled(appliedFetch: fetchNumber)
            syncSidebarRegistryRemoteHiddenRepoIDs()
            startLegacyRegistryFilterCopyIfNeeded()
        } catch {
            logger.error("Failed to list repos: \(error)")
            handleConnectionError(error)
        }
    }

    /// Refresh worktrees for all repos (or a specific repo).
    /// Fetches active and main worktrees; archived rows are excluded here because
    /// the archived view has its own paginated fetch (refreshArchivedWorktrees).
    func refreshWorktrees(repoID: UUID? = nil) async {
        // Numbered when sent, scoped or not. A result numbered below
        // `worktreeFetchFence` was requested before a move's RPC succeeded, so
        // its list may have read the daemon before that commit: the list is
        // not assigned, rather than allowed to undo the move. The rest of the
        // poll reads RPCs of its own and runs as usual.
        let fetchNumber = nextWorktreeFetchNumber
        nextWorktreeFetchNumber += 1
        do {
            // Single RPC — fetch non-archived worktrees only.
            // Absent rows satisfy reconcileTombstones identically to status==.archived
            // (both confirm the tombstone), so tombstone reconciliation is unaffected.
            let allWts = try await worktreesFetcher(repoID)
            // The fence covers the worktree lists and what is tied to them:
            // retiring settled moves and reconciling tombstones, both of which
            // read this result as the daemon's current state. Terminals,
            // notes, tab readiness and pane histories come from their own
            // RPCs, sent after this one returned, so a fenced poll still
            // applies them.
            let listsAreFenced = fetchNumber < worktreeFetchFence
            if listsAreFenced {
                logger.debug("Keeping the worktree lists over fetch \(fetchNumber, privacy: .public): sent before a move committed (fence \(self.worktreeFetchFence, privacy: .public))")
            } else {
                // A fetch at or above a succeeded move's fence read its
                // commit, so that move leaves the overlay before the result is
                // applied: the daemon's state is the truth from here,
                // including any later writer's move of the same rows, which
                // re-applying the move would undo.
                retireSettledWorktreeMoves(appliedFetch: fetchNumber)
                // Drop tombstones the daemon has confirmed (or that outlived the TTL) so a
                // stale poll predating an archive cannot resurrect the row.
                // Reconcile only on the unscoped path: a scoped allWts omits other repos'
                // worktrees, which would look absent and evict their tombstones prematurely.
                if repoID == nil {
                    recentlyArchivedWorktreeIDs = AppState.reconcileTombstones(
                        recentlyArchivedWorktreeIDs,
                        daemonWorktrees: allWts,
                        now: Date()
                    )
                }
            }
            let fetched = AppState.visibleWorktrees(
                from: allWts,
                tombstones: Set(recentlyArchivedWorktreeIDs.keys)
            )
            // Only the unscoped list names every worktree: a tab close whose
            // delete got no answer, in a worktree it no longer holds, has no
            // terminal list coming to settle it. Read under the same fence as
            // the tombstones, as the daemon's current state.
            if repoID == nil, !listsAreFenced {
                letGoOfUnansweredCloses(outside: Set(fetched.map(\.id)).union(pendingWorktreeIDs))
            }

            // Seed PR status from the persisted value so the PR icon shows immediately
            // on cold start. Only fill gaps — never overwrite a fresher live entry
            // populated by refreshPRStatuses().
            for wt in fetched where prStatuses[wt.id] == nil {
                if let pr = wt.prStatus {
                    prStatuses[wt.id] = pr
                }
            }
            // Same rule for the attempt outcome: seed the persisted one on cold
            // start so a row shows "not reconfirmed" from the first frame
            // instead of looking freshly confirmed, and never overwrite a live
            // entry.
            for wt in fetched where prObservations[wt.id] == nil {
                if let observation = wt.prObservation {
                    prObservations[wt.id] = observation
                }
            }

            // A revive that was gated by a blocking preSession hook lingers
            // `.inFlight` until the daemon reports the row `.active` — this
            // periodic refresh is where that flip is observed.
            promoteRevivedWorktrees(observing: allWts)

            // A fenced fetch leaves both lists as the app holds them.
            var listsChanged = false
            if !listsAreFenced, let repoID {
                // Preserve optimistic placeholders the daemon doesn't know about yet
                let placeholders = (worktrees[repoID] ?? []).filter { pendingWorktreeIDs.contains($0.id) }
                var merged = fetched + placeholders
                // Re-apply this app's moves still in flight, so a result that
                // predates one leaves the rows where the drop put them.
                if !pendingWorktreeMoves.isEmpty {
                    var candidate = worktrees
                    candidate[repoID] = merged
                    merged = Self.applyingMoves(
                        pendingWorktreeMoves, worktrees: candidate, scratch: scratchWorktrees
                    ).worktrees[repoID] ?? merged
                }
                if merged != worktrees[repoID] ?? [] {
                    let previous = (worktrees[repoID] ?? []).map(\.id)
                    worktrees[repoID] = merged
                    listsChanged = true
                    forgetDevServerState(droppedFrom: previous, keeping: Set(merged.map(\.id)))
                }
            } else if !listsAreFenced {
                var grouped: [UUID: [Worktree]] = [:]
                var scratch: [Worktree] = []
                for wt in fetched {
                    // Scratch spaces (repoID == nil) don't belong to any repo group;
                    // they're surfaced separately (see the Scratch sidebar section).
                    guard let rid = wt.repoID else {
                        scratch.append(wt)
                        continue
                    }
                    grouped[rid, default: []].append(wt)
                }
                // Preserve optimistic placeholders the daemon doesn't know about yet
                for (rid, wts) in worktrees {
                    for wt in wts where pendingWorktreeIDs.contains(wt.id) {
                        grouped[rid, default: []].append(wt)
                    }
                }
                // Re-apply this app's moves still in flight before comparing,
                // so a result that predates one produces the lists the app
                // already holds and publishes nothing.
                let overlaid = Self.applyingMoves(pendingWorktreeMoves, worktrees: grouped, scratch: scratch)
                grouped = overlaid.worktrees
                scratch = overlaid.scratch
                let previousIDs = worktrees.values.joined().map(\.id) + scratchWorktrees.map(\.id)
                if grouped != worktrees {
                    worktrees = grouped
                    listsChanged = true
                }
                let sortedScratch = scratch.sorted(by: Worktree.precedesSibling)
                if sortedScratch != scratchWorktrees {
                    scratchWorktrees = sortedScratch
                    listsChanged = true
                }
                forgetDevServerState(
                    droppedFrom: previousIDs,
                    keeping: Set(grouped.values.joined().map(\.id) + sortedScratch.map(\.id)))
            }
            // Restored history is computed against these lists; recompute the
            // arrows now that they have loaded (no save — nothing changed).
            if listsChanged {
                updateNavigationFlags()
            }
            if repoID == nil {
                worktreesLoaded = true
            }

            // Single RPC — fetch all terminals, group client-side
            let terminalSnapshotGeneration = terminalReplacementObservationGeneration
            let allTerminals = try await terminalsListFetcher()
            let terminalsByWorktree = Dictionary(grouping: allTerminals, by: { $0.worktreeID })
            let visibleWorktreeIDs = Set(fetched.map(\.id))
            for wtID in visibleWorktreeIDs {
                adoptTerminalSnapshot(
                    terminalsByWorktree[wtID] ?? [],
                    worktreeID: wtID,
                    startedAtReplacementGeneration: terminalSnapshotGeneration
                )
            }

            // Fetch all notes, group client-side
            // Ask only for the worktrees about to be rendered. The grouping
            // below keys by worktree and then reads only `visibleWorktreeIDs`,
            // so every other row is decoded and thrown away — payload and JSON
            // decode spent for nothing, on a two-second poll. (PR #754's RPC
            // volume probe measured decoding as a standing multi-core load in
            // the app.) It saves no filesystem work: `note.list` does none.
            let allNotes = try await daemonClient.listNotes(
                worktreeIDs: Array(visibleWorktreeIDs)
            )
            adoptNotes(allNotes, worktreeIDs: visibleWorktreeIDs)

            // Prune slot histories only after every visible worktree's tabs
            // have been reconciled this cycle. Doing it inside the per-worktree
            // `reconcileTabs` loop above would run against a partially-populated
            // `tabs` on the first launch pass, deleting (and persisting as `[]`)
            // histories for worktrees not yet loaded — the pane back/forward
            // history was lost on every restart because of that.
            prunePaneHistories()

            // Each visible worktree's tabs have now been reconciled against a
            // fetch, through `adoptTerminalSnapshot` -> `reconcileTabs`. That
            // reconcile runs only when the terminal list changed, so readiness
            // is marked here, where the fetch was adopted, rather than inside
            // the reconciler: a worktree whose list was already current after
            // a resubscribe would otherwise never become ready.
            markPanelSyncReady(worktreeIDs: visibleWorktreeIDs)
        } catch {
            logger.error("Failed to list worktrees: \(error)")
            handleConnectionError(error)
        }
    }

    /// Refresh terminals for a specific worktree. Only updates if data changed.
    func refreshTerminals(worktreeID: UUID) async {
        do {
            let snapshotGeneration = terminalReplacementObservationGeneration
            let fetched = try await daemonClient.listTerminals(worktreeID: worktreeID)
            adoptTerminalSnapshot(
                fetched,
                worktreeID: worktreeID,
                startedAtReplacementGeneration: snapshotGeneration)
        } catch {
            logger.error("Failed to list terminals for worktree \(worktreeID): \(error)")
            handleConnectionError(error)
        }
    }

    /// Reconcile tabs with the current terminal list for a worktree.
    /// Removes tabs whose root terminal no longer exists. Adds tabs for
    /// terminals that aren't already represented (either as a tab root or
    /// embedded in another tab's split layout), except a closed tab's
    /// terminals while the close holds them (`closingTerminals`). Drops any
    /// note tab, with its layout: a note shows in the side panel as a
    /// worktree panel, never as a workspace tab, so one held in memory from an
    /// older build never shows.
    func reconcileTabs(worktreeID: UUID, terminals: [Terminal]) {
        // Capture the active tab's IDENTITY before touching the array: every
        // mutation below shifts indices, so a stored index re-binds to whatever
        // slid into its slot. The auto-close of the `setup` tab makes that a
        // routine event, not an edge case.
        let previousActiveTabID = explicitActiveTabID(worktreeID: worktreeID)
        var currentTabs = tabs[worktreeID] ?? []
        let terminalIDs = Set(terminals.map(\.id))

        // 1. Remove tabs whose root terminal no longer exists, and note
        //    tabs, and clean up their persisted layouts.
        currentTabs.removeAll { tab in
            let drops: Bool
            switch tab.content {
            case .terminal(let id): drops = !terminalIDs.contains(id)
            case .note: drops = true
            case .webview, .codeViewer, .liveTranscript: drops = false
            }
            if drops {
                layouts.removeValue(forKey: tab.id)
            }
            return drops
        }

        // 2. Now collect terminal IDs from surviving tabs' layouts.
        //    This must happen AFTER pruning so that dead tabs' children
        //    don't mask still-alive terminals that need new tabs.
        var terminalIDsInLayouts = Set<UUID>()
        for index in currentTabs.indices {
            let tab = currentTabs[index]
            if let layout = layouts[tab.id] {
                guard let scopedLayout = layout.removingTerminalPanes(notIn: terminalIDs) else {
                    layouts.removeValue(forKey: tab.id)
                    if case .terminal(let id) = tab.content, terminalIDs.contains(id) {
                        terminalIDsInLayouts.insert(id)
                    }
                    continue
                }
                if scopedLayout != layout {
                    layouts[tab.id] = scopedLayout
                    if case .pane(let content) = scopedLayout {
                        currentTabs[index].content = content
                    }
                }
                for id in scopedLayout.allTerminalIDs() {
                    terminalIDsInLayouts.insert(id)
                }
            } else {
                if case .terminal(let id) = tab.content, terminalIDs.contains(id) {
                    terminalIDsInLayouts.insert(id)
                }
            }
        }

        // 3. Add tabs for terminals not already in any surviving layout, but
        //    not for a closed tab's terminal the close still holds
        //    (`closingTerminals`).
        for terminal in terminals
        where !terminalIDsInLayouts.contains(terminal.id) && closingTerminals[terminal.id] == nil {
            currentTabs.append(TBDShared.Tab(
                id: terminal.id,
                content: .terminal(terminalID: terminal.id),
                label: initialTabLabel(for: terminal)
            ))
        }

        tabs[worktreeID] = currentTabs
        applyStoredOrder(worktreeID: worktreeID, anchor: .pinned(previousActiveTabID))
        // Re-fetch until the daemon has actually persisted tab order / active
        // tab. `worktreeTabOrders[worktreeID] != nil` was the old gate and it
        // latched on the empty response a poll gets while the daemon is still
        // mid-create, permanently stranding the worktree with no stored order
        // and no hydrated selection. The scheduler owns the dedup and the
        // attempt cap that keep this from becoming a poll loop.
        scheduleTabStateHydration(worktreeID: worktreeID)
    }

    /// Poll all cached PR statuses from the daemon (background, every ~30s).
    func refreshPRStatuses() async {
        do {
            let fetched = try await daemonClient.listPRStatuses()
            // Only update if changed to avoid unnecessary SwiftUI redraws.
            //
            // These two comparisons deliberately DO include `observedAt`, which
            // makes them true on every poll. That is the opposite of the rule
            // `PRStatus.sameValue(as:)` states for the daemon's persistence
            // decision, and the difference is the point: a write to SQLite is a
            // cost with no reader, while a republication here is how the age
            // these facts carry reaches the surfaces that render it. The PR
            // freshness surfaces (the sidebar row's PR tooltip and the status
            // bar's chips) read `now` when they render, so this republication
            // IS their ticker; suppressing it would freeze
            // "checked 25m ago" at whatever it said when the pull request last
            // actually changed. And it would save nothing either way — the
            // observations below carry a stamp that advances every attempt, so
            // the same rows are invalidated on the same cadence regardless.
            if fetched.statuses != prStatuses {
                prStatuses = fetched.statuses
            }
            if fetched.observations != prObservations {
                prObservations = fetched.observations
            }
        } catch {
            logger.error("Failed to list PR statuses: \(error)")
            handleConnectionError(error)
        }
        // Outside the `do`, deliberately. The two come from different daemon
        // paths — `pr.list` runs the git/`gh` poll, `pr.bindingsAll` is one
        // indexed read — so a GitHub hiccup must not also freeze the dropdown.
        // Same reasoning as `refreshPRStatus(worktreeID:)` below.
        await refreshPRBindings()
    }

    /// Fetch and publish EVERY worktree's PR bindings.
    ///
    /// One call, not a fan-out, and the "one" is what fixes the bug the
    /// per-worktree shape had: the app could only ask about worktrees it already
    /// knew had PRs (a branch-derived status, an existing binding, a tombstone,
    /// or the selection), so a worktree whose only PR was bound by the
    /// `gh pr create` hook — on a branch it never checked out, hence in no
    /// status cache — stayed invisible until the user selected it. That is the
    /// headline case of the multi-PR design, so the daemon reports the whole
    /// table and the app replaces its maps wholesale.
    ///
    /// The two surviving semantics:
    ///
    /// - a FAILED fetch keeps the previous maps. It is now one failure for the
    ///   whole fleet rather than one per worktree, so this early return is the
    ///   only thing standing between an RPC hiccup and every toolbar blanking at
    ///   once.
    /// - a worktree ABSENT from a SUCCESSFUL response loses its entry, so a
    ///   `tbd pr detach` is observed. `PRBindingRefresh.state(from:)` owns that,
    ///   which is how it can be asserted without a daemon.
    /// Returns **the state this call fetched**, or nil when the fetch failed.
    ///
    /// A caller that judges an outcome must read the returned value rather than
    /// the published maps, for two reasons. On failure the maps still hold the
    /// pre-call values, which look identical to "the write did nothing". And
    /// these maps are whole-fleet: another refresh already in flight can resolve
    /// after this one and publish its own snapshot over the top, so the maps
    /// are not reliably what this call saw even on success.
    @discardableResult
    func refreshPRBindings() async -> PRBindingRefresh.State? {
        prBindingsRefreshSeq += 1
        let seq = prBindingsRefreshSeq
        let result: PRBindingsAllResult
        do {
            result = try await prBindingsFetcher()
        } catch {
            // Leave the previous values in place — a failed fetch is not
            // evidence that any worktree lost its PRs.
            logger.error("Failed to list PR bindings: \(String(describing: error), privacy: .public)")
            return nil
        }
        let next = PRBindingRefresh.state(from: result)
        // What is already on screen came from a refresh that started LATER than
        // this one, so this response is stale — return it to our own caller, who
        // asked for it, but do not put an older snapshot back on screen. Without
        // this a poll issued a moment before an untrack can land after it and
        // bring the chip back.
        //
        // The comparison is against what has been PUBLISHED, not against what
        // has merely started: a later refresh that failed returned above without
        // touching these maps, and withholding this call's good data on account
        // of it would leave the fleet on a snapshot older than either. Both
        // counters are read and written on the main actor with no await in
        // between, so no second racy read is involved.
        guard seq > prBindingsPublishedSeq else { return next }
        prBindingsPublishedSeq = seq
        if next.bindings != prBindings { prBindings = next.bindings }
        if next.detachedCounts != prDetachedCounts { prDetachedCounts = next.detachedCounts }
        return next
    }

    /// Untrack one PR from one worktree — the status bar chip's xmark.
    ///
    /// Tombstoning, not deleting, which is what `pr.detach` already does; the
    /// app adds no durability story of its own. The bindings are refreshed on
    /// the way out rather than waiting for the next poll, so the chip leaves
    /// the bar as part of the gesture.
    ///
    /// Success is judged on the **outcome, not the returned flag**. A
    /// `detached: false` usually means the PR was already tombstoned — the user
    /// asked for it to be gone and it is — but the daemon also reports false
    /// when it declines to record a tombstone for a PR outside the worktree's
    /// repo, and that one leaves the chip where it was. Rather than teach the
    /// app which false is which, this re-reads the bindings it just refreshed
    /// and speaks up only if the chip the user clicked is still there. That
    /// also covers the case no flag could describe: a concurrent bind putting
    /// the PR straight back.
    ///
    /// A thrown error is the other failure, and it gets the same toast: the
    /// chip would otherwise stay put with nothing said.
    ///
    /// `url` is optional and `number` is not: a chip lifted from a legacy
    /// cached status can carry a url that will not parse, and the daemon
    /// resolves a bare number against the worktree's own repo.
    func detachPR(worktreeID: UUID, url: String?, number: Int) async {
        do {
            _ = try await prDetacher(worktreeID, url, number)
        } catch {
            logger.error("""
                Failed to detach PR #\(number, privacy: .public) from worktree \
                \(worktreeID, privacy: .public): \
                \(String(describing: error), privacy: .public)
                """)
            showTransientToast("Could not stop tracking PR #\(number)", style: .error)
            handleConnectionError(error)
            return
        }
        // Judged on WHAT THIS CALL FETCHED, never on the published maps. A
        // failed refresh leaves them holding their pre-call values, which read
        // exactly like a detach that did nothing; and a whole-fleet refresh
        // already in flight can land afterwards and publish its own snapshot
        // over the top. Either would report a detach that succeeded as a
        // failure, which is its own kind of lie.
        guard let refreshed = await refreshPRBindings() else { return }
        let stillTracked = PRBindingPresentation.effectiveBindings(
            refreshed.bindings[worktreeID] ?? [],
            legacyStatus: prStatuses[worktreeID],
            worktreeID: worktreeID,
            detachedCount: refreshed.detachedCounts[worktreeID] ?? 0
        ).contains { $0.number == number }
        guard stillTracked else { return }
        logger.error("""
            Detach of PR #\(number, privacy: .public) from worktree \
            \(worktreeID, privacy: .public) left the binding in place
            """)
        showTransientToast("PR #\(number) is still tracked here", style: .error)
    }

    /// Trigger an immediate PR refresh for one worktree (on-select).
    func refreshPRStatus(worktreeID: UUID) async {
        do {
            let refreshed = try await daemonClient.refreshPRStatus(worktreeID: worktreeID)
            if refreshed.status != prStatuses[worktreeID] {
                prStatuses[worktreeID] = refreshed.status
            }
            // A nil observation means no attempt was made at all (the daemon
            // no longer knows the worktree) — leave whatever is on record
            // rather than erasing it into a third meaning.
            if let observation = refreshed.observation, observation != prObservations[worktreeID] {
                prObservations[worktreeID] = observation
            }
        } catch {
            logger.error("Failed to refresh PR status for \(worktreeID): \(error)")
            handleConnectionError(error)
        }
        // Bindings are fetched even when the status refresh failed: the two
        // come from different daemon paths (a `gh` call versus one indexed
        // SELECT), so a GitHub hiccup must not also blank the dropdown. The
        // whole fleet comes back rather than this worktree alone — it is one
        // round trip either way, and a targeted fetch is what left hook-bound
        // worktrees invisible until they were selected.
        await refreshPRBindings()
    }

    /// Refresh unread notifications from the daemon.
    /// While TBD is active, notifications for currently visible worktrees
    /// (selected or pinned) are automatically marked as read so the badge
    /// never appears while the user is looking at the terminal. While it is in
    /// the background nothing is attended, so every unread stays unread.
    func refreshNotifications() async {
        do {
            let fetched = try await daemonClient.listNotifications()

            // Auto-mark-as-read for worktrees the user is currently looking at
            let attended = attendedWorktreeIDs
            let toMarkRead = Self.worktreeIDsToAutoMarkRead(unreadSummaries: fetched, visible: attended)
            for worktreeID in toMarkRead {
                do {
                    try await daemonClient.markNotificationsRead(worktreeID: worktreeID)
                } catch {
                    logger.warning("Failed to auto-mark-read for \(worktreeID): \(error)")
                }
            }

            // Only include notifications for unattended worktrees in UI state
            let filtered = fetched.filter { !attended.contains($0.key) }
            if filtered != unreadByWorktree {
                unreadByWorktree = filtered
            }
        } catch {
            logger.error("Failed to list notifications: \(error)")
            handleConnectionError(error)
        }
    }

    /// Pure mirror of `refreshNotifications`' auto-mark-read reconcile: a
    /// `notifications.markRead` RPC is due only for worktrees that BOTH have
    /// unread rows (present in the daemon's unread-only summary) AND are in
    /// `visible` — which the caller passes as `attendedWorktreeIDs`, the
    /// worktrees visible while TBD is active. Keying off the fetched summary is
    /// load-bearing in two directions: idle poll ticks (no unread anywhere)
    /// fire zero RPCs, and a notification arriving while its worktree is
    /// already visible is still marked read on the next tick. A guard on
    /// `unreadByWorktree` would break the latter — it excludes attended
    /// worktrees by construction, so an arrive-while-visible notification
    /// would never qualify and would resurface as unread once the worktree
    /// left view.
    nonisolated static func worktreeIDsToAutoMarkRead(
        unreadSummaries: [UUID: UnreadSummary],
        visible: Set<UUID>
    ) -> [UUID] {
        unreadSummaries.keys.filter { visible.contains($0) }
    }

    /// UserDefaults key for the WIP terminal-auto-resize feature. Off by
    /// default — the feature opens new terminals at the main area's size and
    /// broadcasts that size to the daemon on app resize, which resizes every
    /// holder session no pane is showing. See `mainAreaTerminalSize()` and
    /// `scheduleMainAreaSizeBroadcast()` for the two enforcement points.
    /// Settings UI toggle lives in the "Experimental" section of the Terminal
    /// settings tab.
    static let terminalAutoResizeKey = "enableTerminalAutoResize"

    /// UserDefaults key for the experimental Metal terminal renderer. When on,
    /// every terminal surface calls `applyMetalRendererPreference(enabled:)` on
    /// the view it has just built, swapping SwiftTerm's CoreGraphics draw path
    /// for its GPU one. Off by default: replacing a load-bearing rendering path is
    /// exactly the category that ships default-off and soaks first.
    ///
    /// App-side `UserDefaults` rather than a daemon `config` column because the
    /// behavior is entirely app-side rendering with no daemon participation —
    /// the same placement as `enableTranscriptKey`, and on the same store as it:
    /// the Settings toggle binds `@AppStorage`, which always targets
    /// `UserDefaults.standard`, so every reader must land on `.standard` too or
    /// the writer and the readers drift apart and the toggle stops doing
    /// anything. Reads go through `metalTerminalRendererEnabled(defaults:)` —
    /// never `bool(forKey:)` — so "nobody has chosen" stays distinguishable
    /// from an explicit `false`.
    static let useMetalTerminalRendererKey = "useMetalTerminalRenderer"

    /// The one default for `useMetalTerminalRendererKey`, for the reason
    /// spelled out on `enableTranscriptDefault`. Off until the A/B against a
    /// standalone emulator says otherwise; graduation is a one-line change
    /// here, which reaches everyone who never touched the toggle while
    /// preserving every deliberate opt-out.
    static let useMetalTerminalRendererDefault = false

    /// Whether newly created terminal views should request SwiftTerm's Metal
    /// renderer. Three-state read: an unset key takes the shipped default, and
    /// an explicit `false` survives a change to that constant.
    ///
    /// Only `makeNSView` consults this, so flipping the toggle applies to
    /// terminals opened afterwards — the Settings copy says so, and an app
    /// restart is the way to move every already-open terminal at once.
    static func metalTerminalRendererEnabled(defaults: UserDefaults = .standard) -> Bool {
        metalTerminalRendererEnabled(stored: defaults.object(forKey: useMetalTerminalRendererKey) as? Bool)
    }

    /// The three-state decision on its own, with the shipped default injected.
    ///
    /// Split out so a test can prove the property that makes graduation safe:
    /// `nil` — nobody chose — follows `shippedDefault`, while an explicit
    /// `false` holds against a `shippedDefault` of `true`. Reading through
    /// `bool(forKey:)` instead would collapse those two into one.
    static func metalTerminalRendererEnabled(
        stored: Bool?,
        shippedDefault: Bool = useMetalTerminalRendererDefault
    ) -> Bool {
        stored ?? shippedDefault
    }

    /// UserDefaults key for the libghostty terminal engine. When on, holder
    /// panels and local PTY terminals (remote attach and remote sign-in)
    /// opened afterwards are built on `GhosttyEngine` instead of
    /// `SwiftTermEngine`; tmux panels stay on SwiftTerm whatever it says. On
    /// by default (`ghosttyTerminalEngineDefault`). The
    /// Settings → Terminal → Experimental toggle turns it off by storing an
    /// explicit `false`, which holds. Design:
    /// `docs/specs/2026-11-07-libghostty-terminal-engine-design.md` and
    /// `docs/specs/2026-11-13-swiftterm-retirement-design.md`.
    ///
    /// App-side `UserDefaults`, on `.standard` in the app, for the reasons on
    /// `useMetalTerminalRendererKey`. Nothing writes it except a person
    /// choosing, so an unset key means nobody has chosen. Reads go through
    /// `ghosttyTerminalEngineEnabled(defaults:)`, never `bool(forKey:)`.
    static let useGhosttyTerminalEngineKey = "useGhosttyTerminalEngine"

    /// The one default for `useGhosttyTerminalEngineKey`: on. It reaches
    /// everyone who never chose, and every explicit `false` holds against it.
    static let ghosttyTerminalEngineDefault = true

    /// Whether terminals opened now should be built on libghostty, where their
    /// host allows it (`TerminalEngineFactory.requestedKind`). Three-state: an
    /// unset key takes `shippedDefault`, and an explicit `false` or `true`
    /// holds against any change to it. `defaults` has no default value on
    /// purpose: the store is an `AppState`'s, never an implicit `.standard`.
    static func ghosttyTerminalEngineEnabled(
        defaults: UserDefaults,
        shippedDefault: Bool = ghosttyTerminalEngineDefault
    ) -> Bool {
        ghosttyTerminalEngineEnabled(
            stored: defaults.object(forKey: useGhosttyTerminalEngineKey) as? Bool,
            shippedDefault: shippedDefault)
    }

    /// The three-state decision on its own: nil, nobody chose, follows
    /// `shippedDefault`.
    static func ghosttyTerminalEngineEnabled(
        stored: Bool?,
        shippedDefault: Bool = ghosttyTerminalEngineDefault
    ) -> Bool {
        stored ?? shippedDefault
    }

    /// This app's reading of `useGhosttyTerminalEngineKey`, from the store it
    /// was built with: `.standard` in the app, an isolated suite in a test.
    var ghosttyTerminalEngineEnabled: Bool {
        Self.ghosttyTerminalEngineEnabled(defaults: userDefaults)
    }

    /// The Settings → Terminal → Experimental toggle for the flag, bound
    /// through `TerminalSettingsView.ghosttyEngineBinding(_:)`. It reads the
    /// observed `ghosttyTerminalEngineFlag`, so the toggle, the tabs' engine
    /// labels and the Terminal menu show one value, and it writes the key to
    /// this AppState's own store, the one every holder panel and local PTY
    /// decides its engine from: `.standard` in the app, an isolated suite in a
    /// test. Never `@AppStorage`, which would write `.standard` whatever store
    /// this AppState was built with.
    ///
    /// Off is stored as an explicit `false`, never by removing the key, so the
    /// choice holds when `ghosttyTerminalEngineDefault` changes. The mirror is
    /// refreshed at once rather than left to the key-value observation, so the
    /// toggle reads back what was just set.
    var ghosttyTerminalEngineSetting: Bool {
        get { ghosttyTerminalEngineFlag }
        set {
            userDefaults.set(newValue, forKey: Self.useGhosttyTerminalEngineKey)
            refreshGhosttyTerminalEngineFlag()
        }
    }

    /// Reads the flag into `ghosttyTerminalEngineFlag`, then keeps it current
    /// for as long as this AppState lives. The handler runs on whichever
    /// thread wrote the key; the weak reference is read on the main thread.
    private func watchGhosttyTerminalEngineFlag() {
        refreshGhosttyTerminalEngineFlag()
        ghosttyTerminalEngineFlagObservation = userDefaults.observe(
            \.useGhosttyTerminalEngine
        ) { [weak self] _, _ in
            AppState.performOnMain { self?.refreshGhosttyTerminalEngineFlag() }
        }
    }

    /// Sends each change of the mirror to `onEngineNotice`, including the
    /// first read at launch when the flag is on. A terminal built while the
    /// flag is off logs no engine notice, so the latency probe reads this line
    /// to know that an arm's latest engine notice may be stale.
    private func refreshGhosttyTerminalEngineFlag() {
        let enabled = ghosttyTerminalEngineEnabled
        if ghosttyTerminalEngineFlag != enabled {
            ghosttyTerminalEngineFlag = enabled
            onEngineNotice(.experiment(enabled: enabled))
        }
    }

    /// Runs `body` on the main actor: at once when already on the main
    /// thread, otherwise on the next main-loop turn.
    nonisolated private static func performOnMain(_ body: @escaping @MainActor @Sendable () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { body() }
        } else {
            DispatchQueue.main.async { MainActor.assumeIsolated { body() } }
        }
    }

    /// UserDefaults key for showing the sidebar's Scratch section (repo-less
    /// scratch spaces). Default on.
    static let showScratchSectionKey = "showScratchSection"

    /// UserDefaults key for the Claude tab hover card (account email, profile,
    /// 5h/weekly usage, spawn time). Default on; the Settings → Claude toggle
    /// turns it off for users who find the hover card noisy.
    static let showClaudeTabUsageTooltipKey = "showClaudeTabUsageTooltip"

    /// UserDefaults key for where a sidebar project row's disclosure chevron
    /// sits. Off — the default, and what shipped before this setting existed —
    /// leaves it immediately after the project name, hover-gated with the
    /// row's `+`. On moves it before the name, always mounted, so every row's
    /// chevron lines up in one column; the sidebar's titles and rows shift
    /// right to clear that column with it (`SidebarHeaderMetrics`).
    ///
    /// Read via `@AppStorage` in the view layer;
    /// `SidebarHeaderMetrics.chevronMounted(beforeTitle:revealed:)` is the
    /// pure form of the gate the two placements disagree about.
    static let chevronBeforeProjectNameKey = "chevronBeforeProjectName"

    /// The one default for `chevronBeforeProjectNameKey`. Every read site —
    /// the Settings toggle and each view's `@AppStorage` — must spell the
    /// default with this constant rather than a bare literal, for the reason
    /// spelled out on `enableTranscriptDefault`. Off: nobody's sidebar moves
    /// until they ask for it.
    static let chevronBeforeProjectNameDefault = false

    /// UserDefaults key for whether the sidebar's Scratch section is
    /// expanded. A project's equivalent is `Repo.expanded`, which the daemon
    /// owns because a repo is a daemon-side record; a scratch section is
    /// app-side chrome over a filter of worktrees, with no row of its own to
    /// carry the bit, so it lives here. Default expanded — collapsing is a
    /// gesture the user makes, never the state they are handed.
    static let scratchSectionExpandedKey = "scratchSectionExpanded"

    /// The one default for `scratchSectionExpandedKey`, for the reason
    /// spelled out on `enableTranscriptDefault`.
    static let scratchSectionExpandedDefault = true

    /// Pure, testable mirror of the sidebar's Scratch-section gate:
    /// shown whenever the setting is on, regardless of whether any scratch
    /// spaces exist yet. This keeps the section (and its hover "+" create
    /// button) reachable for a brand-new user with zero scratch spaces —
    /// otherwise there'd be no UI path to create the first one.
    /// `spaces` is currently unused for the visibility decision but is kept
    /// in the signature for API stability with the existing call site.
    nonisolated static func scratchSectionVisible(setting: Bool, spaces: [Worktree]) -> Bool {
        setting
    }

    /// Pure, testable mirror of the sidebar's Remote-section gate: shown only
    /// when at least one provider is registered. Unlike Scratch, there's no
    /// user-facing "create the first one" affordance to keep reachable — a
    /// provider is registered out-of-band (config), not created from this
    /// section — so an empty roster simply hides the section entirely.
    nonisolated static func remoteSectionVisible(providers: [RemoteProviderStatus]) -> Bool {
        !providers.isEmpty
    }

    /// The scratch-row dimming rule, pure and testable:
    /// a scratch row dims only when its directory is missing AND it was
    /// never promoted. `tbd scratch promote` MOVES the folder to its
    /// destination repo, so a promoted row's directory never exists again —
    /// dimming it as "missing" would contradict the "→ promoted to <repo>"
    /// caption shown alongside it. Non-scratch worktrees never dim here.
    ///
    /// `directoryExists` is an autoclosure so the caller's `stat()` is only
    /// paid for un-promoted scratch rows: a sidebar row re-evaluates its body
    /// on any change to the `AppState` properties it reads — `worktrees` among
    /// them, which every poll touches — and an eager argument would charge
    /// every regular row a synchronous disk hit per render for a flag this
    /// rule ignores.
    nonisolated static func scratchRowIsDimmed(
        _ worktree: Worktree,
        directoryExists: @autoclosure () -> Bool
    ) -> Bool {
        worktree.isScratch && worktree.promotedToRepoID == nil && !directoryExists()
    }

    /// Whether the WIP main-area resize broadcast is enabled. Default false.
    private var terminalAutoResizeEnabled: Bool {
        userDefaults.bool(forKey: Self.terminalAutoResizeKey)
    }

    /// UserDefaults key for the `@AppStorage` toggle in the Settings → Claude
    /// section that gates the live transcript pane. The View layer
    /// (`PanePlaceholder`) reads it directly via `@AppStorage`;
    /// `transcriptFeatureEnabled(defaults:)` exposes the same read for non-View
    /// callers. On by default — the toggle only exists so a user can turn the
    /// pane off.
    static let enableTranscriptKey = "enableTranscript"

    /// The one default for `enableTranscriptKey`. Every read site — this
    /// helper and each View's `@AppStorage` — must spell the default with this
    /// constant, never a bare literal: an `@AppStorage` default that disagrees
    /// with the helper is invisible (both compile, both "work") and silently
    /// makes the pane appear enabled to one caller and disabled to another.
    static let enableTranscriptDefault = true

    /// UserDefaults key for the usage reset-time display preference
    /// (Settings → Claude → "Usage reset times"). Stores the raw value of
    /// `ProfileUsagePresentation.ResetTimeStyle`; defaults to `.timeOfReset`.
    /// Read in the view layer and injected into the presentation helpers as
    /// a parameter — never read from `UserDefaults.standard` inside them
    /// (tests construct with explicit values). Views below the detail
    /// pagers, such as the tab bar, read it through `usageResetTimeStyle`.
    static let usageResetTimeStyleKey = "usageResetTimeStyle"

    /// The usage reset-time style, read from `userDefaults`. Views below the
    /// detail pagers read it here, because their `@AppStorage` reads
    /// `.standard` (`Sources/TBDApp/CLAUDE.md`).
    var usageResetTimeStyle: ProfileUsagePresentation.ResetTimeStyle {
        userDefaults.string(forKey: Self.usageResetTimeStyleKey)
            .flatMap(ProfileUsagePresentation.ResetTimeStyle.init(rawValue:)) ?? .timeOfReset
    }

    /// Read of the live-transcript toggle for non-View callers (the View layer
    /// uses `@AppStorage` directly). Defaults to true when the user has never
    /// touched the toggle, matching the `@AppStorage` default.
    static func transcriptFeatureEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enableTranscriptKey) as? Bool ?? enableTranscriptDefault
    }

    /// UserDefaults key gating the terminal commit-latency diagnostic
    /// (`TerminalCommitLatencyProbe`), a temporary instrument that measures
    /// app-draw → render-server-commit. There is deliberately no Settings
    /// toggle: it logs at `.info` once per display cycle, so it is turned on
    /// for a measurement session and off again —
    /// `defaults write TBDApp enableCommitLatencyDiagnostic -bool true`,
    /// then relaunch.
    nonisolated static let enableCommitLatencyDiagnosticKey = "enableCommitLatencyDiagnostic"

    /// The one default for `enableCommitLatencyDiagnosticKey`. OFF: per-frame
    /// `.info` logging is far too heavy to ship on.
    nonisolated static let enableCommitLatencyDiagnosticDefault = false

    /// Read of the commit-latency diagnostic gate. Defaults to off when the
    /// user has never set the key.
    nonisolated static func commitLatencyDiagnosticEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enableCommitLatencyDiagnosticKey) as? Bool
            ?? enableCommitLatencyDiagnosticDefault
    }

    /// UserDefaults key gating the terminal transport latency instrument
    /// (`TerminalLatencyDiagnostic` and its per-panel `TerminalLatencyTap`),
    /// which measures bytes-waiting-for-a-draw on both transports and closes
    /// an echo loop through a panel's real keystroke path. There is
    /// deliberately no Settings toggle: it logs at `.info` once per draw and
    /// its echo probe writes input into a session, neither of which may be
    /// armed by default —
    /// `defaults write com.github.cheapsteak.tbd enableTerminalLatencyDiagnostic -bool true`,
    /// then relaunch. An unbundled `swift run` build reads the `TBDApp`
    /// domain instead.
    nonisolated static let enableTerminalLatencyDiagnosticKey =
        "enableTerminalLatencyDiagnostic"

    /// The one default for `enableTerminalLatencyDiagnosticKey`. OFF: a
    /// per-draw `.info` line is a measurement-session cost, and a probe that
    /// types into terminals must never be live on a fleet.
    nonisolated static let enableTerminalLatencyDiagnosticDefault = false

    /// Read of the terminal latency diagnostic gate. Defaults to off when the
    /// user has never set the key.
    nonisolated static func terminalLatencyDiagnosticEnabled(
        defaults: UserDefaults = .standard
    ) -> Bool {
        defaults.object(forKey: enableTerminalLatencyDiagnosticKey) as? Bool
            ?? enableTerminalLatencyDiagnosticDefault
    }

    /// UserDefaults key for a Claude spawn-env setting, by registry ID.
    nonisolated static func claudeEnvKey(_ settingID: String) -> String {
        "claudeEnvSetting.\(settingID)"
    }

    /// Build the overrides map from UserDefaults: a setting is included only
    /// when the user has changed it from its registry default. Settings left
    /// at default are omitted so the daemon falls back to registry defaults.
    nonisolated static func claudeEnvOverrides(defaults: UserDefaults = .standard) -> [String: ClaudeEnvValue] {
        var overrides: [String: ClaudeEnvValue] = [:]
        for setting in ClaudeEnvRegistry.all {
            let key = claudeEnvKey(setting.id)
            switch setting.kind {
            case .toggle(let def, _):
                if let stored = defaults.object(forKey: key) as? Bool, stored != def {
                    overrides[setting.id] = .bool(stored)
                }
            }
        }
        return overrides
    }

    /// Push the current Claude spawn-env setting overrides to the daemon.
    /// Safe to call repeatedly — the daemon persists the latest value.
    func pushClaudeSpawnPreferences() {
        let overrides = Self.claudeEnvOverrides(defaults: userDefaults)
        Task { [daemonClient] in
            try? await daemonClient.setClaudeSpawnPreferences(
                ClaudeSpawnPreferences(settingOverrides: overrides))
        }
    }

    /// Push the app's current foreground state to the daemon. Called on every
    /// (re)connect: the daemon defaults to background git-polling cadence at
    /// startup, and only the focus notifications would otherwise correct it —
    /// which never fire if the app was already active when the daemon started.
    func pushForegroundState() {
        let isForeground = NSApp?.isActive ?? false
        Task { [daemonClient] in
            do {
                try await daemonClient.setAppForegroundState(isForeground: isForeground)
            } catch {
                logger.warning("pushForegroundState(\(isForeground)) failed: \(error)")
            }
        }
    }

    /// Convert the current `mainAreaSize` (pixels) into cell dimensions
    /// using SwiftTerm's font metrics. Floors at 80x24 so degenerate window
    /// sizes during launch never produce a too-small session.
    /// Returns `(nil, nil)` when the auto-resize feature flag is off so the
    /// daemon's `cols ?? TerminalSpawnSize.defaultCols` / `rows ?? defaultRows`
    /// fallback fires (220×50). Returning `(0, 0)` would NOT trigger the
    /// fallback — `Optional.some(0)` is non-nil — and the session would open
    /// at whatever size `(0, 0)` comes to rather than at the default that
    /// spares an agent un-reflowable hard-wrapped scrollback.
    func mainAreaTerminalSize() -> (cols: Int?, rows: Int?) {
        guard terminalAutoResizeEnabled else { return (nil, nil) }
        // Use the user's current font so initial pane dimensions match what
        // the freshly-spawned `TBDTerminalView` will render with. Falls back
        // to the SwiftTerm default if `appearance` hasn't been wired yet
        // (only possible during pre-`onAppear` startup ordering).
        let font = appearance?.font ?? TBDTerminalView.defaultMonospaceFont
        let cell = TBDTerminalView.cellDimensions(for: font)
        guard cell.width > 0, cell.height > 0 else { return (80, 24) }
        let cols = max(80, Int(mainAreaSize.width / cell.width))
        let rows = max(24, Int(mainAreaSize.height / cell.height))
        return (cols, rows)
    }

    /// Debounced RPC: tell the daemon the main area resized so it can resize
    /// every holder session. Coalesces rapid resize events into a single
    /// RPC ~300ms after the user stops dragging the window edge.
    private func scheduleMainAreaSizeBroadcast() {
        // Belt-and-suspenders: `mainAreaTerminalSize()` already returns
        // (nil, nil) when the flag is off, but this also avoids spinning up
        // the debounce Task and the noop diff against `lastBroadcastCols/Rows`
        // for every mainAreaSize change while disabled.
        guard terminalAutoResizeEnabled else { return }
        mainAreaSizeBroadcastTask?.cancel()
        let (cols, rows) = mainAreaTerminalSize()
        guard let cols, let rows else { return }
        // Skip noop broadcasts: same cell dims as the previous send.
        guard cols != lastBroadcastCols || rows != lastBroadcastRows else { return }
        mainAreaSizeBroadcastTask = Task { [weak self] in
            // swiftlint:disable:next no_raw_task_sleep - legacy sleep, see docs/specs/2026-07-24-test-hardening-design.md
            try? await Task.sleep(nanoseconds: 300_000_000) // 300ms debounce
            guard !Task.isCancelled, let self else { return }
            do {
                try await self.daemonClient.setMainAreaSize(cols: cols, rows: rows)
                self.lastBroadcastCols = cols
                self.lastBroadcastRows = rows
            } catch {
                logger.warning("setMainAreaSize broadcast failed: \(error)")
            }
        }
    }

}
