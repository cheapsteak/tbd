import AppKit
import Foundation
import TBDShared
import os

private let remoteLogger = Logger(subsystem: "com.tbd.app", category: "remote")

extension AppState {
    /// The exact string every `remote.*` RPC returns when
    /// `config.remoteBackendsEnabled` is off (or the daemon booted before the
    /// flag was turned on) — see `RemoteGateRefusal.backendsDisabled`.
    /// The daemon sends `RPCErrorCode.remoteBackendsOff` with it; the refresh
    /// accepts the code or these words.
    nonisolated static let remoteBackendsDisabledMessage = "remote backends disabled"

    /// How a failed `remote.*` fetch should be handled. Pure classification,
    /// separated from `refreshRemote()` itself so it's directly testable —
    /// mirrors the existing `MacNotificationManager.shouldPost`-style pure
    /// seam (the effectful caller can't be unit-tested without a daemon).
    enum RemoteRefreshFailure: Equatable {
        /// The feature is off — not an error, just nothing to show.
        case unavailable
        /// A genuine RPC failure — should be logged, not silently swallowed.
        case error
    }

    /// A refusal is `.unavailable` when it carries
    /// `RPCErrorCode.remoteBackendsOff` or when its message is
    /// `remoteBackendsDisabledMessage`; the words keep a daemon that sends no
    /// codes working. Every other failure, RPC or not, is `.error`.
    nonisolated static func classifyRemoteRefreshFailure(_ error: Error) -> RemoteRefreshFailure {
        if let daemonError = error as? DaemonClientError,
           case .rpcError(let message, let code) = daemonError,
           code == RPCErrorCode.remoteBackendsOff.rawValue || message == remoteBackendsDisabledMessage {
            return .unavailable
        }
        return .error
    }

    /// Fetch the remote-provider roster + session mirror. The daemon refuses
    /// every `remote.*` verb with `remoteBackendsDisabledMessage` (and
    /// `RPCErrorCode.remoteBackendsOff`) when the feature is off — that refusal means "not available", not an error, so
    /// both arrays are cleared silently. Any other failure is logged and the
    /// last-known arrays are left in place (best-effort, mirrors
    /// `loadHibernationConfig`'s keep-last-known-value semantics).
    ///
    /// The first two outcomes are the daemon's answer, so both set
    /// `remoteMirrorLoaded` and replay a held banner click if the repos and
    /// worktrees have loaded too (`drainPendingRemoteSessionLink`). A failure
    /// leaves a held click held, and the poll retries the load while it is
    /// (`retryRemoteLoadForHeldClick`).
    ///
    /// Refreshes overlap: each delta starts one, and each suspends for its
    /// fetches and its off-main derivation. Whichever finishes last must not
    /// win, so an answer older than the one already published is dropped
    /// (`remoteRefreshPublishedGeneration`). Dropping it leaves nothing
    /// undone: the newer answer has already set `remoteMirrorLoaded` and
    /// replayed a held click. A failure publishes nothing, so it does not
    /// stop an older refresh from publishing.
    func refreshRemote() async {
        remoteRefreshStartedGeneration += 1
        let generation = remoteRefreshStartedGeneration
        // Read once: what this answer means depends on what was asked for, not
        // on what the flag says when it arrives.
        let excludeRetired = hideRetiredRemoteSessions
        do {
            let providers = try await remoteProvidersFetcher()
            let sessions = try await remoteSessionsFetcher(excludeRetired)
            // The O(N) work on the mirror (identity sets for pruning, the
            // changed-or-not comparison) runs off the main actor: this list
            // is the daemon's whole mirror.
            let publishedBeforeDerivation = remoteRefreshPublishedGeneration
            let derived = await AppState.deriveRemoteMirror(
                previous: remoteSessions, incoming: sessions.sessions)
            guard generation > remoteRefreshPublishedGeneration else { return }
            // Skip an identical assignment: the setter and `didSet` each walk
            // the whole mirror on the main actor to find that out. If another
            // refresh published while this one derived, the comparison was
            // against a mirror since replaced, so assign.
            let mirrorChanged = derived.changed
                || remoteRefreshPublishedGeneration != publishedBeforeDerivation
            remoteRefreshPublishedGeneration = generation
            remoteProviders = providers.providers
            remoteProvidersLoaded = true
            if mirrorChanged {
                remoteSessions = sessions.sessions
            }
            updateNavigationFlags()
            pruneExpandedSidebarGroups(providerNames: Set(providers.providers.map(\.config.name)))
            if let selectedRemoteProvider,
               !providers.providers.contains(where: { $0.config.name == selectedRemoteProvider }) {
                self.selectedRemoteProvider = nil
            }
            // A session missing from a filtered answer may only be left out, and
            // reviving its lane brings it back, so its rename is kept.
            pruneRemoteSessionState(
                selections: derived.selections, renameKeys: excludeRetired ? nil : derived.keys)
            remoteMirrorLoaded = true
            drainPendingRemoteSessionLink()
            // Best-effort and last, deliberately. The receipts only decide
            // whether an archived lane's Revive means reseeding, so a failure
            // here must not clear the roster and the mirror that did arrive —
            // and the previous answer is a better one to keep than none.
            do {
                let receipts = try await retainedTranscriptsFetcher()
                // Newer receipts, or a refusal that cleared them, came first.
                guard generation > remoteReceiptsAppliedGeneration else { return }
                remoteReceiptsAppliedGeneration = generation
                retainedTranscripts = receipts
            } catch {
                remoteLogger.error(
                    "Failed to refresh retained transcripts: \(error, privacy: .public)")
            }
        } catch {
            switch AppState.classifyRemoteRefreshFailure(error) {
            case .unavailable:
                guard generation > remoteRefreshPublishedGeneration else { return }
                remoteRefreshPublishedGeneration = generation
                remoteReceiptsAppliedGeneration = generation
                // Deliberately does NOT prune: the daemon hasn't reported
                // anything here (the feature is off), so `remoteSessions`
                // is being cleared locally, not authoritatively replaced. A
                // transient disabled state must not delete the user's
                // rename overrides or unread bookkeeping.
                remoteProviders = []
                remoteProvidersLoaded = false
                remoteSessions = []
                updateNavigationFlags()
                // Safe to clear outright, unlike the two maps above: this is a
                // cache of daemon rows, not user state, and the same refusal
                // covers the verb that reads it.
                retainedTranscripts = []
                // An answer all the same: there are no sessions, so a held
                // click is answered "not found".
                remoteMirrorLoaded = true
                drainPendingRemoteSessionLink()
            case .error:
                remoteLogger.error("Failed to refresh remote backends: \(error, privacy: .public)")
            }
        }
    }

    /// `pruneRemoteSessionState(selections:renameKeys:)` for a caller that holds the
    /// session list rather than its identity sets.
    func pruneRemoteSessionState(toKnownSessions sessions: [RemoteSessionInfo]) {
        let identity = AppState.remoteSessionIdentitySets(sessions)
        pruneRemoteSessionState(selections: identity.selections, renameKeys: identity.keys)
    }

    /// Settle the revived worktrees a load just listed, and reload the mirror
    /// if one is a remote lane. A filtered mirror leaves an ended session out
    /// while its lane is archived, and a revive that changes nothing on the
    /// session itself broadcasts no `.remoteSessionsChanged`, so without this
    /// the lane would come back with no session behind it. A row the load does
    /// not list stays pending: the load may have been sent before the revive,
    /// or for another repo.
    func settleRevivedWorktrees(listed: [Worktree]) {
        guard !pendingRevivedWorktreeIDs.isEmpty else { return }
        let settled = listed.filter { pendingRevivedWorktreeIDs.contains($0.id) }
        pendingRevivedWorktreeIDs.subtract(settled.map(\.id))
        guard settled.contains(where: { $0.providerBinding != nil }) else { return }
        Task { [weak self] in await self?.refreshRemote() }
    }

    /// The pure part of the mirror refresh, safe to run off the main actor:
    /// the identity sets `pruneRemoteSessionState` needs and whether the
    /// incoming mirror differs from what the app already holds.
    nonisolated static func deriveRemoteMirror(
        previous: [RemoteSessionInfo], incoming: [RemoteSessionInfo]
    ) async -> (selections: Set<RemoteSessionSelection>, keys: Set<String>, changed: Bool) {
        await Task.detached(priority: .userInitiated) {
            let identity = remoteSessionIdentitySets(incoming)
            return (identity.selections, identity.keys, previous != incoming)
        }.value
    }

    /// The selection and the `remoteSessionKey` of every session, which is what
    /// `pruneRemoteSessionState` keeps.
    nonisolated static func remoteSessionIdentitySets(
        _ sessions: [RemoteSessionInfo]
    ) -> (selections: Set<RemoteSessionSelection>, keys: Set<String>) {
        var selections = Set<RemoteSessionSelection>()
        var keys = Set<String>()
        selections.reserveCapacity(sessions.count)
        keys.reserveCapacity(sessions.count)
        for session in sessions {
            selections.insert(RemoteSessionSelection(provider: session.provider, sessionID: session.payload.id))
            keys.insert(remoteSessionKey(provider: session.provider, sessionID: session.payload.id))
        }
        return (selections, keys)
    }

    /// Prunes `unreadByRemoteSession` and `remoteSessionDisplayNames` down to
    /// the sessions the daemon just authoritatively returned, and clears
    /// `selectedRemoteSession` if the selected session is no longer among
    /// them. Mirrors `unreadByWorktree`'s wholesale-replace-on-refresh
    /// pattern: a remote session that goes `gone` and is then dismissed is
    /// filtered out of the row list (`SidebarSessionPlacement.sessions`) but never
    /// deleted from the daemon's mirror the way an archived worktree's DB row
    /// eventually is, so without this call both maps grow forever —
    /// `remoteSessionDisplayNames` in particular is persisted to
    /// `UserDefaults` and would accumulate dead keys across restarts. Called
    /// only from the success path of `refreshRemote()` — see the doc comment
    /// on the `.unavailable` branch there for why the disabled path must NOT
    /// prune.
    ///
    /// `renameKeys` is nil when the answer left sessions out on request
    /// (`hideRetiredRemoteSessions`), and renames are then all kept: the user
    /// typed them, so they stay few. Everything else here is in-memory state
    /// about a row on screen, and goes with the row.
    func pruneRemoteSessionState(selections: Set<RemoteSessionSelection>, renameKeys: Set<String>?) {
        unreadByRemoteSession = unreadByRemoteSession.filter { selections.contains($0.key) }
        if let renameKeys {
            remoteSessionDisplayNames = remoteSessionDisplayNames.filter { renameKeys.contains($0.key) }
        }
        pruneRemoteAttachState(toKnownSelections: selections)
        if let selected = selectedRemoteSession, !selections.contains(selected) {
            selectedRemoteSession = nil
        }
    }

    /// The banner title for a remote-session attention delta: the session's
    /// title, falling back to its raw id, followed by what happened. Pure
    /// seam (mirrors `MacNotificationManager.bannerTitle`) so it's testable
    /// without a bundle — `postRemoteAttention` itself early-returns
    /// unbundled.
    nonisolated static func remoteAttentionTitle(_ delta: RemoteSessionAttentionDelta) -> String {
        let finished = delta.kind == "exited"
        return "\(delta.title ?? delta.sessionID) — \(finished ? "finished" : "needs input")"
    }

    /// The banner body for a remote-session attention delta: the reason when
    /// present, falling back to the provider name. Pure seam, mirrors
    /// `MacNotificationManager.bannerBody`.
    nonisolated static func remoteAttentionBody(_ delta: RemoteSessionAttentionDelta) -> String {
        delta.reason ?? delta.provider
    }

    /// Maps a `RemoteSessionAttentionDelta.kind` (the agent state's raw
    /// value that triggered the delta — `"waiting_input"` or `"exited"`) to
    /// the same `NotificationType` vocabulary local unread bookkeeping uses,
    /// so `RowStatusIndicator.shouldBoldName` and severity-merge logic work
    /// unmodified for remote rows. `exitCode` disambiguates `"exited"`:
    /// nonzero is an error, zero or unknown is a clean completion. Returns
    /// nil for any other kind (shouldn't occur per the contract — only
    /// these two agent-state transitions are attention-worthy).
    nonisolated static func remoteUnreadType(kind: String, exitCode: Int?) -> NotificationType? {
        switch kind {
        case RemoteAgentState.waitingInput.rawValue:
            return .attentionNeeded
        case RemoteAgentState.exited.rawValue:
            return (exitCode ?? 0) != 0 ? .error : .responseComplete
        default:
            return nil
        }
    }

    /// Post a user-facing banner for a remote session crossing a
    /// notify-worthy agent-state edge, and record it in `unreadByRemoteSession`
    /// so the sidebar row's name bolds (`RowStatusIndicator.shouldBoldName`,
    /// same as local worktree rows). Remote sessions have no worktree, so
    /// this does NOT go through `handleNotificationDelta`'s worktree-routing
    /// — it posts directly via the dedicated, worktree-free
    /// `MacNotificationManager.postRemoteAttention`, and writes the unread
    /// map itself rather than reusing that function's bookkeeping.
    ///
    /// Note this bookkeeping is edge-triggered (fires once per delta,
    /// cleared on `selectRemoteSession`) — separate from the STEADY-state
    /// `waiting_input` suffix glyph the row renders directly from
    /// `agentState` on every poll (see `RemoteSessionRowPresentation`). The bold
    /// name says "you haven't looked since this happened"; the suffix glyph
    /// says "this is still true right now". They can disagree (bold clears
    /// on select even though the session may still be waiting for input),
    /// and that's intentional.
    func handleRemoteSessionAttentionDelta(_ delta: RemoteSessionAttentionDelta) {
        macNotificationManager.postRemoteAttention(
            provider: delta.provider,
            sessionID: delta.sessionID,
            title: AppState.remoteAttentionTitle(delta),
            body: AppState.remoteAttentionBody(delta)
        )

        let selection = RemoteSessionSelection(provider: delta.provider, sessionID: delta.sessionID)
        // Currently viewing this session — no unread to record, like the
        // attended-worktree guard in `handleNotificationDelta` (which, unlike
        // this one, also requires TBD to be the active app).
        guard selectedRemoteSession != selection else { return }
        // Classify from the delta's own `exitCode` first — the attention
        // delta and the `.remoteSessionsChanged` mirror refresh are broadcast
        // independently, so the mirror may not have this session's exit code
        // yet when this delta arrives (see `RemoteSessionAttentionDelta.exitCode`
        // doc comment). Only fall back to the (possibly stale) mirror lookup
        // for payloads from an older daemon that never set the field.
        let exitCode = delta.exitCode ?? remoteSessions.first {
            $0.provider == delta.provider && $0.payload.id == delta.sessionID
        }?.payload.exitCode
        guard let type = AppState.remoteUnreadType(kind: delta.kind, exitCode: exitCode) else { return }

        let incoming = UnreadSummary(type: type, mostRecentAt: Date())
        if let existing = unreadByRemoteSession[selection] {
            let winnerType = incoming.type.severity > existing.type.severity ? incoming.type : existing.type
            unreadByRemoteSession[selection] = UnreadSummary(type: winnerType, mostRecentAt: incoming.mostRecentAt)
        } else {
            unreadByRemoteSession[selection] = incoming
        }
    }

    // MARK: - Opening a session from its banner

    /// Open the remote session a banner names, as a worktree banner click
    /// opens its worktree (`navigateToWorktree`). Three outcomes:
    ///
    ///  - **An adopted lane stands for it:** an active worktree whose
    ///    `providerBinding` names this session. Its row is the session's only
    ///    sidebar row, so it is selected (`navigateToActiveWorktree`), and the
    ///    selection's `didSet` puts the remote surface up and clears unread.
    ///  - **The mirror reports it** (and it is not dismissed, the rule
    ///    back/forward applies in `usableEntryIndex`): select its row
    ///    (`selectRemoteSession`, which records a navigation entry and clears
    ///    unread), expand the repo section that holds the row
    ///    (`expandRepoContaining(remoteSession:)`), and foreground the app.
    ///  - **Neither:** the selection is left alone, and an error toast says so.
    ///
    /// The sidebar centres the selected row itself
    /// (`SidebarOutlineController.centerSelectionIfChanged`), so this asks
    /// for no scroll.
    ///
    /// A click is held, not answered, until the lists it is checked against
    /// have loaded (`remoteSessionLinkCanBeAnswered`): the repos and the
    /// worktrees, which hold the lane and the section to expand, and, unless
    /// an active lane answers it from those alone, the remote mirror. Until
    /// then an empty mirror would answer "not found" for a session that may
    /// exist, and empty worktrees would miss its lane. The click waits in
    /// `pendingRemoteSessionLink`, and `drainPendingRemoteSessionLink`
    /// replays it once they are in, or drops it unanswered once it has been
    /// held longer than `heldRemoteSessionLinkLifetime`. A click answered at
    /// once replaces a held one too.
    ///
    /// While a click waits, TBD comes forward and a progress toast says the
    /// session is being opened, as "Looking for worktree…" does for an
    /// archived worktree's link. The toast carries an ID of its own
    /// (`pendingRemoteSessionLinkToastID`), so only this hold takes it down:
    /// the answer replaces it with the not-found toast or dismisses it, a
    /// later action or click that drops the click dismisses it
    /// (`dropHeldRemoteSessionLink`), and expiry replaces it with an error
    /// toast (`dropExpiredRemoteSessionLink`). A toast that has replaced it
    /// since is left alone.
    ///
    /// The rule holds after a failed launch too. A launch that could not
    /// connect, or whose remote load failed, still sets
    /// `isInitialStateLoaded`, so a click that arrives after it is held as
    /// well, in place of any click held before it, until the lists it lacks
    /// have loaded. Holding a click clears a held worktree deep link, and
    /// `navigateToWorktree` clears a held click, so the later click wins.
    ///
    /// An answered click is newer than any archived lookup still in flight,
    /// so each of the three outcomes first supersedes it (`userDidNavigate`):
    /// the lookup's late resolution then cannot replace the session's
    /// selection or the not-found toast with the archive view. A held click
    /// supersedes nothing, since nothing has navigated yet; its replay does.
    @MainActor
    func navigateToRemoteSession(provider: String, sessionID: String) {
        let link = RemoteSessionSelection(provider: provider, sessionID: sessionID)
        if !remoteSessionLinkCanBeAnswered(link) {
            pendingRemoteSessionLink = link
            pendingRemoteSessionLinkHeldAt = now()
            // Foreground so the progress toast is seen, as an answer does,
            // but only while the app's run loop runs: under unit tests it
            // does not.
            if NSApplication.shared.isRunning {
                NSApplication.shared.activate(ignoringOtherApps: true)
            }
            let toastID = UUID()
            pendingRemoteSessionLinkToastID = toastID
            showToast(Toast(id: toastID, message: "Opening the remote session…", style: .progress))
            pendingDeepLinkID = nil
            pendingDeepLinkTerminalID = nil
            return
        }
        // This click is answered now, so it replaces any older one still
        // held, and supersedes an archived lookup in flight, even when the
        // answer is the not-found toast, which navigates nowhere.
        userDidNavigate()

        if let lane = activeLane(for: link) {
            navigateToActiveWorktree(lane.id)
            return
        }

        // Foreground before either outcome, so the error toast is seen too.
        // Guarded: `NSApp` is nil under unit tests.
        if NSApplication.shared.isRunning {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
        guard let session = remoteSessions.first(where: {
            $0.provider == provider && $0.payload.id == sessionID && !$0.dismissed
        }) else {
            remoteLogger.warning(
                "Banner names an unknown remote session \(provider, privacy: .public)/\(sessionID, privacy: .public)")
            showErrorToast("Remote session not found — it may have ended.")
            return
        }
        selectRemoteSession(provider: provider, sessionID: sessionID)
        expandRepoContaining(remoteSession: session)
    }

    /// The active adopted lane whose provider binding names `link`'s session.
    func activeLane(for link: RemoteSessionSelection) -> Worktree? {
        allWorktrees.first { worktree in
            guard worktree.status == .active, let binding = worktree.providerBinding else { return false }
            return binding.provider == link.provider && !binding.sessionID.isEmpty
                && binding.sessionID == link.sessionID
        }
    }

    /// Whether a banner click for `link` can be answered now: the initial
    /// load has finished (`isInitialStateLoaded`), the repos (`reposLoaded`)
    /// and the worktrees (`worktreesLoaded`) have each loaded at least once,
    /// and either the session has an active lane, which answers it from the
    /// worktree list alone, or the remote mirror has loaded
    /// (`remoteMirrorLoaded`). A launch that could not connect sets the first
    /// with none of the lists loaded.
    func remoteSessionLinkCanBeAnswered(_ link: RemoteSessionSelection) -> Bool {
        isInitialStateLoaded && reposLoaded && worktreesLoaded
            && (remoteMirrorLoaded || activeLane(for: link) != nil)
    }

    /// Replay the banner click `navigateToRemoteSession` held, once it can be
    /// answered (`remoteSessionLinkCanBeAnswered`). Until then this does
    /// nothing and the click stays held, unless it has expired
    /// (`dropExpiredRemoteSessionLink`), when it is dropped unanswered with
    /// an error toast. Taking the click dismisses its progress toast, and the
    /// replay's answer puts up its own toast, if it has one.
    ///
    /// Called at the end of `connectAndLoadInitialState()`, at the end of
    /// every `refreshAll()`, and by every `refreshRemote()` that gets the
    /// daemon's answer. So a click held across a failed load is replayed once
    /// the last list it lacked has loaded, whichever caller loads it: after a
    /// launch that could not connect, the poll's reconnect loads the remote
    /// mirror (`pollTickDidReconnect`) and that tick's `refreshAll()` the
    /// repos and worktrees. A load that succeeds without the session still
    /// answers with the not-found toast.
    @MainActor
    func drainPendingRemoteSessionLink() {
        guard let pending = pendingRemoteSessionLink, !dropExpiredRemoteSessionLink(),
              remoteSessionLinkCanBeAnswered(pending) else { return }
        dropHeldRemoteSessionLink()
        navigateToRemoteSession(provider: pending.provider, sessionID: pending.sessionID)
    }

    /// Drop the held banner click, if any, so no later load replays it, and
    /// dismiss the progress toast its hold showed if that toast is still the
    /// one on screen; a toast that has replaced it is left alone. Every user
    /// navigation that comes after the click calls this through
    /// `userDidNavigate`, and every selection change through
    /// `recordNavigation`, which lists them; the drain that takes the click
    /// to answer it and its expiry call it directly.
    @MainActor
    func dropHeldRemoteSessionLink() {
        guard pendingRemoteSessionLink != nil else { return }
        pendingRemoteSessionLink = nil
        if let toastID = pendingRemoteSessionLinkToastID, activeToast?.id == toastID {
            dismissToast()
        }
    }

    /// How long a banner click stays held. It covers the daemon starting up at
    /// launch; a click older than that no longer matches what the user is doing.
    static let heldRemoteSessionLinkLifetime: TimeInterval = 60

    /// Drop a held click older than `heldRemoteSessionLinkLifetime`,
    /// unanswered, and put an error toast in place of its progress toast: the
    /// user saw the session being opened, so they are told it was not. The
    /// error shows only while that progress toast is still up or no toast is,
    /// never over a toast that has replaced it. Its wording holds whatever
    /// kept the click held: the lists, the remote list, or no daemon at all.
    /// Returns whether it dropped one. Checked by every poll tick, connected
    /// or not (`pollTickDidFire`), and by every drain and retry; nothing else
    /// times the click.
    @MainActor
    @discardableResult
    func dropExpiredRemoteSessionLink() -> Bool {
        guard let pending = pendingRemoteSessionLink, let heldAt = pendingRemoteSessionLinkHeldAt,
              now().timeIntervalSince(heldAt) > Self.heldRemoteSessionLinkLifetime else { return false }
        let replacesNoOtherToast = activeToast == nil || activeToast?.id == pendingRemoteSessionLinkToastID
        dropHeldRemoteSessionLink()
        if replacesNoOtherToast {
            showErrorToast("Couldn't open the remote session: TBD couldn't load in time.")
        }
        remoteLogger.info(
            "Dropping an expired banner click for \(pending.provider, privacy: .public)/\(pending.sessionID, privacy: .public)")
        return true
    }

    /// Retry the remote load while a banner click is held for it. A load that
    /// fails while the app stays connected is not retried by
    /// `pollTickDidReconnect`, which runs only on a reconnect, so without
    /// this the click would wait for an unrelated `.remoteSessionsChanged`.
    /// The poll cycle calls it after its `refreshAll()`. It loads nothing
    /// when no click is held or the mirror has loaded, and drops an expired
    /// click instead of loading for it, so a daemon that refuses `remote.*`
    /// is asked again only until the click is answered, dropped by a later
    /// navigation, or expired.
    @MainActor
    func retryRemoteLoadForHeldClick() async {
        guard pendingRemoteSessionLink != nil, !remoteMirrorLoaded else { return }
        if dropExpiredRemoteSessionLink() { return }
        await refreshRemote()
    }

    /// The first step of every poll tick, before the tick tries to connect
    /// and outside its cycle's in-flight guard, so it runs every tick whatever
    /// the connection state: it expires a held banner click
    /// (`dropExpiredRemoteSessionLink`). The drain and the retry check expiry
    /// too, but only a connected tick whose cycle is not still in flight
    /// reaches them, so while the daemon cannot be reached, or a refresh
    /// hangs, this is what takes the click's progress toast down.
    @MainActor
    func pollTickDidFire() {
        dropExpiredRemoteSessionLink()
    }

    // MARK: - Rename push (docs/remote-provider-contract.md § `rename`)

    /// Whether a provider's declared capability list includes the optional
    /// `rename` verb. Pure gate extracted for direct testing — mirrors
    /// `classifyRemoteRefreshFailure`.
    nonisolated static func supportsRenamePush(capabilities: [String]) -> Bool {
        capabilities.contains("rename")
    }

    /// Pushes a display-name rename to the provider when — and only when —
    /// it declares the `rename` capability, so other clients of the same
    /// backend (another machine, or the provider's own UI) see the new title
    /// too. Best-effort: any failure is logged, never surfaced to the user —
    /// `remoteSessionDisplayNames` is already the source of truth for THIS
    /// client regardless of whether the push lands, and the contract
    /// requires the verb to stay entirely optional (a provider without it —
    /// or one that fails this call — must keep working with a local-only
    /// name). Never invoked with an empty `title`: clearing a local override
    /// back to the provider's own reported title isn't a rename to push
    /// upstream. Exposed as a plain `async` function (not itself
    /// `Task`-wrapped) so tests can await it deterministically —
    /// `renameRemoteSession` is what wraps it in a fire-and-forget `Task`.
    func pushRemoteRenameIfSupported(provider: String, sessionID: String, title: String) async {
        guard !title.isEmpty else { return }
        let capabilities = remoteProviders.first { $0.config.name == provider }?.describe?.capabilities ?? []
        guard AppState.supportsRenamePush(capabilities: capabilities) else { return }
        do {
            try await remoteRenamePusher(provider, sessionID, title)
        } catch {
            remoteLogger.error(
                "remoteRename push failed for \(provider, privacy: .public)/\(sessionID, privacy: .public): \(error, privacy: .public)")
        }
    }

    // MARK: - Pinned dock

    /// Pin or unpin a remote session for the sidebar's pinned dock, then
    /// re-fetch the mirror so the dock reflects daemon state.
    ///
    /// No optimistic local update, deliberately — same reasoning as
    /// `setPinned(worktreeID:pinned:)`: the daemon stamps `pinnedAt`, so pin
    /// ORDER is server-assigned and a guessed local timestamp could order the
    /// dock differently from the next refresh. A failed pin therefore visibly
    /// does not take, which is honest.
    func setRemoteSessionPinned(provider: String, sessionID: String, pinned: Bool) async {
        do {
            try await remoteSessionPinSetter(provider, sessionID, pinned)
            await refreshRemote()
        } catch {
            remoteLogger.error(
                "Failed to set remote session pin for \(provider, privacy: .public)/\(sessionID, privacy: .public): \(error, privacy: .public)")
            showAlert("Couldn't update pin: \(error.localizedDescription)", isError: true)
        }
    }

    /// Whether this session currently carries a dock pin. Reads the mirror
    /// (not a local copy of the row) so a menu built from a stale row still
    /// offers the correct Pin/Unpin verb.
    func remoteSessionIsPinned(provider: String, sessionID: String) -> Bool {
        remoteSessions.first { $0.provider == provider && $0.payload.id == sessionID }?.pinnedAt != nil
    }

    // MARK: - Destroying a session

    /// Whether the daemon currently permits `remote.delete`
    /// (`remote_delete_enabled`). Read from the capability payload rather than
    /// assumed, so with the flag off the menus compose no Delete at all instead
    /// of offering a destructive action the daemon would refuse.
    var remoteDeleteEnabled: Bool {
        daemonCapabilities?.remoteDeleteEnabled ?? Config.remoteDeleteEnabledDefault
    }

    /// Destroy a remote session, confirming first unless nothing is at stake.
    ///
    /// **TBD asks for a receipt whenever the provider can give one.** The
    /// contract forbids a *provider* from implying retention, not a caller from
    /// requesting it, and the request is what this whole design is for:
    /// destroying a session should not destroy the conversation. The receipt is
    /// also what a later Revive-as-reseed reads. When the provider does not
    /// declare `transcript.retain` no receipt is possible, and the confirmation says so in
    /// as many words — that is the branch a user most needs to see.
    ///
    /// The confirmation itself is `RemoteDeleteConfirmation.decide`, which is
    /// pure; this method supplies the facts and runs the alert. `expiresAt` is
    /// nil at this point on purpose: no receipt exists yet, and the contract
    /// makes stating an expiry TBD does not know a MUST NOT.
    func deleteRemoteSession(provider: String, sessionID: String) async {
        let session = remoteSessions.first {
            $0.provider == provider && $0.payload.id == sessionID
        }
        let capabilities = remoteProviders.first { $0.config.name == provider }?
            .describe?.capabilities ?? []
        let willRetain = capabilities.contains(RemoteCapability.transcriptRetain)
        let decision = RemoteDeleteConfirmation.decide(
            state: session?.payload.state ?? .unknown,
            workspaceDirty: session?.payload.reportsDirtyWorkspace ?? false,
            willRetain: willRetain,
            sessionTitle: session?.payload.title ?? "",
            expiresAt: nil)
        if case .confirm(let message) = decision, !remoteDeleteConfirmer(message) {
            return
        }
        do {
            let outcome = try await remoteSessionDeleter(provider, sessionID, willRetain)
            if !outcome.deleted {
                // Not a failure: the contract has `delete` succeed on an id the
                // provider no longer has. Say so rather than reporting nothing,
                // because a gesture that appears to do nothing is
                // indistinguishable from one that missed.
                showAlert("That session was already gone on \(provider).")
            }
            await refreshRemote()
        } catch {
            remoteLogger.error(
                "remoteDelete failed for \(provider, privacy: .public)/\(sessionID, privacy: .public): \(error, privacy: .public)")
            showAlert("Couldn't delete the session: \(error.localizedDescription)", isError: true)
        }
    }

    /// Present the destructive confirm. Modal, mirroring
    /// `confirmDefaultAccountFallback` for structure. "Delete" is still the
    /// first button added — on macOS that's the rightmost, conventional
    /// position for the confirming action, and `.alertFirstButtonReturn`
    /// keeps meaning "the user chose to delete." But AppKit also makes the
    /// first button the Return-key default, and this action is irreversible,
    /// so the key equivalents are reassigned explicitly: Delete loses Return,
    /// Cancel gets it (Escape already cancels). No keystroke by itself
    /// destroys a session.
    @MainActor
    func confirmRemoteDelete(message: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete this remote session?"
        alert.informativeText = message
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        // HIG: destructive action shouldn't be the Return-key default (same
        // pattern as AppState.noteCloseConfirmer / LegacyHooksCoordinator's
        // migrate dialog).
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Creating a session

    /// Create a remote session with no form in front of it — the one-click
    /// path, taken only when `RemoteCreateFormLogic.launch` established that
    /// every required answer was already knowable.
    ///
    /// The sheet reports a failure inline, beside the field that caused it;
    /// with no sheet there is nowhere for a message to live, so a failure
    /// becomes an error toast. It must never be silent: from the user's side a
    /// click that creates nothing and says nothing is indistinguishable from a
    /// click that missed.
    func createRemoteSession(
        provider: String, paramsJSON: String, parentWorktreeID: UUID? = nil, repoID: UUID? = nil
    ) async {
        do {
            _ = try await createRemoteLane(
                provider: provider, paramsJSON: paramsJSON,
                parentWorktreeID: parentWorktreeID, repoID: repoID)
        } catch {
            remoteLogger.error(
                "one-click remoteCreate failed for provider=\(provider, privacy: .public): \(error, privacy: .public)")
            showErrorToast("Couldn't start remote session: \(error.localizedDescription)")
        }
    }

    // MARK: - The optimistic lane

    /// Start a remote session behind an optimistic sidebar row, and retire that
    /// row once the real one lands. The single create path — the one-click `+`,
    /// the nested `+` and `RemoteCreateSheet` all come through here, so a lane
    /// looks the same however it was started. Rethrows so the sheet can keep
    /// reporting a failure inline, next to the field that caused it.
    ///
    /// A local create is swapped on the id `worktree.create` returns
    /// (`AppState.replaceCreationPlaceholder`). This one cannot be: the RPC
    /// answers with the PROVIDER's session payload, while the worktree row is
    /// minted separately by `RemoteSessionAdopter` under an unrelated UUID.
    /// The `(provider, sessionID)` pair the row carries in its
    /// `Worktree.location` is the only fact both sides share, so that is what
    /// retires the placeholder — see `RemoteLanePlaceholder.adoptedRow`.
    ///
    /// `repoID` is the section the placeholder belongs in. nil means the caller
    /// has no repo context (the Remote section's own provider header), and then
    /// there is nowhere to draw a row: the create still happens, with exactly
    /// the behavior it had before there were placeholders at all.
    @discardableResult
    func createRemoteLane(
        provider: String, paramsJSON: String, parentWorktreeID: UUID? = nil, repoID: UUID?
    ) async throws -> RemoteSessionPayload {
        let placeholderID = beginRemoteLanePlaceholder(
            provider: provider, paramsJSON: paramsJSON,
            parentWorktreeID: parentWorktreeID, repoID: repoID)
        do {
            let session = try await remoteSessionCreator(provider, paramsJSON, parentWorktreeID)
            if let placeholderID {
                await settleRemoteLanePlaceholder(placeholderID, sessionID: session.id)
            }
            return session
        } catch {
            // A thrown create means there is no session and no row coming:
            // both `remote.create` attempts timed out, the provider refused, or
            // the daemon did. Whoever called this reports it — the placeholder
            // must not outlive the attempt, because a lane that never resolves
            // is worse than the wait it was drawn to cover.
            if let placeholderID { dropRemoteLanePlaceholder(placeholderID) }
            throw error
        }
    }

    /// Draw the placeholder row, select it, and start tracking it. Returns the
    /// placeholder's id, or nil when there is no repo section to draw it in.
    ///
    /// Deliberately mirrors `createWorktree`'s opening: a `.creating` row with
    /// no path and no tmux server, added to `pendingWorktreeIDs` so
    /// `refreshWorktrees` preserves it across every poll until it is retired.
    /// It carries `parentWorktreeID` for the same reason a local placeholder
    /// does — a lane started from a row's nested `+` must appear under that
    /// row, not at top level.
    ///
    /// Unlike a local placeholder it does NOT arm rename-on-create: the name
    /// here is a guess at what the provider will title the session, and the
    /// adopted row's own `displayName` replaces it — typing into a field that
    /// is about to be overwritten would lose the rename.
    private func beginRemoteLanePlaceholder(
        provider: String, paramsJSON: String, parentWorktreeID: UUID?, repoID: UUID?
    ) -> UUID? {
        guard let repoID else { return nil }
        let name = RemoteLanePlaceholder.displayName(
            paramsJSON: paramsJSON, fallback: NameGenerator.generate())
        let placeholder = Worktree(
            repoID: repoID,
            name: name,
            displayName: name,
            branch: "",
            path: "",
            status: .creating,
            tmuxServer: "",
            parentWorktreeID: parentWorktreeID,
            location: .remote(provider: provider, sessionID: "")
        )
        pendingWorktreeIDs.insert(placeholder.id)
        worktrees[repoID, default: []].append(placeholder)
        selectedWorktreeIDs = [placeholder.id]
        pendingRemoteLanes.append(
            PendingRemoteLane(
                id: placeholder.id, repoID: repoID, provider: provider, sessionID: nil))
        return placeholder.id
    }

    /// Retire the placeholder now that `remote.create` has named the session.
    ///
    /// Both arrival orders end with exactly one row, and neither depends on
    /// which happened:
    ///
    ///  - The row is already here — a poll landed in the window between the
    ///    daemon adopting the session and this call — so the swap happens
    ///    immediately, on the session id that just became knowable.
    ///  - The row is not here yet. `remote.create` adopts before it answers
    ///    (`RPCRouter+RemoteHandlers.handleRemoteCreate`), so a refresh STARTED
    ///    now is authoritative: it either brings the row or tells us no row is
    ///    coming.
    ///
    /// "No row is coming" is a real outcome, not a bug — a session whose repo
    /// TBD cannot resolve is never adopted and lives in the Remote section
    /// alone. The placeholder goes either way, and the user is told, because a
    /// lane that stays `.creating` forever is exactly the ghost this whole path
    /// must not produce.
    private func settleRemoteLanePlaceholder(_ placeholderID: UUID, sessionID: String) async {
        guard let index = pendingRemoteLanes.firstIndex(where: { $0.id == placeholderID })
        else { return }
        pendingRemoteLanes[index].sessionID = sessionID
        if swapRemoteLanePlaceholderIfAdopted(placeholderID) { return }
        await remoteLaneRowsRefresher()
        if swapRemoteLanePlaceholderIfAdopted(placeholderID) { return }
        dropRemoteLanePlaceholder(placeholderID)
        showTransientToast(
            "Remote session started, but no lane appeared for it — look for it in the Remote section.",
            style: .notice)
    }

    /// Replace the placeholder with the adopted row if it has arrived, moving
    /// the selection along with it. Answers false when nothing matches yet.
    ///
    /// The selection only follows when it was still on the placeholder: a
    /// remote create can take a minute, and a user who clicked elsewhere while
    /// waiting must not be yanked back.
    @discardableResult
    private func swapRemoteLanePlaceholderIfAdopted(_ placeholderID: UUID) -> Bool {
        guard let lane = pendingRemoteLanes.first(where: { $0.id == placeholderID }),
              let row = RemoteLanePlaceholder.adoptedRow(for: lane, in: allWorktrees)
        else { return false }
        removeRemoteLanePlaceholderRow(lane)
        if selectedWorktreeIDs == [placeholderID] {
            selectedWorktreeIDs = [row.id]
        }
        return true
    }

    /// Remove the placeholder with no row to put in its place — a failed
    /// create, or a session nothing adopted. Clears a selection left pointing
    /// at it so the detail pane doesn't sit on a row that no longer exists.
    private func dropRemoteLanePlaceholder(_ placeholderID: UUID) {
        guard let lane = pendingRemoteLanes.first(where: { $0.id == placeholderID }) else { return }
        removeRemoteLanePlaceholderRow(lane)
        if selectedWorktreeIDs == [placeholderID] {
            selectedWorktreeIDs = []
        }
    }

    /// Drop the placeholder row and every trace of it — the row itself, the
    /// pending marker `refreshWorktrees` preserves it by, and its lane entry.
    private func removeRemoteLanePlaceholderRow(_ lane: PendingRemoteLane) {
        worktrees[lane.repoID]?.removeAll { $0.id == lane.id }
        pendingWorktreeIDs.remove(lane.id)
        pendingRemoteLanes.removeAll { $0.id == lane.id }
    }

    // MARK: - Settings toggle (Task 11)

    /// Persist the remote-backends master switch, then re-fetch capabilities
    /// so the Settings toggle reflects the daemon's persisted state, keeping
    /// the last known value (R8-M1): a transient RPC failure right after a
    /// successful set must not snap the toggle back off. The daemon only constructs its `RemoteProviderManager`
    /// at boot (`RPCRouter+RemoteHandlers.swift`), so a successful set here
    /// does NOT itself start polling — `remoteBackendsLive` in the refreshed
    /// capabilities is what tells the Settings view whether a restart has
    /// happened yet (see `remoteBackendsStatusCaption`).
    func setRemoteBackendsEnabled(_ enabled: Bool) async {
        do {
            try await remoteBackendsSetter(enabled)
            await refreshDaemonCapabilities()
        } catch {
            remoteLogger.error("Failed to set remote backends: \(error, privacy: .public)")
            showAlert("Failed to set remote backends: \(error.localizedDescription)", isError: true)
        }
    }

    /// Caption for the Remote Sessions toggle, telling the user which of the
    /// four `(remoteBackendsEnabled, remoteBackendsLive)` states they're
    /// actually in. The daemon only builds its `RemoteProviderManager` at
    /// boot, so the persisted flag and the live manager can disagree in
    /// BOTH directions:
    /// - `(true, false)`: the flag was flipped on since the daemon last
    ///   booted — polling has not started yet.
    /// - `(false, true)`: the flag was flipped off after the manager was
    ///   already live — the daemon never tears the manager down on disable
    ///   (only on process exit), so a poller from before this change keeps
    ///   running even though every `remote.*` RPC is now gated off.
    /// Pure mapping, directly testable without a daemon — mirrors
    /// `classifyRemoteRefreshFailure`.
    nonisolated static func remoteBackendsStatusCaption(enabled: Bool, live: Bool) -> String {
        switch (enabled, live) {
        case (false, false):
            return "Off. Turning this on requires a daemon restart before polling starts."
        case (true, false):
            return "On, but restart the daemon to start polling."
        case (true, true):
            return "On and running — polling registered providers."
        case (false, true):
            return "Off, but a poller from before this change is still running in the daemon — restart to fully stop it."
        }
    }

    /// Persist the Claude cloud gate, then re-fetch capabilities so the
    /// Settings toggle reflects the daemon's persisted state. Cloud requires
    /// BOTH this flag and the outer remote-backends flag, and neither takes
    /// effect until the daemon restarts.
    func setClaudeCloudEnabled(_ enabled: Bool) async {
        do {
            try await claudeCloudFlagSetter(enabled)
            await refreshDaemonCapabilities()
        } catch {
            remoteLogger.error("Failed to set Claude cloud sessions: \(error, privacy: .public)")
            showAlert(
                "Failed to set Claude cloud sessions: \(error.localizedDescription)", isError: true)
        }
    }

    /// Caption for the Claude cloud toggle, telling the user which state they
    /// are actually in across three inputs: the persisted cloud flag
    /// (`enabled`), whether the built-in provider is actually live in the
    /// daemon right now (`live`, frozen at boot), and the persisted state of
    /// the OUTER remote-sessions flag (`remoteBackendsEnabled`, re-read on
    /// every fetch). Cloud requires both flags simultaneously true AT BOOT to
    /// go live (`Daemon.swift`), but `config.setClaudeCloud` persists this
    /// flag unconditionally — it does not check the outer flag
    /// (`RPCRouter+ConfigHandlers.swift`) — so `enabled` can be true while
    /// `remoteBackendsEnabled` is false, and a caption built from `(enabled,
    /// live)` alone would call that state "on" when a restart right now would
    /// not actually start cloud sessions.
    ///
    /// `remoteBackendsLive` (the outer flag's own boot-frozen liveness) is
    /// deliberately NOT a parameter here: whenever `live` is true, the outer
    /// manager was necessarily live at that same boot (cloud's boot-time gate
    /// checks `remoteBackendsEnabled` before constructing the manager at all),
    /// so `live` already implies the outer manager was live — a separate
    /// `remoteBackendsLive` input could never disagree with `live` in any
    /// reachable state and would only add branches nothing can distinguish.
    /// The outer flag's OWN restart/live nuance is already surfaced by the
    /// sibling `remoteBackendsStatusCaption`, rendered directly above this
    /// toggle — this caption only needs to say when the outer flag's CURRENT
    /// value changes what a restart would do to cloud.
    nonisolated static func claudeCloudStatusCaption(
        enabled: Bool, live: Bool, remoteBackendsEnabled: Bool
    ) -> String {
        switch (enabled, live, remoteBackendsEnabled) {
        case (false, false, false):
            return "Off. Turning this on requires remote sessions above enabled and a daemon restart before cloud sessions appear."
        case (false, false, true):
            return "Off. Turning this on requires a daemon restart before cloud sessions appear."
        case (false, true, _):
            return "Off, but the provider registered before this change is still live in the daemon — restart to fully stop it."
        case (true, false, false):
            return "On, but remote sessions above are off — enable both, then restart the daemon before cloud sessions appear."
        case (true, false, true):
            return "On, but restart the daemon before cloud sessions appear."
        case (true, true, false):
            return "On, but remote sessions above are now off — restarting will stop cloud sessions unless you re-enable remote sessions above first."
        case (true, true, true):
            return "On and running — cloud sessions are being polled."
        }
    }

    /// Whether the cloud toggle can be operated at all. Cloud is reached
    /// through the same `remote.*` verbs as every other provider, so it is a
    /// second gate INSIDE the remote-sessions switch and never a bypass —
    /// turning it on while the outer switch is off would promise something no
    /// verb can deliver. A named function rather than an inline `.disabled(…)`
    /// expression, so both branches are assertable without a view harness.
    nonisolated static func claudeCloudToggleOperable(remoteBackendsEnabled: Bool) -> Bool {
        remoteBackendsEnabled
    }

    /// What cloud sessions TBD can see, stated once and independently of
    /// which flag state the user is in.
    ///
    /// `list` answers from the ledger of what THIS machine started, because no
    /// supported interface enumerates an account's cloud sessions. So a
    /// session begun on claude.ai, in the mobile app, or by `claude --cloud`
    /// in a terminal TBD did not spawn has no row here at all — not a partial
    /// one, not a stale one, simply none. Saying so makes the absence read as
    /// a property of the feature rather than as a bug.
    ///
    /// A separate value from `claudeCloudStatusCaption` deliberately: that
    /// function's seven arms answer "which state am I in", they are pinned
    /// byte-for-byte by tests, and this sentence is true in all seven.
    nonisolated static let claudeCloudScopeCaption =
        "Only sessions started from TBD on this Mac appear here — one begun on claude.ai, in the "
        + "mobile app, or from a terminal TBD did not spawn is not listed."
}

// MARK: - Toolbar actions for the selected remote session

extension AppState {
    /// The name the window toolbar shows for a selected remote session — the
    /// same resolution the sidebar row uses (local rename, else provider
    /// title, else session id).
    func remoteSessionDisplayName(for selection: RemoteSessionSelection) -> String {
        let title = remoteSessions.first {
            $0.provider == selection.provider && $0.payload.id == selection.sessionID
        }?.payload.title
        return remoteSessionDisplayName(
            provider: selection.provider, sessionID: selection.sessionID, providerTitle: title)
    }

    /// Whether the toolbar offers Stop for `selection` — see
    /// `RemoteSessionDetailGates.showsStop`.
    func remoteSessionShowsStop(_ selection: RemoteSessionSelection) -> Bool {
        let session = remoteSessions.first {
            $0.provider == selection.provider && $0.payload.id == selection.sessionID
        }
        let provider = remoteProviders.first { $0.config.name == selection.provider }
        return RemoteSessionDetailGates.showsStop(
            sessionExists: session != nil,
            gone: session?.gone ?? false,
            snapshotFresh: provider?.hasStaleSnapshot != true)
    }

    /// Ask the provider to terminate the session. Failures are logged; the
    /// next `list` poll is what reports the session's actual fate.
    func stopRemoteSession(_ selection: RemoteSessionSelection) async {
        do {
            try await daemonClient.remoteStop(provider: selection.provider, sessionID: selection.sessionID)
        } catch {
            remoteLogger.error(
                "remoteStop failed for \(selection.provider, privacy: .public)/\(selection.sessionID, privacy: .public): \(error, privacy: .public)")
        }
    }
}
