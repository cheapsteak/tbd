import Foundation

public enum RepoStatus: String, Codable, Sendable {
    case ok
    case missing
}

public struct Repo: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public var path: String
    public var remoteURL: String?
    public var displayName: String
    public var defaultBranch: String
    public var createdAt: Date
    public var renamePrompt: String?
    public var customInstructions: String?
    public var profileOverrideID: UUID?
    public var worktreeSlot: String?
    public var worktreeRoot: String?
    public var status: RepoStatus
    public var hidden: Bool
    /// Whether the repo's worktree rows are shown in the sidebar. Defaults to
    /// expanded (true). Collapsing hides the main worktree row and all child
    /// worktree rows beneath the repo header.
    public var expanded: Bool
    /// Free-form env-var overrides applied to spawned sessions (repo scope).
    public var envOverrides: [String: String]
    /// Remote create-param defaults for this repo, keyed by the **provider's
    /// own** `create_params` field names. TBD stores and replays these values
    /// without interpreting what any of them mean — keying on the provider's
    /// vocabulary is what keeps a provider concept (`permission_mode`, say)
    /// out of TBD's schema.
    ///
    /// An absent key means "no opinion at this level": resolution falls
    /// through to the global map, then to the field's provider-declared
    /// `default` (see `RemoteCreateFormLogic.plan`).
    public var remoteCreateDefaults: [String: String]
    /// Whether this repo's lists, the Mac sidebar and the phone's Sessions
    /// list, hide the sessions of registry providers (every provider but
    /// `ClaudeCloudProvider.name`). Nil when nobody has chosen, which reads as
    /// off; `false` when somebody turned the filter off; `true` when it is on.
    /// The Mac app's one-time copy of its old saved choices writes only onto
    /// a nil repo, so the third state is load-bearing.
    public var registryRemoteHidden: Bool?

    public init(id: UUID = UUID(), path: String, remoteURL: String? = nil,
                displayName: String, defaultBranch: String = "main", createdAt: Date = Date(),
                renamePrompt: String? = nil, customInstructions: String? = nil,
                profileOverrideID: UUID? = nil,
                worktreeSlot: String? = nil, worktreeRoot: String? = nil,
                status: RepoStatus = .ok, hidden: Bool = false,
                expanded: Bool = true,
                envOverrides: [String: String] = [:],
                remoteCreateDefaults: [String: String] = [:],
                registryRemoteHidden: Bool? = nil) {
        self.id = id
        self.path = path
        self.remoteURL = remoteURL
        self.displayName = displayName
        self.defaultBranch = defaultBranch
        self.createdAt = createdAt
        self.renamePrompt = renamePrompt
        self.customInstructions = customInstructions
        self.profileOverrideID = profileOverrideID
        self.worktreeSlot = worktreeSlot
        self.worktreeRoot = worktreeRoot
        self.status = status
        self.hidden = hidden
        self.expanded = expanded
        self.envOverrides = envOverrides
        self.remoteCreateDefaults = remoteCreateDefaults
        self.registryRemoteHidden = registryRemoteHidden
    }

    enum CodingKeys: String, CodingKey {
        case id, path, remoteURL, displayName, defaultBranch, createdAt
        case renamePrompt, customInstructions, profileOverrideID
        case worktreeSlot, worktreeRoot, status, hidden, expanded
        case envOverrides, remoteCreateDefaults, registryRemoteHidden
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        path = try c.decode(String.self, forKey: .path)
        remoteURL = try c.decodeIfPresent(String.self, forKey: .remoteURL)
        displayName = try c.decode(String.self, forKey: .displayName)
        defaultBranch = try c.decode(String.self, forKey: .defaultBranch)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        renamePrompt = try c.decodeIfPresent(String.self, forKey: .renamePrompt)
        customInstructions = try c.decodeIfPresent(String.self, forKey: .customInstructions)
        profileOverrideID = try c.decodeIfPresent(UUID.self, forKey: .profileOverrideID)
        worktreeSlot = try c.decodeIfPresent(String.self, forKey: .worktreeSlot)
        worktreeRoot = try c.decodeIfPresent(String.self, forKey: .worktreeRoot)
        status = try c.decodeIfPresent(RepoStatus.self, forKey: .status) ?? .ok
        hidden = try c.decodeIfPresent(Bool.self, forKey: .hidden) ?? false
        expanded = try c.decodeIfPresent(Bool.self, forKey: .expanded) ?? true
        envOverrides = try c.decodeIfPresent(
            [String: String].self, forKey: .envOverrides) ?? [:]
        // Absent (older daemon, older persisted JSON) means the sender knew
        // nothing about repo-scoped create defaults, which is the same state
        // as an empty map: no opinion, defer to the global map.
        remoteCreateDefaults = try c.decodeIfPresent(
            [String: String].self, forKey: .remoteCreateDefaults) ?? [:]
        // Absent (an older daemon, older persisted JSON) is nobody having
        // chosen, the same as a NULL column.
        registryRemoteHidden = try c.decodeIfPresent(Bool.self, forKey: .registryRemoteHidden)
    }
}

public enum WorktreeStatus: String, Codable, Sendable {
    case active, archived, main, creating, failed
}

public enum TerminalKind: String, Codable, Sendable {
    case shell
    case claude
    case codex

    /// Whether a terminal of this kind hosts an agent session — one with a
    /// transcript, a context window, and hooks that report state.
    ///
    /// A plain shell has none of those, so a surface that describes agent
    /// sessions must not describe it: a report explaining that a shell's
    /// context window is unknown because nothing reported it is a true
    /// sentence about a session that was never going to have one, and the stat
    /// and transcript-tail attempt behind it are paid on every call for
    /// nothing.
    public var isAgentBearing: Bool { self != .shell }
}

public enum PrimaryAgentPreference: String, Codable, Sendable, Equatable, CaseIterable {
    case claude
    case codex

    public static let defaultValue: Self = .claude

    public var terminalKind: TerminalKind {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        }
    }
}

/// The compiled provider's reserved name. Reserved **unconditionally** and not
/// behind the cloud flag: a name that became available when a feature was off
/// and unavailable when it was turned on would change which providers load as a
/// side effect of a toggle.
public enum ClaudeCloudProvider {
    public static let name = "claude-cloud"
}

/// Where a worktree's files live. `.local` means a git worktree on this
/// machine at the worktree's path. `.remote` means an agent session on a
/// machine TBD does not manage, reached through a registered provider; there is
/// no local checkout and no tmux server.
public enum WorktreeLocation: Equatable, Sendable, Hashable {
    case local
    case remote(provider: String, sessionID: String)

    public var isLocal: Bool { self == .local }

    /// The value a row of this location stores in `worktree.path`, or nil when
    /// the caller supplies the path itself.
    ///
    /// nil for `.local`: a local row's path is a real directory on this disk
    /// and only the caller knows it.
    ///
    /// Non-nil for `.remote`, because `worktree.path` is `NOT NULL UNIQUE` and
    /// a remote row has no path of its own. The empty string works for exactly
    /// one remote row — the second lane in a fan-out aborts on the constraint.
    /// A synthetic `remote://<provider>/<sessionID>` URI is unique per session
    /// and visibly not a filesystem path, so a row that ever leaks into
    /// path-consuming code fails loudly rather than silently operating on the
    /// current directory.
    ///
    /// Provider names and session IDs are provider-supplied strings that may
    /// contain `/` or other delimiters, so each component is percent-encoded
    /// against RFC 3986's unreserved set. That encoding is injective and the
    /// separator cannot survive it, so distinct `(provider, sessionID)` pairs
    /// always yield distinct paths.
    public var storagePath: String? {
        switch self {
        case .local:
            return nil
        case .remote(let provider, let sessionID):
            return "remote://\(Self.pathEscaped(provider))/\(Self.pathEscaped(sessionID))"
        }
    }

    /// RFC 3986's unreserved set; everything else is percent-encoded.
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func pathEscaped(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: unreserved) ?? component
    }
}

/// Which provider session a lane came from, independent of where its files are
/// now. `WorktreeLocation` answers the second question; this answers the first,
/// and a landed lane needs both — `.local` files with the cloud session it was
/// reconstructed from. Kept a separate field rather than a payload on
/// `.local` so every existing `switch` over `WorktreeLocation` across the
/// daemon and the app compiles untouched.
public struct WorktreeOrigin: Codable, Equatable, Hashable, Sendable {
    public let provider: String
    public let sessionID: String
    public init(provider: String, sessionID: String) {
        self.provider = provider
        self.sessionID = sessionID
    }
}

public extension WorktreeLocation {
    /// The origin a `.remote` location implies, or nil for `.local`. Used to
    /// default `Worktree.origin` so a `.remote` row satisfies the
    /// "remote implies an origin" invariant by construction.
    var originPair: WorktreeOrigin? {
        guard case let .remote(provider, sessionID) = self else { return nil }
        return WorktreeOrigin(provider: provider, sessionID: sessionID)
    }
}

/// A local provider and its native session ID form one durable identity.
public enum LocalAgentKind: String, Codable, Sendable, Equatable, Hashable {
    case claude, codex
}

public struct AgentSessionIdentity: Codable, Sendable, Equatable, Hashable {
    public let agentKind: LocalAgentKind
    public let sessionID: String
    public var cacheKey: String { "local-agent:\(agentKind.rawValue):\(sessionID)" }

    public init(agentKind: LocalAgentKind, sessionID: String) {
        self.agentKind = agentKind
        self.sessionID = sessionID
    }
}

/// The tab order and launch values needed to restore an archived agent.
public struct ArchivedAgentTab: Codable, Sendable, Equatable {
    public let identity: AgentSessionIdentity
    public let label: String?
    public let ordinal: Int
    public let isPrimary: Bool
    public let profileID: UUID?
    public let claudeSpawnExtras: ClaudeSpawnExtras?
    public let codexLaunchOptions: CodexLaunchOptions?

    public init(identity: AgentSessionIdentity, label: String? = nil, ordinal: Int,
                isPrimary: Bool, profileID: UUID? = nil,
                claudeSpawnExtras: ClaudeSpawnExtras? = nil,
                codexLaunchOptions: CodexLaunchOptions? = nil) {
        self.identity = identity
        self.label = label
        self.ordinal = ordinal
        self.isPrimary = isPrimary
        self.profileID = profileID
        self.claudeSpawnExtras = claudeSpawnExtras
        self.codexLaunchOptions = codexLaunchOptions
    }
}

public struct Worktree: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    /// nil for scratch spaces (repo-less worktrees).
    public var repoID: UUID?
    public var name: String
    public var displayName: String
    public var branch: String
    /// Absolute path to the git worktree directory on THIS machine. Named
    /// `localPath` rather than `path` so that every read of it is visibly a
    /// local-only assumption; code that must work for any worktree goes
    /// through `LocalWorktree` instead. The wire key and the DB column both
    /// stay `path`.
    ///
    /// On a remote row this is not a filesystem path at all but the synthetic
    /// `remote://` URI from `WorktreeLocation.storagePath`, which exists only
    /// to satisfy the column's `NOT NULL UNIQUE` constraint.
    public var localPath: String
    public var status: WorktreeStatus
    public var hasConflicts: Bool = false
    public var createdAt: Date
    public var archivedAt: Date?
    public var tmuxServer: String
    public var archivedClaudeSessions: [String]?
    public var archivedAgentTabs: [ArchivedAgentTab]?

    /// Prefer the provider-neutral snapshot, including an explicitly empty one.
    /// Older archives retain the order and per-session extras of their Claude list.
    public var resolvedArchivedAgentTabs: [ArchivedAgentTab] {
        archivedAgentTabs ?? (archivedClaudeSessions ?? []).enumerated().map { ordinal, sessionID in
            ArchivedAgentTab(
                identity: AgentSessionIdentity(agentKind: .claude, sessionID: sessionID),
                ordinal: ordinal, isPrimary: ordinal == 0,
                claudeSpawnExtras: archivedClaudeSpawnExtras?[sessionID])
        }
    }
    /// The Claude spawn values each archived session's terminal carried, keyed
    /// by Claude session id. Written in the archive transaction beside
    /// `archivedClaudeSessions` and cleared with it on revive, so a revived
    /// session starts with the values it had. Nil when no archived session
    /// carried any, and on rows written before the column.
    public var archivedClaudeSpawnExtras: [String: ClaudeSpawnExtras]?
    public var sortOrder: Int = 0
    /// HEAD SHA captured at archive time. Used as a fallback when reviving a
    /// worktree whose branch was renamed or deleted before archive ran.
    public var archivedHeadSHA: String?
    /// Transient enrichment populated by the daemon's `worktree.list` handler
    /// for archived worktrees: count of actual session JSONL files in the
    /// resolved Claude project directory. Not persisted in the DB. nil when
    /// not enriched (active worktrees, or archived worktrees whose Claude
    /// project dir could not be resolved).
    public var liveClaudeSessionCount: Int?
    public var parentWorktreeID: UUID?
    /// Per-worktree auto-archive-on-PR-merge override. `nil` = follow the
    /// global default (`Config.autoArchiveOnMergeDefault`); `true`/`false` =
    /// explicit. Only set explicitly by user action (toolbar toggle / CLI);
    /// there is no UI to return to `nil`.
    public var autoArchiveOnMerge: Bool?
    /// Per-worktree auto-hibernate-on-PR-merge override. `nil` = follow the
    /// global default (`Config.autoHibernateOnMergeDefault`); `true`/`false` =
    /// explicit. Only set explicitly by user action (toolbar toggle / CLI);
    /// there is no UI to return to `nil`.
    public var autoHibernateOnMerge: Bool?
    /// Last-known GitHub PR status, persisted in the DB so the PR icon survives
    /// app/daemon restarts. nil = never observed. Refreshed live by the daemon's
    /// PR poll; the app seeds from this only when it has no fresher live value.
    public var prStatus: PRStatus?

    /// The outcome of the last attempt to learn this worktree's PR state,
    /// separate from `prStatus` (the value that attempt found, if any).
    ///
    /// `prStatus == nil` cannot distinguish "the forge answered; no PR on this
    /// branch" from "the query failed"; this can. `nil` here means no attempt
    /// has been recorded since the column existed.
    public var prObservation: PRObservation?

    /// Set only on promoted scratch rows: the repo created by `tbd scratch promote`.
    public var promotedToRepoID: UUID?

    /// Number of the GitHub PR this worktree was created from, if any. `nil` for
    /// worktrees created from a plain branch. Lets `PRStatusManager` resolve
    /// status by direct number lookup — the only way fork PRs (no matching
    /// local branch) get tracked.
    public var prNumber: Int?

    /// True when this worktree's *contents* were checked out from a ref TBD
    /// cannot vouch for — today, a `refs/pull/<n>/head` fetch of a PR whose
    /// commits may come from a third-party fork. TBD created the directory, but
    /// a stranger authored what is in it (`.claude/settings.json`, hooks, MCP
    /// config, `CLAUDE.md`), so the folder-trust question does *not* have a
    /// known answer and `ClaudeTrustSeeder` must not pre-answer it.
    ///
    /// Set only by the PR-head checkout branch of `completeCreateWorktree`.
    /// `false` for everything else — including a *decorated* same-repo PR row,
    /// which stamps `prNumber` for status tracking but checks out an ordinary
    /// local branch, so it stays seedable.
    public var foreignHead: Bool = false

    /// When this worktree was pinned to the sidebar dock; `nil` = unpinned.
    /// Purely a UI affordance — the daemon stores it but never acts on it.
    /// Ordering in the dock is ascending by this timestamp, so new pins append.
    public var pinnedAt: Date?

    /// Position in the sidebar dock's pinned list, ascending. `nil` = never
    /// explicitly ordered, in which case the dock falls back to `pinnedAt`
    /// order — which is what lets the column ship with no backfill.
    public var pinSortOrder: Int?

    /// Where this worktree's files live. Rows written before v70 decode as
    /// `.local`, which is what they are.
    public var location: WorktreeLocation = .local

    /// Which provider session this lane came from, past or present. Nil for a
    /// lane that never had one. Rows written before this field decode their
    /// origin from the same two wire keys `location` uses.
    public var origin: WorktreeOrigin?

    /// The `(provider, sessionID)` pair identifying this row's provider
    /// session, or nil when the row never had one. Reads `origin` rather than
    /// `location`, so it keeps meaning "the provider session behind this row"
    /// across a landing.
    public var providerBinding: (provider: String, sessionID: String)? {
        guard let origin else { return nil }
        return (origin.provider, origin.sessionID)
    }
    /// Text the operator composed at creation time and parked for the primary
    /// agent, `nil` when nothing is parked
    /// (`docs/specs/2026-08-10-queued-prompt-on-create-design.md`). Durable, so
    /// it survives the `preSession` window it exists to fill, a daemon restart,
    /// and a failed delivery — it is cleared on confirmed delivery and on
    /// nothing else, which makes the column the recovery store too.
    ///
    /// Not a queue: parking a second prompt replaces the first.
    public var pendingPrompt: String?

    /// True once this row has been given a parent — by adoption at mint time,
    /// by adoption healing a parentless row later, or by the user's own move.
    /// It is the fact `parentWorktreeID == nil` cannot carry: a nil edge on a
    /// marked row means somebody already placed this lane and then took the
    /// parent away, and adoption must leave it alone. `false` on every local
    /// row and on every remote row nobody has ever placed; no path clears it,
    /// because re-nesting after a deliberate un-nest is the bug it exists to
    /// prevent.
    public var remoteParentAssigned: Bool = false

    /// Whether delivering `pendingPrompt` ends with Enter, as recorded. `nil`
    /// on any row saved without naming the bit — the initializer defaults it to
    /// nil and `WorktreeRecord` writes that through as SQL NULL, which is what
    /// an ordinarily created worktree row holds. It is never `nil` alongside a
    /// prompt: `setPendingPrompt` is the only writer of either column and names
    /// both. Nobody resolves this optional at a call site: read
    /// `pendingPromptSubmitResolved` instead.
    /// Unlike `Config.queuedPromptEnabled` this is data rather than a feature
    /// gate — there is no third state to preserve, so its column carries an
    /// ordinary SQL default.
    public var pendingPromptSubmit: Bool?

    /// **The** resolution of `pendingPromptSubmit` — the one the delivery path
    /// acts on and the one every display surface must state. A single property
    /// so the two cannot answer differently about the same row: a read-back
    /// promising Enter over a prompt the daemon will merely stage is precisely
    /// the misreport the read-back exists to prevent.
    ///
    /// Absent resolves to `false`. Submitting is opt-in, and a row with nothing
    /// recorded is a prompt nobody asked to send; the asymmetry settles it —
    /// staging costs the operator one keypress, while an unasked-for turn
    /// cannot be taken back.
    public var pendingPromptSubmitResolved: Bool { pendingPromptSubmit ?? false }

    /// A scratch space is a repo-less worktree. Derived — no separate column.
    public var isScratch: Bool { repoID == nil }

    /// True when `displayName` has never been customized away from the
    /// auto-generated `name`. Single source of truth for "still default"
    /// shared by the `stop-rename-check` hook (skip firing when already
    /// customized) and `scratch promote` (display-name fallback priority).
    public var hasDefaultDisplayName: Bool { displayName == name }

    public init(id: UUID = UUID(), repoID: UUID?, name: String, displayName: String,
                branch: String, path: String, status: WorktreeStatus = .active,
                hasConflicts: Bool = false,
                createdAt: Date = Date(), archivedAt: Date? = nil, tmuxServer: String,
                archivedClaudeSessions: [String]? = nil, sortOrder: Int = 0,
                archivedHeadSHA: String? = nil,
                liveClaudeSessionCount: Int? = nil,
                parentWorktreeID: UUID? = nil,
                autoArchiveOnMerge: Bool? = nil,
                autoHibernateOnMerge: Bool? = nil,
                promotedToRepoID: UUID? = nil,
                prStatus: PRStatus? = nil,
                prNumber: Int? = nil,
                foreignHead: Bool = false,
                pinnedAt: Date? = nil,
                pinSortOrder: Int? = nil,
                location: WorktreeLocation = .local,
                origin: WorktreeOrigin? = nil,
                pendingPrompt: String? = nil,
                pendingPromptSubmit: Bool? = nil,
                prObservation: PRObservation? = nil,
                remoteParentAssigned: Bool = false,
                archivedClaudeSpawnExtras: [String: ClaudeSpawnExtras]? = nil,
                archivedAgentTabs: [ArchivedAgentTab]? = nil) {
        self.id = id
        self.repoID = repoID
        self.name = name
        self.displayName = displayName
        self.branch = branch
        self.localPath = path
        self.status = status
        self.hasConflicts = hasConflicts
        self.createdAt = createdAt
        self.archivedAt = archivedAt
        self.tmuxServer = tmuxServer
        self.archivedClaudeSessions = archivedClaudeSessions
        self.archivedAgentTabs = archivedAgentTabs
        self.sortOrder = sortOrder
        self.archivedHeadSHA = archivedHeadSHA
        self.liveClaudeSessionCount = liveClaudeSessionCount
        self.parentWorktreeID = parentWorktreeID
        self.autoArchiveOnMerge = autoArchiveOnMerge
        self.autoHibernateOnMerge = autoHibernateOnMerge
        self.promotedToRepoID = promotedToRepoID
        self.prStatus = prStatus
        self.prNumber = prNumber
        self.foreignHead = foreignHead
        self.pinnedAt = pinnedAt
        self.pinSortOrder = pinSortOrder
        self.location = location
        // Defaulted from the location's own pair so all existing construction
        // sites keep satisfying "a `.remote` row has an origin" without being
        // revisited.
        self.origin = origin ?? location.originPair
        self.pendingPrompt = pendingPrompt
        self.pendingPromptSubmit = pendingPromptSubmit
        self.prObservation = prObservation
        self.remoteParentAssigned = remoteParentAssigned
        self.archivedClaudeSpawnExtras = archivedClaudeSpawnExtras
    }

    enum CodingKeys: String, CodingKey {
        case id, repoID, name, displayName, branch, path, status
        case hasConflicts, createdAt, archivedAt, tmuxServer
        case archivedClaudeSessions, archivedAgentTabs, sortOrder, archivedHeadSHA
        case liveClaudeSessionCount, parentWorktreeID, autoArchiveOnMerge
        case autoHibernateOnMerge
        case promotedToRepoID, prStatus, prNumber, foreignHead, pinnedAt, pinSortOrder
        case locationKind, providerName, providerSessionID, pendingPrompt, pendingPromptSubmit
        case prObservation, remoteParentAssigned
        case archivedClaudeSpawnExtras
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        repoID = try c.decodeIfPresent(UUID.self, forKey: .repoID)
        name = try c.decode(String.self, forKey: .name)
        displayName = try c.decode(String.self, forKey: .displayName)
        branch = try c.decode(String.self, forKey: .branch)
        localPath = try c.decode(String.self, forKey: .path)
        status = try c.decode(WorktreeStatus.self, forKey: .status)
        hasConflicts = try c.decodeIfPresent(Bool.self, forKey: .hasConflicts) ?? false
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        archivedAt = try c.decodeIfPresent(Date.self, forKey: .archivedAt)
        tmuxServer = try c.decode(String.self, forKey: .tmuxServer)
        archivedClaudeSessions = try c.decodeIfPresent([String].self, forKey: .archivedClaudeSessions)
        archivedAgentTabs = try c.decodeIfPresent([ArchivedAgentTab].self, forKey: .archivedAgentTabs)
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        archivedHeadSHA = try c.decodeIfPresent(String.self, forKey: .archivedHeadSHA)
        liveClaudeSessionCount = try c.decodeIfPresent(Int.self, forKey: .liveClaudeSessionCount)
        parentWorktreeID = try c.decodeIfPresent(UUID.self, forKey: .parentWorktreeID)
        autoArchiveOnMerge = try c.decodeIfPresent(Bool.self, forKey: .autoArchiveOnMerge)
        autoHibernateOnMerge = try c.decodeIfPresent(Bool.self, forKey: .autoHibernateOnMerge)
        promotedToRepoID = try c.decodeIfPresent(UUID.self, forKey: .promotedToRepoID)
        prStatus = try c.decodeIfPresent(PRStatus.self, forKey: .prStatus)
        prNumber = try c.decodeIfPresent(Int.self, forKey: .prNumber)
        // Absent in JSON written before v67 — those rows predate fork-PR
        // checkout tracking, so treat them as ordinary TBD-created contents.
        foreignHead = try c.decodeIfPresent(Bool.self, forKey: .foreignHead) ?? false
        pinnedAt = try c.decodeIfPresent(Date.self, forKey: .pinnedAt)
        pinSortOrder = try c.decodeIfPresent(Int.self, forKey: .pinSortOrder)
        // Absent in JSON written before v70, and unknown kinds are what a
        // NEWER daemon will send an older app. Both land on `.local`: a
        // pre-v70 row genuinely is local, and an unrecognized kind is safer
        // read as local than dropped, which would fail the whole decode.
        //
        // The two provider keys carry the ORIGIN, and the kind decides only
        // whether the files are also over there. A landed row therefore
        // arrives as `locationKind: "local"` with the pair set.
        let kind = try c.decodeIfPresent(String.self, forKey: .locationKind) ?? "local"
        let provider = try c.decodeIfPresent(String.self, forKey: .providerName)
        let providerSession = try c.decodeIfPresent(String.self, forKey: .providerSessionID)
        if let provider, let providerSession {
            origin = WorktreeOrigin(provider: provider, sessionID: providerSession)
        } else {
            origin = nil
        }
        if kind == "remote", let provider, let providerSession {
            location = .remote(provider: provider, sessionID: providerSession)
        } else {
            location = .local
        }
        // The two keys are absent together, or not at all: a daemon old enough
        // to omit the submit bit omits the prompt too, so an absent bit here
        // never describes a prompt that is present. Nothing decides the
        // optional at this site either way — every consumer reads
        // `pendingPromptSubmitResolved`, which answers `false`.
        pendingPrompt = try c.decodeIfPresent(String.self, forKey: .pendingPrompt)
        pendingPromptSubmit = try c.decodeIfPresent(Bool.self, forKey: .pendingPromptSubmit)
        // Absent in JSON written before the PR-observation column: no attempt
        // is on record, which is itself distinct from a recorded `.none`.
        prObservation = try c.decodeIfPresent(PRObservation.self, forKey: .prObservation)
        // Absent in JSON written before v80. Those rows predate the marker, so
        // nothing recorded that adoption placed them; `false` is what the
        // column's own backfill then corrects for the rows it can.
        remoteParentAssigned = try c.decodeIfPresent(Bool.self, forKey: .remoteParentAssigned) ?? false
        // Absent in JSON from a daemon that predates the column.
        archivedClaudeSpawnExtras = try c.decodeIfPresent(
            [String: ClaudeSpawnExtras].self, forKey: .archivedClaudeSpawnExtras)
    }

    /// Hand-written because `location` is an enum with an associated value that
    /// rides the wire as three flat keys, which no synthesized encoder can
    /// produce. Every stored property is listed here: a property added to the
    /// struct and forgotten here would silently vanish between daemon and app.
    /// `WorktreeLocationTests.roundTripsAFullyPopulatedWorktree` is the guard.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encodeIfPresent(repoID, forKey: .repoID)
        try c.encode(name, forKey: .name)
        try c.encode(displayName, forKey: .displayName)
        try c.encode(branch, forKey: .branch)
        try c.encode(localPath, forKey: .path)
        try c.encode(status, forKey: .status)
        try c.encode(hasConflicts, forKey: .hasConflicts)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encodeIfPresent(archivedAt, forKey: .archivedAt)
        try c.encode(tmuxServer, forKey: .tmuxServer)
        try c.encodeIfPresent(archivedClaudeSessions, forKey: .archivedClaudeSessions)
        try c.encodeIfPresent(archivedAgentTabs, forKey: .archivedAgentTabs)
        try c.encode(sortOrder, forKey: .sortOrder)
        try c.encodeIfPresent(archivedHeadSHA, forKey: .archivedHeadSHA)
        try c.encodeIfPresent(liveClaudeSessionCount, forKey: .liveClaudeSessionCount)
        try c.encodeIfPresent(parentWorktreeID, forKey: .parentWorktreeID)
        try c.encodeIfPresent(autoArchiveOnMerge, forKey: .autoArchiveOnMerge)
        try c.encodeIfPresent(autoHibernateOnMerge, forKey: .autoHibernateOnMerge)
        try c.encodeIfPresent(promotedToRepoID, forKey: .promotedToRepoID)
        try c.encodeIfPresent(prStatus, forKey: .prStatus)
        try c.encodeIfPresent(prNumber, forKey: .prNumber)
        try c.encode(foreignHead, forKey: .foreignHead)
        try c.encodeIfPresent(pinnedAt, forKey: .pinnedAt)
        try c.encodeIfPresent(pinSortOrder, forKey: .pinSortOrder)
        switch location {
        case .local: try c.encode("local", forKey: .locationKind)
        case .remote: try c.encode("remote", forKey: .locationKind)
        }
        // The origin rides the same two keys, whatever the kind says.
        try c.encodeIfPresent(origin?.provider, forKey: .providerName)
        try c.encodeIfPresent(origin?.sessionID, forKey: .providerSessionID)
        try c.encodeIfPresent(pendingPrompt, forKey: .pendingPrompt)
        try c.encodeIfPresent(pendingPromptSubmit, forKey: .pendingPromptSubmit)
        try c.encodeIfPresent(prObservation, forKey: .prObservation)
        try c.encode(remoteParentAssigned, forKey: .remoteParentAssigned)
        try c.encodeIfPresent(archivedClaudeSpawnExtras, forKey: .archivedClaudeSpawnExtras)
    }
}

public enum TerminalActivityState: String, Codable, Sendable {
    case unknown
    case working
    case idle
    case waitingForUser = "waiting_for_user"
}

/// WHO parked a session — persisted alongside `hibernatedAt` so an explicit
/// user park can be distinguished from an automatic one (and survive the
/// wake-on-focus sweep, which must not silently undo a manual park).
public enum HibernateReason: String, Codable, Sendable {
    /// Idle-sweep auto-hibernation.
    case auto
    /// Explicit user "Hibernate now" (terminal.hibernate RPC or the legacy
    /// terminal.suspend shim). Excluded from wake-on-focus.
    case manual
    /// Crash-recovery / reconcile parking (window or server gone).
    case recovery
    /// Parked because the worktree's PR merged — system-initiated, so it
    /// auto-wakes on focus like `.auto`.
    case merged
    /// The agent's own process left. Two writers record it, one per transport:
    ///
    ///   - **tmux** — `TerminalStore.stampSessionExited`, from Claude's
    ///     `SessionEnd` hook, for the reasons that mean the process is going
    ///     away rather than starting a new session inside the same process.
    ///   - **pty holder** — the holder-exit park (`HolderExitParker`), when the
    ///     registry sees a Claude or Codex job end while the daemon runs
    ///     (`docs/specs/2026-11-30-holder-exit-park-design.md`).
    ///
    /// Both mean the same thing: the process left, the tab stays, and the
    /// session id is known. Deliberately the SAME state as a deliberate park:
    /// process gone, terminal alive, session id known. One state means one
    /// wake path and one UI; see
    /// `docs/specs/2026-09-05-transcript-composer-design.md`, landing in
    /// PR #821, where "A separate exited state beside hibernation" is a
    /// rejected alternative.
    ///
    /// A parked `.exited` row wakes only on a gesture — the Wake button,
    /// `tbd terminal wake`, or a send — never on focus or tab activation:
    /// TBD cannot tell a deliberate `/exit` from a kill, and a deliberate
    /// exit must stay exited. An app binary that predates this case decodes
    /// it as `.auto` through the lenient decoder below, and wakes it on focus.
    case exited

    // Custom lenient decoder: the SYNTHESIZED `Decodable` throws
    // `DecodingError.dataCorrupted` on any raw value this build doesn't know.
    // Because `Terminal.hibernateReason` and `TerminalHibernationDelta`
    // .hibernateReason ride the RPC wire, a `.merged` (or any future case)
    // written by a newer daemon would fail the ENTIRE Terminal/delta decode on
    // an older app binary — the blank-app class of failure. Falling back to
    // `.auto` is semantically safe: wake-on-focus only special-cases `.manual`,
    // so an unknown reason and `.auto` behave identically. `Encodable` stays
    // synthesized (always writes the true raw value).
    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = HibernateReason(rawValue: raw) ?? .auto
    }
}
/// Which mechanism carries a terminal's session.
///
/// Every session TBD opens is a holder session. A tmux row is one opened
/// before that, and keeps its transport until `tbd terminal migrate` moves it,
/// so both transports coexist for as long as any such row does.
public enum TerminalTransport: String, Codable, Sendable, Equatable {
    /// The session lives in a tmux window; `tmuxWindowID`/`tmuxPaneID` address it.
    case tmux
    /// The session's pty master is owned by a `TBDHolder` process.
    /// `tmuxWindowID`/`tmuxPaneID` are NOT NULL from the v1 schema and cannot be
    /// relaxed, so such a row carries empty strings there and must be
    /// discriminated by this value alone — never by those columns.
    case holder
}

/// The Claude spawn values a terminal's starter passed — a settings overlay,
/// plugin folders and a Claude model — stored unchanged so TBD can apply them
/// to the starts the starter does not make: wake, account switch, reopen,
/// revive (docs/specs/2026-10-24-terminal-plugin-dirs-design.md, "What TBD
/// stores"; docs/specs/2026-11-10-create-with-profile-and-model-design.md).
///
/// Stored as the JSON object
/// `{"claudeSettingsOverlay": <string>, "model": <string>, "pluginDirs": [<path>, ...]}`,
/// with a key omitted when it is nil — on the terminal row, on its history
/// entry, and as the values of an archived worktree's session-id-keyed map.
/// Unknown keys are ignored on decode, so later keys can join the object
/// without a migration. The overlay is stored as plain text and must not hold
/// secrets.
public struct ClaudeSpawnExtras: Codable, Sendable, Equatable {
    /// JSON object text merged into the session's settings file.
    public var claudeSettingsOverlay: String?
    /// Absolute plugin folder paths, each passed as `--plugin-dir`.
    public var pluginDirs: [String]?
    /// The Claude model, an alias such as `opus` or an exact model ID. Every
    /// start of the tab passes it as `ANTHROPIC_MODEL`, ahead of the profile's
    /// own model. TBD passes it to Claude Code unchanged.
    public var model: String?

    public init(claudeSettingsOverlay: String? = nil, pluginDirs: [String]? = nil, model: String? = nil) {
        self.claudeSettingsOverlay = claudeSettingsOverlay
        self.pluginDirs = pluginDirs
        self.model = model
    }

    /// These values with an empty field normalized to nil — an overlay or a
    /// model that is nil or whitespace only, a `pluginDirs` that is nil or
    /// empty — or nil when every field is empty, so "nothing passed" has one
    /// spelling. A non-blank overlay or model is kept verbatim, not trimmed.
    public var nonEmpty: ClaudeSpawnExtras? {
        let overlay = claudeSettingsOverlay.flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        }
        let dirs = pluginDirs.flatMap { $0.isEmpty ? nil : $0 }
        let model = self.model.flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        }
        guard overlay != nil || dirs != nil || model != nil else { return nil }
        return ClaudeSpawnExtras(claudeSettingsOverlay: overlay, pluginDirs: dirs, model: model)
    }
}

/// The per-terminal options a Codex tab was launched with: its model override,
/// the Codex features turned off for it, and its dedicated Codex home.
///
/// Recorded on the terminal row at spawn, because every later relaunch of
/// Codex in that same tab has nothing else to read them from, and a relaunch
/// without them would quietly start the tab on the default model with those
/// features back on, or on the shared home without its guard.
public struct CodexLaunchOptions: Codable, Sendable, Equatable {
    /// Passed to Codex as `-c model="<id>"`. Nil when the tab took the `tbd`
    /// Codex profile's model.
    public var model: String?
    /// Passed to Codex as `--disable <feature>`, in launch order.
    public var disabledFeatures: [String]
    /// The dedicated Codex home the tab was created with
    /// (`tbd terminal create --codex-home`), or nil for the shared home. A
    /// relaunch validates this home again and launches in it, or refuses; it
    /// never falls back to the shared home.
    public var codexHome: String?

    public init(model: String? = nil, disabledFeatures: [String] = [], codexHome: String? = nil) {
        self.model = model
        self.disabledFeatures = disabledFeatures
        self.codexHome = codexHome
    }

    /// The options worth recording for a launch, or nil when it used none, so
    /// a tab started without options keeps a NULL column and relaunches with
    /// the default command. An empty model is no override, matching
    /// `CodexSpawnCommandBuilder.modelOverrideArgument`.
    public static func recorded(
        model: String?, disabledFeatures: [String], codexHome: String? = nil
    ) -> CodexLaunchOptions? {
        let model = model.flatMap { $0.isEmpty ? nil : $0 }
        guard model != nil || !disabledFeatures.isEmpty || codexHome != nil else { return nil }
        return CodexLaunchOptions(
            model: model, disabledFeatures: disabledFeatures, codexHome: codexHome)
    }

    enum CodingKeys: String, CodingKey {
        case model, disabledFeatures, codexHome
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        disabledFeatures = try c.decodeIfPresent([String].self, forKey: .disabledFeatures) ?? []
        codexHome = try c.decodeIfPresent(String.self, forKey: .codexHome)
    }
}

public struct Terminal: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public var worktreeID: UUID
    public var tmuxWindowID: String
    public var tmuxPaneID: String
    public var label: String?
    public var createdAt: Date
    public var pinnedAt: Date?
    public var claudeSessionID: String?
    public var suspendedAt: Date?
    public var suspendedSnapshot: String?
    public var profileID: UUID?
    /// Absolute path to the JSONL file Claude is writing for the current
    /// session, captured via the SessionStart hook. Persisted so the
    /// transcript handler can re-target accurately across `/clear` and
    /// `/compact` rollovers (where Claude may pick a different
    /// `~/.claude/projects/` subdirectory than cwd would suggest).
    public var transcriptPath: String?
    /// Ordering watermark for accepted SessionStart identity rollovers.
    /// Independent from activity and prompt timestamps because either hook
    /// can arrive late while describing the previous session.
    public var sessionOrderObservedAt: Date?
    /// Safe byte offset from which Codex transcript lifecycle recovery may
    /// begin. Nil means no durable boundary is known for this session.
    public var codexTranscriptBoundaryOffset: Int64?
    /// Durable process-incarnation nonce used to reject delayed SessionStart
    /// hooks after a terminal is recreated. A Claude spawn made with a
    /// session-mod feature on carries one from creation, unless it forks a new
    /// session (`--fork-session`: a carryover, a forked profile swap), which
    /// learns its session ID only after it starts. Nil identifies legacy rows,
    /// those forks, and rows created with every feature off, until their first
    /// process replacement.
    public var sessionIncarnationID: UUID?
    /// Replacement token staged while the current process is being made
    /// inert. Process-bound hooks are rejected while this is non-nil; tmux
    /// replacement confirmation promotes it to `sessionIncarnationID`.
    public var pendingSessionIncarnationID: UUID?
    public var kind: TerminalKind?
    public var activityState: TerminalActivityState
    /// When set, the terminal is HIBERNATED: its `claude` process was
    /// gracefully terminated to reclaim memory, but the tmux window (and its
    /// shell) is kept alive. `claudeSessionID` still points at the session to
    /// resume via `claude --resume` on wake. `nil` = not hibernated. Distinct
    /// from `suspendedAt` (which kills the tmux window's program entirely and
    /// snapshots the pane); a hibernated terminal keeps its live window.
    public var hibernatedAt: Date?
    /// WHO parked this session (see `HibernateReason`). Stamped together with
    /// `hibernatedAt` at park time and cleared with it on wake. `nil` on
    /// legacy rows parked before the column existed (pre-v46) — treated like
    /// `.auto`, i.e. still eligible for wake-on-focus.
    public var hibernateReason: HibernateReason?
    /// User pin that exempts this terminal from auto-hibernation. `false` =
    /// eligible for the idle timer; `true` = the daemon never auto-hibernates
    /// it (manual "Hibernate now" still works). Persisted per-terminal.
    public var keepWarm: Bool
    /// When non-nil, a session-limit auto-resume is scheduled to fire at this
    /// instant (mirrors the terminal's single `pending` scheduled_resumes
    /// row). Drives the "⏳ resumes 1:01pm" tab badge. Optional for
    /// decode-compat with pre-v43 rows/JSON.
    public var pendingResumeAt: Date?
    /// Where `activityState` came from. `nil` on rows written before the
    /// provenance columns existed, and on rows a future writer forgets to
    /// stamp — which is why `observedActivity` refuses to build a fact out of
    /// half a triple.
    public var activityStateSource: FactSource?
    /// When `activityState` was observed — the moment the machine fact was
    /// read, not the moment the row was written.
    public var activityStateObservedAt: Date?
    /// Ordering watermark for activity events. Unlike
    /// `activityStateObservedAt`, this advances for a newer observation that
    /// confirms the same semantic state, so it must not be used as an
    /// at-rest-since timestamp.
    public var activityStateOrderObservedAt: Date?
    /// The structured reason this session is waiting: the block the agent
    /// reported over OSC 7501, written by `ProgramStatusStore` beside
    /// `activityState` and carrying no message text. Rewritten with every
    /// value the store writes, so it describes the *current* wait or nothing
    /// at all.
    public var awaitingInputReason: AwaitingInputReason?
    /// When `awaitingInputReason` was observed.
    public var awaitingInputObservedAt: Date?
    /// Which mechanism carries this session. Stamped at creation and never
    /// changed. Rows and JSON written before the column existed decode as
    /// `.tmux`, which is what they are.
    public var transport: TerminalTransport
    /// PID of the `TBDHolder` process owning the pty master, for
    /// `transport == .holder` rows. Nil for tmux rows, and nil on a holder row
    /// only while the holder is being established.
    public var holderPID: Int32?
    /// PID of the job the holder `forkpty()`d. Nil for tmux rows.
    public var childPID: Int32?
    /// When the job named by `childPID` was started, for the identity checks
    /// that guard against pid reuse.
    ///
    /// Nil means this row has never been through a park/wake cycle, so its
    /// `createdAt` is still the moment its child was born and remains the right
    /// anchor — every reader spells that `holderChildStartedAt ?? createdAt`. A
    /// woken session's child is younger than its row by however long the
    /// session was parked, which is exactly the case `createdAt` alone cannot
    /// describe. Cleared with the two pid columns when a row parks.
    public var holderChildStartedAt: Date?

    /// The declared dev server this tab runs, or nil for every other tab.
    /// Stamped at spawn and never changed.
    public var serverName: String?

    /// Why the last automatic wake of this parked tab was held by the user's
    /// start-admission command, and when. Both are set together on a held wake
    /// and cleared together by the next successful one. The parked pane's
    /// notice shows them. Nil on a tab no hold has touched.
    public var startHeldReason: String?
    public var startHeldAt: Date?

    /// The Claude spawn values this terminal's starter passed, reapplied on
    /// every later start of its session. Nil when nothing was passed, on rows
    /// written before the column existed, and when the stored object does not
    /// decode.
    public var claudeSpawnExtras: ClaudeSpawnExtras?

    /// Whether the app's own composer holds an unsent draft for this terminal,
    /// as the app last reported it. Response-derived and never persisted: the
    /// draft lives only in the app's memory, and `terminal.list` fills this in
    /// so a caller can see what a `terminal close` would discard. nil wherever
    /// a response did not fill it in.
    public var hasComposerDraft: Bool?

    /// The options this tab's Codex was launched with, or nil when it was
    /// launched with none — every non-Codex tab, every Codex tab started
    /// without a model or disabled features, and every row older than the
    /// column. Stamped at spawn, reapplied whenever Codex is relaunched in this
    /// tab, and cleared when the tab stops running Codex.
    public var codexLaunchOptions: CodexLaunchOptions?

    /// `activityState` as a fact — value, source, observed-at — or nil.
    ///
    /// Nil whenever either provenance column is missing, deliberately: a bare
    /// value with no source and no age must not be able to masquerade as an
    /// observation. Callers that want the raw enumeration can still read
    /// `activityState`; callers that want to *reason* about it get the triple
    /// or nothing.
    public var observedActivity: ObservedFact<TerminalActivityState>? {
        guard let activityStateSource, let activityStateObservedAt else { return nil }
        return ObservedFact(
            value: activityState, source: activityStateSource, observedAt: activityStateObservedAt)
    }

    /// Whether this row is parked because Claude's own process left, rather than
    /// because TBD parked it. Both columns are required: `hibernatedAt` is what
    /// makes it a park at all, and the reason is what says who ended it.
    public var isExitStamped: Bool {
        hibernatedAt != nil && hibernateReason == .exited
    }

    public init(id: UUID = UUID(), worktreeID: UUID, tmuxWindowID: String,
                tmuxPaneID: String, label: String? = nil, createdAt: Date = Date(),
                pinnedAt: Date? = nil, claudeSessionID: String? = nil,
                suspendedAt: Date? = nil, suspendedSnapshot: String? = nil,
                profileID: UUID? = nil,
                transcriptPath: String? = nil,
                sessionOrderObservedAt: Date? = nil,
                codexTranscriptBoundaryOffset: Int64? = nil,
                sessionIncarnationID: UUID? = nil,
                pendingSessionIncarnationID: UUID? = nil,
                kind: TerminalKind? = nil,
                activityState: TerminalActivityState = .unknown,
                hibernatedAt: Date? = nil,
                hibernateReason: HibernateReason? = nil,
                keepWarm: Bool = false,
                pendingResumeAt: Date? = nil,
                activityStateSource: FactSource? = nil,
                activityStateObservedAt: Date? = nil,
                activityStateOrderObservedAt: Date? = nil,
                awaitingInputReason: AwaitingInputReason? = nil,
                awaitingInputObservedAt: Date? = nil,
                transport: TerminalTransport = .tmux,
                holderPID: Int32? = nil,
                childPID: Int32? = nil,
                holderChildStartedAt: Date? = nil,
                claudeSpawnExtras: ClaudeSpawnExtras? = nil) {
        self.id = id
        self.worktreeID = worktreeID
        self.tmuxWindowID = tmuxWindowID
        self.tmuxPaneID = tmuxPaneID
        self.label = label
        self.createdAt = createdAt
        self.pinnedAt = pinnedAt
        self.claudeSessionID = claudeSessionID
        self.suspendedAt = suspendedAt
        self.suspendedSnapshot = suspendedSnapshot
        self.profileID = profileID
        self.transcriptPath = transcriptPath
        self.sessionOrderObservedAt = sessionOrderObservedAt
        self.codexTranscriptBoundaryOffset = codexTranscriptBoundaryOffset
        self.sessionIncarnationID = sessionIncarnationID
        self.pendingSessionIncarnationID = pendingSessionIncarnationID
        self.kind = kind
        self.activityState = activityState
        self.hibernatedAt = hibernatedAt
        self.hibernateReason = hibernateReason
        self.keepWarm = keepWarm
        self.pendingResumeAt = pendingResumeAt
        self.activityStateSource = activityStateSource
        self.activityStateObservedAt = activityStateObservedAt
        self.activityStateOrderObservedAt = activityStateOrderObservedAt
        self.awaitingInputReason = awaitingInputReason
        self.awaitingInputObservedAt = awaitingInputObservedAt
        self.transport = transport
        self.holderPID = holderPID
        self.childPID = childPID
        self.holderChildStartedAt = holderChildStartedAt
        self.claudeSpawnExtras = claudeSpawnExtras
    }

    enum CodingKeys: String, CodingKey {
        case id, worktreeID, tmuxWindowID, tmuxPaneID, label, createdAt
        case pinnedAt, claudeSessionID, suspendedAt, suspendedSnapshot, profileID, transcriptPath
        case sessionOrderObservedAt, codexTranscriptBoundaryOffset, sessionIncarnationID
        case pendingSessionIncarnationID, kind
        case activityState
        case hibernatedAt, hibernateReason, keepWarm, pendingResumeAt
        case activityStateSource, activityStateObservedAt, activityStateOrderObservedAt
        case awaitingInputReason, awaitingInputObservedAt
        case transport, holderPID, childPID, holderChildStartedAt
        case serverName
        case startHeldReason, startHeldAt
        case claudeSpawnExtras
        case hasComposerDraft
        case codexLaunchOptions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        worktreeID = try c.decode(UUID.self, forKey: .worktreeID)
        tmuxWindowID = try c.decode(String.self, forKey: .tmuxWindowID)
        tmuxPaneID = try c.decode(String.self, forKey: .tmuxPaneID)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        pinnedAt = try c.decodeIfPresent(Date.self, forKey: .pinnedAt)
        claudeSessionID = try c.decodeIfPresent(String.self, forKey: .claudeSessionID)
        suspendedAt = try c.decodeIfPresent(Date.self, forKey: .suspendedAt)
        suspendedSnapshot = try c.decodeIfPresent(String.self, forKey: .suspendedSnapshot)
        profileID = try c.decodeIfPresent(UUID.self, forKey: .profileID)
        transcriptPath = try c.decodeIfPresent(String.self, forKey: .transcriptPath)
        sessionOrderObservedAt = try c.decodeIfPresent(Date.self, forKey: .sessionOrderObservedAt)
        codexTranscriptBoundaryOffset = try c.decodeIfPresent(
            Int64.self, forKey: .codexTranscriptBoundaryOffset)
        sessionIncarnationID = try c.decodeIfPresent(UUID.self, forKey: .sessionIncarnationID)
        pendingSessionIncarnationID = try c.decodeIfPresent(
            UUID.self, forKey: .pendingSessionIncarnationID)
        kind = try c.decodeIfPresent(TerminalKind.self, forKey: .kind)
        activityState = try c.decodeIfPresent(TerminalActivityState.self, forKey: .activityState) ?? .unknown
        hibernatedAt = try c.decodeIfPresent(Date.self, forKey: .hibernatedAt)
        hibernateReason = try c.decodeIfPresent(HibernateReason.self, forKey: .hibernateReason)
        keepWarm = try c.decodeIfPresent(Bool.self, forKey: .keepWarm) ?? false
        pendingResumeAt = try c.decodeIfPresent(Date.self, forKey: .pendingResumeAt)
        // Absent in JSON written before the state model's provenance columns.
        // Such a row carries a value with no source and no age, and
        // `observedActivity` reports exactly that by returning nil.
        activityStateSource = try c.decodeIfPresent(FactSource.self, forKey: .activityStateSource)
        activityStateObservedAt = try c.decodeIfPresent(Date.self, forKey: .activityStateObservedAt)
        activityStateOrderObservedAt = try c.decodeIfPresent(
            Date.self, forKey: .activityStateOrderObservedAt)
        awaitingInputReason = try c.decodeIfPresent(AwaitingInputReason.self, forKey: .awaitingInputReason)
        awaitingInputObservedAt = try c.decodeIfPresent(Date.self, forKey: .awaitingInputObservedAt)
        // Decoded as a raw string rather than as the enum so an unrecognized
        // transport from a newer daemon degrades to tmux instead of failing the
        // whole payload — the same rule `TerminalStore` applies to the column.
        // Absent means the sender predates the holder transport, which is
        // exactly what `.tmux` says. THIS LINE IS LOAD-BEARING: `init(from:)` is
        // hand-written, so a defaulted property compiles without it and then
        // silently reports `.tmux` for every holder row that crosses the wire.
        transport = try c.decodeIfPresent(String.self, forKey: .transport)
            .flatMap(TerminalTransport.init(rawValue:)) ?? .tmux
        holderPID = try c.decodeIfPresent(Int32.self, forKey: .holderPID)
        childPID = try c.decodeIfPresent(Int32.self, forKey: .childPID)
        holderChildStartedAt = try c.decodeIfPresent(Date.self, forKey: .holderChildStartedAt)
        serverName = try c.decodeIfPresent(String.self, forKey: .serverName)
        startHeldReason = try c.decodeIfPresent(String.self, forKey: .startHeldReason)
        startHeldAt = try c.decodeIfPresent(Date.self, forKey: .startHeldAt)
        // Absent in JSON from a daemon that predates the column.
        claudeSpawnExtras = try c.decodeIfPresent(ClaudeSpawnExtras.self, forKey: .claudeSpawnExtras)
        hasComposerDraft = try c.decodeIfPresent(Bool.self, forKey: .hasComposerDraft)
        codexLaunchOptions = try c.decodeIfPresent(
            CodexLaunchOptions.self, forKey: .codexLaunchOptions)
    }
}

public extension Terminal {
    var isCodexTerminal: Bool {
        kind == .codex || label == TerminalLabel.codex
    }

    /// The recorded wait reason says a prompt is on screen right now.
    ///
    /// Only `.promptOnScreen` counts. `.doneWaiting`, `.informational` and
    /// `.unrecognized` are no signal, and an unknown class is never guessed
    /// into the prompt class — see `AwaitingInputClass`.
    ///
    /// A parked terminal never counts, whatever its columns say. Parking kills
    /// the agent process, so whatever prompt was on screen went with it; the
    /// park clears the columns in the same write, and this guard keeps a row
    /// calm through the window before the app learns that.
    var hasPromptOnScreen: Bool {
        !isParked && awaitingInputReason?.classification == .promptOnScreen
    }

    /// Whether the tab is Claude's by kind: a Claude-kind row, or a row
    /// written before kinds were recorded, and never a Codex tab. The kind
    /// half of `isClaudeResumable`, for a path that asks before it has a
    /// session to resume: the exit stamp, which parks a row only so a later
    /// wake can resume its Claude.
    var isClaudeTab: Bool {
        guard !isCodexTerminal else { return false }
        return kind == .claude || kind == nil
    }

    /// True only for Claude terminals whose session can be resumed through
    /// Claude-specific lifecycle flows like suspend/resume and dead-window
    /// preservation.
    var isClaudeResumable: Bool {
        claudeSessionID != nil && isClaudeTab
    }

    /// Whether this row has an agent session the daemon's recovery could
    /// resume: a session id that is not blank, on a tab that may resume it as
    /// Claude (`claudeResumeDecision`) or that is Codex's by kind.
    ///
    /// **The one statement of that rule.** The daemon's
    /// `Terminal.recoveryResumePlan` starts from it, so every path that reads
    /// that plan answers alike: the holder-exit park and reconcile park a row
    /// that has one, and reconcile deletes a row that has none once its holder
    /// is gone. The app reads it to know, before it hands a session back,
    /// whether the daemon will park the row or delete it.
    ///
    /// Only an explicit `.codex` kind counts for Codex. A Codex label keeps a
    /// row from being resumed as Claude, but says nothing about whose the
    /// recorded id is, so a row labelled Codex of any other kind has none.
    var hasRecoverableAgentSession: Bool {
        guard let sessionID = claudeSessionID,
              !sessionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return claudeResumeDecision.resumableSessionID != nil || kind == .codex
    }

    /// Whether a path that would run `claude --resume` against this row may,
    /// and with which id.
    ///
    /// **Every such path asks this, and reads the id it resumes from here.** A
    /// session id on a row is not evidence that the tab is a Claude tab:
    /// `SessionStart` records an id onto any non-Codex row whose Claude carries
    /// TBD's hook, a shell tab included. Resuming that id would replace
    /// whatever the tab runs with a bare `claude --resume` launched TBD's way —
    /// dropping however the person launched theirs, a wrapper that set up its
    /// own credentials or environment included. The tab's kind decides, through
    /// `isClaudeResumable`; the session id only says what to resume once it
    /// has.
    var claudeResumeDecision: ClaudeResumeDecision {
        guard let sessionID = claudeSessionID else { return .noSession }
        guard isClaudeResumable else {
            // With a session id present, only these two kinds fail
            // `isClaudeResumable`: a Codex tab (by kind or by label) and a shell.
            return .notAClaudeTab(isCodexTerminal ? .codex : (kind ?? .shell))
        }
        return .resume(sessionID: sessionID)
    }

    /// True when the terminal is currently hibernated (claude process killed,
    /// tmux window kept alive). See `hibernatedAt`.
    ///
    /// `hibernatedAt` is the ONE authoritative "parked" timestamp going forward.
    /// (`suspendedAt` is legacy-read-only — see `isParked`.)
    var isHibernated: Bool { hibernatedAt != nil }

    /// The single authoritative "is this session parked?" concept after the
    /// suspend/hibernate merge. A terminal is parked when its Claude process has
    /// been torn down and the row is holding a resume session id, regardless of
    /// which timestamp column recorded it:
    ///   - `hibernatedAt` — written by ALL new code (the unified park path).
    ///   - `suspendedAt` — LEGACY, read-only. Rows parked by the pre-merge
    ///     Suspend feature (or by an old daemon build) only have this column set;
    ///     they must still read as parked so the UI shows the moon + snapshot and
    ///     wake fully un-parks them. New code never writes `suspendedAt`; the v40
    ///     migration backfills existing legacy rows into `hibernatedAt`, but a row
    ///     written by an old binary after the migration ran would still land here.
    var isParked: Bool { hibernatedAt != nil || suspendedAt != nil }

    /// Whether this terminal may be AUTO-hibernated by the idle timer right
    /// now. Encodes the hard safety rails (see `HibernationGate` for the
    /// idle-duration check, which needs the timeout + clock this pure property
    /// can't see):
    ///   - must be a resumable Claude session,
    ///   - not already hibernated or suspended,
    ///   - not pinned keep-warm,
    ///   - not actively running a turn (`.working`),
    ///   - not waiting on a permission prompt (`.waitingForUser` — a raised
    ///     hand; hibernating would eat it),
    ///   - not `.unknown` — the agent has not reported its state, so a turn
    ///     may be running.
    /// Manual "Hibernate now" bypasses the keep-warm, unknown-activity and
    /// idle checks but keeps the running/permission rails (see
    /// `isManuallyHibernatable`).
    ///
    /// Transport does not enter into it: a holder-backed row is as eligible as
    /// a tmux-backed one, because both have a park mechanic and a wake path —
    /// see `isManuallyHibernatable`, which this defers the rails to.
    func isAutoHibernationEligible() -> Bool {
        isManuallyHibernatable() && !keepWarm && activityState != .unknown
    }

    /// Whether a MANUAL "Hibernate now" may act on this terminal. Same rails as
    /// auto except keep-warm, unknown activity and idle-time don't apply — the
    /// user asked explicitly, and a session that cannot report its state would
    /// otherwise never be parkable. Still refuses to hibernate an in-flight
    /// turn or a raised permission hand.
    ///
    /// The rails are the same on every transport. Park and wake on the holder
    /// transport do not go through tmux at all — the park ends the child by
    /// SIGTERM (abandoning the holder if that does not end it), confirms the
    /// child is gone, and clears the row's pids, and the wake spawns a fresh
    /// holder running `claude --resume`. A holder row's `tmuxWindowID`/
    /// `tmuxPaneID` are empty strings by construction and neither path reads
    /// them.
    func isManuallyHibernatable() -> Bool {
        guard isClaudeResumable else { return false }
        guard hibernatedAt == nil, suspendedAt == nil else { return false }
        switch activityState {
        case .working, .waitingForUser:
            return false
        case .idle, .unknown:
            return true
        }
    }
}

/// What `Terminal.claudeResumeDecision` decided.
public enum ClaudeResumeDecision: Equatable, Sendable {
    /// A Claude tab with a captured session: resume this id.
    case resume(sessionID: String)
    /// The row names no session to resume.
    case noSession
    /// The row names a session, but its tab is a shell or Codex tab. Nothing
    /// may resume a Claude session in it.
    case notAClaudeTab(TerminalKind)

    /// The id to resume, or nil when nothing may be resumed.
    public var resumableSessionID: String? {
        if case .resume(let sessionID) = self { return sessionID }
        return nil
    }

    /// The one-line reason a `.notAClaudeTab` refusal gives, worded once so
    /// the swap, the wake and the park say the same thing.
    public static func notAClaudeTabReason(_ kind: TerminalKind) -> String {
        "This is a \(kind.rawValue) tab, not a Claude tab, so TBD will not resume a Claude session in it"
    }
}

public enum CredentialKind: String, Codable, Sendable {
    case oauth
    /// Isolated config dir like `.oauth`, but authenticated by a stored
    /// `claude setup-token` injected as `CLAUDE_CODE_OAUTH_TOKEN` rather than
    /// by an interactive `/login` into the dir.
    case oauthToken
    case apiKey
    case bedrock
}

public struct ModelProfile: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public var name: String
    public var kind: CredentialKind
    /// Optional Anthropic-compatible endpoint URL. nil = use Claude default
    /// (i.e. don't set ANTHROPIC_BASE_URL when spawning).
    public var baseURL: String?
    /// Optional model id passed via ANTHROPIC_MODEL. nil = use Claude default.
    public var model: String?
    /// AWS region for Bedrock profiles (e.g. "us-west-2"). nil for non-Bedrock kinds.
    public var awsRegion: String?
    /// Named AWS profile to use for credential lookup. nil = use ambient credentials.
    public var awsProfile: String?
    /// Ordered list of fallback model ids (up to three) written into the Claude
    /// Code `fallbackModel` settings.json key, so spawned interactive sessions
    /// degrade to an alternate model on overload instead of hard-failing. The
    /// id namespace is profile-specific (bedrock/proxy/oauth differ), so this
    /// lives on the profile, not globally. nil/empty = no fallback configured.
    public var fallbackModels: [String]?
    /// Free-form env-var overrides applied to spawned sessions (profile scope).
    public var envOverrides: [String: String]
    public var createdAt: Date
    public var lastUsedAt: Date?
    /// Drag-and-drop display order (mirrors `Worktree.sortOrder`). Defaults to
    /// 0 so existing JSON/rows without this field still decode.
    public var sortOrder: Int
    /// Per-profile opt-out from the balancing pool (design 2026-09-05 §4).
    /// When true, this profile is never chosen by the launch policy or
    /// suggested by the limit offer. Defaults to false so existing JSON/rows without this
    /// field still decode as "in the pool" (the default state).
    public var poolOptOut: Bool

    public init(id: UUID = UUID(), name: String, kind: CredentialKind,
                baseURL: String? = nil, model: String? = nil,
                awsRegion: String? = nil, awsProfile: String? = nil,
                fallbackModels: [String]? = nil,
                envOverrides: [String: String] = [:],
                createdAt: Date = Date(), lastUsedAt: Date? = nil,
                sortOrder: Int = 0, poolOptOut: Bool = false) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        self.model = model
        self.awsRegion = awsRegion
        self.awsProfile = awsProfile
        self.fallbackModels = fallbackModels
        self.envOverrides = envOverrides
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.sortOrder = sortOrder
        self.poolOptOut = poolOptOut
    }

    enum CodingKeys: String, CodingKey {
        case id, name, kind, baseURL, model, awsRegion, awsProfile, fallbackModels
        case envOverrides, createdAt, lastUsedAt, sortOrder, poolOptOut
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        // An unknown kind degrades to `.oauth` rather than throwing: the
        // profile list decodes as ONE array, so a throw on a single unknown
        // row would lose EVERY profile, not just that row.
        let rawKind = try c.decode(String.self, forKey: .kind)
        kind = CredentialKind(rawValue: rawKind) ?? .oauth
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        awsRegion = try c.decodeIfPresent(String.self, forKey: .awsRegion)
        awsProfile = try c.decodeIfPresent(String.self, forKey: .awsProfile)
        fallbackModels = try c.decodeIfPresent([String].self, forKey: .fallbackModels)
        envOverrides = try c.decodeIfPresent(
            [String: String].self, forKey: .envOverrides) ?? [:]
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        lastUsedAt = try c.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        sortOrder = try c.decodeIfPresent(Int.self, forKey: .sortOrder) ?? 0
        // Absent means the sender knew nothing about the opt-out, which is the
        // default state: the profile is in the pool unless it says otherwise.
        poolOptOut = try c.decodeIfPresent(Bool.self, forKey: .poolOptOut) ?? false
    }
}

public struct ModelProfileUsage: Codable, Sendable, Equatable {
    public var profileID: UUID
    public var fiveHourPct: Double?
    public var sevenDayPct: Double?
    public var fiveHourResetsAt: Date?
    public var sevenDayResetsAt: Date?
    public var fetchedAt: Date?
    public var lastStatus: String?

    public init(profileID: UUID, fiveHourPct: Double? = nil, sevenDayPct: Double? = nil,
                fiveHourResetsAt: Date? = nil, sevenDayResetsAt: Date? = nil,
                fetchedAt: Date? = nil, lastStatus: String? = nil) {
        self.profileID = profileID
        self.fiveHourPct = fiveHourPct
        self.sevenDayPct = sevenDayPct
        self.fiveHourResetsAt = fiveHourResetsAt
        self.sevenDayResetsAt = sevenDayResetsAt
        self.fetchedAt = fetchedAt
        self.lastStatus = lastStatus
    }

    enum CodingKeys: String, CodingKey {
        case profileID, tokenID  // tokenID is the legacy key for one release window
        case fiveHourPct, sevenDayPct, fiveHourResetsAt, sevenDayResetsAt, fetchedAt, lastStatus
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let id = try c.decodeIfPresent(UUID.self, forKey: .profileID) {
            profileID = id
        } else {
            profileID = try c.decode(UUID.self, forKey: .tokenID)
        }
        fiveHourPct = try c.decodeIfPresent(Double.self, forKey: .fiveHourPct)
        sevenDayPct = try c.decodeIfPresent(Double.self, forKey: .sevenDayPct)
        fiveHourResetsAt = try c.decodeIfPresent(Date.self, forKey: .fiveHourResetsAt)
        sevenDayResetsAt = try c.decodeIfPresent(Date.self, forKey: .sevenDayResetsAt)
        fetchedAt = try c.decodeIfPresent(Date.self, forKey: .fetchedAt)
        lastStatus = try c.decodeIfPresent(String.self, forKey: .lastStatus)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(profileID, forKey: .profileID)
        try c.encodeIfPresent(fiveHourPct, forKey: .fiveHourPct)
        try c.encodeIfPresent(sevenDayPct, forKey: .sevenDayPct)
        try c.encodeIfPresent(fiveHourResetsAt, forKey: .fiveHourResetsAt)
        try c.encodeIfPresent(sevenDayResetsAt, forKey: .sevenDayResetsAt)
        try c.encodeIfPresent(fetchedAt, forKey: .fetchedAt)
        try c.encodeIfPresent(lastStatus, forKey: .lastStatus)
    }
}

/// One rate-limit bucket from the Claude OAuth usage API's `limits[]` array
/// (`GET https://api.anthropic.com/api/oauth/usage`). Captured as data —
/// unknown `kind` values flow through untouched so new API buckets appear
/// without a code change.
///
/// Kinds TBD keeps: `session` (5-hour window) and `weekly_all` (weekly, all
/// models), plus any future kind. The API may also send a model-scoped weekly
/// bucket; the daemon's usage parser drops it, because that model's usage
/// counts toward the plan's all-models limits rather than a separate cap.
public struct ClaudeUsageLimitBucket: Codable, Sendable, Equatable {
    /// Bucket identifier as the API names it (`session`, `weekly_all`, or a
    /// future kind).
    public var kind: String
    /// Grouping label from the API (`session`, `weekly`). nil if absent.
    public var group: String?
    /// Utilization percent on a 0–100 scale.
    public var percent: Double
    /// Severity label from the API (`normal`, `warning`, `critical`). nil if absent.
    public var severity: String?
    /// When this window resets. nil when the API sends null (e.g. an unused
    /// window).
    public var resetsAt: Date?
    /// The model a bucket is scoped to. Always nil on buckets the daemon
    /// emits, since it drops model-scoped buckets; kept because the
    /// `tbd profile list --json` capacity contract (schemaVersion 1) documents
    /// the key, and removing a field requires a version bump there.
    public var modelDisplayName: String?
    /// The API's `is_active` flag (which limit is currently binding). nil if absent.
    public var isActive: Bool?

    public init(kind: String, group: String? = nil, percent: Double,
                severity: String? = nil, resetsAt: Date? = nil,
                modelDisplayName: String? = nil, isActive: Bool? = nil) {
        self.kind = kind
        self.group = group
        self.percent = percent
        self.severity = severity
        self.resetsAt = resetsAt
        self.modelDisplayName = modelDisplayName
        self.isActive = isActive
    }

    /// Whether this bucket's window has ended: its reset instant is at or
    /// before `now`. The limit went back to zero at that instant, so a percent
    /// read before it no longer describes the account, however recent the
    /// reading. When the next window resets is unknown, because the 5-hour
    /// window starts at the first message after the reset. A bucket with no
    /// reset instant never counts as ended.
    ///
    /// The app's usage surfaces show such a bucket as a fresh window at 0%.
    /// The account picker sheet's own row order, and `tbd profile list`'s
    /// table, count it as 0% only in a snapshot whose last fetch succeeded
    /// (`ProfileUsageSnapshot.countsAsReset(_:at:)`). Account balancing does
    /// not apply this rule: it ranks an account by its last recorded percent.
    /// The rule itself is `UsageLimitWindow.hasEnded(resetsAt:at:)`, which
    /// Codex's windows follow too.
    public func windowHasEnded(at now: Date) -> Bool {
        UsageLimitWindow.hasEnded(resetsAt: resetsAt, at: now)
    }
}

/// When a usage limit's window has ended, for every provider's window type
/// (`ClaudeUsageLimitBucket`, `CodexRateLimitWindow`).
public enum UsageLimitWindow {
    /// Whether a window that resets at `resetsAt` has ended at `now`: the
    /// reset is at or before `now`. A window with no reset instant never
    /// counts as ended.
    public static func hasEnded(resetsAt: Date?, at now: Date) -> Bool {
        guard let resetsAt else { return false }
        return resetsAt <= now
    }
}

/// How long ago an instant was, in compact words: a reading's age ("updated
/// 3m ago") and how long ago a window reset ("reset 2h ago"). Its callers are
/// the app's `ProfileUsagePresentation.ageText` and ended-reset phrase, and
/// the RESET cell of `tbd profile list` (`agoText`); the CLI's usage-age
/// marker and Fable cell round on their own.
public enum UsageAge {
    /// The age of `date` at `now`: "just now" under a minute, otherwise whole
    /// minutes, hours or days, rounded down: "3m", "2h", "1d". A `date` after
    /// `now` reads "just now".
    public static func text(since date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return "just now" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        return "\(hours / 24)d"
    }

    /// `text` as a phrase: "just now" under a minute, otherwise the age with
    /// "ago": "5m ago", "2h ago", "1d ago".
    public static func agoText(since date: Date, now: Date) -> String {
        let age = text(since: date, now: now)
        return now.timeIntervalSince(date) < 60 ? age : "\(age) ago"
    }
}

/// Machine-readable classification of a profile's last usage-fetch outcome,
/// so the UI can render honest, distinct states instead of parsing the
/// free-form `status` string. Separates auth failures from rate limits from
/// network errors — the three demand different user affordances ("needs
/// re-login" vs "retrying" vs "temporarily unavailable").
///
/// New field: `statusKind` is optional on `ProfileUsageSnapshot` with an
/// `.unknown` default so payloads from an older daemon (which only sent the
/// `status` string) still decode.
public enum ProfileUsageStatusKind: String, Codable, Sendable, Equatable {
    /// Last fetch succeeded; `buckets` are current.
    case ok
    /// HTTP 429 — rate limited. The poller is backing off and will retry.
    case rateLimited
    /// HTTP 401/403 with a credential the daemon believes is present but the
    /// server rejected, AND automatic token refresh could not recover it. The
    /// profile needs the user to re-run `/login`.
    case needsLogin
    /// No stored credential at all for this profile (never logged in, or the
    /// keychain item is gone).
    case noCredentials
    /// A transport-level failure (DNS, timeout, offline). Transient; retried.
    case networkError
    /// The server replied 200 but the body didn't parse. Retried.
    case decodeError
    /// Some other HTTP status, or a snapshot from an older daemon that didn't
    /// classify. Treated as a generic retryable failure by the UI.
    case unknown
}

/// Per-profile usage snapshot for logged-in OAuth profiles, maintained by
/// the daemon's background poller. Persisted by the daemon as a regenerating
/// JSON cache (`oauth_profile_usage_snapshot` table, migration v55), so new
/// fields MUST stay decode-compatible with older stored JSON (optional or
/// defaulted).
public struct ProfileUsageSnapshot: Codable, Sendable, Equatable {
    /// Buckets from the last successful fetch (empty if none succeeded yet).
    public var buckets: [ClaudeUsageLimitBucket]
    /// When the buckets were last successfully fetched. nil = never.
    public var fetchedAt: Date?
    /// When a fetch was last attempted (success or failure).
    public var lastAttemptAt: Date
    /// "ok", or a failure description like
    /// "stale since 2026-07-03T18:00:00Z; fetch failed: HTTP 401".
    public var status: String
    /// Machine-readable classification of the last fetch outcome. Optional for
    /// decode-compat with older daemons; defaults to `.unknown` when absent.
    public var statusKind: ProfileUsageStatusKind
    /// Organization id from the last successful fetch's
    /// `anthropic-organization-id` response header. nil when the endpoint sent
    /// none, or the snapshot predates this field. Captured for account
    /// correlation; nothing renders it yet.
    ///
    /// Last initializer parameter and `decodeIfPresent` on the way in, so this
    /// stays decode-compatible in BOTH directions: stored JSON written before
    /// the field existed decodes with nil, and an older app tolerates the new
    /// key (unknown keys are ignored by `KeyedDecodingContainer`).
    public var organizationID: String?

    public init(buckets: [ClaudeUsageLimitBucket], fetchedAt: Date? = nil,
                lastAttemptAt: Date, status: String,
                statusKind: ProfileUsageStatusKind = .unknown,
                organizationID: String? = nil) {
        self.buckets = buckets
        self.fetchedAt = fetchedAt
        self.lastAttemptAt = lastAttemptAt
        self.status = status
        self.statusKind = statusKind
        self.organizationID = organizationID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.buckets = try container.decode([ClaudeUsageLimitBucket].self, forKey: .buckets)
        self.fetchedAt = try container.decodeIfPresent(Date.self, forKey: .fetchedAt)
        self.lastAttemptAt = try container.decode(Date.self, forKey: .lastAttemptAt)
        self.status = try container.decode(String.self, forKey: .status)
        // Absent (older daemon) → infer from the legacy string so callers still
        // get a usable classification: "ok" → .ok, else .unknown.
        self.statusKind = try container.decodeIfPresent(
            ProfileUsageStatusKind.self, forKey: .statusKind)
            ?? (self.status == "ok" ? .ok : .unknown)
        self.organizationID = try container.decodeIfPresent(
            String.self, forKey: .organizationID)
    }

    public var isOK: Bool { status == "ok" }

    /// Whether `bucket`, one of this snapshot's buckets, counts as a fresh
    /// window at 0% when the app's account picker sheet orders its rows at
    /// `now`, and in `tbd profile list`'s table: its window has ended
    /// (`ClaudeUsageLimitBucket.windowHasEnded(at:)`) and the last fetch
    /// succeeded (`isOK`). A reading whose fetch is failing keeps its
    /// recorded percent, however long ago its windows reset, so a broken
    /// account, such as one with a rejected token, never sorts or reads as
    /// the emptiest.
    public func countsAsReset(_ bucket: ClaudeUsageLimitBucket, at now: Date) -> Bool {
        isOK && bucket.windowHasEnded(at: now)
    }
}

public struct ModelProfileWithUsage: Codable, Sendable, Equatable {
    public let profile: ModelProfile
    public let usage: ModelProfileUsage?
    /// Computed by the daemon at list time (never persisted): the
    /// `oauthAccount.emailAddress` from the profile's isolated config dir
    /// `.claude.json`. Non-nil only for `.oauth` profiles that have completed
    /// `/login` inside a session. nil = not logged in, non-oauth kind, or an
    /// older daemon that doesn't send the field.
    public let loginIdentity: String?
    /// Absolute path of the profile's isolated `CLAUDE_CONFIG_DIR`
    /// (`~/tbd/profiles/<lowercased-uuid>/claude`). nil for bedrock profiles
    /// (no config-dir isolation) or an older daemon that doesn't send the field.
    public let configDirPath: String?
    /// Cached per-profile usage snapshot from the daemon's in-memory OAuth
    /// usage poller. Non-nil only for logged-in `.oauth` profiles once the
    /// poller has attempted a fetch. nil = non-oauth kind, not logged in, or
    /// an older daemon that doesn't send the field.
    public let usageSnapshot: ProfileUsageSnapshot?
    /// Last four characters of the stored token, computed by the daemon at list
    /// time and never persisted. Non-nil only for `.oauthToken` profiles with a
    /// stored secret. nil = other kind, no secret, or an older daemon.
    ///
    /// The list never carries the whole token: the app renders
    /// `Token •••• <tail>` so two token profiles can be told apart, and that is
    /// all it is ever given. The one RPC result that carries a whole token is
    /// `ModelProfileExecEnvironmentResult`, which `tbd profile exec` puts into
    /// its child's environment and never prints.
    public let tokenTail: String?
    /// Count of live Claude sessions on this profile (unparked, not hibernated).
    /// Computed by the daemon at list time (never persisted). Non-nil only on
    /// daemons that implement the load-balancing feature (design 2026-09-05);
    /// nil on older daemons.
    public let liveSessions: Int?
    /// The daemon's latest Fable reading for this profile, at any age (the
    /// reader judges freshness from `checkedAt`). nil = never checked, or an
    /// older daemon that doesn't send the field. Never carries a credential
    /// or reply text; see `FableAvailability`.
    public let fable: FableAvailability?
    public init(profile: ModelProfile, usage: ModelProfileUsage? = nil,
                loginIdentity: String? = nil, configDirPath: String? = nil,
                usageSnapshot: ProfileUsageSnapshot? = nil,
                tokenTail: String? = nil, liveSessions: Int? = nil,
                fable: FableAvailability? = nil) {
        self.profile = profile
        self.usage = usage
        self.loginIdentity = loginIdentity
        self.configDirPath = configDirPath
        self.usageSnapshot = usageSnapshot
        self.tokenTail = tokenTail
        self.liveSessions = liveSessions
        self.fable = fable
    }
}


public struct Config: Codable, Sendable, Equatable {
    public var defaultProfileID: UUID?
    public var primaryAgentPreference: PrimaryAgentPreference
    /// Claude spawn-env setting overrides, keyed by `ClaudeEnvSetting.id`.
    public var envSettingOverrides: [String: ClaudeEnvValue]
    /// Free-form env-var overrides applied to spawned sessions (global scope).
    public var envOverrides: [String: String]
    /// Global default for auto-archive-on-PR-merge, applied to worktrees whose
    /// per-worktree override is `nil`.
    public var autoArchiveOnMergeDefault: Bool
    /// Global default for auto-hibernate-on-PR-merge, applied to worktrees whose
    /// per-worktree override is `nil`.
    public var autoHibernateOnMergeDefault: Bool
    /// Global gate for session-limit auto-resume (spec 2026-07-03). Daemon-
    /// side because the daemon must act while the app is closed. Default OFF.
    public var autoResumeOnLimitReset: Bool
    /// Global, user-customizable system-prompt layer for scratch spaces
    /// (repo-less worktrees). `nil` means "use the built-in default"
    /// (`RepoConstants.defaultScratchInstructions`).
    public var scratchInstructions: String?
    /// Global, user-customizable override for the scratch-space rename-nudge
    /// system-prompt layer. `nil` means "use the built-in default"
    /// (`RepoConstants.defaultScratchRenamePrompt`).
    public var scratchRenamePrompt: String?
    /// Global model-profile override applied to scratch (repo-less) terminal
    /// spawns. `nil` means "fall back to the global default profile"
    /// (`defaultProfileID`).
    public var scratchProfileOverrideID: UUID?
    /// Master switch for the daemon-side auto-hibernate idle timer. Default
    /// OFF. When true, idle Claude sessions are auto-hibernated to reclaim
    /// memory (their prompt cache has already expired, so resume is cheap),
    /// and the composer-draft feature is on for as long as it stays true (see
    /// `composerDraftEnabled`). When false, the idle sweep parks nothing.
    public var autoHibernateEnabled: Bool
    /// Minutes a Claude session must sit idle-at-rest before the auto-hibernate
    /// timer terminates its process. Clamped to a sane floor by the daemon.
    public var hibernateIdleMinutes: Int
    /// Global gate for transient-API-error auto-resume (spec 2026-07-08).
    /// Sibling of `autoResumeOnLimitReset` but governs `ScheduledResume` rows
    /// classified as `ScheduledResume.apiErrorLimitType` rather than a hard
    /// usage-limit hit. Default OFF.
    public var autoResumeOnApiError: Bool
    /// Whether the setup-hook tab closes itself after a clean run. When true
    /// AND a setup hook resolves, the hook's exit code is written to a marker
    /// file; exit 0 closes the tab (kills the pane, deletes the terminal/tab
    /// rows), nonzero leaves the tab open with an interactive shell for
    /// debugging.
    ///
    /// **Resolved, not stored**: this property is
    /// `auto_close_setup_enabled ?? Config.autoCloseSetupDefault`, so it is on
    /// for everyone who has not turned it off. The column's frozen migration
    /// gives it a SQL default of 0, which every row took; the
    /// `20261104175902_auto_close_setup_default_on` migration resets the
    /// column to NULL once, so NULL means "never chose" and an explicit `0`
    /// or `1` written after it is honored.
    public var autoCloseSetupEnabled: Bool
    /// Pre-accept Claude Code's folder-trust dialog for the worktrees TBD
    /// created in a registered repo, and for that repo's own checkout.
    /// Default ON.
    ///
    /// The dialog asks "is this a project you created or one you trust?" — and
    /// for a worktree TBD created from a repo the operator registered, TBD
    /// already holds every fact the question is about, so the answer is yes by
    /// construction. The repo's `.main` checkout is covered by the second half
    /// of the question: TBD did not create it, but registering it with
    /// `tbd repo add` was itself a deliberate trust gesture. Seeding writes that
    /// answer through Claude's own config persistence and the dialog never
    /// renders. That matters because the dialog blocks BEFORE SessionStart: no
    /// hook fires while it is up, so a stalled-on-trust session is invisible to
    /// TBD and prevention is the only available fix.
    ///
    /// Worktrees flagged `Worktree.foreignHead` — contents fetched from a PR
    /// head that a third-party fork may have authored — are never seeded, on or
    /// off: TBD vouches for the directory it created, not for what was fetched
    /// into it.
    ///
    /// Turning this OFF only stops future seeding of non-scratch worktrees —
    /// including worktrees that already exist but were never seeded — and never
    /// un-trusts a path. Scratch spaces are seeded unconditionally and are not
    /// governed by this flag.
    public var autoTrustWorktrees: Bool
    /// Master switch for the daemon-owned orphan GC sweep. Default ON.
    public var gcEnabled: Bool
    /// Minimum age (seconds) an orphaned worktree/scratchpad must reach
    /// before the sweep reaps it, so a directory mid-teardown isn't raced.
    public var gcGraceSeconds: Int
    /// Days a reap snapshot (`refs/tbd/snapshots/...`) is retained before
    /// being pruned.
    public var gcSnapshotRetentionDays: Int
    /// Master switch for remote agent backends (spec 2026-07-24). Default OFF:
    /// the daemon polls provider executables in the background and can stop
    /// remote sessions, so it is opt-in until it soaks.
    public var remoteBackendsEnabled: Bool
    /// Soak flag for delivery acknowledgement — the machinery that establishes
    /// whether a dispatched payload actually landed (fleet-supervision design
    /// §12). Default OFF: the re-check acts on no user gesture and its single
    /// retry types into a live session, so the whole path is opt-in.
    ///
    /// What it gates: arming the re-check, the evidence-bounded retry, and the
    /// startup replay. While it is off, `terminal.send --verify` is *refused*
    /// with the flag named and nothing is typed — a caller that asked for
    /// evidence must never be answered with a silence that reads like
    /// confirmation.
    ///
    /// What it deliberately does NOT gate: the dispatch envelope. Attribution
    /// belongs on every text dispatch to an agent, verified or not, and a prefix
    /// that comes and goes with a config column is worse than one that is always
    /// there. (Whether a target receives the envelope at all is a property of
    /// the target, not of this flag: shells do not.)
    public var deliveryVerificationEnabled: Bool
    /// Soak flag for the queued prompt taken at worktree creation
    /// (`docs/specs/2026-08-10-queued-prompt-on-create-design.md`). What it
    /// gates is the daemon typing into a session — with it off the app does not
    /// open the modal, `worktree.setPendingPrompt` is refused, and the spawn
    /// path ignores the column.
    ///
    /// **Resolved, not stored.** The backing column carries no SQL default and
    /// is genuinely NULL until somebody touches the toggle, so this property is
    /// `queued_prompt_enabled ?? Config.queuedPromptDefault`. NULL means "never
    /// chose" and follows the shipped default wherever it goes; `0`/`1` is an
    /// explicit gesture and is honored forever.
    public var queuedPromptEnabled: Bool
    /// Gate for the orphan-GC phase that reclaims per-profile config
    /// directories under `~/tbd/profiles/`
    /// (`docs/specs/2026-08-15-profile-dir-gc-design.md`). Read on top of
    /// `gcEnabled`: both must be on for the phase to run. It ships OFF because
    /// those directories hold per-profile credentials and user content with no
    /// other copy, so a brand-new orphan classifier over them soaks behind its
    /// own switch rather than riding the default-ON master switch.
    ///
    /// **Resolved, not stored**, like `queuedPromptEnabled`: the backing column
    /// carries no SQL default and stays NULL until somebody touches the
    /// toggle, so this property is
    /// `gc_profile_dirs_enabled ?? Config.gcProfileDirsEnabledDefault`. NULL
    /// means "never chose" and follows the shipped default wherever it goes;
    /// `0`/`1` is an explicit gesture and is honored forever.
    public var gcProfileDirsEnabled: Bool
    /// The Claude cloud sessions gate
    /// (`docs/specs/2026-08-15-cloud-sessions-slice-1-design.md` §7). A second
    /// gate INSIDE `remoteBackendsEnabled`, never a bypass: cloud is reached
    /// through the `remote.*` verbs, so it requires both.
    ///
    /// **Resolved, not stored**, like `queuedPromptEnabled`: the backing column
    /// carries no SQL default and stays NULL until somebody touches the toggle,
    /// so this property is
    /// `claude_cloud_enabled ?? Config.claudeCloudEnabledDefault`.
    public var claudeCloudEnabled: Bool
    /// Gate for the orphan-GC phase that reclaims processes which outlived the
    /// worktree they were rooted in
    /// (`docs/specs/2026-08-18-orphan-process-gc-design.md`). Read on top of
    /// `gcEnabled`: both must be on for the phase to run. It ships OFF because
    /// this is the one GC phase that signals processes rather than moving
    /// bytes, and a process it misjudges cannot be restored.
    ///
    /// **Resolved, not stored**, like `gcProfileDirsEnabled`: the backing
    /// column carries no SQL default and stays NULL until somebody touches the
    /// toggle, so this property is
    /// `gc_orphan_processes_enabled ?? Config.gcOrphanProcessesEnabledDefault`.
    /// NULL means "never chose" and follows the shipped default wherever it
    /// goes; `0`/`1` is an explicit gesture and is honored forever.
    public var gcOrphanProcessesEnabled: Bool
    /// Gate for the orphan-GC phase that reclaims hang-stack diagnostic files
    /// under `~/Library/Logs/TBD/hang-stacks/`
    /// (`docs/specs/2026-08-29-hang-stack-reclaimer-design.md`). Read on top of
    /// `gcEnabled`: both must be on for the phase to run. It ships OFF because
    /// it deletes persisted state from a background sweep, which is the house
    /// default-off rule; the app mirrors the same resolved value into
    /// `HangStackWriter`'s write-side cap, so one flag governs both halves.
    ///
    /// **Resolved, not stored**, like `gcOrphanProcessesEnabled`: the backing
    /// column carries no SQL default and stays NULL until somebody touches the
    /// toggle, so this property is
    /// `gc_hang_stacks_enabled ?? Config.gcHangStacksEnabledDefault`. NULL
    /// means "never chose" and follows the shipped default wherever it goes;
    /// `0`/`1` is an explicit gesture and is honored forever.
    public var gcHangStacksEnabled: Bool
    /// The single opt-in for `remote.delete` — destroying a provider-hosted
    /// agent session outright
    /// (`docs/specs/2026-09-02-remote-session-delete-and-transcript-exchange-design.md`,
    /// "Daemon"). It ships OFF because delete is irreversible on the far side:
    /// a successful delete ends the session's compute and removes it from the
    /// provider's inventory permanently, and no reconciler on this machine can
    /// put back what another machine destroyed.
    ///
    /// It gates the destructive verb **only**. `retain`, `import` and `recall`
    /// add records rather than removing them, so the provider's declared
    /// capabilities are their whole gate and this flag says nothing about them.
    ///
    /// **Resolved, not stored**, like `gcOrphanProcessesEnabled`: the backing
    /// column carries no SQL default and stays NULL until somebody touches the
    /// toggle, so this property is
    /// `remote_delete_enabled ?? Config.remoteDeleteEnabledDefault`. NULL means
    /// "never chose" and follows the shipped default wherever it goes; `0`/`1`
    /// is an explicit gesture and is honored forever.
    public var remoteDeleteEnabled: Bool
    /// Gate for the orphan-GC leg that reclaims retained transcripts nobody
    /// references — the JSONL files under `~/tbd/transcripts/` that no
    /// `retained_transcript` row points at, and the rows whose provider-stated
    /// expiry has passed
    /// (`docs/specs/2026-09-02-remote-session-delete-and-transcript-exchange-design.md`,
    /// "Reclamation"). Read on top of `gcEnabled`: both must be on for the leg
    /// to run. It ships OFF because it is a brand-new background sweep that
    /// unlinks files and deletes rows, and because the exchange whose residue
    /// it reclaims is itself only reachable on a provider that declares
    /// `retain`, `import` or `recall` — so a machine with no such provider has
    /// nothing here for this leg to be right or wrong about.
    ///
    /// **Resolved, not stored**, like `gcProfileDirsEnabled`: the backing
    /// column carries no SQL default and stays NULL until somebody touches the
    /// toggle, so this property is
    /// `gc_retained_transcripts_enabled ?? Config.gcRetainedTranscriptsEnabledDefault`.
    /// NULL means "never chose" and follows the shipped default wherever it
    /// goes; `0`/`1` is an explicit gesture and is honored forever.
    public var gcRetainedTranscriptsEnabled: Bool
    /// Whether the daemon watches for a newer `main`, and whether it may
    /// install one
    /// (`docs/specs/2026-09-04-automatic-version-updates-design.md` §6).
    ///
    /// The one policy about updating that lives in the daemon rather than in
    /// `scripts/update.sh`, because the timer that runs the check has to live
    /// in a long-lived process. It ships `.off`: `check` makes a periodic
    /// network call, and `auto` spawns a process that rebuilds and replaces the
    /// whole installation.
    ///
    /// **Resolved, not stored**, like `gcRetainedTranscriptsEnabled`: the
    /// backing column carries no SQL default and stays NULL until somebody
    /// chooses, so this property is
    /// `update_mode ?? Config.updateModeDefault`. NULL means "never chose" and
    /// follows the shipped default wherever it goes; a stored name is an
    /// explicit gesture and is honored forever.
    public var updateMode: UpdateMode
    /// Whether Claude sessions spawn with the session mod's
    /// `transcript-stream` feature, and the transcript shows the provisional
    /// rows it writes until the JSONL rows with the same `uuid`s land.
    ///
    /// It ships ON, and it depends on no other flag.
    ///
    /// **Resolved, not stored**, like `gcHangStacksEnabled`: the backing column
    /// carries no SQL default and stays NULL until somebody touches the
    /// toggle, so this property is
    /// `transcript_streaming_enabled ?? Config.transcriptStreamingDefault`.
    public var transcriptStreamingEnabled: Bool
    /// Gate for profile balancing across multiple Claude accounts (design
    /// 2026-09-05 §6). When enabled, new sessions land on the eligible profile
    /// with the most room, adjusted for live session count.
    ///
    /// **Resolved, not stored**, like `gcRetainedTranscriptsEnabled`: the
    /// backing column carries no SQL default and stays NULL until somebody
    /// touches the toggle, so this property is
    /// `profile_balancing_enabled ?? Config.profileBalancingEnabledDefault`.
    /// NULL means "never chose" and follows the shipped default wherever it
    /// goes; `0`/`1` is an explicit gesture and is honored forever.
    public var profileBalancingEnabled: Bool
    /// Schedule-based PR polling. Read once at daemon start. Resolved as
    /// `pr_poll_schedule_enabled ?? Config.prPollScheduleDefault`.
    public var prPollScheduleEnabled: Bool
    /// Answering question and permission prompts from the transcript. Resolved
    /// as `transcript_prompt_answer_enabled ?? Config.transcriptPromptAnswerDefault`.
    /// Assigned after construction by the daemon, so it is a stored property
    /// with a default rather than a required initializer argument.
    public var transcriptPromptAnswerEnabled: Bool = Config.transcriptPromptAnswerDefault
    /// Composer draft save-and-restore through the session mod: the effective
    /// value, which every reader acts on. On when
    /// `composer_draft_enabled ?? Config.composerDraftDefault` is, and also
    /// whenever automatic parking is on (`composerDraftRequiredByAutoPark`),
    /// because the mod is the only guard a park has for an unsent draft.
    /// Resolved by the daemon where it builds `Config`; the stored column is
    /// never written on automatic parking's behalf, so an explicit off holds
    /// again once automatic parking is off. Assigned after construction, like
    /// `transcriptPromptAnswerEnabled`.
    /// Design: docs/specs/2026-10-24-mod-only-park-guard-design.md.
    public var composerDraftEnabled: Bool = Config.composerDraftDefault
    /// Whether automatic parking is on, and so holds `composerDraftEnabled` on
    /// whatever the stored flag says: the idle sweep (`autoHibernateEnabled`),
    /// the global park-on-merge default (`autoHibernateOnMergeDefault`), or a
    /// worktree that is not archived whose park-on-merge override is true.
    /// Settings shows the composer-draft toggle on and greyed while it holds.
    public var composerDraftRequiredByAutoPark: Bool = false
    /// The agent background priority command (`agent_background_enabled`). Resolved as
    /// `agent_background_enabled ?? Config.agentBackgroundDefault`. Assigned after construction by
    /// the daemon, like `composerDraftEnabled`.
    public var agentBackgroundEnabled: Bool = Config.agentBackgroundDefault
    /// The start admission gate (`start_admission_enabled`). Resolved as
    /// `start_admission_enabled ?? Config.startAdmissionDefault`. Assigned after construction by
    /// the daemon, like `composerDraftEnabled`.
    public var startAdmissionEnabled: Bool = Config.startAdmissionDefault
    /// The holder viewer-claim reconcile (`holder_claim_reconcile_enabled`):
    /// whether `holder.reconcileClaims` takes back the claims an app no longer
    /// holds, or only reports them. Resolved as
    /// `holder_claim_reconcile_enabled ?? Config.holderClaimReconcileEnabledDefault`.
    /// Assigned after construction by the daemon, like `composerDraftEnabled`.
    /// Design: docs/specs/2026-10-25-holder-claim-reconcile-design.md.
    public var holderClaimReconcileEnabled: Bool = Config.holderClaimReconcileEnabledDefault
    /// Session usage recorded through the session mod: each Claude session's
    /// context window, rate limits and cost, written to its session folder.
    /// Resolved as `session_mod_usage_enabled ?? Config.sessionModUsageDefault`.
    /// Assigned after construction by the daemon, like `composerDraftEnabled`.
    public var sessionModUsageEnabled: Bool = Config.sessionModUsageDefault
    /// Clone-backed worktree checkout: populate a fresh worktree by APFS-cloning
    /// a per-repo template checkout instead of writing every tracked file.
    /// Resolved as `clone_checkout_enabled ?? Config.cloneCheckoutDefault`.
    /// Read on every create, so a change takes effect at the next one.
    public var cloneCheckoutEnabled: Bool = Config.cloneCheckoutDefault
    /// Restart the Claude sessions a daemon startup found dead, a few at a
    /// time. Resolved as `session_restore_enabled ?? Config.sessionRestoreDefault`,
    /// and never stored. Read before each batch of the restore pass, so turning
    /// it off stops a running pass.
    /// Assigned after construction by the daemon, like `composerDraftEnabled`.
    public var sessionRestoreEnabled: Bool = Config.sessionRestoreDefault
    /// Whether every Claude command TBD builds carries `--chrome`, so a session
    /// starts with Claude in Chrome on whichever profile it runs under. Off adds
    /// nothing, never `--no-chrome`: each profile's own "Enabled by default"
    /// setting then decides. Resolved as
    /// `claude_chrome_enabled ?? Config.claudeChromeEnabledDefault`, and read
    /// by every spawn path when it builds the command, so a change applies at
    /// the next start or resume.
    /// Assigned after construction by the daemon, like `sessionRestoreEnabled`.
    public var claudeChromeEnabled: Bool = Config.claudeChromeEnabledDefault
    /// Phone control: the daemon's bridge to a paired phone through a relay.
    /// Resolved as `phone_control_enabled ?? Config.phoneControlEnabledDefault`.
    public var phoneControlEnabled: Bool = Config.phoneControlEnabledDefault
    /// Whether TBD launches Claude with `--dangerously-skip-permissions`: on,
    /// both Claude branches of the spawn command carry the flag; off, TBD
    /// omits it and Claude Code asks for permission as it does when run by
    /// hand. Resolved as
    /// `claude_skip_permissions_enabled ?? Config.claudeSkipPermissionsEnabledDefault`.
    /// Every Claude spawn path reads it when it builds the command, so a change
    /// applies at a session's next start or resume. Assigned after construction
    /// by the daemon, like `composerDraftEnabled`.
    /// Design: docs/specs/2026-12-09-claude-skip-permissions-toggle-design.md.
    public var claudeSkipPermissionsEnabled: Bool = Config.claudeSkipPermissionsEnabledDefault
    /// Whether a Claude session resumed under another account continues
    /// without Claude Code's "This session belongs to another account" dialog:
    /// on, every Claude session TBD starts gets
    /// `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1`, whether the user or TBD picked
    /// the account; off, TBD adds nothing and Claude Code asks. Resolved as
    /// `claude_cross_account_resume_enabled ?? Config.claudeCrossAccountResumeEnabledDefault`.
    /// Every Claude spawn path reads it when it builds the session's
    /// environment, so a change applies at a session's next start or resume.
    /// Assigned after construction by the daemon, like `composerDraftEnabled`.
    /// Design: docs/specs/2026-12-22-claude-account-switch-dialog-design.md.
    public var claudeCrossAccountResumeEnabled: Bool = Config.claudeCrossAccountResumeEnabledDefault
    /// Launch the daemon through the TBD Server helper app, outside any GUI
    /// app's launchd coalition. Resolved as
    /// `daemon_launch_helper_enabled ?? Config.daemonLaunchHelperDefault`.
    /// Read only at a daemon launch, by `TBDDaemon --launch-mode`, so a change
    /// takes effect at the next launch and never moves a running daemon.
    public var daemonLaunchHelperEnabled: Bool = Config.daemonLaunchHelperDefault
    /// Normalized relay base URL; nil means phone control is not set up.
    public var phoneRelayURL: String?
    /// Loader URL override; nil means `Config.phoneLoaderURLDefault`.
    public var phoneLoaderURL: String?
    /// The loader URL in effect: the override, else the default.
    public var resolvedPhoneLoaderURL: String { Config.resolvePhoneLoaderURL(override: phoneLoaderURL) }
    /// Balancing's usage ceiling, in percent, as stored: nil when never set.
    /// Act on `profileBalancingPolicy`, which resolves it.
    public var profileBalancingUsageCeilingPercent: Int?
    /// Balancing's maximum reading age, in seconds, as stored: nil when never
    /// set. Act on `profileBalancingPolicy`, which resolves it.
    public var profileBalancingMaxReadingAgeSeconds: Int?
    /// Live remote transcript sync: tail-first loading, earlier-history
    /// loading and hint-driven background sync. Read fresh at every decision.
    ///
    /// **Resolved, not stored**: the backing column carries no SQL default and
    /// stays NULL until somebody touches the toggle, so this property is
    /// `remote_transcript_live_sync_enabled ?? Config.remoteTranscriptLiveSyncEnabledDefault`.
    /// Declared with a default value rather than threaded through the
    /// memberwise initializer, which sits at the type-checker's budget.
    public var remoteTranscriptLiveSyncEnabled: Bool = Config.remoteTranscriptLiveSyncEnabledDefault
    /// Machine-wide remote create-param defaults, keyed by the **provider's
    /// own** `create_params` field names — the fall-through level beneath
    /// `Repo.remoteCreateDefaults`. TBD stores and replays these values
    /// without interpreting them; see `Repo.remoteCreateDefaults` for why the
    /// map is keyed generically rather than given a column per concept.
    public var remoteCreateDefaults: [String: String]
    /// This installation's holder owner token, or nil if none has been minted.
    ///
    /// **Identity, not a preference**, which is why it is the one field here
    /// with no shipped default: nil genuinely means "not yet minted", and any
    /// literal the code could fall back to would be shared by every checkout on
    /// the machine — making each of them claim all the others' holder sessions.
    /// It is minted by `ConfigStore.ensureHolderOwnerToken(minting:)`, whose
    /// conditional UPDATE is what keeps two daemons starting at once from
    /// minting two.
    public var holderOwnerToken: String?

    /// Default idle-timeout for auto-hibernation, in minutes.
    public static let defaultHibernateIdleMinutes = 30
    /// Floor for `hibernateIdleMinutes` — a zero/negative value would make the
    /// idle sweep hibernate everything on its next tick.
    public static let minHibernateIdleMinutes = 1
    /// Ceiling for `hibernateIdleMinutes` — 99 days. Enforced at every layer:
    /// the Settings amount+unit control clamps input to it, `ConfigStore`
    /// clamps on both write and read, and `HibernationCoordinator.sweep()`
    /// floors the value it reads for the idle timer.
    public static let maxHibernateIdleMinutes = 99 * 24 * 60
    /// Default grace period before the orphan-GC sweep reaps a directory.
    public static let defaultGCGraceSeconds = 3600
    /// Default retention window for reap snapshots.
    public static let defaultGCSnapshotRetentionDays = 30
    /// The shipped default for `queuedPromptEnabled`, and the single place it
    /// lives. Every row that never touched the toggle is NULL, so graduating
    /// the feature is a change to this constant — no forcing `UPDATE`
    /// migration, and an explicit opt-out is left alone.
    public static let queuedPromptDefault = false
    /// The shipped default for `gcProfileDirsEnabled`, and the single place it
    /// lives. The profile-dir collector ships off; graduating it is a change to
    /// this constant — no forcing `UPDATE` migration, and an explicit opt-out
    /// is left alone.
    public static let gcProfileDirsEnabledDefault = false
    /// The shipped default for `claudeCloudEnabled`, and the single place it
    /// lives. Cloud ships off; graduating it is a change to this constant — no
    /// forcing `UPDATE` migration, and an explicit opt-out is left alone.
    public static let claudeCloudEnabledDefault = false
    /// The shipped default for `gcOrphanProcessesEnabled`, and the single place
    /// it lives. The orphaned-process collector ships off; graduating it is a
    /// change to this constant — no forcing `UPDATE` migration, and an explicit
    /// opt-out is left alone.
    public static let gcOrphanProcessesEnabledDefault = false
    /// The shipped default for `gcHangStacksEnabled`, and the single place it
    /// lives. The hang-stack reclaimer ships off; graduating it is a change to
    /// this constant — no forcing `UPDATE` migration, and an explicit opt-out
    /// is left alone.
    public static let gcHangStacksEnabledDefault = false
    /// The shipped default for `remoteDeleteEnabled`, and the single place it
    /// lives. Delete ships off; graduation — after a soak in which no delete
    /// destroyed a session its user had not confirmed, and every delete that
    /// asked for a receipt got one — is a change to this constant, with no
    /// forcing `UPDATE` migration and every explicit opt-out left alone.
    public static let remoteDeleteEnabledDefault = false
    /// The shipped default for `gcRetainedTranscriptsEnabled`, and the single
    /// place it lives. The retained-transcript leg ships off; graduation —
    /// after a soak in which it never unlinked a transcript a row still
    /// referenced, and never dropped a row whose provider had made no expiry
    /// claim — is a change to this constant, with no forcing `UPDATE` migration
    /// and every explicit opt-out left alone.
    public static let gcRetainedTranscriptsEnabledDefault = false
    /// The shipped default for `updateMode`, and the single place it lives.
    /// Updating ships off; graduation to `check` — after a soak in which the
    /// notice was accurate and the hourly `ls-remote` cost nothing anyone
    /// noticed — is a change to this constant, with no forcing `UPDATE`
    /// migration: the column carries no SQL default, so every row that never
    /// chose is NULL and follows this constant, and every stored mode is an
    /// explicit choice that a default change leaves alone.
    public static let updateModeDefault: UpdateMode = .off
    /// The shipped default for `transcriptStreamingEnabled`, and the single
    /// place it lives. Streaming ships on. The column carries no SQL default,
    /// so this reaches only rows that never chose, and an explicit opt-out is
    /// left alone.
    public static let transcriptStreamingDefault = true
    /// The shipped default for `profileBalancingEnabled`, and the single place
    /// it lives. Profile balancing ships off; graduation — after a soak in which
    /// the picker's choices match what the person would have chosen — is a
    /// change to this constant, with no forcing `UPDATE` migration and every
    /// explicit opt-out left alone.
    public static let profileBalancingEnabledDefault = false
    /// The shipped default for `prPollScheduleEnabled`, and the single place it
    /// lives. Ships off; graduation is a change to this constant.
    public static let prPollScheduleDefault = false
    /// The shipped default for `transcriptPromptAnswerEnabled`, and the single
    /// place it lives. Ships on; the column carries no SQL default, so this
    /// reaches only rows that never chose, and an explicit opt-out is left
    /// alone.
    public static let transcriptPromptAnswerDefault = true
    /// The shipped default for `composerDraftEnabled`, and the single place it
    /// lives. Ships on; the column carries no SQL default, so this reaches
    /// only rows that never chose, and an explicit opt-out is left alone.
    public static let composerDraftDefault = true
    /// The shipped default for `autoCloseSetupEnabled`, and the single place
    /// it lives. Ships on. It reaches only a NULL column, which every row is
    /// until somebody touches the toggle after the
    /// `20261104175902_auto_close_setup_default_on` reset, so an explicit
    /// opt-out is left alone.
    public static let autoCloseSetupDefault = true
    /// The shipped default for `agentBackgroundEnabled`, and the single place it
    /// lives. Ships off; graduation is a change to this constant, with no
    /// forcing `UPDATE` migration and every explicit opt-out left alone.
    public static let agentBackgroundDefault = false
    /// The shipped default for `startAdmissionEnabled`, and the single place it
    /// lives. Ships off; graduation is a change to this constant, with no
    /// forcing `UPDATE` migration and every explicit opt-out left alone.
    public static let startAdmissionDefault = false
    /// The shipped default for `holderClaimReconcileEnabled`, and the single
    /// place it lives. Ships off; graduation is a change to this constant, with
    /// no forcing `UPDATE` migration and every explicit opt-out left alone.
    public static let holderClaimReconcileEnabledDefault = false
    /// The shipped default for `sessionModUsageEnabled`, and the single place
    /// it lives. Ships off; graduation is a change to this constant, with no
    /// forcing `UPDATE` migration and every explicit opt-out left alone.
    public static let sessionModUsageDefault = false
    /// The shipped default for `remoteTranscriptLiveSyncEnabled`, and the
    /// single place it lives. Ships off; graduation is a change to this
    /// constant, with no forcing `UPDATE` migration and every explicit opt-out
    /// left alone.
    public static let remoteTranscriptLiveSyncEnabledDefault = false
    /// The shipped default for `cloneCheckoutEnabled`, and the single place it
    /// lives. Ships off; graduation is a change to this constant.
    public static let cloneCheckoutDefault = false
    /// The shipped default for `sessionRestoreEnabled`, and the single place it
    /// lives. Ships off; the backing column has no SQL default, so graduation
    /// is a change to this constant, reaching everyone who never chose and
    /// keeping every explicit choice.
    public static let sessionRestoreDefault = false
    /// The shipped default for `claudeChromeEnabled`, and the single place it
    /// lives. Ships on: an operator preference, not a soak flag. The backing
    /// column has no SQL default, so a change here reaches everyone who never
    /// chose and keeps every explicit choice.
    public static let claudeChromeEnabledDefault = true
    /// The shipped default for `phoneControlEnabled`, and the single place it
    /// lives. Ships off; the backing column has no SQL default, so graduation
    /// is a change to this constant.
    public static let phoneControlEnabledDefault = false
    /// The shipped default for `claudeSkipPermissionsEnabled`, and the single
    /// place it lives. On, the launch every install has always had; the
    /// backing column has no SQL default, so changing this constant reaches
    /// everyone who never chose and keeps every explicit choice.
    public static let claudeSkipPermissionsEnabledDefault = true
    /// The shipped default for `claudeCrossAccountResumeEnabled`, and the
    /// single place it lives. Ships on: an operator preference, not a soak
    /// flag. The backing column has no SQL default, so a change here reaches
    /// everyone who never chose and keeps every explicit choice.
    public static let claudeCrossAccountResumeEnabledDefault = true
    /// The shipped default for `daemonLaunchHelperEnabled`, and the single
    /// place it lives. Ships off; the backing column has no SQL default, so
    /// graduation is a change to this constant, reaching everyone who never
    /// chose and keeping every explicit choice.
    public static let daemonLaunchHelperDefault = false
    /// The loader's public URL: the Pages site of the `tbd-phone` org (spec
    /// section 11). It keeps the trailing slash, as the loader URL field's
    /// placeholder and the pairing link tests do; `PhoneURLValidation.loader`
    /// keeps a URL's path as given, so the pairing link is this text plus
    /// `#p=...`.
    public static let phoneLoaderURLDefault = "https://tbd-phone.github.io/"

    /// The loader URL in effect for a stored `override`: the override, else
    /// `phoneLoaderURLDefault`. The daemon pairs with it, and the CLI prints it.
    public static func resolvePhoneLoaderURL(override: String?) -> String {
        override ?? phoneLoaderURLDefault
    }

    public init(defaultProfileID: UUID? = nil,
                primaryAgentPreference: PrimaryAgentPreference = .defaultValue,
                envSettingOverrides: [String: ClaudeEnvValue] = [:],
                envOverrides: [String: String] = [:],
                autoArchiveOnMergeDefault: Bool = false,
                autoHibernateOnMergeDefault: Bool = false,
                autoResumeOnLimitReset: Bool = false,
                scratchInstructions: String? = nil,
                scratchRenamePrompt: String? = nil,
                scratchProfileOverrideID: UUID? = nil,
                autoHibernateEnabled: Bool = false,
                hibernateIdleMinutes: Int = Config.defaultHibernateIdleMinutes,
                autoResumeOnApiError: Bool = false,
                autoCloseSetupEnabled: Bool = Config.autoCloseSetupDefault,
                autoTrustWorktrees: Bool = true,
                gcEnabled: Bool = true,
                gcGraceSeconds: Int = Config.defaultGCGraceSeconds,
                gcSnapshotRetentionDays: Int = Config.defaultGCSnapshotRetentionDays,
                remoteBackendsEnabled: Bool = false,
                deliveryVerificationEnabled: Bool = false,
                queuedPromptEnabled: Bool = Config.queuedPromptDefault,
                gcProfileDirsEnabled: Bool = Config.gcProfileDirsEnabledDefault,
                claudeCloudEnabled: Bool = Config.claudeCloudEnabledDefault,
                gcOrphanProcessesEnabled: Bool = Config.gcOrphanProcessesEnabledDefault,
                gcHangStacksEnabled: Bool = Config.gcHangStacksEnabledDefault,
                remoteDeleteEnabled: Bool = Config.remoteDeleteEnabledDefault,
                gcRetainedTranscriptsEnabled: Bool =
                    Config.gcRetainedTranscriptsEnabledDefault,
                updateMode: UpdateMode = Config.updateModeDefault,
                transcriptStreamingEnabled: Bool = Config.transcriptStreamingDefault,
                profileBalancingEnabled: Bool = Config.profileBalancingEnabledDefault,
                prPollScheduleEnabled: Bool = Config.prPollScheduleDefault,
                remoteCreateDefaults: [String: String] = [:],
                holderOwnerToken: String? = nil,
                sessionRestoreEnabled: Bool = Config.sessionRestoreDefault,
                claudeChromeEnabled: Bool = Config.claudeChromeEnabledDefault,
                claudeSkipPermissionsEnabled: Bool = Config.claudeSkipPermissionsEnabledDefault,
                claudeCrossAccountResumeEnabled: Bool =
                    Config.claudeCrossAccountResumeEnabledDefault) {
        self.defaultProfileID = defaultProfileID
        self.primaryAgentPreference = primaryAgentPreference
        self.envSettingOverrides = envSettingOverrides
        self.envOverrides = envOverrides
        self.autoArchiveOnMergeDefault = autoArchiveOnMergeDefault
        self.autoHibernateOnMergeDefault = autoHibernateOnMergeDefault
        self.autoResumeOnLimitReset = autoResumeOnLimitReset
        self.scratchInstructions = scratchInstructions
        self.scratchRenamePrompt = scratchRenamePrompt
        self.scratchProfileOverrideID = scratchProfileOverrideID
        self.autoHibernateEnabled = autoHibernateEnabled
        self.hibernateIdleMinutes = hibernateIdleMinutes
        self.autoResumeOnApiError = autoResumeOnApiError
        self.autoCloseSetupEnabled = autoCloseSetupEnabled
        self.autoTrustWorktrees = autoTrustWorktrees
        self.gcEnabled = gcEnabled
        self.gcGraceSeconds = gcGraceSeconds
        self.gcSnapshotRetentionDays = gcSnapshotRetentionDays
        self.remoteBackendsEnabled = remoteBackendsEnabled
        self.deliveryVerificationEnabled = deliveryVerificationEnabled
        self.queuedPromptEnabled = queuedPromptEnabled
        self.gcProfileDirsEnabled = gcProfileDirsEnabled
        self.claudeCloudEnabled = claudeCloudEnabled
        self.gcOrphanProcessesEnabled = gcOrphanProcessesEnabled
        self.gcHangStacksEnabled = gcHangStacksEnabled
        self.remoteDeleteEnabled = remoteDeleteEnabled
        self.gcRetainedTranscriptsEnabled = gcRetainedTranscriptsEnabled
        self.updateMode = updateMode
        self.transcriptStreamingEnabled = transcriptStreamingEnabled
        self.profileBalancingEnabled = profileBalancingEnabled
        self.prPollScheduleEnabled = prPollScheduleEnabled
        self.remoteCreateDefaults = remoteCreateDefaults
        self.holderOwnerToken = holderOwnerToken
        self.sessionRestoreEnabled = sessionRestoreEnabled
        self.claudeChromeEnabled = claudeChromeEnabled
        self.claudeSkipPermissionsEnabled = claudeSkipPermissionsEnabled
        self.claudeCrossAccountResumeEnabled = claudeCrossAccountResumeEnabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        defaultProfileID = try c.decodeIfPresent(UUID.self, forKey: .defaultProfileID)
        primaryAgentPreference = try c.decodeIfPresent(
            PrimaryAgentPreference.self,
            forKey: .primaryAgentPreference
        ) ?? .defaultValue
        envSettingOverrides = try c.decodeIfPresent(
            [String: ClaudeEnvValue].self, forKey: .envSettingOverrides) ?? [:]
        envOverrides = try c.decodeIfPresent(
            [String: String].self, forKey: .envOverrides) ?? [:]
        autoArchiveOnMergeDefault = try c.decodeIfPresent(
            Bool.self, forKey: .autoArchiveOnMergeDefault) ?? false
        autoHibernateOnMergeDefault = try c.decodeIfPresent(
            Bool.self, forKey: .autoHibernateOnMergeDefault) ?? false
        autoResumeOnLimitReset = try c.decodeIfPresent(
            Bool.self, forKey: .autoResumeOnLimitReset) ?? false
        scratchInstructions = try c.decodeIfPresent(String.self, forKey: .scratchInstructions) ?? nil
        scratchRenamePrompt = try c.decodeIfPresent(String.self, forKey: .scratchRenamePrompt) ?? nil
        scratchProfileOverrideID = try c.decodeIfPresent(UUID.self, forKey: .scratchProfileOverrideID)
        autoHibernateEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoHibernateEnabled) ?? false
        hibernateIdleMinutes = try c.decodeIfPresent(Int.self, forKey: .hibernateIdleMinutes)
            ?? Config.defaultHibernateIdleMinutes
        autoResumeOnApiError = try c.decodeIfPresent(
            Bool.self, forKey: .autoResumeOnApiError) ?? false
        // Absent means the sender knew nothing about the flag, the NULL
        // column's situation: follow the shipped default.
        autoCloseSetupEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .autoCloseSetupEnabled) ?? Config.autoCloseSetupDefault
        // Absent (older daemon / older persisted JSON) defaults to ON, matching
        // the column default — the trust answer is known by construction.
        autoTrustWorktrees = try c.decodeIfPresent(
            Bool.self, forKey: .autoTrustWorktrees) ?? true
        gcEnabled = try c.decodeIfPresent(Bool.self, forKey: .gcEnabled) ?? true
        gcGraceSeconds = try c.decodeIfPresent(Int.self, forKey: .gcGraceSeconds)
            ?? Config.defaultGCGraceSeconds
        gcSnapshotRetentionDays = try c.decodeIfPresent(Int.self, forKey: .gcSnapshotRetentionDays)
            ?? Config.defaultGCSnapshotRetentionDays
        remoteBackendsEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .remoteBackendsEnabled) ?? false
        // Absent (older daemon / older persisted JSON) defaults to OFF, matching
        // the v69 column default — the soak has to be opted into.
        deliveryVerificationEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .deliveryVerificationEnabled) ?? false
        // Absent (older daemon / older persisted JSON) means the sender knew
        // nothing about the flag, which is the same situation as a NULL column:
        // fall through to the shipped default rather than hardcoding `false`.
        queuedPromptEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .queuedPromptEnabled) ?? Config.queuedPromptDefault
        // Same tri-state as above: absent means the sender knew nothing about the
        // flag, which is the NULL column's situation — follow the shipped
        // default rather than hardcoding `false`.
        gcProfileDirsEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .gcProfileDirsEnabled) ?? Config.gcProfileDirsEnabledDefault
        claudeCloudEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .claudeCloudEnabled) ?? Config.claudeCloudEnabledDefault
        // Same tri-state again: absent means the sender knew nothing about the
        // flag, which is the NULL column's situation — follow the shipped
        // default rather than hardcoding `false`.
        gcOrphanProcessesEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .gcOrphanProcessesEnabled) ?? Config.gcOrphanProcessesEnabledDefault
        // Same tri-state again: absent means the sender knew nothing about the
        // flag, which is the NULL column's situation — follow the shipped
        // default rather than hardcoding `false`.
        gcHangStacksEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .gcHangStacksEnabled) ?? Config.gcHangStacksEnabledDefault
        // And the same shape for the remote-delete gate: absent means the sender
        // knew nothing about the flag, which is the NULL column's situation —
        // follow the shipped default, never a hardcoded `false`.
        remoteDeleteEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .remoteDeleteEnabled)
            ?? Config.remoteDeleteEnabledDefault
        // Same shape for the retained-transcript GC leg's gate: absent means
        // the sender knew nothing about the flag, which is the NULL column's
        // situation — follow the shipped default, never a hardcoded `false`.
        gcRetainedTranscriptsEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .gcRetainedTranscriptsEnabled)
            ?? Config.gcRetainedTranscriptsEnabledDefault
        // Same shape for the update mode, with one addition: an unrecognised
        // NAME from a newer daemon (a fourth mode) is as unusable as an absent
        // key, so it resolves to the shipped default instead of failing the
        // whole decode and losing every other field.
        updateMode = (try? c.decode(UpdateMode.self, forKey: .updateMode))
            ?? Config.updateModeDefault
        // And once more, for the provisional row's flag: absent means the
        // sender knew nothing about the flag, which is the NULL column's
        // situation — follow the shipped default, never a hardcoded `false`.
        transcriptStreamingEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .transcriptStreamingEnabled)
            ?? Config.transcriptStreamingDefault
        // Same tri-state for profile balancing: absent means the sender knew
        // nothing about the flag, which is the NULL column's situation — follow
        // the shipped default rather than hardcoding `false`.
        profileBalancingEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .profileBalancingEnabled) ?? Config.profileBalancingEnabledDefault
        prPollScheduleEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .prPollScheduleEnabled) ?? Config.prPollScheduleDefault
        transcriptPromptAnswerEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .transcriptPromptAnswerEnabled) ?? Config.transcriptPromptAnswerDefault
        composerDraftEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .composerDraftEnabled) ?? Config.composerDraftDefault
        // Absent means the sender knew nothing about automatic parking holding
        // the feature on, so nothing holds it.
        composerDraftRequiredByAutoPark = try c.decodeIfPresent(
            Bool.self, forKey: .composerDraftRequiredByAutoPark) ?? false
        agentBackgroundEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .agentBackgroundEnabled) ?? Config.agentBackgroundDefault
        startAdmissionEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .startAdmissionEnabled) ?? Config.startAdmissionDefault
        holderClaimReconcileEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .holderClaimReconcileEnabled)
            ?? Config.holderClaimReconcileEnabledDefault
        sessionModUsageEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .sessionModUsageEnabled) ?? Config.sessionModUsageDefault
        cloneCheckoutEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .cloneCheckoutEnabled) ?? Config.cloneCheckoutDefault
        sessionRestoreEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .sessionRestoreEnabled) ?? Config.sessionRestoreDefault
        // Absent means the sender knew nothing about the preference, the NULL
        // column's situation: follow the shipped default.
        claudeChromeEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .claudeChromeEnabled) ?? Config.claudeChromeEnabledDefault
        phoneControlEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .phoneControlEnabled) ?? Config.phoneControlEnabledDefault
        // Absent means the sender knew nothing about the setting, the NULL
        // column's situation — follow the shipped default.
        claudeSkipPermissionsEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .claudeSkipPermissionsEnabled)
            ?? Config.claudeSkipPermissionsEnabledDefault
        // Absent, like a NULL column, follows the shipped default.
        claudeCrossAccountResumeEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .claudeCrossAccountResumeEnabled)
            ?? Config.claudeCrossAccountResumeEnabledDefault
        daemonLaunchHelperEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .daemonLaunchHelperEnabled) ?? Config.daemonLaunchHelperDefault
        phoneRelayURL = try c.decodeIfPresent(String.self, forKey: .phoneRelayURL)
        phoneLoaderURL = try c.decodeIfPresent(String.self, forKey: .phoneLoaderURL)
        // Absent means never set, the NULL column's situation; the policy
        // resolves it.
        profileBalancingUsageCeilingPercent = try c.decodeIfPresent(
            Int.self, forKey: .profileBalancingUsageCeilingPercent)
        profileBalancingMaxReadingAgeSeconds = try c.decodeIfPresent(
            Int.self, forKey: .profileBalancingMaxReadingAgeSeconds)
        // Same tri-state: absent means the sender knew nothing about the flag,
        // the NULL column's situation — follow the shipped default.
        remoteTranscriptLiveSyncEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .remoteTranscriptLiveSyncEnabled)
            ?? Config.remoteTranscriptLiveSyncEnabledDefault
        // Absent means the sender knew nothing about global create defaults —
        // the same state as an empty map: no opinion at this level, so every
        // field falls through to its provider-declared `default`.
        remoteCreateDefaults = try c.decodeIfPresent(
            [String: String].self, forKey: .remoteCreateDefaults) ?? [:]
        // Absent means the sender knew nothing about the token — the same state
        // as an unminted column. Unlike every flag above there is no shipped
        // default to fall through to; see the property's note.
        holderOwnerToken = try c.decodeIfPresent(String.self, forKey: .holderOwnerToken)
    }
}

/// One paired phone, as the daemon stores it in `phone_device`. Created only
/// when the user clicks Allow; revoking deletes it.
public struct PhoneDevice: Codable, Sendable, Equatable, Identifiable {
    /// The same value as `PhonePeer.deviceID`.
    public var id: UUID
    public var name: String
    /// 32 raw X25519 bytes.
    public var publicKey: Data
    /// 43-char base64url relay room, permanent for this phone.
    public var roomID: String
    public var pairedAt: Date
    public var lastSeenAt: Date?

    public init(id: UUID, name: String, publicKey: Data, roomID: String,
                pairedAt: Date, lastSeenAt: Date? = nil) {
        self.id = id
        self.name = name
        self.publicKey = publicKey
        self.roomID = roomID
        self.pairedAt = pairedAt
        self.lastSeenAt = lastSeenAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Phone"
        publicKey = try c.decodeIfPresent(Data.self, forKey: .publicKey) ?? Data()
        roomID = try c.decodeIfPresent(String.self, forKey: .roomID) ?? ""
        pairedAt = try c.decodeIfPresent(Date.self, forKey: .pairedAt)
            ?? Date(timeIntervalSince1970: 0)
        lastSeenAt = try c.decodeIfPresent(Date.self, forKey: .lastSeenAt)
    }
}

public extension Config {
    /// The thresholds profile balancing applies, with unset or out-of-range
    /// stored values resolved to the shipped ones.
    var profileBalancingPolicy: ProfilePoolPolicy {
        ProfilePoolPolicy.resolved(
            usageCeilingPercent: profileBalancingUsageCeilingPercent,
            maxReadingAgeSeconds: profileBalancingMaxReadingAgeSeconds)
    }

    /// Which auto-resume gate governs a `scheduled_resumes` row: the
    /// transient-API-error gate for `ScheduledResume.apiErrorLimitType` rows,
    /// or the hard usage-limit gate for everything else (session/debug/weekly).
    func autoResumeEnabled(forLimitType limitType: String) -> Bool {
        limitType == ScheduledResume.apiErrorLimitType ? autoResumeOnApiError : autoResumeOnLimitReset
    }
}

public enum ScheduledResumeStatus: String, Codable, Sendable {
    case pending
    case sent
    case cancelled
    case failed
}

/// One scheduled "type `continue` at reset time" action. At most one
/// `pending` row exists per terminal — the row IS the double-send latch.
public struct ScheduledResume: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let terminalID: UUID
    public let worktreeID: UUID
    public let claudeSessionID: String?
    /// Absolute reset instant (structured epoch or parsed-once display text).
    public let resetsAt: Date
    /// Next actuation attempt: resetsAt + 60s slack + jitter(0-30s) at insert;
    /// pushed +2min per copy-mode retry. Persisted so reschedules survive
    /// daemon restarts.
    public var fireAt: Date
    public let limitType: String
    public let rawMessage: String
    public let createdAt: Date
    public var status: ScheduledResumeStatus
    public var attemptCount: Int

    public init(id: UUID = UUID(), terminalID: UUID, worktreeID: UUID,
                claudeSessionID: String? = nil, resetsAt: Date, fireAt: Date,
                limitType: String, rawMessage: String, createdAt: Date = Date(),
                status: ScheduledResumeStatus = .pending, attemptCount: Int = 0) {
        self.id = id
        self.terminalID = terminalID
        self.worktreeID = worktreeID
        self.claudeSessionID = claudeSessionID
        self.resetsAt = resetsAt
        self.fireAt = fireAt
        self.limitType = limitType
        self.rawMessage = rawMessage
        self.createdAt = createdAt
        self.status = status
        self.attemptCount = attemptCount
    }
}

extension ScheduledResume {
    /// `limitType` sentinel for rows scheduled from a transient API-error
    /// classification (as opposed to a hard usage-limit hit) — distinguishes
    /// the two in the scheduler/actuator's gating logic.
    public static let apiErrorLimitType = "api_error"
}

public struct Note: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public var worktreeID: UUID
    public var title: String
    public var content: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: UUID = UUID(), worktreeID: UUID, title: String,
                content: String = "", createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id
        self.worktreeID = worktreeID
        self.title = title
        self.content = content
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// A note's metadata, without its content.
///
/// `note.list` returns these rather than `Note` because the daemon is not in
/// the note-content path at all: content is file-backed at
/// `~/tbd/notes/<worktreeID>/<noteID>.md` and the APP reads and writes that
/// file directly, the same way it reads a closed terminal's captured
/// scrollback (`TerminalHistoryEntry`). `list` therefore performs zero
/// filesystem operations, however many rows it returns.
///
/// A distinct type rather than a `Note` with `content` left empty: an emptied
/// `Note` keeps every caller compiling while silently handing it `""`. This
/// makes the compiler point at each site that needs content and forces it to
/// say where the content comes from.
public struct NoteSummary: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public var worktreeID: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    /// Whether this note has content in the **legacy DB column**.
    ///
    /// Deliberately not named `hasContent`, and it does not mean that: a
    /// file-backed note whose legacy column is empty reports `false`, which is
    /// the ordinary case for every note written since content moved to files.
    /// It is free — the row is already in hand — and it exists because the
    /// column is still a live content route for the handful of rows the
    /// startup export never drained. A reader that wants "does this note have
    /// content" must take the union with the file on disk.
    public var hasLegacyContent: Bool

    public init(id: UUID = UUID(), worktreeID: UUID, title: String,
                createdAt: Date = Date(), updatedAt: Date = Date(),
                hasLegacyContent: Bool = false) {
        self.id = id
        self.worktreeID = worktreeID
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.hasLegacyContent = hasLegacyContent
    }

    /// Summarize a full `Note` the daemon just returned, so the app's polled
    /// cache holds one shape only.
    ///
    /// `Note.content` is the daemon's OVERLAID content — the file when one
    /// exists, else the column — so `hasLegacyContent` derived here is a
    /// superset of the column and can over-report. It never under-reports, and
    /// over-reporting costs at most one extra close-confirmation prompt, never
    /// a silent delete. Prefer mutating an existing summary where you have one.
    public init(from note: Note) {
        self.init(
            id: note.id,
            worktreeID: note.worktreeID,
            title: note.title,
            createdAt: note.createdAt,
            updatedAt: note.updatedAt,
            hasLegacyContent: !note.content.isEmpty
        )
    }
}

/// Metadata for a closed terminal whose scrollback was captured at close time.
/// The captured text is file-backed at
/// `~/tbd/terminal-history/<worktreeID>/<terminalID>.txt`
/// (`TBDConstants.terminalHistoryPath`); the app reads the file directly and
/// shows it read-only in Session History → Closed Terminals.
public struct TerminalHistoryEntry: Codable, Sendable, Identifiable, Equatable {
    /// The closed terminal's UUID (also names the content file).
    public let id: UUID
    public var worktreeID: UUID
    public var label: String?
    public var kind: TerminalKind?
    public var closedAt: Date
    public var claudeSessionID: String?
    /// Line count of the captured text (display metadata).
    public var lineCount: Int
    /// The dev server whose saved final output this entry is, while the entry
    /// still speaks for that server; nil for every other entry, and once a
    /// start or stop has detached it (docs/specs/2026-10-11-dev-servers-design.md,
    /// "Exited servers keep their last output").
    public var serverName: String?
    /// That server's exit status; nil when the transport could not observe it.
    public var exitCode: Int32?
    /// The closed terminal's `claudeSpawnExtras`, copied when it closed, so a
    /// reopen from Closed Terminals starts with the same values. Absent in
    /// JSON and rows written before the column, which read as nil.
    public var claudeSpawnExtras: ClaudeSpawnExtras?
    /// The tmux server the closed terminal's session may still be running in:
    /// set when TBD deleted a live tmux row without running tmux, so the
    /// session it carried kept running there. Every resume of
    /// `claudeSessionID` is refused while that server may still be running
    /// (docs/specs/2026-10-11-holder-transport-migration-design.md, "Resuming
    /// a session a tmux row carries"). Nil on every other entry, and on
    /// JSON and rows written before the column.
    public var liveOnTmuxServer: String?

    public init(id: UUID, worktreeID: UUID, label: String? = nil,
                kind: TerminalKind? = nil, closedAt: Date = Date(),
                claudeSessionID: String? = nil, lineCount: Int = 0,
                serverName: String? = nil, exitCode: Int32? = nil,
                claudeSpawnExtras: ClaudeSpawnExtras? = nil,
                liveOnTmuxServer: String? = nil) {
        self.id = id
        self.worktreeID = worktreeID
        self.label = label
        self.kind = kind
        self.closedAt = closedAt
        self.claudeSessionID = claudeSessionID
        self.lineCount = lineCount
        self.serverName = serverName
        self.exitCode = exitCode
        self.claudeSpawnExtras = claudeSpawnExtras
        self.liveOnTmuxServer = liveOnTmuxServer
    }
}

/// Kind of reaped directory a `ReapRecord` describes.
public enum ReapKind: String, Codable, Sendable {
    case agentWorktree
    case scratchpad
    /// A TBD worktree directory reclaimed after its archive failed to remove
    /// it, or drained from a pool's `.deleting/` queue.
    case archivedWorktree
    /// A per-profile config directory under `~/tbd/profiles/<uuid>/` whose
    /// `model_profiles` row is gone.
    ///
    /// Reaped by **quarantine**, not deletion: the directory is renamed into
    /// `.reaped/` and `quarantinePath` records where, so its credentials and
    /// user content stay hand-recoverable until the retention window expires.
    /// It is **not restorable** — `OrphanGC.restore` accepts `.agentWorktree`
    /// only, and must keep doing so: the profile row this directory depends on
    /// is already gone, so renaming it back would just recreate an orphan for
    /// the next sweep.
    case profileDir
    /// A process that outlived the worktree it was rooted in — reclaimed by
    /// `OrphanProcessCollector`
    /// (`docs/specs/2026-08-18-orphan-process-gc-design.md`).
    ///
    /// The record describes a **kill**, not a directory, so it reads the
    /// `ReapRecord` fields differently from every other kind:
    /// - `worktreePath` is the dead worktree the process was rooted in — the
    ///   TBD-managed root its resolved cwd fell under, not a path this reap
    ///   removed. Nothing on disk was touched.
    /// - `processDescription` carries the pid and a truncated argv, so the
    ///   record says *what* was killed and not merely where it lived.
    /// - `branch`, `headSHA`, `snapshotRef` and `quarantinePath` are unused
    ///   and always `nil`: they are path- and git-shaped, and a process has
    ///   neither a git identity nor a quarantine.
    ///
    /// It is **not restorable** — `OrphanGC.restore` rejects it explicitly. A
    /// killed process cannot be brought back, so the record is an audit trail
    /// rather than an undo.
    case orphanProcess
}

/// Record of a directory the daemon-owned orphan GC swept and (optionally)
/// snapshotted before removal. Persisted so a swept worktree/scratchpad can
/// be listed and restored later.
public struct ReapRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public var kind: ReapKind
    /// Main repo root ("" for scratchpads with no repo).
    public var repoPath: String
    /// Reaped dir (agent worktree path, or scratchpad path).
    public var worktreePath: String
    /// `agentWorktree` only.
    public var branch: String?
    /// `agentWorktree` only.
    public var headSHA: String?
    /// `refs/tbd/snapshots/...` when dirty state was captured.
    public var snapshotRef: String?
    /// `du -sk` * 1024 at reap time.
    public var apparentBytes: Int64?
    /// Where a quarantined reap parked the directory (`profileDir` only).
    /// `nil` for kinds that delete outright. Not a restore pointer —
    /// `OrphanGC.restore` rejects `.profileDir` — but the path a user needs to
    /// retrieve anything by hand before the retention window expires.
    public var quarantinePath: String?
    /// What was killed (`orphanProcess` only): the pid and a truncated argv.
    /// `nil` for every directory-shaped kind, and for rows written before the
    /// column existed.
    public var processDescription: String?
    public var reapedAt: Date
    public var restoredAt: Date?

    public init(id: UUID = UUID(), kind: ReapKind, repoPath: String, worktreePath: String,
                branch: String? = nil, headSHA: String? = nil, snapshotRef: String? = nil,
                apparentBytes: Int64? = nil, quarantinePath: String? = nil,
                processDescription: String? = nil,
                reapedAt: Date = Date(), restoredAt: Date? = nil) {
        self.id = id
        self.kind = kind
        self.repoPath = repoPath
        self.worktreePath = worktreePath
        self.branch = branch
        self.headSHA = headSHA
        self.snapshotRef = snapshotRef
        self.apparentBytes = apparentBytes
        self.quarantinePath = quarantinePath
        self.processDescription = processDescription
        self.reapedAt = reapedAt
        self.restoredAt = restoredAt
    }
}

public enum NotificationType: String, Codable, Sendable {
    case responseComplete = "response_complete"
    case error
    case taskComplete = "task_complete"
    case attentionNeeded = "attention_needed"
    /// A focus push from `tbd terminal focus`. Rendered like `.attentionNeeded`
    /// in-app; the macOS banner adds a distinguishing title prefix.
    case focusRequest = "focus_request"
    /// A session/weekly usage limit was hit. Message carries either the
    /// scheduled auto-resume time (gate on) or the reset time (gate off).
    case limitReached = "limit_reached"

    public var severity: Int {
        switch self {
        case .error: 4
        case .attentionNeeded: 3
        case .focusRequest: 3
        case .limitReached: 3
        case .taskComplete: 2
        case .responseComplete: 1
        }
    }
}

public struct TBDNotification: Codable, Sendable, Identifiable {
    public let id: UUID
    public var worktreeID: UUID
    public var type: NotificationType
    public var message: String?
    public var read: Bool
    public var createdAt: Date
    /// Optional terminal that triggered the notification. When present, the
    /// app can route a banner click to the originating tab rather than just
    /// selecting the worktree. Nil for older rows or for notifications that
    /// don't originate from a specific terminal.
    public var terminalID: UUID?

    public init(id: UUID = UUID(), worktreeID: UUID, type: NotificationType,
                message: String? = nil, read: Bool = false, createdAt: Date = Date(),
                terminalID: UUID? = nil) {
        self.id = id
        self.worktreeID = worktreeID
        self.type = type
        self.message = message
        self.read = read
        self.createdAt = createdAt
        self.terminalID = terminalID
    }

    enum CodingKeys: String, CodingKey {
        case id, worktreeID, type, message, read, createdAt, terminalID
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        worktreeID = try c.decode(UUID.self, forKey: .worktreeID)
        type = try c.decode(NotificationType.self, forKey: .type)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        read = try c.decodeIfPresent(Bool.self, forKey: .read) ?? false
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        terminalID = try c.decodeIfPresent(UUID.self, forKey: .terminalID)
    }
}

/// Per-worktree summary of unread notifications. Returned by
/// `NotificationStore.unreadSummaryByWorktree()` and surfaced through the
/// `listNotifications` RPC so the app can render severity badges AND sort
/// the cmd-K jump menu by most-recent-notification time.
public struct UnreadSummary: Codable, Sendable, Equatable {
    public let type: NotificationType
    public let mostRecentAt: Date

    public init(type: NotificationType, mostRecentAt: Date) {
        self.type = type
        self.mostRecentAt = mostRecentAt
    }
}

public enum PRMergeableState: String, Codable, Sendable {
    case pending            // PR exists, but mergeability/checks are still computing
    case blocked            // PR is known to be not currently mergeable
    case changesRequested   // reviewer requested changes
    case draft              // PR exists, but is marked draft
    case checksFailed       // PR has failing CI/status checks
    case mergeable          // GitHub considers it clean (checks + reviews satisfied)
    case merged             // PR was merged
    case closed             // PR was closed without merging

    /// Human-readable reason for this state (fallback when PRStatus.reason is nil).
    public var displayReason: String {
        switch self {
        case .pending:          return "Checks pending"
        case .blocked:          return "Blocked"
        case .changesRequested: return "Changes requested"
        case .draft:            return "Draft"
        case .checksFailed:     return "Checks failing"
        case .mergeable:        return "Ready to merge"
        case .merged:           return "Merged"
        case .closed:           return "Closed"
        }
    }
}

public struct PRStatus: Codable, Sendable, Equatable {
    public let number: Int
    public let url: String
    public let state: PRMergeableState
    public let reason: String?
    /// 1-indexed position in GitHub's merge queue (front of queue == 1), or nil
    /// when the PR is not in a merge queue. Sourced from
    /// `PullRequest.mergeQueueEntry.position` — not expressible via
    /// `mergeStateStatus` (there is no `QUEUED` value). Optional with a nil
    /// default so JSON persisted before this field existed still decodes: it
    /// rides in the existing `worktree.prStatus` TEXT column (migration v34),
    /// so no new migration is required.
    public let mergeQueuePosition: Int?

    /// When this status was read from the forge.
    ///
    /// The persisted `PRStatus` is display-tier and must be labeled as such:
    /// this cache was measured showing "Ready to merge" for pull requests
    /// merged days earlier, so no surface may render it as current truth
    /// without its age. Optional with a nil default so JSON persisted before
    /// this field existed still decodes — it rides in the existing
    /// `worktree.prStatus` TEXT column (migration v34), exactly as
    /// `mergeQueuePosition` does, so **no migration is required**.
    ///
    /// `var`, unlike every field beside it, so `withObservedAt(_:)` can restamp
    /// a whole value without re-listing the others — see `sameValue(as:)`.
    public var observedAt: Date?

    public init(number: Int, url: String, state: PRMergeableState, reason: String? = nil,
                mergeQueuePosition: Int? = nil, observedAt: Date? = nil) {
        self.number = number
        self.url = url
        self.state = state
        self.reason = reason
        self.mergeQueuePosition = mergeQueuePosition
        self.observedAt = observedAt
    }

    /// Whether two readings describe the **same pull request state**, ignoring
    /// when each was read.
    ///
    /// **Change detection uses this; `==` does not.** `observedAt` advances on
    /// every poll, so an equality that includes it answers "different" every
    /// cadence — which turns any "on change" rule built on it into "every
    /// time". That is not hypothetical: including the stamp in `Equatable` once
    /// turned `PRStatusManager.apply`'s persist-on-change into one SQLite write
    /// transaction per worktree per poll, forever, on a fleet whose steady
    /// state had been zero. A freshness stamp is a fact *about* a reading, and
    /// a fact about a reading may never decide whether the reading changed.
    ///
    /// `Equatable` itself deliberately keeps the stamp: two `PRStatus` values
    /// read at different moments really are different values, and a persisted
    /// round trip has to be able to prove the stamp survived.
    ///
    /// **Structural, not a hand-written field list**, and that is the whole
    /// point of the shape. A list has to be remembered: a new property added
    /// to this type and forgotten here would silently stop persisting on change,
    /// with nothing red to say so. Stamping both sides to the same `observedAt`
    /// and deferring to synthesized `Equatable` covers every field this type
    /// will ever have, because the compiler writes that comparison.
    public func sameValue(as other: PRStatus) -> Bool {
        withObservedAt(nil) == other.withObservedAt(nil)
    }

    /// This reading with its freshness stamp replaced.
    ///
    /// A whole-value copy (`var copy = self`), deliberately, rather than a call
    /// to the memberwise initializer: every parameter there past `reason` has a
    /// default, so a field added to the struct and omitted from such a call
    /// would compile and be silently dropped. Copying carries fields this code
    /// has never heard of.
    public func withObservedAt(_ date: Date?) -> PRStatus {
        var copy = self
        copy.observedAt = date
        return copy
    }
}

// MARK: - SessionSummary

public struct SessionSummary: Codable, Sendable, Identifiable {
    public var identity: AgentSessionIdentity {
        AgentSessionIdentity(agentKind: agentKind ?? .claude, sessionID: sessionId)
    }
    public var id: String { identity.cacheKey }
    public let agentKind: LocalAgentKind?
    public let transcriptAvailable: Bool
    public let sessionId: String
    public let filePath: String
    public let modifiedAt: Date
    public let fileSize: Int64
    public let lineCount: Int
    public let firstUserMessage: String?
    public let lastUserMessage: String?
    public let cwd: String?
    public let gitBranch: String?
    /// Timestamp of the last message in the session (from JSONL), falls back to file mtime.
    public let lastMessageAt: Date

    public init(
        sessionId: String,
        filePath: String,
        modifiedAt: Date,
        fileSize: Int64,
        lineCount: Int,
        firstUserMessage: String?,
        lastUserMessage: String?,
        cwd: String?,
        gitBranch: String?,
        lastMessageAt: Date? = nil,
        agentKind: LocalAgentKind? = nil,
        transcriptAvailable: Bool = true
    ) {
        self.agentKind = agentKind
        self.transcriptAvailable = transcriptAvailable
        self.sessionId = sessionId
        self.filePath = filePath
        self.modifiedAt = modifiedAt
        self.fileSize = fileSize
        self.lineCount = lineCount
        self.firstUserMessage = firstUserMessage
        self.lastUserMessage = lastUserMessage
        self.cwd = cwd
        self.gitBranch = gitBranch
        self.lastMessageAt = lastMessageAt ?? modifiedAt
    }

    private enum CodingKeys: String, CodingKey {
        case sessionId, filePath, modifiedAt, fileSize, lineCount, firstUserMessage, lastUserMessage
        case cwd, gitBranch, lastMessageAt, agentKind, transcriptAvailable
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            sessionId: try values.decode(String.self, forKey: .sessionId),
            filePath: try values.decode(String.self, forKey: .filePath),
            modifiedAt: try values.decode(Date.self, forKey: .modifiedAt),
            fileSize: try values.decode(Int64.self, forKey: .fileSize),
            lineCount: try values.decode(Int.self, forKey: .lineCount),
            firstUserMessage: try values.decodeIfPresent(String.self, forKey: .firstUserMessage),
            lastUserMessage: try values.decodeIfPresent(String.self, forKey: .lastUserMessage),
            cwd: try values.decodeIfPresent(String.self, forKey: .cwd),
            gitBranch: try values.decodeIfPresent(String.self, forKey: .gitBranch),
            lastMessageAt: try values.decodeIfPresent(Date.self, forKey: .lastMessageAt),
            agentKind: try values.decodeIfPresent(LocalAgentKind.self, forKey: .agentKind),
            transcriptAvailable: try values.decodeIfPresent(Bool.self, forKey: .transcriptAvailable) ?? true)
    }
}

// MARK: - Transcript Items (rich rendering)

public enum SystemKind: String, Codable, Sendable, Equatable, Hashable {
    case toolReminder
    case hookOutput
    case environmentDetails
    case slashEnvelope
    case skillBody
    case taskNotification
    case nestedMemory
    /// The summary Claude Code writes into the user role when it compacts a
    /// conversation (`/compact` or auto-compact), marked `isCompactSummary` on
    /// its JSONL line. System-generated, so it is never the user's prompt.
    case compactSummary
    case other

    /// Lenient decode: an unrecognized raw value degrades to `.other` rather
    /// than throwing. Adding a case would otherwise make an OLD app binary
    /// fail to decode a NEW daemon's payload — the schema-skew failure class
    /// documented in CLAUDE.md. The encoder stays synthesized.
    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = SystemKind(rawValue: raw) ?? .other
    }
}

public struct ToolResult: Codable, Sendable, Equatable, Hashable {
    public let text: String
    public let truncatedTo: Int?
    public let isError: Bool
    public init(text: String, truncatedTo: Int?, isError: Bool) {
        self.text = text
        self.truncatedTo = truncatedTo
        self.isError = isError
    }
}

public struct Subagent: Codable, Sendable, Equatable, Hashable {
    public let agentID: String
    public let agentType: String?
    public let items: [TranscriptItem]
    public init(agentID: String, agentType: String?, items: [TranscriptItem]) {
        self.agentID = agentID
        self.agentType = agentType
        self.items = items
    }
}

/// Token-count snapshot from a single Claude API response, captured per
/// assistant JSONL line. The three fields together represent the size of
/// the prompt sent on that request — see docs/transcript-context-usage.md
/// for the meaning of each.
public struct TokenUsage: Codable, Sendable, Equatable, Hashable {
    public let inputTokens: Int
    public let cacheCreationTokens: Int
    public let cacheReadTokens: Int

    public init(inputTokens: Int, cacheCreationTokens: Int, cacheReadTokens: Int) {
        self.inputTokens = inputTokens
        self.cacheCreationTokens = cacheCreationTokens
        self.cacheReadTokens = cacheReadTokens
    }

    /// Total prompt size for this request — what `/context` reports.
    public var contextTotal: Int {
        inputTokens + cacheCreationTokens + cacheReadTokens
    }
}

/// The sender of a peer message, as recorded by the receiving harness in the
/// JSONL row's `origin` dictionary — see
/// `docs/specs/2026-08-25-peer-message-attribution-design.md`.
///
/// `from` is sender-asserted and unverified: anything running as the same OS
/// user can set it. `verified` is true only when the harness independently
/// confirmed the sending peer's socket and pid, in which case `name` and
/// `pid` are populated from that verification, not from `from`.
public struct PeerSender: Codable, Sendable, Equatable, Hashable {
    public let name: String?
    public let from: String
    public let verified: Bool
    public let pid: Int?

    public init(name: String?, from: String, verified: Bool, pid: Int?) {
        self.name = name
        self.from = from
        self.verified = verified
        self.pid = pid
    }
}

public indirect enum TranscriptItem: Codable, Sendable, Identifiable, Equatable, Hashable {
    case userPrompt(id: String, text: String, timestamp: Date?)
    case assistantText(id: String, text: String, timestamp: Date?, usage: TokenUsage? = nil)
    case toolCall(id: String, name: String, inputJSON: String,
                  inputTruncatedTo: Int?,
                  result: ToolResult?, subagent: Subagent?, timestamp: Date?,
                  usage: TokenUsage? = nil)
    case thinking(id: String, text: String, timestamp: Date?)
    /// `source` names where injected context came from (a `displayPath` like
    /// `.github/CLAUDE.md`, or a hook name like `PostToolUse:Read`) and
    /// `truncatedTo` carries the ORIGINAL character count when `text` was
    /// capped — same semantics as `toolCall.inputTruncatedTo`. Both default to
    /// nil; only attachment-derived reminders populate them.
    case systemReminder(id: String, kind: SystemKind, text: String, timestamp: Date?,
                        source: String? = nil, truncatedTo: Int? = nil)
    case slashCommand(id: String, name: String, args: String?, timestamp: Date?)
    /// A message received from another Claude session. `text` is the clean
    /// body (harness-recorded `origin.body`, or the raw content with the
    /// delivery envelope stripped); `deliveredPayload` is the untouched
    /// original content, or nil when it would merely repeat `text`.
    case peerMessage(id: String, sender: PeerSender, text: String,
                     deliveredPayload: String?, timestamp: Date?)

    public var id: String {
        switch self {
        case .userPrompt(let id, _, _): return id
        case .assistantText(let id, _, _, _): return id
        case .toolCall(let id, _, _, _, _, _, _, _): return id
        case .thinking(let id, _, _): return id
        case .systemReminder(let id, _, _, _, _, _): return id
        case .slashCommand(let id, _, _, _): return id
        case .peerMessage(let id, _, _, _, _): return id
        }
    }

    public var timestamp: Date? {
        switch self {
        case .userPrompt(_, _, let t),
             .assistantText(_, _, let t, _),
             .toolCall(_, _, _, _, _, _, let t, _),
             .thinking(_, _, let t),
             .systemReminder(_, _, _, let t, _, _),
             .slashCommand(_, _, _, let t),
             .peerMessage(_, _, _, _, let t):
            return t
        }
    }

    /// The `TokenUsage` stamped on items derived from an assistant API call,
    /// `nil` for all other item kinds. Used by the transcript pane to find
    /// the latest item whose context size is worth surfacing in the UI.
    public var usage: TokenUsage? {
        switch self {
        case .assistantText(_, _, _, let u): return u
        case .toolCall(_, _, _, _, _, _, _, let u): return u
        default: return nil
        }
    }
}

// MARK: - ModelProfile display

extension ModelProfile {
    /// Short capsule label for the kind badge.
    public var kindLabel: String {
        switch kind {
        case .oauth:      return "OAuth"
        case .oauthToken: return "Token"
        case .apiKey:     return baseURL != nil ? "Proxy" : "API key"
        case .bedrock:    return "Bedrock"
        }
    }

    /// Secondary detail line. `nil` when there's nothing useful to show
    /// beyond the kind badge (a plain direct api-key profile).
    public var detailCaption: String? {
        switch kind {
        case .oauth:
            // OAuth profiles need a one-time /login to establish credentials
            // in the isolated config dir. Show this hint even for simple OAuth,
            // plus the pinned model (if any) so the Edit sheet's effect is visible.
            var parts = ["Run /login once"]
            if let baseURL { parts.append("via \(baseURL)") }
            if let model, !model.isEmpty { parts.append(model) }
            return parts.joined(separator: " · ")
        case .oauthToken:
            // Structurally an oauth profile, but authenticated by a stored
            // setup-token — so it must NOT carry the `.oauth` branch's
            // "Run /login once" hint. With no endpoint or pinned model there
            // is nothing to say here; the app's ProfileLoginPresentation
            // supplies the masked-token caption instead.
            var parts: [String] = []
            if let baseURL { parts.append("via \(baseURL)") }
            if let model, !model.isEmpty { parts.append(model) }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        case .apiKey:
            guard let baseURL else {
                // Direct api-key profile: nothing to show unless a model is pinned.
                if let model, !model.isEmpty { return model }
                return nil
            }
            if let model, !model.isEmpty { return "via \(baseURL) · \(model)" }
            return "via \(baseURL)"
        case .bedrock:
            let region = awsRegion ?? "?"
            if let model, !model.isEmpty { return "\(region) · \(model)" }
            return region
        }
    }

    /// What goes in a tab title, menu item, or anywhere we render the profile
    /// as a single line. Today just `name`; the seam exists for future
    /// per-kind divergence.
    public var tabDisplayName: String { name }
}

// MARK: - Tab Metadata

/// Per-tab metadata persisted in the daemon DB. A row exists only when
/// a tab has user-set metadata; absence means "use auto-derived defaults".
public struct TabState: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var worktreeID: UUID
    public var label: String?
    public var createdAt: Date

    public init(id: UUID, worktreeID: UUID, label: String? = nil, createdAt: Date = Date()) {
        self.id = id
        self.worktreeID = worktreeID
        self.label = label
        self.createdAt = createdAt
    }
}

// MARK: - Retained transcripts

/// TBD's own record of one transcript a provider has retained in its own
/// durable store (`docs/remote-provider-contract.md` § `transcript retain <id>` /
/// `transcript import`).
///
/// A key is opaque and provider-scoped, so `(provider, key)` is the identity.
/// Everything else on the row exists to make a key findable again by a human:
/// a key printed once and written down nowhere is a retained transcript nobody
/// can ever recall.
///
/// Written by every path that obtains a key — `retain`, `import`, and
/// `delete --retain`.
public struct RetainedTranscript: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    /// The provider that issued `key`. A key means nothing to any other
    /// provider and MUST NOT be presented to one.
    public let provider: String
    /// The opaque handle `recall` and `create`'s `seed` field take. Never
    /// parsed, ordered, compared, or constructed.
    public let key: String
    /// When the provider said it intends to drop the record, or nil when it
    /// stated nothing. **Nil is not permanence** — no surface may render it
    /// as such.
    public let expiresAt: Date?
    /// The byte count the receipt carried. The only way a short `recall` is
    /// detectable.
    public let bytes: Int
    /// The provider session the transcript came from, or nil for an `import`
    /// of a conversation that never ran on this provider.
    public let sourceSessionID: String?
    /// The session's display title at retention time, kept because a title is
    /// what a human recognises a conversation by and the session it names may
    /// no longer exist.
    public let sourceTitle: String?
    public let resolvedRepoID: UUID?
    /// The lane this transcript belongs to, when one was adopted — what lets a
    /// deleted lane's Archived row offer Revive-as-reseed.
    public let originWorktreeID: UUID?
    /// Where a `recall` wrote the JSONL on this machine, or nil when nothing
    /// has been recalled locally yet.
    public let localPath: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(), provider: String, key: String, expiresAt: Date? = nil,
        bytes: Int, sourceSessionID: String? = nil, sourceTitle: String? = nil,
        resolvedRepoID: UUID? = nil, originWorktreeID: UUID? = nil,
        localPath: String? = nil, createdAt: Date = Date()
    ) {
        self.id = id
        self.provider = provider
        self.key = key
        self.expiresAt = expiresAt
        self.bytes = bytes
        self.sourceSessionID = sourceSessionID
        self.sourceTitle = sourceTitle
        self.resolvedRepoID = resolvedRepoID
        self.originWorktreeID = originWorktreeID
        self.localPath = localPath
        self.createdAt = createdAt
    }

    /// Whether the provider's stated expiry has passed as of `date`.
    ///
    /// A row with no stated expiry is never expired here — absence is "no
    /// claim", and treating it as expired would discard records the provider
    /// may still hold. Takes the instant rather than reading a clock, so
    /// expiry stays data (`Date`) rather than behavior (`Duration`).
    public func hasExpired(asOf date: Date) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= date
    }
}
