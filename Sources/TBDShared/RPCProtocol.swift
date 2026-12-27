import Foundation

// MARK: - RPC Request / Response

/// RPC request with method string and raw JSON params.
/// The router decodes params based on the method string.
/// Params are stored as a JSON string so the wire format is human-readable (not base64).
public struct RPCRequest: Codable, Sendable {
    public let method: String
    public let params: String
    /// Optional caller identity declaration, deliberately a TOP-LEVEL field
    /// beside `method`/`params` rather than a member of any per-method params
    /// struct — so no verb's parameter shape changes. An absent field means
    /// the caller declared nothing and the daemon records `anonymous`; old
    /// clients simply omit it, and daemons that predate it ignore the key.
    public let actor: ActuationActor?

    public init(method: String, params: String = "{}", actor: ActuationActor? = nil) {
        self.method = method
        self.params = params
        self.actor = actor
    }

    /// Convenience: encode a Codable param struct into an RPCRequest.
    public init<P: Encodable>(method: String, params: P, actor: ActuationActor? = nil) throws {
        self.method = method
        let data = try JSONEncoder().encode(params)
        self.params = String(data: data, encoding: .utf8) ?? "{}"
        self.actor = actor
    }

    /// Returns a copy carrying `actor`, leaving an already-declared identity
    /// alone. Clients stamp their own identity at their single encode
    /// chokepoint rather than at every call site.
    public func stamping(actor: ActuationActor?) -> RPCRequest {
        guard self.actor == nil, let actor else { return self }
        return RPCRequest(method: method, params: params, actor: actor)
    }

    /// Decode the params JSON string into Data for JSONDecoder consumption.
    public var paramsData: Data {
        Data(params.utf8)
    }
}

/// RPC response with success flag, optional raw JSON result, and optional error message.
/// The caller decodes the result based on what it expects for the method it called.
/// Result is stored as a JSON string so the wire format is human-readable (not base64).
public struct RPCResponse: Codable, Sendable {
    public let success: Bool
    public let result: String?
    public let error: String?
    /// Machine-readable code carried alongside `error`'s human string,
    /// so the app can branch on a specific failure without matching message text.
    /// Optional on the wire — nil for errors that carry no code.
    public let errorCode: String?

    /// `errorCode` as an `RPCErrorCode`. A value this build does not know
    /// counts as none, so a newer peer's code reads as an uncoded refusal.
    public var knownErrorCode: RPCErrorCode? {
        errorCode.flatMap(RPCErrorCode.init(rawValue:))
    }

    public init<R: Encodable>(result: R) throws {
        self.success = true
        let data = try JSONEncoder().encode(result)
        self.result = String(data: data, encoding: .utf8)
        self.error = nil
        self.errorCode = nil
    }

    public init(error: String, code: String? = nil) {
        self.success = false
        self.result = nil
        self.error = error
        self.errorCode = code
    }

    /// Convenience for success responses with no meaningful result payload.
    public static func ok() -> RPCResponse {
        RPCResponse(successWithNoResult: ())
    }

    private init(successWithNoResult: Void) {
        self.success = true
        self.result = nil
        self.error = nil
        self.errorCode = nil
    }

    /// Decode the result payload into the expected type.
    public func decodeResult<R: Decodable>(_ type: R.Type) throws -> R {
        guard let resultString = result else {
            throw RPCError.noResultData
        }
        let data = Data(resultString.utf8)
        return try JSONDecoder().decode(type, from: data)
    }
}

public enum RPCError: LocalizedError, Sendable {
    case noResultData

    public var errorDescription: String? {
        switch self {
        case .noResultData:
            return "RPC response carried no result payload to decode"
        }
    }
}

/// Machine-readable code carried alongside `RPCResponse.error`'s human string,
/// so the app can branch on a specific failure (e.g. offer a fallback) without
/// matching message text. Optional on the wire — nil for errors that carry no code.
///
/// A code goes only on a refusal whose text holds no words a remote provider
/// wrote (its error messages or output). The text is TBD's fixed words, which
/// may name things TBD keeps, such as a worktree or a registered provider, or
/// the caller's own text quoted back to it. A refusal that quotes a provider
/// carries no code. So a client may show the text of a refusal that carries a
/// code. The one exception is `answerDoesNotFit`, whose text can name a
/// question a remote provider wrote, so a client must not show it on the
/// phone. A remote provider's own refusal of an answer carries no code.
/// Design: `docs/specs/2026-11-11-structured-refusal-codes-design.md`.
public enum RPCErrorCode: String, Sendable {
    /// A parked terminal's pinned model profile no longer resolves; the wake was
    /// refused. The app offers a default-account fallback retry
    /// (`TerminalWakeParams.fallbackToDefaultProfile`).
    case profileMissing
    /// A `terminal.delete` with `respectActivityRails` was refused because the
    /// terminal is mid-turn or holding a permission prompt AND its window is
    /// still alive. The CLI maps this to exit 2; `--force` drops the rails.
    case terminalBusy
    /// A `terminal.delete` with `respectActivityRails` was refused because the
    /// app's own composer holds an unsent draft for the terminal, which the
    /// close would discard. The CLI maps this to exit 2, like `terminalBusy`;
    /// `--force` drops the rails.
    case terminalHasComposerDraft
    /// A `terminal.wake` was aimed at a row TBD believes is awake whose pane
    /// positively disagrees — it is gone, its process exited, or it answers
    /// with another terminal's id. Reported as an error rather than the benign
    /// `woken: false` no-op, because there is no live session behind the row:
    /// the caller's `prompt` went nowhere and the terminal needs recovery.
    case terminalSessionGone
    /// A request was refused over the tmux transport, which TBD no longer
    /// starts sessions on, shows, sends to or stops: the row is still on it,
    /// or the session the request would start may still be running in a tmux
    /// server. Nothing was changed. Three cases, and the text says what to do
    /// in each:
    ///
    /// - **The row's session may still be running in tmux** – a tmux server
    ///   an earlier build started can outlive `tbd update`. Any request that
    ///   would reach the session is refused with `tmux -L <server>
    ///   kill-server`, which ends it, followed by `tbd terminal migrate <id>`:
    ///   a view, a send, a wake, a park (`terminal.hibernate` or
    ///   `terminal.suspend`), a recreate, a move, or an account switch of a
    ///   row whose park is still in flight.
    /// - **Nothing of the row runs in tmux any more** – a parked row, or one
    ///   whose window is gone. A request that would start or replace its
    ///   process (a wake, a window recreate, an in-place account switch, a
    ///   send) names `tbd terminal migrate <id>` to move the row to the pty
    ///   holder, or, for a tab no migration can move, says to close it and
    ///   open a new one.
    /// - **A session the request would start may still be running in a tmux
    ///   server** – a tmux row carries it, a tab TBD closed on tmux carried
    ///   it, or a revived worktree's tabs ran in that server. Any start of it
    ///   is refused, on whatever transport its row is, holder rows included:
    ///   a revive, a History pane resume, a Closed Terminals reopen, a wake.
    ///   The text names `tmux -L <server> kill-server` (or a restart), then
    ///   says to try the same request again.
    ///
    /// In none of them does repeating the request change the answer until the
    /// step the text names has been taken, so the app offers no retry button.
    case terminalOnTmux
    /// An agent start or wake was held by the user's start-admission command
    /// (`~/tbd/hooks/start-admission`). The message is the command's reason.
    /// Nothing was started and nothing is queued: the caller asks again when
    /// it chooses to. `tbd` prints `held: <reason>` and exits 75.
    case startHeld
    /// A remote lane's `worktree.archive` was refused by one of the three
    /// guards `force` lifts: the agent is working, the provider reports a
    /// dirty checkout, or the provider's inventory is stale. The message states
    /// the fact alone; the CLI appends the `--force` hint and the app offers
    /// "Archive anyway". A refusal no retry gets past carries no code.
    case remoteLaneArchiveGuarded
    /// A local worktree's `worktree.archive` was refused because its folder
    /// holds uncommitted changes (tracked edits, or untracked files that are
    /// not ignored), or because `git status` could not show it clean. The
    /// daemon refused before changing anything, because archiving deletes the
    /// folder and a revive restores only what is committed on the branch. The
    /// message states the fact alone; the CLI appends its `--force` hint and
    /// the app offers to archive anyway with
    /// `WorktreeArchiveParams.discardUncommittedChanges`.
    case worktreeArchiveUncommitted

    // MARK: Remote gates

    /// A remote verb was refused because remote backends are off
    /// (`remote_backends_enabled`), or the daemon started without them:
    /// "remote backends disabled".
    case remoteBackendsOff
    /// A remote verb aimed at the compiled cloud provider was refused because
    /// `claude_cloud_enabled` is off: "claude cloud sessions disabled".
    case claudeCloudOff

    // MARK: The phone message rule

    /// A paired phone's message was refused because it is blank: empty, or
    /// only whitespace and invisible format characters.
    case messageEmpty
    /// A paired phone's message, or a value of its remote create form, was
    /// refused because it holds a control character.
    case messageControlCharacter

    // MARK: Creating a remote session

    /// A phone's remote session create was refused because its form's
    /// `prompt` value is there and is not a string.
    case remotePromptNotText
    /// A phone's remote session create was refused because its form could not
    /// be written out again around its first message.
    case remoteFormNotWritable

    // MARK: A remote session's state

    /// A message or an answer to a remote session was refused because the
    /// session has exited, or its provider stopped reporting it.
    case remoteSessionExited
    /// A message to a remote session was refused because its agent is waiting
    /// on a prompt. The text says where to answer it: in the terminal, or on
    /// the card in the transcript.
    case remoteSessionWaitingInput
    /// A remote session's transcript sync or earlier history load was refused
    /// because the session is dismissed, so its transcript is no longer kept.
    case remoteSessionDismissed
    /// A remote session's transcript sync or earlier history load was refused
    /// because the session was removed while it ran, so the page it fetched
    /// was dropped.
    case remoteSessionRemoved

    // MARK: Remote transcript history

    /// Loading a remote session's earlier transcript history was refused
    /// because it is turned off (`remote_transcript_live_sync_enabled`).
    case loadEarlierOff
    /// Loading a remote session's earlier transcript history was refused
    /// because there is no earlier history to load.
    case nothingEarlier

    // MARK: Answering a prompt

    /// A remote answer was refused because TBD holds no mirror row for the
    /// session, so there is no prompt to match the answer against.
    case promptNotMirrored
    /// An answer, local or remote, was refused because it does not fit the
    /// prompt (`PromptAnswerValidation`): its kind does not match, a question
    /// has no answer, it names a question the prompt does not have, or it asks
    /// for "allow always" when the prompt offered no suggestions. A retry
    /// cannot change it.
    ///
    /// The one code whose text TBD did not wholly write: for a remote
    /// session, the text can name a question the provider wrote. A client
    /// that must not show a provider's words shows its own sentence for it.
    /// A remote provider's own refusal of an answer carries no code.
    case answerDoesNotFit
    /// An answer was refused because the setting for answering prompts from
    /// the transcript (`transcript_prompt_answer_enabled`) is off. A retry
    /// cannot change it.
    case promptAnswerOff
    /// An answer was refused because TBD could not read the setting for
    /// answering prompts from the transcript. A later read can succeed.
    case promptAnswerSettingUnread
}

// MARK: - RPC Method Names

public enum RPCMethod {
    public static let repoAdd = "repo.add"
    public static let repoRemove = "repo.remove"
    public static let repoList = "repo.list"
    public static let worktreeCreate = "worktree.create"
    public static let worktreeList = "worktree.list"
    /// Why a recent `worktree.create` failed, for a client that saw its row
    /// disappear. Read-only; answers from an in-memory record the daemon keeps
    /// of its last few failures, so a restart forgets them.
    public static let worktreeCreateFailure = "worktree.createFailure"
    public static let worktreeArchive = "worktree.archive"
    public static let worktreeRerunPreSession = "worktree.rerunPreSession"
    public static let worktreeRevive = "worktree.revive"
    public static let worktreeReviveConversationFresh = "worktree.reviveConversationFresh"
    public static let worktreeAdopt = "worktree.adopt"
    public static let worktreeRename = "worktree.rename"
    public static let worktreeReorder = "worktree.reorder"
    public static let worktreeMove = "worktree.move"
    /// Move several worktrees to one destination group in one transaction, all
    /// or nothing. The sidebar's drop path; `worktree.move` stays for
    /// `tbd worktree reparent`.
    public static let worktreeMoveMany = "worktree.moveMany"
    public static let worktreeForget = "worktree.forget"
    public static let terminalCreate = "terminal.create"
    /// A distinct method so an older daemon cannot silently ignore the new
    /// codexHome field and launch an unguarded terminal instead.
    public static let terminalCreateGuardedCodex = "terminal.createGuardedCodex"
    public static let terminalContinueInCodex = "terminal.continueInCodex"
    public static let terminalList = "terminal.list"
    public static let terminalSend = "terminal.send"
    public static let terminalFocus = "terminal.focus"
    public static let terminalDelete = "terminal.delete"
    public static let terminalSetPin = "terminal.setPin"
    public static let notify = "notify"
    public static let daemonStatus = "daemon.status"
    /// Run one update check synchronously and answer with the fresh
    /// `UpdateStatus`. The explicit gesture behind `tbd version --check` and
    /// the app's "Check for Updates…" item; it runs whatever `update_mode`
    /// says, because that flag gates the timer and the launch rather than a
    /// question the user just asked. Read-only: one `git ls-remote`.
    public static let daemonCheckForUpdate = "daemon.checkForUpdate"
    public static let stateSubscribe = "state.subscribe"
    public static let resolvePath = "resolve.path"
    public static let notificationsList = "notifications.list"
    public static let notificationsMarkRead = "notifications.markRead"
    public static let prList     = "pr.list"
    public static let prRefresh  = "pr.refresh"
    public static let prBindings = "pr.bindings"
    public static let prBindingsAll = "pr.bindingsAll"
    public static let prAttach   = "pr.attach"
    public static let prDetach   = "pr.detach"
    public static let cleanup = "cleanup"
    public static let claudeSetSpawnPreferences = "claude.setSpawnPreferences"
    public static let claudeRateLimitDetected = "claude.rateLimitDetected"
    public static let claudeTransientApiErrorDetected = "claude.transientApiErrorDetected"
    public static let claudeFableCreditsOut = "claude.fableCreditsOut"
    public static let terminalSuspend = "terminal.suspend"
    public static let terminalResume = "terminal.resume"
    public static let worktreeSuspend = "worktree.suspend"
    public static let worktreeResume = "worktree.resume"
    public static let attachRequest = "attach.request"
    public static let attachReady = "attach.ready"
    public static let paneDetach = "pane.detach"
    public static let paneResize = "pane.resize"
    /// The holder viewer-claim sweep: the app names the terminals it holds a
    /// descriptor for, and the daemon takes back that app's viewer claims on
    /// every other session — or, while `holder_claim_reconcile_enabled` is off,
    /// only reports what it would take back. Design:
    /// docs/specs/2026-10-25-holder-claim-reconcile-design.md.
    public static let holderReconcileClaims = "holder.reconcileClaims"
    public static let daemonCapabilities = "daemon.capabilities"
    public static let terminalRecreateWindow = "terminal.recreateWindow"
    public static let noteCreate = "note.create"
    public static let noteGet = "note.get"
    public static let noteUpdate = "note.update"
    public static let noteDelete = "note.delete"
    public static let noteList = "note.list"
    public static let terminalHistoryList = "terminalHistory.list"
    public static let terminalHistoryRevive = "terminalHistory.revive"
    public static let terminalOutput = "terminal.output"
    public static let terminalConversation = "terminal.conversation"
    public static let terminalTranscript = "terminal.transcript"
    public static let terminalTranscriptItemFullBody = "terminal.transcriptItemFullBody"
    public static let repoUpdateInstructions = "repo.updateInstructions"
    public static let modelProfileList = "modelProfile.list"
    public static let modelProfileAdd = "modelProfile.add"
    public static let modelProfileDelete = "modelProfile.delete"
    public static let modelProfileRename = "modelProfile.rename"
    public static let modelProfileUpdateEndpoint = "modelProfile.updateEndpoint"
    public static let modelProfileUpdateToken = "modelProfile.updateToken"
    public static let modelProfileUpdateBedrock = "modelProfile.updateBedrock"
    public static let modelProfileSetGlobalDefault = "modelProfile.setGlobalDefault"
    public static let modelProfileSetPrimaryAgentPreference = "modelProfile.setPrimaryAgentPreference"
    public static let codexUsageFetch = "codex.usage.fetch"
    public static let modelProfileSetRepoOverride = "modelProfile.setRepoOverride"
    public static let modelProfileReorder = "modelProfile.reorder"
    public static let modelProfileFetchUsage = "modelProfile.fetchUsage"
    public static let modelProfileUsageRefresh = "modelProfile.usageRefresh"
    public static let modelProfileHealthCheck = "modelProfile.healthCheck"
    public static let modelProfilePrepareConfigDir = "modelProfile.prepareConfigDir"
    public static let modelProfileExecEnvironment = "modelProfile.execEnvironment"
    public static let modelProfileFableCheck = "modelProfile.fableCheck"
    public static let terminalSwapProfile = "terminal.swapProfile"
    public static let terminalMigrateTransport = "terminal.migrateTransport"
    public static let terminalSessionEvent = "terminal.sessionEvent"
    public static let terminalSessionEnded = "terminal.sessionEnded"
    /// Sent by `tbd hooks session-title` from Claude's `UserPromptSubmit`
    /// hook: asks for the title the session should take, when it has changed
    /// since the session was last given one.
    public static let terminalSessionTitle = "terminal.sessionTitle"
    public static let terminalAskUserQuestionPending = "terminal.askUserQuestionPending"
    public static let terminalAskUserQuestionCleared = "terminal.askUserQuestionCleared"
    public static let terminalAskUserQuestionSatisfied = "terminal.askUserQuestionSatisfied"
    /// The app forwards a raw Program Status Protocol (OSC 7501) report it
    /// read off a holder pty while attached. Always answers ok: a report the
    /// daemon rejects is debug-logged and the app must not retry.
    public static let terminalProgramStatusReport = "terminal.programStatusReport"
    /// Every terminal's current program-status snapshot (main entry and task
    /// entries).
    public static let terminalProgramStatusList = "terminal.programStatusList"
    /// `prompt.answer` – the app answers a local prompt
    /// (`docs/specs/2026-10-20-mod-channel-prompt-answer-design.md`).
    public static let promptAnswer = "prompt.answer"
    public static let appSetForegroundState = "app.setForegroundState"
    /// `app.setComposerDrafts` – the app reports which terminals hold an unsent
    /// draft in its composer. The whole set, every time.
    public static let appSetComposerDrafts = "app.setComposerDrafts"
    public static let repoRelocate = "repo.relocate"
    public static let repoRename = "repo.rename"
    public static let repoSetHidden = "repo.setHidden"
    public static let repoSetExpanded = "repo.setExpanded"
    /// `repo.setRegistryRemoteHidden` – sets whether the repo's lists, the
    /// Mac sidebar and the phone's Sessions list, hide registry-provider
    /// sessions (`Repo.registryRemoteHidden`).
    public static let repoSetRegistryRemoteHidden = "repo.setRegistryRemoteHidden"
    public static let sessionList = "session.list"
    public static let sessionResume = "session.resume"
    public static let sessionMessages = "session.messages"
    public static let sessionStates = "session.states"
    public static let setMainAreaSize = "app.setMainAreaSize"
    public static let daemonLegacyHooksStatus = "daemon.legacyHooksStatus"
    public static let daemonRemoveLegacyGlobalHooks = "daemon.removeLegacyGlobalHooks"
    public static let tabSetLabel = "tab.setLabel"
    public static let tabSetOrder = "tab.setOrder"
    public static let tabList     = "tab.list"
    public static let worktreeSetActiveTab = "worktree.setActiveTab"
    public static let repoListBranches = "repo.listBranches"
    public static let repoListOpenPRs = "repo.listOpenPRs"
    public static let configSetEnvOverrides       = "config.setEnvOverrides"
    public static let repoSetEnvOverrides         = "repo.setEnvOverrides"
    public static let configSetRemoteCreateDefaults = "config.setRemoteCreateDefaults"
    public static let repoSetRemoteCreateDefaults   = "repo.setRemoteCreateDefaults"
    public static let modelProfileSetEnvOverrides = "modelProfile.setEnvOverrides"
    public static let worktreeSetAutoArchive = "worktree.setAutoArchive"
    public static let worktreeSetAutoHibernate = "worktree.setAutoHibernate"
    public static let worktreeSetPin = "worktree.setPin"
    public static let worktreeReorderPins = "worktree.reorderPins"
    public static let configGet = "config.get"
    public static let configSetAutoArchiveOnMergeDefault = "config.setAutoArchiveOnMergeDefault"
    public static let configSetAutoHibernateOnMergeDefault = "config.setAutoHibernateOnMergeDefault"
    public static let configSetAutoResumeOnLimitReset = "config.setAutoResumeOnLimitReset"
    public static let configSetAutoResumeOnApiError = "config.setAutoResumeOnApiError"
    public static let configSetScratchInstructions = "config.setScratchInstructions"
    public static let configSetScratchRenamePrompt = "config.setScratchRenamePrompt"
    public static let configSetScratchProfileOverride = "config.setScratchProfileOverride"
    public static let terminalHibernate = "terminal.hibernate"
    public static let terminalWake = "terminal.wake"
    public static let terminalCompletions = "terminal.completions"
    public static let terminalSetKeepWarm = "terminal.setKeepWarm"
    public static let configSetAutoHibernate = "config.setAutoHibernate"
    public static let scratchCreate = "scratch.create"
    public static let scratchDelete = "scratch.delete"
    public static let scratchPromote = "scratch.promote"
    public static let scratchArchive = "scratch.archive"
    public static let scratchRevive = "scratch.revive"
    public static let terminalCancelScheduledResume = "terminal.cancelScheduledResume"
    public static let configSetDeliveryVerification = "config.setDeliveryVerification"
    public static let configSetQueuedPrompt = "config.setQueuedPrompt"
    /// The session restore gate (`session_restore_enabled`). Read at the start
    /// of the restore pass and before each later batch, so turning it off stops
    /// a running pass. Reading needs no method of its own: `config.get` and
    /// `daemon.capabilities` carry the resolved value.
    public static let configSetSessionRestore = "config.setSessionRestore"
    public static let configSetClaudeCloud = "config.setClaudeCloud"
    public static let worktreeSetPendingPrompt = "worktree.setPendingPrompt"
    public static let configSetAutoCloseSetup = "config.setAutoCloseSetup"
    public static let configSetAutoTrustWorktrees = "config.setAutoTrustWorktrees"
    /// Whether every Claude command TBD builds carries `--chrome`
    /// (`claude_chrome_enabled`, default ON). Read when each spawn path builds
    /// its command, so a change applies at the next start or resume. Reading
    /// needs no method of its own: `config.get` and `daemon.capabilities`
    /// carry the resolved value.
    public static let configSetClaudeChromeEnabled = "config.setClaudeChromeEnabled"
    /// Whether Claude launches with `--dangerously-skip-permissions`
    /// (`claude_skip_permissions_enabled`, default ON). Every Claude spawn
    /// path reads it when it builds the command. Reading needs no method of
    /// its own: `config.get` and `daemon.capabilities` carry the resolved value.
    public static let configSetClaudeSkipPermissionsEnabled = "config.setClaudeSkipPermissionsEnabled"
    /// Whether a Claude session resumed under another account continues
    /// without Claude Code's account dialog
    /// (`claude_cross_account_resume_enabled`, default ON). Every Claude spawn
    /// path reads it when it builds the session's environment. Reading needs no
    /// method of its own: `config.get` and `daemon.capabilities` carry the
    /// resolved value.
    public static let configSetClaudeCrossAccountResumeEnabled = "config.setClaudeCrossAccountResumeEnabled"
    public static let gcList = "gc.list"
    public static let gcRestore = "gc.restore"
    public static let gcSweepNow = "gc.sweepNow"
    public static let configSetGCEnabled = "config.setGCEnabled"
    public static let configSetGCProfileDirsEnabled = "config.setGCProfileDirsEnabled"
    public static let configSetGCOrphanProcessesEnabled = "config.setGCOrphanProcessesEnabled"
    public static let configSetGCHangStacksEnabled = "config.setGCHangStacksEnabled"
    /// The retained-transcript GC gate (`gc_retained_transcripts_enabled`) —
    /// the soak switch on the `OrphanGC` leg that unlinks retained transcripts
    /// nobody references and drops receipts whose expiry has passed. Reading
    /// needs no method of its own: `config.get` already carries the resolved
    /// value.
    public static let configSetGCRetainedTranscriptsEnabled =
        "config.setGCRetainedTranscriptsEnabled"
    /// The remote-delete gate (`remote_delete_enabled`) — the feature's only
    /// opt-in, and the supported way to turn the soak on. Reading needs no
    /// method of its own: `config.get` already carries the resolved value.
    public static let configSetRemoteDeleteEnabled = "config.setRemoteDeleteEnabled"
    /// The profile balancing gate (`profile_balancing_enabled`), the launch
    /// policy's soak switch (design 2026-09-05 §6). Reading needs no method of
    /// its own: `config.get` already carries the resolved value, as does
    /// `daemon.capabilities`.
    public static let configSetProfileBalancingEnabled = "config.setProfileBalancingEnabled"
    /// Balancing's usage ceiling (`profile_balancing_usage_ceiling_percent`):
    /// the percent of any window at or above which an account counts as full
    /// (design 2026-09-05 §5). Nil restores the shipped default.
    public static let configSetProfileBalancingUsageCeiling = "config.setProfileBalancingUsageCeiling"
    /// Balancing's maximum reading age
    /// (`profile_balancing_max_reading_age_seconds`). Nil restores each
    /// credential kind's own window.
    public static let configSetProfileBalancingMaxReadingAge = "config.setProfileBalancingMaxReadingAge"
    /// The schedule-based PR polling gate (`pr_poll_schedule_enabled`). Takes
    /// effect at once: the daemon stops the running PR driver and starts the
    /// other. Reading needs no method of its own: `config.get` and
    /// `daemon.capabilities` carry the resolved value.
    public static let configSetPRPollScheduleEnabled = "config.setPRPollScheduleEnabled"
    /// The transcript prompt-answer gate (`transcript_prompt_answer_enabled`).
    /// Hook changes reach a session on its next start. Reading needs no method
    /// of its own: `config.get` and `daemon.capabilities` carry the resolved value.
    public static let configSetTranscriptPromptAnswerEnabled = "config.setTranscriptPromptAnswerEnabled"
    /// The composer draft gate (`composer_draft_enabled`): whether Claude
    /// sessions started from now on save the unsent text in their prompt box
    /// through the session mod. Reading needs no method of its own:
    /// `config.get` and `daemon.capabilities` carry the resolved value.
    public static let configSetComposerDraftEnabled = "config.setComposerDraftEnabled"
    /// The the agent background priority command (`agent_background_enabled`). Reading needs no method of its
    /// own: `config.get` and `daemon.capabilities` carry the resolved value.
    public static let configSetAgentBackgroundEnabled = "config.setAgentBackgroundEnabled"
    /// The start admission gate (`start_admission_enabled`). Reading needs no method of its
    /// own: `config.get` and `daemon.capabilities` carry the resolved value.
    public static let configSetStartAdmissionEnabled = "config.setStartAdmissionEnabled"
    /// The holder viewer-claim reconcile gate (`holder_claim_reconcile_enabled`):
    /// whether `holder.reconcileClaims` takes claims back or only reports what it
    /// would take back. Reading needs no method of its own: `config.get` and
    /// `daemon.capabilities` carry the resolved value.
    public static let configSetHolderClaimReconcileEnabled = "config.setHolderClaimReconcileEnabled"
    /// Turns agent background priority on (with a lease), off, or reports it.
    /// Not an actuation row: it changes no session's input, pty or lifecycle,
    /// and its effect lives in `agent-background.json`. Design:
    /// docs/specs/2026-10-21-agent-start-admission-design.md, "Background priority".
    public static let agentsBackground = "agents.background"
    /// The session usage gate (`session_mod_usage_enabled`): whether Claude
    /// sessions started from now on record their context window, rate limits
    /// and cost through the session mod. Reading needs no method of its own:
    /// `config.get` and `daemon.capabilities` carry the resolved value.
    public static let configSetSessionModUsageEnabled = "config.setSessionModUsageEnabled"
    /// The live remote transcript sync gate
    /// (`remote_transcript_live_sync_enabled`). Takes effect on the next sync —
    /// the daemon reads it fresh at every decision — and turning it off drops
    /// background sync's queue. Reading needs no method of its own:
    /// `config.get` and `daemon.capabilities` carry the resolved value.
    public static let configSetRemoteTranscriptLiveSyncEnabled =
        "config.setRemoteTranscriptLiveSyncEnabled"
    /// The clone-backed worktree checkout gate (`clone_checkout_enabled`).
    /// Read on every worktree create, so it takes effect at the next one.
    /// Reading needs no method of its own: `config.get` carries the resolved
    /// value.
    public static let configSetCloneCheckoutEnabled = "config.setCloneCheckoutEnabled"
    /// The daemon-launch-helper gate (`daemon_launch_helper_enabled`). Read when
    /// a launcher starts a daemon, so it takes effect at the next daemon launch
    /// and never moves a running daemon. Reading needs no method of its own:
    /// `config.get` carries the resolved value.
    public static let configSetDaemonLaunchHelperEnabled = "config.setDaemonLaunchHelperEnabled"
    /// Per-profile opt-out from the balancing pool. Reading needs no method of
    /// its own: the opt-out is already carried in `model.profiles` as
    /// `ModelProfile.poolOptOut`.
    public static let modelProfileSetPoolOptOut = "modelProfile.setPoolOptOut"
    public static let remoteProviders = "remote.providers"
    public static let remoteSessions = "remote.sessions"
    public static let remoteCreate = "remote.create"
    public static let remoteStop = "remote.stop"
    public static let remoteArchive = "remote.archive"
    public static let remoteUnarchive = "remote.unarchive"
    public static let remoteSend = "remote.send"
    public static let remoteLog = "remote.log"
    public static let remoteRename = "remote.rename"
    public static let remoteDismiss = "remote.dismiss"
    /// The transcript exchange (`docs/remote-provider-contract.md` §
    /// `transcript retain <id>` / `transcript import`, § `transcript recall
    /// <key>`). All three are
    /// non-destructive and gated by their capabilities alone — no feature flag
    /// stands in front of them.
    public static let remoteRetain = "remote.retain"
    public static let remoteImport = "remote.import"
    public static let remoteRecall = "remote.recall"
    /// The live transcript of a session the provider still has
    /// (`docs/remote-provider-contract.md` § `transcript read <id>`). A sibling
    /// of the exchange verbs rather than one of them: `transcript recall` reads an immutable
    /// blob out of the provider's store by key, this reads a growing
    /// conversation out of a live session by id, and the contract keeps the two
    /// capabilities separate so `transcript.read` never becomes ambiguous about
    /// which of the two a provider implements.
    public static let remoteTranscript = "remote.transcript"
    /// Brings a session's local transcript cache
    /// (`~/tbd/remote-transcripts/<provider>/<sessionID>/`) up to date through
    /// `transcript read --since`, and says where it is. The app tails the file;
    /// the daemon runs no timers of its own for transcripts. Refused unless the
    /// provider declares `transcript.read`. Design:
    /// `docs/specs/2026-09-25-remote-session-transcript-design.md`.
    public static let remoteTranscriptSync = "remote.transcriptSync"
    /// Prepends one page of earlier history to a session's transcript cache
    /// through `transcript read <id> --before <cursor> --tail 12`, on the
    /// session's lane. Refused while `remote_transcript_live_sync_enabled` is
    /// off, unless the provider declares `transcript.tail`, for a dismissed
    /// session, and when the cache holds no `before`. The result is a
    /// `RemoteTranscriptLoadEarlierResult`.
    public static let remoteTranscriptLoadEarlier = "remote.transcriptLoadEarlier"
    /// Submits a message to a remote session through `send <id> --submit`, the
    /// provider pasting it and pressing Enter. Distinct from `remote.send`,
    /// which delivers raw keystrokes. Refused unless the provider declares
    /// `send-submit`.
    public static let remoteSendMessage = "remote.sendMessage"
    /// Answers a remote session's pending prompt through the provider's
    /// `answer <session_id> <prompt_id>` verb, the answer payload on stdin.
    /// Refused unless the provider declares `answer`, or while
    /// `config.transcriptPromptAnswerEnabled` is off.
    public static let remoteAnswer = "remote.answer"
    /// Lists the receipts TBD holds. Deliberately absent from
    /// `providerNamedRemoteMethods` below: it invokes no provider verb, and its
    /// `provider` field is an optional *filter* rather than an address, so
    /// there is nothing for the cloud gate to refuse and no provider name to
    /// refuse it by.
    public static let remoteRetainedList = "remote.retainedList"
    /// Destroys a provider-hosted session outright
    /// (`docs/remote-provider-contract.md` § `delete <id> [--retain]`).
    /// The one `remote.*` verb behind a feature flag of its own
    /// (`config.remoteDeleteEnabled`), because it is the one whose effect no
    /// reconciler on this machine can undo.
    public static let remoteDelete = "remote.delete"
    public static let remoteSetPin = "remote.setPin"
    public static let remoteReportAttachExit = "remote.reportAttachExit"
    /// Asks the app to kill a session's local `attach` child and re-exec it.
    /// The daemon never owns that child — the app spawns it on its own pty —
    /// so this only broadcasts `.remoteSessionReconnectRequested`; whether a
    /// pane exists to reconnect is known only to the app.
    public static let remoteReconnect = "remote.reconnect"

    /// Every `remote.*` verb addressed by a `provider` field in its params (or,
    /// for the two worktree-addressed retirement routes, by the worktree's
    /// bound `location`) — as opposed to `remoteProviders`/`remoteSessions`,
    /// which enumerate across every provider and take none.
    ///
    /// This is the single list the daemon's cloud gate (`RPCRouter.cloudGate`)
    /// must cover and `ClaudeCloudGateTests` asserts against, so the two
    /// cannot independently go stale against each other the way they did
    /// before `remote.archive`/`remote.unarchive` were found ungated — the
    /// test's list had quietly come to describe the bug instead of the
    /// contract. It is still a hand-maintained array, not something the
    /// compiler enforces: `RPCMethod` is a namespace of static string
    /// constants, not a `CaseIterable` enum, so nothing stops a new
    /// `remote.*` case from being added to `RPCRouter.handle`'s switch
    /// without a matching entry here. Add any new provider-named `remote.*`
    /// method to this array in the same commit that adds its RPC case.
    public static let providerNamedRemoteMethods: [String] = [
        remoteCreate, remoteStop, remoteArchive, remoteUnarchive,
        remoteSend, remoteLog, remoteRename, remoteDismiss,
        remoteRetain, remoteImport, remoteRecall, remoteTranscript, remoteDelete,
        remoteSetPin, remoteReportAttachExit, remoteReconnect,
        remoteTranscriptSync, remoteSendMessage, remoteAnswer, remoteTranscriptLoadEarlier,
    ]

    public static let configSetRemoteBackends = "config.setRemoteBackends"
    /// The transcript-streaming gate (`transcript_streaming_enabled`) — whether
    /// the transcript renders a provisional assistant row while the model
    /// streams. Reading needs no method of its own: `config.get` carries the
    /// resolved value and `daemon.capabilities` carries it too.
    public static let configSetTranscriptStreamingEnabled =
        "config.setTranscriptStreamingEnabled"
    /// The update mode (`update_mode`) — `off`, `check` or `auto`. The one
    /// policy the daemon holds about updating itself. Reading needs no method
    /// of its own: `config.get` and `daemon.capabilities` both carry the
    /// resolved value.
    public static let configSetUpdateMode = "config.setUpdateMode"
    /// Everything TBD knows about the peer-messaging bridge, for `tbd peer list`.
    /// Read-only and unaddressed: it takes no params and never actuates.
    public static let peerStatus = "peer.status"
    public static let panelGet = "panel.get"
    public static let panelApply = "panel.apply"
    /// Every workspace tab of a worktree, sent by the app on connect and on
    /// each tab create, close, reorder or relabel; imports, re-parents,
    /// updates and deletes surfaces to match (panel tabs spec, "Tab sync").
    public static let panelSyncTabs = "panel.syncTabs"
}

// MARK: - Branch Listing

/// Codable mirror of `BranchRef` for the `repo.listBranches` RPC.
public struct BranchInfo: Codable, Sendable, Equatable, Identifiable {
    public let name: String
    public let localName: String
    public let isRemote: Bool

    public var id: String { name }

    public init(name: String, localName: String, isRemote: Bool) {
        self.name = name
        self.localName = localName
        self.isRemote = isRemote
    }
}

public struct RepoListBranchesParams: Codable, Sendable {
    public let repoID: UUID
    public init(repoID: UUID) { self.repoID = repoID }
}

public struct RepoListBranchesResult: Codable, Sendable {
    public let branches: [BranchInfo]
    public init(branches: [BranchInfo]) { self.branches = branches }
}

// MARK: - Open PR Listing

/// One open PR on a repo, for the `repo.listOpenPRs` RPC (branch picker).
public struct OpenPRInfo: Codable, Sendable, Equatable, Identifiable {
    public let number: Int
    public let title: String
    public let headRefName: String
    public let headOwner: String        // headRepositoryOwner.login; "" if absent
    public let isCrossRepository: Bool
    public let isDraft: Bool
    public var id: Int { number }

    public init(number: Int, title: String, headRefName: String, headOwner: String,
                isCrossRepository: Bool, isDraft: Bool) {
        self.number = number
        self.title = title
        self.headRefName = headRefName
        self.headOwner = headOwner
        self.isCrossRepository = isCrossRepository
        self.isDraft = isDraft
    }
}

public struct RepoListOpenPRsParams: Codable, Sendable {
    public let repoID: UUID
    public init(repoID: UUID) { self.repoID = repoID }
}

public struct RepoListOpenPRsResult: Codable, Sendable {
    public let prs: [OpenPRInfo]
    public init(prs: [OpenPRInfo]) { self.prs = prs }
}

// MARK: - Legacy Hook Detection / Removal

/// One detected legacy entry — surfaced to the user so they know what TBD
/// proposes to remove (or, for repo-level entries, what they can edit
/// themselves).
public struct LegacyHookEntry: Codable, Sendable, Equatable {
    /// "Stop", "SessionStart", etc. — the matcher event name.
    public let event: String
    /// Captured `command` string from the matched entry (truncated upstream
    /// if needed so the dialog stays readable).
    public let command: String
    public init(event: String, command: String) {
        self.event = event
        self.command = command
    }
}

public struct LegacyHooksStatusResult: Codable, Sendable {
    public let globalEntries: [LegacyHookEntry]
    /// Repo-level entries keyed by repo settings.json path. Surfaced
    /// informationally; TBD never auto-modifies repo files.
    public let repoEntries: [String: [LegacyHookEntry]]
    public init(globalEntries: [LegacyHookEntry], repoEntries: [String: [LegacyHookEntry]]) {
        self.globalEntries = globalEntries
        self.repoEntries = repoEntries
    }
}

public struct RemoveLegacyGlobalHooksResult: Codable, Sendable {
    public let removedCount: Int
    public let backupPath: String?
    public init(removedCount: Int, backupPath: String?) {
        self.removedCount = removedCount
        self.backupPath = backupPath
    }
}

// MARK: - Main Area Size

public struct SetMainAreaSizeParams: Codable, Sendable {
    public let cols: Int
    public let rows: Int
    public init(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
    }
}

public struct AppSetForegroundStateParams: Codable, Sendable {
    public let isForeground: Bool
    public init(isForeground: Bool) { self.isForeground = isForeground }
}

/// Params for `app.setComposerDrafts`: every terminal whose composer draft in
/// the app is non-empty right now. A replacement, not a delta, so a report the
/// daemon missed is corrected by the next one.
public struct AppSetComposerDraftsParams: Codable, Sendable {
    public let terminalIDs: [UUID]
    public init(terminalIDs: [UUID]) { self.terminalIDs = terminalIDs }
}

// MARK: - Terminal Swap Profile

/// How `terminal.swapProfile` reshapes the session.
///
/// - `inPlace`: same-tab account switch — the daemon replaces the session's
///   process with `claude --resume <id>` under the new profile and updates the
///   EXISTING terminal row. One tab, no new row, same session id. This is the
///   "Switch account" action. How the replacement happens is the transport's
///   business: a tmux row is respawned inside its own window and the attached
///   viewer keeps painting throughout, while a holder row is parked and woken
///   — a visible blink for the second or two its polite shutdown takes,
///   because a holder's pty dies with its child. A PARKED row is not woken:
///   its profile is moved and it stays parked, to resume under the new
///   profile at its next wake.
/// - `fork`: duplicate the conversation into a NEW tab/terminal row (the old
///   fork-into-new-tab behavior), leaving the source session untouched, live
///   or parked. This is the explicit "Fork session" action.
public enum TerminalSwapMode: String, Codable, Sendable, Equatable {
    case inPlace
    case fork
}

/// `terminal.migrateTransport` — move a session from the tmux transport to the
/// pty holder in place.
public struct TerminalMigrateTransportParams: Codable, Sendable {
    /// The session to move. `nil` means every session TBD tracks.
    public let terminalID: UUID?
    public init(terminalID: UUID?) {
        self.terminalID = terminalID
    }
}

/// One session a migration did not move, and why.
public struct TerminalMigrationSkip: Codable, Sendable, Equatable {
    public let terminalID: UUID
    public let reason: String
    public init(terminalID: UUID, reason: String) {
        self.terminalID = terminalID
        self.reason = reason
    }
}

/// What a `terminal.migrateTransport` call came to, one list per outcome.
///
/// Five outcomes rather than two, because they ask different things of the
/// person. A **skip** names a state they can change and retry (a busy turn, a
/// rail refusing the pause) and the session is still on tmux. A **refusal**
/// does not help until the named fact changes (no holder can be started) and
/// the session is still on tmux. **`movedNotResumed`** is neither: the row is
/// holder-backed and will come back there when it is next woken, but its
/// program was not started again now — grouping it with the refusals would
/// tell a person a session "can't be moved" that has in fact moved, and would
/// undercount the run. A fleet run reports every session it considered,
/// including the ones already on the holder.
public struct TerminalMigrateTransportResult: Codable, Sendable, Equatable {
    public let migrated: [UUID]
    /// Sessions now recorded on the holder whose program was not started again:
    /// the rewrite landed and the wake that follows it did not. Each carries
    /// the wake's own reason.
    public let movedNotResumed: [TerminalMigrationSkip]
    public let skipped: [TerminalMigrationSkip]
    public let refused: [TerminalMigrationSkip]
    /// Sessions that were already holder-backed; nothing was done to them.
    public let alreadyHolder: [UUID]
    public init(
        migrated: [UUID],
        movedNotResumed: [TerminalMigrationSkip] = [],
        skipped: [TerminalMigrationSkip],
        refused: [TerminalMigrationSkip],
        alreadyHolder: [UUID] = []
    ) {
        self.migrated = migrated
        self.movedNotResumed = movedNotResumed
        self.skipped = skipped
        self.refused = refused
        self.alreadyHolder = alreadyHolder
    }
    private enum CodingKeys: String, CodingKey {
        case migrated, movedNotResumed, skipped, refused, alreadyHolder
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        migrated = try c.decode([UUID].self, forKey: .migrated)
        movedNotResumed = try c.decodeIfPresent(
            [TerminalMigrationSkip].self, forKey: .movedNotResumed) ?? []
        skipped = try c.decode([TerminalMigrationSkip].self, forKey: .skipped)
        refused = try c.decode([TerminalMigrationSkip].self, forKey: .refused)
        alreadyHolder = try c.decodeIfPresent([UUID].self, forKey: .alreadyHolder) ?? []
    }
}

public struct TerminalSwapProfileParams: Codable, Sendable {
    public let terminalID: UUID
    public let newProfileID: UUID?
    /// Initial tmux window size in cells (see WorktreeCreateParams).
    public let cols: Int?
    public let rows: Int?
    /// Swap reshaping mode. Optional + `decodeIfPresent` so payloads from older
    /// clients still decode; a missing value defaults to `.inPlace` (same-tab
    /// switch) — the common "Switch account" path.
    public let mode: TerminalSwapMode?
    public init(
        terminalID: UUID,
        newProfileID: UUID?,
        cols: Int? = nil,
        rows: Int? = nil,
        mode: TerminalSwapMode? = nil
    ) {
        self.terminalID = terminalID
        self.newProfileID = newProfileID
        self.cols = cols
        self.rows = rows
        self.mode = mode
    }

    /// Resolved mode with the default applied — `.inPlace` when the field is
    /// absent (older clients / the common switch-account path).
    public var resolvedMode: TerminalSwapMode { mode ?? .inPlace }
}

// MARK: - Model Profile RPC

public enum ModelProfileAddKind: String, Codable, Sendable, Equatable {
    case claudeDirect   // existing OAuth / api-key path; uses `token`
    case proxy          // existing proxy path; uses `token` + `baseURL`
    case bedrock        // uses `awsRegion` + optional `awsProfile`; no token
    /// Claude-direct profile authenticated by a stored `claude setup-token`
    /// (`CredentialKind.oauthToken`); requires `token` and forbids `baseURL`.
    ///
    /// Explicit rather than inferred: `claudeDirect` reads an `sk-ant-oat01-`
    /// token as a signed-in `.oauth` profile and discards the value, and that
    /// behavior is preserved. Which of the two the user meant is a choice they
    /// make in the Add sheet, not something a prefix can tell us.
    case claudeToken
}

public struct ModelProfileAddParams: Codable, Sendable {
    public let kind: ModelProfileAddKind?
    public let name: String
    public let token: String?
    public let baseURL: String?
    public let model: String?
    public let awsRegion: String?
    public let awsProfile: String?
    /// Ordered list of fallback model ids (tried in order on overload). nil =
    /// none. Optional/decodeIfPresent so payloads from older clients still decode.
    public let fallbackModels: [String]?

    public init(name: String,
                kind: ModelProfileAddKind? = nil,
                token: String? = nil,
                baseURL: String? = nil,
                model: String? = nil,
                awsRegion: String? = nil,
                awsProfile: String? = nil,
                fallbackModels: [String]? = nil) {
        self.kind = kind
        self.name = name
        self.token = token
        self.baseURL = baseURL
        self.model = model
        self.awsRegion = awsRegion
        self.awsProfile = awsProfile
        self.fallbackModels = fallbackModels
    }

    enum CodingKeys: String, CodingKey {
        case kind, name, token, baseURL, model, awsRegion, awsProfile, fallbackModels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decodeIfPresent(ModelProfileAddKind.self, forKey: .kind)
        name = try c.decode(String.self, forKey: .name)
        token = try c.decodeIfPresent(String.self, forKey: .token)
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        awsRegion = try c.decodeIfPresent(String.self, forKey: .awsRegion)
        awsProfile = try c.decodeIfPresent(String.self, forKey: .awsProfile)
        fallbackModels = try c.decodeIfPresent([String].self, forKey: .fallbackModels)
    }
}

public struct ModelProfileAddResult: Codable, Sendable {
    public let profile: ModelProfile
    public let warning: String?
    public init(profile: ModelProfile, warning: String? = nil) {
        self.profile = profile
        self.warning = warning
    }
}

public struct ModelProfileDeleteParams: Codable, Sendable {
    public let id: UUID
    public init(id: UUID) { self.id = id }
}

public struct ModelProfileRenameParams: Codable, Sendable {
    public let id: UUID
    public let name: String
    public init(id: UUID, name: String) {
        self.id = id; self.name = name
    }
}

public struct ModelProfileUpdateEndpointParams: Codable, Sendable {
    public let id: UUID
    public let baseURL: String?
    public let model: String?
    /// Ordered fallback model ids; nil = leave unset/clear. Optional/
    /// decodeIfPresent so older payloads still decode.
    public let fallbackModels: [String]?
    public init(id: UUID, baseURL: String?, model: String?, fallbackModels: [String]? = nil) {
        self.id = id; self.baseURL = baseURL; self.model = model
        self.fallbackModels = fallbackModels
    }

    enum CodingKeys: String, CodingKey {
        case id, baseURL, model, fallbackModels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        fallbackModels = try c.decodeIfPresent([String].self, forKey: .fallbackModels)
    }
}

/// Replace the stored `claude setup-token` on an `.oauthToken` profile.
///
/// Rotation is the only recovery path for a profile whose token expired or was
/// revoked, so it is a first-class method rather than delete-and-recreate
/// (which would throw away the profile's isolated config dir and its history).
/// A blank token is rejected: "leave it alone" is expressed by not calling
/// this at all, never by sending an empty string.
public struct ModelProfileUpdateTokenParams: Codable, Sendable {
    public let id: UUID
    public let token: String
    public init(id: UUID, token: String) {
        self.id = id
        self.token = token
    }
}

public struct ModelProfileUpdateBedrockParams: Codable, Sendable {
    public let id: UUID
    public let awsRegion: String
    public let awsProfile: String?
    public let model: String
    /// Ordered fallback model ids; nil = leave unset/clear. Optional/
    /// decodeIfPresent so older payloads still decode.
    public let fallbackModels: [String]?
    public init(id: UUID, awsRegion: String, awsProfile: String?, model: String, fallbackModels: [String]? = nil) {
        self.id = id
        self.awsRegion = awsRegion
        self.awsProfile = awsProfile
        self.model = model
        self.fallbackModels = fallbackModels
    }

    enum CodingKeys: String, CodingKey {
        case id, awsRegion, awsProfile, model, fallbackModels
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        awsRegion = try c.decode(String.self, forKey: .awsRegion)
        awsProfile = try c.decodeIfPresent(String.self, forKey: .awsProfile)
        model = try c.decode(String.self, forKey: .model)
        fallbackModels = try c.decodeIfPresent([String].self, forKey: .fallbackModels)
    }
}

public struct ModelProfileSetGlobalDefaultParams: Codable, Sendable {
    public let id: UUID?
    public init(id: UUID?) { self.id = id }
}

public struct ModelProfileSetAgentPreferenceParams: Codable, Sendable {
    public let preference: PrimaryAgentPreference
    public init(preference: PrimaryAgentPreference) { self.preference = preference }
}

public struct ModelProfileSetRepoOverrideParams: Codable, Sendable {
    public let repoID: UUID
    public let profileID: UUID?
    public init(repoID: UUID, profileID: UUID?) {
        self.repoID = repoID; self.profileID = profileID
    }
}

public struct ModelProfileFetchUsageParams: Codable, Sendable {
    public let id: UUID
    public init(id: UUID) { self.id = id }
}

public struct ModelProfileListResult: Codable, Sendable {
    public let profiles: [ModelProfileWithUsage]
    public let defaultID: UUID?
    public let primaryAgentPreference: PrimaryAgentPreference
    /// The global free-form env overrides (config scope). Carried alongside the
    /// other config-derived fields so the app loads it in one round-trip.
    public let globalEnvOverrides: [String: String]
    public let autoArchiveOnMergeDefault: Bool
    public let autoHibernateOnMergeDefault: Bool
    public let autoResumeOnLimitReset: Bool
    public let autoResumeOnApiError: Bool
    /// The orphan-GC master switch (config mirror, default true).
    public let gcEnabled: Bool
    /// The machine-wide remote create-param defaults (config scope), keyed by
    /// the provider's own `create_params` field names. Carried alongside the
    /// other config-derived fields so the app loads it in one round-trip.
    public let globalRemoteCreateDefaults: [String: String]
    /// Whether profile balancing is enabled. Absent on older daemons (fall
    /// through to the shipped default on the app side).
    public let profileBalancingEnabled: Bool?
    /// Balancing's usage ceiling and maximum reading age as stored: nil when
    /// never set (or from an older daemon). `profileBalancingPolicy` resolves
    /// them.
    public var profileBalancingUsageCeilingPercent: Int?
    public var profileBalancingMaxReadingAgeSeconds: Int?
    public init(
        profiles: [ModelProfileWithUsage],
        defaultID: UUID? = nil,
        primaryAgentPreference: PrimaryAgentPreference = .defaultValue,
        globalEnvOverrides: [String: String] = [:],
        autoArchiveOnMergeDefault: Bool = false,
        autoHibernateOnMergeDefault: Bool = false,
        autoResumeOnLimitReset: Bool = false,
        autoResumeOnApiError: Bool = false,
        gcEnabled: Bool = true,
        globalRemoteCreateDefaults: [String: String] = [:],
        profileBalancingEnabled: Bool? = nil,
        profileBalancingUsageCeilingPercent: Int? = nil,
        profileBalancingMaxReadingAgeSeconds: Int? = nil
    ) {
        self.profiles = profiles
        self.defaultID = defaultID
        self.primaryAgentPreference = primaryAgentPreference
        self.globalEnvOverrides = globalEnvOverrides
        self.autoArchiveOnMergeDefault = autoArchiveOnMergeDefault
        self.autoHibernateOnMergeDefault = autoHibernateOnMergeDefault
        self.autoResumeOnLimitReset = autoResumeOnLimitReset
        self.autoResumeOnApiError = autoResumeOnApiError
        self.gcEnabled = gcEnabled
        self.globalRemoteCreateDefaults = globalRemoteCreateDefaults
        self.profileBalancingEnabled = profileBalancingEnabled
        self.profileBalancingUsageCeilingPercent = profileBalancingUsageCeilingPercent
        self.profileBalancingMaxReadingAgeSeconds = profileBalancingMaxReadingAgeSeconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        profiles = try c.decode([ModelProfileWithUsage].self, forKey: .profiles)
        defaultID = try c.decodeIfPresent(UUID.self, forKey: .defaultID)
        primaryAgentPreference = try c.decodeIfPresent(
            PrimaryAgentPreference.self,
            forKey: .primaryAgentPreference
        ) ?? .defaultValue
        globalEnvOverrides = try c.decodeIfPresent(
            [String: String].self,
            forKey: .globalEnvOverrides
        ) ?? [:]
        autoArchiveOnMergeDefault = try c.decodeIfPresent(
            Bool.self, forKey: .autoArchiveOnMergeDefault) ?? false
        autoHibernateOnMergeDefault = try c.decodeIfPresent(
            Bool.self, forKey: .autoHibernateOnMergeDefault) ?? false
        autoResumeOnLimitReset = try c.decodeIfPresent(
            Bool.self, forKey: .autoResumeOnLimitReset) ?? false
        autoResumeOnApiError = try c.decodeIfPresent(
            Bool.self, forKey: .autoResumeOnApiError) ?? false
        gcEnabled = try c.decodeIfPresent(Bool.self, forKey: .gcEnabled) ?? true
        // Absent (older daemon) means the daemon knew nothing about create
        // defaults — the same state as an empty map: no opinion at this level.
        globalRemoteCreateDefaults = try c.decodeIfPresent(
            [String: String].self,
            forKey: .globalRemoteCreateDefaults
        ) ?? [:]
        // New fields for the profile balancing gates. Absent on older daemons —
        // the app falls through to the shipped defaults on the Config side.
        profileBalancingEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .profileBalancingEnabled)
        profileBalancingUsageCeilingPercent = try c.decodeIfPresent(
            Int.self, forKey: .profileBalancingUsageCeilingPercent)
        profileBalancingMaxReadingAgeSeconds = try c.decodeIfPresent(
            Int.self, forKey: .profileBalancingMaxReadingAgeSeconds)
    }

    /// The thresholds balancing applies, resolved from the stored values.
    public var profileBalancingPolicy: ProfilePoolPolicy {
        ProfilePoolPolicy.resolved(
            usageCeilingPercent: profileBalancingUsageCeilingPercent,
            maxReadingAgeSeconds: profileBalancingMaxReadingAgeSeconds)
    }
}

public struct ModelProfileFetchUsageResult: Codable, Sendable {
    public let usage: ModelProfileUsage
    public init(usage: ModelProfileUsage) { self.usage = usage }
}

/// Params for `modelProfile.usageRefresh` — sweep the daemon's OAuth usage
/// poller for stale, eligible profiles (the picker dialog calls this on
/// open). Profiles with a fresh snapshot or inside a rate-limit backoff
/// window are skipped; their cached snapshot is returned instead. `id == nil`
/// covers every logged-in OAuth profile; a non-nil id just that profile.
public struct ModelProfileUsageRefreshParams: Codable, Sendable {
    public let id: UUID?
    public init(id: UUID? = nil) { self.id = id }
}

public struct ModelProfileUsageSnapshotEntry: Codable, Sendable, Equatable {
    public let profileID: UUID
    public let snapshot: ProfileUsageSnapshot
    public init(profileID: UUID, snapshot: ProfileUsageSnapshot) {
        self.profileID = profileID
        self.snapshot = snapshot
    }
}

public struct ModelProfileUsageRefreshResult: Codable, Sendable {
    /// Post-sweep snapshots. All logged-in OAuth profiles when params.id was
    /// nil; at most the one requested profile otherwise (empty when that
    /// profile is not an eligible logged-in OAuth profile).
    public let snapshots: [ModelProfileUsageSnapshotEntry]
    public init(snapshots: [ModelProfileUsageSnapshotEntry]) {
        self.snapshots = snapshots
    }
}

public struct ModelProfileHealthCheckParams: Codable, Sendable {
    public let baseURL: String
    public init(baseURL: String) { self.baseURL = baseURL }
}

public struct ModelProfileHealthCheckResult: Codable, Sendable {
    public let reachable: Bool
    public let statusCode: Int?
    public let detail: String?
    public init(reachable: Bool, statusCode: Int?, detail: String?) {
        self.reachable = reachable; self.statusCode = statusCode; self.detail = detail
    }
}

/// Params for `modelProfile.prepareConfigDir` — ensure an OAuth profile's
/// isolated `CLAUDE_CONFIG_DIR` exists and is seeded (`.claude.json` +
/// host-mirror symlinks) so a client can hand it to a `claude` process
/// (e.g. `tbd profile login`) without reimplementing provisioning.
public struct ModelProfilePrepareConfigDirParams: Codable, Sendable {
    public let id: UUID
    public init(id: UUID) { self.id = id }
}

public struct ModelProfilePrepareConfigDirResult: Codable, Sendable {
    /// Absolute path of the profile's isolated `CLAUDE_CONFIG_DIR`
    /// (`~/tbd/profiles/<lowercased-uuid>/claude`).
    public let configDirPath: String
    public init(configDirPath: String) { self.configDirPath = configDirPath }
}

/// Params for `modelProfile.fableCheck` — force a Fable probe now.
/// `ids` nil means every profile a Fable spawn could use (the balancing pool's
/// signed-in and token profiles).
public struct ModelProfileFableCheckParams: Codable, Sendable {
    public let ids: [UUID]?
    public init(ids: [UUID]? = nil) { self.ids = ids }
}

/// One profile's outcome from `modelProfile.fableCheck`.
public struct ModelProfileFableCheckEntry: Codable, Sendable, Equatable {
    public let profileID: UUID
    public let name: String
    public let fable: FableAvailability
    public init(profileID: UUID, name: String, fable: FableAvailability) {
        self.profileID = profileID
        self.name = name
        self.fable = fable
    }
}

public struct ModelProfileFableCheckResult: Codable, Sendable {
    public let profiles: [ModelProfileFableCheckEntry]
    public init(profiles: [ModelProfileFableCheckEntry]) { self.profiles = profiles }
}

/// Params for `claude.fableCreditsOut` — sent by `tbd hooks stop-failure` when
/// the turn died on the out-of-usage-credits message. The daemon marks the
/// terminal's profile out only when the terminal's model is a Fable model.
public struct FableCreditsOutParams: Codable, Sendable {
    public let terminalID: UUID
    public let rawMessage: String
    public init(terminalID: UUID, rawMessage: String) {
        self.terminalID = terminalID
        self.rawMessage = rawMessage
    }
}

/// Params for `modelProfile.execEnvironment` — the environment a process run
/// under a profile needs, for `tbd profile exec`.
public struct ModelProfileExecEnvironmentParams: Codable, Sendable {
    public let id: UUID
    public init(id: UUID) { self.id = id }
}

/// Result of `modelProfile.execEnvironment`: what a Claude session spawned on
/// the profile gets in its environment from the profile — its routing keys
/// (`CLAUDE_CONFIG_DIR`, base URL, model, Bedrock region and AWS profile), its
/// credential (`CLAUDE_CODE_OAUTH_TOKEN` or `ANTHROPIC_API_KEY`), and the
/// free-form env overrides at global and profile scope.
///
/// **This is the one RPC result that carries a whole secret.** Everywhere else
/// a token profile is shown only by its masked tail. This result exists so
/// `tbd profile exec` can put the credential into a child process's
/// environment, which is where a spawned session's credential goes too. It is
/// served on the daemon's Unix socket, whose mode admits only its owner: the
/// same boundary as the 0600 file the daemon reads it from. `description`,
/// `debugDescription` and `customMirror` name the keys only, so printing,
/// interpolating or dumping the value cannot reveal the secret.
public struct ModelProfileExecEnvironmentResult: Codable, Sendable,
    CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable
{
    public let profileID: UUID
    public let name: String
    public let kind: CredentialKind
    /// Variables to set in the child's environment. Holds the credential for a
    /// token or API-key profile.
    public let environment: [String: String]

    public init(profileID: UUID, name: String, kind: CredentialKind, environment: [String: String]) {
        self.profileID = profileID
        self.name = name
        self.kind = kind
        self.environment = environment
    }

    public var description: String {
        "ModelProfileExecEnvironmentResult(profile: \(name), kind: \(kind.rawValue), "
            + "keys: [\(environment.keys.sorted().joined(separator: ", "))])"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: [
            "profileID": profileID,
            "name": name,
            "kind": kind,
            "environmentKeys": environment.keys.sorted(),
        ])
    }
}

public struct NotificationsListResult: Codable, Sendable {
    /// Legacy field — highest-severity unread type per worktree. Retained
    /// for backwards compatibility during rollout. Newer clients should
    /// prefer `summaries`. Always populated by the daemon.
    public let notifications: [UUID: NotificationType]

    /// New field (v0.1.1+) — full unread summary including timestamps.
    /// Optional for backwards compatibility: an older daemon will omit it
    /// and a newer app should reconstruct summaries from `notifications`
    /// when `summaries` is absent.
    public let summaries: [UUID: UnreadSummary]?

    public init(
        notifications: [UUID: NotificationType],
        summaries: [UUID: UnreadSummary]? = nil
    ) {
        self.notifications = notifications
        self.summaries = summaries
    }
}

public struct NotificationsMarkReadParams: Codable, Sendable {
    public let worktreeID: UUID
    public init(worktreeID: UUID) { self.worktreeID = worktreeID }
}

public struct PRListResult: Codable, Sendable {
    public let statuses: [UUID: PRStatus]

    /// The outcome of the last attempt to learn each worktree's PR state.
    ///
    /// Carried beside `statuses` rather than folded into it, because the two
    /// answer different questions and routinely disagree: a worktree absent
    /// from `statuses` may have no PR (`.none`) or may be one nobody could ask
    /// about (`.undetermined`), and a worktree *present* in `statuses` may be
    /// holding a value the last attempt failed to reconfirm. Collapsing them
    /// is the bug this field exists to prevent — an outage that reads as a
    /// fleet with no pull requests looks exactly like a calm night.
    ///
    /// Empty when the daemon predates the field; a missing entry means no
    /// attempt is on record, which is a third thing again from either outcome.
    public let observations: [UUID: PRObservation]

    public init(statuses: [UUID: PRStatus], observations: [UUID: PRObservation] = [:]) {
        self.statuses = statuses
        self.observations = observations
    }

    private enum CodingKeys: String, CodingKey {
        case statuses
        case observations
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        statuses = try c.decode([UUID: PRStatus].self, forKey: .statuses)
        observations = try c.decodeIfPresent([UUID: PRObservation].self, forKey: .observations) ?? [:]
    }
}

public struct PRRefreshParams: Codable, Sendable {
    public let worktreeID: UUID
    public init(worktreeID: UUID) { self.worktreeID = worktreeID }
}

/// The result of an on-demand `pr.refresh`.
///
/// `status` is the newest value anyone holds for the worktree — which is not
/// the same as the value this refresh found. A refresh that could not reach the
/// forge deliberately returns the *previous cached* status rather than guessing,
/// so a non-nil `status` does not mean "confirmed just now", and a nil `status`
/// does not mean "no PR": it means nothing is cached, whether because the forge
/// said there is no PR or because nobody ever got an answer.
///
/// `observation` is what disambiguates. It reports the outcome of *this*
/// attempt — `.observed`, `.none`, or `.undetermined(cause:)` — with the moment
/// it was made. nil only when the attempt could not be made at all (the
/// worktree is no longer known), or when talking to a daemon that predates the
/// field.
public struct PRRefreshResult: Codable, Sendable {
    public let status: PRStatus?
    public let observation: PRObservation?

    public init(status: PRStatus?, observation: PRObservation? = nil) {
        self.status = status
        self.observation = observation
    }

    private enum CodingKeys: String, CodingKey {
        case status
        case observation
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try c.decodeIfPresent(PRStatus.self, forKey: .status)
        observation = try c.decodeIfPresent(PRObservation.self, forKey: .observation)
    }
}

// MARK: - PR bindings (multi-PR per worktree)

public struct PRBindingsParams: Codable, Sendable {
    public let worktreeID: UUID
    public init(worktreeID: UUID) { self.worktreeID = worktreeID }
}

public struct PRBindingsResult: Codable, Sendable {
    /// Live bindings only — tombstoned ones are not reported.
    public let bindings: [PRBinding]
    /// How many of this worktree's bindings are tombstoned (detached).
    ///
    /// This is what separates the two ways `bindings` comes back empty. The app
    /// falls back to the worktree's cached single `prStatus` when a worktree has
    /// no bindings, because a worktree whose repo `gh` cannot resolve never gets
    /// one and would otherwise lose its PR control entirely. But a user who ran
    /// `tbd pr detach` on their last PR reaches the same empty list, and there
    /// the fallback resurrects exactly what they asked to remove. A non-zero
    /// count says the emptiness is a decision, not an absence.
    ///
    /// Optional so a response from an older daemon still decodes; `nil` reads as
    /// "unknown", which every caller treats as zero — the pre-existing
    /// behaviour.
    public let detachedCount: Int?
    public init(bindings: [PRBinding], detachedCount: Int? = nil) {
        self.bindings = bindings
        self.detachedCount = detachedCount
    }
}

/// One worktree's row in a `pr.bindingsAll` response.
public struct PRBindingsAllEntry: Codable, Sendable {
    public let worktreeID: UUID
    /// Live bindings only, in bind order — tombstoned ones are not reported.
    public let bindings: [PRBinding]
    /// How many of this worktree's bindings are tombstoned. Carries the same
    /// meaning as `PRBindingsResult.detachedCount` and is optional for the same
    /// reason: an older daemon omits it and `nil` reads as zero.
    public let detachedCount: Int?
    public init(worktreeID: UUID, bindings: [PRBinding], detachedCount: Int? = nil) {
        self.worktreeID = worktreeID
        self.bindings = bindings
        self.detachedCount = detachedCount
    }
}

/// Every worktree's bindings in ONE round trip — what the app polls.
///
/// The per-worktree `pr.bindings` cannot answer the app's question, because the
/// app does not know which worktrees to ask about: a worktree whose only PR was
/// bound by the `gh pr create` hook, on a branch it never checked out, appears
/// in no branch-derived status cache, so a per-worktree fan-out can only reach
/// worktrees already known to have PRs. This method carries no worktree
/// parameter for exactly that reason — the daemon reports the whole table and
/// the app replaces its map wholesale.
///
/// A worktree appears here when it has at least one live binding OR at least one
/// tombstone; a worktree with neither is simply absent.
public struct PRBindingsAllResult: Codable, Sendable {
    public let worktrees: [PRBindingsAllEntry]
    public init(worktrees: [PRBindingsAllEntry]) {
        self.worktrees = worktrees
    }
}

/// Identify a PR either by full URL or by number within the worktree's own repo.
///
/// `source` decides tombstone semantics, so it is part of the reference rather
/// than a handler default: a `hook` attach must not revive a PR the user
/// detached, while a `manual` one must.
public struct PRBindingRefParams: Codable, Sendable {
    public let worktreeID: UUID
    public let url: String?
    public let number: Int?
    /// A `PRBindingSource` raw value. Absent or unrecognised means `manual` —
    /// the safe reading for a hand-typed attach, and what older clients send.
    public let source: String?
    public init(worktreeID: UUID, url: String? = nil, number: Int? = nil,
                source: String? = nil) {
        self.worktreeID = worktreeID
        self.url = url
        self.number = number
        self.source = source
    }
}

public struct PRAttachResult: Codable, Sendable {
    /// Mirrors `PRBindingCoordinator.BindOutcome`, flattened for the wire.
    public let outcome: String
    public let binding: PRBinding?
    /// Populated for `rejectedWrongRepo` so the CLI can name the other repo.
    public let detail: String?
    public init(outcome: String, binding: PRBinding? = nil, detail: String? = nil) {
        self.outcome = outcome
        self.binding = binding
        self.detail = detail
    }
}

public struct PRDetachResult: Codable, Sendable {
    /// Whether the call **changed the record**, never whether it succeeded —
    /// false is not an error.
    ///
    /// True when a live binding was tombstoned, and when a tombstone was
    /// recorded for a PR this worktree had no row for at all (a detach asserts
    /// that a PR does not belong here; it does not merely edit a row that
    /// happens to exist). False when the PR was already tombstoned, and when
    /// there was nothing to tombstone and nothing tied the reference to this
    /// worktree — in both of those the PR is not tracked here, which is what
    /// the caller asked for, and callers may say exactly that.
    ///
    /// A request that could not be honoured at all is an RPC **error**, never a
    /// false, precisely so that sentence stays true.
    public let detached: Bool
    public init(detached: Bool) { self.detached = detached }
}

// MARK: - Parameter Structs

public struct RepoAddParams: Codable, Sendable {
    public let path: String
    public init(path: String) { self.path = path }
}

public struct ScratchCreateParams: Codable, Sendable {
    public let name: String?
    public init(name: String? = nil) { self.name = name }
}

public struct ScratchDeleteParams: Codable, Sendable {
    public let worktreeID: UUID
    public init(worktreeID: UUID) { self.worktreeID = worktreeID }
}

public struct ScratchPromoteParams: Codable, Sendable {
    public let worktreeID: UUID
    public let destPath: String
    public let displayName: String?
    public init(worktreeID: UUID, destPath: String, displayName: String? = nil) {
        self.worktreeID = worktreeID; self.destPath = destPath; self.displayName = displayName
    }
}

public struct ScratchArchiveParams: Codable, Sendable {
    public let worktreeID: UUID
    public init(worktreeID: UUID) { self.worktreeID = worktreeID }
}

public struct ScratchReviveParams: Codable, Sendable {
    public let worktreeID: UUID
    public init(worktreeID: UUID) { self.worktreeID = worktreeID }
}

public struct ScratchPromoteResult: Codable, Sendable {
    public let worktreeID: UUID
    public let repoID: UUID
    public let repoPath: String
    public let repoDisplayName: String
    public init(worktreeID: UUID, repoID: UUID, repoPath: String, repoDisplayName: String) {
        self.worktreeID = worktreeID; self.repoID = repoID
        self.repoPath = repoPath; self.repoDisplayName = repoDisplayName
    }
}

public struct RepoRemoveParams: Codable, Sendable {
    public let repoID: UUID
    public let force: Bool
    public init(repoID: UUID, force: Bool = false) { self.repoID = repoID; self.force = force }
}

public struct RepoUpdateInstructionsParams: Codable, Sendable {
    public let repoID: UUID
    public let renamePrompt: String?
    public let customInstructions: String?
    public init(repoID: UUID, renamePrompt: String?, customInstructions: String?) {
        self.repoID = repoID
        self.renamePrompt = renamePrompt
        self.customInstructions = customInstructions
    }
}

public struct RepoRelocateParams: Codable, Sendable {
    public let repoID: UUID
    public let newPath: String
    public init(repoID: UUID, newPath: String) {
        self.repoID = repoID
        self.newPath = newPath
    }
}

public struct RepoRelocateResult: Codable, Sendable {
    public let repo: Repo
    public let worktreesRepaired: [UUID]
    public let worktreesFailed: [UUID]
    public init(repo: Repo, worktreesRepaired: [UUID], worktreesFailed: [UUID]) {
        self.repo = repo
        self.worktreesRepaired = worktreesRepaired
        self.worktreesFailed = worktreesFailed
    }
}

public struct RepoRenameParams: Codable, Sendable {
    public let repoID: UUID
    public let displayName: String
    public init(repoID: UUID, displayName: String) {
        self.repoID = repoID; self.displayName = displayName
    }
}

public struct RepoSetHiddenParams: Codable, Sendable {
    public let repoID: UUID
    public let hidden: Bool
    public init(repoID: UUID, hidden: Bool) {
        self.repoID = repoID; self.hidden = hidden
    }
}

public struct RepoSetExpandedParams: Codable, Sendable {
    public let repoID: UUID
    public let expanded: Bool
    public init(repoID: UUID, expanded: Bool) {
        self.repoID = repoID; self.expanded = expanded
    }
}

public struct RepoSetRegistryRemoteHiddenParams: Codable, Sendable, Equatable {
    public let repoID: UUID
    public let hidden: Bool
    public init(repoID: UUID, hidden: Bool) {
        self.repoID = repoID; self.hidden = hidden
    }
}

public struct WorktreeCreateParams: Codable, Sendable {
    public let repoID: UUID
    public let folder: String?
    public let branch: String?
    public let displayName: String?
    public let prompt: String?
    /// Initial tmux window size in cells. When nil, the daemon falls back to a
    /// generous default (220x50) so Claude doesn't render at tmux's 80x24
    /// default and produce hard-wrapped scrollback that can never be reflowed.
    public let cols: Int?
    public let rows: Int?
    // Nested-worktree support. All optional, defaulted for backward compat.
    public let parentWorktreeID: UUID?     // --parent
    public let siblingOfWorktreeID: UUID?  // --sibling (caller worktree id)
    public let callerWorktreeID: UUID?     // TBD_WORKTREE_ID env
    public let suppressAutoParent: Bool?   // --no-parent
    /// When true, `branch` is treated as the name of an existing branch
    /// (local like `feat/x` or remote like `origin/feat/x`) to be checked
    /// out into a new worktree — no fresh `tbd/*` branch is created.
    /// Optional/defaulted for backward compatibility with older clients.
    public let useExistingBranch: Bool?
    /// Explicit per-creation model-profile override. When non-nil, the daemon
    /// resolves THIS profile for the new worktree's primary Claude terminal,
    /// bypassing the repo/scratch/global precedence chain, balancing and the
    /// pool opt-out. The daemon checks it before anything of the create
    /// exists, and refuses the create when the profile is missing or has no
    /// credentials: an OAuth profile that never logged in, or a token or
    /// API-key profile with no stored secret (a Bedrock profile is not
    /// checked). The resolved profile is saved on the first tab's row, as
    /// every chosen profile is; nothing is saved on the worktree. nil
    /// preserves the existing precedence-based resolution. Optional/defaulted
    /// for backward compatibility with older clients.
    public let profileID: UUID?
    /// Explicit per-creation Claude model override — either a Claude Code alias
    /// ("opus", what the model rail sends) or an exact id ("claude-opus-5"),
    /// injected as ANTHROPIC_MODEL for the new worktree's primary Claude
    /// terminal. Saved on that tab's row (`Terminal.claudeSpawnExtras`) and
    /// used for every later start of the tab — wake, reopen, revive, account
    /// switch — ahead of the profile's own model. Ignored when the primary is
    /// Codex. nil or blank preserves the profile's own model. Optional/
    /// defaulted for backward compatibility with older clients.
    public let model: String?
    /// Explicit primary-agent override for this creation only. nil preserves
    /// the configured global preference. Optional for backward compatibility.
    public let primaryAgentPreference: PrimaryAgentPreference?
    /// Extra Claude Code settings (a JSON OBJECT string) deep-merged into TBD's
    /// per-session `--settings` overlay for the primary Claude terminal. General
    /// passthrough — TBD does not interpret the contents. Kept on that
    /// terminal's row with `pluginDirs` (`Terminal.claudeSpawnExtras`), and on
    /// the pre-session hook's row for as long as that tab lives (a failed
    /// hook's tab stays open); closed history and reopen ignore the hook row's
    /// copy, because that row is a shell, not Claude. Ignored when the primary
    /// is Codex. Optional/defaulted for backward compatibility (old daemons
    /// ignore the unknown key; old clients omit it).
    public let claudeSettingsOverlay: String?
    /// GitHub PR number this worktree is being created from. Stamped on the row
    /// (with `useExistingBranch == true`) so `PRStatusManager` tracks it by
    /// number — set for BOTH decorated same-repo rows and fork rows.
    /// Optional/defaulted for backward compatibility (old daemons ignore the
    /// unknown key; old clients omit it).
    public let prNumber: Int?
    /// When true, the daemon fetches `refs/pull/<prNumber>/head` into a fresh
    /// local branch and checks THAT out (fork PRs, whose head has no local
    /// ref). When false/omitted, `branch` is checked out via the plain
    /// existing-branch path even if `prNumber` is set — this is the decorated
    /// same-repo row, which must behave exactly like picking that branch today.
    /// `prNumber` alone can't disambiguate: a fork head name may coincide with
    /// an unrelated local branch. Optional/defaulted for backward compatibility.
    public let checkoutPRHead: Bool?
    /// When true, the daemon arms this worktree's per-worktree
    /// auto-archive-on-merge override (sets the `autoArchiveOnMerge` column to
    /// true), so it self-archives when its PR merges regardless of the global
    /// default. nil means "follow the global default" (unchanged behavior).
    /// Optional/defaulted for backward compatibility (old daemons ignore the
    /// unknown key; old clients omit it).
    public let autoArchiveOnMerge: Bool?
    /// Codex model for the new worktree's primary terminal when that primary
    /// resolves to Codex, passed as `-c model=<id>`. Ignored for Claude and
    /// shell primaries; it never selects the agent kind. Distinct from the
    /// Claude-only `model`. Recorded on the primary's row
    /// (`Terminal.codexLaunchOptions`) so a relaunch of Codex in that tab keeps
    /// it. Optional/defaulted for backward compatibility.
    public let codexModel: String?
    /// Claude Code plugin folders for the primary Claude terminal — a plugin, a
    /// folder of plugins, or a `.zip`, whatever `--plugin-dir` accepts — each
    /// passed as `--plugin-dir` after TBD's own. Each path must be absolute or
    /// start with `~/`, and must exist, or the create is refused before
    /// anything of it exists. `~/` is expanded once, at create, and the
    /// absolute paths are kept with `claudeSettingsOverlay`. Ignored when the
    /// primary is Codex. Optional/defaulted for backward compatibility.
    public let pluginDirs: [String]?
    public init(repoID: UUID, folder: String? = nil, branch: String? = nil, displayName: String? = nil, prompt: String? = nil, cols: Int? = nil, rows: Int? = nil, parentWorktreeID: UUID? = nil, siblingOfWorktreeID: UUID? = nil, callerWorktreeID: UUID? = nil, suppressAutoParent: Bool? = nil, useExistingBranch: Bool? = nil, profileID: UUID? = nil, model: String? = nil, primaryAgentPreference: PrimaryAgentPreference? = nil, claudeSettingsOverlay: String? = nil, prNumber: Int? = nil, checkoutPRHead: Bool? = nil, autoArchiveOnMerge: Bool? = nil, codexModel: String? = nil, pluginDirs: [String]? = nil) {
        self.repoID = repoID; self.folder = folder; self.branch = branch; self.displayName = displayName; self.prompt = prompt
        self.cols = cols; self.rows = rows
        self.parentWorktreeID = parentWorktreeID
        self.siblingOfWorktreeID = siblingOfWorktreeID
        self.callerWorktreeID = callerWorktreeID
        self.suppressAutoParent = suppressAutoParent
        self.useExistingBranch = useExistingBranch
        self.profileID = profileID
        self.model = model
        self.primaryAgentPreference = primaryAgentPreference
        self.claudeSettingsOverlay = claudeSettingsOverlay
        self.prNumber = prNumber
        self.checkoutPRHead = checkoutPRHead
        self.autoArchiveOnMerge = autoArchiveOnMerge
        self.codexModel = codexModel
        self.pluginDirs = pluginDirs
    }
}

public struct WorktreeListParams: Codable, Sendable {
    public let repoID: UUID?
    public let status: WorktreeStatus?
    public let limit: Int?
    public let offset: Int?
    /// When true, the daemon omits archived worktrees from the result.
    /// Optional (nil == false) for backward compatibility — old daemons
    /// ignore the unknown key and return everything; old clients omit it.
    public let excludeArchived: Bool?
    /// When true, restrict the result to repo-less (scratch) worktrees.
    /// Optional (nil == false) for backward compatibility — old daemons
    /// ignore the unknown key and return everything; old clients omit it.
    /// Note `repoID: nil` means "no repo filter" (every repo plus scratch),
    /// NOT "scratch only" — this flag is the only way to get scratch-only rows.
    public let scratchOnly: Bool?
    /// When false, the daemon skips per-row live session-file counting for the
    /// archived listing (a project-directory lookup and listing per row). The
    /// deep-link archived lookup opts out with `false` because it only needs the
    /// row's identity, not its session count. Optional (nil == true) for
    /// backward compatibility — old daemons ignore the unknown key and always
    /// enrich; old clients omit it and get the enriched default.
    public let includeSessionCounts: Bool?
    /// Substring filter over the worktree's folder `name` **and** its
    /// `displayName`: a row matches when the query appears anywhere in either
    /// (not just as a prefix). Matching is case-insensitive for ASCII — the
    /// daemon implements this with SQLite `LIKE`, whose built-in case folding
    /// does not cover non-ASCII characters.
    ///
    /// nil or blank (whitespace-only) means "no filter". The filter is applied
    /// *before* `limit`/`offset`, so pagination pages over the matching set.
    /// Optional (nil == no filter) for backward compatibility — old daemons
    /// ignore the unknown key and return everything; old clients omit it.
    public let nameQuery: String?
    public init(
        repoID: UUID? = nil,
        status: WorktreeStatus? = nil,
        limit: Int? = nil,
        offset: Int? = nil,
        excludeArchived: Bool? = nil,
        scratchOnly: Bool? = nil,
        includeSessionCounts: Bool? = nil,
        nameQuery: String? = nil
    ) {
        self.repoID = repoID
        self.status = status
        self.limit = limit
        self.offset = offset
        self.excludeArchived = excludeArchived
        self.scratchOnly = scratchOnly
        self.includeSessionCounts = includeSessionCounts
        self.nameQuery = nameQuery
    }
}

/// Params for `worktree.createFailure`: the id `worktree.create` returned.
public struct WorktreeCreateFailureParams: Codable, Sendable {
    public let worktreeID: UUID
    public init(worktreeID: UUID) { self.worktreeID = worktreeID }
}

/// Result of `worktree.createFailure`. `reason` is the message the failed
/// creation's alert carries, or nil when the daemon has no failure recorded
/// for that id: it never failed, it is still running, it failed before the
/// daemon last started, or enough later failures have pushed it out.
public struct WorktreeCreateFailureResult: Codable, Sendable {
    public let reason: String?
    public init(reason: String?) { self.reason = reason }
}

public struct WorktreeArchiveParams: Codable, Sendable {
    public let worktreeID: UUID
    /// On a local worktree, lifts the uncommitted-changes guard
    /// (`RPCErrorCode.worktreeArchiveUncommitted`) AND skips the archive hook;
    /// this is what `tbd worktree archive --force` sends. On a remote lane, it
    /// lifts the three guards `RPCErrorCode.remoteLaneArchiveGuarded` names.
    /// A scratch space's archive deletes nothing and runs no hook, so it
    /// changes nothing there.
    public let force: Bool
    /// On a local worktree, lifts only the uncommitted-changes guard, so the
    /// archive hook still runs: what the app sends once the user confirms
    /// deleting the changes. Ignored on a remote lane and a scratch space.
    /// Optional so a payload from a client that predates it still decodes,
    /// and `nil` reads as `false`.
    public let discardUncommittedChanges: Bool?
    /// When `true`, the daemon does not refuse the row for active or creating
    /// direct nested worktrees. After the guards that refuse the row before it
    /// changes anything (a local worktree's uncommitted-changes check and a
    /// remote lane's guards among them), it moves those nested worktrees into
    /// the row's place – under the row's own parent, at the row's position,
    /// in their current order; to the top level when that parent is missing
    /// or archived; a nested worktree from another repo bound for the top
    /// level goes to the end of its own repo's top level – and then archives
    /// the row. A refusal from one of those guards moves nothing. The move
    /// happens only for a row whose archive goes ahead, one that is active or
    /// failed: a row still being created is refused with nothing moved, and
    /// an already-archived row moves nothing (its nested worktrees reach the
    /// top level at the next reconcile). The move commits on its own, so a
    /// later failure, including a Closed Terminals mark that
    /// `closeLeftoverTmuxRow` cannot write or a failing provider `archive`
    /// verb, leaves the nested worktrees moved and the row active.
    /// Ignored on a scratch space, which keeps its active-children check and
    /// so still refuses while it has nested worktrees, moving nothing.
    /// Optional so a payload from a client that predates it still decodes,
    /// and `nil` reads as `false`: today's refusal ("Archive nested worktrees
    /// first.").
    public let moveNestedUp: Bool?
    public init(
        worktreeID: UUID, force: Bool = false, discardUncommittedChanges: Bool? = nil,
        moveNestedUp: Bool? = nil
    ) {
        self.worktreeID = worktreeID; self.force = force
        self.discardUncommittedChanges = discardUncommittedChanges
        self.moveNestedUp = moveNestedUp
    }
}

/// Params for `gc.list` — lists reaped `ReapRecord`s, optionally scoped to
/// one repo (`nil` == every repo, including scratch reap records).
public struct GCListParams: Codable, Sendable {
    public var repoPath: String?
    public init(repoPath: String? = nil) {
        self.repoPath = repoPath
    }
}

/// Params for `gc.restore` — restores a swept `ReapRecord` by id.
public struct GCRestoreParams: Codable, Sendable {
    public var recordID: UUID
    public init(recordID: UUID) {
        self.recordID = recordID
    }
}

/// Params for `gc.sweepNow` — triggers an out-of-band sweep. `dryRun: true`
/// plans without reaping.
public struct GCSweepNowParams: Codable, Sendable {
    public var dryRun: Bool
    public init(dryRun: Bool = false) {
        self.dryRun = dryRun
    }
}

/// Result of `remote.providers` — every registered provider's negotiated
/// contract + current health.
public struct RemoteProvidersResult: Codable, Sendable {
    public let providers: [RemoteProviderStatus]
    public init(providers: [RemoteProviderStatus]) { self.providers = providers }
}

/// One row of the `remote.sessions` mirror — the provider-scoped payload
/// plus the drift bookkeeping (`gone`/`dismissed`) the app needs to render
/// (or hide) a stale session.
public struct RemoteSessionInfo: Codable, Sendable, Identifiable, Equatable {
    /// Stable synthetic identity for this mirror row — see
    /// `RemoteSessionIdentity`. ALWAYS recomputed from `provider`/
    /// `payload.id` rather than trusted off the wire (see `init(from:)`):
    /// since it's a pure function of those two fields, an older daemon that
    /// never sent this key, or any future transport that drops it, still
    /// produces an IDENTICAL id client-side — there is nothing to default or
    /// version. It's still included on the wire (for other/non-Swift
    /// consumers and debugging), just never trusted as the source of truth.
    public let id: UUID
    public let provider: String
    public let payload: RemoteSessionPayload
    public let gone: Bool
    public let dismissed: Bool
    public let lastSeen: Date
    /// The local repo this session was resolved to, via `meta["repo"]`
    /// (`docs/remote-provider-contract.md` § Session object) matched against
    /// registered repos' `remoteURL` (`RemoteRepoMatching`). Pinned at first
    /// sighting by the daemon (`RemoteSessionStore`) — nil means either "the
    /// provider reported no repo" or "not resolved yet", and the daemon
    /// keeps retrying resolution only while this stays nil. Once non-nil, it
    /// never changes, even if the provider's reported meta later does.
    public let resolvedRepoID: UUID?
    /// When the user pinned this session to the sidebar's pinned dock, or nil
    /// when it isn't pinned. Stamped daemon-side (`remote.setPin`) so pin
    /// ORDER is server-assigned, exactly like `Worktree.pinnedAt`. Survives
    /// app and daemon restarts because it lives on the mirror row, whose
    /// primary key `(provider, sessionID)` is durable by contract.
    /// `decodeIfPresent` so a payload from an older daemon still decodes.
    public let pinnedAt: Date?
    /// When TBD first saw this session in process state `exited`, or nil while
    /// it is in any other state. Stamped daemon-side by the upsert that records
    /// each sighting, kept on later exited sightings, cleared by a sighting in
    /// any other state. A row already exited when the daemon gained the field
    /// reads nil until its next sighting. `OrphanGC` dismisses a still-listed
    /// row once it has been reported exited for 7 days
    /// (`docs/specs/2026-12-03-remote-session-auto-clear-design.md`).
    /// `decodeIfPresent` so a payload from an older daemon still decodes.
    public let exitedAt: Date?

    public init(provider: String, payload: RemoteSessionPayload,
                gone: Bool, dismissed: Bool, lastSeen: Date, resolvedRepoID: UUID? = nil,
                pinnedAt: Date? = nil, exitedAt: Date? = nil) {
        self.id = RemoteSessionIdentity.uuid(provider: provider, sessionID: payload.id)
        self.provider = provider; self.payload = payload
        self.gone = gone; self.dismissed = dismissed; self.lastSeen = lastSeen
        self.resolvedRepoID = resolvedRepoID
        self.pinnedAt = pinnedAt
        self.exitedAt = exitedAt
    }

    enum CodingKeys: String, CodingKey {
        case id, provider, payload, gone, dismissed, lastSeen, resolvedRepoID, pinnedAt, exitedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(String.self, forKey: .provider)
        payload = try c.decode(RemoteSessionPayload.self, forKey: .payload)
        gone = try c.decode(Bool.self, forKey: .gone)
        dismissed = try c.decode(Bool.self, forKey: .dismissed)
        lastSeen = try c.decode(Date.self, forKey: .lastSeen)
        resolvedRepoID = try c.decodeIfPresent(UUID.self, forKey: .resolvedRepoID)
        pinnedAt = try c.decodeIfPresent(Date.self, forKey: .pinnedAt)
        exitedAt = try c.decodeIfPresent(Date.self, forKey: .exitedAt)
        // See the `id` doc comment — deliberately recomputed, never decoded.
        id = RemoteSessionIdentity.uuid(provider: provider, sessionID: payload.id)
    }
}

/// Params for `remote.sessions`. A caller that sends none gets every row.
public struct RemoteSessionsParams: Codable, Sendable {
    /// When true, the daemon leaves out sessions that have ended and that no
    /// lane, pin or receipt still needs
    /// (`RemoteSessionStore.list(exitedLastSeenBefore:)`). A session left out
    /// is still mirrored: its absence does not mean the provider dropped it.
    /// Optional (nil == false) for backward compatibility — old daemons
    /// ignore the unknown key and return everything; old clients omit it.
    public let excludeRetired: Bool?
    public init(excludeRetired: Bool? = nil) {
        self.excludeRetired = excludeRetired
    }
}

public struct RemoteSessionsResult: Codable, Sendable {
    public let sessions: [RemoteSessionInfo]
    public init(sessions: [RemoteSessionInfo]) { self.sessions = sessions }
}

public struct RemoteCreateParams: Codable, Sendable {
    public let provider: String
    /// Raw JSON object of create-form values; passed to the provider verbatim
    /// inside the contract's create request. Kept as a string so RPC stays
    /// schema-free about provider-specific fields.
    public let paramsJSON: String
    /// Where the caller clicked: the worktree the new lane should nest under,
    /// or nil for a top-level lane.
    ///
    /// TBD-local and deliberately outside the provider contract — it is not
    /// sent on `create`'s stdin and the provider never learns it. The parent
    /// edge is TBD's own policy (the same column a drag sets), so the only
    /// thing the provider could add is a round trip through
    /// `meta["tbd_parent_worktree_id"]` that could be dropped, garbled, or
    /// contradicted. The daemon applies it at adoption instead, as an override
    /// of that stamp.
    ///
    /// Optional and defaulted: params encoded by an older app still decode.
    public let parentWorktreeID: UUID?
    /// The retained transcript the new session should begin with as its
    /// history — the key from a `retain` or `import` receipt **this same
    /// provider** issued (`docs/remote-provider-contract.md` § `create`,
    /// § Keys).
    ///
    /// It rides as a bare key rather than as the contract's `{"retained_key":
    /// ...}` object because the object exists to leave room for a future
    /// inline source, and inventing that shape on this protocol before the
    /// contract has one would be two guesses instead of one. The daemon builds
    /// the object when it composes `create`'s stdin.
    ///
    /// **Nil is not "no opinion" — it is "do not send the field".** The daemon
    /// refuses to send `seed` to a provider that has not declared the
    /// capability rather than sending it and hoping: the contract requires
    /// providers to ignore stdin fields they do not recognize, so an ungated
    /// send would silently produce an unseeded session the caller believed
    /// carried its conversation.
    ///
    /// Optional, so params encoded by a client that predates the field still
    /// decode (Optional properties synthesize `decodeIfPresent`).
    public let seedRetainedKey: String?
    public init(provider: String, paramsJSON: String, parentWorktreeID: UUID? = nil,
                seedRetainedKey: String? = nil) {
        self.provider = provider
        self.paramsJSON = paramsJSON
        self.seedRetainedKey = seedRetainedKey
        self.parentWorktreeID = parentWorktreeID
    }
}

public struct RemoteStopParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public init(provider: String, sessionID: String) {
        self.provider = provider; self.sessionID = sessionID
    }
}

public struct RemoteArchiveParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public init(provider: String, sessionID: String) {
        self.provider = provider; self.sessionID = sessionID
    }
}

public struct RemoteUnarchiveParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public init(provider: String, sessionID: String) {
        self.provider = provider; self.sessionID = sessionID
    }
}

public struct RemoteSendParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public let text: String
    public init(provider: String, sessionID: String, text: String) {
        self.provider = provider; self.sessionID = sessionID; self.text = text
    }
}

public struct RemoteLogParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public let lines: Int?
    public init(provider: String, sessionID: String, lines: Int? = nil) {
        self.provider = provider; self.sessionID = sessionID; self.lines = lines
    }
}

public struct RemoteLogResult: Codable, Sendable {
    public let text: String
    public init(text: String) { self.text = text }
}

public struct RemoteDismissParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public init(provider: String, sessionID: String) {
        self.provider = provider; self.sessionID = sessionID
    }
}

/// Params for `remote.reconnect`.
public struct RemoteReconnectParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public init(provider: String, sessionID: String) {
        self.provider = provider; self.sessionID = sessionID
    }
}

/// Result of `remote.reconnect`. The daemon cannot see whether any app holds
/// a pane for the session, so all it can report is how many state
/// subscribers the request was broadcast to — zero means no app was
/// connected and nothing will reconnect.
public struct RemoteReconnectResult: Codable, Sendable {
    public let subscribers: Int
    public init(subscribers: Int) { self.subscribers = subscribers }
}

// MARK: - The transcript exchange

/// Params for `remote.retain` — ask a provider to put one of its own sessions'
/// transcripts into its durable store (`docs/remote-provider-contract.md` §
/// `transcript retain <id>`). The result is a `RetainReceipt`.
public struct RemoteRetainParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public init(provider: String, sessionID: String) {
        self.provider = provider; self.sessionID = sessionID
    }
}

/// Params for `remote.import` — put a transcript from somewhere else, including
/// this machine, into a provider's durable store with no session of the
/// provider's involved (`docs/remote-provider-contract.md` § `transcript
/// import`). The result is a `RetainReceipt`.
///
/// `jsonl` is Claude Code transcript JSONL, which the contract's format-scope
/// paragraph fixes for this verb. It rides as a `String` rather than `Data`
/// because that is what every other text-bearing param on this protocol does
/// (`RemoteSendParams.text`), and because the daemon hands it straight to the
/// provider's stdin without interpreting it.
public struct RemoteImportParams: Codable, Sendable {
    public let provider: String
    public let jsonl: String
    public init(provider: String, jsonl: String) {
        self.provider = provider; self.jsonl = jsonl
    }
}

/// Params for `remote.recall` — read back a transcript the provider retained
/// (`docs/remote-provider-contract.md` § `transcript recall <key>`).
///
/// `key` is opaque and provider-scoped, so the provider travels with it: the
/// same string may mean different things to two providers, and a caller MUST
/// NOT present one to a provider that did not issue it.
public struct RemoteRecallParams: Codable, Sendable {
    public let provider: String
    public let key: String
    /// Whether the daemon also writes the JSONL to
    /// `TBDConstants.retainedTranscriptPath(provider:key:)` and records that
    /// path on the receipt row.
    ///
    /// Decoded with a `false` default so params from a client that predates
    /// the field still decode — and `false` is the right default besides:
    /// reading a transcript should not put a file on disk unless asked.
    public let saveLocally: Bool
    public init(provider: String, key: String, saveLocally: Bool = false) {
        self.provider = provider; self.key = key; self.saveLocally = saveLocally
    }

    enum CodingKeys: String, CodingKey {
        case provider, key, saveLocally
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(String.self, forKey: .provider)
        key = try c.decode(String.self, forKey: .key)
        saveLocally = try c.decodeIfPresent(Bool.self, forKey: .saveLocally) ?? false
    }
}

/// Result of `remote.recall`.
///
/// `jsonl` carries the records whether or not they were also written to disk —
/// a caller that asked to save still gets the bytes, so a short read is
/// detectable at the caller as well as logged by the daemon. `localPath` is
/// non-nil only when `saveLocally` was set and the write succeeded; a failed
/// write leaves it nil rather than failing the recall, because the records
/// themselves arrived.
public struct RemoteRecallResult: Codable, Sendable {
    public let jsonl: String?
    public let localPath: String?
    public init(jsonl: String?, localPath: String?) {
        self.jsonl = jsonl; self.localPath = localPath
    }
}

/// Params for `remote.transcript` — the conversation of a session the provider
/// still has (`docs/remote-provider-contract.md` § `transcript read <id>`).
///
/// No cursor. The verb's `--since` exists so a *live* view can fetch a growing
/// transcript incrementally, and this RPC serves a one-shot read of the whole
/// thing; adding a cursor would mean carrying the contract's one stderr
/// exception — the continuation envelope — across the RPC boundary for a caller
/// that has nowhere to keep it. A caller that wants the tail refetches.
public struct RemoteTranscriptParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public init(provider: String, sessionID: String) {
        self.provider = provider; self.sessionID = sessionID
    }
}

/// Result of `remote.transcript` — Claude Code transcript JSONL, one record per
/// line, exactly as the provider wrote it.
public struct RemoteTranscriptResult: Codable, Sendable {
    public let jsonl: String
    public init(jsonl: String) { self.jsonl = jsonl }
}

/// Params for `remote.transcriptSync` — bring one session's transcript cache
/// up to date. The result is a `RemoteTranscriptSyncResult`.
public struct RemoteTranscriptSyncParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public init(provider: String, sessionID: String) {
        self.provider = provider; self.sessionID = sessionID
    }
}

/// Result of `remote.transcriptSync`.
///
/// - `path` — the cache's `transcript.jsonl`, which the app reads directly.
/// - `generation` — incremented whenever the provider answered from the
///   beginning (`reset`), so a reader holding records from an earlier
///   generation discards them and rereads the file from the start.
/// - `caughtUp` — false when the sync stopped at its page cap with the
///   provider still reporting `more`; the next sync resumes from the stored
///   cursor.
/// - `head` — bumped on every prepend of earlier history under the same
///   generation. A reader whose `head` differs rereads the file while holding
///   its top visible row still.
/// - `hasEarlier` — earlier history can be loaded now: the live-sync flag is
///   on, the provider declares `transcript.tail`, and the cache holds a
///   `before`. Always false with the flag off.
///
/// An older daemon sends neither `head` nor `hasEarlier`; they decode as `0`
/// and `false`.
public struct RemoteTranscriptSyncResult: Codable, Sendable, Equatable {
    public let path: String
    public let generation: Int
    public let caughtUp: Bool
    public let head: Int
    public let hasEarlier: Bool
    public init(path: String, generation: Int, caughtUp: Bool, head: Int = 0, hasEarlier: Bool = false) {
        self.path = path; self.generation = generation; self.caughtUp = caughtUp
        self.head = head; self.hasEarlier = hasEarlier
    }

    enum CodingKeys: String, CodingKey {
        case path, generation, caughtUp, head, hasEarlier
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        generation = try c.decode(Int.self, forKey: .generation)
        caughtUp = try c.decode(Bool.self, forKey: .caughtUp)
        head = try c.decodeIfPresent(Int.self, forKey: .head) ?? 0
        hasEarlier = try c.decodeIfPresent(Bool.self, forKey: .hasEarlier) ?? false
    }
}

/// Params for `remote.transcriptLoadEarlier` — prepend one page of earlier
/// history to a session's transcript cache. The result is a
/// `RemoteTranscriptLoadEarlierResult`.
public struct RemoteTranscriptLoadEarlierParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public init(provider: String, sessionID: String) {
        self.provider = provider; self.sessionID = sessionID
    }
}

/// Result of `remote.transcriptLoadEarlier`.
///
/// - `generation` — the cache's generation after the call. One that differs
///   from the reader's means a sync replaced the file before the load ran: the
///   load fetched nothing, and the reader discards what it holds and rereads.
/// - `head` — bumped by every prepend. A reader whose `head` differs rereads
///   the file while holding its top visible row still.
/// - `reachedStart` — nothing earlier remains to load: the cache holds the
///   conversation's beginning, or the history above it can no longer be
///   fetched.
/// - `expired` — the provider answered `cursor_expired`; implies
///   `reachedStart`. The pane says earlier history is no longer available.
public struct RemoteTranscriptLoadEarlierResult: Codable, Sendable, Equatable {
    public let generation: Int
    public let head: Int
    public let reachedStart: Bool
    public let expired: Bool
    public init(generation: Int, head: Int, reachedStart: Bool, expired: Bool) {
        self.generation = generation; self.head = head
        self.reachedStart = reachedStart; self.expired = expired
    }
}

/// Params for `remote.sendMessage` — submit `text` as one message through
/// `send <id> --submit` (`docs/remote-provider-contract.md` § `--submit`).
/// Embedded newlines belong to the message. The result is a
/// `RemoteSendMessageResult`.
public struct RemoteSendMessageParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public let text: String
    public init(provider: String, sessionID: String, text: String) {
        self.provider = provider; self.sessionID = sessionID; self.text = text
    }
}

/// How a `remote.sendMessage` call ended, when it did not end in "not sent".
///
/// A send has three outcomes, not two
/// (`docs/specs/2026-09-25-remote-session-transcript-design.md`):
/// - `sent` – the provider exited 0.
/// - not sent – a non-zero exit with the provider's error object. That one is
///   not a case here: it is an RPC error carrying the provider's message, like
///   every other refused remote call.
/// - `unknown` – the call ended without an exit status: the timeout fired or
///   the provider process died, and the provider may already have pressed
///   Enter. The daemon never retries, and a caller must not treat this as a
///   failure it can safely resubmit.
///
/// Decoding is forward-compatible: a raw value this build does not know reads
/// as `unknown`, the only reading that never invites a duplicate send.
public enum RemoteSendOutcome: String, Codable, Sendable, Equatable {
    case sent
    case unknown

    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RemoteSendOutcome(rawValue: raw) ?? .unknown
    }
}

/// Result of `remote.sendMessage`. See `RemoteSendOutcome`.
public struct RemoteSendMessageResult: Codable, Sendable, Equatable {
    public let outcome: RemoteSendOutcome
    public init(outcome: RemoteSendOutcome) { self.outcome = outcome }
}

/// Params for `remote.answer`. The result is a `PromptAnswerResult`.
public struct RemoteAnswerParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public let promptID: String
    public let answer: PromptAnswer
    public init(provider: String, sessionID: String, promptID: String, answer: PromptAnswer) {
        self.provider = provider
        self.sessionID = sessionID
        self.promptID = promptID
        self.answer = answer
    }
}

/// Params for `remote.delete` — destroy a provider-hosted session
/// (`docs/remote-provider-contract.md` § `delete <id> [--retain]`). The result
/// is a `RemoteDeleteResult`.
///
/// `retain` maps to the verb's `--retain` flag, and is a request rather than a
/// preference: the contract makes retention something a caller asks for
/// explicitly, never something implied by the provider declaring `transcript.retain`. So
/// an absent field decodes as `false` — a caller that said nothing did not ask
/// for storage, and allocating it anyway would put a copy of a conversation on
/// a remote store nobody asked to write to. The hand-written decoder exists for
/// that default, and so params from a client that predates the field still
/// decode.
public struct RemoteDeleteParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public let retain: Bool
    public init(provider: String, sessionID: String, retain: Bool = false) {
        self.provider = provider; self.sessionID = sessionID; self.retain = retain
    }

    enum CodingKeys: String, CodingKey {
        case provider, sessionID, retain
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(String.self, forKey: .provider)
        sessionID = try c.decode(String.self, forKey: .sessionID)
        retain = try c.decodeIfPresent(Bool.self, forKey: .retain) ?? false
    }
}

/// Params for `remote.retainedList` — the receipts TBD holds.
///
/// `provider` is an optional filter, not an address: nil lists every provider's
/// receipts. Nothing here reaches a provider, which is why this verb needs no
/// capability and appears in no capability check.
public struct RemoteRetainedListParams: Codable, Sendable {
    public let provider: String?
    public init(provider: String? = nil) { self.provider = provider }
}

public struct RemoteRetainedListResult: Codable, Sendable {
    public let transcripts: [RetainedTranscript]
    public init(transcripts: [RetainedTranscript]) { self.transcripts = transcripts }
}

/// Pin or unpin a remote session for the sidebar dock. Purely local — no
/// provider verb is involved, so this works for any provider regardless of
/// declared capabilities, and for a `gone` row too. Mirrors
/// `WorktreeSetPinParams`: the client only says whether it wants the pin on
/// or off, and the daemon stamps `pinnedAt` so pin order is server-assigned.
public struct RemoteSetPinParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public let pinned: Bool
    public init(provider: String, sessionID: String, pinned: Bool) {
        self.provider = provider; self.sessionID = sessionID; self.pinned = pinned
    }
}

/// Params for `remote.reportAttachExit` — the app reporting the exit code of
/// an `attach` process IT spawned (the provider is exec'd on a terminal's own
/// TTY, so the daemon never sees that exit itself).
///
/// The exit code is the ONLY thing reported: `attach`'s stdout is a PTY byte
/// stream and MUST NOT be parsed (`docs/remote-provider-contract.md` §
/// `attach`), so there is no error object to carry. The daemon classifies it
/// and, for the auth class only, moves provider health.
public struct RemoteReportAttachExitParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public let exitCode: Int32
    public init(provider: String, sessionID: String, exitCode: Int32) {
        self.provider = provider; self.sessionID = sessionID; self.exitCode = exitCode
    }
}

/// Params for `remote.rename` — pushes a display-name rename to a provider
/// that declares the optional `rename` capability
/// (`docs/remote-provider-contract.md` § `rename`). `title` rides as a
/// single argv value (never shell-escaped — the daemon execs the provider
/// directly, per contract).
public struct RemoteRenameParams: Codable, Sendable {
    public let provider: String
    public let sessionID: String
    public let title: String
    public init(provider: String, sessionID: String, title: String) {
        self.provider = provider; self.sessionID = sessionID; self.title = title
    }
}

public struct ConfigSetRemoteBackendsParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setTranscriptStreamingEnabled` — the transcript-streaming
/// gate (default OFF during soak), which decides whether the transcript renders
/// a provisional assistant row while the model streams. Writing either value
/// is the explicit gesture that lifts the column out of its NULL "never chose"
/// state.
///
/// Named without the method's trailing `Enabled`: the symmetrical
/// `ConfigSetTranscriptStreamingEnabledParams` is 41 characters and SwiftLint's
/// `type_name` rule caps the length at 40.
public struct ConfigSetTranscriptStreamingParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setUpdateMode`. A named mode rather than a Bool: the
/// setting has three states, and the middle one — observe but do not install —
/// is the one an operator soaks in.
public struct ConfigSetUpdateModeParams: Codable, Sendable {
    public let mode: UpdateMode
    public init(mode: UpdateMode) { self.mode = mode }
}

/// Result of a `gc.sweepNow` sweep (dry-run or real). Also the direct return
/// type of `OrphanGC.sweep(dryRun:)` in TBDDaemon — one type, no daemon-side
/// mirror.
public struct GCSweepResult: Codable, Sendable, Equatable {
    /// Human-readable plan lines, e.g. "REAP agent-worktree /path …", "KEEP locked /path".
    public var planned: [String]
    public var reaped: Int
    public init(planned: [String], reaped: Int) {
        self.planned = planned
        self.reaped = reaped
    }
}

// MARK: - peer.status

/// Everything TBD knows about the remote peer-messaging bridge, in one answer.
///
/// The command that reads it (`tbd peer list`) reaches the daemon over a socket
/// and never opens its database, so the facts a listing needs that live only
/// daemon-side travel here: the durable shadow-peer ledger, the last sweep over
/// it, and the state of each provider's peer link.
///
/// **The last pair is the answer to the stale-shim problem.** An old shim never
/// declares the `messages` capability, so TBD never invokes it and the feature
/// silently does nothing — the failure this contract's users have been bitten
/// by. `repos` plus each provider's `declaresMessages` makes that visible
/// instead of silent
/// (`docs/specs/2026-08-29-remote-peer-messaging-design.md`, § "Conformance").
///
/// Every field is a fact TBD holds, never an inference: nothing here is derived
/// from a record's contents or from a path.
public struct PeerBridgeStatus: Codable, Sendable, Equatable {
    /// Every registered repository's peer-messaging switch, as its committed
    /// `tbd.toml` states it, with any problem the file has. Nil from a daemon
    /// that predates the per-repository switch.
    public let repos: [PeerMessagingRepoStatus]?
    /// **Compatibility only — read `repos` instead.** True when any registered
    /// repository has peer messaging switched on. Emitted so an older `tbd`
    /// CLI, which decodes this field as required, keeps decoding `peer.status`
    /// from a newer daemon (the installed CLI often lags the daemon). Nothing in
    /// the current CLI reads it; remove it once old CLIs are gone.
    public let messagingEnabled: Bool?
    /// True when the daemon has a remote-provider manager at all. False means
    /// `remote_backends_enabled` was off at boot, so no provider is described
    /// and `providers` is empty for that reason rather than for want of one.
    public let remoteBackendsLive: Bool
    public let providers: [PeerProviderBridgeStatus]
    /// The shadow-peer ledger, in pid order — TBD's own durable bookkeeping,
    /// and the ONLY way a reader recognises a shadow peer. A shadow's record
    /// carries no field Claude Code does not define (an unknown key was
    /// measured to make a record invisible to every listing), so there is no
    /// marker inside a record to look for and no path to sniff.
    public let shadows: [PeerShadowArtifactRow]
    /// The most recent `ShadowPeerReconciler` pass, or nil when none has run
    /// in this daemon's lifetime.
    public let lastSweep: PeerShadowSweep?

    public init(
        repos: [PeerMessagingRepoStatus]? = nil,
        remoteBackendsLive: Bool,
        providers: [PeerProviderBridgeStatus],
        shadows: [PeerShadowArtifactRow],
        lastSweep: PeerShadowSweep?
    ) {
        self.repos = repos
        self.messagingEnabled = repos?.contains(where: \.enabled) ?? false
        self.remoteBackendsLive = remoteBackendsLive
        self.providers = providers
        self.shadows = shadows
        self.lastSweep = lastSweep
    }
}

/// One repository's peer-messaging switch, read from the `tbd.toml` in its
/// registered main checkout.
///
/// `[remote_sessions] peer_messaging = true` turns it on; anything else is off.
/// A value TBD could not understand is off too, and is named in `problems` so
/// the listing can say why a repository someone meant to switch on is not.
public struct PeerMessagingRepoStatus: Codable, Sendable, Equatable {
    public let repoID: UUID
    public let repoName: String
    /// The `tbd.toml` the switch was read from.
    public let tomlPath: String
    public let enabled: Bool
    /// Why the file gave no clear answer; empty when it did, including when the
    /// file, table or key is simply absent.
    public let problems: [String]

    public init(
        repoID: UUID, repoName: String, tomlPath: String, enabled: Bool,
        problems: [String] = []
    ) {
        self.repoID = repoID
        self.repoName = repoName
        self.tomlPath = tomlPath
        self.enabled = enabled
        self.problems = problems
    }
}

/// One provider's half of the bridge.
public struct PeerProviderBridgeStatus: Codable, Sendable, Equatable {
    public let provider: String
    /// Whether this provider's `describe` declared the `messages` capability.
    /// **False is the stale-shim signal**, and it is reported rather than
    /// inferred from an empty listing.
    public let declaresMessages: Bool
    /// Whether a bridge is constructed for it right now.
    public let bridged: Bool
    /// For a provider that declares `messages` and has no bridge: whether at
    /// least one repository it runs sessions in has peer messaging switched on
    /// right now. True means the stream opens at the provider's next poll tick;
    /// false means no repository asks for one. Nil when bridged, when the
    /// provider declares no `messages`, or from an older daemon.
    public let wantsStream: Bool?
    /// `"up"` / `"down"`, or nil when nothing is bridged.
    public let linkState: String?
    /// The origin label the far side declared in its `hello`, or nil before one
    /// arrived.
    public let remoteOrigin: String?
    /// Shadows this link is publishing right now.
    public let shadowCount: Int
    /// Handles the far side announced that TBD could not site, and therefore
    /// never mirrored — a `peer` line carrying no session id, or one naming a
    /// session TBD adopted no worktree row for.
    public let unmirroredHandles: [String]
    /// Handles the far side announced for sessions in a repository whose
    /// `tbd.toml` does not switch peer messaging on, so TBD publishes no shadow
    /// for them. Nil from an older daemon.
    public let switchedOffHandles: [String]?
    /// The divergence between the provider's own `peer-inventory` and what TBD
    /// asked it to publish. TBD cannot sweep the far host, so this is the
    /// mitigation: a provider that leaks is visible as a difference.
    public let inventorySurplus: [String]
    public let inventoryMissing: [String]
    /// Frames dropped since the bridge was built, by reason. Loss on this
    /// channel is never reported to the sender, so a count is the only trace.
    public let drops: [String: Int]

    public init(
        provider: String,
        declaresMessages: Bool,
        bridged: Bool,
        wantsStream: Bool? = nil,
        linkState: String? = nil,
        remoteOrigin: String? = nil,
        shadowCount: Int = 0,
        unmirroredHandles: [String] = [],
        switchedOffHandles: [String]? = nil,
        inventorySurplus: [String] = [],
        inventoryMissing: [String] = [],
        drops: [String: Int] = [:]
    ) {
        self.provider = provider
        self.declaresMessages = declaresMessages
        self.bridged = bridged
        self.wantsStream = wantsStream
        self.linkState = linkState
        self.remoteOrigin = remoteOrigin
        self.shadowCount = shadowCount
        self.unmirroredHandles = unmirroredHandles
        self.switchedOffHandles = switchedOffHandles
        self.inventorySurplus = inventorySurplus
        self.inventoryMissing = inventoryMissing
        self.drops = drops
    }
}

/// One row of the shadow-peer ledger, as a reader outside the daemon sees it.
public struct PeerShadowArtifactRow: Codable, Sendable, Equatable {
    /// The helper process's own real pid. Both file artifacts are named after
    /// it, and it is what a reader of the registry joins a record to.
    public let pid: Int32
    public let provider: String
    public let handle: String
    /// `<provider>:<worktree display name>` — what the record was published as.
    public let name: String
    /// The `sessionId` **inside the published record**: minted locally, stable
    /// across the shadow's rewrites, and the proof of ownership the sweep
    /// unlinks against. It is emphatically not the remote session's id.
    public let recordSessionID: String
    /// The provider's own session id — the remote session this shadow stands
    /// for, and the key TBD sited it by.
    ///
    /// Carried separately because `recordSessionID` cannot stand in for it, and
    /// a reader that guessed one from the other would name the wrong session.
    /// Nil for a row no live link vouches for: the join is held by the bridge
    /// for the life of one connection, so a row left over from a link that has
    /// since dropped has no remote id to report, and saying nothing is the
    /// honest answer.
    public let remoteSessionID: String?
    public let socketPath: String
    public let recordPath: String
    public let daemonGeneration: String
    public let publishedAt: Date
    /// Whether a live peer link is publishing this shadow right now. False is a
    /// row awaiting reclamation, not a peer.
    public let live: Bool

    public init(
        pid: Int32,
        provider: String,
        handle: String,
        name: String,
        recordSessionID: String,
        remoteSessionID: String?,
        socketPath: String,
        recordPath: String,
        daemonGeneration: String,
        publishedAt: Date,
        live: Bool
    ) {
        self.pid = pid
        self.provider = provider
        self.handle = handle
        self.name = name
        self.recordSessionID = recordSessionID
        self.remoteSessionID = remoteSessionID
        self.socketPath = socketPath
        self.recordPath = recordPath
        self.daemonGeneration = daemonGeneration
        self.publishedAt = publishedAt
        self.live = live
    }
}

/// The last `ShadowPeerReconciler` pass.
///
/// Every unbounded leak in this repo's history went unnoticed because nothing
/// counted it. This is the counting, made answerable in one command rather than
/// only in a log line nobody reads until afterwards.
public struct PeerShadowSweep: Codable, Sendable, Equatable {
    public let at: Date
    public let helpersKilled: Int
    public let recordsUnlinked: Int
    public let socketsUnlinked: Int
    public let rowsForgotten: Int
    public let liveShadowsKept: Int
    public let withinGrace: Int
    /// Current-generation rows whose provider nothing answered for. **A wiring
    /// gap shows up here as a number rather than as a silence.**
    public let unvouchedFor: Int
    public let foreignArtifactsLeftAlone: Int
    public let deferred: Int

    public init(
        at: Date,
        helpersKilled: Int,
        recordsUnlinked: Int,
        socketsUnlinked: Int,
        rowsForgotten: Int,
        liveShadowsKept: Int,
        withinGrace: Int,
        unvouchedFor: Int,
        foreignArtifactsLeftAlone: Int,
        deferred: Int
    ) {
        self.at = at
        self.helpersKilled = helpersKilled
        self.recordsUnlinked = recordsUnlinked
        self.socketsUnlinked = socketsUnlinked
        self.rowsForgotten = rowsForgotten
        self.liveShadowsKept = liveShadowsKept
        self.withinGrace = withinGrace
        self.unvouchedFor = unvouchedFor
        self.foreignArtifactsLeftAlone = foreignArtifactsLeftAlone
        self.deferred = deferred
    }

    /// The headline number: artifacts that pass took back.
    public var reclaimedArtifacts: Int {
        helpersKilled + recordsUnlinked + socketsUnlinked
    }
}

/// Re-run the `preSession` hook for a worktree in a fresh, non-focused tab.
public struct WorktreeRerunPreSessionParams: Codable, Sendable {
    public let worktreeID: UUID
    /// Initial tmux window size in cells (see WorktreeCreateParams). Optional
    /// so older app builds' JSON (no cols/rows) still decodes.
    public let cols: Int?
    public let rows: Int?

    public init(worktreeID: UUID, cols: Int? = nil, rows: Int? = nil) {
        self.worktreeID = worktreeID
        self.cols = cols
        self.rows = rows
    }
}

public struct WorktreeReviveParams: Codable, Sendable {
    public let worktreeID: UUID
    /// Initial tmux window size in cells (see WorktreeCreateParams).
    public let cols: Int?
    public let rows: Int?
    /// Legacy Claude preference, used only when `preferredSession` is absent.
    /// The matching archived identity becomes the first restored agent.
    public let preferredSessionID: String?
    /// Provider-qualified preference; takes precedence over the Claude fallback.
    public let preferredSession: AgentSessionIdentity?
    public init(worktreeID: UUID, cols: Int? = nil, rows: Int? = nil, preferredSessionID: String? = nil, preferredSession: AgentSessionIdentity? = nil) {
        self.worktreeID = worktreeID
        self.cols = cols
        self.rows = rows
        self.preferredSessionID = preferredSessionID
        self.preferredSession = preferredSession
    }
}

public struct WorktreeReviveConversationFreshParams: Codable, Sendable {
    public let archivedWorktreeID: UUID
    public let sessionID: String
    /// Provider-qualified selection; absent on legacy Claude-only clients.
    public let identity: AgentSessionIdentity?
    public let cols: Int?
    public let rows: Int?

    public var resolvedIdentity: AgentSessionIdentity {
        identity ?? AgentSessionIdentity(agentKind: .claude, sessionID: sessionID)
    }

    public init(
        archivedWorktreeID: UUID,
        sessionID: String,
        identity: AgentSessionIdentity? = nil,
        cols: Int? = nil,
        rows: Int? = nil
    ) {
        self.archivedWorktreeID = archivedWorktreeID
        self.sessionID = sessionID
        self.identity = identity
        self.cols = cols
        self.rows = rows
    }
}

public struct WorktreeReviveConversationFreshResult: Codable, Sendable {
    public let worktree: Worktree
    public let warning: String?

    public init(worktree: Worktree, warning: String?) {
        self.worktree = worktree
        self.warning = warning
    }
}

public struct WorktreeAdoptParams: Codable, Sendable {
    public let repoID: UUID
    public let path: String
    public let displayName: String?
    public init(repoID: UUID, path: String, displayName: String? = nil) {
        self.repoID = repoID
        self.path = path
        self.displayName = displayName
    }
}

public struct WorktreeRenameParams: Codable, Sendable {
    public let worktreeID: UUID
    public let displayName: String
    public init(worktreeID: UUID, displayName: String) {
        self.worktreeID = worktreeID; self.displayName = displayName
    }
}

public struct WorktreeReorderParams: Codable, Sendable {
    public let repoID: UUID
    public let worktreeIDs: [UUID]
    public init(repoID: UUID, worktreeIDs: [UUID]) {
        self.repoID = repoID; self.worktreeIDs = worktreeIDs
    }
}

/// Params for `modelProfile.reorder`. Profiles are global — no repoID scoping
/// (unlike `WorktreeReorderParams`).
public struct ModelProfileReorderParams: Codable, Sendable {
    public let profileIDs: [UUID]
    public init(profileIDs: [UUID]) {
        self.profileIDs = profileIDs
    }
}

public struct WorktreeMoveParams: Codable, Sendable {
    public let worktreeID: UUID
    public let newParentID: UUID?
    public let newSortOrder: Int

    public init(worktreeID: UUID, newParentID: UUID?, newSortOrder: Int) {
        self.worktreeID = worktreeID
        self.newParentID = newParentID
        self.newSortOrder = newSortOrder
    }
}

/// Params for `worktree.moveMany`. The request names the destination by IDs
/// and the daemon computes every `sortOrder` inside its transaction, so the
/// client never does sort-order arithmetic on values a concurrent write may
/// have changed.
public struct WorktreeMoveManyParams: Codable, Sendable {
    /// Client-generated, echoed in the `worktreeSiblingsReordered` delta so
    /// the app can tell its own move's echo from another writer's.
    public let moveID: UUID
    /// The carried rows, in top-to-bottom order.
    public let worktreeIDs: [UUID]
    /// nil = the top level of the rows' own group.
    public let newParentID: UUID?
    /// nil = the end of the destination group.
    public let beforeWorktreeID: UUID?

    public init(moveID: UUID, worktreeIDs: [UUID], newParentID: UUID?, beforeWorktreeID: UUID?) {
        self.moveID = moveID
        self.worktreeIDs = worktreeIDs
        self.newParentID = newParentID
        self.beforeWorktreeID = beforeWorktreeID
    }
}

/// Params for `worktree.forget`: remove a worktree from TBD's tracking without
/// deleting its on-disk directory (no `git worktree remove`).
public struct WorktreeForgetParams: Codable, Sendable {
    public let worktreeID: UUID
    public init(worktreeID: UUID) { self.worktreeID = worktreeID }
}

/// Result for `worktree.forget`. Echoes the forgotten worktree's id and the
/// path that was deliberately left in place on disk.
public struct WorktreeForgetResult: Codable, Sendable {
    public let worktreeID: UUID
    public let path: String
    public init(worktreeID: UUID, path: String) {
        self.worktreeID = worktreeID
        self.path = path
    }
}

public enum TerminalCreateType: String, Codable, Sendable {
    case shell
    case claude
    case codex
}

public struct TerminalCreateParams: Codable, Sendable {
    public let worktreeID: UUID
    public let cmd: String?
    public let type: TerminalCreateType?
    /// Claude session ID to resume: the new terminal runs `claude --resume`
    /// on that same id. It does not fork the session.
    public let resumeSessionID: String?
    /// Initial prompt for a fresh Claude or Codex session.
    public let prompt: String?
    /// Pin a specific profile ID for this Claude terminal, bypassing
    /// resolve(repoID:) and balancing. The daemon refuses the create, before
    /// any tab exists, when the profile is missing or has no credentials; a
    /// login session skips the credential half, since its profile is not
    /// logged in yet.
    public let overrideProfileID: UUID?
    /// True for a profile *login session* (Settings → "Open login session"):
    /// requires `overrideProfileID`; the daemon labels the terminal
    /// `TerminalLabel.login` and watches the profile's config dir so the UI
    /// badge flips on completion. The person types `/login` themselves.
    /// Optional so older clients/params decode unchanged (nil = false).
    public let loginSession: Bool?
    /// Initial tmux window size in cells (see WorktreeCreateParams).
    public let cols: Int?
    public let rows: Int?
    /// COLORFGBG environment variable value computed from active terminal color scheme's
    /// background luminance. Format: "0;15" for light bg or "15;0" for dark bg.
    public let colorFgBg: String?
    /// Extra Claude Code settings (a JSON OBJECT string) deep-merged into TBD's
    /// per-session `--settings` overlay for this spawn's Claude agent. General
    /// passthrough — TBD does not interpret the contents. Applied on a resume
    /// as well as a fresh start, and kept on the terminal's row with
    /// `pluginDirs` (`Terminal.claudeSpawnExtras`). Optional/defaulted for
    /// backward compatibility (old daemons ignore the unknown key; old clients omit it).
    public let claudeSettingsOverlay: String?
    /// The model for an agent terminal, an opaque identifier the agent owns.
    /// For a Claude terminal (a Claude type, or any resume) it is the Claude
    /// model — an alias such as `opus` or an exact model ID — passed as
    /// `ANTHROPIC_MODEL` on a fresh start and a resume alike, and saved on the
    /// row (`Terminal.claudeSpawnExtras`) so every later start of the tab
    /// keeps it ahead of the profile's own model. For a Codex terminal it is
    /// the Codex model, passed as `-c model=<id>` and recorded on the row
    /// (`Terminal.codexLaunchOptions`) so a relaunch of Codex in this tab
    /// keeps it. Refused for a shell (`modelRequiresAgentMessage`).
    /// Optional/defaulted for backward compatibility.
    public let model: String?
    /// Codex feature keys (for example `computer_use`) to turn off for this
    /// fresh Codex terminal only, each passed to Codex as `--disable <key>`.
    /// Honored only for `type == .codex`, and recorded on the row with `model`
    /// (`Terminal.codexLaunchOptions`). Validate with
    /// `normalizedCodexDisabledFeatures(_:)`. Optional/defaulted for backward
    /// compatibility (old clients omit it; nil = none).
    public let codexDisabledFeatures: [String]?
    /// Claude Code plugin folders for this terminal — a plugin, a folder of
    /// plugins, or a `.zip`, whatever `--plugin-dir` accepts — each passed as
    /// `--plugin-dir` after TBD's own. Each path must be absolute or start
    /// with `~/`, and must exist, or the create is refused. `~/` is expanded
    /// once, at create, and the absolute paths are kept on the terminal's row
    /// with `claudeSettingsOverlay` (`Terminal.claudeSpawnExtras`). Claude
    /// terminals only: any other kind with a non-empty list is refused.
    /// Optional/defaulted for backward compatibility.
    public let pluginDirs: [String]?
    /// Explicit Codex home for this one terminal. The daemon validates its guard
    /// before spawn and records it on the row with `model`
    /// (`Terminal.codexLaunchOptions`), so a relaunch of Codex in this tab
    /// re-validates and keeps it, or refuses. Nil keeps the shared Codex home.
    public let codexHome: String?
    public init(worktreeID: UUID, cmd: String? = nil, type: TerminalCreateType? = nil, resumeSessionID: String? = nil, prompt: String? = nil, overrideProfileID: UUID? = nil, loginSession: Bool? = nil, cols: Int? = nil, rows: Int? = nil, colorFgBg: String? = nil, claudeSettingsOverlay: String? = nil, model: String? = nil, codexDisabledFeatures: [String]? = nil, pluginDirs: [String]? = nil, codexHome: String? = nil) {
        self.worktreeID = worktreeID; self.cmd = cmd; self.type = type; self.resumeSessionID = resumeSessionID; self.prompt = prompt; self.overrideProfileID = overrideProfileID
        self.loginSession = loginSession
        self.cols = cols; self.rows = rows; self.colorFgBg = colorFgBg
        self.claudeSettingsOverlay = claudeSettingsOverlay
        self.model = model
        self.codexDisabledFeatures = codexDisabledFeatures
        self.pluginDirs = pluginDirs
        self.codexHome = codexHome
    }

    /// Shared by the CLI's argument validation and the daemon's refusal so a
    /// caller sees the same explanation whichever layer stops it.
    public static let modelRequiresAgentMessage =
        "--model requires --type claude or --type codex: a shell terminal has no model."

    /// The refusal for plugin folders on a terminal that is not Claude, shared
    /// by the CLI's `--plugin-dir` validation and the daemon for the same
    /// reason as `modelRequiresAgentMessage`.
    public static let pluginDirsRequireClaudeMessage = "pluginDirs require a Claude terminal"

    public static let codexDisableRequiresCodexMessage =
        "--codex-disable requires --type codex: it turns off a Codex feature, and only Codex terminals run Codex."

    public static let codexHomeRequiresCodexMessage =
        "--codex-home requires --type codex: only Codex terminals use CODEX_HOME."

    /// Guarded requests use a new RPC method: an older daemon must reject the
    /// unknown method instead of ignoring an unknown `codexHome` JSON field.
    public var rpcMethod: String {
        codexHome == nil ? RPCMethod.terminalCreate : RPCMethod.terminalCreateGuardedCodex
    }

    /// Validates and de-duplicates (first occurrence wins) Codex feature keys.
    /// A key is lowercase letters, digits and underscores, like
    /// `computer_use`; anything else, surrounding whitespace included, is
    /// refused rather than repaired or passed on to Codex.
    public static func normalizedCodexDisabledFeatures(_ features: [String]) throws -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for feature in features {
            let isValid = !feature.isEmpty && feature.utf8.allSatisfy {
                ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F
            }
            guard isValid else {
                throw CodexDisabledFeatureError(feature: feature)
            }
            if seen.insert(feature).inserted { result.append(feature) }
        }
        return result
    }
}

public struct CodexDisabledFeatureError: Error, LocalizedError, Equatable, Sendable {
    public let feature: String
    public var errorDescription: String? {
        "Invalid Codex feature name \"\(feature)\": use lowercase letters, digits and underscores, for example computer_use."
    }
}

public struct TerminalContinueInCodexParams: Codable, Sendable {
    public let terminalID: UUID

    public init(terminalID: UUID) {
        self.terminalID = terminalID
    }
}

public struct TerminalContinueInCodexResult: Codable, Sendable, Equatable {
    public let terminalID: UUID
    public let threadID: String

    public init(terminalID: UUID, threadID: String) {
        self.terminalID = terminalID
        self.threadID = threadID
    }
}

public struct TerminalListParams: Codable, Sendable {
    public let worktreeID: UUID?
    public init(worktreeID: UUID? = nil) { self.worktreeID = worktreeID }
}

/// Which terminals `session.states` should report on. Absent `worktreeID` means
/// every agent-bearing terminal in every worktree — the ordinary call, since
/// the method is built to be asked about every agent at once. A terminal known
/// to be a plain shell is never reported on, whichever scope is asked.
public struct SessionStatesParams: Codable, Sendable {
    public let worktreeID: UUID?
    public init(worktreeID: UUID? = nil) { self.worktreeID = worktreeID }
}

/// One `session.states` answer: a `SessionStateReport` per terminal.
///
/// A wrapper rather than a bare array so a field about the whole answer (a
/// count of terminals skipped, say) can be added without changing the shape
/// every existing reader decodes.
public struct SessionStatesResult: Codable, Sendable {
    public let reports: [SessionStateReport]
    public init(reports: [SessionStateReport]) { self.reports = reports }
}

/// One piece of a composed message.
///
/// The composer splits its text at image tokens into an ordered list, and the
/// daemon delivers each piece as its own bracketed paste. The split exists
/// because of a measured property of Claude Code's paste handler: it turns a
/// paste into an image attachment only when the WHOLE paste is one quoted path
/// with an image extension. Measured on 2.1.261 — a bare quoted path pasted
/// alone became a base64 image block in the user message, while the same path
/// inside a sentence, and any path given as a command-line argument, stayed
/// literal text. Pasting the parts in order reproduces what drag-and-drop
/// produces: an `[Image #N]` placeholder at the caret between the words around
/// it.
///
/// A tagged object rather than a bare string, deliberately. A reader has to be
/// able to tell an image path from a sentence that happens to look like one, and
/// a third kind later must not change the JSON type of a field that already
/// exists.
public enum SendPart: Codable, Sendable, Equatable {
    /// Pasted as text.
    case text(String)
    /// Pasted as the bare quoted absolute path and nothing else.
    case imagePath(String)

    private enum CodingKeys: String, CodingKey { case kind, value }
    private enum Kind: String, Codable { case text, imagePath }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let value = try c.decode(String.self, forKey: .value)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .text: self = .text(value)
        case .imagePath: self = .imagePath(value)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let value):
            try c.encode(Kind.text, forKey: .kind)
            try c.encode(value, forKey: .value)
        case .imagePath(let value):
            try c.encode(Kind.imagePath, forKey: .kind)
            try c.encode(value, forKey: .value)
        }
    }
}

/// Whether a send carries the `<tbd-dispatch/>` line ahead of its body.
///
/// **Asking for suppression is not the same as getting it, and this field is the
/// asking.** The daemon honors `.suppressed` only on a connection it has already
/// authenticated as the app's — the peer pid the kernel reports for the socket,
/// matched against the pid the FD-vending sidecar recorded for its current
/// client and then re-verified through the daemon's one start-time and
/// command-line check. It does **not** read the request's declared actor, which
/// is an ambient self-declaration any local process can stamp.
///
/// The envelope is how an agent-to-agent dispatch stays attributed inside the
/// receiving session. A suppression switch any caller could throw would let any
/// agent inject unattributed text, which is the one property the envelope exists
/// to provide.
public enum EnvelopeDisposition: String, Codable, Sendable {
    case attached
    case suppressed

    /// An unknown disposition from a newer client is as unusable as an absent
    /// one, and must not fail the whole payload's decode: it resolves to the
    /// conservative reading, which is to attach.
    public init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = EnvelopeDisposition(rawValue: raw) ?? .attached
    }
}

/// One `terminal.send` request. Exactly one payload kind per call — `text` or
/// `keys`, never both and never neither (design §3, "Payloads, not verbs").
///
/// **`text` is optional only to admit `keys`.** An older CLI sending
/// `{terminalID, text, submit}` decodes and behaves byte-identically: `keys`
/// and `verify` are absent, which is exactly a text send. `--text` and
/// `--submit` keep their exact current semantics — bare `--text` types without
/// submitting, and `--submit` is not deprecated.
public struct TerminalSendParams: Codable, Sendable {
    public let terminalID: UUID
    /// The message, verbatim. Delivered to an agent session behind a
    /// `<tbd-dispatch …/>` envelope line (§12) and to a shell as-is; either way
    /// the record stores what the caller wrote, not the envelope.
    /// An empty string keeps its existing meaning: nothing is pasted, and a
    /// bare `--submit` still presses Enter.
    public let text: String?
    /// Whitespace-separated key names — `"Escape"`, `"C-c"`,
    /// `"Escape Enter"` — sent one at a time, paced. Mutually exclusive with
    /// `text`. Carries no envelope (a key sequence has nowhere to put a line of
    /// text) and cannot be verified (keys reach no transcript).
    public let keys: String?
    /// When true, sends an Enter keypress after the text to submit it.
    /// Incoherent with `keys`, where Enter is itself a key.
    public let submit: Bool?
    /// Arms delivery acknowledgement for this send (§12). Requires `submit`
    /// (unsubmitted text never enters the conversation, so it can never reach a
    /// transcript) and is incompatible with `keys`. Refused, never silently
    /// downgraded, while `delivery_verification_enabled` is off.
    public let verify: Bool?
    /// An ordered list of pieces, delivered one bracketed paste each, then one
    /// Enter. Mutually exclusive with both `text` and `keys`; empty text parts
    /// are skipped. Absent on every request written before the composer existed,
    /// which is what makes this additive.
    public let parts: [SendPart]?
    /// Whether the `<tbd-dispatch/>` envelope rides ahead of the body. Absent
    /// means `.attached`, which is what every existing caller gets. Suppression
    /// is a REQUEST, honored only on a connection the daemon has authenticated
    /// as the app's — never on the strength of this field or of the declared
    /// actor. See `EnvelopeDisposition`.
    public let envelope: EnvelopeDisposition?
    /// Opt in to the awaiting-input gate: refuse this send when the session has a
    /// prompt on screen or an unrecognized awaiting-input reason.
    ///
    /// **Opt-in rather than daemon-wide, deliberately.** Agents use this verb to
    /// answer permission dialogs on purpose, and a blanket gate would refuse
    /// exactly those sends. The composer always opts in; existing CLI sends do
    /// not, and absent means not gated.
    public let gateOnAwaitingInput: Bool?
    public init(
        terminalID: UUID, text: String? = nil, keys: String? = nil,
        submit: Bool? = nil, verify: Bool? = nil,
        parts: [SendPart]? = nil, envelope: EnvelopeDisposition? = nil,
        gateOnAwaitingInput: Bool? = nil
    ) {
        self.terminalID = terminalID
        self.text = text
        self.keys = keys
        self.submit = submit
        self.verify = verify
        self.parts = parts
        self.envelope = envelope
        self.gateOnAwaitingInput = gateOnAwaitingInput
    }
}

public struct TerminalDeleteParams: Codable, Sendable {
    public let terminalID: UUID
    /// When true, refuse to close a terminal that is mid-turn or holding a
    /// permission prompt, returning `RPCErrorCode.terminalBusy`, or whose
    /// composer draft in the app is unsent, returning
    /// `RPCErrorCode.terminalHasComposerDraft`. Optional and
    /// defaulting to nil (= no rails) so the app's tab-close — a direct human
    /// gesture on a visible tab — keeps its existing unconditional semantics,
    /// and so older callers still decode.
    ///
    /// The CLI sets it; `--force` drops it. See `handleTerminalDelete` for why
    /// the check is additionally qualified on the window being alive.
    public let respectActivityRails: Bool?
    public init(terminalID: UUID, respectActivityRails: Bool? = nil) {
        self.terminalID = terminalID
        self.respectActivityRails = respectActivityRails
    }
}

/// Result for `terminal.delete`. Mirrors `TerminalWakeResult`'s shape: the call
/// is idempotent, and the caller learns which of the two success paths it took.
public struct TerminalDeleteResult: Codable, Sendable {
    /// true — this call tore the terminal down; false — it was already gone.
    public let closed: Bool
    /// true when there was no such terminal row. Not an error: closing an
    /// already-closed terminal is a no-op success, matching `terminal wake`.
    public let alreadyGone: Bool
    /// Echoed so an autonomous caller keeps a resume pointer after the row is
    /// gone (the transcript survives on disk). nil for non-Claude terminals and
    /// for the already-gone path.
    public let claudeSessionID: String?
    public init(closed: Bool, alreadyGone: Bool, claudeSessionID: String? = nil) {
        self.closed = closed
        self.alreadyGone = alreadyGone
        self.claudeSessionID = claudeSessionID
    }
}

/// Params for `terminalHistory.list` — closed-terminal capture metadata for a
/// worktree, newest first. Result type: `[TerminalHistoryEntry]`. Content is
/// NOT sent over RPC; the app reads the file at
/// `TBDConstants.terminalHistoryPath` directly.
public struct TerminalHistoryListParams: Codable, Sendable {
    public let worktreeID: UUID
    public init(worktreeID: UUID) { self.worktreeID = worktreeID }
}

/// Params for `terminalHistory.revive` — spawn a NEW terminal in `worktreeID`
/// from the closed-terminal history entry `id`. Claude entries with a session
/// id resume that session; every other kind opens a fresh shell with the raw
/// capture (colors intact) printed above the prompt. Result type: `Terminal`.
public struct TerminalHistoryReviveParams: Codable, Sendable {
    public let worktreeID: UUID
    public let id: UUID
    public let cols: Int?
    public let rows: Int?
    public init(worktreeID: UUID, id: UUID, cols: Int? = nil, rows: Int? = nil) {
        self.worktreeID = worktreeID; self.id = id; self.cols = cols; self.rows = rows
    }
}

public struct TerminalSetPinParams: Codable, Sendable {
    public let terminalID: UUID
    public let pinned: Bool
    public init(terminalID: UUID, pinned: Bool) {
        self.terminalID = terminalID; self.pinned = pinned
    }
}

public struct NotifyParams: Codable, Sendable {
    public let worktreeID: UUID?
    public let type: NotificationType
    public let message: String?
    /// Originating terminal id. Optional for backwards compatibility — older
    /// CLI callers and clients won't include it. The daemon persists it on
    /// the notification row and forwards it on the broadcast delta so the
    /// app's banner-click handler can switch to the right tab.
    public let terminalID: UUID?
    public init(worktreeID: UUID? = nil, type: NotificationType, message: String? = nil,
                terminalID: UUID? = nil) {
        self.worktreeID = worktreeID; self.type = type; self.message = message
        self.terminalID = terminalID
    }
}

public struct TerminalFocusParams: Codable, Sendable {
    /// Target terminal. The daemon resolves the owning worktree from this.
    public let terminalID: UUID
    /// Banner text. Falls back to a generic message when nil.
    public let message: String?
    /// When true, foreground + select the tab immediately (loud pull).
    /// When false (default), soft push: banner + unread, no focus steal.
    public let activate: Bool
    public init(terminalID: UUID, message: String? = nil, activate: Bool = false) {
        self.terminalID = terminalID
        self.message = message
        self.activate = activate
    }
}

public struct ResolvePathParams: Codable, Sendable {
    public let path: String
    public init(path: String) { self.path = path }
}

/// Params for `claude.setSpawnPreferences`. Carries the user's Claude
/// spawn-env setting overrides, keyed by `ClaudeEnvSetting.id` (semantic
/// key — never an env-var name). Optional/defaulted for backward
/// compatibility with clients that omit it.
public struct ClaudeSpawnPreferences: Codable, Sendable, Equatable {
    public let settingOverrides: [String: ClaudeEnvValue]?
    public init(settingOverrides: [String: ClaudeEnvValue]? = nil) {
        self.settingOverrides = settingOverrides
    }
}

/// Params for `config.setEnvOverrides` — the global free-form env overrides.
public struct SetGlobalEnvOverridesParams: Codable, Sendable, Equatable {
    public let overrides: [String: String]
    public init(overrides: [String: String]) { self.overrides = overrides }
}

public struct WorktreeSetAutoArchiveParams: Codable, Sendable {
    public let worktreeID: UUID
    public let enabled: Bool
    public init(worktreeID: UUID, enabled: Bool) {
        self.worktreeID = worktreeID; self.enabled = enabled
    }
}

public struct ConfigSetAutoArchiveDefaultParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

public struct WorktreeSetAutoHibernateParams: Codable, Sendable {
    public let worktreeID: UUID
    public let enabled: Bool
    public init(worktreeID: UUID, enabled: Bool) {
        self.worktreeID = worktreeID; self.enabled = enabled
    }
}

/// Pin or unpin a worktree for the sidebar dock. The `pinnedAt` timestamp is
/// stamped daemon-side, so pin ORDER is server-assigned and consistent across
/// clients — the client only says whether it wants the pin on or off.
public struct WorktreeSetPinParams: Codable, Sendable {
    public let worktreeID: UUID
    public let pinned: Bool
    public init(worktreeID: UUID, pinned: Bool) {
        self.worktreeID = worktreeID; self.pinned = pinned
    }
}

/// Params for `worktree.reorderPins`. The dock is one flat cross-repo list, so
/// there is no repoID scoping (unlike `WorktreeReorderParams`).
public struct WorktreeReorderPinsParams: Codable, Sendable {
    public let worktreeIDs: [UUID]
    public init(worktreeIDs: [UUID]) {
        self.worktreeIDs = worktreeIDs
    }
}

public struct ConfigSetAutoHibernateDefaultParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setAutoResumeOnLimitReset` — the session-limit
/// auto-resume gate (default OFF). Disabling cancels all pending resumes.
public struct ConfigSetAutoResumeOnLimitResetParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setAutoResumeOnApiError` — the transient-API-error
/// auto-continue gate (default OFF). Disabling cancels only pending
/// `api_error`-scoped resumes (session-limit rows are untouched).
public struct ConfigSetAutoResumeOnApiErrorParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setScratchInstructions` — the global scratch-space
/// system-prompt override. `nil` (or blank) resets to the built-in default.
public struct ConfigSetScratchInstructionsParams: Codable, Sendable {
    public let instructions: String?
    public init(instructions: String?) { self.instructions = instructions }
}

/// Params for `config.setScratchRenamePrompt` — the global scratch-space
/// rename-nudge override. `nil` (or blank) resets to the built-in default.
public struct ConfigSetScratchRenamePromptParams: Codable, Sendable {
    public let renamePrompt: String?
    public init(renamePrompt: String?) { self.renamePrompt = renamePrompt }
}

/// Params for `config.setScratchProfileOverride` — the global model-profile
/// override applied to scratch terminal spawns. `nil` clears the override.
public struct ConfigSetScratchProfileOverrideParams: Codable, Sendable {
    public let profileID: UUID?
    public init(profileID: UUID?) { self.profileID = profileID }
}

// MARK: - Session Hibernation

/// Params for `terminal.hibernate` — manually hibernate one Claude terminal
/// (kill its process, keep the tmux window). Subject to the running/permission
/// rails but not keep-warm or idle-time.
public struct TerminalHibernateParams: Codable, Sendable {
    public let terminalID: UUID
    public init(terminalID: UUID) {
        self.terminalID = terminalID
    }
}

/// Params for `terminal.wake` — respawn `claude --resume <id>` in the
/// hibernated terminal's kept-alive tmux window. Idempotent: waking a
/// non-hibernated terminal is a no-op.
public struct TerminalWakeParams: Codable, Sendable {
    public let terminalID: UUID
    /// Initial tmux window size in cells (see TerminalSwapProfileParams).
    public let cols: Int?
    public let rows: Int?
    /// Opt-in: when the pinned profile no longer resolves, resume on the ambient
    /// default login instead of failing with `.profileMissing`. nil == false ==
    /// strict (the default). Set true only on an explicit user retry.
    public let fallbackToDefaultProfile: Bool?
    /// Optional prompt delivered as a trailing argv to `claude --resume` —
    /// atomic with the respawn. It reaches ONLY a session this call actually
    /// woke; on the idempotent no-op paths (already awake / wake in flight)
    /// it is never delivered anywhere, which is what makes it safe for
    /// autonomous callers racing a human wake.
    public let prompt: String?
    public init(terminalID: UUID, cols: Int? = nil, rows: Int? = nil, fallbackToDefaultProfile: Bool? = nil, prompt: String? = nil) {
        self.terminalID = terminalID
        self.cols = cols
        self.rows = rows
        self.fallbackToDefaultProfile = fallbackToDefaultProfile
        self.prompt = prompt
    }
}

/// Result payload for `terminal.wake`.
public struct TerminalWakeResult: Codable, Sendable {
    /// true — this call respawned `claude --resume` (the terminal was parked);
    /// false — idempotent no-op (already awake, or another wake in flight), or,
    /// for the daemon's own session restore pass, a row that no longer meets the
    /// pass's condition. A `prompt` param is delivered only when true.
    public let woken: Bool
    /// The session incarnation this respawn minted, planted in the spawned
    /// process's environment as `TBD_TERMINAL_INCARNATION_ID` and echoed back on
    /// that process's hooks.
    ///
    /// Populated **only** on the `woken: true` path, where a spawn actually
    /// happened. Nil on every no-op, because there is no spawn to name — and a
    /// caller that scoped a wait to this id would otherwise wait on somebody
    /// else's session.
    ///
    /// Optional for wire compatibility in both directions: an older daemon sends
    /// no field, and a caller that does not know about one ignores it.
    public let sessionIncarnationID: UUID?
    public init(woken: Bool, sessionIncarnationID: UUID? = nil) {
        self.woken = woken
        self.sessionIncarnationID = sessionIncarnationID
    }
}

/// Params for `terminal.completions` — what slash commands, skills and subagents
/// this terminal's Claude session knows about.
///
/// A terminal id and nothing else: the daemon already holds that session's
/// profile config directory, spawn environment, working directory and child pid,
/// and the app does not link the daemon library. Asking the app to supply any of
/// them would move a daemon fact into a client that would then get it wrong.
public struct TerminalCompletionsParams: Codable, Sendable, Equatable {
    public let terminalID: UUID
    public init(terminalID: UUID) { self.terminalID = terminalID }
}

/// One completable command, skill or plugin item, as the composer's menu shows
/// it.
///
/// Named the way Claude Code's own control protocol names them — the probe's
/// `initialize` response returns `name`, `description`, `argumentHint` and an
/// optional `aliases` — so nothing has to be translated on the way through, and
/// the filesystem scan fills the same shape from frontmatter.
public struct CompletionCommand: Codable, Sendable, Equatable {
    /// Fully qualified, including any `plugin:name` namespace, exactly as the
    /// user must type it.
    public let name: String
    /// The one-line description the menu row shows. May be empty.
    public let description: String
    /// What arguments the command takes, shown as an inline placeholder once a
    /// space follows the token. Absent for a command that takes none.
    public let argumentHint: String?
    /// Alternate names that select the same command. Empty rather than nil so
    /// every consumer iterates one shape.
    public let aliases: [String]

    public init(
        name: String, description: String,
        argumentHint: String? = nil, aliases: [String] = []
    ) {
        self.name = name
        self.description = description
        self.argumentHint = argumentHint
        self.aliases = aliases
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        argumentHint = try c.decodeIfPresent(String.self, forKey: .argumentHint)
        aliases = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
    }
}

/// One subagent, offered under the at-sign.
public struct CompletionAgent: Codable, Sendable, Equatable {
    public let name: String
    public let description: String
    public init(name: String, description: String) {
        self.name = name
        self.description = description
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
    }
}

/// How current the inventory is.
///
/// Reported so a caller can tell a served cache from a re-probe, and a probe
/// from the degraded answer — never so the UI can render three different menus.
/// The app treats every shape identically.
public enum CompletionFreshness: String, Codable, Sendable {
    /// Produced by this request.
    case fresh
    /// Served from cache; the fingerprint said nothing had changed.
    case stale
    /// The probe failed or timed out and the filesystem scan answered instead.
    case fallback
}

/// Which mechanism produced the inventory.
public enum CompletionSource: String, Codable, Sendable {
    /// The session's own Claude Code answered an `initialize` control request.
    case probe
    /// A filesystem scan of the same directories. Lists everything except
    /// built-ins, because only the binary knows those.
    case scan
}

/// Result of `terminal.completions`.
public struct TerminalCompletionsResult: Codable, Sendable, Equatable {
    public let commands: [CompletionCommand]
    public let agents: [CompletionAgent]
    public let freshness: CompletionFreshness
    public let source: CompletionSource

    public init(
        commands: [CompletionCommand], agents: [CompletionAgent],
        freshness: CompletionFreshness, source: CompletionSource
    ) {
        self.commands = commands
        self.agents = agents
        self.freshness = freshness
        self.source = source
    }
}

/// Params for `terminal.setKeepWarm` — pin/unpin a terminal against
/// auto-hibernation.
public struct TerminalSetKeepWarmParams: Codable, Sendable {
    public let terminalID: UUID
    public let keepWarm: Bool
    public init(terminalID: UUID, keepWarm: Bool) {
        self.terminalID = terminalID
        self.keepWarm = keepWarm
    }
}

/// Params for `config.setAutoHibernate` — master enable + idle-timeout minutes
/// for the auto-hibernate idle timer.
public struct ConfigSetAutoHibernateParams: Codable, Sendable {
    public let enabled: Bool
    public let idleMinutes: Int
    public init(enabled: Bool, idleMinutes: Int) {
        self.enabled = enabled
        self.idleMinutes = idleMinutes
    }
}

/// Params for `config.setDeliveryVerification` — the delivery-acknowledgement
/// soak flag (default OFF, fleet-supervision design §12). This is the
/// operator's enable path for the soak, and **enabling it means restarting the
/// daemon afterwards**: the column is read per `--verify` send, but the
/// observation machinery it gates is wired once at startup. Until that restart
/// `--verify` is refused with a message saying so. Turning it off makes
/// `--verify` a refusal again on the next send, with no restart.
public struct ConfigSetDeliveryVerificationParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setQueuedPrompt` — the queued-prompt soak flag (default
/// OFF, design 2026-08-10). Read fresh at spawn time and on every
/// `worktree.setPendingPrompt`, so no daemon restart is required.
///
/// Sending either value is an explicit gesture: the backing column is NULL
/// until this verb writes to it, and a written `false` stays off even after the
/// shipped default graduates.
public struct ConfigSetQueuedPromptParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setSessionRestore` — the session restore flag (default
/// OFF, design 2026-11-06). The restore pass reads it at startup and before
/// each later batch, so no daemon restart is required.
///
/// Sending either value is an explicit gesture: the backing column is NULL
/// until this verb writes to it, and a written `false` stays off even after the
/// shipped default graduates.
public struct ConfigSetSessionRestoreParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setClaudeCloud` — the Claude cloud sessions gate
/// (design 2026-08-15 §7, default OFF). A second gate inside
/// `remote_backends_enabled`, never a bypass.
///
/// Sending either value is an explicit gesture: the backing column is NULL
/// until this verb writes to it, and a written `false` stays off even after the
/// shipped default graduates.
public struct ConfigSetClaudeCloudParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `worktree.setPendingPrompt` — park the text the operator composed
/// while the worktree was still being created (design 2026-08-10). Sent as a
/// second, independent RPC after `worktree.create` is already in flight; it
/// never participates in creation.
///
/// `text: nil` unparks without delivering. A second call replaces the first —
/// this is one prompt per worktree, not a queue.
public struct WorktreeSetPendingPromptParams: Codable, Sendable, Equatable {
    public let worktreeID: UUID
    public let text: String?
    /// Whether delivery ends with Enter. **Opt-in, defaulting to `false`**:
    /// staged text costs the operator one keypress, while a turn nobody asked
    /// for cannot be taken back — and a submitted delivery is no more verifiable
    /// than an unsubmitted one, so the safer answer is also the honest one. A
    /// client that omits the key gets staging.
    public let submit: Bool

    public init(worktreeID: UUID, text: String?, submit: Bool = false) {
        self.worktreeID = worktreeID
        self.text = text
        self.submit = submit
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        worktreeID = try c.decode(UUID.self, forKey: .worktreeID)
        text = try c.decodeIfPresent(String.self, forKey: .text)
        submit = try c.decodeIfPresent(Bool.self, forKey: .submit) ?? false
    }
}

/// Result of `worktree.setPendingPrompt` — which of the two delivery paths the
/// prompt was committed to, decided once by whether the primary agent had
/// already spawned when the prompt arrived.
///
/// Encoded as `{"status": …}` plus a `reason` on refusals rather than as a
/// synthesized enum payload, so a status this build does not recognise decodes
/// as a refusal naming it instead of throwing.
public enum WorktreeSetPendingPromptResult: Codable, Sendable, Equatable {
    /// Written to the column, to be typed into the primary agent once its pane
    /// comes up. The common case — and the certain one while a `preSession`
    /// hook is still running.
    ///
    /// It promises that the text is parked and that this daemon session holds
    /// the licence to deliver it, not that delivery will succeed: the readiness
    /// ceiling starts only when the pane exists, and an outcome that is not a
    /// successful paste leaves the text in the column with a notification.
    case parkedForSpawn
    /// The primary agent is already up, so the prompt is armed against its
    /// readiness signal and will be pasted verbatim.
    case awaitingReady
    /// Nothing was parked. Carries an operator-readable reason — the flag being
    /// off, a worktree that does not exist, and so on.
    case refused(reason: String)

    private enum CodingKeys: String, CodingKey { case status, reason }
    private enum Status: String { case parkedForSpawn, awaitingReady, refused }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .parkedForSpawn:
            try c.encode(Status.parkedForSpawn.rawValue, forKey: .status)
        case .awaitingReady:
            try c.encode(Status.awaitingReady.rawValue, forKey: .status)
        case .refused(let reason):
            try c.encode(Status.refused.rawValue, forKey: .status)
            try c.encode(reason, forKey: .reason)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try c.decode(String.self, forKey: .status)
        switch Status(rawValue: raw) {
        case .parkedForSpawn: self = .parkedForSpawn
        case .awaitingReady: self = .awaitingReady
        case .refused:
            self = .refused(reason: try c.decodeIfPresent(String.self, forKey: .reason)
                ?? "refused")
        case nil:
            // A newer daemon answered with a path this build has no idea how to
            // wait on. "Not parked" is the safe reading.
            self = .refused(reason: "unrecognized pending-prompt status '\(raw)'")
        }
    }
}

/// Params for `config.setAutoCloseSetup` — whether the setup-hook tab closes
/// itself after a clean run (default ON; an explicit off survives). Read fresh
/// at spawn time; applies to the next worktree creation, no daemon restart
/// required.
public struct ConfigSetAutoCloseSetupParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setAutoTrustWorktrees` — pre-accept Claude's folder-trust
/// dialog for TBD-created worktrees (default ON). Read fresh at every Claude
/// spawn/wake, so the change applies to the next one; no daemon restart needed.
/// Turning it off never un-trusts an already-seeded path.
public struct ConfigSetAutoTrustWorktreesParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setClaudeChromeEnabled` — whether every Claude command
/// TBD builds carries `--chrome` (default ON, design 2026-12-09). Off adds
/// nothing, so each profile's own "Enabled by default" Chrome setting decides.
/// Read when each spawn path builds its command, so the change applies at the
/// next start or resume; no daemon restart needed.
///
/// Sending either value is an explicit gesture: the backing column is NULL
/// until this verb writes to it, and a written value survives any later change
/// to the shipped default.
public struct ConfigSetClaudeChromeEnabledParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setClaudeSkipPermissionsEnabled` — whether TBD launches
/// Claude with `--dangerously-skip-permissions` (default ON). Every Claude
/// spawn path reads it when it builds the command, so the change applies to
/// each session's next start or resume; no daemon restart is needed, and a
/// running session keeps the mode it started in.
///
/// Sending either value is an explicit gesture: the backing column is NULL
/// until this verb writes to it, and a written value survives a later change
/// to the shipped default.
///
/// Named without the method's trailing `Enabled`: the symmetrical
/// `ConfigSetClaudeSkipPermissionsEnabledParams` is 43 characters and
/// SwiftLint's `type_name` rule caps the length at 40.
public struct ConfigSetClaudeSkipPermissionsParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setClaudeCrossAccountResumeEnabled` — whether TBD turns
/// off Claude Code's "This session belongs to another account" dialog (default
/// ON, design 2026-12-22). Off adds nothing. The change applies to each
/// session's next start or resume; no daemon restart is needed.
///
/// Sending either value is an explicit gesture: the backing column is NULL
/// until this verb writes to it, and a written value survives a later change
/// to the shipped default.
///
/// Named without the method's trailing `Enabled`, which would pass the 40
/// characters SwiftLint's `type_name` rule allows.
public struct ConfigSetClaudeCrossAccountResumeParams: Codable, Sendable {
    public let enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setGCEnabled` — the orphan-GC master switch.
public struct ConfigSetGCEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setGCProfileDirsEnabled` — the gate for the profile-dir
/// collector, which reclaims orphaned `~/tbd/profiles/<uuid>/` directories
/// (default OFF during soak, on top of the GC master switch).
public struct ConfigSetGCProfileDirsEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setGCRetainedTranscriptsEnabled` — the gate on the
/// `OrphanGC` leg that reclaims retained-transcript residue: files under
/// `~/tbd/transcripts/` that no row references, and rows whose `expires_at` has
/// passed (default OFF during soak, on top of the GC master switch). This is
/// how the soak is turned on. A separate opt-in from `remote_delete_enabled`:
/// that gate destroys a session on a provider, this one reclaims TBD's own
/// local residue, and opting into either must never opt into the other. Design:
/// `docs/specs/2026-09-02-remote-session-delete-and-transcript-exchange-design.md`.
public struct ConfigSetGCRetainedTranscriptsParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setRemoteDeleteEnabled` — the gate on `remote.delete`,
/// the verb that destroys a provider-hosted session (default OFF during soak).
/// This is how the soak is turned on: without it the one irreversible verb
/// would be the one reachable only by hand-editing `~/tbd/state.db`. Design:
/// `docs/specs/2026-09-02-remote-session-delete-and-transcript-exchange-design.md`.
public struct ConfigSetRemoteDeleteEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setProfileBalancingEnabled` — the gate for profile
/// balancing across multiple Claude accounts, the launch policy that spreads new
/// sessions across the profiles with the most room (default OFF during soak).
/// Design: `docs/specs/2026-09-05-account-load-balancing-design.md` §6.
public struct ConfigSetProfileBalancingEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setProfileBalancingUsageCeiling`. `percent` must lie in
/// `ProfilePoolPolicy.usageCeilingRange`; nil restores the shipped default.
public struct ConfigSetBalancingUsageCeilingParams: Codable, Sendable {
    public var percent: Int?
    public init(percent: Int?) { self.percent = percent }
}

/// Params for `config.setProfileBalancingMaxReadingAge`. `seconds` must lie in
/// `ProfilePoolPolicy.maxReadingAgeRange`; nil restores each credential kind's
/// own window.
public struct ConfigSetBalancingMaxReadingAgeParams: Codable, Sendable {
    public var seconds: Int?
    public init(seconds: Int?) { self.seconds = seconds }
}

/// Params for `config.setPRPollScheduleEnabled` — the gate for schedule-based PR
/// polling, which checks each pull request as often as its status needs within
/// a GitHub API budget instead of every worktree on a fixed interval (default
/// OFF during soak). Design: `docs/specs/2026-10-01-pr-polling-schedule-design.md`.
public struct ConfigSetPRPollScheduleEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setTranscriptPromptAnswerEnabled` — the gate for
/// answering Claude's question and permission dialogs from the transcript
/// (default OFF during soak). Design:
/// `docs/specs/2026-10-09-transcript-prompt-answer-design.md`.
public struct ConfigSetPromptAnswerParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setComposerDraftEnabled` — the gate for saving and
/// restoring a Claude session's unsent prompt-box text (default OFF during
/// soak). Design: `docs/specs/2026-10-19-tbd-session-mod-design.md`.
public struct ConfigSetComposerDraftEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setStartAdmissionEnabled` — the start admission gate (default OFF).
public struct ConfigSetStartAdmissionEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setHolderClaimReconcileEnabled` — the holder viewer-claim
/// reconcile gate (default OFF during soak). Design:
/// `docs/specs/2026-10-25-holder-claim-reconcile-design.md`.
public struct ConfigSetHolderClaimReconcileParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// What `agents.background` does.
public enum AgentBackgroundAction: String, Codable, Sendable {
    case on
    case off
    case status
}

/// Params for `agents.background`. `durationSeconds` is required for `on`
/// (at most `AgentBackgroundLimits.maximumLeaseSeconds`) and ignored otherwise.
public struct AgentsBackgroundParams: Codable, Sendable {
    public var action: AgentBackgroundAction
    public var durationSeconds: Int?
    public init(action: AgentBackgroundAction, durationSeconds: Int? = nil) {
        self.action = action
        self.durationSeconds = durationSeconds
    }
}

/// The longest lease `agents.background` accepts.
public enum AgentBackgroundLimits {
    public static let maximumLeaseSeconds = 2 * 60 * 60
}

/// Result of `agents.background`: whether a lease is active, when it ends, and
/// how many processes TBD has lowered and not yet restored.
public struct AgentsBackgroundResult: Codable, Sendable, Equatable {
    public var active: Bool
    public var leaseEndsAt: Date?
    public var loweredCount: Int
    public init(active: Bool, leaseEndsAt: Date? = nil, loweredCount: Int = 0) {
        self.active = active
        self.leaseEndsAt = leaseEndsAt
        self.loweredCount = loweredCount
    }
}

/// Params for `config.setAgentBackgroundEnabled` — the agent background priority command (default OFF).
public struct ConfigSetAgentBackgroundEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setSessionModUsageEnabled` — the gate for recording a
/// Claude session's context window, rate limits and cost through the session
/// mod (default OFF during soak). Design:
/// `docs/specs/2026-10-20-session-usage-mod-feature-design.md`.
public struct ConfigSetSessionModUsageEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setRemoteTranscriptLiveSyncEnabled` — the gate for
/// tail-first loading, earlier-history loading and hint-driven background
/// sync of remote session transcripts (default OFF during soak). Design:
/// `docs/specs/2026-09-25-remote-session-transcript-design.md` § Gating.
public struct ConfigSetRemoteLiveSyncEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setCloneCheckoutEnabled`.
public struct ConfigSetCloneCheckoutEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setDaemonLaunchHelperEnabled`.
public struct ConfigSetDaemonLaunchHelperEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `modelProfile.setPoolOptOut` — the per-profile opt-out from the
/// balancing pool (design 2026-09-05 §4). Not a feature flag; no graduation.
public struct ModelProfileSetPoolOptOutParams: Codable, Sendable {
    public var id: UUID
    public var optOut: Bool
    public init(id: UUID, optOut: Bool) {
        self.id = id
        self.optOut = optOut
    }
}

/// Params for `config.setGCOrphanProcessesEnabled` — the gate for the
/// orphaned-process collector, which reclaims processes that outlived the
/// worktree they were rooted in (default OFF during soak, on top of the GC
/// master switch). Design: `docs/specs/2026-08-18-orphan-process-gc-design.md`.
public struct ConfigSetGCOrphanProcessesEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setGCHangStacksEnabled` — the gate for the hang-stack
/// reclaimer, which bounds `~/Library/Logs/TBD/hang-stacks/` by age and by
/// count (default OFF during soak, on top of the GC master switch). The same
/// flag also governs the app-side write-time cap, so one switch answers "is the
/// reclaimer on?". Design:
/// `docs/specs/2026-08-29-hang-stack-reclaimer-design.md`.
public struct ConfigSetGCHangStacksEnabledParams: Codable, Sendable {
    public var enabled: Bool
    public init(enabled: Bool) { self.enabled = enabled }
}

/// Params for `config.setRemoteCreateDefaults` — the machine-wide remote
/// create-param defaults, keyed by the provider's own field names.
public struct SetGlobalRemoteCreateDefaultsParams: Codable, Sendable, Equatable {
    public let defaults: [String: String]
    public init(defaults: [String: String]) { self.defaults = defaults }
}

/// Params for `repo.setRemoteCreateDefaults` — per-repo remote create-param
/// defaults, keyed by the provider's own field names.
public struct SetRepoRemoteCreateDefaultsParams: Codable, Sendable, Equatable {
    public let repoID: UUID
    public let defaults: [String: String]
    public init(repoID: UUID, defaults: [String: String]) {
        self.repoID = repoID
        self.defaults = defaults
    }
}

/// Params for `repo.setEnvOverrides` — per-repo free-form env overrides.
public struct SetRepoEnvOverridesParams: Codable, Sendable, Equatable {
    public let repoID: UUID
    public let overrides: [String: String]
    public init(repoID: UUID, overrides: [String: String]) {
        self.repoID = repoID
        self.overrides = overrides
    }
}

/// Params for `modelProfile.setEnvOverrides` — per-profile free-form env overrides.
public struct SetProfileEnvOverridesParams: Codable, Sendable, Equatable {
    public let profileID: UUID
    public let overrides: [String: String]
    public init(profileID: UUID, overrides: [String: String]) {
        self.profileID = profileID
        self.overrides = overrides
    }
}

public struct TerminalSuspendParams: Codable, Sendable {
    public let terminalID: UUID
    public init(terminalID: UUID) { self.terminalID = terminalID }
}

/// Params for `attach.request` — ask the daemon to vend a holder-backed
/// session's pty descriptor. `terminalID` names the session; `worktreeID`,
/// `paneID` and `attachID` ride back in the vend header, which is what the
/// app's sidecar demux keys on.
public struct AttachRequestParams: Codable, Sendable {
    public let worktreeID: UUID
    public let paneID: String
    public let windowID: String
    /// Per-request nonce minted by the app and echoed back in the vend
    /// header, so the app's sidecar demux can tell two in-flight attaches for
    /// the SAME session apart: without the nonce, a superseded attach's
    /// descriptor could be delivered to the fresh attach's waiter if it
    /// arrived first.
    public let attachID: UUID
    /// The terminal being attached.
    ///
    /// A holder-backed row has no tmux coordinates at all — its `tmuxServer`,
    /// `tmuxWindowID` and `tmuxPaneID` are the empty string by construction —
    /// so nothing else in these params can name the session. The daemon
    /// resolves the row from this and attaches only a holder-backed one.
    /// Optional for wire compatibility: a request without it is answered
    /// "unavailable".
    public let terminalID: UUID?
    /// This request's place in the app's attach count: the app numbers every
    /// `attach.request` it sends, from 1 and up by one, per app process.
    ///
    /// Holder transport only. The daemon records it on the pending attach and
    /// keeps it on the claim that attach becomes, and `holder.reconcileClaims`
    /// sweeps only claims whose seq is at or below the sweep's `throughSeq` —
    /// so a sweep can never take back an attach the app numbered after it
    /// built its held set, whichever of the two RPCs arrives first. Optional
    /// for wire compatibility: an older app sends none, and a claim without
    /// one is never swept.
    public let attachSeq: UInt64?
    /// The size, in columns and rows, of the terminal the snapshot will be fed
    /// into.
    ///
    /// Holder transport only. The snapshot preamble replays the history one
    /// row per line and ends with an absolute cursor position, so it rebuilds
    /// the screen only in a receiver of the emulator's own size. The emulator
    /// is still at its previous viewer's size, so the daemon resizes the
    /// session, emulator and tty both, to this grid before it writes the
    /// snapshot. Optional for wire compatibility: an older app sends neither,
    /// and a request without both leaves the session at the size it had.
    public let cols: Int?
    public let rows: Int?
    public init(
        worktreeID: UUID, paneID: String, windowID: String, attachID: UUID,
        terminalID: UUID? = nil, attachSeq: UInt64? = nil,
        cols: Int? = nil, rows: Int? = nil
    ) {
        self.worktreeID = worktreeID
        self.paneID = paneID
        self.windowID = windowID
        self.attachID = attachID
        self.terminalID = terminalID
        self.attachSeq = attachSeq
        self.cols = cols
        self.rows = rows
    }
}

/// Result of `attach.request`.
public struct AttachRequestResult: Codable, Sendable {
    /// One of "pending" (fd vended; waiting for attach.ready),
    /// "unavailable" (the request names no holder-backed terminal, or this
    /// daemon has no holder transport), or
    /// `holderSessionEndedStatus` (a holder attach whose session's holder
    /// process is gone, so there is nothing left to attach to).
    public let status: String
    /// The status a holder attach answers when the session has no reader and
    /// its recorded holder process is no longer running. Distinct from an
    /// error because the app tells the user something different: not "try
    /// again", but "this session has ended".
    public static let holderSessionEndedStatus = "ended"
    /// The least holder-attach generation a daemon that randomizes its
    /// generations ever mints: 2^32.
    ///
    /// **The contract it offers clients: a client may safely resend a
    /// handback (`pane.detach`) for a holder attach generation at or above
    /// this floor, and only for such a generation.** A daemon that mints one
    /// starts each process's count at a random base drawn from
    /// [2^32, 2^48 − 2^32), so the generation never matches a claim in a daemon
    /// process that counts from 1 — those never reach the floor — and matches
    /// one in another randomizing process only if two random 48-bit bases land
    /// within a session's few attaches of each other. A resend that reaches a
    /// daemon other than the one that minted it therefore finds no claim to
    /// hand back. A generation below the floor may repeat across daemon
    /// processes, and resending it could hand back a different viewer's claim.
    public static let uniqueGenerationFloor: UInt64 = 1 << 32
    /// Generation of the vended attach ("pending" only). The app echoes it
    /// back in `attach.ready` and `pane.detach` so a stale ack or detach — a
    /// closing view racing a fresh attach for the same session — cannot act on
    /// the newer attach. Optional for wire back-compat with older daemons.
    public let generation: UInt64?
    /// The screen that was already on the session, as the escape-sequence
    /// stream that reconstructs it ("pending" only).
    ///
    /// It rides the RPC result rather than the vended descriptor because it
    /// must be fed to the terminal *before* the viewer goes live on that
    /// descriptor: a preamble interleaved with live output would paint the
    /// session's past over its present. Optional for wire back-compat with
    /// older daemons.
    public let snapshotPreamble: Data?
    public init(status: String, generation: UInt64? = nil, snapshotPreamble: Data? = nil) {
        self.status = status
        self.generation = generation
        self.snapshotPreamble = snapshotPreamble
    }
}

/// Params for `holder.reconcileClaims` — the app's statement of which holder
/// sessions it holds, sent on every poll tick. Design:
/// docs/specs/2026-10-25-holder-claim-reconcile-design.md.
public struct HolderReconcileClaimsParams: Codable, Sendable, Equatable {
    /// The app's process. Before it takes any claim back, the daemon resolves
    /// it to a process identity (pid, start time and executable) and compares
    /// that with the claim's owner, so a pid it cannot resolve, or one that
    /// was reused, takes nothing back. While `holder_claim_reconcile_enabled`
    /// is off, the daemon does not resolve it: `wouldTakeBack` is matched by
    /// pid alone, so it can also name a claim of an earlier process that held
    /// the same pid.
    public let appPID: Int32
    /// The terminals the app holds a descriptor for, or has an attach in
    /// flight for. The daemon never takes back a claim on one of these.
    public let held: [UUID]
    /// The highest `AttachRequestParams.attachSeq` the app had sent when it
    /// built `held`. A claim whose seq is above it, or that has none, is
    /// outside this sweep.
    public let throughSeq: UInt64
    public init(appPID: Int32, held: [UUID], throughSeq: UInt64) {
        self.appPID = appPID
        self.held = held
        self.throughSeq = throughSeq
    }
}

/// Result of `holder.reconcileClaims`. At most one of the two lists is
/// non-empty: which one depends on `holder_claim_reconcile_enabled`.
public struct HolderReconcileClaimsResult: Codable, Sendable, Equatable {
    /// The sessions the daemon took back (flag on).
    public let takenBack: [UUID]
    /// The sessions the daemon would have taken back, while the flag is off.
    /// Nothing was changed for them.
    public let wouldTakeBack: [UUID]
    public init(takenBack: [UUID] = [], wouldTakeBack: [UUID] = []) {
        self.takenBack = takenBack
        self.wouldTakeBack = wouldTakeBack
    }
}

/// Params for `attach.ready` — the app's ack that it holds the vended
/// descriptor, which makes the session the viewer's.
public struct AttachReadyParams: Codable, Sendable {
    public let worktreeID: UUID
    public let paneID: String
    /// The attach generation this ready acknowledges (echoed from
    /// `AttachRequestResult.generation`). The daemon refuses an ack without
    /// one: there would be nothing to check it against, and confirming the
    /// wrong attach would release a reader a live attach depends on. Optional
    /// only for wire back-compat.
    public let generation: UInt64?
    /// The terminal being acknowledged. Present for the same reason as on
    /// `AttachRequestParams`: a holder row carries no pane coordinates, so
    /// nothing else in these params names the session.
    public let terminalID: UUID?
    public init(
        worktreeID: UUID, paneID: String, generation: UInt64? = nil, terminalID: UUID? = nil
    ) {
        self.worktreeID = worktreeID
        self.paneID = paneID
        self.generation = generation
        self.terminalID = terminalID
    }
}

/// Params for `pane.detach` — the app has closed its descriptor for a
/// holder-backed session, so the daemon takes the session back.
public struct PaneDetachParams: Codable, Sendable {
    public let worktreeID: UUID
    public let paneID: String
    /// The attach generation this detach targets (from
    /// `AttachRequestResult.generation`). The daemon hands back only the
    /// attach it names, so a stale detach from a closing view cannot take the
    /// session from a newer attach. A detach without one is logged and leaves
    /// the claim in place.
    public let generation: UInt64?
    /// The session being handed back. A holder row carries no tmux
    /// coordinates at all, so this — not `worktreeID`/`paneID` — is the key
    /// the daemon resolves. A detach without it is a no-op.
    public let terminalID: UUID?
    /// The screen the viewer is handing back, as the byte stream that
    /// reconstructs it — the mirror of `AttachRequestResult.snapshotPreamble`,
    /// produced by the same `GhosttySnapshotWriter` in the other direction.
    ///
    /// It is what keeps the daemon's model of the session from being frozen at the instant the viewer arrived: the jiggle
    /// that follows heals only programs that repaint, so a plain shell would
    /// otherwise hand back nothing at all. Absent or empty is tolerated — the
    /// detach still releases the session — and costs exactly the screen.
    public let snapshotPreamble: Data?
    public init(
        worktreeID: UUID, paneID: String, generation: UInt64? = nil,
        terminalID: UUID? = nil, snapshotPreamble: Data? = nil
    ) {
        self.worktreeID = worktreeID
        self.paneID = paneID
        self.generation = generation
        self.terminalID = terminalID
        self.snapshotPreamble = snapshotPreamble
    }
}

/// Params for `pane.resize` — the app's debounced desired size for one
/// holder-backed session.
public struct PaneResizeParams: Codable, Sendable {
    public let worktreeID: UUID
    public let windowID: String
    public let cols: Int
    public let rows: Int
    /// The session being resized, and the key the daemon resolves: a holder
    /// row has no tmux coordinates at all, so its `windowID` is the empty
    /// string. A resize without it is a no-op. Optional and defaulted for wire
    /// compatibility.
    public let terminalID: UUID?
    public init(
        worktreeID: UUID, windowID: String, cols: Int, rows: Int, terminalID: UUID? = nil
    ) {
        self.worktreeID = worktreeID
        self.windowID = windowID
        self.cols = cols
        self.rows = rows
        self.terminalID = terminalID
    }
}

/// Result of `daemon.capabilities` — feature flags the app cannot derive
/// locally (it is launched via `open`, which drops shell env, so it cannot
/// read the daemon's gate variables itself).
public struct DaemonCapabilitiesResult: Codable, Sendable {
    /// Whether the setup-hook tab auto-closes after a clean run (default ON,
    /// resolved through `Config.autoCloseSetupDefault`). Re-evaluated by the
    /// daemon on every call.
    public let autoCloseSetupEnabled: Bool
    /// Whether delivery acknowledgement is armed (`delivery_verification_enabled`,
    /// design §12). Default OFF while it soaks. This is the read-back for the
    /// soak's enable path: while it is false, `terminal.send --verify` is
    /// refused rather than quietly downgraded. Re-evaluated on every call.
    public let deliveryVerificationEnabled: Bool
    /// Whether TBD pre-accepts Claude's folder-trust dialog for the worktrees of
    /// registered repos — the ones TBD created plus the repo's own checkout, but
    /// never a fork-PR-head checkout (default ON). Re-evaluated by the daemon on
    /// every call.
    public let autoTrustWorktrees: Bool
    /// Whether `config.remoteBackendsEnabled` is currently set. Default OFF
    /// while the feature soaks (Task 7). The app can already read this off
    /// `Config`, but this lets `remoteBackendsLive` sit next to it in one
    /// payload — see that field's doc comment for why both are needed.
    public let remoteBackendsEnabled: Bool
    /// Whether the daemon actually constructed a `RemoteProviderManager` at
    /// boot — `false` when the flag is off, AND when the flag is on but was
    /// flipped on after the daemon last started (it only constructs the
    /// manager at boot; see `Daemon.swift`). Lets the app distinguish "flag
    /// on and live" from "flag on but needs a restart" without calling a
    /// `remote.*` verb and parsing its error string.
    ///
    /// True from the moment the manager is *constructed*, not from when it
    /// has finished describing providers — so during the brief boot window
    /// before `remoteManager.start()` completes, `remoteBackendsLive` can be
    /// true while the provider list is still empty. Fine for the
    /// restart-required distinction this field exists for; just don't read
    /// it as "at least one provider is up."
    public let remoteBackendsLive: Bool
    /// Whether the queued prompt at worktree creation is enabled (design
    /// 2026-08-10). Default OFF while it soaks. The app gates the whole modal
    /// on this — with it false, creation behaves exactly as it did before.
    /// Re-evaluated on every call, and resolved through
    /// `Config.queuedPromptDefault`, so an install that never touched the
    /// toggle reports whatever the shipped default currently is.
    public let queuedPromptEnabled: Bool
    /// Whether the Claude cloud sessions gate is currently set (design
    /// 2026-08-15 §7). Default OFF while it soaks. Resolved through
    /// `Config.claudeCloudEnabledDefault`, so an install that never touched the
    /// toggle reports whatever the shipped default currently is.
    public let claudeCloudEnabled: Bool
    /// Whether the daemon actually wired the built-in cloud provider at boot.
    /// `false` when either gate was off at that moment — AND when the flag was
    /// flipped on afterwards, since the provider manager is constructed only at
    /// boot and flipping a flag cannot conjure a provider into a running actor.
    /// Lets the app say "on, but needs a restart" without calling a `remote.*`
    /// verb and parsing its error string, exactly as `remoteBackendsLive` does
    /// for the outer flag.
    public let claudeCloudLive: Bool
    /// Whether `remote.delete` is permitted (`remote_delete_enabled`). Default
    /// OFF while it soaks. The app gates the Delete item on this, so with it
    /// false the destructive action is not offered at all rather than offered
    /// and refused — resolved through `Config.remoteDeleteEnabledDefault`, so
    /// an install that never touched the toggle reports whatever the shipped
    /// default currently is.
    public let remoteDeleteEnabled: Bool
    /// The daemon's `update_mode` — `off`, `check` or `auto`. Default `off`
    /// while it soaks. The app's Settings picker reads this rather than
    /// `config.get` so the toggle and the daemon can never disagree about which
    /// of them last wrote the column.
    public let updateMode: UpdateMode
    /// Whether this daemon could actually put a new session on a holder — that
    /// is, whether it located the `TBDHolder` helper beside its own binary
    /// (`HolderRegistry.canSpawn`). Computed daemon-side, so the app never
    /// inspects the filesystem.
    ///
    /// Every session opens on a holder, so with this false the daemon refuses
    /// every new session, naming the missing helper — and Settings says why.
    public let ptyHolderSupported: Bool
    /// Whether transcript streaming is on (`transcript_streaming_enabled`),
    /// resolved daemon-side through `Config.transcriptStreamingDefault`.
    public var transcriptStreamingEnabled: Bool
    /// Whether the profile balancing gate is currently set (design 2026-09-05
    /// §6). Default OFF while it soaks. Resolved through
    /// `Config.profileBalancingEnabledDefault`, so an install that never touched
    /// the toggle reports whatever the shipped default currently is.
    ///
    /// `var` rather than `let` deliberately: this type's memberwise initializer
    /// is at the type-checker's expression budget, so callers construct with
    /// the older arguments and assign this after.
    public var profileBalancingEnabled: Bool
    /// Whether schedule-based PR polling is on (`pr_poll_schedule_enabled`).
    /// Default OFF while it soaks. Resolved through `Config.prPollScheduleDefault`.
    ///
    /// Assigned after construction rather than passed to the initializer, for
    /// the type-checker reason `profileBalancingEnabled` gives.
    public var prPollScheduleEnabled: Bool = Config.prPollScheduleDefault
    /// Whether answering prompts from the transcript is on
    /// (`transcript_prompt_answer_enabled`). Default ON. Resolved through
    /// `Config.transcriptPromptAnswerDefault`.
    public var transcriptPromptAnswerEnabled: Bool = Config.transcriptPromptAnswerDefault
    /// Whether composer draft save-and-restore is on: `Config.composerDraftEnabled`,
    /// the effective value, which automatic parking holds on whatever the
    /// stored `composer_draft_enabled` says.
    public var composerDraftEnabled: Bool = Config.composerDraftDefault
    /// Whether automatic parking is what holds `composerDraftEnabled` on
    /// (`Config.composerDraftRequiredByAutoPark`). Settings shows the toggle
    /// on and greyed while it does.
    public var composerDraftRequiredByAutoPark: Bool = false
    /// Whether the agent background priority command is on (`agent_background_enabled`). Default OFF.
    /// Resolved through `Config.agentBackgroundDefault`.
    public var agentBackgroundEnabled: Bool = Config.agentBackgroundDefault
    /// Whether the start admission gate is on (`start_admission_enabled`). Default OFF.
    /// Resolved through `Config.startAdmissionDefault`.
    public var startAdmissionEnabled: Bool = Config.startAdmissionDefault
    /// Whether the holder viewer-claim reconcile acts (`holder_claim_reconcile_enabled`).
    /// Default OFF while it soaks. Resolved through
    /// `Config.holderClaimReconcileEnabledDefault`. The app does not gate its
    /// sweeps on this; Settings reads the toggle back from it.
    public var holderClaimReconcileEnabled: Bool = Config.holderClaimReconcileEnabledDefault
    /// Whether session usage recording is on (`session_mod_usage_enabled`).
    /// Default OFF while it soaks. Resolved through
    /// `Config.sessionModUsageDefault`.
    public var sessionModUsageEnabled: Bool = Config.sessionModUsageDefault
    /// Whether the restore pass is on (`session_restore_enabled`). Default OFF
    /// while it soaks. Resolved through `Config.sessionRestoreDefault`.
    /// The initializer takes it as a defaulted parameter. The daemon leaves that
    /// parameter out and assigns this after construction, for the type-checker
    /// reason `profileBalancingEnabled` gives.
    public var sessionRestoreEnabled: Bool = Config.sessionRestoreDefault
    /// Whether every Claude command TBD builds carries `--chrome`
    /// (`claude_chrome_enabled`). Default ON. Resolved through
    /// `Config.claudeChromeEnabledDefault`. Settings reads the toggle back
    /// from it.
    ///
    /// Assigned after construction rather than passed to the initializer, for
    /// the type-checker reason `profileBalancingEnabled` gives.
    public var claudeChromeEnabled: Bool = Config.claudeChromeEnabledDefault
    /// Balancing's usage ceiling and maximum reading age as stored, nil when
    /// never set, so the app runs the picker under the daemon's thresholds.
    /// Assigned after construction, for the type-checker reason
    /// `profileBalancingEnabled` gives. `profileBalancingPolicy` resolves them.
    public var profileBalancingUsageCeilingPercent: Int?
    public var profileBalancingMaxReadingAgeSeconds: Int?

    /// The thresholds balancing applies, resolved from the stored values.
    public var profileBalancingPolicy: ProfilePoolPolicy {
        ProfilePoolPolicy.resolved(
            usageCeilingPercent: profileBalancingUsageCeilingPercent,
            maxReadingAgeSeconds: profileBalancingMaxReadingAgeSeconds)
    }
    /// Whether live remote transcript sync is on
    /// (`remote_transcript_live_sync_enabled`). Default OFF while it soaks.
    /// Resolved through `Config.remoteTranscriptLiveSyncEnabledDefault`.
    ///
    /// Assigned after construction rather than passed to the initializer, for
    /// the type-checker reason `profileBalancingEnabled` gives.
    public var remoteTranscriptLiveSyncEnabled: Bool = Config.remoteTranscriptLiveSyncEnabledDefault
    /// Whether TBD launches Claude with `--dangerously-skip-permissions`
    /// (`claude_skip_permissions_enabled`). Default ON. Resolved through
    /// `Config.claudeSkipPermissionsEnabledDefault`; Settings reads the toggle
    /// back from it.
    ///
    /// Assigned after construction rather than passed to the initializer, for
    /// the type-checker reason `profileBalancingEnabled` gives.
    public var claudeSkipPermissionsEnabled: Bool = Config.claudeSkipPermissionsEnabledDefault
    /// Whether a Claude session resumed under another account continues
    /// without Claude Code's account dialog
    /// (`claude_cross_account_resume_enabled`). Default ON. Resolved through
    /// `Config.claudeCrossAccountResumeEnabledDefault`; Settings reads the
    /// toggle back from it.
    ///
    /// Assigned after construction rather than passed to the initializer, for
    /// the type-checker reason `profileBalancingEnabled` gives.
    public var claudeCrossAccountResumeEnabled: Bool = Config.claudeCrossAccountResumeEnabledDefault

    public init(autoCloseSetupEnabled: Bool = Config.autoCloseSetupDefault,
                deliveryVerificationEnabled: Bool = false,
                autoTrustWorktrees: Bool = true,
                remoteBackendsEnabled: Bool = false,
                remoteBackendsLive: Bool = false,
                queuedPromptEnabled: Bool = Config.queuedPromptDefault,
                claudeCloudEnabled: Bool = Config.claudeCloudEnabledDefault,
                claudeCloudLive: Bool = false,
                remoteDeleteEnabled: Bool = Config.remoteDeleteEnabledDefault,
                updateMode: UpdateMode = Config.updateModeDefault,
                ptyHolderSupported: Bool = false,
                transcriptStreamingEnabled: Bool = Config.transcriptStreamingDefault,
                profileBalancingEnabled: Bool = Config.profileBalancingEnabledDefault,
                sessionRestoreEnabled: Bool = Config.sessionRestoreDefault) {
        self.sessionRestoreEnabled = sessionRestoreEnabled
        self.autoCloseSetupEnabled = autoCloseSetupEnabled
        self.deliveryVerificationEnabled = deliveryVerificationEnabled
        self.autoTrustWorktrees = autoTrustWorktrees
        self.remoteBackendsEnabled = remoteBackendsEnabled
        self.remoteBackendsLive = remoteBackendsLive
        self.queuedPromptEnabled = queuedPromptEnabled
        self.claudeCloudEnabled = claudeCloudEnabled
        self.claudeCloudLive = claudeCloudLive
        self.remoteDeleteEnabled = remoteDeleteEnabled
        self.updateMode = updateMode
        self.ptyHolderSupported = ptyHolderSupported
        self.transcriptStreamingEnabled = transcriptStreamingEnabled
        self.profileBalancingEnabled = profileBalancingEnabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Absent means the daemon knew nothing about setup-tab auto-close:
        // follow the shipped default.
        autoCloseSetupEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .autoCloseSetupEnabled) ?? Config.autoCloseSetupDefault
        // New field for delivery acknowledgement; absent from older daemons defaults to false (soaking).
        deliveryVerificationEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .deliveryVerificationEnabled) ?? false
        // New field for worktree auto-trust; absent from older daemons defaults
        // to true, matching the column default (it is not a soak flag).
        autoTrustWorktrees = try c.decodeIfPresent(Bool.self, forKey: .autoTrustWorktrees) ?? true
        // New fields for the remote-backends flag; absent from older daemons defaults to false (soaking).
        remoteBackendsEnabled = try c.decodeIfPresent(Bool.self, forKey: .remoteBackendsEnabled) ?? false
        remoteBackendsLive = try c.decodeIfPresent(Bool.self, forKey: .remoteBackendsLive) ?? false
        // New field for the queued-prompt flag; a daemon that does not send it
        // cannot honor a parked prompt either, so fall through to the shipped
        // default rather than assuming the feature is live.
        queuedPromptEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .queuedPromptEnabled) ?? Config.queuedPromptDefault
        // New fields for the Claude cloud gate. A daemon that does not send
        // `claudeCloudEnabled` cannot serve the feature either, so fall through
        // to the shipped default rather than assuming it is live. `live` is a
        // fact about THIS daemon's boot, so an absent value is honestly false.
        claudeCloudEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .claudeCloudEnabled) ?? Config.claudeCloudEnabledDefault
        claudeCloudLive = try c.decodeIfPresent(Bool.self, forKey: .claudeCloudLive) ?? false
        // New field for the remote-delete gate. A daemon that does not send it
        // would refuse the verb anyway, so fall through to the shipped default
        // rather than offering a destructive action nothing can carry out.
        remoteDeleteEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .remoteDeleteEnabled) ?? Config.remoteDeleteEnabledDefault
        // New field for the update mode. A daemon that does not send it runs no
        // checker either, so fall through to the shipped default rather than
        // showing a picker on a mode nothing will act on. An unrecognised name
        // from a newer daemon resolves the same way instead of failing the
        // whole decode.
        updateMode = (try? c.decode(UpdateMode.self, forKey: .updateMode))
            ?? Config.updateModeDefault
        // Absent reads false: a daemon that does not send it has no holder
        // path at all.
        ptyHolderSupported = try c.decodeIfPresent(
            Bool.self, forKey: .ptyHolderSupported) ?? false
        transcriptStreamingEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .transcriptStreamingEnabled)
            ?? Config.transcriptStreamingDefault
        // New field for the profile balancing gate. A daemon that does not send
        // it knows nothing about the feature, so fall through to the shipped
        // default rather than assuming it is off.
        profileBalancingEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .profileBalancingEnabled) ?? Config.profileBalancingEnabledDefault
        // New field for the PR poll schedule gate. A daemon that does not send
        // it has no schedule either, so fall through to the shipped default.
        prPollScheduleEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .prPollScheduleEnabled) ?? Config.prPollScheduleDefault
        transcriptPromptAnswerEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .transcriptPromptAnswerEnabled) ?? Config.transcriptPromptAnswerDefault
        composerDraftEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .composerDraftEnabled) ?? Config.composerDraftDefault
        // A daemon that does not send it does not hold the feature on for
        // automatic parking, so nothing greys the toggle.
        composerDraftRequiredByAutoPark = try c.decodeIfPresent(
            Bool.self, forKey: .composerDraftRequiredByAutoPark) ?? false
        agentBackgroundEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .agentBackgroundEnabled) ?? Config.agentBackgroundDefault
        startAdmissionEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .startAdmissionEnabled) ?? Config.startAdmissionDefault
        // A daemon that does not send it knows nothing about the sweep, so fall
        // through to the shipped default.
        holderClaimReconcileEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .holderClaimReconcileEnabled)
            ?? Config.holderClaimReconcileEnabledDefault
        sessionModUsageEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .sessionModUsageEnabled) ?? Config.sessionModUsageDefault
        // A daemon that does not send it knows nothing about the pass, so fall
        // through to the shipped default.
        sessionRestoreEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .sessionRestoreEnabled) ?? Config.sessionRestoreDefault
        // A daemon that does not send it knows nothing about the preference,
        // so fall through to the shipped default.
        claudeChromeEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .claudeChromeEnabled) ?? Config.claudeChromeEnabledDefault
        // Absent from a daemon that predates the thresholds: the shipped ones.
        profileBalancingUsageCeilingPercent = try c.decodeIfPresent(
            Int.self, forKey: .profileBalancingUsageCeilingPercent)
        profileBalancingMaxReadingAgeSeconds = try c.decodeIfPresent(
            Int.self, forKey: .profileBalancingMaxReadingAgeSeconds)
        // New field for the live remote transcript sync gate. A daemon that
        // does not send it knows nothing about the feature, so fall through to
        // the shipped default.
        remoteTranscriptLiveSyncEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .remoteTranscriptLiveSyncEnabled)
            ?? Config.remoteTranscriptLiveSyncEnabledDefault
        // New field for the Claude skip-permissions setting. A daemon that does
        // not send it passes the flag on every Claude spawn, which is what the
        // shipped default (on) says.
        claudeSkipPermissionsEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .claudeSkipPermissionsEnabled)
            ?? Config.claudeSkipPermissionsEnabledDefault
        // A daemon that does not send it knows nothing about the setting, so
        // fall through to the shipped default.
        claudeCrossAccountResumeEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .claudeCrossAccountResumeEnabled)
            ?? Config.claudeCrossAccountResumeEnabledDefault
    }
}

public struct TerminalResumeParams: Codable, Sendable {
    public let terminalID: UUID
    public init(terminalID: UUID) { self.terminalID = terminalID }
}

public struct WorktreeSuspendParams: Codable, Sendable {
    public let worktreeID: UUID
    public init(worktreeID: UUID) { self.worktreeID = worktreeID }
}

public struct WorktreeResumeParams: Codable, Sendable {
    public let worktreeID: UUID
    public init(worktreeID: UUID) { self.worktreeID = worktreeID }
}

public struct TerminalRecreateWindowParams: Codable, Sendable {
    public let terminalID: UUID
    /// Initial tmux window size in cells (see WorktreeCreateParams).
    public let cols: Int?
    public let rows: Int?
    public init(terminalID: UUID, cols: Int? = nil, rows: Int? = nil) {
        self.terminalID = terminalID
        self.cols = cols
        self.rows = rows
    }
}

/// `note.create`'s parameters. `title` names the new note; nil, or a title
/// of only whitespace, gives it the next free "Note N". A client that sends
/// no `title` key decodes as nil.
public struct NoteCreateParams: Codable, Sendable {
    public let worktreeID: UUID
    public let title: String?

    public init(worktreeID: UUID, title: String? = nil) {
        self.worktreeID = worktreeID
        self.title = title
    }
}

public struct NoteGetParams: Codable, Sendable {
    public let noteID: UUID
    public init(noteID: UUID) { self.noteID = noteID }
}

public struct NoteUpdateParams: Codable, Sendable {
    public let noteID: UUID
    public let title: String?
    public let content: String?
    public init(noteID: UUID, title: String? = nil, content: String? = nil) {
        self.noteID = noteID; self.title = title; self.content = content
    }
}

public struct NoteDeleteParams: Codable, Sendable {
    public let noteID: UUID
    public init(noteID: UUID) { self.noteID = noteID }
}

public struct NoteListParams: Codable, Sendable {
    public let worktreeID: UUID?
    /// Restrict the result to an explicit set of worktrees. The app passes the
    /// worktrees it is about to render, so the daemon stops returning rows the
    /// caller immediately discards. Optional and defaulted: an older client
    /// that omits it still decodes.
    public let worktreeIDs: [UUID]?
    public init(worktreeID: UUID? = nil, worktreeIDs: [UUID]? = nil) {
        self.worktreeID = worktreeID
        self.worktreeIDs = worktreeIDs
    }
}

// MARK: - Session Params

public struct SessionListParams: Codable, Sendable {
    public let worktreeID: UUID
    /// Only clients with provider-qualified actions may receive Codex history.
    public let providerAware: Bool?

    public init(worktreeID: UUID, providerAware: Bool? = nil) {
        self.worktreeID = worktreeID
        self.providerAware = providerAware
    }
}

/// Resume a provider session in a new terminal in an existing worktree.
public struct SessionResumeParams: Codable, Sendable {
    public let worktreeID: UUID
    public let identity: AgentSessionIdentity
    public let cols: Int?
    public let rows: Int?
    public let colorFgBg: String?

    public init(worktreeID: UUID, identity: AgentSessionIdentity, cols: Int? = nil,
                rows: Int? = nil, colorFgBg: String? = nil) {
        self.worktreeID = worktreeID
        self.identity = identity
        self.cols = cols
        self.rows = rows
        self.colorFgBg = colorFgBg
    }
}

/// Codex reads require the worktree-scoped catalog identity. `filePath` is
/// retained for legacy Claude callers and never authorizes a Codex read.
public struct SessionMessagesParams: Codable, Sendable {
    public let filePath: String?
    public let worktreeID: UUID?
    public let identity: AgentSessionIdentity?
    public let tailLimit: Int?

    public init(filePath: String? = nil, worktreeID: UUID? = nil,
                identity: AgentSessionIdentity? = nil, tailLimit: Int? = nil) {
        self.filePath = filePath
        self.worktreeID = worktreeID
        self.identity = identity
        self.tailLimit = tailLimit
    }
}

// MARK: - Result Structs

public struct DaemonStatusResult: Codable, Sendable {
    public let version: String
    public let uptime: TimeInterval
    public let connectedClients: Int
    /// Absolute path to the running daemon's executable. Optional for backward
    /// compatibility — older daemons won't include this field.
    public let executablePath: String?
    /// What commit this daemon was built from, when it could be learned.
    /// Optional for the same reason as `executablePath`, and additionally nil
    /// on a daemon whose build left no sidecar and whose executable path is not
    /// inside a git worktree.
    public let buildIdentity: BuildIdentity?
    /// The daemon's last observation of the remote's `main`. Nil when the
    /// update checker is not running (`update_mode` is `off`) or has not
    /// completed a check yet.
    public let update: UpdateStatus?
    /// `TBD_LAUNCH_MODE` this daemon was launched with (`helper`); nil on a
    /// direct launch and on an older daemon.
    public let launchMode: String?
    /// Why a helper launch fell back to a direct one; nil otherwise.
    public let launchFallbackReason: String?
    /// The helper version that launched this daemon; nil on a direct launch.
    public let helperVersion: String?
    public init(
        version: String,
        uptime: TimeInterval,
        connectedClients: Int,
        executablePath: String? = nil,
        buildIdentity: BuildIdentity? = nil,
        update: UpdateStatus? = nil,
        launchMode: String? = nil,
        launchFallbackReason: String? = nil,
        helperVersion: String? = nil
    ) {
        self.version = version
        self.uptime = uptime
        self.connectedClients = connectedClients
        self.executablePath = executablePath
        self.buildIdentity = buildIdentity
        self.update = update
        self.launchMode = launchMode
        self.launchFallbackReason = launchFallbackReason
        self.helperVersion = helperVersion
    }
}

public struct ResolvedPathResult: Codable, Sendable {
    public let repoID: UUID?
    public let worktreeID: UUID?
    public init(repoID: UUID?, worktreeID: UUID?) {
        self.repoID = repoID; self.worktreeID = worktreeID
    }
}

public struct CleanupResult: Codable, Sendable {
    public let reposProcessed: Int
    public let worktreesReconciled: Int
    public let errors: [String]
    public init(reposProcessed: Int, worktreesReconciled: Int, errors: [String] = []) {
        self.reposProcessed = reposProcessed
        self.worktreesReconciled = worktreesReconciled
        self.errors = errors
    }
}

// MARK: - Terminal Output

public struct TerminalOutputParams: Codable, Sendable {
    public let terminalID: UUID
    public let lines: Int?
    public init(terminalID: UUID, lines: Int? = nil) {
        self.terminalID = terminalID; self.lines = lines
    }
}

/// The answer to `terminal.output`.
///
/// `output` is the string every existing consumer already reads, and it is
/// always the same string they read before — the CLI prints it, scripts match
/// on it, and nothing about it changed when `screen` appeared beside it. That
/// is what let the typed screen land in place rather than as a sibling method:
/// a second method would have left this one answering wrongly for every
/// attached session until the last consumer migrated.
///
/// The daemon answers only for a session on the pty holder, so every result
/// it sends carries `screen`: `source` names which of the holder transport's
/// two stores answered, `modes` come from the emulator that produced the
/// lines, and `ageMilliseconds` is measured on the daemon's monotonic clock
/// against that emulator's last byte. A session still on tmux is refused
/// instead, because TBD reads no tmux pane. `screen` stays optional so a
/// result without one still decodes rather than failing the read.
public struct TerminalOutputResult: Codable, Sendable {
    public let output: String
    public let screen: TerminalScreen?

    /// `output` is derived from the screen, so the two can never disagree —
    /// and this is the only place the joined string crosses the wire, since
    /// `TerminalScreen` encodes its `lines` and no copy of them.
    public init(screen: TerminalScreen) {
        self.output = screen.output
        self.screen = screen
    }
}

// MARK: - Terminal Conversation

public struct TerminalConversationParams: Codable, Sendable {
    public let terminalID: UUID
    public let messages: Int?  // number of assistant messages to return, default 1
    public init(terminalID: UUID, messages: Int? = nil) {
        self.terminalID = terminalID; self.messages = messages
    }
}

public struct TerminalConversationResult: Codable, Sendable {
    public let messages: [ConversationMessage]
    public let sessionID: String?
    public init(messages: [ConversationMessage], sessionID: String? = nil) {
        self.messages = messages; self.sessionID = sessionID
    }
}

public struct ConversationMessage: Codable, Sendable {
    public let role: String  // "assistant" or "user"
    public let content: String
    public init(role: String, content: String) {
        self.role = role; self.content = content
    }
}

// MARK: - Terminal Transcript

public struct TerminalTranscriptParams: Codable, Sendable {
    public let terminalID: UUID
    /// When nil (the default), the daemon returns the FULL parsed transcript —
    /// the original behavior, decoded identically by older encoded params that
    /// never wrote this field. When set, the daemon returns only the last N
    /// visible items (tail-first fast open for the table pane).
    public let tailLimit: Int?
    public init(terminalID: UUID, tailLimit: Int? = nil) {
        self.terminalID = terminalID
        self.tailLimit = tailLimit
    }
}

public struct TerminalTranscriptResult: Codable, Sendable {
    public let messages: [TranscriptItem]
    public let sessionID: String?
    public init(messages: [TranscriptItem], sessionID: String?) {
        self.messages = messages
        self.sessionID = sessionID
    }
}

public struct TerminalTranscriptItemFullBodyParams: Codable, Sendable {
    public let terminalID: UUID
    public let itemID: String
    /// Whether the response carries the item's body text. `false` asks for the
    /// injection metadata alone — the transcript opens *every* injected row on
    /// appear just to read that metadata, and an injected CLAUDE.md body can be
    /// tens of KB that the caller immediately discards.
    ///
    /// Defaults to `true`, and a payload that omits the key decodes as `true`,
    /// so every existing caller and any older client keeps the body.
    public let includeBody: Bool
    public init(terminalID: UUID, itemID: String, includeBody: Bool = true) {
        self.terminalID = terminalID
        self.itemID = itemID
        self.includeBody = includeBody
    }

    enum CodingKeys: String, CodingKey {
        case terminalID, itemID, includeBody
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        terminalID = try c.decode(UUID.self, forKey: .terminalID)
        itemID = try c.decode(String.self, forKey: .itemID)
        includeBody = try c.decodeIfPresent(Bool.self, forKey: .includeBody) ?? true
    }
}

/// How one injected-context row got into the context window: the hook that ran
/// (name, event, command, exit status, timing, stderr), the memory tier / path
/// of a loaded file, and the tool call that triggered it.
///
/// Rides the `terminal.transcriptItemFullBody` round-trip rather than living on
/// `TranscriptItem`: it is only read when a row is opened, and every extra
/// associated value on `TranscriptItem.systemReminder` costs ~15 switch sites.
/// Every field is optional — only what a row actually carries is populated, and
/// the overlay omits the rest rather than rendering placeholders.
public struct TranscriptAttachmentMetadata: Codable, Sendable, Equatable {
    public let hookName: String?
    public let hookEvent: String?
    public let command: String?
    public let exitCode: Int?
    public let durationMs: Int?
    public let stderr: String?
    /// `nested_memory`'s inner `content.type` — the memory tier, e.g. "Project".
    /// Passed through verbatim; the set of values is Claude Code's, not ours.
    public let memoryType: String?
    /// Absolute path of the loaded file, for display (tilde-abbreviated) and
    /// copy (verbatim).
    public let path: String?
    /// Short summary of the `tool_use` named by `attachment.toolUseID`, e.g.
    /// "Read ai-review-gate.yml". Nil when the row carries no `toolUseID` or
    /// the id resolves to nothing — never guessed from row position.
    public let triggeredBy: String?

    public var isEmpty: Bool {
        hookName == nil && hookEvent == nil && command == nil && exitCode == nil
            && durationMs == nil && stderr == nil && memoryType == nil
            && path == nil && triggeredBy == nil
    }

    public init(
        hookName: String? = nil,
        hookEvent: String? = nil,
        command: String? = nil,
        exitCode: Int? = nil,
        durationMs: Int? = nil,
        stderr: String? = nil,
        memoryType: String? = nil,
        path: String? = nil,
        triggeredBy: String? = nil
    ) {
        self.hookName = hookName
        self.hookEvent = hookEvent
        self.command = command
        self.exitCode = exitCode
        self.durationMs = durationMs
        self.stderr = stderr
        self.memoryType = memoryType
        self.path = path
        self.triggeredBy = triggeredBy
    }
}

public struct TerminalTranscriptItemFullBodyResult: Codable, Sendable {
    /// The un-truncated body, or `""` when the request passed
    /// `includeBody: false` (metadata-only fetch).
    public let text: String
    /// Present only for `attachment` rows (hook output, CLAUDE.md / file bodies).
    public let attachment: TranscriptAttachmentMetadata?
    public init(text: String, attachment: TranscriptAttachmentMetadata? = nil) {
        self.text = text
        self.attachment = attachment
    }
}

// MARK: - Terminal Session Event (Claude SessionStart hook bridge)

/// Payload reported by the SessionStart hook (relayed via `tbd session-event`).
/// `source` is one of the values Claude Code emits: `startup`, `resume`,
/// `clear`, `compact`. We pass it through opaquely so future Claude
/// hook payload changes don't immediately break this bridge.
public struct TerminalSessionEventParams: Codable, Sendable {
    public let terminalID: UUID
    /// Process incarnation planted by TBD before a replacement agent starts,
    /// and before a fresh Claude spawn made with a session-mod feature on.
    /// Other never-replaced terminals omit it and remain on the nil/nil
    /// compatibility path until their first managed replacement.
    public let sessionIncarnationID: UUID?
    public let sessionID: String
    public let transcriptPath: String?
    public let source: String?
    /// Claude's reported working directory (`cwd` in the SessionStart hook
    /// payload). Transient — used only to validate that the reported session
    /// belongs to the target terminal's worktree, guarding against a foreign
    /// Claude session (e.g. a multi-agent teammate that inherited the
    /// terminal's `TBD_TERMINAL_ID` env) hijacking the session pointer.
    /// Optional for backward compatibility with older CLIs that don't send it.
    public let cwd: String?
    public init(
        terminalID: UUID,
        sessionID: String,
        transcriptPath: String?,
        source: String?,
        cwd: String? = nil,
        sessionIncarnationID: UUID? = nil
    ) {
        self.terminalID = terminalID
        self.sessionIncarnationID = sessionIncarnationID
        self.sessionID = sessionID
        self.transcriptPath = transcriptPath
        self.source = source
        self.cwd = cwd
    }
}

/// Params for `terminal.sessionEnded` — sent by `tbd session-end` from the
/// Claude Code `SessionEnd` hook. Carries identity only: the daemon decides
/// what ending a session means.
public struct TerminalSessionEndedParams: Codable, Sendable, Equatable {
    public let terminalID: UUID
    /// Process incarnation planted by TBD before a managed replacement starts.
    /// Optional so older clients' payloads continue to decode unchanged.
    public let sessionIncarnationID: UUID?
    /// Claude Code's `SessionEnd` hook `reason`, verbatim and unclassified —
    /// `logout`, `clear`, `prompt_input_exit`, `other`, or a value this build has
    /// never heard of. Carried, never parsed for meaning; the daemon files it
    /// through `SessionEndReason.parksTheTerminal(_:)`, whose vocabulary is one
    /// edit rather than a rule spread across three processes.
    ///
    /// Optional because `~/.local/bin/tbd` is routinely stale relative to a
    /// running daemon: an older CLI sends no `reason`, which reads as "we do not
    /// know" and parks nothing.
    public let reason: String?
    /// The `session_id` of the session that ended, from the same hook payload.
    ///
    /// A shell tab can run one hand-started Claude after another under the
    /// same incarnation, so the incarnation alone cannot tell which of them a
    /// report is about; this can. The daemon forgets a shell tab's recorded
    /// session only when it is the one named here, so a late report from an
    /// earlier Claude leaves a newer one's id alone.
    ///
    /// Optional because an older CLI sends none. A report that names no
    /// session is judged by `sessionIncarnationID` alone, as every report was
    /// before this field existed.
    public let sessionID: String?
    public init(
        terminalID: UUID, sessionIncarnationID: UUID? = nil, reason: String? = nil,
        sessionID: String? = nil
    ) {
        self.terminalID = terminalID
        self.sessionIncarnationID = sessionIncarnationID
        self.reason = reason
        self.sessionID = sessionID
    }
}

/// Params for `terminal.sessionTitle` — sent by `tbd hooks session-title` from
/// Claude Code's `UserPromptSubmit` hook. Carries identity only.
public struct TerminalSessionTitleParams: Codable, Sendable, Equatable {
    public let terminalID: UUID
    /// Process incarnation planted by TBD before a managed replacement starts.
    /// A hook from a replaced process names an incarnation the row no longer
    /// carries and gets no title.
    public let sessionIncarnationID: UUID?
    public init(terminalID: UUID, sessionIncarnationID: UUID? = nil) {
        self.terminalID = terminalID
        self.sessionIncarnationID = sessionIncarnationID
    }
}

/// Result of `terminal.sessionTitle`.
public struct TerminalSessionTitleResult: Codable, Sendable, Equatable {
    /// The title the session should take, via the hook's
    /// `hookSpecificOutput.sessionTitle`. Nil when the session already carries
    /// the title TBD wants for it, or when the hook's process is not the
    /// row's current one.
    public let sessionTitle: String?
    public init(sessionTitle: String?) {
        self.sessionTitle = sessionTitle
    }
}

/// Params for `claude.rateLimitDetected` — sent by `tbd hooks stop-failure`
/// when the transcript's last API error is a HARD usage limit. `resetsAt`
/// is absolute: parsed once CLI-side, never re-derived from display text.
public struct RateLimitDetectedParams: Codable, Sendable {
    public let terminalID: UUID
    public let resetsAt: Date
    public let limitType: String
    public let rawMessage: String
    public init(terminalID: UUID, resetsAt: Date, limitType: String, rawMessage: String) {
        self.terminalID = terminalID
        self.resetsAt = resetsAt
        self.limitType = limitType
        self.rawMessage = rawMessage
    }
}

/// Params for `claude.transientApiErrorDetected` — sent by `tbd hooks
/// stop-failure` when the turn died on an allowlisted transient API error
/// (5xx / overloaded / network blip) rather than a hard usage limit.
public struct TransientApiErrorDetectedParams: Codable, Sendable {
    public let terminalID: UUID
    public let errorClass: String
    public let rawMessage: String
    public init(terminalID: UUID, errorClass: String, rawMessage: String) {
        self.terminalID = terminalID
        self.errorClass = errorClass
        self.rawMessage = rawMessage
    }
}

/// Result for `claude.transientApiErrorDetected`.
/// `handled == true` → the daemon owns user messaging (scheduled / gave-up /
/// latch-silenced); the CLI prints nothing. `handled == false` → toggle off
/// or unknown terminal; the CLI falls back to the legacy error print.
public struct TransientApiErrorDetectedResult: Codable, Sendable {
    public let handled: Bool
    public init(handled: Bool) { self.handled = handled }
}

/// Params for `terminal.cancelScheduledResume` — explicit user cancel from
/// the tab context menu / notification.
public struct CancelScheduledResumeParams: Codable, Sendable {
    public let terminalID: UUID
    public init(terminalID: UUID) { self.terminalID = terminalID }
}

/// PreToolUse:AskUserQuestion hook bridge — fires when Claude is about to
/// render the question picker. The daemon stores this payload and uses it
/// to synthesize a transcript item while the assistant `tool_use` line is
/// still missing from the JSONL.
public struct TerminalAskUserQuestionPendingParams: Codable, Sendable {
    public let terminalID: UUID
    public let toolUseID: String
    public let inputJSON: String
    public let timestampMillis: Int64
    public init(terminalID: UUID, toolUseID: String, inputJSON: String, timestampMillis: Int64) {
        self.terminalID = terminalID
        self.toolUseID = toolUseID
        self.inputJSON = inputJSON
        self.timestampMillis = timestampMillis
    }
}

/// PostToolUse:AskUserQuestion hook bridge — fires after the user has
/// answered. The handler is intentionally a no-op today; the merger
/// performs lazy cleanup when it observes the matching `tool_use` line in
/// the JSONL. Keeping the wire format reserved means a future change to
/// eager cleanup won't ship a protocol break.
public struct TerminalAskUserQuestionClearedParams: Codable, Sendable {
    public let terminalID: UUID
    public let toolUseID: String
    public init(terminalID: UUID, toolUseID: String) {
        self.terminalID = terminalID
        self.toolUseID = toolUseID
    }
}

/// Reports that the app observed a pending capture's `tool_use` line in the
/// JSONL, so the daemon can drop it from `PendingPromptStore`.
///
/// This is the lazy clean-up `terminal.transcript` performs for itself, made
/// callable by the reader that replaces it: the app is the party that parses
/// the JSONL, so it is the party that can see a capture become satisfied.
///
/// Distinct from `terminal.askUserQuestionCleared`, which is the
/// `PostToolUse` hook bridge and deliberately does *not* touch the store —
/// that event fires before Claude flushes the matching JSONL line, and
/// clearing on it flickers the card away and back. This one fires *because*
/// the line is already there.
public struct TerminalAskUserQuestionSatisfiedParams: Codable, Sendable {
    public let terminalID: UUID
    public let toolUseIDs: [String]
    public init(terminalID: UUID, toolUseIDs: [String]) {
        self.terminalID = terminalID
        self.toolUseIDs = toolUseIDs
    }
}

/// Params for `terminal.programStatusReport`: one OSC 7501 report the app read
/// off a holder pty while attached, forwarded raw so the daemon's parser is
/// the only one on the path that decides anything.
/// Design: `docs/specs/2026-10-10-program-status-protocol-design.md`.
public struct TerminalProgramStatusReportParams: Codable, Sendable {
    public let terminalID: UUID
    /// The terminal incarnation the app was attached to when it read the
    /// report. The daemon rejects a report whose incarnation is not the row's.
    public let incarnationID: UUID?
    /// The raw OSC data after "7501;", as UTF-8 (the protocol is ASCII).
    public let payload: String
    public let observedAt: Date
    public init(terminalID: UUID, incarnationID: UUID?, payload: String, observedAt: Date) {
        self.terminalID = terminalID
        self.incarnationID = incarnationID
        self.payload = payload
        self.observedAt = observedAt
    }
}

/// Result of `terminal.programStatusList`.
public struct TerminalProgramStatusListResult: Codable, Sendable {
    public let snapshots: [ProgramStatusSnapshot]
    public init(snapshots: [ProgramStatusSnapshot]) {
        self.snapshots = snapshots
    }
}

// MARK: - Prompt Params
//
// Answering prompts from the transcript
// (`docs/specs/2026-10-20-mod-channel-prompt-answer-design.md`). A "prompt" here
// is an open Claude Code dialog, unrelated to `PendingPromptCoordinator`'s
// queued first message.

/// Params for `prompt.answer`. The result is a `PromptAnswerResult`; an answer
/// no waiting dialog picked up in time is a retryable RPC error rather than an
/// outcome.
public struct PromptAnswerParams: Codable, Sendable {
    public let terminalID: UUID
    public let promptID: String
    public let answer: PromptAnswer
    public init(terminalID: UUID, promptID: String, answer: PromptAnswer) {
        self.terminalID = terminalID
        self.promptID = promptID
        self.answer = answer
    }
}

// MARK: - Tab Params

public struct TabSetLabelParams: Codable, Sendable {
    public let tabID: UUID
    public let worktreeID: UUID
    public let label: String?  // nil = clear override (delete row)
    public init(tabID: UUID, worktreeID: UUID, label: String?) {
        self.tabID = tabID
        self.worktreeID = worktreeID
        self.label = label
    }
}

public struct TabSetOrderParams: Codable, Sendable {
    public let worktreeID: UUID
    public let tabIDs: [UUID]
    public init(worktreeID: UUID, tabIDs: [UUID]) {
        self.worktreeID = worktreeID
        self.tabIDs = tabIDs
    }
}

public struct TabListParams: Codable, Sendable {
    public let worktreeID: UUID
    public init(worktreeID: UUID) { self.worktreeID = worktreeID }
}

public struct TabListResponse: Codable, Sendable {
    public let tabs: [TabState]   // only tabs with overrides
    public let order: [UUID]      // contents of worktree.tab_order; [] if never reordered
    public let activeTabID: UUID?  // persisted active tab UUID, nil if never set
    public init(tabs: [TabState], order: [UUID], activeTabID: UUID? = nil) {
        self.tabs = tabs
        self.order = order
        self.activeTabID = activeTabID
    }
}

public struct WorktreeSetActiveTabParams: Codable, Sendable {
    public let worktreeID: UUID
    public let tabID: UUID?  // nil clears the stored selection
    public init(worktreeID: UUID, tabID: UUID?) {
        self.worktreeID = worktreeID
        self.tabID = tabID
    }
}
