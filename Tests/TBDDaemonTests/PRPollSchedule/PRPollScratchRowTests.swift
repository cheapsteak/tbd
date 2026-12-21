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
        if let number {
            let url = "https://github.com/acme/acme-prod/pull/\(number)"
            _ = try await h.db.prBindings.upsert(PRBinding(
                worktreeID: scratch.id, owner: "acme", repo: "acme-prod", number: number, url: url,
                status: state.map { PRStatus(number: number, url: url, state: $0) },
                source: .hook))
        }
        return scratch.id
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

    /// A scratch folder can be deleted under its row. `gh` cannot launch in a
    /// missing directory, and one directory serves every row's refresh.
    @Test("gh runs in the first bindings-only directory that exists")
    func missingDirectoryIsPassedOver() {
        let missing = "/tmp/prscratch-missing-\(UUID().uuidString)"
        let present = FileManager.default.temporaryDirectory.path
        var plan = RPCRouter.PollPlan()
        #expect(plan.bindingsOnlyDirectory == nil)
        plan.bindingsOnly = [(id: UUID(), worktreePath: missing)]
        #expect(plan.bindingsOnlyDirectory == missing)
        plan.bindingsOnly.append((id: UUID(), worktreePath: present))
        #expect(plan.bindingsOnlyDirectory == present)
    }
}

private actor FiredWorktrees {
    private(set) var ids: [UUID] = []
    func add(_ id: UUID) { ids.append(id) }
}
