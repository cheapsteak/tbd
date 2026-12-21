import Testing
import Foundation
import DaemonTestSupport
import TestSupport
@testable import TBDDaemonLib
@testable import TBDShared

@Suite("Scratch exclusion by construction")
struct ScratchExclusionTests {

    @Test("pr.list reports nothing for a scratch worktree with no bindings")
    func prListExcludesScratch() async throws {
        let db = try TBDDatabase(inMemory: true)
        let router = RPCRouter(
            db: db,
            lifecycle: WorktreeLifecycle(db: db, git: GitManager(), hooks: HookResolver(), leftoverTmuxProbe: .absent),
            startTime: Date(), actuationLog: makeTestActuationLog())
        let scratch = try await db.worktrees.createScratch(
            name: "s", displayName: "s", path: "/tmp/scr-\(UUID().uuidString)", tmuxServer: "tbd-scratch")

        let response = await router.handle(RPCRequest(method: RPCMethod.prList))
        #expect(response.success)
        let result = try response.decodeResult(PRListResult.self)
        #expect(result.statuses[scratch.id] == nil)
    }

    /// A scratch row has no branch to ask about. A branch query for it would run
    /// in a folder that need not be a checkout, fail, and be recorded as
    /// `.undetermined`, which every PR surface renders as an unresolvable "?"
    /// badge. The app sends `pr.refresh` the moment a row is selected, so this
    /// is the path that would do it. Asserting the DB row too, because a recorded
    /// outcome outlives the attempt: it is re-hydrated at every daemon start and
    /// read straight off the row by the app. `PRPollScratchRowTests` covers the
    /// PRs bound to a scratch row, which the poll refreshes by number.
    @Test("pr.refresh makes no attempt for a scratch worktree")
    func prRefreshMakesNoAttemptForScratch() async throws {
        let db = try TBDDatabase(inMemory: true)
        let router = RPCRouter(
            db: db,
            lifecycle: WorktreeLifecycle(db: db, git: GitManager(), hooks: HookResolver(), leftoverTmuxProbe: .absent),
            startTime: Date(), actuationLog: makeTestActuationLog())
        let scratch = try await db.worktrees.createScratch(
            name: "s", displayName: "s", path: "/tmp/scr-\(UUID().uuidString)", tmuxServer: "tbd-scratch")

        let response = await router.handle(try RPCRequest(
            method: RPCMethod.prRefresh, params: PRRefreshParams(worktreeID: scratch.id)))
        let result = try response.decodeResult(PRRefreshResult.self)

        #expect(result.status == nil)
        #expect(result.observation == nil,
                "no attempt was made: neither `.none` nor `.undetermined`")
        #expect(try await db.worktrees.get(id: scratch.id)?.prObservation == nil,
                "a scratch row must not acquire a recorded outcome that outlives the attempt")
    }

    /// A repo-scoped row still gets asked. Without this the rule above could be
    /// widened into "never refresh anything" and nothing would notice: the test
    /// environment has no usable `gh`, so the attempt cannot resolve, but it
    /// must still be *made* and reported as unresolved.
    @Test("pr.refresh still attempts a repo-scoped worktree")
    func prRefreshStillAttemptsRegularRows() async throws {
        let db = try TBDDatabase(inMemory: true)
        let router = RPCRouter(
            db: db,
            lifecycle: WorktreeLifecycle(db: db, git: GitManager(), hooks: HookResolver(), leftoverTmuxProbe: .absent),
            startTime: Date(), actuationLog: makeTestActuationLog())
        let repo = try await db.repos.create(
            path: "/tmp/repo-\(UUID().uuidString)", displayName: "acme", defaultBranch: "main")
        let regular = try await db.worktrees.create(
            repoID: repo.id, name: "w", displayName: "w", branch: "tbd/w",
            path: "/tmp/wt-\(UUID().uuidString)", tmuxServer: "tbd-w")

        let response = await router.handle(try RPCRequest(
            method: RPCMethod.prRefresh, params: PRRefreshParams(worktreeID: regular.id)))
        let result = try response.decodeResult(PRRefreshResult.self)

        let outcome = try #require(result.observation?.outcome,
                                   "a repo-scoped row is still asked about")
        if case .undetermined = outcome {} else {
            Issue.record("expected the unresolved attempt to be .undetermined, observed \(outcome)")
        }
    }

    @Test("reconcile only ever lists worktrees scoped to a repoID")
    func reconcileIsRepoScoped() async throws {
        let (tempDir, repoDir) = try await createTestRepo()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = try TBDDatabase(inMemory: true)
        // A fixed answer, so the pass never asks this machine's tmux servers.
        let lifecycle = WorktreeLifecycle(db: db, git: GitManager(), hooks: HookResolver(), leftoverTmuxProbe: .absent)
        let scratch = try await db.worktrees.createScratch(
            name: "s", displayName: "s", path: "/tmp/scr-\(UUID().uuidString)", tmuxServer: "tbd-scratch")
        let repo = try await makeTestRepo(db: db, tempDir: tempDir, repoDir: repoDir)

        // Reconcile is entered per repo and scopes its worktree lookups to
        // that repoID — a scratch row (repoID == nil) can never be in scope,
        // even when the repo itself is real and reconcile runs to completion.
        try await lifecycle.reconcile(repoID: repo.id, actuationLog: makeTestActuationLog())
        let after = try await db.worktrees.get(id: scratch.id)
        #expect(after != nil)               // untouched
        #expect(after?.status == .active)   // not archived
        #expect(after?.repoID == nil)
    }
}
