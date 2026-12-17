import AppKit
import SwiftUI
import TBDShared

/// The dispatcher behind the worktree-row right-click menu (`SidebarMenus`)
/// and the title menu (`WorktreeTitleView`). Holding
/// `appState + worktree + onRename`, it exposes:
///
/// - `context()` — build the pure `RowActionMenu.Context` from live `AppState`.
/// - `run(_:)` — the single place every side-effecting closure lives, keyed by
///   the typed `RowActionMenu.Kind`.
///
/// `@MainActor` because it reads/mutates `AppState` and touches AppKit
/// (`NSWorkspace`, `NSPasteboard`).
@MainActor
struct RowActionMenuActions {
    let appState: AppState
    let worktree: Worktree
    let onRename: () -> Void
    /// Whether this menu acts on the sidebar selection when its row is part
    /// of a multi-row one (`actsOnSelection`). The row menus of both
    /// sidebars and both docks set it. The toolbar title's menu, which names
    /// one worktree, leaves it off and always acts on that worktree.
    var followsSelection: Bool = false

    /// Whether this menu acts on the selection rather than on its row: it
    /// follows the selection, the row is selected, and two or more selected
    /// IDs resolve to a row (`SelectionArchive.actsOnSelection`), so a stale
    /// ID does not count. The menu is then Archive Selection alone, and a
    /// surface's own row items are hidden too.
    var actsOnSelection: Bool {
        followsSelection
            && SelectionArchive.actsOnSelection(
                rowID: worktree.id, selectedIDs: appState.selectedWorktreeIDs,
                resolves: { appState.findWorktree(id: $0) != nil })
    }

    private var terminals: [Terminal] {
        appState.terminals[worktree.id] ?? []
    }

    /// Forkable Claude sessions in tab order, labeled with the shared
    /// session-label helper so a fork entry matches the session's tab label.
    private var claudeSessions: [RowActionMenu.ClaudeSessionRef] {
        let claudeTerminals = terminals.filter { $0.kind == .claude || $0.isClaudeResumable }
        var index = 0
        return claudeTerminals.map { terminal in
            index += 1
            return RowActionMenu.ClaudeSessionRef(
                terminalID: terminal.id,
                profileID: terminal.profileID,
                label: RowAccountMenu.sessionLabel(terminal: terminal, fallbackIndex: index)
            )
        }
    }

    /// This row's worktree when it has a checkout on this disk. The
    /// path-dependent actions (`openInFinder`, `copyPath`) and the hook probe
    /// resolve through it, so none of them can act on a directory that is not
    /// there; `RowActionMenu.Context.pathIsEmpty` is its nil check.
    private var localWorktree: LocalWorktree? {
        LocalWorktree(worktree)
    }

    /// Does a `preSession` hook resolve for this worktree? Uses the SAME
    /// five-step chain the daemon executes (`HookResolver` lives in TBDShared
    /// precisely so this can't drift): app per-repo config → `.worktree-hooks/`
    /// → `conductor.json` → `.dmux-hooks/` → global default.
    ///
    /// A handful of `fileExists` calls, evaluated when the menu is built on
    /// right-click — not per frame. Scratch spaces have no `repoID`, so
    /// `appHookPath` is nil for them and resolution falls through to the
    /// in-directory hook or the global default.
    private var hasPreSessionHook: Bool {
        guard let local = localWorktree else { return false }
        let appHookPath = local.repoID.map {
            TBDConstants.hookPath(repoID: $0, eventName: HookEvent.preSession.rawValue)
        }
        return HookResolver().resolve(
            event: .preSession,
            repoPath: local.path,
            appHookPath: appHookPath
        ) != nil
    }

    /// Capabilities the row's provider has declared, keyed by provider name —
    /// the same idiom `AppState.pushRemoteRenameIfSupported` uses. Empty for a local row or one whose provider
    /// hasn't answered `describe` yet.
    private var providerCapabilities: Set<String> {
        guard let provider = worktree.providerBinding?.provider else { return [] }
        let capabilities = appState.remoteProviders
            .first { $0.config.name == provider }?.describe?.capabilities ?? []
        return Set(capabilities)
    }

    /// Has the provider stopped enumerating this row's session? Read off the
    /// mirror (`RemoteSessionInfo.gone`), the same source
    /// `RemoteSessionDetailView` reads it from, rather than off the worktree
    /// row — the row carries no such fact. `false` for a local row, which has
    /// no mirror entry at all.
    ///
    /// This is what makes the menu's `gone` exemption reachable: the daemon
    /// archives such a lane through `.rowOnlyGone` whatever the provider
    /// declares, so a menu reading a hardcoded `false` here would disable the
    /// one gesture the daemon will still perform.
    private var isGone: Bool {
        guard let binding = worktree.providerBinding else { return false }
        return appState.remoteSessions.first {
            $0.provider == binding.provider && $0.payload.id == binding.sessionID
        }?.gone ?? false
    }

    /// Is this row's provider retired: the roster has loaded and neither names
    /// it nor reserves it as a built-in? An unloaded roster (launch, or the
    /// remote feature off) reads as "not retired" so an empty list cannot make
    /// every provider look gone; the daemon is the authority either way.
    private var providerRetired: Bool {
        guard let provider = worktree.providerBinding?.provider,
              appState.remoteProvidersLoaded,
              !RemoteProviderRegistry.isReserved(provider) else { return false }
        return !appState.remoteProviders.contains { $0.config.name == provider }
    }

    /// The sessions this row's "Hibernate now" would actually act on. The
    /// fan-out and the menu item's visibility read the SAME list, so the row
    /// can never offer a park that would sweep nothing.
    private var manuallyParkableTerminals: [Terminal] {
        terminals.filter { $0.isManuallyHibernatable() }
    }

    /// Build the pure model context from live `AppState`.
    ///
    /// A menu acting on the selection gets a context carrying the selection
    /// alone: whether any selected row is archivable, judged over the
    /// selected rows only (`AppState.selectionHasArchivableRow()`). That menu
    /// is the one Archive Selection item, which reads nothing else, so none of
    /// the row's own facts are derived (the hook probe's `fileExists` calls,
    /// session labels, the hibernation lists, the remote lookups), and the run
    /// order, which walks every row, waits until the item is picked.
    func context() -> RowActionMenu.Context {
        if actsOnSelection {
            return RowActionMenu.Context(
                selection: RowActionMenu.Selection(hasArchivableRow: appState.selectionHasArchivableRow()))
        }
        let directNested = appState.children(of: worktree.id)
        let hasActiveChildren = !directNested.isEmpty
        let nestedAreAllRemote = NestedArchive.allRemote(directNested)
        // Only a regular row with a local nested worktree offers "Archive
        // with Nested Worktrees", so only it walks its subtree for a blocker.
        let nestedArchiveBlocker = hasActiveChildren && !nestedAreAllRemote && !worktree.isScratch
            ? appState.nestedArchiveBlocker(of: worktree.id) : nil
        return RowActionMenu.Context(
            hasHibernatableClaude: !manuallyParkableTerminals.isEmpty,
            // "Wake" acts on any PARKED session (authoritative hibernatedAt OR
            // legacy suspendedAt) — the unified park state.
            hasHibernatedClaude: terminals.contains { $0.isParked },
            hasUnpinnedClaude: terminals.contains {
                $0.isClaudeResumable && !$0.keepWarm && !$0.isHibernated
            },
            hasKeepWarmClaude: terminals.contains {
                $0.isClaudeResumable && $0.keepWarm
            },
            autoHibernateEnabled: appState.autoHibernateEnabled,
            hasActiveChildren: hasActiveChildren,
            nestedAreAllRemote: nestedAreAllRemote,
            // A parent that is missing or archived counts as none, as the
            // daemon's move treats it (`AppState.nestingParentID(of:)`).
            isNested: appState.nestingParentID(of: worktree) != nil,
            nestedArchiveBlocker: nestedArchiveBlocker,
            pathIsEmpty: localWorktree == nil,
            hasRepoID: worktree.repoID != nil,
            isScratch: worktree.isScratch,
            isPinned: worktree.pinnedAt != nil,
            status: worktree.status,
            isPromoted: worktree.promotedToRepoID != nil,
            branch: worktree.branch,
            claudeSessions: claudeSessions,
            hasPreSessionHook: hasPreSessionHook,
            location: worktree.location,
            provider: worktree.providerBinding?.provider,
            providerCapabilities: providerCapabilities,
            isGone: isGone,
            providerRetired: providerRetired,
            remoteDeleteEnabled: appState.remoteDeleteEnabled
        )
    }

    /// This row's facts as Archive Selection's eligibility reads them
    /// (`SelectionArchive.archivableIDs`), from the same derivations
    /// `context()` uses, so a row the selection skips on its own facts is one
    /// whose own Archive is disabled too. Its children are judged apart: a
    /// selection can take a parent along with its children, and holds one
    /// back for a selected child that cannot go.
    func archiveCandidate() -> SelectionArchive.Candidate {
        SelectionArchive.Candidate(
            id: worktree.id,
            status: worktree.status,
            location: worktree.location,
            providerCapabilities: providerCapabilities,
            isGone: isGone,
            providerRetired: providerRetired,
            activeChildIDs: Set(appState.children(of: worktree.id).map(\.id))
        )
    }

    /// The ordered items to render.
    func items() -> [RowActionMenu.Item] {
        RowActionMenu.items(context: context())
    }

    /// Run the side effect for a typed action `kind`. The single source of truth
    /// for row-action behavior.
    func run(_ kind: RowActionMenu.Kind) {
        switch kind {
        case .rename:
            onRename()

        // Both path actions are hidden when `pathIsEmpty`, so the nil arm is
        // unreachable through the menu — the binding is what proves it.
        case .openInFinder:
            if let local = localWorktree {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: local.path)
            }

        case .copyPath:
            if let local = localWorktree {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(local.path, forType: .string)
            }

        case .copyBranch:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(worktree.branch, forType: .string)

        case .copyLink:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(
                DeepLink.makeShareableOpenURL(worktree.id).absoluteString,
                forType: .string
            )

        case .archiveScratch:
            let wtID = worktree.id
            Task { await appState.archiveScratch(id: wtID) }

        case .deleteScratch:
            let wtID = worktree.id
            Task { await appState.deleteScratch(id: wtID) }

        case .hibernateNow:
            let wtID = worktree.id
            let ids = manuallyParkableTerminals.map { $0.id }
            Task { await appState.hibernateTerminals(ids, worktreeID: wtID) }

        case .wakeHibernated:
            let wtID = worktree.id
            // Wake every PARKED session (hibernated or legacy-suspended) in
            // bounded-concurrency batches — NOT a full fan-out (that caused the
            // #367 spawn storm) and NOT the one-per-focus default. One coalesced
            // failure alert for the whole action.
            Task { await appState.wakeAllParkedInWorktree(worktreeID: wtID) }

        case let .toggleKeepWarm(enable):
            let wtID = worktree.id
            // Only flip terminals not already in the requested state.
            let ids = terminals
                .filter { $0.isClaudeResumable && $0.keepWarm != enable && !$0.isHibernated }
                .map { $0.id }
            Task {
                for id in ids {
                    await appState.setTerminalKeepWarm(terminalID: id, keepWarm: enable, worktreeID: wtID)
                }
            }

        case .createNestedWorktree:
            guard let repoID = worktree.repoID else { return }
            appState.createWorktree(repoID: repoID, parentWorktreeID: worktree.id)

        case .newWorktreeFromBranch:
            guard let repoID = worktree.repoID, !worktree.branch.isEmpty else { return }
            appState.createWorktree(
                repoID: repoID,
                parentWorktreeID: worktree.id,
                existingBranch: BranchInfo(name: worktree.branch,
                                           localName: worktree.branch,
                                           isRemote: false)
            )

        case .archive:
            let wtID = worktree.id
            Task { await appState.archiveWorktree(id: wtID) }

        case .archiveWithNested:
            let wtID = worktree.id
            Task { await appState.archiveWithNested(id: wtID) }

        case .archiveMovingNestedUp:
            let wtID = worktree.id
            Task { await appState.archiveWorktree(id: wtID, moveNestedUp: true) }

        case .archiveSelection:
            // Resolved from the live selection now, when the item is picked.
            appState.archiveSelection()

        case .deleteRemoteSession:
            // Only a remote lane composes this item, so a local row cannot
            // reach it; a row whose binding has gone missing returns rather
            // than guessing at a session id.
            guard let binding = worktree.providerBinding else { return }
            Task {
                await appState.deleteRemoteSession(
                    provider: binding.provider, sessionID: binding.sessionID)
            }

        case .pin:
            let wtID = worktree.id
            Task { await appState.setPinned(worktreeID: wtID, pinned: true) }

        case .unpin:
            let wtID = worktree.id
            Task { await appState.setPinned(worktreeID: wtID, pinned: false) }

        case .rerunPreSessionHook:
            let wtID = worktree.id
            Task { await appState.rerunPreSessionHook(worktreeID: wtID) }

        case .createPreSessionHook:
            // Regular rows always have a repo (isScratch IS repoID == nil), and
            // the menu never offers this to a scratch row. Return rather than
            // assert — a context menu is not a place to crash.
            guard let repoID = worktree.repoID else { return }
            appState.revealPreSessionHookEditor(repoID: repoID)

        case let .forkSession(terminalID, profileID):
            // Duplicate the conversation into a NEW tab on the SAME account —
            // swapTerminalProfile with the session's own profileID (nil = same
            // ambient login), in `.fork` mode so the daemon forks into a new
            // tab rather than switching in place.
            Task { await appState.swapTerminalProfile(terminalID: terminalID, newProfileID: profileID, mode: .fork) }
        }
    }

}

// MARK: - Rendering

/// SwiftUI rendering of `RowActionMenu.Item`s into `Button`/`Divider`/`Text`,
/// dispatching each action through `RowActionMenuActions`. Used by the
/// worktree title menu (`WorktreeTitleView`).
struct RowActionMenuItemsView: View {
    let actions: RowActionMenuActions

    var body: some View {
        ForEach(Array(actions.items().enumerated()), id: \.offset) { _, item in
            switch item {
            case let .action(action):
                actionButton(action)
            case .divider:
                Divider()
            case let .caption(text):
                Text(text).font(.caption)
            }
        }
    }

    @ViewBuilder
    private func actionButton(_ action: RowActionMenu.Action) -> some View {
        Button(role: action.role == .destructive ? .destructive : nil) {
            actions.run(action.kind)
        } label: {
            Text(action.title)
        }
        .disabled(!action.isEnabled)
        .help(action.disabledHelp ?? "")
    }
}
