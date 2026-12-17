import Foundation
import TBDShared

/// Typed, ordered action model for a worktree row's action list — the single
/// source of truth behind the right-click context menu (`SidebarMenus`) and
/// the title menu (`WorktreeTitleView`).
///
/// Pure composition on top of a small `Context` of live inputs the surface reads
/// from `AppState`. No AppKit, no SwiftUI: `role` is our own `ActionRole` and
/// each surface maps it to its own destructive styling. `items(context:)` is a pure
/// function of its inputs, so the ordered structure the menu renders is
/// directly unit-testable without any `AppState`.
///
/// Per-session account facts and switching are intentionally NOT modeled here —
/// they live in the tab bar, not on the worktree row.
enum RowActionMenu {
    // MARK: - Typed model

    /// Stable typed identity for each action, so the view can dispatch to the
    /// right side effect without stringly-typed matching on titles.
    enum Kind: Equatable {
        case rename
        case openInFinder
        case copyPath
        case copyBranch
        /// Copy the shareable https deep link that opens this worktree.
        case copyLink
        case archiveScratch
        case deleteScratch
        /// Manually hibernate all idle Claude sessions in this worktree.
        case hibernateNow
        /// Wake all hibernated Claude sessions in this worktree.
        case wakeHibernated
        /// Toggle the keep-warm pin (exempt from auto-hibernation) for this
        /// worktree's Claude sessions. Carries the target state.
        case toggleKeepWarm(enable: Bool)
        case createNestedWorktree
        /// Create a child worktree based on THIS worktree's current branch.
        case newWorktreeFromBranch
        case archive
        /// Archive the row and every active or creating worktree below it:
        /// the nested rows as a bulk run, children first, then the row
        /// through the single-row archive (`AppState.archiveWithNested(id:)`).
        /// Offered in place of Archive when the row has nested worktrees and
        /// at least one of them is local.
        case archiveWithNested
        /// Archive the row alone, after its direct nested worktrees take its
        /// place (`AppState.archiveWorktree(id:moveNestedUp: true)`). Offered
        /// beside `archiveWithNested`, titled by `NestedArchive.moveLabel`;
        /// and alone, titled plain "Archive", when the row's nested
        /// worktrees are all remote lanes (`Context.nestedAreAllRemote`).
        case archiveMovingNestedUp
        /// Archive every archivable row of a multi-row selection. Carries
        /// nothing: the rows, and the order they run in, are resolved from the
        /// live selection when the item is picked (`AppState.archiveSelection()`),
        /// not when the menu is built.
        case archiveSelection
        /// Destroy the remote session behind this lane
        /// (`docs/remote-provider-contract.md` § `delete <id>`), behind the
        /// default-off `remote_delete_enabled` flag. Local rows never offer it.
        case deleteRemoteSession
        /// Pin this worktree to the sidebar dock.
        case pin
        /// Remove this worktree from the sidebar dock.
        case unpin
        /// Re-run this worktree's `preSession` hook in a fresh, non-focused tab.
        case rerunPreSessionHook
        /// Reveal the repo's pre-session hook editor so the user can author one.
        case createPreSessionHook
        /// Fork a specific Claude session into a new tab on the same account.
        /// Carries the session's terminal and its own (possibly ambient/nil)
        /// profile, so the dispatcher can resume+fork it.
        case forkSession(terminalID: UUID, profileID: UUID?)
    }

    /// Whether an action reads as destructive. Mapped by the view to SwiftUI's
    /// `ButtonRole.destructive`; kept AppKit/SwiftUI-free so the helper is pure.
    enum ActionRole: Equatable {
        case normal
        case destructive
    }

    /// One selectable action: its typed identity, display title, role, enabled
    /// flag, and an optional disabled-help string (why a disabled item cannot
    /// run).
    struct Action: Equatable {
        let kind: Kind
        let title: String
        let role: ActionRole
        let isEnabled: Bool
        let disabledHelp: String?

        init(kind: Kind,
             title: String,
             role: ActionRole = .normal,
             isEnabled: Bool = true,
             disabledHelp: String? = nil) {
            self.kind = kind
            self.title = title
            self.role = role
            self.isEnabled = isEnabled
            self.disabledHelp = disabledHelp
        }
    }

    /// A single line in the rendered list. Dividers and captions are modeled so
    /// BOTH surfaces render the exact same visual structure.
    enum Item: Equatable {
        case action(Action)
        case divider
        /// A muted caption note (the "To promote: run `tbd scratch promote …`"
        /// line in the scratch branch).
        case caption(String)
    }

    /// A forkable Claude session in this worktree: the terminal to resume, its
    /// own account (nil = ambient), and a human label for disambiguation when a
    /// worktree hosts more than one session.
    struct ClaudeSessionRef: Equatable {
        let terminalID: UUID
        let profileID: UUID?
        let label: String
    }

    /// The multi-row selection a menu acts on instead of its own row: set when
    /// the row is selected and two or more selected IDs resolve to a row
    /// (`SelectionArchive.actsOnSelection`). It holds only what the menu
    /// shows, so building the menu never walks the sidebar for a run order.
    struct Selection: Equatable {
        /// Whether at least one selected row can be archived with the
        /// selection (`AppState.selectionHasArchivableRow()`). Archive
        /// Selection is enabled exactly when it is set.
        var hasArchivableRow: Bool
    }

    /// The small set of live inputs the menu reads from `AppState`, lifted into
    /// a value type so `items(...)` is a pure function.
    struct Context: Equatable {
        /// Has at least one Claude terminal eligible for a manual "Hibernate
        /// now" right now (idle-at-rest, not running/waiting/hibernated).
        var hasHibernatableClaude: Bool
        /// Has at least one hibernated Claude terminal (drives "Wake").
        var hasHibernatedClaude: Bool
        /// Has at least one resumable Claude terminal that is NOT keep-warm
        /// pinned (drives "Keep warm").
        var hasUnpinnedClaude: Bool
        /// Has at least one keep-warm-pinned Claude terminal (drives "Allow
        /// hibernation").
        var hasKeepWarmClaude: Bool
        /// The global "Auto-hibernate idle Claude sessions" master switch is on.
        /// Keep-warm (exempt-from-auto-hibernation) is meaningless when off, so
        /// the toggle is hidden then.
        var autoHibernateEnabled: Bool
        /// Has at least one active or creating child worktree. A regular row
        /// then offers the two nested-archive items in place of Archive, or,
        /// when those children are all remote lanes (`nestedAreAllRemote`),
        /// a plain Archive that moves them up; a scratch space's Archive is
        /// disabled.
        var hasActiveChildren: Bool
        /// Every active or creating direct child worktree is a remote lane
        /// (`NestedArchive.allRemote`). With `hasActiveChildren`, a regular
        /// row's archive is then one plain Archive that moves those lanes
        /// into its place, with no choice offered. Ignored without
        /// `hasActiveChildren`, and for a scratch space.
        var nestedAreAllRemote: Bool
        /// The row has a parent that is listed and not archived
        /// (`AppState.nestingParentID(of:)`), so the move item reads "Up One
        /// Level" rather than "to Top Level" (`NestedArchive.moveLabel`).
        var isNested: Bool
        /// The first nested row "Archive with Nested Worktrees" could never
        /// archive (`AppState.nestedArchiveBlocker(of:)`), which disables that
        /// item with the blocker's sentence as help. Nil when every nested row
        /// can go, and when the row has none.
        var nestedArchiveBlocker: NestedArchive.Blocker?
        /// Worktree path is empty (main/creating rows hide Finder/Copy then).
        var pathIsEmpty: Bool
        /// Backing repo present — nested-worktree creation is repo-only.
        var hasRepoID: Bool
        var isScratch: Bool
        /// Already pinned to the sidebar dock — selects Unpin over Pin.
        var isPinned: Bool
        var status: WorktreeStatus
        /// Whether the scratch space has already been promoted (hides the
        /// promote-hint caption).
        var isPromoted: Bool
        /// This worktree's current branch. Empty → "New worktree from this
        /// branch…" is omitted (nothing to base it on).
        var branch: String
        /// Forkable Claude sessions in tab order. Drives the per-session
        /// "Fork session" entries (empty → none).
        var claudeSessions: [ClaudeSessionRef]
        /// A `preSession` hook resolves for this worktree. Selects between the
        /// re-run and create items. Resolved by the surface via the shared
        /// `HookResolver`, so `items(...)` stays pure.
        var hasPreSessionHook: Bool
        /// Where this worktree's files live. `.local` is unaffected by the
        /// capability gate below; a `.remote` row is the one Archive checks
        /// `providerCapabilities` for.
        var location: WorktreeLocation
        /// The remote lane's provider name (`location`'s associated
        /// `provider`), or nil for a local row.
        var provider: String?
        /// Capabilities the row's provider has declared (`describe.capabilities`,
        /// read by the surface via `AppState.remoteProviders`). Empty for a
        /// local row, or a remote one whose provider hasn't answered `describe`
        /// yet. Gates Archive: a remote lane whose provider has not declared
        /// `archive` cannot retire the lane on the backend, so the action stays
        /// disabled until it does.
        var providerCapabilities: Set<String>
        /// The provider has stopped enumerating this lane's session
        /// (`RemoteSessionInfo.gone`). The `gone` exemption is the only route
        /// out for a lane whose provider cannot archive
        /// (`docs/specs/2026-08-16-remote-lane-archive-design.md` §"Archive"),
        /// and the daemon takes it — so the menu must not disable the one
        /// gesture the daemon will still perform. Always `false` for a local
        /// row.
        var isGone: Bool
        /// The lane's provider is no longer configured at all: absent from the
        /// loaded provider roster and not a reserved built-in name. Nothing
        /// enumerates such a lane and nothing can be invoked for it, so it is
        /// exempt from the capability gate exactly like `isGone`, and the
        /// daemon files it row-only. A configured provider whose `describe`
        /// failed is not retired. Always `false` for a local row.
        var providerRetired: Bool
        /// The daemon's `remote_delete_enabled` gate, read from
        /// `DaemonCapabilitiesResult`. Off — the shipped default — Delete is
        /// not composed at all, so a destructive action is never offered that
        /// the daemon would refuse. Always irrelevant for a local row.
        var remoteDeleteEnabled: Bool
        /// The selection this menu acts on, or nil when it acts on this row
        /// alone. Non-nil overrides every other field: the menu is then the
        /// one Archive Selection item.
        var selection: Selection?

        init(hasHibernatableClaude: Bool = false,
             hasHibernatedClaude: Bool = false,
             hasUnpinnedClaude: Bool = false,
             hasKeepWarmClaude: Bool = false,
             autoHibernateEnabled: Bool = true,
             hasActiveChildren: Bool = false,
             nestedAreAllRemote: Bool = false,
             isNested: Bool = false,
             nestedArchiveBlocker: NestedArchive.Blocker? = nil,
             pathIsEmpty: Bool = false,
             hasRepoID: Bool = true,
             isScratch: Bool = false,
             isPinned: Bool = false,
             status: WorktreeStatus = .active,
             isPromoted: Bool = false,
             branch: String = "",
             claudeSessions: [ClaudeSessionRef] = [],
             hasPreSessionHook: Bool = false,
             location: WorktreeLocation = .local,
             provider: String? = nil,
             providerCapabilities: Set<String> = [],
             isGone: Bool = false,
             providerRetired: Bool = false,
             remoteDeleteEnabled: Bool = false,
             selection: Selection? = nil) {
            self.hasHibernatableClaude = hasHibernatableClaude
            self.hasHibernatedClaude = hasHibernatedClaude
            self.hasUnpinnedClaude = hasUnpinnedClaude
            self.hasKeepWarmClaude = hasKeepWarmClaude
            self.autoHibernateEnabled = autoHibernateEnabled
            self.hasActiveChildren = hasActiveChildren
            self.nestedAreAllRemote = nestedAreAllRemote
            self.isNested = isNested
            self.nestedArchiveBlocker = nestedArchiveBlocker
            self.pathIsEmpty = pathIsEmpty
            self.hasRepoID = hasRepoID
            self.isScratch = isScratch
            self.isPinned = isPinned
            self.status = status
            self.isPromoted = isPromoted
            self.branch = branch
            self.claudeSessions = claudeSessions
            self.hasPreSessionHook = hasPreSessionHook
            self.location = location
            self.provider = provider
            self.providerCapabilities = providerCapabilities
            self.isGone = isGone
            self.providerRetired = providerRetired
            self.remoteDeleteEnabled = remoteDeleteEnabled
            self.selection = selection
        }
    }

    // MARK: - Copy

    static let promoteHint =
        "To promote: run `tbd scratch promote <dest>` from a session here"
    static let archiveNeedsChildrenGoneHelp = "Archive nested worktrees first"
    /// A scratch space's Archive title when it still has active nested
    /// children: the action stays visible (and destructive-styled) but is
    /// disabled, and the title itself explains why, since menu tooltips are
    /// easy to miss. A regular row offers the `NestedArchive` items instead,
    /// or a plain Archive that moves nested remote lanes up.
    static let archiveHasChildrenLabel = "Archive (has children)"
    /// Archive title for a remote lane whose provider has not declared the
    /// `archive` capability: same visible-but-disabled treatment as
    /// `archiveHasChildrenLabel`, naming what's missing rather than
    /// implying anything about the user or the session's own state.
    static let archiveProviderCannotArchiveLabel = "Archive (provider can't archive)"
    /// Disabled-help paired with `archiveProviderCannotArchiveLabel`: names the
    /// capability that would need to exist, not an action for the user to take.
    static let archiveNeedsProviderCapabilityHelp = "This provider hasn't implemented the archive capability yet"
    /// Delete title for a remote lane whose provider declares `delete`.
    static let deleteRemoteSessionLabel = "Delete Remote Session"
    /// Delete title for a remote lane whose provider has not declared
    /// `delete`: the same visible-but-disabled treatment
    /// `archiveProviderCannotArchiveLabel` gets, and for the same reason —
    /// naming what is missing rather than implying anything about the user or
    /// the session's own state.
    static let deleteProviderCannotDeleteLabel = "Delete Remote Session (provider can't delete)"
    /// Disabled-help paired with `deleteProviderCannotDeleteLabel`. Wording
    /// mirrors `archiveNeedsProviderCapabilityHelp`, not re-invented, so the
    /// same absence reads the same wherever it shows up.
    static let deleteNeedsProviderCapabilityHelp =
        "This provider hasn't implemented the delete capability yet"
    /// The one item a menu acting on a multi-row selection offers.
    static let archiveSelectionLabel = "Archive Selection"
    /// Disabled-help for Archive Selection when no selected row is archivable.
    static let archiveSelectionNothingArchivableHelp = "None of the selected worktrees can be archived"
    static let forkSessionLabel = "Fork session"
    static let newWorktreeFromBranchLabel = "New worktree from this branch…"
    static let hibernateNowLabel = "Hibernate now"
    static let wakeLabel = "Wake"
    static let keepWarmLabel = "Keep warm"
    static let allowHibernationLabel = "Allow hibernation"
    static let rerunPreSessionLabel = "Re-run pre-session hook"
    static let pinLabel = "Pin to dock"
    static let unpinLabel = "Unpin from dock"
    /// Trailing character is U+2026 HORIZONTAL ELLIPSIS — the macOS convention
    /// for an item that opens further UI rather than acting immediately.
    static let createPreSessionLabel = "Create pre-session hook…"

    /// Title for a fork-session action: plain when the worktree hosts a single
    /// Claude session, suffixed with the session label when there are several.
    static func forkSessionTitle(label: String, multiple: Bool) -> String {
        multiple ? "\(forkSessionLabel) — \(label)" : forkSessionLabel
    }

    // MARK: - Composition

    /// The ordered action list for a worktree row. Pure function of `context`,
    /// with four branches (selection / scratch / main-or-creating / regular).
    ///
    /// The selection branch comes first: when `context.selection` is set, the
    /// menu acts on the whole selection and is exactly one item, Archive
    /// Selection (destructive), with no dividers or captions. Every row-only
    /// item is hidden rather than disabled. The item is disabled, with
    /// `archiveSelectionNothingArchivableHelp`, when no selected row is
    /// archivable, so the menu is never empty.
    ///
    /// The regular and scratch branches share a sectioned layout, top to bottom:
    ///
    /// 1. Identity — Rename, then the archive items, all destructive. A
    ///    regular row shows one of four shapes, in this precedence: a remote
    ///    lane whose provider has not declared the `archive` capability gets
    ///    the disabled "Archive (provider can't archive)" alone, nested
    ///    worktrees or not; a row whose active children are all remote lanes
    ///    gets a plain "Archive" that moves them into its place; any other
    ///    row with active children gets "Archive with Nested Worktrees" and
    ///    the move item; any other row gets Archive. A scratch space with
    ///    active children gets the disabled "Archive (has children)".
    /// 2. Hibernation — Wake / Hibernate now / keep-warm toggle (conditional).
    /// 3. Sessions & spawning — per-session Fork entries, plus (regular only)
    ///    Create Nested Worktree / New worktree from this branch.
    /// 4. Maintenance — Re-run pre-session hook when one resolves, else Create
    ///    pre-session hook… (repo-backed rows only).
    /// 5. Filesystem — Open in Finder, Copy Path, Copy Link.
    /// 6. (scratch only) Delete Scratch Space, with the promote-hint caption
    ///    beneath it.
    ///
    /// Sections are joined with a single divider each; empty sections collapse,
    /// so the list never renders doubled or dangling dividers.
    static func items(context: Context) -> [Item] {
        if let selection = context.selection {
            return selectionItems(selection)
        } else if context.isScratch {
            return scratchItems(context: context)
        } else if context.status == .main || context.status == .creating {
            return mainItems(context: context)
        } else {
            return regularItems(context: context)
        }
    }

    /// The menu for a row in a multi-row selection: Archive Selection alone.
    private static func selectionItems(_ selection: Selection) -> [Item] {
        let enabled = selection.hasArchivableRow
        return [.action(Action(
            kind: .archiveSelection,
            title: archiveSelectionLabel,
            role: .destructive,
            isEnabled: enabled,
            disabledHelp: enabled ? nil : archiveSelectionNothingArchivableHelp
        ))]
    }

    /// Whether a remote lane cannot be archived because its provider has not
    /// declared the `archive` capability. Always false for a local row. A
    /// `gone` lane and one whose provider is retired are exempt: the daemon
    /// files both row-only without invoking any verb (see `archiveActions`).
    /// Shared by the row's own Archive and by `SelectionArchive.canArchiveItself`,
    /// so the two cannot disagree about which lanes can go.
    static func missingArchiveCapability(
        location: WorktreeLocation, isGone: Bool, providerRetired: Bool,
        providerCapabilities: Set<String>
    ) -> Bool {
        !location.isLocal && !isGone && !providerRetired && !providerCapabilities.contains("archive")
    }

    /// Hibernation actions for a worktree row: Wake (if any session is
    /// hibernated), Hibernate now (if any is eligible), and the keep-warm
    /// toggle. Shared by the regular and scratch branches so both stay in
    /// lockstep.
    static func hibernationActions(context: Context) -> [Action] {
        var actions: [Action] = []
        if context.hasHibernatedClaude {
            actions.append(Action(kind: .wakeHibernated, title: wakeLabel))
        }
        if context.hasHibernatableClaude {
            actions.append(Action(kind: .hibernateNow, title: hibernateNowLabel))
        }
        // Keep-warm toggle: offer "Keep warm" when any session is still
        // eligible for auto-hibernation, and "Allow hibernation" when any is
        // pinned. (Both can appear if a worktree hosts a mix.) Meaningless
        // when the global auto-hibernate switch is off, so hidden then.
        if context.autoHibernateEnabled {
            if context.hasUnpinnedClaude {
                actions.append(Action(kind: .toggleKeepWarm(enable: true), title: keepWarmLabel))
            }
            if context.hasKeepWarmClaude {
                actions.append(Action(kind: .toggleKeepWarm(enable: false), title: allowHibernationLabel))
            }
        }
        return actions
    }

    /// The maintenance section. Three states: re-run when a `preSession` hook
    /// resolves; otherwise an offer to create one; and, for a scratch space,
    /// nothing at all — it has no repo, so there is no hooks editor to reveal,
    /// and `joined(...)` collapses the empty section with no dangling divider.
    static func maintenanceActions(context: Context) -> [Action] {
        if context.hasPreSessionHook {
            return [Action(kind: .rerunPreSessionHook, title: rerunPreSessionLabel)]
        }
        guard context.hasRepoID else { return [] }
        return [Action(kind: .createPreSessionHook, title: createPreSessionLabel)]
    }

    /// Pin / unpin the sidebar-dock entry.
    static func pinActions(context: Context) -> [Action] {
        [context.isPinned
            ? Action(kind: .unpin, title: unpinLabel)
            : Action(kind: .pin, title: pinLabel)]
    }

    private static func forkActions(context: Context) -> [Action] {
        let multiple = context.claudeSessions.count > 1
        return context.claudeSessions.map { session in
            Action(
                kind: .forkSession(terminalID: session.terminalID, profileID: session.profileID),
                title: forkSessionTitle(label: session.label, multiple: multiple)
            )
        }
    }

    /// Join non-empty sections with a single `.divider` between them. Empty
    /// sections (e.g. no hibernation-eligible sessions) collapse entirely, so
    /// the rendered list never shows doubled dividers or a leading/trailing one.
    private static func joined(_ sections: [[Item]]) -> [Item] {
        Array(sections.filter { !$0.isEmpty }.joined(separator: [Item.divider]))
    }

    /// Filesystem section: Open in Finder, Copy Path, Copy Link, and Copy
    /// Branch Name (the last only when the worktree has a branch to copy).
    /// Shared by all three branches so they stay in lockstep.
    private static func filesystemActions(context: Context) -> [Item] {
        var items: [Item] = [
            .action(Action(kind: .openInFinder, title: "Open in Finder")),
            .action(Action(kind: .copyPath, title: "Copy Path")),
            .action(Action(kind: .copyLink, title: "Copy Link")),
        ]
        if !context.branch.isEmpty {
            items.append(.action(Action(kind: .copyBranch, title: "Copy Branch Name")))
        }
        return items
    }

    private static func scratchItems(context: Context) -> [Item] {
        // Trailing section: Delete stays last among the actions; the
        // promote-hint caption sits beneath it as the menu's footnote.
        var trailing: [Item] = [
            .action(Action(kind: .deleteScratch, title: "Delete Scratch Space", role: .destructive)),
        ]
        if !context.isPromoted {
            trailing.append(.caption(promoteHint))
        }
        return joined([
            [
                .action(Action(kind: .rename, title: "Rename...")),
                // `.destructive` for consistency with the repo-worktree Archive
                // even though scratch archive is recoverable and leaves the
                // folder on disk. Gated on active children for the same reason
                // and with the same copy as the repo-worktree Archive: a scratch
                // space can be a parent (`tbd worktree new` run from inside one
                // parents the new worktree on it), and the daemon refuses that
                // archive, so the item must not look available.
                .action(Action(
                    kind: .archiveScratch,
                    title: context.hasActiveChildren ? archiveHasChildrenLabel : "Archive",
                    role: .destructive,
                    isEnabled: !context.hasActiveChildren,
                    disabledHelp: context.hasActiveChildren ? archiveNeedsChildrenGoneHelp : nil
                )),
            ],
            pinActions(context: context).map(Item.action),
            hibernationActions(context: context).map(Item.action),
            // Scratch spaces host Claude sessions too — same fork entries as
            // the regular branch.
            forkActions(context: context).map(Item.action),
            maintenanceActions(context: context).map(Item.action),
            filesystemActions(context: context),
            trailing,
        ])
    }

    private static func mainItems(context: Context) -> [Item] {
        // Main / creating worktree: only Finder and Copy Path (+ Copy Branch
        // Name when applicable), and only when a path exists (no
        // rename/archive).
        guard !context.pathIsEmpty else { return [] }
        return filesystemActions(context: context)
    }

    /// Delete for a remote lane, beside Archive — retiring the lane and
    /// destroying the session it points at, offered next to each other because
    /// they are the two ways a lane leaves the working set and a user choosing
    /// between them should see both.
    ///
    /// Empty for a local row (there is no remote session to destroy) and while
    /// `remoteDeleteEnabled` is off, so the shipped default composes nothing at
    /// all. When the provider has not declared `delete` the item is
    /// **present but disabled**, exactly as an unarchivable lane's Archive is:
    /// a user looking for the way to reclaim a lane must be told the way exists
    /// and this provider has not built it, which an omitted item cannot say,
    /// and the disabled item is the hook a later design uses to offer
    /// implementing the capability. Do not "simplify" it into omission.
    private static func deleteRemoteSessionActions(context: Context) -> [Item] {
        guard context.remoteDeleteEnabled, !context.location.isLocal else { return [] }
        let declared = context.providerCapabilities.contains("delete")
        return [.action(Action(
            kind: .deleteRemoteSession,
            title: declared ? deleteRemoteSessionLabel : deleteProviderCannotDeleteLabel,
            role: .destructive,
            isEnabled: declared,
            disabledHelp: declared ? nil : deleteNeedsProviderCapabilityHelp
        ))]
    }

    /// The archive items of a regular row, in their precedence:
    ///
    /// 1. A remote lane whose provider has not declared `archive` cannot be
    ///    retired on the backend
    ///    (docs/specs/2026-08-16-remote-lane-archive-design.md "Archive"), so
    ///    it gets the disabled "Archive (provider can't archive)" alone, even
    ///    with nested worktrees: both nested items exist to deal with nested
    ///    worktrees, and neither gets past a missing verb
    ///    (docs/specs/2026-12-03-archive-with-nested-worktrees-design.md
    ///    "Precedence in the row menu").
    /// 2. A row whose active or creating direct nested worktrees are all
    ///    remote lanes (`Context.nestedAreAllRemote`) archives like any
    ///    other: one enabled "Archive", which moves those lanes into the
    ///    row's place (`.archiveMovingNestedUp`). A lane under a row is
    ///    usually an agent session the user means to keep, so the choice
    ///    would be noise
    ///    (docs/specs/2026-12-03-archive-with-nested-worktrees-design.md
    ///    "The row menu").
    /// 3. Any other row with active or creating nested worktrees gets
    ///    "Archive with Nested Worktrees", disabled with the blocker's
    ///    sentence while a nested row can never be archived, and the move
    ///    item, which is always enabled: it archives only the row.
    /// 4. Any other row gets Archive.
    ///
    /// A `gone` lane is exempt from the capability gate entirely. The spec
    /// calls the `gone` exemption "the only route out for a lane whose
    /// provider cannot archive", and the daemon takes it — `archivePlan`
    /// returns `.rowOnlyGone` for exactly this shape and files the row
    /// without invoking any verb. Disabling Archive here would leave the
    /// surface blocking the one gesture the daemon will still perform, with
    /// no other way out. A lane whose provider is retired (no longer
    /// configured) is exempt on the same grounds: the daemon files it
    /// row-only too. The exemption is narrow: a lane a configured provider
    /// still enumerates stays disabled.
    private static func archiveActions(context: Context) -> [Action] {
        let missingArchiveCapability = Self.missingArchiveCapability(
            location: context.location, isGone: context.isGone,
            providerRetired: context.providerRetired,
            providerCapabilities: context.providerCapabilities)
        if missingArchiveCapability {
            return [Action(
                kind: .archive,
                title: archiveProviderCannotArchiveLabel,
                role: .destructive,
                isEnabled: false,
                disabledHelp: archiveNeedsProviderCapabilityHelp
            )]
        }
        if context.hasActiveChildren && context.nestedAreAllRemote {
            return [Action(kind: .archiveMovingNestedUp, title: "Archive", role: .destructive)]
        }
        if context.hasActiveChildren {
            let blocker = context.nestedArchiveBlocker
            return [
                Action(
                    kind: .archiveWithNested,
                    title: NestedArchive.archiveWithNestedLabel,
                    role: .destructive,
                    isEnabled: blocker == nil,
                    disabledHelp: blocker?.sentence
                ),
                Action(
                    kind: .archiveMovingNestedUp,
                    title: NestedArchive.moveLabel(rowIsNested: context.isNested),
                    role: .destructive
                ),
            ]
        }
        return [Action(kind: .archive, title: "Archive", role: .destructive)]
    }

    private static func regularItems(context: Context) -> [Item] {
        // Identity: Rename, the archive items, and Delete beside them.
        var identity: [Item] = [.action(Action(kind: .rename, title: "Rename..."))]
        identity += archiveActions(context: context).map(Item.action)
        identity += deleteRemoteSessionActions(context: context)

        // Sessions & spawning: per-session fork entries, then the
        // nested-worktree creators.
        var spawning: [Item] = forkActions(context: context).map(Item.action)
        // Nested-worktree creation is repo-only.
        if context.hasRepoID {
            spawning.append(.action(Action(kind: .createNestedWorktree, title: "Create Nested Worktree")))
            // Base a child worktree on this worktree's current branch. Needs a
            // branch to check out — omitted when empty.
            if !context.branch.isEmpty {
                spawning.append(.action(Action(kind: .newWorktreeFromBranch, title: newWorktreeFromBranchLabel)))
            }
        }

        return joined([
            identity,
            pinActions(context: context).map(Item.action),
            hibernationActions(context: context).map(Item.action),
            spawning,
            maintenanceActions(context: context).map(Item.action),
            filesystemActions(context: context),
        ])
    }
}
