import SwiftUI
import TBDShared

// MARK: - TerminalContainerView

/// Manages the terminal area for the selected worktree(s).
///
/// - Single worktree selected: the worktree's tab bar and its active tab (see
///   `SingleWorktreeView`).
/// - Multi-select (Cmd-click): Auto-grid layout, one panel per selected worktree
///   showing its primary terminal. No tab bar.

// MARK: - MainAreaSizeKey

/// Preference key carrying the px size of the area the active content renders
/// in. AppState reads this via `.onPreferenceChange` to drive the daemon-side
/// resize broadcast, so the dimensions of sessions no panel is attached to
/// follow what the terminal area renders.
/// What each path posts:
/// - **A tab on the daemon path:** `PanelSurfaceWorkspaceView`'s full width,
///   the side region included, and the measured height of its primary leaf's
///   slot, below the tab row, the pre-session banner while that shows, and
///   their dividers.
/// - **Every other single-worktree path:** the active tab's slot inside
///   SingleWorktreeView, below the full-width tab bar, the pre-session banner
///   while that shows, and their dividers; a legacy split's panes all sit
///   inside it.
/// - **Multi-select:** the first grid cell's content, below the cell's
///   header and divider.
/// None includes the pinned-terminal dock.
struct MainAreaSizeKey: PreferenceKey {
    nonisolated(unsafe) static var defaultValue: CGSize = .zero
    /// Three views can post this key: `PanelSurfaceWorkspaceView`'s primary
    /// leaf for a tab on the daemon path, SingleWorktreeView's
    /// `layoutContent` on every other path, or the first cell of
    /// MultiWorktreeView's grid. Exactly one of them is rendered at a time,
    /// so taking the latest value is fine.
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

struct TerminalContainerView: View {
    @Environment(AppState.self) var appState

    var body: some View {
        @Bindable var appState = appState
        // `dockedTerminalIDs` (on AppState) is the single source of truth for
        // which pinned terminals fall to the dock; the keep-alive pager dedups
        // against the same set so a docked terminal is never mounted twice.
        let docked = appState.dockedTerminalIDs
        let dockTerminals = appState.pinnedTerminals.filter { docked.contains($0.id) }

        let activeWorktreeID: UUID? = appState.selectedWorktreeIDs.count == 1
            ? appState.selectedWorktreeIDs.first
            : nil

        // Chosen by `MainDetailContent.worktreeSelection`, the function the
        // toolbar's choice of whether to keep its title also comes from.
        let mainContent = Group {
            switch MainDetailContent.worktreeSelection(appState.selectedWorktreeIDs) {
            case .multipleWorktrees:
                // Multi-select bypasses keep-alive; existing behavior preserved.
                MultiWorktreeView(worktreeIDs: appState.selectionOrder)
            case .worktree:
                // Single-select: NSTabViewController-backed pager keeps the recently-
                // visited worktrees' views alive without resetting their @State or
                // leaking AppKit events to inactive subtrees.
                WorktreePager(
                    worktreeIDs: appState.keepAliveWorktreeIDs,
                    activeID: activeWorktreeID
                )
                // The single worktree's view draws its tab bar in the toolbar
                // row, so its pager reaches up under the toolbar;
                // `SingleWorktreeView` does the same inside it. The dock and
                // the multi-select grid stay below the toolbar.
                .ignoresSafeArea(.container, edges: .top)
            default:
                Text("Select a worktree or click + to create one")
                    .foregroundStyle(.secondary)
            }
        }
        .onPreferenceChange(MainAreaSizeKey.self) { newSize in
            // The producing GeometryReader lives deeper — in
            // PanelSurfaceWorkspaceView, SingleWorktreeView.layoutContent or
            // MultiWorktreeView's grid — so the measurement excludes the tab
            // bar / divider chrome.
            // SwiftUI fires .onPreferenceChange with .zero in some early
            // layout passes; ignore those so we don't broadcast a degenerate
            // size to the daemon.
            guard newSize.width > 0, newSize.height > 0 else { return }
            appState.mainAreaSize = newSize
        }

        // Always render DockSplitView so mainContent stays in the same
        // structural position. Switching between bare `mainContent` and
        // `DockSplitView { mainContent }` destroys all terminal views,
        // detaching every attached session. Dock content is still conditionally
        // rendered (cheap to recreate).
        DockSplitView(
            dockRatio: $appState.dockRatio,
            isDockVisible: !dockTerminals.isEmpty,
            mainContent: { mainContent },
            dockContent: { PinnedTerminalDock(terminals: dockTerminals) }
        )
    }
}

// MARK: - SingleWorktreeView

/// Shows the tab bar and the active tab for a single selected worktree.
///
/// On the daemon path (`rendersDaemonPath`) the active tab draws as a
/// `PanelSurfaceWorkspaceView`, which draws the tab bar itself over the
/// primary's column, so the bar shares one row with the side region's strip.
/// On every other path — Session History open, a tab whose layout still
/// splits off a terminal, no tabs — this view draws the bar full width above
/// the content.
/// The bar's tabs, + menu actions and account picker are this view's on both
/// paths (`tabBar(_:)`).
struct SingleWorktreeView: View {
    let worktreeID: UUID
    @Environment(AppState.self) var appState
    /// Spawn-time account picker (AccountPickerSheet). Opened by the plain
    /// "Claude" action (unless "Use default without asking" is on) and by the
    /// "+"-menu "Choose account…" item.
    @State private var showAccountPicker = false

    private var activeTabIndex: Int {
        get { appState.resolvedActiveTabIndex(worktreeID: worktreeID) }
        nonmutating set {
            appState.setActiveTab(worktreeID: worktreeID, tabIndex: newValue)
            appState.historyActiveWorktrees.remove(worktreeID)
        }
    }

    private var worktree: Worktree? {
        // Routes through findWorktree so scratch spaces (which live in
        // `scratchWorktrees`, not the repo-grouped `worktrees` dict) resolve
        // too — otherwise selecting a scratch space shows "Worktree not found".
        appState.findWorktree(id: worktreeID)
    }

    private var worktreeTabs: [TBDShared.Tab] {
        appState.tabs[worktreeID] ?? []
    }

    /// Resolve a tab ID to its terminal ID (nil for non-terminal tabs).
    private func terminalID(for tabID: UUID) -> UUID? {
        guard case .terminal(let id) = appState.tabs[worktreeID]?.first(where: { $0.id == tabID })?.content else {
            return nil
        }
        return id
    }

    var body: some View {
        if let worktree {
            let localWorktree = LocalWorktree(worktree)
            let daemonTab = daemonPathTab(worktree: localWorktree)
            let onDaemonPath = daemonTab != nil
            let showsPreSessionBanner = appState.showsPreSessionBanner(for: worktree)
            VStack(spacing: 0) {
                // The full-width tab bar on every path but the daemon one,
                // where `PanelSurfaceWorkspaceView` draws it over the primary's
                // column. Drawn even with no tabs, so the + menu and history
                // button remain reachable from the empty state.
                if !onDaemonPath {
                    tabBar()

                    Divider()
                }

                // Thin header while a blocking pre-session hook runs and the
                // user is watching it: the worktree is still `.creating`, so
                // explain why no agent terminal exists yet. On the daemon path
                // `PanelSurfaceWorkspaceView` draws it under its own tab bar,
                // so on every path it sits between the bar and the content.
                if !onDaemonPath && showsPreSessionBanner {
                    PreSessionSetupBanner()
                    Divider()
                }

                // The active tab's content. Off the daemon path, its measured
                // size goes to MainAreaSizeKey so the daemon-side resize
                // matches the actual terminal pane area (tab bar + divider
                // above and the resume banner below are excluded). On it,
                // `PanelSurfaceWorkspaceView` posts the key itself, measured
                // at its primary leaf, so exactly one view posts it.
                layoutContent(
                    worktree: localWorktree, daemonTab: daemonTab,
                    showsPreSessionBanner: showsPreSessionBanner)
                    .background {
                        if !onDaemonPath {
                            GeometryReader { geometry in
                                Color.clear.preference(key: MainAreaSizeKey.self, value: geometry.size)
                            }
                        }
                    }

                // Thin footer for the active tab's LIVE terminal (decision in
                // HibernatedBannerModel.banner(for:)):
                // - Scheduled auto-resume: the wide "⏳ resumes ..." text that
                //   used to live in the tab label (inflating tab width), shown
                //   here once per active tab instead of per background tab.
                // - Parked (hibernated / legacy-suspended): NO footer at all —
                //   the hibernate notice is composed INTO the frozen
                //   snapshot's last rows at feed time (see
                //   ParkedSnapshotComposer), which also wins
                //   over scheduled-resume: a parked session's "TBD types
                //   continue at ..." text would be misleading because nothing
                //   is running to receive it.
                let footer = HibernatedBannerModel.banner(for: activeTabTerminal)
                switch footer {
                case .scheduledResume(let resumeAt, let terminalID)?:
                    Divider()
                    ScheduledResumeBanner(resumeAt: resumeAt) {
                        // Same path as the tab context menu's "Cancel
                        // Scheduled Resume" (TabBar), which stays as the
                        // secondary affordance.
                        Task { await appState.cancelScheduledResume(terminalID: terminalID) }
                    }
                case .hibernatedOverlay?, nil:
                    EmptyView()
                }

                // Same slot, same promise as the auto-resume footer: TBD is
                // going to type something into this pane, and here is what.
                // Without it the operator watches an idle agent through the
                // whole wait — which can be a `preSession` hook long — with
                // nothing saying their message is coming.
                if QueuedPromptBannerModel.shows(
                    phase: appState.parkedPrompt(for: worktree)?.phase, footer: footer) {
                    Divider()
                    QueuedPromptBanner(worktree: worktree)
                }
            }
            // The tab bar is the window's top row: this view reaches up under
            // the toolbar, and the bar, on either path, takes the toolbar's
            // height (`TabBar`, `SideRegionView`), so the content starts
            // under it.
            .ignoresSafeArea(.container, edges: .top)
            .sheet(isPresented: $showAccountPicker) {
                AccountPickerSheet { profileID in
                    Task {
                        await appState.createClaudeTerminal(
                            worktreeID: worktreeID, profileID: profileID
                        )
                        selectLastTab()
                    }
                }
                .environment(appState)
            }
            .task(id: worktreeID) {
                // Auto-create a terminal when selecting a main worktree with none
                let terminals = appState.terminals[worktreeID] ?? []
                if worktree.status == .main && terminals.isEmpty {
                    await appState.createTerminal(worktreeID: worktreeID)
                }
            }
            .task(id: worktreeTabs.isEmpty) {
                // When a non-main worktree has no tabs, populate session
                // history so the empty state can show it. `.main` worktrees
                // auto-create a terminal above and never sit in this state.
                guard worktreeTabs.isEmpty,
                      AppState.shouldPopulateHistoryForEmptyTabs(worktree: worktree) else { return }
                await appState.fetchSessions(worktreeID: worktreeID)
            }
            .task(id: panelSurfaceLoadKey) {
                // Fill the app's copy of this worktree's panel surfaces when
                // the shown tab has none, so its side region can render.
                // Deltas keep the copy current after that, a sync's imports
                // included.
                await appState.loadPanelSurfacesForShownTab(panelSurfaceLoadKey)
            }
        } else {
            Text("Worktree not found")
                .foregroundStyle(.secondary)
        }
    }

    /// The worktree's tab bar, with `trailing` for its trailing end. Drawn
    /// full width by `body` off the daemon path, and handed to
    /// `PanelSurfaceWorkspaceView` on it, which draws it over the primary's
    /// column with the items it decides. Either way its actions are this
    /// view's, the account picker sheet included.
    private func tabBar(_ trailing: TabBarTrailingItems = .none) -> TabBar {
        TabBar(
            tabs: worktreeTabs,
            worktreeID: worktreeID,
            activeTabIndex: Binding(
                get: { activeTabIndex },
                set: { activeTabIndex = $0 }
            ),
            onAddShell: {
                Task {
                    await appState.createTerminal(worktreeID: worktreeID)
                    selectLastTab()
                }
            },
            onAddClaude: {
                // "I get the data and I pick": plain Claude opens the
                // account picker unless the user opted out.
                if appState.skipAccountPicker {
                    Task {
                        await appState.createClaudeTerminal(worktreeID: worktreeID)
                        selectLastTab()
                    }
                } else {
                    showAccountPicker = true
                }
            },
            onAddClaudeProfile: { profileID in
                Task {
                    await appState.createClaudeTerminal(
                        worktreeID: worktreeID, profileID: profileID
                    )
                    selectLastTab()
                }
            },
            onChooseAccount: { showAccountPicker = true },
            onAddCodex: {
                Task {
                    await appState.createCodexTerminal(worktreeID: worktreeID)
                    selectLastTab()
                }
            },
            onCloseTab: { index in
                closeTab(at: index)
            },
            terminalForTab: { tabID in
                guard let terminalID = terminalID(for: tabID) else { return nil }
                return appState.terminals[worktreeID]?.first { $0.id == terminalID }
            },
            // Tab-level suspend/resume and fork closures are gone:
            // park is a row-level action, and fork moved to the
            // in-menu "Fork Session" profile picker (#361).
            isHistorySelected: appState.historyActiveWorktrees.contains(worktreeID),
            onHistoryTab: {
                appState.toggleHistory(worktreeID: worktreeID)
            },
            trailing: trailing
        )
    }

    /// The active tab on the daemon path, with the surface and checkout it
    /// draws from.
    private struct DaemonPathTab {
        let tab: TBDShared.Tab
        let surface: WorkspaceTabSurface?
        let worktree: LocalWorktree
    }

    /// The active tab as the daemon path draws it, or nil when this worktree
    /// shows anything else (`rendersDaemonPath`). Decided once per body, so
    /// the tab bar, the size reader and `layoutContent` agree.
    private func daemonPathTab(worktree: LocalWorktree?) -> DaemonPathTab? {
        // A selection with no checkout on this disk shows no tab.
        let shownTab = worktree != nil ? activeTab : nil
        let historyActive = appState.historyActiveWorktrees.contains(worktreeID)
        // While Session History is open no tab is drawn, so the path is not
        // asked for, and this body does not depend on what decides it (the
        // skipped set, the copy, the legacy layouts) then. `rendersDaemonPath`
        // still makes the decision.
        let renderPath: WorkspaceRenderPath? = historyActive
            ? nil
            : shownTab.map { appState.workspaceRenderPath(worktreeID: worktreeID, tabID: $0.id) }
        guard Self.rendersDaemonPath(historyActive: historyActive, renderPath: renderPath),
              let shownTab, let worktree, case .daemon(let surface)? = renderPath
        else { return nil }
        return DaemonPathTab(tab: shownTab, surface: surface, worktree: worktree)
    }

    /// Whether the worktree's active tab draws on the daemon path, which
    /// draws the tab bar over the primary's column instead of full width
    /// above the content. `renderPath` is the shown tab's
    /// (`AppState.workspaceRenderPath`), or nil when no tab is shown: none
    /// is active, or the selection has no checkout on this disk. Only a
    /// daemon render path with Session History closed takes it, with a
    /// surface or without one yet; Session History, no tab, and a tab whose
    /// layout still splits off a terminal (`.legacy`) do not.
    static func rendersDaemonPath(historyActive: Bool, renderPath: WorkspaceRenderPath?) -> Bool {
        guard !historyActive, case .daemon? = renderPath else { return false }
        return true
    }

    /// Panes root a terminal's working directory at the checkout, so the split
    /// layout takes the proven-local wrapper. A selection with no directory on
    /// this disk — the optimistic `.creating` placeholder, which writes
    /// `path: ""` — has no tabs either, so it falls through to the same empty
    /// state it always did. `showsPreSessionBanner` goes to the daemon path's
    /// view, which draws the banner under its tab bar.
    @ViewBuilder
    private func layoutContent(
        worktree: LocalWorktree?, daemonTab: DaemonPathTab?, showsPreSessionBanner: Bool
    ) -> some View {
        if appState.historyActiveWorktrees.contains(worktreeID) {
            HistoryPaneView(worktreeID: worktreeID)
        } else if let daemonTab {
            // The daemon-owned surface, nil until the copy holds the tab's:
            // every tab but one whose layout still splits off a terminal,
            // which falls through to the legacy branch below, unchanged. The view draws the tab
            // bar itself, over the primary's column. Not keyed by tab, so one
            // view, and the tab bar in it, serves every daemon-path tab; it
            // keys the primary and side region by tab inside.
            PanelSurfaceWorkspaceView(
                tab: daemonTab.tab,
                surface: daemonTab.surface,
                worktree: daemonTab.worktree,
                tabIDs: worktreeTabs.map(\.id),
                showsPreSessionBanner: showsPreSessionBanner,
                makeTabBar: { tabBar($0) }
            )
        } else if let tab = activeTab, let worktree {
            let layoutBinding = Binding<LayoutNode>(
                get: { appState.layouts[tab.id] ?? .pane(tab.content) },
                set: { appState.layouts[tab.id] = $0 }
            )

            SplitLayoutView(
                node: layoutBinding.wrappedValue,
                worktree: worktree,
                tabID: tab.id,
                layout: layoutBinding
            )
            .id(tab.id) // Force new view hierarchy when switching tabs
        } else {
            switch (appState.historyLoadStates[worktreeID] ?? .idle).emptyTabsContent {
            case .history:
                HistoryPaneView(worktreeID: worktreeID)
            case .placeholder:
                VStack(spacing: 12) {
                    Image(systemName: "terminal")
                        .font(.system(size: 40))
                        .foregroundStyle(.tertiary)
                    Text("No terminals")
                        .foregroundStyle(.secondary)
                    Button("Create Terminal") {
                        Task {
                            await appState.createTerminal(worktreeID: worktreeID)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func selectLastTab() {
        let newCount = appState.tabs[worktreeID]?.count ?? 0
        if newCount > 0 {
            activeTabIndex = newCount - 1
        }
    }

    private var activeTab: TBDShared.Tab? {
        appState.resolvedActiveTab(worktreeID: worktreeID)
    }

    /// When the panel-surface load task reruns, and whether it loads.
    private var panelSurfaceLoadKey: PanelSurfaceLoadKey {
        appState.panelSurfaceLoadKey(worktreeID: worktreeID, activeTabID: activeTab?.id)
    }

    /// The active tab's terminal, if any — used to decide whether to show
    /// the scheduled-resume banner. Resolved the same way TabBar resolves
    /// each tab's terminal via `terminalForTab`.
    private var activeTabTerminal: Terminal? {
        guard let tabID = activeTab?.id, let terminalID = terminalID(for: tabID) else { return nil }
        return appState.terminals[worktreeID]?.first { $0.id == terminalID }
    }

    private func closeTab(at index: Int) {
        appState.closeTab(worktreeID: worktreeID, index: index)
    }
}

// MARK: - HibernatedBannerModel

/// Pure decision behind the pane's bottom edge: which presentation (if any)
/// the active tab's terminal gets, and the exact hibernated phrasing per
/// `hibernateReason`. Extracted from the view so each branch — including the
/// parked-beats-scheduled precedence — is unit-testable without SwiftUI (same
/// pattern as `TabParkMenuModel` / `terminalIDToWakeOnFocus`).
enum HibernatedBannerModel {
    enum Banner: Equatable {
        /// Terminal is parked (hibernated or legacy-suspended) → the footer
        /// slot stays EMPTY; the hibernate notice is composed into the frozen
        /// snapshot's last rows instead (see `ParkedSnapshotComposer` and the
        /// `parkedNoticeMessage` wiring in PanePlaceholder), carrying this
        /// reason-phrased message.
        case hibernatedOverlay(message: String)
        /// Terminal has a scheduled auto-resume → the "⏳ resumes ..." footer,
        /// which carries an inline Cancel button acting on `cancelTerminalID`
        /// (the same `AppState.cancelScheduledResume` the tab context menu
        /// calls).
        case scheduledResume(at: Date, cancelTerminalID: UUID)

        /// The terminal an inline Cancel button acts on, or nil for banner
        /// states that expose no cancel affordance. Only the scheduled-resume
        /// footer has something to cancel: a parked terminal gets no footer at
        /// all, and its `pendingResumeAt` (if a stale mirror still carries one)
        /// is already cancelled daemon-side by parking.
        var cancelTerminalID: UUID? {
            switch self {
            case .scheduledResume(_, let terminalID): return terminalID
            case .hibernatedOverlay: return nil
            }
        }
    }

    /// nil = neither footer nor overlay strip. Precedence: a parked terminal
    /// gets ONLY the hibernated overlay even when `pendingResumeAt` is also
    /// set (a stale mirror is possible in the delta-to-refetch window even
    /// though parking now cancels the scheduled resume): the scheduled text
    /// promises TBD will type "continue", but nothing is running in a parked
    /// session to receive it.
    static func banner(for terminal: Terminal?) -> Banner? {
        guard let terminal else { return nil }
        if terminal.isParked {
            return .hibernatedOverlay(message: message(for: terminal))
        }
        if let resumeAt = terminal.pendingResumeAt {
            return .scheduledResume(at: resumeAt, cancelTerminalID: terminal.id)
        }
        return nil
    }

    /// What every notice for a row parked on the tmux transport opens with.
    static let parkedOnTmuxLead = "Parked on tmux"

    /// The pinned dock's notice for a row parked on the tmux transport. The
    /// dock has no click-to-resume, so this names the gesture it does have:
    /// its header opens the tab in its worktree, whose pane resumes it.
    static let parkedOnTmuxDockMessage =
        "\(parkedOnTmuxLead) — open this tab in its worktree to resume it on the pty holder"

    /// The notice for a row parked on the tmux transport. The daemon starts
    /// sessions only on the pty holder, so a person's wake — selecting the
    /// tab, a click in the pane, a send — moves the row there first and
    /// resumes it. The notice names the click, the gesture the pane itself
    /// offers. Every park reason gets this one: the move is what the person
    /// will see, whatever parked it.
    static let parkedOnTmuxMessage =
        "\(parkedOnTmuxLead) — click anywhere in the pane to resume it on the pty holder"

    /// The parked pane's notice for a row: the park reason's phrasing, plus
    /// why the last automatic wake was held when the row carries a hold
    /// (`startHeldReason`, `startHeldAt` — set by the daemon's start-admission
    /// gate, cleared by the next successful wake). Pure, with the clock's
    /// zone and locale as inputs so the time is assertable.
    ///
    /// A row parked on tmux takes `parkedOnTmuxMessage` as its phrasing,
    /// whatever its reason, and a hold is appended to it as to any other.
    static func message(
        for terminal: Terminal,
        timeZone: TimeZone = .current,
        locale: Locale = .current
    ) -> String {
        let base = terminal.transport == .holder
            ? message(for: terminal.hibernateReason, kind: terminal.kind) : parkedOnTmuxMessage
        guard let reason = terminal.startHeldReason, !reason.isEmpty else { return base }
        guard let heldAt = terminal.startHeldAt else {
            return "\(base) · Automatic wake held: \(reason)"
        }
        var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone)
        style.locale = locale
        return "\(base) · Automatic wake held at \(heldAt.formatted(style)): \(reason)"
    }

    /// One-line phrasing per park reason. nil (legacy pre-v46 rows) reads the
    /// same as `.auto` — the reason the migration can't attribute is almost
    /// always the idle sweep.
    ///
    /// An exit names the agent that left, from the row's `kind`: Codex tabs
    /// are parked as `.exited` too, once their job ends.
    static func message(for reason: HibernateReason?, kind: TerminalKind? = nil) -> String {
        switch reason {
        case .manual:
            return "Hibernated — click anywhere in the pane to resume"
        case .recovery:
            return "Parked after a restart — click anywhere in the pane to resume"
        case .merged:
            return "Hibernated after the PR merged — click anywhere in the pane to resume"
        case .exited:
            return "\(exitedName(kind)) exited — click anywhere in the pane to resume"
        case .auto, nil:
            return "Hibernated while idle — click anywhere in the pane to resume"
        }
    }

    /// Who left, in an `.exited` notice. A row with no kind predates kinds
    /// and is Claude's, as `Terminal.isClaudeTab` reads it. A shell row is
    /// never parked as exited, since it has no session to resume; it is named
    /// plainly all the same rather than called Claude.
    private static func exitedName(_ kind: TerminalKind?) -> String {
        switch kind {
        case .codex: return "Codex"
        case .claude, nil: return "Claude"
        case .shell: return "The session"
        }
    }
}

// MARK: - ScheduledResumeBanner

/// Slim footer bar shown at the bottom of the pane when the active tab's
/// terminal has a scheduled auto-resume (session limit hit, TBD will type
/// "continue" at `resumeAt`). Replaces the wide per-tab label text that used
/// to inflate tab width; background tabs still signal via a bare "⏳" glyph
/// in the tab label.
///
/// Carries an inline "Cancel" so dropping a queued auto-resume doesn't require
/// finding the tab context menu. The menu item stays as the secondary
/// affordance; both call `AppState.cancelScheduledResume`.
///
/// The button sits immediately after the message (Spacer *after* it) rather
/// than at the trailing window edge: on a wide window a far-right control is
/// visually divorced from the sentence it acts on.
private struct ScheduledResumeBanner: View {
    let resumeAt: Date
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text("⏳ Auto-resume scheduled — TBD types \"continue\" at \(ResumeTimeFormatter.string(from: resumeAt))")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
                .lineLimit(1)
            ScheduledResumeCancelButton(action: onCancel)
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.15))
    }
}

/// Hand-rolled chrome rather than `.buttonStyle(.bordered)`: a `.small`
/// bordered button is ~20pt tall and would inflate this 21pt bar by a third.
/// Follows `ModelRailButton` (WorktreeProfilePickerView) — plain button, tight
/// rounded-rect — but stays outline-only (no fill) so it reads as a light
/// control against the banner's own orange wash; hover strengthens the
/// stroke instead of introducing a background. Palette kept to `.orange` so
/// no new accent color enters the bar.
private struct ScheduledResumeCancelButton: View {
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text("Cancel")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.orange)
                .padding(.horizontal, 7)
                .padding(.vertical, 1)
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(Color.orange.opacity(isHovered ? 0.85 : 0.55), lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Cancel the scheduled auto-resume")
    }
}

// MARK: - QueuedPromptBanner

/// Pure decision behind the queued-prompt footer, so its precedence is
/// testable without SwiftUI — the same split `HibernatedBannerModel` uses.
enum QueuedPromptBannerModel {
    /// Show only for a `.pending` message, and only when the pane's footer slot
    /// is otherwise empty.
    ///
    /// A parked terminal yields `.hibernatedOverlay` and a rate-limited one
    /// `.scheduledResume`; in both cases nothing is running to receive a paste,
    /// so "your message goes in when the agent is ready" would be a promise the
    /// pane cannot keep. Those footers also speak to a more urgent state, and
    /// two bars stacked at the bottom edge read as noise.
    static func shows(phase: ParkedPromptPhase?, footer: HibernatedBannerModel.Banner?) -> Bool {
        phase == .pending && footer == nil
    }
}

/// Slim footer bar for a first message the daemon has not yet had an agent to
/// deliver to. Sibling of `ScheduledResumeBanner`, and deliberately so: both
/// say "TBD will type this into this pane", which is exactly the fact an
/// operator cannot otherwise see.
///
/// Informational tone (accent, like `PreSessionSetupBanner`) rather than the
/// resume banner's orange: nothing is wrong here. The whole bar is the click
/// target, opening the same composer the status bar does, so editing, Copy,
/// Discard and the send-immediately bit all live in one place.
private struct QueuedPromptBanner: View {
    @Environment(AppState.self) var appState
    let worktree: Worktree

    @State private var isHovered = false

    var body: some View {
        Button {
            appState.revealParkedPrompt(worktree)
        } label: {
            HStack(spacing: 6) {
                // Static glyph, not a ProgressView: a spinner would force
                // continuous CoreAnimation commits for the whole wait, for no
                // information (same rationale as PreSessionSetupBanner).
                Image(systemName: "paperplane")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 12, height: 12)
                Text("First message queued — TBD types it into the agent's composer when it is ready. Click to edit.")
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(isHovered ? 0.25 : 0.15))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Read, edit or discard the first message queued for this worktree")
        .accessibilityLabel("First message queued for \(worktree.displayName). Click to edit.")
    }
}

// MARK: - PreSessionSetupBanner

/// Slim header bar shown above the terminal while a blocking `preSession`
/// hook is still running (worktree `.creating`, pre-session tab active),
/// directly under the tab bar: `SingleWorktreeView` draws it off the daemon
/// path, and `PanelSurfaceWorkspaceView` on it. Same visual idiom as the
/// proxy-unreachable banner in TerminalPanelView, but informational rather
/// than warning-toned.
struct PreSessionSetupBanner: View {
    var body: some View {
        HStack(spacing: 6) {
            // Static icon, deliberately not a ProgressView: a spinner forces
            // continuous CoreAnimation commits for the whole hook duration
            // (minutes) for zero information gain — same rationale as the
            // static sidebar status icons (c8769a8).
            Image(systemName: "hammer")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 12, height: 12)
            Text("Pre-session setup running — the agent will start when it completes.")
                .font(.caption)
            Spacer()
        }
        .padding(8)
        .background(Color.accentColor.opacity(0.15))
    }
}

// MARK: - MultiWorktreeView

/// Auto-grid layout showing one panel per selected worktree.
/// Each panel displays the worktree name and its primary terminal.
private struct MultiWorktreeView: View {
    let worktreeIDs: [UUID]

    private var columns: Int {
        let count = worktreeIDs.count
        if count <= 1 { return 1 }
        if count <= 4 { return 2 }
        if count <= 9 { return 3 }
        return 4
    }

    var body: some View {
        GeometryReader { geometry in
            let cols = columns
            let rows = Int(ceil(Double(worktreeIDs.count) / Double(cols)))
            let cellWidth = geometry.size.width / CGFloat(cols)
            let cellHeight = geometry.size.height / CGFloat(rows)

            VStack(spacing: 1) {
                ForEach(0..<rows, id: \.self) { row in
                    HStack(spacing: 1) {
                        ForEach(0..<cols, id: \.self) { col in
                            let index = row * cols + col
                            if index < worktreeIDs.count {
                                MultiWorktreeCell(
                                    worktreeID: worktreeIDs[index],
                                    isPrimary: index == 0
                                )
                                .frame(width: cellWidth - 1, height: cellHeight - 1)
                            } else {
                                Color.clear
                                    .frame(width: cellWidth - 1, height: cellHeight - 1)
                            }
                        }
                    }
                }
            }
            .background(Color(nsColor: .separatorColor))
            // The first cell publishes its inner-content size to
            // MainAreaSizeKey from inside MultiWorktreeCell — measuring there
            // excludes the per-cell header bar (~21pt) and divider, which
            // the previous outer-grid measurement included. All cells are
            // equal size so one publisher suffices.
        }
    }
}

// MARK: - MultiWorktreeCell

/// A single cell in the multi-worktree grid showing worktree name and its primary terminal.
private struct MultiWorktreeCell: View {
    let worktreeID: UUID
    /// First cell in the grid publishes its inner-content size to
    /// MainAreaSizeKey so the daemon-side resize matches the actual
    /// terminal pane area (excludes the per-cell header bar + divider).
    /// All cells are equal size so a single publisher suffices.
    let isPrimary: Bool
    @Environment(AppState.self) var appState

    private var worktree: Worktree? {
        // Routes through findWorktree so scratch spaces (which live in
        // `scratchWorktrees`, not the repo-grouped `worktrees` dict) resolve
        // too — otherwise selecting a scratch space shows "Worktree not found".
        appState.findWorktree(id: worktreeID)
    }

    /// The same row, proven to have a checkout on this disk. The header renders
    /// from `worktree` (a name needs no directory); the pane below needs one.
    private var localWorktree: LocalWorktree? {
        worktree.flatMap(LocalWorktree.init)
    }

    /// The terminal shown in this cell — derived from the active tab's layout
    /// so it stays consistent with the dock's visibleTerminalIDs filter.
    private var primaryTerminal: Terminal? {
        guard let tab = appState.resolvedActiveTab(worktreeID: worktreeID) else {
            return appState.terminals[worktreeID]?.first
        }
        let layout = appState.layouts[tab.id] ?? .pane(tab.content)
        // Use the first terminal in the active tab's layout tree
        guard let firstID = layout.allTerminalIDs().first else {
            return appState.terminals[worktreeID]?.first
        }
        return appState.terminals[worktreeID]?.first { $0.id == firstID }
    }

    private var activeTab: TBDShared.Tab? {
        appState.resolvedActiveTab(worktreeID: worktreeID)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header with worktree name
            HStack {
                if let worktree {
                    Text(worktree.displayName)
                        .font(.caption)
                        .fontWeight(.medium)
                        .lineLimit(1)
                    Text(worktree.branch)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color(nsColor: .controlBackgroundColor))

            Divider()

            // Terminal placeholder content. The GeometryReader below
            // (only attached on the primary cell) measures this slot
            // specifically — excluding the header HStack and divider above
            // — so MainAreaSizeKey reflects the actual SwiftTerm rendering
            // area, not the full grid cell.
            terminalContent
                .background(
                    Group {
                        if isPrimary {
                            GeometryReader { geometry in
                                Color.clear.preference(
                                    key: MainAreaSizeKey.self,
                                    value: geometry.size
                                )
                            }
                        }
                    }
                )
        }
    }

    @ViewBuilder
    private var terminalContent: some View {
        if let worktree = localWorktree, let terminal = primaryTerminal {
            let layoutBinding = Binding<LayoutNode>(
                get: {
                    appState.gridLayouts[worktreeID]
                        ?? .pane(.terminal(terminalID: terminal.id))
                },
                set: { newLayout in
                    appState.gridLayouts[worktreeID] = newLayout
                }
            )
            let tabID = activeTab?.id
            PanePlaceholder(
                content: .terminal(terminalID: terminal.id),
                worktree: worktree,
                tabID: tabID,
                actions: .legacy(layout: layoutBinding, appState: appState, worktree: worktree)
            )
        } else {
            ZStack {
                Color(nsColor: .textBackgroundColor)
                VStack(spacing: 4) {
                    Image(systemName: "terminal")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                    Text("No terminal")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - DockSplitView

/// A horizontal split between main content (left) and pinned terminal dock (right).
/// Uses deferred resize: shows an indicator line during drag, only commits on release.
private struct DockSplitView<Main: View, Dock: View>: View {
    @Binding var dockRatio: CGFloat
    let isDockVisible: Bool
    @ViewBuilder let mainContent: () -> Main
    @ViewBuilder let dockContent: () -> Dock

    @State private var dragStartRatio: CGFloat?
    /// Preview ratio shown as indicator line during drag; nil when not dragging.
    @State private var previewRatio: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            let totalWidth = geometry.size.width
            let dividerWidth: CGFloat = isDockVisible ? SplitDividerMetrics.lineThickness : 0
            let available = totalWidth - dividerWidth
            let dockWidth = isDockVisible ? available * dockRatio : 0
            let mainWidth = available - dockWidth

            HStack(spacing: 0) {
                mainContent()
                    .frame(width: mainWidth)

                if isDockVisible {
                    Rectangle()
                        .fill(Color.gray.opacity(0.3))
                        .frame(width: dividerWidth)
                        .overlay {
                            if let preview = previewRatio {
                                let offsetX = -(preview - dockRatio) * available
                                Rectangle()
                                    .fill(Color.accentColor.opacity(0.6))
                                    .frame(width: 2)
                                    .offset(x: offsetX)
                                    .allowsHitTesting(false)
                            }
                        }
                        .overlay {
                            Color.clear
                                .frame(width: SplitDividerMetrics.grabThickness)
                                .contentShape(Rectangle())
                                .pointerStyle(.columnResize)
                                .gesture(
                                    DragGesture()
                                        .onChanged { value in
                                            if dragStartRatio == nil {
                                                dragStartRatio = dockRatio
                                            }
                                            guard let startRatio = dragStartRatio, available > 0 else { return }
                                            let delta = -value.translation.width / available
                                            previewRatio = max(0.1, min(0.6, startRatio + delta))
                                        }
                                        .onEnded { _ in
                                            if let preview = previewRatio {
                                                dockRatio = preview
                                            }
                                            previewRatio = nil
                                            dragStartRatio = nil
                                        }
                                )
                        }
                        .zIndex(1)

                    dockContent()
                        .frame(width: dockWidth)
                }
            }
        }
    }
}
