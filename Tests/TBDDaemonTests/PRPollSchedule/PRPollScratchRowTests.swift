import DaemonTestSupport
import Foundation
import Testing
@testable import TBDDaemonLib
@testable import TBDShared

/// A scratch row has no repo and no branch, but its folder can itself be a
/// checkout whose `gh pr create` bound a PR to it. The poll refreshes such a PR by
/// number, never asks about the row by branch, and never lets its merge archive
/// the row.
///
/// Tier 1: in-memory database and a canned `gh` (`PRPollLegsHarness`).
@Suite("PR poll: scratch rows")
struct PRPollScratchRowTests {
    /// The two drivers of a poll. Both must treat a scratch row alike.
    enum Pass: CaseIterable, Sendable {
        case fixed, scheduled

        func run(_ h: PRPollLegsHarness, due: PRPollDue) async throws {
            switch self {
            case .fixed: try await h.router.runPollPass()
            case .scheduled: await h.router.runScheduledPass(due)
            }
        }
    }

    /// A scratch row, with one hook-bound PR in `state` when `number` is given.
    private static func addScratch(
        to h: PRPollLegsHarness, number: Int? = nil, state: PRMergeableState? = nil
    ) async throws -> UUID {
        let scratch = try await h.db.worktrees.createScratch(
            name: "s", displayName: "s", path: "/tmp/prscratch-\(UUID().uuidString)",
            tmuxServer: "tbd-scratch")
        if let number { try await bind(h, scratch.id, number: number, state: state) }
        return scratch.id
    }

    private static func bind(
        _ h: PRPollLegsHarness, _ id: UUID, number: Int, state: PRMergeableState?
    ) async throws {
        let url = "https://github.com/acme/acme-prod/pull/\(number)"
        _ = try await h.db.prBindings.upsert(PRBinding(
            worktreeID: id, owner: "acme", repo: "acme-prod", number: number, url: url,
            status: state.map { PRStatus(number: number, url: url, state: $0) },
            source: .hook))
    }

    private static func boundState(_ h: PRPollLegsHarness, _ id: UUID) async throws -> PRMergeableState? {
        try await h.db.prBindings.list(worktreeID: id).first?.status?.state
    }

    @Test("a scratch row's PR goes from never observed to merged, asked only by number",
          arguments: Pass.allCases)
    func boundPRIsRefreshed(_ pass: Pass) async throws {
        let h = try await PRPollLegsHarness.make(bindings: [], responses: [7: "MERGED"])
        let scratch = try await Self.addScratch(to: h, number: 7)
        #expect(try await Self.boundState(h, scratch) == nil)

        try await pass.run(h, due: PRPollDue(discover: [], track: [h.key(7)]))

        #expect(try await Self.boundState(h, scratch) == .merged)
        #expect(await h.gh.numberedQueries().count == 1)
        #expect(await h.gh.branchQueries().isEmpty)
    }

    @Test("a scratch row with nothing bound costs no gh call and gets no observation",
          arguments: Pass.allCases)
    func unboundRowIsNeverAsked(_ pass: Pass) async throws {
        let h = try await PRPollLegsHarness.make(bindings: [], responses: [7: "MERGED"])
        let scratch = try await Self.addScratch(to: h)

        try await pass.run(h, due: PRPollDue(discover: [scratch], track: []))

        #expect(await h.gh.invocations == 0)
        #expect(await h.prManager.observation(for: scratch) == nil)
        #expect(await h.prManager.allStatuses()[scratch] == nil)
    }

    /// What makes the scheduled pass above happen at all: the scheduler only
    /// runs items it built from these facts.
    @Test("the schedule tracks a scratch row's PR and never discovers the row by branch")
    func scheduleTracksBindingsOnly() async throws {
        let h = try await PRPollLegsHarness.make(bindings: [], responses: [:])
        let bound = try await Self.addScratch(to: h, number: 7)
        let unbound = try await Self.addScratch(to: h)

        var schedule = PRPollSchedule()
        schedule.reconcile(try #require(await h.router.pollScheduleFacts()), now: Date())

        #expect(schedule.tier(of: .track(h.key(7))) == .waiting)
        #expect(schedule.tier(of: .discover(bound)) == nil)
        #expect(schedule.tier(of: .discover(unbound)) == nil)
    }

    /// A closed PR leaves tracking for closed discovery, which asks by branch.
    /// With no branch to ask about, the reopened PR is found by its number.
    @Test("a scratch row's closed PR found open again is refreshed by number")
    func reopenedPRIsFoundByNumber() async throws {
        let h = try await PRPollLegsHarness.make(bindings: [], responses: [7: "MERGEABLE_CLEAN"])
        let scratch = try await Self.addScratch(to: h, number: 7, state: .closed)

        await h.router.runScheduledPass(PRPollDue(discover: [scratch], track: []))

        #expect(try await Self.boundState(h, scratch) == .mergeable)
        #expect(await h.gh.branchQueries().isEmpty)
    }

    /// The row's closed PR is asked about by its own item. Its open sibling is not
    /// due here and must not be asked at the same time.
    @Test("a closed PR beside another PR is asked about alone, and replaces an unresolved outcome",
          arguments: [PRMergeableState.pending, .merged])
    func closedPRBesideSiblingIsAskedAlone(_ sibling: PRMergeableState) async throws {
        let h = try await PRPollLegsHarness.make(
            bindings: [], responses: [7: "MERGEABLE_CLEAN", 8: "MERGEABLE_CLEAN"])
        let scratch = try await Self.addScratch(to: h, number: 7, state: .closed)
        try await Self.bind(h, scratch, number: 8, state: sibling)
        await h.prManager.hydrateObservations([scratch: Self.unresolved(PRUndeterminedCause.queryFailed)])

        await h.router.runScheduledPass(PRPollDue(discover: [scratch], track: []))

        let stored = try await h.db.prBindings.list(worktreeID: scratch)
        #expect(stored.first { $0.number == 7 }?.status?.state == .mergeable)
        #expect(stored.first { $0.number == 8 }?.status?.state == sibling)
        let asked = await h.gh.numberedQueries()
        #expect(asked.count == 1)
        #expect(asked.allSatisfy { !$0.contains("pullRequest(number: 8)") })
        #expect(await h.prManager.observation(for: scratch)?.outcome == .observed)
    }

    @Test("pr.refresh on a scratch row asks nothing, reports no attempt, and marks it active")
    func refreshMakesNoAttempt() async throws {
        let h = try await PRPollLegsHarness.make(bindings: [], responses: [7: "MERGED"])
        let scratch = try await Self.addScratch(to: h, number: 7)

        let response = await h.router.handle(try RPCRequest(
            method: RPCMethod.prRefresh, params: PRRefreshParams(worktreeID: scratch)))
        let result = try response.decodeResult(PRRefreshResult.self)

        #expect(result.status == nil)
        #expect(result.observation == nil)
        #expect(await h.gh.invocations == 0)
        #expect(await h.prManager.observation(for: scratch) == nil)
        // The selection puts the row's PR on the schedule's active interval.
        let facts = try #require(await h.router.pollScheduleFacts())
        #expect(facts.first { $0.worktreeID == scratch }?.active == true)
    }

    /// The archive rail is armed for every worktree, so the merge rule is all
    /// that keeps the scratch row. The repo worktree bound to the same PR is the
    /// control: the merge does fire there, in the same pass.
    @Test("a merged PR on a scratch row never fires the merge rail", arguments: Pass.allCases)
    func mergeNeverArchives(_ pass: Pass) async throws {
        let h = try await PRPollLegsHarness.make(
            bindings: [(wt: 0, number: 7, state: .pending)], responses: [7: "MERGED"],
            provenanceNumbers: [0: 7])
        try await h.db.config.setAutoArchiveOnMergeDefault(true)
        try await h.db.config.setAutoHibernateOnMergeDefault(true)
        let scratch = try await Self.addScratch(to: h, number: 7)
        let fired = FiredWorktrees()
        let trigger = AllResolvedMergeTrigger { id, _ in await fired.add(id) }
        h.router.mergeTrigger = trigger
        // Wired as `Daemon` wires it, so the un-bound fallback reaches the trigger too.
        let db = h.db
        await h.prManager.setOnMergedTransition { id, number in
            let bindings = (try? await db.prBindings.list(worktreeID: id)) ?? []
            await trigger.observedMerge(worktreeID: id, prNumber: number, bindings: bindings)
        }

        try await pass.run(h, due: PRPollDue(discover: [], track: [h.key(7)]))

        #expect(try await Self.boundState(h, scratch) == .merged)
        #expect(await fired.ids == [h.worktreeID(0)])
        #expect(try await h.db.worktrees.get(id: scratch)?.status == .active)
    }

    // MARK: - An unresolved outcome does not outlive its cause

    private static func unresolved(_ cause: String) -> PRObservation {
        PRObservation(outcome: .undetermined(cause: cause), observedAt: Date(timeIntervalSinceNow: -3600))
    }

    /// Persists outcomes as `Daemon` wires it, so a test can read the column.
    private static func persistObservations(_ h: PRPollLegsHarness) async {
        let db = h.db
        await h.prManager.setOnObservationPersist { id, observation in
            try? await db.worktrees.setPRObservation(id: id, observation: observation)
        }
    }

    /// What each driver does on a tick with nothing due: the fixed poller runs
    /// its whole pass, and the scheduler only reads the facts.
    private static func idleTick(_ pass: Pass, _ h: PRPollLegsHarness) async throws {
        switch pass {
        case .fixed: try await h.router.runPollPass()
        case .scheduled: _ = try #require(await h.router.pollScheduleFacts())
        }
    }

    @Test("untracking a scratch row's unreadable PR clears the unknown status, on disk too",
          arguments: Pass.allCases)
    func untrackingClearsUndetermined(_ pass: Pass) async throws {
        let h = try await PRPollLegsHarness.make(bindings: [], responses: [:])
        await Self.persistObservations(h)
        let scratch = try await Self.addScratch(to: h, number: 7, state: .pending)
        let failed = PRObservation.Outcome.undetermined(cause: PRUndeterminedCause.queryFailed)

        await h.router.runScheduledPass(PRPollDue(discover: [], track: [h.key(7)]))
        // Still bound: the outcome is about a PR the row holds, so it stands.
        try await Self.idleTick(pass, h)
        #expect(await h.prManager.observation(for: scratch)?.outcome == failed)
        #expect(try await h.db.worktrees.get(id: scratch)?.prObservation?.outcome == failed)

        let binding = try #require(try await h.db.prBindings.list(worktreeID: scratch).first)
        _ = try await h.db.prBindings.tombstone(binding, insertIfMissing: false)
        try await Self.idleTick(pass, h)

        #expect(await h.prManager.observation(for: scratch) == nil)
        #expect(try await h.db.worktrees.get(id: scratch)?.prObservation == nil)
    }

    /// The wake clears exactly the rows the schedule does not cover. A closed PR
    /// is asked about once the row is active, whatever is bound beside it, so an
    /// idle row holding one keeps its outcome too.
    @Test("the wake drops a scratch row's unresolved outcome only when the schedule never asks about it",
          arguments: [
            ([PRMergeableState.merged], true),
            ([.merged, .closed], false),
            ([.closed], false),
            ([.merged, .pending], false)
          ] as [([PRMergeableState], Bool)])
    func wakeClearsUncoveredRows(_ states: [PRMergeableState], cleared: Bool) async throws {
        let h = try await PRPollLegsHarness.make(bindings: [], responses: [:])
        let scratch = try await Self.addScratch(to: h)
        for (index, state) in states.enumerated() {
            try await Self.bind(h, scratch, number: 7 + index, state: state)
        }
        let failed = Self.unresolved(PRUndeterminedCause.queryFailed)
        await h.prManager.hydrateObservations([scratch: failed])

        _ = try #require(await h.router.pollScheduleFacts())
        #expect(await h.prManager.observation(for: scratch) == (cleared ? nil : failed))

        // Active, the row holds a schedule item exactly when it was kept.
        await h.router.activityLedger.recordSelection(worktreeID: scratch, at: Date())
        let facts = try #require(await h.router.pollScheduleFacts())
        #expect(await h.prManager.observation(for: scratch) == (cleared ? nil : failed))
        var schedule = PRPollSchedule()
        schedule.reconcile(facts, now: Date())
        #expect(schedule.loads().isEmpty == cleared)
    }

    /// The refusal is seeded as startup hydration leaves it, so this covers one
    /// recorded before a restart as well.
    @Test("a fixed pass that reads a scratch row's PR again retracts a credential refusal")
    func fixedPassRetractsAuthFailure() async throws {
        let h = try await PRPollLegsHarness.make(bindings: [], responses: [7: "MERGEABLE_CLEAN"])
        await Self.persistObservations(h)
        let scratch = try await Self.addScratch(to: h, number: 7, state: .pending)
        let refusal = Self.unresolved(PRUndeterminedCause.forgeAuthFailed(host: "git.acme.example"))
        await h.prManager.hydrateObservations([scratch: refusal])

        try await h.router.runPollPass()

        #expect(await h.prManager.observation(for: scratch)?.outcome == .observed)
        #expect(try await h.db.worktrees.get(id: scratch)?.prObservation?.outcome == .observed)
        #expect(await h.prManager.allStatuses()[scratch]?.state == .mergeable)
    }

    @Test("a fixed pass that still cannot read a scratch row's PR keeps the refusal")
    func fixedPassKeepsAuthFailureUntilRead() async throws {
        let h = try await PRPollLegsHarness.make(bindings: [], responses: [:])
        let scratch = try await Self.addScratch(to: h, number: 7, state: .pending)
        let refusal = Self.unresolved(PRUndeterminedCause.forgeAuthFailed(host: "git.acme.example"))
        await h.prManager.hydrateObservations([scratch: refusal])

        try await h.router.runPollPass()

        #expect(await h.prManager.observation(for: scratch) == refusal)
    }

    /// A branch-matched row's outcome belongs to the branch query. With nothing
    /// bound, an unresolved one stands until that query runs again.
    @Test("a branch-matched row with nothing bound keeps its unresolved outcome")
    func branchMatchedRowKeepsUndetermined() async throws {
        let h = try await PRPollLegsHarness.make(bindings: [], responses: [:], worktreeCount: 1)
        let failed = Self.unresolved(PRUndeterminedCause.queryFailed)
        await h.prManager.hydrateObservations([h.worktreeID(0): failed])

        _ = try #require(await h.router.pollScheduleFacts())

        #expect(await h.prManager.observation(for: h.worktreeID(0)) == failed)
    }

    /// The branch query finds no PR here while the binding refresh reads one, so
    /// the outcome shows which of the two wrote it.
    @Test("a fixed pass leaves a bound branch-matched row the branch query's answer")
    func branchMatchedRowKeepsBranchAnswer() async throws {
        let h = try await PRPollLegsHarness.make(
            bindings: [(wt: 0, number: 7, state: .pending)], responses: [7: "MERGEABLE_CLEAN"])

        try await h.router.runPollPass()

        #expect(try await h.bindingState(wt: 0, number: 7) == .mergeable)
        let observation = try #require(await h.prManager.observation(for: h.worktreeID(0)))
        #expect(observation.outcome == PRObservation.Outcome.none)
        #expect(await h.prManager.allStatuses()[h.worktreeID(0)] == nil)
    }

    /// With no mirror row the lane reports no live branch, as during a gap in
    /// its provider's listing. What an earlier branch match learned still stands.
    @Test("a remote lane that loses its live branch keeps its cached status and outcome",
          arguments: Pass.allCases)
    func laneWithoutLiveBranchKeepsStatus(_ pass: Pass) async throws {
        let h = try await PRPollLegsHarness.make(bindings: [], responses: [:])
        let lane = try await h.db.worktrees.createRemote(
            repoID: h.repoID, name: "lane", branch: "main", provider: "agentbox", sessionID: "s-a")
        let status = PRStatus(
            number: 7, url: "https://github.com/acme/acme-prod/pull/7", state: .mergeable)
        let observed = PRObservation(outcome: .observed, observedAt: Date(timeIntervalSinceNow: -3600))
        await h.prManager.hydrate([lane.id: status])
        await h.prManager.hydrateObservations([lane.id: observed])

        try await Self.idleTick(pass, h)

        #expect(await h.prManager.allStatuses()[lane.id] == status)
        #expect(await h.prManager.observation(for: lane.id) == observed)
    }

    /// A lane with a readable mirror and no live branch is asked about by nobody.
    /// With the mirror unreadable its branch is unknown, so its outcome stands;
    /// a scratch row never had a branch, so the mirror does not matter to it.
    @Test("an unbound lane's unresolved outcome is dropped only when the mirror was read",
          arguments: Pass.allCases, [true, false])
    func unreadableMirrorKeepsLaneOutcome(_ pass: Pass, mirrorReadable: Bool) async throws {
        let h = try await PRPollLegsHarness.make(bindings: [], responses: [:])
        let scratch = try await Self.addScratch(to: h)
        let lane = try await h.db.worktrees.createRemote(
            repoID: h.repoID, name: "lane", branch: "main", provider: "agentbox", sessionID: "s-a")
        let failed = Self.unresolved(PRUndeterminedCause.queryFailed)
        await h.prManager.hydrateObservations([scratch: failed, lane.id: failed])
        if !mirrorReadable {
            try await h.db.writerForTests.write { conn in
                try conn.execute(sql: "DROP TABLE remote_session")
            }
        }

        try await Self.idleTick(pass, h)

        #expect(await h.prManager.observation(for: lane.id) == (mirrorReadable ? nil : failed))
        #expect(await h.prManager.observation(for: scratch) == nil)
    }

    /// A scratch folder can be deleted under its row. `gh` cannot launch in a
    /// missing directory, or in a file that took its place, and one directory
    /// serves every row's refresh.
    @Test("gh runs in the first bindings-only directory that exists")
    func missingDirectoryIsPassedOver() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("prscratch-file-\(UUID().uuidString)")
        try Data().write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let missing = "/tmp/prscratch-missing-\(UUID().uuidString)"
        let present = FileManager.default.temporaryDirectory.path
        var plan = RPCRouter.PollPlan()
        #expect(plan.bindingsOnlyDirectory == nil)
        plan.bindingsOnly = [(id: UUID(), worktreePath: missing)]
        #expect(plan.bindingsOnlyDirectory == missing)
        plan.bindingsOnly.append((id: UUID(), worktreePath: file.path))
        #expect(plan.bindingsOnlyDirectory == missing, "a regular file is no directory to run gh in")
        plan.bindingsOnly.append((id: UUID(), worktreePath: present))
        #expect(plan.bindingsOnlyDirectory == present)
    }
}

private actor FiredWorktrees {
    private(set) var ids: [UUID] = []
    func add(_ id: UUID) { ids.append(id) }
}
