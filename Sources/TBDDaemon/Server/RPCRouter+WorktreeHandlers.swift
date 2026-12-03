import Foundation
import os
import TBDShared

private let logger = Logger(subsystem: "com.tbd.daemon", category: "worktreeHandlers")

extension RPCRouter {

    // MARK: - Worktree Handlers

    func handleWorktreeCreate(
        _ paramsData: Data, actor: ActuationActor? = nil
    ) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeCreateParams.self, from: paramsData)
        let useExistingBranch = params.useExistingBranch ?? false

        // The primary Claude terminal's own values, kept on its row so later
        // starts of its session can reapply them — the Claude model among
        // them, which every later start passes ahead of the profile's model.
        // Plugin folders are checked here, before phase 1 inserts the row and
        // so before phase 2 adds a git worktree or a branch, because the
        // starter is there to see a bad path; a later start that finds one
        // gone skips it instead. They are checked whatever the primary turns
        // out to be: the lifecycle resolves that, and ignores these values for
        // a Codex primary. Like the repo lookup below, this is validation, so
        // it precedes the actuation row.
        let claudeSpawnExtras: ClaudeSpawnExtras?
        do {
            let pluginDirs = try ClaudePluginDirs.validated(
                params.pluginDirs ?? [],
                homeDirectory: NSHomeDirectory(),
                fileExists: { FileManager.default.fileExists(atPath: $0) })
            claudeSpawnExtras = ClaudeSpawnExtras(
                claudeSettingsOverlay: params.claudeSettingsOverlay,
                pluginDirs: pluginDirs,
                model: params.model).nonEmpty
        } catch {
            return RPCResponse(error: "\(error)")
        }

        // An explicit profile that is missing or has no credentials is refused
        // here, for the same reason: phase 2 runs detached, so a caller that
        // does not wait would never see a refusal from there. The profile is
        // checked whatever the primary turns out to be.
        if let profileID = params.profileID,
           let refusal = try await explicitProfileCheck.refusal(
               for: profileID, requireCredentials: true) {
            return RPCResponse(error: refusal)
        }

        // The spawn gate, asked here for the same reason: a daemon that cannot
        // start a pty holder can open none of this worktree's tabs, and a
        // refusal from detached phase 2 would reach a caller that does not wait
        // only as a failed create. Asked before phase 1, so nothing is made or
        // recorded; phase 2 asks it again for its other callers.
        if case .failure(let refusal) = TerminalSpawnTransport.decide(registry: holderRegistry) {
            return RPCResponse(error: refusal.message)
        }

        // Phase 1: Fast — insert DB row with status = .creating, return immediately
        let pending = try await lifecycle.beginCreateWorktree(
            repoID: params.repoID,
            folder: params.folder,
            branch: params.branch,
            displayName: params.displayName,
            parentWorktreeID: params.parentWorktreeID,
            siblingOfWorktreeID: params.siblingOfWorktreeID,
            callerWorktreeID: params.callerWorktreeID,
            suppressAutoParent: params.suppressAutoParent ?? false,
            useExistingBranch: useExistingBranch,
            prNumber: params.prNumber,
            // The parent is disarmed below, once start admission has let the
            // create through; a held create leaves the parent as it was.
            disarmParent: false
        )

        // Reads precede the row; the row precedes the acts. This lookup is a
        // plain DB read, so a missing repo is pre-row validation — the create is
        // refused before anything claims it was about to be dispatched, exactly
        // as the worktree-not-found guards on the sibling handlers do.
        guard let repo = try await db.repos.get(id: params.repoID) else {
            // Mirror completeCreateWorktree's guard: clean up the .creating row
            // inserted by beginCreateWorktree so it can't be orphaned forever.
            try? await db.worktrees.delete(id: pending.id)
            throw WorktreeLifecycleError.repoNotFound(params.repoID)
        }

        // Creation ends in a spawn — the lifecycle's phase 2/3 opens this
        // worktree's primary terminals, the same call `worktree.revive` reaches
        // — so it gets the same shape of row: one per call, naming the worktree,
        // with no terminal (those are minted inside the lifecycle phase). Phase
        // 1 above is DB-only and touches no process, which is why the row can
        // sit after it and still precede every acting step.
        let actuationID: String
        do {
            actuationID = try await beginActuation(
                .worktreeCreate, actor: actor,
                target: ActuationTarget(worktree: pending.id.uuidString))
        } catch {
            // Same cleanup the repo guard above does: an unrecordable spawn is
            // refused, so don't leave the `.creating` row orphaned forever.
            try? await db.worktrees.delete(id: pending.id)
            throw error
        }

        // Start admission: this create ends in the primary agent's spawn. The
        // phase-1 `.creating` row is the only thing written so far, and a hold
        // removes it so nothing of the create remains. The parent's
        // auto-archive setting is not touched until the gate has passed.
        let configuredPrimary = (try? await db.config.get())?.primaryAgentPreference
        let primaryAgent = StartAdmissionAgent(
            params.primaryAgentPreference ?? configuredPrimary ?? .defaultValue)
        if let held = await holdStartIfDenied(
            actuationID, actor: actor, agent: primaryAgent, worktreeID: pending.id) {
            var leftovers: [String] = []
            do {
                try await db.worktrees.delete(id: pending.id)
            } catch {
                logger.error("held worktree.create left the creating row \(pending.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                leftovers.append("worktree row \(pending.id.uuidString)")
            }
            return Self.heldResponse(held.error ?? "", leftovers: leftovers)
        }

        if let parentID = pending.parentWorktreeID {
            await lifecycle.disarmAutoArchive(parentID: parentID)
        }

        // Arm the per-worktree auto-archive-on-merge override when the spawn
        // requested it. nil leaves the row following the global default.
        if let autoArchive = params.autoArchiveOnMerge {
            do {
                try await db.worktrees.setAutoArchiveOnMerge(id: pending.id, value: autoArchive)
            } catch {
                logger.warning("failed to arm auto-archive for \(pending.id, privacy: .public): \(error, privacy: .public)")
            }
        }

        // Phase 1.5: Fetch from origin (coalesced, with tight timeout)
        // Fire off as a background task so it doesn't block the RPC response.
        // Phase 2 will re-await before git worktree add; FetchCache's singleflight
        // means the second await joins the in-flight fetch or is a no-op if cached.
        let repoPath = repo.path
        let defaultBranch = repo.defaultBranch
        let fetchCache = self.fetchCache
        Task {
            await fetchCache.fetchIfNeeded(repoPath: repoPath, branch: defaultBranch)
        }

        // Phase 2: Fire-and-forget — git operations + tmux setup in background.
        // Serialize per-repo so concurrent creates don't contend on .git/index.lock.
        let lifecycle = self.lifecycle
        let subs = self.subscriptions
        let db = self.db
        let createFailures = self.worktreeCreateFailures
        let initialPrompt = params.prompt
        let userSpecifiedFolder = params.folder != nil
        let userSpecifiedBranch = params.branch != nil
        let cols = params.cols
        let rows = params.rows
        // Pass the raw branch ref (possibly `origin/...`) to phase 2 so it
        // can dispatch to the right git command.
        let existingBranchRef = useExistingBranch ? params.branch : nil
        // Fork-PR rows opt into the refs/pull/<n>/head fetch; decorated
        // same-repo rows leave this false and check out the existing branch.
        let checkoutPRHead = params.checkoutPRHead ?? false
        // Explicit per-creation model-profile override (sidebar `+` picker).
        // nil preserves the repo/scratch/global precedence chain.
        let overrideProfileID = params.profileID
        // Per-spawn Claude model override (picker model buttons, CLI
        // --claude-model). It also rides in `claudeSpawnExtras`, which is what
        // keeps it for later starts; read from there so a blank one is nil.
        let modelOverride = claudeSpawnExtras?.model
        // Per-spawn Codex model, applied only if the primary resolves to Codex.
        let codexModelOverride = params.codexModel
        // Explicit primary agent for this creation. nil preserves the global
        // preference resolved by the lifecycle.
        let primaryAgentPreference = params.primaryAgentPreference
        // handleWorktreeCreate is always repo-scoped (scratch creation uses a
        // separate RPC), so params.repoID is the reliable non-optional source
        // — pending.repoID mirrors it but is now UUID? on the shared model.
        await repoSerializer.submit(repoID: params.repoID) {
            do {
                // Re-await the fetch to ensure it completes before git operations.
                // FetchCache's singleflight means this either joins the in-flight
                // fetch from phase 1.5, or is a no-op if cached within the 60s TTL.
                await fetchCache.fetchIfNeeded(repoPath: repoPath, branch: defaultBranch)

                let completion = try await lifecycle.completeCreateWorktree(worktreeID: pending.id, initialPrompt: initialPrompt, userSpecifiedFolder: userSpecifiedFolder, userSpecifiedBranch: userSpecifiedBranch, cols: cols, rows: rows, existingBranchRef: existingBranchRef, checkoutPRHead: checkoutPRHead, overrideProfileID: overrideProfileID, modelOverride: modelOverride, codexModelOverride: codexModelOverride, primaryAgentPreference: primaryAgentPreference, claudeSpawnExtras: claudeSpawnExtras, rollBackOnFailure: false)
                switch completion {
                case .ready:
                    // Re-read the row: a name-collision retry moves the
                    // checkout off the path `pending` was minted with.
                    let created = (try? await db.worktrees.get(id: pending.id)) ?? pending
                    subs.broadcast(delta: .worktreeCreated(WorktreeDelta(
                        worktreeID: pending.id, repoID: pending.repoID,
                        name: created.name, path: created.localPath
                    )))
                case .preSessionPending:
                    // The lifecycle already broadcast `.worktreeCreated` (and
                    // `.terminalCreated` for the pre-session terminal) so the
                    // app refreshes early; the detached phase-3 task spawns
                    // the primary terminals OUTSIDE this serializer lane and
                    // broadcasts their `.terminalCreated` deltas itself.
                    // Broadcasting again here would duplicate the row.
                    break
                }
            } catch {
                // The reason goes on record BEFORE the row is deleted: the CLI
                // asks for it once it sees the row gone, so recording it after
                // would let that question arrive first and find nothing.
                let reason = WorktreeLifecycle.creationFailureReason(error)
                await createFailures.record(worktreeID: pending.id, reason: reason)
                // Delete the row (saving any first message parked in it) and
                // broadcast an archive delta so clients remove the pending
                // entry. `creationFailed: true` is set ONLY here — this is the
                // single path where a row disappears because its creation
                // actually failed, so it's the only place that can tell
                // clients apart from a deliberate archive of a still-`.creating`
                // row. The delta carries the reason for the app's alert.
                subs.broadcast(delta: .worktreeArchived(
                    await lifecycle.rollBackFailedCreate(worktreeID: pending.id, reason: reason)))
                // `String(describing:)` rather than `localizedDescription`:
                // this line is the only lasting record of the failure — the
                // create runs detached, the delta is gone once broadcast, and
                // the record above holds only a few and not past a restart.
                // An error type that carries a payload but is not bridged as a
                // localized error renders through `localizedDescription` as
                // "<Module>.<Type> error <caseIndex>", which names neither the
                // command that failed nor what it said; `String(describing:)`
                // prints the type's own `description` and falls back to the
                // case with its payload rather than to the case index.
                logger.error("background worktreeCreate failed for \(pending.id, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }

        // Dispatched once the synchronous phase returned, exactly as
        // `worktree.revive` records it: the spawn itself runs in the lifecycle's
        // own background phase, and what this rung can honestly claim is that
        // the daemon handed it off.
        await finishActuation(actuationID, .dispatched)
        return try RPCResponse(result: pending)
    }

    /// `worktree.createFailure`: why a recent background creation failed, from
    /// `worktreeCreateFailures`. Read-only. A nil reason means none is on
    /// record, which `WorktreeCreateFailureResult` spells out.
    func handleWorktreeCreateFailure(_ paramsData: Data) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeCreateFailureParams.self, from: paramsData)
        let reason = await worktreeCreateFailures.reason(for: params.worktreeID)
        return try RPCResponse(result: WorktreeCreateFailureResult(reason: reason))
    }

    func handleWorktreeList(_ paramsData: Data) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeListParams.self, from: paramsData)
        var worktrees = try await db.worktrees.list(
            repoID: params.repoID,
            status: params.status,
            excludeArchived: params.excludeArchived ?? false,
            scratchOnly: params.scratchOnly ?? false,
            limit: params.limit,
            offset: params.offset,
            nameQuery: params.nameQuery
        )
        // Enrich archived worktrees with a real session-file count so the
        // client can filter on actual disk state, not stale stored IDs.
        //
        // Only run this enrichment when the caller explicitly asked for the
        // archived list. The default (status=nil) listing is hit by the app's
        // 2s poll, and counting session files for every row there is wasted
        // work. Each row costs up to three `fileExists` calls to resolve its
        // project directory, plus a listing of that directory when one is
        // found.
        //
        // The deep-link archived lookup opts out via `includeSessionCounts ==
        // false`: it only needs the target row's identity, not its session
        // count.
        if params.status == .archived && (params.includeSessionCounts ?? true) {
            for i in worktrees.indices where worktrees[i].status == .archived {
                if let dir = ClaudeProjectDirectory.resolve(worktreePath: worktrees[i].localPath) {
                    worktrees[i].liveClaudeSessionCount = ClaudeSessionScanner.countSessionFiles(projectDir: dir)
                } else {
                    worktrees[i].liveClaudeSessionCount = 0
                }
            }
        }
        return try RPCResponse(result: worktrees)
    }

    func handleWorktreeArchive(
        _ paramsData: Data, actor: ActuationActor? = nil
    ) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeArchiveParams.self, from: paramsData)

        // A remote lane takes an entirely different path: its files are on
        // another machine, so nothing below — `beginArchiveWorktree` (which
        // resolves through `getLocal` and throws for a remote row), tmux
        // teardown, scrollback capture, the directory removal in phase 2 —
        // has any meaning for it. See `archiveRemoteLane` for the routing and
        // the guards. This is a plain DB read, so it is pre-row validation,
        // the same shape as the worktree-not-found guards on the sibling
        // handlers. A *missing* row is deliberately not handled here: that
        // stays `beginArchiveWorktree`'s throw, recorded as transport-failed,
        // unchanged.
        //
        // A repo-less scratch space is the second such row-shaped fact, read
        // from the same DB row. Phase 1 needs a repo to sync the branch from
        // `git worktree list`, and phase 2 needs one to run the archive hook
        // and to remove the directory (a scratch space has no repo, and its
        // folder must SURVIVE archiving), so it routes to the dedicated
        // `scratch.archive` body instead. The GUI has been routing this
        // client-side all along (`AppState.archiveWorktree`); doing it here
        // means the CLI, hooks, scripts, and every future client get it
        // without repeating the check.
        //
        // `params.force` is deliberately not forwarded to the scratch body. On
        // the repo branch below it lifts the uncommitted-changes guard and
        // skips phase 2's hook, and it never reaches `beginArchiveWorktree`'s
        // own `force`, so the active-children refusal holds for a repo
        // worktree through this door. A scratch archive deletes no folder and
        // runs no phase 2, so neither of the things `force` governs exists
        // there, and passing it through would have made one flag bypass the
        // active-children refusal for a scratch row alone.
        //
        // What the scratch body does not do, all pre-existing and all recorded
        // in the design doc: it runs no archive hook (only the highest-priority
        // hook leg is repo-scoped, so `<worktree>/.worktree-hooks/archive` and
        // the global `~/tbd/hooks/default/archive` would otherwise apply), it
        // captures no scrollback into Closed Terminals, it does not escalate to
        // SIGKILL for a pane surviving SIGHUP, and it records no resumable
        // Claude session ids.
        //
        // `params.moveNestedUp` reaches the repo branch and the remote lane,
        // each of which moves the nested worktrees after its own last guard.
        // The scratch body ignores it, so a scratch space with nested
        // worktrees is still refused.
        let moveNestedUp = params.moveNestedUp ?? false
        if let existing = try await db.worktrees.get(id: params.worktreeID) {
            if !existing.location.isLocal {
                return try await archiveRemoteLane(
                    existing, force: params.force, moveNestedUp: moveNestedUp, actor: actor)
            }
            if existing.isScratch {
                return try await archiveScratchSpace(
                    worktreeID: params.worktreeID, surface: .worktreeArchive, actor: actor)
            }
        }

        // One row per call, naming the worktree and no terminal: the caller
        // asked to archive a worktree, and the per-terminal captures and kills
        // are how `WorktreeLifecycle`'s phase 1 carries that out — sub-steps of
        // one intent, not separate actuations. Same shape as `worktree.create`,
        // for the same reason.
        let actuationID = try await beginActuation(
            .worktreeArchive, actor: actor,
            target: ActuationTarget(worktree: params.worktreeID.uuidString))

        // Phase 1: Fast — update DB, kill tmux, return immediately.
        //
        // Both flags lift the uncommitted-changes guard; only `force` skips
        // the hook in phase 2 below. A refusal from that guard is the daemon
        // declining before it touched anything, so it confirms the row
        // `refused`/`not-eligible` the way a remote lane's guard refusal
        // does, and carries a code so the CLI can append its `--force` hint
        // and the app can offer to archive anyway without reading the
        // sentence. Every other throw is a failure inside the act.
        let worktree: Worktree
        let repo: Repo
        do {
            (worktree, repo) = try await lifecycle.beginArchiveWorktree(
                worktreeID: params.worktreeID,
                discardUncommittedChanges: params.force || (params.discardUncommittedChanges ?? false),
                moveNestedUp: moveNestedUp)
        } catch WorktreeArchiveError.uncommittedChanges(let refusal) {
            let response = RPCResponse(
                error: refusal.message, code: RPCErrorCode.worktreeArchiveUncommitted.rawValue)
            await finishActuation(actuationID, response: response, refusedAs: .notEligible)
            return response
        } catch {
            await finishActuation(actuationID, .transportFailed, error: "\(error)")
            throw error
        }
        await finishActuation(actuationID, .dispatched)

        subscriptions.broadcast(delta: .worktreeArchived(WorktreeIDDelta(
            worktreeID: params.worktreeID
        )))

        // Phase 2: Slow — hook + git worktree remove in background
        let lifecycle = self.lifecycle
        let force = params.force
        Task.detached {
            await lifecycle.completeArchiveWorktree(worktree: worktree, repo: repo, force: force)
        }

        return .ok()
    }

    // MARK: - The remote branches of archive and revive

    /// Retires a remote lane
    /// (`docs/specs/2026-08-16-remote-lane-archive-design.md` §"Archive").
    ///
    /// Two things about the shape are load bearing. **The request row is
    /// written before anything is decided**, and every refusal — remote
    /// backends off, the cloud gate, the capability refusal, the stale
    /// inventory and the two guards alike — confirms it `refused` with the
    /// reason `not-eligible` and the refusal sentence as its detail. A refused
    /// outcome claims no act, only that the daemon declined, so the record
    /// still names solely what was attempted and can answer which archives the
    /// guards stopped (§"The record"). And the `gone` path is confirmed
    /// `dispatched`: no provider call was made, but the row genuinely changed
    /// status, and that is the act the record names.
    ///
    /// The three guard refusals — the ones `force` lifts — carry
    /// `RPCErrorCode.remoteLaneArchiveGuarded`, so the CLI can append its
    /// `--force` hint and the app can offer Archive anyway without reading the
    /// sentence. No other refusal carries that code, because no retry would
    /// get past it. The two gates' refusals carry the gates' own codes
    /// (`RPCErrorCode.remoteBackendsOff`, `RPCErrorCode.claudeCloudOff`),
    /// which offer nothing; every other refusal carries none.
    ///
    /// `stop` is never reached from here. A provider declaring only `stop` is
    /// refused, because ending compute and retiring a record are different
    /// acts and TBD does not decide that a kill is a good enough synonym for a
    /// filing decision.
    ///
    /// The remote path never refused a lane for nested worktrees. With
    /// `moveNestedUp` it moves the lane's direct nested worktrees into the
    /// lane's place (`WorktreeLifecycle.moveNestedIntoPlace(of:)`) once
    /// `archiveDecision` returns `.proceed` and before `performArchive` runs
    /// the provider's verb or files the row. So every refusal above, the
    /// gates' and the guards', moves nothing. The move commits on its own:
    /// when `performArchive` fails after it, as when the provider's
    /// `archive` verb fails, the nested worktrees stay moved and the lane
    /// stays active.
    private func archiveRemoteLane(
        _ worktree: Worktree, force: Bool, moveNestedUp: Bool, actor: ActuationActor?
    ) async throws -> RPCResponse {
        let actuationID = try await beginActuation(
            .worktreeArchive, actor: actor,
            target: ActuationTarget(worktree: worktree.id.uuidString))
        let failure: String?
        do {
            guard let manager = try await remoteGate() else {
                return await declineRemoteLane(
                    actuationID, worktreeID: worktree.id, method: RPCMethod.worktreeArchive,
                    RemoteGateRefusal.backendsDisabled.response)
            }
            // Same inner gate `remote.archive` goes through — this route
            // reaches the identical provider verb, addressed by worktree row
            // instead of by params, and must refuse the same way when cloud is
            // off.
            if case .remote(let provider, _) = worktree.location,
               let refusal = try await cloudGate(provider: provider) {
                return await declineRemoteLane(
                    actuationID, worktreeID: worktree.id, method: RPCMethod.worktreeArchive, refusal)
            }
            let lanes = RemoteLaneLifecycle(db: db, subscriptions: subscriptions, manager: manager)
            let step: RemoteLaneLifecycle.ArchiveStep
            switch try await lanes.archiveDecision(for: worktree, force: force) {
            case .refused(let message):
                return await declineRemoteLane(
                    actuationID, worktreeID: worktree.id, method: RPCMethod.worktreeArchive, RPCResponse(error: message))
            case .guarded(let message):
                return await declineRemoteLane(
                    actuationID, worktreeID: worktree.id, method: RPCMethod.worktreeArchive,
                    RPCResponse(error: message, code: RPCErrorCode.remoteLaneArchiveGuarded.rawValue))
            case .proceed(let decided):
                step = decided
            }
            if moveNestedUp {
                try await lifecycle.moveNestedIntoPlace(of: worktree.id)
            }
            failure = try await lanes.performArchive(step, worktree: worktree)
        } catch {
            await finishActuation(actuationID, .transportFailed, error: "\(error)")
            throw error
        }
        if let failure {
            await finishActuation(actuationID, .transportFailed, error: failure)
            return RPCResponse(error: failure)
        }
        await finishActuation(actuationID, .dispatched)
        return .ok()
    }

    /// Returns a remote lane to the working set
    /// (`docs/specs/2026-08-16-remote-lane-archive-design.md` §"Revive").
    /// Same record shape as `archiveRemoteLane`: the request row first, every
    /// refusal confirmed `refused`/`not-eligible` with its sentence, and an act
    /// confirmed by its outcome. Revive has no `force` to lift a refusal, so
    /// none carries a code that offers one: the two gates' refusals carry the
    /// gates' own codes (`RPCErrorCode.remoteBackendsOff`,
    /// `RPCErrorCode.claudeCloudOff`), and every other refusal carries none. Returns the refreshed worktree,
    /// exactly as the local path does, so the caller sees the row it asked for
    /// rather than the archived snapshot it passed in.
    private func reviveRemoteLane(
        _ worktree: Worktree, actor: ActuationActor?
    ) async throws -> RPCResponse {
        let actuationID = try await beginActuation(
            .worktreeRevive, actor: actor,
            target: ActuationTarget(worktree: worktree.id.uuidString))
        let failure: String?
        do {
            guard let manager = try await remoteGate() else {
                return await declineRemoteLane(
                    actuationID, worktreeID: worktree.id, method: RPCMethod.worktreeRevive,
                    RemoteGateRefusal.backendsDisabled.response)
            }
            // See `archiveRemoteLane`'s matching comment: same inner gate as
            // `remote.unarchive`, same worktree-addressed route to the same
            // provider verb.
            if case .remote(let provider, _) = worktree.location,
               let refusal = try await cloudGate(provider: provider) {
                return await declineRemoteLane(
                    actuationID, worktreeID: worktree.id, method: RPCMethod.worktreeRevive, refusal)
            }
            let lanes = RemoteLaneLifecycle(db: db, subscriptions: subscriptions, manager: manager)
            let step: RemoteLaneLifecycle.ReviveStep
            switch try await lanes.reviveDecision(for: worktree) {
            case .refused(let message):
                return await declineRemoteLane(
                    actuationID, worktreeID: worktree.id, method: RPCMethod.worktreeRevive, RPCResponse(error: message))
            case .proceed(let decided):
                step = decided
            }
            failure = try await lanes.performRevive(step, worktree: worktree)
        } catch {
            await finishActuation(actuationID, .transportFailed, error: "\(error)")
            throw error
        }
        if let failure {
            await finishActuation(actuationID, .transportFailed, error: failure)
            return RPCResponse(error: failure)
        }
        await finishActuation(actuationID, .dispatched)
        let revived = try await db.worktrees.get(id: worktree.id) ?? worktree
        return try RPCResponse(result: revived)
    }

    /// Confirms a remote lane's request row as declined and hands the refusal
    /// back for the handler to return. Logged at `.notice`, the lowest level
    /// the unified log keeps on disk by default, so a refusal can be found in
    /// Console after its alert is dismissed without a debug subscription.
    private func declineRemoteLane(
        _ actuationID: String, worktreeID: UUID, method: String, _ refusal: RPCResponse
    ) async -> RPCResponse {
        logger.notice(
            "\(method, privacy: .public) refused for \(worktreeID, privacy: .public): \(refusal.error ?? "no reason given", privacy: .public)")
        await finishActuation(actuationID, response: refusal, refusedAs: .notEligible)
        return refusal
    }

    /// Re-run the worktree's `preSession` hook. Returns as soon as the hook's
    /// tab exists; the wait + teardown run detached inside the lifecycle.
    ///
    /// Rejections (`no hook`, `already running`, `still creating`) come back as
    /// RPC errors and surface as an app alert — the menu hides the item when no
    /// hook resolves, but the app's view can be a keystroke stale.
    func handleWorktreeRerunPreSession(
        _ paramsData: Data, actor: ActuationActor? = nil
    ) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeRerunPreSessionParams.self, from: paramsData)
        // The hook's terminal is minted inside the lifecycle, so — as with
        // `worktree.revive` — the row names the worktree and no terminal. Every
        // rejection below happens after the row and confirms it as refused: the
        // lifecycle owns those checks, and duplicating them here to get ahead of
        // the row would be two implementations of one rule.
        let actuationID = try await beginActuation(
            .worktreeRerunPreSession, actor: actor,
            target: ActuationTarget(worktree: params.worktreeID.uuidString))
        do {
            try await lifecycle.rerunPreSessionHook(worktreeID: params.worktreeID, cols: params.cols, rows: params.rows)
            await finishActuation(actuationID, .dispatched)
            return .ok()
        } catch let error as RerunPreSessionError {
            await finishActuation(
                actuationID, .refused(Self.refusedReason(error)), error: error.description)
            return RPCResponse(error: error.description)
        } catch {
            await finishActuation(actuationID, .transportFailed, error: "\(error)")
            throw error
        }
    }

    /// Why a pre-session re-run was declined, in the record's closed vocabulary
    /// — so "which acts did my controls stop?" is a query over the envelope
    /// rather than a match on a message that may be reworded.
    private static func refusedReason(_ error: RerunPreSessionError) -> RefusedReason {
        switch error {
        case .worktreeNotFound: return .notFound
        case .noHookConfigured: return .notEligible
        // Both mean the same thing to a reader: this worktree's hook is already
        // running, under a manual re-run or under the create/revive phase 3.
        case .alreadyRunning, .worktreeBusy: return .inFlight
        }
    }

    func handleWorktreeForget(
        _ paramsData: Data, actor: ActuationActor? = nil
    ) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeForgetParams.self, from: paramsData)

        // Capture the path before the row is deleted so the result can report
        // the directory we deliberately left on disk.
        let existing = try await db.worktrees.get(id: params.worktreeID)
        let path = existing?.localPath

        // Forget keeps refusing a remote lane, and that is a scope decision
        // rather than an unimplemented gap. Forget means "stop tracking this
        // checkout but leave its files alone", and a remote lane has no
        // checkout on this machine to leave alone; retiring a lane is
        // `worktree.archive`'s job, which now has a remote path of its own
        // (`docs/specs/2026-08-16-remote-lane-archive-design.md` §"Where the
        // branches live"). Forget is also the wrong shape for the job: it
        // hard-deletes the row, and adoption re-creates a row for any session
        // it sees without one, so a forgotten lane would simply return on the
        // next poll.
        //
        // Mechanically the gate is still necessary: `forgetWorktree` resolves
        // its row through `getLocal` and throws `worktreeNotFound` for a
        // remote one, so without it this handler would write a
        // `.worktreeForget` request and a `.transportFailed` outcome for an
        // act it structurally cannot perform — and the record may only claim
        // acts that were attempted. A *missing* row stays `forgetWorktree`'s
        // throw, unchanged.
        if let existing, !existing.location.isLocal {
            logger.debug("worktree.forget refused (remote lane): \(params.worktreeID, privacy: .public)")
            return RPCResponse(
                error: "Cannot forget \(existing.name): it is a remote lane, with no checkout on this "
                    + "machine to leave alone. Archive it instead — that is what retires a lane.")
        }

        // Forget kills the same windows archive does, so it records the same
        // shape: one worktree-named row per call, ahead of the first kill.
        let actuationID = try await beginActuation(
            .worktreeForget, actor: actor,
            target: ActuationTarget(worktree: params.worktreeID.uuidString))
        do {
            try await lifecycle.forgetWorktree(worktreeID: params.worktreeID)
        } catch {
            await finishActuation(actuationID, .transportFailed, error: "\(error)")
            throw error
        }
        await finishActuation(actuationID, .dispatched)

        // Reuse the archive delta — from the client's perspective the row has
        // left the active list, which is exactly what `.worktreeArchived`
        // signals. (forget hard-deletes, so it never appears in the archived
        // list either.)
        subscriptions.broadcast(delta: .worktreeArchived(WorktreeIDDelta(
            worktreeID: params.worktreeID
        )))

        return try RPCResponse(result: WorktreeForgetResult(
            worktreeID: params.worktreeID,
            path: path ?? ""
        ))
    }

    func handleWorktreeRevive(
        _ paramsData: Data, actor: ActuationActor? = nil
    ) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeReviveParams.self, from: paramsData)

        // A remote lane takes the provider path instead: there is nothing to
        // spawn on this machine, and `beginReviveWorktree` resolves through
        // `getLocal` and would throw for it. Pre-row validation, like
        // archive's branch above; a *missing* row still falls through to the
        // lifecycle's own throw.
        //
        // A repo-less scratch space likewise: revive's git-worktree recreation
        // has nothing to recreate for it (the folder never left disk), so it
        // routes to the `scratch.revive` body, which re-checks the folder is
        // still there and flips the row back. Mirror of archive's branch above.
        if let existing = try await db.worktrees.get(id: params.worktreeID) {
            if !existing.location.isLocal {
                return try await reviveRemoteLane(existing, actor: actor)
            }
            if existing.isScratch {
                // No actuation row, and that asymmetry with the repo branch is
                // the correct one rather than a gap. `ActuationSurface`'s
                // boundary rule puts DB-only mutations OUT ("nothing there
                // reaches a process, so nothing there is an actuation"), and
                // this branch is exactly that: a status flip, a re-read and a
                // delta. The repo branch records because it really does spawn
                // the worktree's primary terminals, which is why
                // `.worktreeRevive` carries `kind: .spawn`, a kind this branch
                // would be lying about, and one a fleet reader querying
                // "spawned but no session appeared" would flag forever.
                //
                // Consequence to know: `cols`, `rows` and `preferredSessionID`
                // are accepted and unused here, because there is no terminal to
                // size and no session to resume. Archive deleted every terminal
                // row and this spawns none.
                switch try await reviveScratchSpace(
                    worktreeID: params.worktreeID, method: RPCMethod.worktreeRevive
                ) {
                case .revived(let revived):
                    // The row, not `.ok()`: `worktree.revive`'s clients decode
                    // a `Worktree` from the result. The delta is broadcast
                    // inside the helper, so this returns without repeating it.
                    return try RPCResponse(result: revived)
                case .refused(let message):
                    return RPCResponse(error: message)
                }
            }
        }

        // The row names the worktree, not a terminal: revive spawns its
        // primary terminals inside the lifecycle's own (possibly detached,
        // pre-session-gated) phase, so no terminal ID exists to name yet.
        let preferred = params.preferredSession ?? params.preferredSessionID.map {
            AgentSessionIdentity(agentKind: .claude, sessionID: $0)
        }
        let archivedTabs = try await lifecycle.archivedRestorePlan(worktreeID: params.worktreeID, preferred: preferred)
        // The spawn gate, asked before the actuation row and start admission,
        // as `worktree.create` asks it: a daemon that cannot start a pty
        // holder can open none of the revived worktree's tabs, so the person
        // is told that, not a hold reason for a start that could never run.
        // The lifecycle asks again for its other callers. Asked only when the
        // lifecycle would ask it: a retry that opens no tab needs no holder,
        // and refusing it here would strand a revive the lifecycle finishes.
        if try await lifecycle.reviveAsksSpawnGate(
               worktreeID: params.worktreeID, preferred: preferred),
           case .failure(let refusal) = TerminalSpawnTransport.decide(registry: holderRegistry) {
            return RPCResponse(error: refusal.message)
        }
        let actuationID = try await beginActuation(
            .worktreeRevive, actor: actor,
            target: ActuationTarget(worktree: params.worktreeID.uuidString))
        // The resume gate (`TmuxResumeGate`), asked as the revive asks it and
        // ahead of start admission, which would otherwise hold or record a
        // start the gate then refuses: a session the revive relaunches may
        // still be running in a tmux server. A refusal here comes before
        // anything is written, so it is a declined act.
        if let refusal = try await actuating(actuationID, {
            try await lifecycle.reviveResumeRefusal(
                worktreeID: params.worktreeID, preferred: preferred)
        }) {
            await finishActuation(actuationID, .refused(.notEligible), error: refusal.message)
            return refusal.coded.response
        }
        // Admit each distinct provider before the lifecycle mutates git.
        // An empty archive starts the configured primary, as a fresh create does.
        var reviveAgents: [StartAdmissionAgent] = []
        for tab in archivedTabs {
            let agent: StartAdmissionAgent = tab.identity.agentKind == .claude ? .claude : .codex
            if !reviveAgents.contains(agent) { reviveAgents.append(agent) }
        }
        if reviveAgents.isEmpty {
            reviveAgents = [StartAdmissionAgent(
                (try? await db.config.get())?.primaryAgentPreference ?? .defaultValue)]
        }
        for agent in reviveAgents {
            if let held = await holdStartIfDenied(
                actuationID, actor: actor, agent: agent, worktreeID: params.worktreeID) {
                return held
            }
        }
        // Non-blocking: when a preSession hook gates the primary terminals,
        // this returns promptly with the row in `.creating` (which is what
        // the app gates its pre-session UI on — beginReviveWorktree flips it
        // before returning) and the detached phase-3 task finishes the revive
        // in the background. Blocking here for up to the hook timeout (600s)
        // would starve the RPC connection.
        let completion: WorktreeReviveCompletion
        do {
            completion = try await lifecycle.beginReviveWorktree(
                worktreeID: params.worktreeID,
                cols: params.cols,
                rows: params.rows,
                preferredSessionID: params.preferredSessionID,
                preferredSession: params.preferredSession
            )
        } catch let declined as ReviveRefusedBeforeWriting {
            // The lifecycle's own gate, asked again after the gate above let
            // the revive through: the server came back between the two. It is
            // asked before the revive writes anything, so the act is declined.
            await finishActuation(
                actuationID, .refused(.notEligible), error: declined.refusal.message)
            return declined.refusal.coded.response
        } catch let refusal as TmuxResumeRefusal {
            // `spawnTerminal`'s, which asks for each tab it opens, after the
            // revive may have re-added the checkout, revived the row and
            // opened other tabs. So the act is recorded as failed rather than
            // declined, which would claim nothing was written. The person is
            // told the same thing either way: `terminalOnTmux` and the
            // command that ends the server.
            await finishActuation(actuationID, .transportFailed, error: refusal.message)
            return refusal.coded.response
        } catch {
            await finishActuation(actuationID, .transportFailed, error: "\(error)")
            throw error
        }
        await finishActuation(actuationID, .dispatched)
        let worktree = completion.worktree

        subscriptions.broadcast(delta: .worktreeRevived(WorktreeDelta(
            worktreeID: worktree.id, repoID: worktree.repoID,
            name: worktree.name, path: worktree.localPath
        )))

        return try RPCResponse(result: worktree)
    }

    func handleWorktreeReviveConversationFresh(
        _ paramsData: Data, actor: ActuationActor? = nil
    ) async throws -> RPCResponse {
        let params = try decoder.decode(
            WorktreeReviveConversationFreshParams.self,
            from: paramsData
        )
        guard let source = try await db.worktrees.get(id: params.archivedWorktreeID) else {
            throw WorktreeLifecycleError.worktreeNotFound(params.archivedWorktreeID)
        }
        guard source.status == .archived else {
            throw WorktreeLifecycleError.worktreeNotArchived(params.archivedWorktreeID)
        }
        guard let repoID = source.repoID else {
            throw WorktreeLifecycleError.invalidOperation(
                "Cannot revive a conversation on a fresh branch without a repository."
            )
        }

        // The spawn gate, asked before the actuation row and start admission,
        // as in `handleWorktreeRevive`.
        if case .failure(let refusal) = TerminalSpawnTransport.decide(registry: holderRegistry) {
            return RPCResponse(error: refusal.message)
        }

        // As in `handleWorktreeRevive`: the new worktree and its terminals are
        // minted inside the lifecycle, so the row names the source worktree
        // whose conversation is being brought back.
        let actuationID = try await beginActuation(
            .worktreeReviveConversationFresh, actor: actor,
            target: ActuationTarget(worktree: params.archivedWorktreeID.uuidString))

        // The resume gate (`TmuxResumeGate`), asked as the lifecycle asks it
        // and ahead of start admission: a Codex thread is resumed itself, and
        // may still be running in a tmux server, the archived worktree's own
        // included. A Claude conversation is forked and asks nothing. A
        // refusal here comes before anything is written, so it is a declined
        // act.
        if params.resolvedIdentity.agentKind == .codex,
           let refusal = try await actuating(actuationID, {
               try await self.lifecycle.tmuxResumeRefusal(
                   resuming: [params.resolvedIdentity.sessionID],
                   worktreeServer: source.tmuxServer)
           }) {
            await finishActuation(actuationID, .refused(.notEligible), error: refusal.message)
            return refusal.coded.response
        }

        // Admission follows the selected provider, including the legacy Claude fallback.
        if let held = await holdStartIfDenied(
            actuationID, actor: actor, agent: params.resolvedIdentity.agentKind == .claude ? .claude : .codex, worktreeID: params.archivedWorktreeID) {
            return held
        }

        let lifecycle = self.lifecycle
        let outcome: (
            completion: WorktreeCreateCompletion,
            result: WorktreeReviveConversationFreshResult
        )
        do {
            outcome = try await withCheckedThrowingContinuation { continuation in
                Task {
                    await repoSerializer.submit(repoID: repoID) {
                        do {
                            let outcome = try await lifecycle
                                .reviveConversationOnFreshBranch(
                                    archivedWorktreeID: params.archivedWorktreeID,
                                    sessionID: params.sessionID,
                                    identity: params.resolvedIdentity,
                                    cols: params.cols,
                                    rows: params.rows
                                )
                            continuation.resume(returning: outcome)
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } catch let refusal as TmuxResumeRefusal {
            // As in `handleWorktreeRevive`: the gate above let it through, so
            // this one the lifecycle raised later, perhaps once the new
            // worktree existed, and it is recorded as failed, not declined.
            await finishActuation(actuationID, .transportFailed, error: refusal.message)
            return refusal.coded.response
        } catch {
            await finishActuation(actuationID, .transportFailed, error: "\(error)")
            throw error
        }
        await finishActuation(actuationID, .dispatched)

        let created = outcome.result.worktree
        switch outcome.completion {
        case .ready:
            subscriptions.broadcast(delta: .worktreeCreated(WorktreeDelta(
                worktreeID: created.id,
                repoID: created.repoID,
                name: created.name,
                path: created.localPath
            )))
        case .preSessionPending:
            // The lifecycle already broadcast `.worktreeCreated` alongside
            // the pre-session terminal. Match ordinary create and do not
            // duplicate the row.
            break
        }
        return try RPCResponse(result: outcome.result)
    }

    func handleWorktreeAdopt(_ paramsData: Data) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeAdoptParams.self, from: paramsData)
        let outcome = try await lifecycle.adoptWorktree(
            repoID: params.repoID,
            path: params.path,
            displayName: params.displayName
        )
        let worktree = outcome.worktree

        // Pick the broadcast that matches what actually changed. Idempotent
        // calls (already-active) emit nothing — clients already know about
        // this row, and a spurious `.worktreeCreated` could cause duplicate
        // sidebar entries depending on client-side dedup.
        switch outcome {
        case .inserted:
            subscriptions.broadcast(delta: .worktreeCreated(WorktreeDelta(
                worktreeID: worktree.id, repoID: worktree.repoID,
                name: worktree.name, path: worktree.localPath
            )))
        case .revived:
            subscriptions.broadcast(delta: .worktreeRevived(WorktreeDelta(
                worktreeID: worktree.id, repoID: worktree.repoID,
                name: worktree.name, path: worktree.localPath
            )))
        case .unchanged:
            break
        }

        return try RPCResponse(result: worktree)
    }

    func handleWorktreeRename(_ paramsData: Data) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeRenameParams.self, from: paramsData)
        try await db.worktrees.rename(id: params.worktreeID, displayName: params.displayName)

        subscriptions.broadcast(delta: .worktreeRenamed(WorktreeRenameDelta(
            worktreeID: params.worktreeID, displayName: params.displayName
        )))

        return .ok()
    }

    func handleWorktreeReorder(_ paramsData: Data) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeReorderParams.self, from: paramsData)
        try await db.worktrees.reorder(repoID: params.repoID, worktreeIDs: params.worktreeIDs)

        subscriptions.broadcast(delta: .worktreeReordered(RepoIDDelta(
            repoID: params.repoID
        )))

        return .ok()
    }

    func handleWorktreeMove(_ paramsData: Data) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeMoveParams.self, from: paramsData)
        try await db.worktrees.move(
            worktreeID: params.worktreeID,
            newParentID: params.newParentID,
            newSortOrder: params.newSortOrder
        )

        // A worktree with active children isn't auto-archivable; disarm the new parent.
        if let newParentID = params.newParentID {
            do {
                try await db.worktrees.setAutoArchiveOnMerge(id: newParentID, value: false)
            } catch {
                logger.warning("failed to disarm auto-archive for \(newParentID, privacy: .public): \(error, privacy: .public)")
            }
        }

        subscriptions.broadcast(delta: .worktreeMoved(WorktreeMovedDelta(
            worktreeID: params.worktreeID,
            newParentID: params.newParentID,
            newSortOrder: params.newSortOrder
        )))

        return .ok()
    }

    /// Apply a sidebar drop: move every carried row to one destination group
    /// in one transaction, all or nothing (`WorktreeStore.moveMany`). A refused
    /// move throws its `WorktreeMoveError`, which `handle` turns into the RPC
    /// error, and broadcasts nothing.
    ///
    /// `moveMany` returns only after its transaction commits, so the delta and
    /// the reply both describe a durable move, and a `worktree.list` begun
    /// after the reply reads it. The delta carries the destination group's
    /// unarchived rows and the request's `moveID`; it and the reply travel on
    /// different sockets, so the app may see either first.
    ///
    /// A row nested under a new parent disarms that parent's auto-archive, as
    /// `worktree.move` does. A reorder among a parent's own children gives it
    /// no new child, so a parent the user re-armed stays armed.
    func handleWorktreeMoveMany(_ paramsData: Data) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeMoveManyParams.self, from: paramsData)
        let outcome = try await db.worktrees.moveMany(
            worktreeIDs: params.worktreeIDs,
            newParentID: params.newParentID,
            before: params.beforeWorktreeID
        )

        // A worktree with active children isn't auto-archivable; disarm the
        // new parent, when a carried row actually joined it.
        if let newParentID = params.newParentID, outcome.reparented {
            do {
                try await db.worktrees.setAutoArchiveOnMerge(id: newParentID, value: false)
            } catch {
                logger.warning("failed to disarm auto-archive for \(newParentID, privacy: .public): \(error, privacy: .public)")
            }
        }

        subscriptions.broadcast(delta: .worktreeSiblingsReordered(WorktreeSiblingsReorderedDelta(
            moveID: params.moveID,
            entries: outcome.entries
        )))

        return .ok()
    }

    func handleWorktreeSetAutoArchive(_ paramsData: Data) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeSetAutoArchiveParams.self, from: paramsData)
        try await db.worktrees.setAutoArchiveOnMerge(id: params.worktreeID, value: params.enabled)
        return .ok()
    }

    /// Set or clear a worktree's park-on-merge override. An override that is
    /// true is automatic parking, which holds the composer-draft feature on,
    /// so the write re-syncs the plugin when it changes the features on, and
    /// tells the app when it changes what Settings shows for the feature.
    func handleWorktreeSetAutoHibernate(_ paramsData: Data) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeSetAutoHibernateParams.self, from: paramsData)
        let composerDraftChanged = try await writeAffectingAutomaticParking {
            try await db.worktrees.setAutoHibernateOnMerge(
                id: params.worktreeID, value: params.enabled)
        }
        if composerDraftChanged {
            // The config-change channel, so the app reloads its capabilities.
            subscriptions.broadcast(delta: .modelProfilesChanged)
        }
        return .ok()
    }

    func handleWorktreeSetPin(_ paramsData: Data) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeSetPinParams.self, from: paramsData)
        // Stamped daemon-side so pin order is consistent across clients.
        try await db.worktrees.setPinned(id: params.worktreeID,
                                         pinnedAt: params.pinned ? Date() : nil)
        return .ok()
    }

    func handleWorktreeReorderPins(_ paramsData: Data) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeReorderPinsParams.self, from: paramsData)
        try await db.worktrees.reorderPins(worktreeIDs: params.worktreeIDs)
        return .ok()
    }

    /// Wire a queued-prompt coordinator to this router: route
    /// `worktree.setPendingPrompt` and the readiness hook to it, and give it
    /// the send seam its delivery needs.
    ///
    /// Both halves in one call, because either alone is a silent hole. Without
    /// the property the parking RPC refuses; without the seam every parked
    /// prompt reports "this daemon has no send path wired".
    ///
    /// The seam reaches the send core with the `<tbd-dispatch/>` envelope
    /// suppressed — a queued prompt is the operator's own words and must arrive
    /// byte-identical to what the argv path would have delivered.
    func attachPendingPromptCoordinator(_ coordinator: PendingPromptCoordinator) async {
        pendingPromptCoordinator = coordinator
        await coordinator.setDeliver { [self] terminalID, text, submit in
            await sendQueuedPromptVerbatim(
                terminalID: terminalID, text: text, submit: submit)
        }
    }

    /// Park the prompt the operator composed while the worktree was still
    /// being created (design 2026-08-10). A second, independent RPC sent after
    /// `worktree.create` is already in flight — it never participates in
    /// creation and never blocks it.
    ///
    /// The refusal is a **successful** response carrying `.refused`, not an RPC
    /// error: "the flag is off" is an answer about which delivery path the
    /// prompt took, and the caller branches on the result rather than on a
    /// thrown string. A daemon with no coordinator (mock mode) refuses for the
    /// same reason it refuses with the flag off — there is nothing that could
    /// deliver.
    func handleWorktreeSetPendingPrompt(_ paramsData: Data) async throws -> RPCResponse {
        let params = try decoder.decode(WorktreeSetPendingPromptParams.self, from: paramsData)
        guard let coordinator = pendingPromptCoordinator else {
            return try RPCResponse(result: WorktreeSetPendingPromptResult.refused(
                reason: "this daemon has no queued-prompt coordinator wired"))
        }
        let result = await coordinator.park(
            worktreeID: params.worktreeID, text: params.text, submit: params.submit)
        return try RPCResponse(result: result)
    }
}
