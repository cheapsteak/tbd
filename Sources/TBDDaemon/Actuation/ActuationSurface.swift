import Foundation
import TBDShared

// MARK: - The actuation boundary
//
// A row exists for acts that touch a session's **process, pty, or lifecycle**.
//
//  - IN: spawning or disposing of a session, parking or waking one, and
//    sending payload into one — local (holder) or remote (provider).
//  - OUT: DB-only settings *about* a session (`setKeepWarm`, `setPin`,
//    renames, config writes, worktree/notes/repo mutations). Nothing there
//    reaches a process, so nothing there is an actuation.
//  - Sub-steps of one actuation are NOT separate rows. The SIGTERM and the
//    forced replacement inside a hibernate, the interrupt inside a profile
//    swap, the paste-then-Enter inside a send — one row per
//    actuation-level intent, at the moment the intent is acted on.
//
// Two layers write, and only two: the **RPC handler** for anything a caller
// asked for, and a **rail's own entry point** for anything the daemon started
// by itself. The shared lifecycle internals in between — `disposeHolder`,
// `closeLeftoverTmuxRow`, `performHibernate`, `closeScratchTerminals` — stay
// silent, because both `worktree.archive` and the boot-time reconcile sweep
// reach them and a row down there would double-count every archive. Reconcile
// is an entry point in its own right (boot is what invoked it), so its rows are
// rail-level logging rather than shared-path logging.
//
// The two layers name different things, deliberately. A worktree-level RPC
// (`worktree.archive`, `worktree.forget`, `scratch.delete`) writes ONE row
// naming the worktree, with no terminal: the caller asked for one thing and the
// per-terminal kills are how the lifecycle carries it out. Reconcile writes one
// row PER act, because each kill or park it performs is an independent decision
// it made about a terminal it has already resolved. `repo.remove`'s cascade sits
// between the two and follows reconcile: the handler resolves a LIST of
// worktrees and archives each one through a separate lifecycle call, so each is
// its own teardown and gets its own worktree-named row.
//
// The wired set lives here, in one file next to the writer, so a reviewer can
// see it at a glance: `method` names the door a request came through and
// `kind` names the act, and both are spelled once, per surface.
//
// The mechanical guard is the SwiftLint custom rule `actuation_primitive_allowlist`
// in `.swiftlint.yml`: calling a holder primitive — `HolderRegistry.spawn` or
// `abandon`, `abandonVerifiedJob`, `disposeHolder`, the injection courier's
// `deliver` — or the park's `setHibernated`, or one of the wrappers that acts
// on one session and leaves the row to its caller (`spawnTerminal`,
// `closeTerminalTab`, the park, wake and transport-move entry points), from a
// daemon file outside the audited set fails lint, so a new actuation surface
// has to be wired here before it can be written. The rule is file-level, so a
// new call inside an already-audited file is a reviewer's to catch, and it
// cannot see an unapplied reference or a worktree-scale operation; the rule's
// comment lists what it misses.

/// The public RPC surfaces that actuate a session, and what each one is.
///
/// Two exhaustive switches rather than a dictionary: the compiler then proves
/// every wired surface has both a method name and a kind, and a handler cannot
/// silently drift onto the wrong one.
enum ActuationSurface: CaseIterable, Sendable {
    case terminalSend
    case terminalCreate
    case terminalDelete
    /// Tears down the worktree's sessions (capture, kill, reap) before the
    /// checkout goes away. One row per call naming the worktree — the
    /// per-terminal kills happen inside `WorktreeLifecycle`'s phase.
    case worktreeArchive
    /// Same teardown as archive, minus the disk removal: one row, worktree-named.
    case worktreeForget
    /// A forced repo removal cascade-archives every active worktree the repo
    /// owns, killing their live windows. One row per worktree torn down, each
    /// naming that worktree — the handler resolves them itself and archives each
    /// through its own lifecycle call, so they are separate teardowns rather
    /// than sub-steps of one. An unforced removal with live worktrees is
    /// declined before any row exists.
    case repoRemove
    /// Spawns a fresh hook terminal. The terminal is minted inside the
    /// lifecycle, so the row names the worktree — as `worktree.revive` does.
    case worktreeRerunPreSession
    /// Kills the scratch space's windows, then trashes its folder.
    case scratchDelete
    /// The same teardown as `scratch.delete`, keeping the folder on disk.
    case scratchArchive
    case terminalHibernate
    case terminalWake
    /// Legacy shim, retained for old CLI/app builds; parks like `terminal.hibernate`.
    case terminalSuspend
    /// Legacy shim, retained for old CLI/app builds; wakes like `terminal.wake`.
    case terminalResume
    /// Fan-out shim: one row per terminal it parks, at that terminal's own act moment.
    case worktreeSuspend
    /// Fan-out shim: one row per terminal it wakes, at that terminal's own act moment.
    case worktreeResume
    /// Named for respawning a terminal's window and process. Every act it
    /// logs goes through its leftover-tmux park branch, which acts differently
    /// — see `ActuationBranch`.
    case terminalRecreateWindow
    case terminalSwapProfile
    /// Parks a session, rewrites its transport and wakes it on the pty holder.
    case terminalMigrateTransport
    case terminalContinueInCodex
    case terminalHistoryRevive
    /// Creates a worktree and spawns its primary terminals. The row names the
    /// worktree, not a terminal: those are minted inside the lifecycle phase.
    case worktreeCreate
    /// Creates a scratch space and spawns its primary terminal — same shape as
    /// `worktreeCreate`, through the same lifecycle spawn.
    case scratchCreate
    case worktreeRevive
    case worktreeReviveConversationFresh
    case remoteCreate
    case remoteStop
    case remoteSend
    /// Submits a message to a remote session through `send <id> --submit` —
    /// a `send`, like `remoteSend`, but a message pasted and submitted by the
    /// provider rather than raw keystrokes. The paste and its Enter are one
    /// intent, so one row.
    case remoteSendMessage
    /// Retires a remote session from the working inventory
    /// (`docs/remote-provider-contract.md` § `archive <id>`) — same shape as
    /// `worktreeArchive`'s `dispose`, one level down: this is the provider
    /// verb the daemon-side worktree archive path (Task 5) invokes underneath
    /// its own row, not a second row for the same act.
    case remoteArchive
    /// Returns an archived remote session to the working inventory
    /// (`docs/remote-provider-contract.md` § `unarchive <id>`) — `spawn`,
    /// matching `worktreeRevive`'s kind for the same reason: it brings a
    /// retired lane back into use.
    case remoteUnarchive
    /// Destroys a remote session outright
    /// (`docs/remote-provider-contract.md` § `delete <id>`) — `dispose`, like
    /// `remoteStop` and `remoteArchive`, and the strongest of the three: it
    /// ends compute AND removes the record. When an adopted lane is deleted
    /// its worktree row is archived underneath this row rather than earning a
    /// second one, for the same reason `remoteArchive` sits under
    /// `worktreeArchive`: one intent, one row.
    case remoteDelete
    /// Answers a local session's open dialog (an `AskUserQuestion` picker or a
    /// tool permission prompt) from the transcript: the decision goes to the
    /// session's waiting `PermissionRequest` hook, which hands it to Claude
    /// Code. A `send` — input into the session — and one row per answer.
    case promptAnswer
    /// Answers a remote session's open dialog from the transcript through the
    /// provider's `answer <session_id> <prompt_id>` verb. A `send`, like
    /// `remoteSendMessage`, and one row per answer.
    case remoteAnswer
    /// Starts declared dev servers in a worktree: one row per call naming the
    /// worktree; each server's tab is spawned (or respawned) underneath it.
    case serverStart
    /// Stops dev servers: a declared `stop` command or a process-group kill,
    /// then the server's tab is closed. One row per call naming the worktree.
    case serverStop

    /// The exact public method name that carries this surface's requests.
    var method: String {
        switch self {
        case .terminalSend: return RPCMethod.terminalSend
        case .terminalCreate: return RPCMethod.terminalCreate
        case .terminalDelete: return RPCMethod.terminalDelete
        case .worktreeArchive: return RPCMethod.worktreeArchive
        case .worktreeForget: return RPCMethod.worktreeForget
        case .repoRemove: return RPCMethod.repoRemove
        case .worktreeRerunPreSession: return RPCMethod.worktreeRerunPreSession
        case .scratchDelete: return RPCMethod.scratchDelete
        case .scratchArchive: return RPCMethod.scratchArchive
        case .terminalHibernate: return RPCMethod.terminalHibernate
        case .terminalWake: return RPCMethod.terminalWake
        case .terminalSuspend: return RPCMethod.terminalSuspend
        case .terminalResume: return RPCMethod.terminalResume
        case .worktreeSuspend: return RPCMethod.worktreeSuspend
        case .worktreeResume: return RPCMethod.worktreeResume
        case .terminalRecreateWindow: return RPCMethod.terminalRecreateWindow
        case .terminalSwapProfile: return RPCMethod.terminalSwapProfile
        case .terminalMigrateTransport: return RPCMethod.terminalMigrateTransport
        case .terminalContinueInCodex: return RPCMethod.terminalContinueInCodex
        case .terminalHistoryRevive: return RPCMethod.terminalHistoryRevive
        case .worktreeCreate: return RPCMethod.worktreeCreate
        case .scratchCreate: return RPCMethod.scratchCreate
        case .worktreeRevive: return RPCMethod.worktreeRevive
        case .worktreeReviveConversationFresh: return RPCMethod.worktreeReviveConversationFresh
        case .remoteCreate: return RPCMethod.remoteCreate
        case .remoteStop: return RPCMethod.remoteStop
        case .remoteSend: return RPCMethod.remoteSend
        case .remoteSendMessage: return RPCMethod.remoteSendMessage
        case .remoteArchive: return RPCMethod.remoteArchive
        case .remoteUnarchive: return RPCMethod.remoteUnarchive
        case .remoteDelete: return RPCMethod.remoteDelete
        case .promptAnswer: return RPCMethod.promptAnswer
        case .remoteAnswer: return RPCMethod.remoteAnswer
        case .serverStart: return RPCMethod.serverStart
        case .serverStop: return RPCMethod.serverStop
        }
    }

    /// The act this surface performs. "Suspend" is not a kind — park and
    /// hibernate were unified, so the legacy suspend/resume surfaces map onto
    /// `hibernate`/`wake` while keeping their own `method`.
    var kind: ActuationKind {
        switch self {
        case .terminalSend, .remoteSend, .remoteSendMessage, .promptAnswer, .remoteAnswer: return .send
        case .terminalCreate, .terminalRecreateWindow, .terminalSwapProfile,
             .terminalMigrateTransport,
             .terminalContinueInCodex, .terminalHistoryRevive, .worktreeCreate,
             .scratchCreate, .worktreeRevive, .worktreeReviveConversationFresh,
             .worktreeRerunPreSession, .remoteCreate, .remoteUnarchive, .serverStart: return .spawn
        case .terminalDelete, .worktreeArchive, .worktreeForget, .repoRemove,
             .scratchDelete, .scratchArchive, .remoteStop, .remoteArchive,
             .remoteDelete, .serverStop: return .dispose
        case .terminalHibernate, .terminalSuspend, .worktreeSuspend: return .hibernate
        case .terminalWake, .terminalResume, .worktreeResume: return .wake
        }
    }
}

/// A branch of a wired surface whose act is not the one its surface names.
///
/// `terminal.recreateWindow` is the only such door today. Its surface names a
/// `spawn`, but what the door does is park a row still live on tmux once every
/// place its server's socket can be is gone, when the row has a conversation to
/// keep — the park `reconcile` performs for such a row, and therefore a
/// `hibernate`. One surface still names one door, so that act is spelled here
/// rather than as a second `ActuationSurface` case claiming the same method.
///
/// A closed enum rather than a `kind:` argument at the call site, for the
/// reason the two switches above exist: a handler may select a sanctioned
/// branch but cannot invent a kind, the compiler still proves each branch has
/// both a door and an act, and the whole wired set — surfaces and their
/// alternate acts — stays readable in this one file.
enum ActuationBranch: CaseIterable, Sendable {
    /// The leftover-tmux park: `terminal.recreateWindow` parks a row live on
    /// tmux whose server the probe found gone, preserving the identity a wake
    /// resumes from once the row has moved to the pty holder.
    case recreateWindowRepark

    /// The door this branch still came through.
    var surface: ActuationSurface {
        switch self {
        case .recreateWindowRepark: return .terminalRecreateWindow
        }
    }

    /// The act this branch performs, in place of its surface's.
    var kind: ActuationKind {
        switch self {
        case .recreateWindowRepark: return .hibernate
        }
    }
}

/// Daemon-internal actuation sites bypass the router entirely, so they carry
/// no `method`; they name the rail that acted instead.
enum ActuationRail {
    /// `LimitResumeActuator` typing its Escape/continue/Enter sequence.
    static let limitResume = "limit-resume"
    /// The idle sweep's trigger into `HibernationCoordinator`.
    static let autoHibernate = "auto-hibernate"
    /// `AutoHibernateOnMergeCoordinator` parking a worktree's sessions once its
    /// PR merged — a separate rail from the idle sweep, with its own switch.
    static let autoHibernateOnMerge = "auto-hibernate-on-merge"
    /// `AutoArchiveOnMergeCoordinator` archiving a whole worktree once its PR
    /// merged, tearing down its sessions with it.
    static let autoArchiveOnMerge = "auto-archive-on-merge"
    /// The boot-time (and post-`cleanup`) reconcile sweep: it kills the windows
    /// of worktrees that left disk, parks sessions whose window is gone, and
    /// reaps orphaned windows and dead servers. One row per act — each is an
    /// independent decision about a target the sweep has already resolved.
    static let reconcile = "reconcile"
    /// `HolderExitParker` parking a holder session whose job ended while the
    /// daemon ran: the end-edge counterpart of the reconcile rail's park of a
    /// holder row it finds over, at startup or on the reaper's hand-back, with
    /// its own name so the record tells a park at the moment of the exit from
    /// one found later (`docs/specs/2026-11-30-holder-exit-park-design.md`).
    static let holderExit = "holder-exit"
    /// The paste path of a prompt parked at worktree creation: the coordinator
    /// typing the operator's own words into the primary agent once its
    /// `SessionStart` hook has fired.
    static let queuedPrompt = "queued-prompt"
    /// `RemoteProviderManager`'s filing sync: a provider's own `archived`
    /// report moving a bound remote worktree row out of — or back into — the
    /// active list. No RPC carried it, so the sync writes its own row.
    static let remoteFilingSync = "remote-filing-sync"
    /// The startup restore pass waking the Claude sessions that startup parked.
    /// Unlike its neighbours, this rail goes through the `terminal.wake` handler
    /// rather than around the router, so the wake's own row names it. It is the
    /// one daemon rail `StartAdmissionActorRule` checks: a program starting many
    /// agents with no gesture is the case the gate exists for.
    static let sessionRestore = "session-restore"
}
