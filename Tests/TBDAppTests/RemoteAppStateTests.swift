import Foundation
import Testing
@testable import TBDApp
import TBDShared
import TestSupport

/// Task 8 (remote agent backends — app state plumbing). Covers:
/// - `.remoteSessionsChanged` triggers the refresh path.
/// - `.remoteSessionAttention` posts a banner for both `kind` values, with
///   the title/id fallback and the reason in the body.
/// - `refreshRemote()` treats the daemon's "remote backends disabled"
///   refusal as "not available" (arrays cleared, no error logged) while a
///   genuine error is classified differently.
///
/// `DaemonClient` is a concrete actor (no protocol), so RPC-touching
/// coverage goes through the injectable `remoteProvidersFetcher` /
/// `remoteSessionsFetcher` seams (same pattern as `daemonCapabilitiesFetcher`
/// in `ModelProfileAppStateTests.swift`) rather than a live daemon.
/// Records calls made through an injected `AppState` seam. A reference type
/// because the seams are escaping closures — a captured local `var` can't be
/// mutated from one.
@MainActor
private final class Recorder {
    private var calls: [String] = []
    func record(_ call: String) { calls.append(call) }
    func snapshot() -> [String] { calls }
}

private enum TestPinError: Error { case boom }

private struct FetchGateTimeout: Error, CustomStringConvertible {
    let started: Int
    let expected: Int
    var description: String { "only \(started) of \(expected) fetches started" }
}

/// Holds every call to an injected fetcher until the test releases it, so a
/// test decides which of several overlapping calls is answered first. Calls
/// are numbered from 0 in the order they arrive.
@MainActor
private final class FetchGate<Value: Sendable> {
    private var calls: [CheckedContinuation<Value, any Error>] = []

    func fetch() async throws -> Value {
        try await withCheckedThrowingContinuation { calls.append($0) }
    }

    /// Throws rather than returning short, so no test goes on to release a
    /// call that never arrived.
    func waitForCalls(_ count: Int) async throws {
        let outcome = await pollUntilTrue(timeout: TestDeadlines.saturatedPass) { @MainActor in
            calls.count >= count
        }
        switch outcome {
        case .satisfied: return
        case .cancelled: throw CancellationError()
        case .timedOut: throw FetchGateTimeout(started: calls.count, expected: count)
        }
    }

    func release(_ index: Int, _ result: Result<Value, any Error>) {
        calls[index].resume(with: result)
    }
}

/// What a `deleteRemoteSession` run did, recorded through the injected seams.
/// A reference type for the same reason `Recorder` is one: the seams are
/// escaping closures, and a captured local `var` cannot be mutated from one.
@MainActor
private final class DeleteProbe {
    var confirmAnswer = false
    var confirmed = false
    var confirmMessage: String?
    var deleteCalls: [(provider: String, sessionID: String, retain: Bool)] = []
    var deletedFlag = true
}

@MainActor
@Suite("Remote backends — app state")
struct RemoteAppStateTests {

    private func withState(_ body: (AppState) -> Void) {
        let suite = TestDefaultsSuite("TBDAppTests.Remote")
        let defaults = suite.defaults
        defer { suite.tearDown() }
        body(AppState(userDefaults: defaults))
    }

    // MARK: - refreshRemote()

    @Test func refreshRemote_populatesBothArraysOnSuccess() async {
        await withStateAsync { state in
            let provider = RemoteProviderStatus(
                config: RemoteProviderConfig(name: "acme", exec: "/bin/acme"),
                describe: nil, health: .ok, errorMessage: nil, remediationLabel: nil, remediationCommand: nil)
            let session = RemoteSessionInfo(
                provider: "acme",
                payload: RemoteSessionPayload(id: "s1", state: .running),
                gone: false, dismissed: false, lastSeen: Date())
            state.remoteProvidersFetcher = { RemoteProvidersResult(providers: [provider]) }
            state.remoteSessionsFetcher = { _ in RemoteSessionsResult(sessions: [session]) }

            await state.refreshRemote()

            #expect(state.remoteProviders.count == 1)
            #expect(state.remoteSessions.count == 1)
        }
    }

    /// A skipped assignment leaves the array's storage where it was; an
    /// assignment installs the incoming array's, which is allocated while the
    /// old one is still alive and so cannot share its address.
    @Test func refreshRemote_identicalMirrorIsNotAssigned_changedMirrorIs() async {
        await withStateAsync { state in
            func session(_ s: RemoteProcessState) -> RemoteSessionInfo {
                RemoteSessionInfo(
                    provider: "acme", payload: RemoteSessionPayload(id: "a", state: s),
                    gone: false, dismissed: false, lastSeen: Date(timeIntervalSince1970: 1_000))
            }
            @MainActor func storage() -> UnsafeRawPointer? {
                state.remoteSessions.withUnsafeBytes { $0.baseAddress }
            }
            state.remoteProvidersFetcher = { RemoteProvidersResult(providers: []) }
            state.retainedTranscriptsFetcher = { [] }
            state.remoteSessionsFetcher = { _ in RemoteSessionsResult(sessions: [session(.running)]) }
            await state.refreshRemote()
            let first = storage()

            await state.refreshRemote()
            #expect(storage() == first)

            state.remoteSessionsFetcher = { _ in RemoteSessionsResult(sessions: [session(.exited)]) }
            await state.refreshRemote()
            #expect(storage() != first)
            #expect(state.remoteSessions.first?.payload.state == .exited)
        }
    }

    // MARK: - Overlapping refreshes

    private static let backendsOff = DaemonClientError.rpcError(
        AppState.remoteBackendsDisabledMessage, code: nil)

    private func mirror(_ ids: String...) -> RemoteSessionsResult {
        RemoteSessionsResult(sessions: ids.map {
            RemoteSessionInfo(
                provider: "acme", payload: RemoteSessionPayload(id: $0, state: .running),
                gone: false, dismissed: false, lastSeen: Date(timeIntervalSince1970: 1_000))
        })
    }

    /// Starts two refreshes whose session fetches both wait in the returned
    /// gate: call 0 is the older refresh's, call 1 the newer one's.
    private func startTwoRefreshes(
        _ state: AppState
    ) async throws -> (gate: FetchGate<RemoteSessionsResult>, older: Task<Void, Never>, newer: Task<Void, Never>) {
        let gate = FetchGate<RemoteSessionsResult>()
        state.remoteProvidersFetcher = { RemoteProvidersResult(providers: []) }
        state.retainedTranscriptsFetcher = { [] }
        state.remoteSessionsFetcher = { _ in try await gate.fetch() }
        let older = Task { await state.refreshRemote() }
        try await gate.waitForCalls(1)
        let newer = Task { await state.refreshRemote() }
        try await gate.waitForCalls(2)
        return (gate, older, newer)
    }

    /// A banner click for `sessionID`, held because the mirror has not loaded.
    private func holdClick(_ state: AppState, sessionID: String) {
        state.reposLoaded = true
        state.worktreesLoaded = true
        state.isInitialStateLoaded = true
        state.navigateToRemoteSession(provider: "acme", sessionID: sessionID)
        #expect(state.pendingRemoteSessionLink != nil)
    }

    @Test func refreshRemote_olderAnswerAfterNewer_isDropped_andTheNewerAnswersAHeldClick() async throws {
        try await withStateAsync { state in
            holdClick(state, sessionID: "new")
            let (gate, older, newer) = try await startTwoRefreshes(state)

            gate.release(1, .success(mirror("new")))
            await newer.value
            let selected = RemoteSessionSelection(provider: "acme", sessionID: "new")
            #expect(state.pendingRemoteSessionLink == nil)
            #expect(state.selectedRemoteSession == selected)

            gate.release(0, .success(mirror("old")))
            await older.value
            #expect(state.remoteSessions.map(\.payload.id) == ["new"])
            // Publishing the older mirror would have pruned this selection.
            #expect(state.selectedRemoteSession == selected)
        }
    }

    /// Answers arriving in the order they were asked for both publish.
    @Test func refreshRemote_olderAnswerBeforeNewer_bothPublish() async throws {
        try await withStateAsync { state in
            let (gate, older, newer) = try await startTwoRefreshes(state)

            gate.release(0, .success(mirror("old")))
            await older.value
            #expect(state.remoteSessions.map(\.payload.id) == ["old"])

            gate.release(1, .success(mirror("new")))
            await newer.value
            #expect(state.remoteSessions.map(\.payload.id) == ["new"])
        }
    }

    /// A failed refresh answered nothing, so it must not discard the older
    /// refresh's good answer: the mirror would stay unloaded and the click
    /// held.
    @Test func refreshRemote_olderAnswerAfterNewerFailure_publishesAndAnswersAHeldClick() async throws {
        try await withStateAsync { state in
            holdClick(state, sessionID: "old")
            let (gate, older, newer) = try await startTwoRefreshes(state)

            gate.release(1, .failure(DaemonClientError.connectionFailed("boom")))
            await newer.value
            #expect(!state.remoteMirrorLoaded)
            #expect(state.pendingRemoteSessionLink != nil)

            gate.release(0, .success(mirror("old")))
            await older.value
            #expect(state.remoteSessions.map(\.payload.id) == ["old"])
            #expect(state.remoteMirrorLoaded)
            #expect(state.remoteProvidersLoaded)
            #expect(state.pendingRemoteSessionLink == nil)
            #expect(state.selectedRemoteSession == RemoteSessionSelection(provider: "acme", sessionID: "old"))
        }
    }

    @Test func refreshRemote_olderAnswerAfterUnavailable_doesNotResurrectTheMirror() async throws {
        try await withStateAsync { state in
            let (gate, older, newer) = try await startTwoRefreshes(state)

            gate.release(1, .failure(Self.backendsOff))
            await newer.value
            #expect(state.remoteMirrorLoaded)

            gate.release(0, .success(mirror("old")))
            await older.value
            #expect(state.remoteSessions.isEmpty)
            #expect(!state.remoteProvidersLoaded)
        }
    }

    @Test func refreshRemote_olderUnavailableAfterNewerAnswer_doesNotClearTheMirror() async throws {
        try await withStateAsync { state in
            let (gate, older, newer) = try await startTwoRefreshes(state)

            gate.release(1, .success(mirror("new")))
            await newer.value

            gate.release(0, .failure(Self.backendsOff))
            await older.value
            #expect(state.remoteSessions.map(\.payload.id) == ["new"])
            #expect(state.remoteProvidersLoaded)
        }
    }

    /// The receipts are fetched after the mirror publishes, so a refusal can
    /// clear them while that fetch is still out.
    @Test func refreshRemote_receiptsArrivingAfterUnavailable_areDropped() async throws {
        try await withStateAsync { state in
            let receipts = FetchGate<[RetainedTranscript]>()
            state.remoteProvidersFetcher = { RemoteProvidersResult(providers: []) }
            state.remoteSessionsFetcher = { _ in mirror("a") }
            state.retainedTranscriptsFetcher = { try await receipts.fetch() }
            let older = Task { await state.refreshRemote() }
            try await receipts.waitForCalls(1)

            state.remoteSessionsFetcher = { _ in throw Self.backendsOff }
            await state.refreshRemote()

            receipts.release(0, .success([RetainedTranscript(provider: "acme", key: "k", bytes: 1)]))
            await older.value
            #expect(state.retainedTranscripts.isEmpty)
        }
    }

    /// Two refreshes that both published and whose receipt fetches both wait:
    /// call 0 is the older refresh's, call 1 the newer one's.
    private func startTwoReceiptFetches(
        _ state: AppState
    ) async throws -> (gate: FetchGate<[RetainedTranscript]>, older: Task<Void, Never>, newer: Task<Void, Never>) {
        let gate = FetchGate<[RetainedTranscript]>()
        state.remoteProvidersFetcher = { RemoteProvidersResult(providers: []) }
        state.remoteSessionsFetcher = { _ in mirror("a") }
        state.retainedTranscriptsFetcher = { try await gate.fetch() }
        let older = Task { await state.refreshRemote() }
        try await gate.waitForCalls(1)
        let newer = Task { await state.refreshRemote() }
        try await gate.waitForCalls(2)
        return (gate, older, newer)
    }

    private func receipt(_ key: String) -> [RetainedTranscript] {
        [RetainedTranscript(provider: "acme", key: key, bytes: 1)]
    }

    /// The newer refresh published but its receipts failed, so the older
    /// refresh's receipts are the best answer there is.
    @Test func refreshRemote_olderReceiptsAfterNewerReceiptsFailed_areApplied() async throws {
        try await withStateAsync { state in
            let (gate, older, newer) = try await startTwoReceiptFetches(state)
            gate.release(1, .failure(DaemonClientError.connectionFailed("boom")))
            await newer.value
            gate.release(0, .success(receipt("old")))
            await older.value
            #expect(state.retainedTranscripts.map(\.key) == ["old"])
        }
    }

    @Test func refreshRemote_olderReceiptsAfterNewer_areDropped() async throws {
        try await withStateAsync { state in
            let (gate, older, newer) = try await startTwoReceiptFetches(state)
            gate.release(1, .success(receipt("new")))
            await newer.value
            gate.release(0, .success(receipt("old")))
            await older.value
            #expect(state.retainedTranscripts.map(\.key) == ["new"])
        }
    }

    // MARK: - hideRetiredRemoteSessions

    @Test func hideRetiredFlag_unsetFollowsTheDefault_explicitChoiceWins() {
        withState { state in
            let defaults = state.userDefaults
            let key = AppState.hideRetiredRemoteSessionsKey
            #expect(!AppState.hideRetiredRemoteSessionsDefault)
            #expect(defaults.object(forKey: key) == nil)
            #expect(state.hideRetiredRemoteSessions == AppState.hideRetiredRemoteSessionsDefault)
            defaults.set(false, forKey: key)
            #expect(defaults.object(forKey: key) as? Bool == false)
            #expect(!state.hideRetiredRemoteSessions)
            defaults.set(true, forKey: key)
            #expect(state.hideRetiredRemoteSessions)
        }
    }

    /// Read at each refresh, so no relaunch is needed.
    @Test func refreshRemote_asksForEveryRowUnlessTheFlagIsOn() async {
        await withStateAsync { state in
            let asked = Recorder()
            state.remoteProvidersFetcher = { RemoteProvidersResult(providers: []) }
            state.retainedTranscriptsFetcher = { [] }
            state.remoteSessionsFetcher = { excludeRetired in
                asked.record("\(excludeRetired)")
                return mirror("a")
            }
            await state.refreshRemote()
            state.userDefaults.set(false, forKey: AppState.hideRetiredRemoteSessionsKey)
            await state.refreshRemote()
            state.userDefaults.set(true, forKey: AppState.hideRetiredRemoteSessionsKey)
            await state.refreshRemote()
            #expect(asked.snapshot() == ["false", "false", "true"])
        }
    }

    /// What decides is what the refresh asked for: here the flag is turned
    /// off while the filtered answer is on its way.
    @Test func refreshRemote_filteredAnswerKeepsRenames_unfilteredPrunesThem() async throws {
        try await withStateAsync { state in
            state.renameRemoteSession(provider: "acme", sessionID: "omitted", displayName: "mine")
            let key = AppState.remoteSessionKey(provider: "acme", sessionID: "omitted")
            state.userDefaults.set(true, forKey: AppState.hideRetiredRemoteSessionsKey)
            let gate = FetchGate<RemoteSessionsResult>()
            state.remoteProvidersFetcher = { RemoteProvidersResult(providers: []) }
            state.retainedTranscriptsFetcher = { [] }
            state.remoteSessionsFetcher = { _ in try await gate.fetch() }

            let filtered = Task { await state.refreshRemote() }
            try await gate.waitForCalls(1)
            state.userDefaults.set(false, forKey: AppState.hideRetiredRemoteSessionsKey)
            gate.release(0, .success(mirror("a")))
            await filtered.value
            #expect(state.remoteSessionDisplayNames[key] == "mine")

            let unfiltered = Task { await state.refreshRemote() }
            try await gate.waitForCalls(2)
            gate.release(1, .success(mirror("a")))
            await unfiltered.value
            #expect(state.remoteSessionDisplayNames[key] == nil)
        }
    }

    // MARK: - Reviving a lane whose session was left out

    /// A remote lane and a local worktree, both listed by every worktree
    /// load. The terminal fetch after a load fails, which ends the load there
    /// without a daemon.
    private func reviveFixture(_ state: AppState, flagOn: Bool) -> (lane: Worktree, local: Worktree) {
        let repoID = UUID()
        let lane = Worktree(
            repoID: repoID, name: "lane", displayName: "Lane", branch: "b",
            path: "", tmuxServer: "", location: .remote(provider: "acme", sessionID: "s1"))
        let local = Worktree(
            repoID: repoID, name: "local", displayName: "Local", branch: "b", path: "/tmp/w", tmuxServer: "s")
        if flagOn { state.userDefaults.set(true, forKey: AppState.hideRetiredRemoteSessionsKey) }
        state.worktreesFetcher = { _ in [lane, local] }
        state.terminalsListFetcher = { throw TestPinError.boom }
        state.remoteProvidersFetcher = { RemoteProvidersResult(providers: []) }
        state.retainedTranscriptsFetcher = { [] }
        state.remoteSessionsFetcher = { _ in mirror("s1") }
        return (lane, local)
    }

    private func revive(_ state: AppState, _ worktree: Worktree) {
        state.handleDelta(.worktreeRevived(WorktreeDelta(
            worktreeID: worktree.id, repoID: worktree.repoID, name: worktree.name, path: worktree.localPath)))
    }

    @Test func revivedRemoteLane_afterAFailedWorktreeLoad_reloadsTheMirrorOnceAtALaterLoad() async throws {
        try await withStateAsync { state in
            let (lane, local) = reviveFixture(state, flagOn: true)
            let load = FetchGate<[Worktree]>()
            let sessions = FetchGate<RemoteSessionsResult>()
            state.worktreesFetcher = { _ in try await load.fetch() }
            state.remoteSessionsFetcher = { _ in try await sessions.fetch() }
            revive(state, lane)
            try await load.waitForCalls(1)
            load.release(0, .failure(TestPinError.boom))

            // A load sent before the revive does not list the row yet.
            state.worktreesFetcher = { _ in [local] }
            await state.refreshWorktrees()
            #expect(state.pendingRevivedWorktreeIDs == [lane.id])
            #expect(state.remoteRefreshStartedGeneration == 0)

            state.worktreesFetcher = { _ in [lane, local] }
            await state.refreshWorktrees()
            #expect(state.pendingRevivedWorktreeIDs.isEmpty)
            try await sessions.waitForCalls(1)
            sessions.release(0, .success(mirror("s1")))

            await state.refreshWorktrees()
            // A second reload would be a task queued before this one.
            await Task { @MainActor in }.value
            #expect(state.remoteRefreshStartedGeneration == 1)
        }
    }

    @Test func revivedLocalWorktree_isDroppedWithoutReloadingTheMirror() async {
        await withStateAsync { state in
            let (_, local) = reviveFixture(state, flagOn: true)
            revive(state, local)
            #expect(state.pendingRevivedWorktreeIDs == [local.id])
            await state.refreshWorktrees()
            #expect(state.pendingRevivedWorktreeIDs.isEmpty)
            await Task { @MainActor in }.value
            #expect(state.remoteRefreshStartedGeneration == 0)
        }
    }

    /// With every row in the mirror, a revived lane's session is already there.
    @Test func revivedRemoteLane_withTheFlagOff_queuesNothing() async {
        await withStateAsync { state in
            let (lane, _) = reviveFixture(state, flagOn: false)
            revive(state, lane)
            #expect(state.pendingRevivedWorktreeIDs.isEmpty)
            await state.refreshWorktrees()
            await Task { @MainActor in }.value
            #expect(state.remoteRefreshStartedGeneration == 0)
        }
    }

    @Test func remoteSessionIdentitySets_coverEverySession() {
        let sessions = ["a", "b"].map {
            RemoteSessionInfo(
                provider: "acme", payload: RemoteSessionPayload(id: $0, state: .running),
                gone: false, dismissed: false, lastSeen: Date())
        }
        let identity = AppState.remoteSessionIdentitySets(sessions)
        #expect(identity.selections.count == 2)
        #expect(identity.keys == Set(["a", "b"].map { AppState.remoteSessionKey(provider: "acme", sessionID: $0) }))
    }

    @Test func refreshRemote_disabledRefusal_clearsArraysWithoutError() async {
        await withStateAsync { state in
            // Seed stale data as if a previous successful fetch happened
            // while the flag was on, then the flag got flipped off.
            let provider = RemoteProviderStatus(
                config: RemoteProviderConfig(name: "acme", exec: "/bin/acme"),
                describe: nil, health: .ok, errorMessage: nil, remediationLabel: nil, remediationCommand: nil)
            state.remoteProviders = [provider]
            state.remoteSessions = [
                RemoteSessionInfo(provider: "acme", payload: RemoteSessionPayload(id: "s1", state: .running),
                                   gone: false, dismissed: false, lastSeen: Date()),
            ]
            state.remoteProvidersFetcher = {
                throw DaemonClientError.rpcError(AppState.remoteBackendsDisabledMessage, code: nil)
            }
            state.remoteSessionsFetcher = { _ in
                throw DaemonClientError.rpcError(AppState.remoteBackendsDisabledMessage, code: nil)
            }

            await state.refreshRemote()

            #expect(state.remoteProviders.isEmpty)
            #expect(state.remoteSessions.isEmpty)
        }
    }

    @Test func refreshRemote_genuineError_leavesLastKnownArraysInPlace() async {
        await withStateAsync { state in
            let provider = RemoteProviderStatus(
                config: RemoteProviderConfig(name: "acme", exec: "/bin/acme"),
                describe: nil, health: .ok, errorMessage: nil, remediationLabel: nil, remediationCommand: nil)
            state.remoteProviders = [provider]
            state.remoteProvidersFetcher = {
                throw DaemonClientError.connectionFailed("boom")
            }
            state.remoteSessionsFetcher = { _ in RemoteSessionsResult(sessions: []) }

            await state.refreshRemote()

            // A genuine error must NOT be treated as "feature unavailable":
            // last-known state survives instead of being wiped.
            #expect(state.remoteProviders.count == 1)
        }
    }

    // MARK: - pruneRemoteSessionState (unread map / display names / dangling selection)

    /// `unreadByRemoteSession` and `remoteSessionDisplayNames` must be
    /// pruned to whatever the daemon just authoritatively returned — a
    /// dismissed-then-gone session is filtered out of the row list
    /// (`SidebarSessionPlacement.sessions`) but never deleted from either map on
    /// its own, so without this the maps (the latter persisted to
    /// `UserDefaults`) grow forever.
    @Test func refreshRemote_prunesUnreadAndDisplayNamesForSessionsNoLongerReported() async {
        await withStateAsync { state in
            let survivor = RemoteSessionSelection(provider: "acme", sessionID: "s1")
            let gone = RemoteSessionSelection(provider: "acme", sessionID: "s2")
            state.unreadByRemoteSession[survivor] = UnreadSummary(type: .attentionNeeded, mostRecentAt: Date())
            state.unreadByRemoteSession[gone] = UnreadSummary(type: .error, mostRecentAt: Date())
            state.renameRemoteSession(provider: "acme", sessionID: "s1", displayName: "keep me")
            state.renameRemoteSession(provider: "acme", sessionID: "s2", displayName: "dead override")

            state.remoteProvidersFetcher = { RemoteProvidersResult(providers: []) }
            state.remoteSessionsFetcher = { _ in
                RemoteSessionsResult(sessions: [
                    RemoteSessionInfo(provider: "acme", payload: RemoteSessionPayload(id: "s1", state: .running),
                                       gone: false, dismissed: false, lastSeen: Date()),
                ])
            }

            await state.refreshRemote()

            #expect(state.unreadByRemoteSession[survivor] != nil)
            #expect(state.unreadByRemoteSession[gone] == nil)
            #expect(state.remoteSessionDisplayName(provider: "acme", sessionID: "s1", providerTitle: nil) == "keep me")
            let deadKey = AppState.remoteSessionKey(provider: "acme", sessionID: "s2")
            #expect(state.remoteSessionDisplayNames[deadKey] == nil)
        }
    }

    /// The disabled ("feature unavailable") path clears `remoteProviders`/
    /// `remoteSessions` locally without the daemon having reported anything
    /// — pruning against an empty list there would delete every rename
    /// override and unread entry the instant the flag flickers off, even
    /// transiently.
    @Test func refreshRemote_disabledRefusal_doesNotPruneDisplayNamesOrUnread() async {
        await withStateAsync { state in
            let selection = RemoteSessionSelection(provider: "acme", sessionID: "s1")
            state.unreadByRemoteSession[selection] = UnreadSummary(type: .attentionNeeded, mostRecentAt: Date())
            state.renameRemoteSession(provider: "acme", sessionID: "s1", displayName: "keep me")

            state.remoteProvidersFetcher = {
                throw DaemonClientError.rpcError(AppState.remoteBackendsDisabledMessage, code: nil)
            }
            state.remoteSessionsFetcher = { _ in
                throw DaemonClientError.rpcError(AppState.remoteBackendsDisabledMessage, code: nil)
            }

            await state.refreshRemote()

            #expect(state.unreadByRemoteSession[selection] != nil,
                     "the disabled path must not prune unreadByRemoteSession")
            #expect(state.remoteSessionDisplayName(provider: "acme", sessionID: "s1", providerTitle: nil) == "keep me",
                     "the disabled path must not prune remoteSessionDisplayNames")
        }
    }

    /// `selectedRemoteSession` must not dangle once the session it points at
    /// is no longer in the daemon's authoritative list (dismissed or pruned).
    @Test func refreshRemote_clearsSelectedRemoteSessionWhenNoLongerReported() async {
        await withStateAsync { state in
            state.selectRemoteSession(provider: "acme", sessionID: "s1")
            state.remoteProvidersFetcher = { RemoteProvidersResult(providers: []) }
            state.remoteSessionsFetcher = { _ in RemoteSessionsResult(sessions: []) }

            await state.refreshRemote()

            #expect(state.selectedRemoteSession == nil)
        }
    }

    /// Negative control: a still-reported selection must survive the refresh.
    @Test func refreshRemote_keepsSelectedRemoteSessionWhenStillReported() async {
        await withStateAsync { state in
            state.selectRemoteSession(provider: "acme", sessionID: "s1")
            state.remoteProvidersFetcher = { RemoteProvidersResult(providers: []) }
            state.remoteSessionsFetcher = { _ in
                RemoteSessionsResult(sessions: [
                    RemoteSessionInfo(provider: "acme", payload: RemoteSessionPayload(id: "s1", state: .running),
                                       gone: false, dismissed: false, lastSeen: Date()),
                ])
            }

            await state.refreshRemote()

            #expect(state.selectedRemoteSession == RemoteSessionSelection(provider: "acme", sessionID: "s1"))
        }
    }

    @Test func classifyRemoteRefreshFailure_disabledMessage_isUnavailable() {
        let error = DaemonClientError.rpcError(AppState.remoteBackendsDisabledMessage, code: nil)
        #expect(AppState.classifyRemoteRefreshFailure(error) == .unavailable)
    }

    @Test func classifyRemoteRefreshFailure_codeAlone_isUnavailable() {
        let error = DaemonClientError.rpcError(
            "different words", code: RPCErrorCode.remoteBackendsOff.rawValue)
        #expect(AppState.classifyRemoteRefreshFailure(error) == .unavailable)
    }

    @Test func classifyRemoteRefreshFailure_otherCodeOtherWords_isError() {
        let error = DaemonClientError.rpcError(
            "something else went wrong", code: RPCErrorCode.promptAnswerOff.rawValue)
        #expect(AppState.classifyRemoteRefreshFailure(error) == .error)
    }

    @Test func classifyRemoteRefreshFailure_otherRPCError_isError() {
        let error = DaemonClientError.rpcError("something else went wrong", code: nil)
        #expect(AppState.classifyRemoteRefreshFailure(error) == .error)
    }

    @Test func classifyRemoteRefreshFailure_nonRPCError_isError() {
        let error = DaemonClientError.daemonNotRunning
        #expect(AppState.classifyRemoteRefreshFailure(error) == .error)
    }

    // MARK: - .remoteSessionsChanged triggers refreshRemote()

    @Test func remoteSessionsChangedDelta_triggersRefresh() async {
        await withStateAsync { state in
            let provider = RemoteProviderStatus(
                config: RemoteProviderConfig(name: "acme", exec: "/bin/acme"),
                describe: nil, health: .ok, errorMessage: nil, remediationLabel: nil, remediationCommand: nil)
            state.remoteProvidersFetcher = { RemoteProvidersResult(providers: [provider]) }
            state.remoteSessionsFetcher = { _ in RemoteSessionsResult(sessions: []) }
            #expect(state.remoteProviders.isEmpty)

            state.handleDelta(.remoteSessionsChanged)

            // The handler spawns a Task — poll (CI-safe bound), mirrors
            // `appState_profilesChangedDeltaRefreshesDaemonCapabilities`.
            var refreshed = false
            for _ in 0..<1200 {
                if !state.remoteProviders.isEmpty { refreshed = true; break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            #expect(refreshed, ".remoteSessionsChanged must trigger refreshRemote()")
        }
    }

    // MARK: - .remoteSessionAttention banner text (pure seam)

    @Test func remoteAttentionTitle_waitingInput_usesTitleWhenPresent() {
        let delta = RemoteSessionAttentionDelta(
            provider: "acme", sessionID: "s1", title: "Fix the login bug",
            kind: "waiting_input", reason: "needs approval")
        #expect(AppState.remoteAttentionTitle(delta) == "Fix the login bug — needs input")
    }

    @Test func remoteAttentionTitle_exited_fallsBackToSessionID() {
        let delta = RemoteSessionAttentionDelta(
            provider: "acme", sessionID: "s1", title: nil,
            kind: "exited", reason: nil)
        #expect(AppState.remoteAttentionTitle(delta) == "s1 — finished")
    }

    @Test func remoteAttentionBody_usesReasonWhenPresent() {
        let delta = RemoteSessionAttentionDelta(
            provider: "acme", sessionID: "s1", title: nil,
            kind: "waiting_input", reason: "needs approval")
        #expect(AppState.remoteAttentionBody(delta) == "needs approval")
    }

    @Test func remoteAttentionBody_fallsBackToProviderWhenReasonNil() {
        let delta = RemoteSessionAttentionDelta(
            provider: "acme", sessionID: "s1", title: nil,
            kind: "exited", reason: nil)
        #expect(AppState.remoteAttentionBody(delta) == "acme")
    }

    // MARK: - .remoteSessionAttention does not touch worktree routing

    @Test func remoteSessionAttentionDelta_doesNotMutateWorktreeRouting() {
        withState { state in
            let delta = RemoteSessionAttentionDelta(
                provider: "acme", sessionID: "s1", title: "Fix the login bug",
                kind: "waiting_input", reason: "needs approval")

            // No worktree exists anywhere in state; this must not crash or
            // mutate worktree-routing state (selection, tabs, unread).
            state.handleDelta(.remoteSessionAttention(delta))

            #expect(state.selectedWorktreeIDs.isEmpty)
            #expect(state.unreadTerminals.isEmpty)
        }
    }

    // MARK: - Task 10: rename push (docs/remote-provider-contract.md § `rename`)

    /// Pure gate — one test per branch, per repo policy for behavior-gating
    /// conditionals.
    @Test func supportsRenamePush_trueWhenCapabilityPresent() {
        #expect(AppState.supportsRenamePush(capabilities: ["log", "rename", "send"]))
    }

    @Test func supportsRenamePush_falseWhenCapabilityAbsent() {
        #expect(!AppState.supportsRenamePush(capabilities: ["log", "send"]))
    }

    @Test func supportsRenamePush_falseWhenCapabilitiesEmpty() {
        #expect(!AppState.supportsRenamePush(capabilities: []))
    }

    /// Records calls without a real `DaemonClient` — same injection seam
    /// style as `remoteProvidersFetcher`.
    private final class RenamePushRecorder: @unchecked Sendable {
        private(set) var calls: [(provider: String, sessionID: String, title: String)] = []
        var shouldThrow = false
        func record(_ provider: String, _ sessionID: String, _ title: String) throws {
            calls.append((provider, sessionID, title))
            if shouldThrow { throw DaemonClientError.connectionFailed("boom") }
        }
    }

    @Test func pushRemoteRenameIfSupported_pushesWhenCapabilityPresent() async {
        await withStateAsync { state in
            let provider = RemoteProviderStatus(
                config: RemoteProviderConfig(name: "acme", exec: "/bin/acme"),
                describe: ProviderDescribe(name: "acme", capabilities: ["rename"]),
                health: .ok, errorMessage: nil, remediationLabel: nil, remediationCommand: nil)
            state.remoteProviders = [provider]
            let recorder = RenamePushRecorder()
            state.remoteRenamePusher = { provider, sessionID, title in
                try recorder.record(provider, sessionID, title)
            }

            await state.pushRemoteRenameIfSupported(provider: "acme", sessionID: "s1", title: "fix ci")

            #expect(recorder.calls.count == 1)
            #expect(recorder.calls.first?.provider == "acme")
            #expect(recorder.calls.first?.sessionID == "s1")
            #expect(recorder.calls.first?.title == "fix ci")
        }
    }

    @Test func pushRemoteRenameIfSupported_doesNotPushWhenCapabilityAbsent() async {
        await withStateAsync { state in
            let provider = RemoteProviderStatus(
                config: RemoteProviderConfig(name: "acme", exec: "/bin/acme"),
                describe: ProviderDescribe(name: "acme", capabilities: ["log", "send"]),
                health: .ok, errorMessage: nil, remediationLabel: nil, remediationCommand: nil)
            state.remoteProviders = [provider]
            let recorder = RenamePushRecorder()
            state.remoteRenamePusher = { provider, sessionID, title in
                try recorder.record(provider, sessionID, title)
            }

            await state.pushRemoteRenameIfSupported(provider: "acme", sessionID: "s1", title: "fix ci")

            #expect(recorder.calls.isEmpty)
        }
    }

    @Test func pushRemoteRenameIfSupported_doesNotPushWhenProviderUnknown() async {
        await withStateAsync { state in
            // No providers loaded at all — must degrade to a no-op, not a crash.
            let recorder = RenamePushRecorder()
            state.remoteRenamePusher = { provider, sessionID, title in
                try recorder.record(provider, sessionID, title)
            }

            await state.pushRemoteRenameIfSupported(provider: "acme", sessionID: "s1", title: "fix ci")

            #expect(recorder.calls.isEmpty)
        }
    }

    @Test func pushRemoteRenameIfSupported_doesNotPushAnEmptyTitleEvenWithCapability() async {
        await withStateAsync { state in
            let provider = RemoteProviderStatus(
                config: RemoteProviderConfig(name: "acme", exec: "/bin/acme"),
                describe: ProviderDescribe(name: "acme", capabilities: ["rename"]),
                health: .ok, errorMessage: nil, remediationLabel: nil, remediationCommand: nil)
            state.remoteProviders = [provider]
            let recorder = RenamePushRecorder()
            state.remoteRenamePusher = { provider, sessionID, title in
                try recorder.record(provider, sessionID, title)
            }

            // Empty title == clearing the local override back to the
            // provider's own title — not a rename to push upstream.
            await state.pushRemoteRenameIfSupported(provider: "acme", sessionID: "s1", title: "")

            #expect(recorder.calls.isEmpty)
        }
    }

    /// A failing push must be swallowed, not thrown — `renameRemoteSession`'s
    /// synchronous local override is the source of truth regardless of
    /// whether the provider push lands.
    @Test func pushRemoteRenameIfSupported_swallowsPusherFailure() async {
        await withStateAsync { state in
            let provider = RemoteProviderStatus(
                config: RemoteProviderConfig(name: "acme", exec: "/bin/acme"),
                describe: ProviderDescribe(name: "acme", capabilities: ["rename"]),
                health: .ok, errorMessage: nil, remediationLabel: nil, remediationCommand: nil)
            state.remoteProviders = [provider]
            let recorder = RenamePushRecorder()
            recorder.shouldThrow = true
            state.remoteRenamePusher = { provider, sessionID, title in
                try recorder.record(provider, sessionID, title)
            }

            // Must not throw/crash the test.
            await state.pushRemoteRenameIfSupported(provider: "acme", sessionID: "s1", title: "fix ci")

            #expect(recorder.calls.count == 1)
        }
    }

    // MARK: - Task 11: Settings toggle — remoteBackendsStatusCaption (pure, one case per branch)

    @Test func remoteBackendsStatusCaption_offAndNeverLive() {
        #expect(AppState.remoteBackendsStatusCaption(enabled: false, live: false)
                == "Off. Turning this on requires a daemon restart before polling starts.")
    }

    @Test func remoteBackendsStatusCaption_onButNotYetRestarted() {
        #expect(AppState.remoteBackendsStatusCaption(enabled: true, live: false)
                == "On, but restart the daemon to start polling.")
    }

    @Test func remoteBackendsStatusCaption_onAndLive() {
        #expect(AppState.remoteBackendsStatusCaption(enabled: true, live: true)
                == "On and running — polling registered providers.")
    }

    /// Flag flipped off after the manager was already live — the daemon
    /// never tears `remoteManager` down on disable (only on process exit),
    /// so a poller from before the change keeps running until the next
    /// restart even though every `remote.*` RPC is now gated off. A real
    /// reachable state, not a theoretical one — see `Daemon.swift`'s
    /// `remoteManager` assignment and `RPCRouter+RemoteHandlers.remoteGate()`.
    @Test func remoteBackendsStatusCaption_offButStillLiveFromBeforeTheChange() {
        #expect(AppState.remoteBackendsStatusCaption(enabled: false, live: true)
                == "Off, but a poller from before this change is still running in the daemon — restart to fully stop it.")
    }

    // MARK: - Task 11: Settings toggle — setRemoteBackendsEnabled (keep-last-known-value refresh, R8-M1)

    @Test func setRemoteBackendsEnabled_refreshesCapabilitiesOnSuccess() async {
        await withStateAsync { state in
            state.remoteBackendsSetter = { _ in }  // set RPC succeeds
            state.daemonCapabilitiesFetcher = {
                DaemonCapabilitiesResult(remoteBackendsEnabled: true, remoteBackendsLive: false)
            }
            #expect(state.daemonCapabilities == nil)

            await state.setRemoteBackendsEnabled(true)

            #expect(state.daemonCapabilities?.remoteBackendsEnabled == true,
                    "a successful toggle must re-fetch the daemon's effective flag")
        }
    }

    @Test func setRemoteBackendsEnabled_keepsLastKnownCapabilitiesOnRefreshFailure() async {
        await withStateAsync { state in
            state.remoteBackendsSetter = { _ in }  // set RPC succeeds...
            state.daemonCapabilitiesFetcher = { nil }  // ...but the re-fetch transiently fails
            state.daemonCapabilities = DaemonCapabilitiesResult(
                remoteBackendsEnabled: true, remoteBackendsLive: true)

            await state.setRemoteBackendsEnabled(true)

            #expect(state.daemonCapabilities?.remoteBackendsEnabled == true,
                    "a transient refresh failure after a successful set must not snap the toggle off")
        }
    }

    // MARK: - Sidebar-dock pin

    private func session(_ id: String, provider: String = "acme",
                         pinnedAt: Date? = nil) -> RemoteSessionInfo {
        RemoteSessionInfo(
            provider: provider, payload: RemoteSessionPayload(id: id, state: .running),
            gone: false, dismissed: false, lastSeen: Date(), pinnedAt: pinnedAt)
    }

    @Test func setRemoteSessionPinned_callsTheSetterAndRefreshes() async {
        await withStateAsync { state in
            let calls = Recorder()
            state.remoteSessionPinSetter = { provider, sessionID, pinned in
                calls.record("\(provider)/\(sessionID)/\(pinned)")
            }
            state.remoteProvidersFetcher = { RemoteProvidersResult(providers: []) }
            state.remoteSessionsFetcher = { _ in
                RemoteSessionsResult(sessions: [self.session("s1", pinnedAt: Date())])
            }

            await state.setRemoteSessionPinned(provider: "acme", sessionID: "s1", pinned: true)

            #expect(calls.snapshot() == ["acme/s1/true"])
            // The refresh is what makes the dock reflect the new pin — the
            // action deliberately does no optimistic local write.
            #expect(state.remoteSessions.first?.pinnedAt != nil)
        }
    }

    @Test func setRemoteSessionPinned_unpinPassesFalseThrough() async {
        await withStateAsync { state in
            let calls = Recorder()
            state.remoteSessionPinSetter = { provider, sessionID, pinned in
                calls.record("\(provider)/\(sessionID)/\(pinned)")
            }
            state.remoteProvidersFetcher = { RemoteProvidersResult(providers: []) }
            state.remoteSessionsFetcher = { _ in RemoteSessionsResult(sessions: [self.session("s1")]) }

            await state.setRemoteSessionPinned(provider: "acme", sessionID: "s1", pinned: false)

            #expect(calls.snapshot() == ["acme/s1/false"])
            #expect(state.remoteSessions.first?.pinnedAt == nil)
        }
    }

    /// A failed pin must not leave the UI claiming a pin that never landed —
    /// there is no optimistic write to roll back, so the mirror is untouched.
    @Test func setRemoteSessionPinned_failureLeavesTheMirrorUntouched() async {
        await withStateAsync { state in
            state.remoteSessions = [self.session("s1")]
            state.remoteSessionPinSetter = { _, _, _ in throw TestPinError.boom }
            var refreshed = false
            state.remoteSessionsFetcher = { _ in
                refreshed = true
                return RemoteSessionsResult(sessions: [])
            }

            await state.setRemoteSessionPinned(provider: "acme", sessionID: "s1", pinned: true)

            #expect(refreshed == false, "a failed pin must not trigger the refresh")
            #expect(state.remoteSessions.first?.pinnedAt == nil)
        }
    }

    @Test func remoteSessionIsPinned_readsTheMirror() {
        withState { state in
            state.remoteSessions = [
                self.session("pinned", pinnedAt: Date()),
                self.session("plain"),
                self.session("pinned", provider: "other"),
            ]
            #expect(state.remoteSessionIsPinned(provider: "acme", sessionID: "pinned"))
            #expect(!state.remoteSessionIsPinned(provider: "acme", sessionID: "plain"))
            // Same session id, different provider — pins are per-pair.
            #expect(!state.remoteSessionIsPinned(provider: "other", sessionID: "pinned"))
            // An unknown session is not pinned (and must not trap).
            #expect(!state.remoteSessionIsPinned(provider: "acme", sessionID: "nope"))
        }
    }

    // Helper: run an async body against a freshly-isolated AppState with
    // proper UserDefaults suite teardown (async variant of `withState`).
    // MARK: - deleteRemoteSession

    private func seedForDelete(
        _ state: AppState, capabilities: [String],
        sessionState: RemoteProcessState, meta: [String: String]? = nil
    ) {
        state.remoteProviders = [RemoteProviderStatus(
            config: RemoteProviderConfig(name: "acme", exec: "/bin/acme"),
            describe: ProviderDescribe(name: "acme", capabilities: capabilities),
            health: .ok, errorMessage: nil, remediationLabel: nil, remediationCommand: nil)]
        state.remoteSessions = [RemoteSessionInfo(
            provider: "acme",
            payload: RemoteSessionPayload(
                id: "s1", title: "fix flaky CI", state: sessionState, meta: meta),
            gone: false, dismissed: false, lastSeen: Date())]
    }

    /// Wires both seams at a probe and makes the refresh that follows a delete
    /// a no-op, so no test here reaches a daemon — and, crucially, none reaches
    /// `NSAlert.runModal()`, which in a headless run would hang rather than
    /// fail.
    private func attachDeleteProbe(_ state: AppState, _ probe: DeleteProbe) {
        state.remoteDeleteConfirmer = { message in
            probe.confirmed = true
            probe.confirmMessage = message
            return probe.confirmAnswer
        }
        state.remoteSessionDeleter = { provider, sessionID, retain in
            probe.deleteCalls.append((provider, sessionID, retain))
            return RemoteDeleteResult(id: sessionID, deleted: probe.deletedFlag)
        }
        state.remoteProvidersFetcher = { RemoteProvidersResult(providers: []) }
        state.remoteSessionsFetcher = { _ in RemoteSessionsResult(sessions: []) }
    }

    /// Exited, clean, and the provider can retain: nothing is at stake, so the
    /// gesture goes straight through without asking.
    @Test func deleteSkipsTheConfirmWhenNothingIsAtStake() async {
        await withStateAsync { state in
            seedForDelete(state, capabilities: ["delete", RemoteCapability.transcriptRetain], sessionState: .exited)
            let probe = DeleteProbe()
            attachDeleteProbe(state, probe)

            await state.deleteRemoteSession(provider: "acme", sessionID: "s1")

            #expect(!probe.confirmed)
            #expect(probe.deleteCalls.count == 1)
            #expect(probe.deleteCalls.first?.provider == "acme")
            #expect(probe.deleteCalls.first?.sessionID == "s1")
            #expect(probe.deleteCalls.first?.retain == true,
                    "TBD asks for a receipt whenever the provider can give one")
        }
    }

    /// A running session confirms, and declining destroys nothing. The
    /// discriminating half is the deleter never being called.
    @Test func decliningTheConfirmDeletesNothing() async {
        await withStateAsync { state in
            seedForDelete(state, capabilities: ["delete", RemoteCapability.transcriptRetain], sessionState: .running)
            let probe = DeleteProbe()
            probe.confirmAnswer = false
            attachDeleteProbe(state, probe)

            await state.deleteRemoteSession(provider: "acme", sessionID: "s1")

            #expect(probe.confirmed)
            #expect(probe.deleteCalls.isEmpty)
        }
    }

    /// A provider that cannot retain gets `retain: false` — TBD requests a
    /// receipt, it never assumes one — and the delete still confirms, because
    /// no record will survive it.
    @Test func aProviderWithoutRetainIsNotAskedToRetain() async {
        await withStateAsync { state in
            seedForDelete(state, capabilities: ["delete"], sessionState: .exited)
            let probe = DeleteProbe()
            probe.confirmAnswer = true
            attachDeleteProbe(state, probe)

            await state.deleteRemoteSession(provider: "acme", sessionID: "s1")

            #expect(probe.confirmed, "a delete that keeps no record always confirms")
            #expect(probe.deleteCalls.first?.retain == false)
        }
    }

    /// The hard cutover: the bare pre-namespace `retain` admits nothing, so a
    /// provider still declaring it is treated exactly like one that cannot
    /// retain — no `--retain` request, and the no-record confirmation.
    @Test func aProviderDeclaringOnlyBareRetainIsNotAskedToRetain() async {
        await withStateAsync { state in
            seedForDelete(state, capabilities: ["delete", "retain"], sessionState: .exited)
            let probe = DeleteProbe()
            probe.confirmAnswer = true
            attachDeleteProbe(state, probe)

            await state.deleteRemoteSession(provider: "acme", sessionID: "s1")

            #expect(probe.confirmed, "a delete that keeps no record always confirms")
            #expect(probe.deleteCalls.first?.retain == false)
        }
    }

    /// A session claiming `workspace_dirty` confirms even though it has exited
    /// and a receipt is coming — the uncommitted work is on the provider's
    /// machine and goes with the session.
    @Test func aDirtyWorkspaceConfirmsEvenWhenExitedAndRetaining() async {
        await withStateAsync { state in
            seedForDelete(
                state, capabilities: ["delete", RemoteCapability.transcriptRetain], sessionState: .exited,
                meta: [RemoteSessionPayload.dirtyWorkspaceMetaKey: "true"])
            let probe = DeleteProbe()
            probe.confirmAnswer = false
            attachDeleteProbe(state, probe)

            await state.deleteRemoteSession(provider: "acme", sessionID: "s1")

            #expect(probe.confirmed)
            #expect(probe.confirmMessage?.contains("uncommitted") == true)
            #expect(probe.deleteCalls.isEmpty)
        }
    }

    /// The flag the menus read comes from the daemon, and falls back to the
    /// shipped default when the daemon has not answered.
    @Test func remoteDeleteEnabledFollowsTheDaemon() async {
        await withStateAsync { state in
            #expect(state.remoteDeleteEnabled == Config.remoteDeleteEnabledDefault)
            state.daemonCapabilities = DaemonCapabilitiesResult(
                remoteDeleteEnabled: true)
            #expect(state.remoteDeleteEnabled)
        }
    }

    private func withStateAsync(_ body: (AppState) async throws -> Void) async rethrows {
        let suite = TestDefaultsSuite("TBDAppTests.Remote")
        let defaults = suite.defaults
        defer { suite.tearDown() }
        try await body(AppState(userDefaults: defaults))
    }
}
