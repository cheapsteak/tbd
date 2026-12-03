import Testing
import Foundation
import DaemonTestSupport
import TestSupport
@testable import TBDDaemonLib
@testable import TBDShared

/// `WorktreeArchiveParams.moveNestedUp`
/// (`docs/specs/2026-12-03-archive-with-nested-worktrees-design.md`): the
/// archive moves the row's direct nested worktrees into its place, after every
/// guard that can refuse it has passed, and then archives the row.
///
/// Three layers, each against its neighbours' fixtures:
/// - **The placement** (`WorktreeStore.moveNestedIntoPlace(of:)`) – tier 1,
///   an in-memory database, as `WorktreeMoveManyTests`.
/// - **A local worktree** (`WorktreeLifecycle.beginArchiveWorktree`) – tier 2,
///   a real git worktree, as `WorktreeArchiveUncommittedGuardTests`.
/// - **A remote lane** (`worktree.archive`) – tier 2, the scripted fake
///   provider of `RemoteLaneFixture`.
@Suite("worktree archive: moving nested worktrees into the row's place")
struct ArchiveMoveNestedUpTests {

    // MARK: - Store fixture

    private func makeDB() throws -> TBDDatabase {
        try TBDDatabase(inMemory: true)
    }

    private func makeRepo(_ db: TBDDatabase, name: String = "acme") async throws -> Repo {
        try await db.repos.create(
            path: "/tmp/acme-repo-\(UUID().uuidString)", displayName: name, defaultBranch: "main")
    }

    private func makeWT(
        _ db: TBDDatabase, repo: Repo, name: String,
        status: WorktreeStatus = .active, parent: UUID? = nil
    ) async throws -> Worktree {
        try await db.worktrees.create(
            repoID: repo.id, name: name, branch: "tbd/\(name)",
            path: "/tmp/\(name)-\(UUID().uuidString)", tmuxServer: "srv",
            status: status, parentWorktreeID: parent)
    }

    /// The rows under `parentID`, in sortOrder.
    private func children(_ db: TBDDatabase, of parentID: UUID) async throws -> [UUID] {
        try await db.worktrees.list()
            .filter { $0.parentWorktreeID == parentID }
            .sorted { $0.sortOrder < $1.sortOrder }
            .map(\.id)
    }

    /// The repo's top-level group (no parent, not main), in sortOrder.
    private func topLevel(_ db: TBDDatabase, repo: Repo) async throws -> [UUID] {
        try await db.worktrees.list(repoID: repo.id)
            .filter { $0.parentWorktreeID == nil && $0.status != .main }
            .sorted { $0.sortOrder < $1.sortOrder }
            .map(\.id)
    }

    private func parentID(_ db: TBDDatabase, of id: UUID) async throws -> UUID? {
        try #require(try await db.worktrees.get(id: id)).parentWorktreeID
    }

    private struct RowState: Equatable {
        let parentWorktreeID: UUID?
        let sortOrder: Int
        let remoteParentAssigned: Bool
    }

    /// Every row's placement, to prove a call wrote nothing.
    private func snapshot(_ db: TBDDatabase) async throws -> [UUID: RowState] {
        var result: [UUID: RowState] = [:]
        for row in try await db.worktrees.list() {
            result[row.id] = RowState(
                parentWorktreeID: row.parentWorktreeID,
                sortOrder: row.sortOrder,
                remoteParentAssigned: row.remoteParentAssigned)
        }
        return result
    }

    // MARK: - Placement

    @Test func topLevelRowsChildrenTakeItsPlace() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let t1 = try await makeWT(db, repo: repo, name: "t1")
        let p = try await makeWT(db, repo: repo, name: "p")
        let t2 = try await makeWT(db, repo: repo, name: "t2")
        let c1 = try await makeWT(db, repo: repo, name: "c1", parent: p.id)
        let c2 = try await makeWT(db, repo: repo, name: "c2", parent: p.id)
        let g = try await makeWT(db, repo: repo, name: "g", parent: c1.id)

        let outcomes = try await db.worktrees.moveNestedIntoPlace(of: p.id)

        let expected = [t1.id, c1.id, c2.id, p.id, t2.id]
        #expect(try await topLevel(db, repo: repo) == expected)
        #expect(try await parentID(db, of: c1.id) == nil)
        #expect(try await parentID(db, of: c2.id) == nil)
        #expect(try await parentID(db, of: g.id) == c1.id, "a row below a moved one keeps its parent")
        let expectedEntries = expected.enumerated().map { offset, id in
            WorktreeOrderEntry(worktreeID: id, parentWorktreeID: nil, sortOrder: offset)
        }
        #expect(outcomes == [WorktreeMoveManyOutcome(entries: expectedEntries, reparented: true)])
    }

    @Test func nestedRowsChildrenMoveUnderItsParent() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let a = try await makeWT(db, repo: repo, name: "a")
        let p = try await makeWT(db, repo: repo, name: "p", parent: a.id)
        let s = try await makeWT(db, repo: repo, name: "s", parent: a.id)
        let c1 = try await makeWT(db, repo: repo, name: "c1", parent: p.id)
        let c2 = try await makeWT(db, repo: repo, name: "c2", parent: p.id)

        let outcomes = try await db.worktrees.moveNestedIntoPlace(of: p.id)

        #expect(try await children(db, of: a.id) == [c1.id, c2.id, p.id, s.id])
        #expect(try await children(db, of: p.id).isEmpty)
        #expect(try await topLevel(db, repo: repo) == [a.id])
        #expect(outcomes.count == 1)
        #expect(outcomes.first?.entries.allSatisfy { $0.parentWorktreeID == a.id } == true)
    }

    @Test func archivedChildKeepsItsParent() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let p = try await makeWT(db, repo: repo, name: "p")
        let x = try await makeWT(db, repo: repo, name: "x", status: .archived, parent: p.id)
        let c = try await makeWT(db, repo: repo, name: "c", parent: p.id)

        _ = try await db.worktrees.moveNestedIntoPlace(of: p.id)

        #expect(try await parentID(db, of: x.id) == p.id)
        #expect(try await parentID(db, of: c.id) == nil)
        #expect(try await topLevel(db, repo: repo) == [c.id, p.id])
    }

    @Test func creatingChildMoves() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let p = try await makeWT(db, repo: repo, name: "p")
        let k = try await makeWT(db, repo: repo, name: "k", status: .creating, parent: p.id)

        _ = try await db.worktrees.moveNestedIntoPlace(of: p.id)

        #expect(try await parentID(db, of: k.id) == nil)
        #expect(try await topLevel(db, repo: repo) == [k.id, p.id])
    }

    @Test func noActiveChildrenReturnsEmpty() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        _ = try await makeWT(db, repo: repo, name: "t1")
        let p = try await makeWT(db, repo: repo, name: "p")
        _ = try await makeWT(db, repo: repo, name: "t2")
        _ = try await makeWT(db, repo: repo, name: "x", status: .archived, parent: p.id)
        let before = try await snapshot(db)

        let outcomes = try await db.worktrees.moveNestedIntoPlace(of: p.id)

        #expect(outcomes.isEmpty)
        #expect(try await snapshot(db) == before, "a call with nothing to move renumbered rows")
    }

    /// `archive` refuses a row still being created, so its nested worktrees
    /// stay under it rather than moving for an archive that will not happen.
    @Test func creatingRowMovesNothing() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let p = try await makeWT(db, repo: repo, name: "p", status: .creating)
        let c = try await makeWT(db, repo: repo, name: "c", parent: p.id)
        let before = try await snapshot(db)

        let outcomes = try await db.worktrees.moveNestedIntoPlace(of: p.id)

        #expect(outcomes.isEmpty)
        #expect(try await parentID(db, of: c.id) == p.id)
        #expect(try await snapshot(db) == before, "a row still being created moved its nested rows")
    }

    /// An archived row's archive returns at once, so nothing makes way for
    /// it. Its nested worktrees are left to the next reconcile.
    @Test func archivedRowMovesNothing() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let p = try await makeWT(db, repo: repo, name: "p")
        let c = try await makeWT(db, repo: repo, name: "c", parent: p.id)
        try await db.worktrees.updateStatus(id: p.id, status: .archived)
        let before = try await snapshot(db)

        let outcomes = try await db.worktrees.moveNestedIntoPlace(of: p.id)

        #expect(outcomes.isEmpty)
        #expect(try await parentID(db, of: c.id) == p.id)
        #expect(try await snapshot(db) == before, "an archived row moved its nested rows")
    }

    /// `archive` takes a failed row, so its nested worktrees move as an
    /// active row's do.
    @Test func failedRowMovesItsNested() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let p = try await makeWT(db, repo: repo, name: "p", status: .failed)
        let c = try await makeWT(db, repo: repo, name: "c", parent: p.id)

        let outcomes = try await db.worktrees.moveNestedIntoPlace(of: p.id)

        #expect(try await parentID(db, of: c.id) == nil)
        #expect(try await topLevel(db, repo: repo) == [c.id, p.id])
        #expect(outcomes.count == 1)
    }

    /// A top-level group is one repo's, so the row's place does not exist for
    /// a nested worktree from another repo. It goes to the end of its own
    /// repo's top level, and the call does not throw `mixedGroups` or
    /// `beforeNotInGroup`.
    @Test func childInAnotherRepoGoesToEndOfItsRepo() async throws {
        let db = try makeDB()
        let r = try await makeRepo(db, name: "acme")
        let q = try await makeRepo(db, name: "acme-other")
        let p = try await makeWT(db, repo: r, name: "p")
        let q1 = try await makeWT(db, repo: q, name: "q1")
        let c1 = try await makeWT(db, repo: r, name: "c1", parent: p.id)
        let d1 = try await makeWT(db, repo: q, name: "d1", parent: p.id)

        let outcomes = try await db.worktrees.moveNestedIntoPlace(of: p.id)

        #expect(try await topLevel(db, repo: r) == [c1.id, p.id])
        #expect(try await topLevel(db, repo: q) == [q1.id, d1.id])
        #expect(try await parentID(db, of: d1.id) == nil)
        #expect(outcomes.count == 2, "one outcome per destination group")
    }

    /// A moved remote lane's parent changes, so it spends its adoption
    /// assignment and the adopter cannot nest it back under another row. The
    /// marker is cleared first, because a lane born with a parent already
    /// carries it.
    @Test func movedRemoteChildSpendsAdoptionAssignment() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let p = try await makeWT(db, repo: repo, name: "p")
        let lane = try await db.worktrees.createRemote(
            repoID: repo.id, name: "acme-lane", branch: "acme-lane-branch",
            provider: "fake", sessionID: "sess-nested", parentWorktreeID: p.id)
        try await db.writerForTests.write { dbConn in
            try dbConn.execute(
                sql: "UPDATE worktree SET remote_parent_assigned = 0 WHERE id = ?",
                arguments: [lane.id.uuidString])
        }
        try #require(try await db.worktrees.get(id: lane.id)?.remoteParentAssigned == false)

        _ = try await db.worktrees.moveNestedIntoPlace(of: p.id)

        let moved = try #require(try await db.worktrees.get(id: lane.id))
        #expect(moved.parentWorktreeID == nil)
        #expect(moved.remoteParentAssigned)
    }

    /// `moveMany` refuses an archived parent, so a row whose parent was
    /// archived out from under it moves its nested worktrees to the top
    /// level, as a top-level row does. The row itself is not in the top-level
    /// group, so its place does not exist there, and they go to the end of
    /// it. The archived parent is renumbered with the group but not listed.
    @Test func archivedParentFallsBackToTopLevel() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let t1 = try await makeWT(db, repo: repo, name: "t1")
        let a = try await makeWT(db, repo: repo, name: "a")
        let p = try await makeWT(db, repo: repo, name: "p", parent: a.id)
        let c1 = try await makeWT(db, repo: repo, name: "c1", parent: p.id)
        let c2 = try await makeWT(db, repo: repo, name: "c2", parent: p.id)
        try await db.worktrees.updateStatus(id: a.id, status: .archived)

        let outcomes = try await db.worktrees.moveNestedIntoPlace(of: p.id)

        #expect(try await parentID(db, of: c1.id) == nil)
        #expect(try await parentID(db, of: c2.id) == nil)
        #expect(try await parentID(db, of: p.id) == a.id, "the row itself is left to the archive")
        #expect(try await topLevel(db, repo: repo) == [t1.id, a.id, c1.id, c2.id])
        #expect(outcomes.count == 1)
        let listed = outcomes.first?.entries.map(\.worktreeID)
        #expect(listed == [t1.id, c1.id, c2.id])
        #expect(outcomes.first?.reparented == true)
    }

    // MARK: - Auto-archive on the new parent

    /// The lifecycle's move, with no subscriber: these tests read the
    /// database only.
    private func makeLifecycle(_ db: TBDDatabase) -> WorktreeLifecycle {
        WorktreeLifecycle(db: db, git: GitManager(), hooks: HookResolver(), leftoverTmuxProbe: .absent)
    }

    private func autoArchive(_ db: TBDDatabase, of id: UUID) async throws -> Bool? {
        try #require(try await db.worktrees.get(id: id)).autoArchiveOnMerge
    }

    /// A parent that gains nested worktrees is not auto-archivable, so the
    /// move turns its auto-archive on merge off, as `worktree.moveMany` and
    /// a nested create do.
    @Test func upOneLevelMoveDisarmsArmedGrandparent() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let a = try await makeWT(db, repo: repo, name: "a")
        let p = try await makeWT(db, repo: repo, name: "p", parent: a.id)
        _ = try await makeWT(db, repo: repo, name: "c", parent: p.id)
        try await db.worktrees.setAutoArchiveOnMerge(id: a.id, value: true)

        try await makeLifecycle(db).moveNestedIntoPlace(of: p.id)

        #expect(try await autoArchive(db, of: a.id) == false)
    }

    /// No row joins the parent when the row has no nested worktree to move,
    /// so a parent the user armed stays armed.
    @Test func moveWithNothingToMoveLeavesTheParentArmed() async throws {
        let db = try makeDB()
        let repo = try await makeRepo(db)
        let a = try await makeWT(db, repo: repo, name: "a")
        let p = try await makeWT(db, repo: repo, name: "p", parent: a.id)
        try await db.worktrees.setAutoArchiveOnMerge(id: a.id, value: true)

        try await makeLifecycle(db).moveNestedIntoPlace(of: p.id)

        #expect(try await autoArchive(db, of: a.id) == true)
    }

    // MARK: - Local worktree fixture

    /// A real worktree `parent` of a throwaway repository, with one nested
    /// row `child` under it. The child is a row alone: nothing in these tests
    /// touches its folder.
    private struct LocalFixture {
        let tempDir: URL
        let db: TBDDatabase
        let lifecycle: WorktreeLifecycle
        let router: RPCRouter
        let deltas: NestedMoveDeltas
        let repo: Repo
        let parent: Worktree
        let child: Worktree

        var path: String { parent.localPath }

        func status(of worktree: Worktree) async throws -> WorktreeStatus? {
            try await db.worktrees.get(id: worktree.id)?.status
        }

        func parentID(of worktree: Worktree) async throws -> UUID? {
            try #require(try await db.worktrees.get(id: worktree.id)).parentWorktreeID
        }

        /// An untracked file that is not ignored.
        func writeUntracked(_ name: String) throws {
            try "half a thought\n".write(
                toFile: (path as NSString).appendingPathComponent(name),
                atomically: true, encoding: .utf8)
        }

        func cleanUp() {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    private static func makeLocalFixture() async throws -> LocalFixture {
        let (tempDir, repoDir) = try await createTestRepo()
        let db = try TBDDatabase(inMemory: true)
        let deltas = NestedMoveDeltas()
        let subscriptions = StateSubscriptionManager()
        deltas.record(subscriptions)
        let registry = makeHolderRegistryDouble(launch: FakeHolderLaunch())
        // A global hooks directory that does not exist, so no archive hook
        // resolves.
        var lifecycle = WorktreeLifecycle(
            db: db, git: GitManager(), hooks: HookResolver(
                globalHooksDir: tempDir.appendingPathComponent("no-global-hooks").path),
            subscriptions: subscriptions,
            leftoverTmuxProbe: .absent)
        lifecycle.holderRegistry = registry
        let repo = try await makeTestRepo(db: db, tempDir: tempDir, repoDir: repoDir)
        let parent = try await lifecycle.createWorktree(repoID: repo.id, skipClaude: true)
        let child = try await db.worktrees.create(
            repoID: repo.id, name: "acme-nested", branch: "tbd/acme-nested",
            path: tempDir.appendingPathComponent("acme-nested").path, tmuxServer: "srv",
            parentWorktreeID: parent.id)
        let actuationLog = ActuationLog(path: tempDir
            .appendingPathComponent("actuations", isDirectory: true)
            .appendingPathComponent("actuations.jsonl").path)
        let router = RPCRouter(
            db: db, lifecycle: lifecycle, subscriptions: subscriptions, actuationLog: actuationLog)
        router.holderRegistry = registry
        return LocalFixture(
            tempDir: tempDir, db: db, lifecycle: lifecycle, router: router, deltas: deltas,
            repo: repo, parent: parent, child: child)
    }

    /// Phase 2 runs in a detached task, so an archive sent through the router
    /// is finished once the folder has left its slot. Throws rather than
    /// recording, so a timeout stops the test at its cause.
    private func waitForFolderGone(_ path: String) async throws {
        switch await pollUntilTrue(
            timeout: TestDeadlines.saturatedPass, { !FileManager.default.fileExists(atPath: path) }
        ) {
        case .satisfied: return
        case .cancelled: throw CancellationError()
        case .timedOut: throw NestedArchiveFolderStillPresent(path: path, after: TestDeadlines.saturatedPass)
        }
    }

    // MARK: - Local worktree

    @Test func archiveWithoutFieldStillRefusesActiveChildren() async throws {
        let f = try await Self.makeLocalFixture()
        defer { f.cleanUp() }

        let error = await #expect(throws: WorktreeArchiveError.self) {
            _ = try await f.lifecycle.beginArchiveWorktree(worktreeID: f.parent.id)
        }

        #expect(error?.isHasActiveChildren == true, "unexpected error: \(String(describing: error))")
        #expect(try await f.parentID(of: f.child) == f.parent.id)
        #expect(try await f.status(of: f.parent) == .active)
        #expect(f.deltas.siblingsReordered().isEmpty)
    }

    @Test func archiveWithFieldMovesChildrenAndArchives() async throws {
        let f = try await Self.makeLocalFixture()
        defer { f.cleanUp() }

        _ = try await f.lifecycle.beginArchiveWorktree(worktreeID: f.parent.id, moveNestedUp: true)

        #expect(try await f.parentID(of: f.child) == nil)
        #expect(try await f.status(of: f.parent) == .archived)
        #expect(try await topLevel(f.db, repo: f.repo) == [f.child.id, f.parent.id])
        // The move was broadcast, and before the status flip: the row was
        // still unarchived when its group was read.
        let reordered = f.deltas.siblingsReordered()
        #expect(reordered.count == 1)
        #expect(reordered.first?.entries == [
            WorktreeOrderEntry(worktreeID: f.child.id, parentWorktreeID: nil, sortOrder: 0),
            WorktreeOrderEntry(worktreeID: f.parent.id, parentWorktreeID: nil, sortOrder: 1),
        ])
    }

    @Test func uncommittedRefusalWithFieldMovesNothing() async throws {
        let f = try await Self.makeLocalFixture()
        defer { f.cleanUp() }
        try f.writeUntracked("notes.md")

        let error = await #expect(throws: WorktreeArchiveError.self) {
            _ = try await f.lifecycle.beginArchiveWorktree(worktreeID: f.parent.id, moveNestedUp: true)
        }

        #expect(error?.isUncommittedChanges == true, "unexpected error: \(String(describing: error))")
        #expect(try await f.parentID(of: f.child) == f.parent.id, "a refused archive moved a nested row")
        #expect(try await f.status(of: f.parent) == .active)
        #expect(f.deltas.siblingsReordered().isEmpty)
    }

    /// `WorktreeStore.archive` refuses a row still being created after the
    /// move's turn in the archive, so the move skips such a row itself and
    /// the refusal leaves the nested worktrees where they were.
    @Test func creatingRowRefusalWithFieldMovesNothing() async throws {
        let f = try await Self.makeLocalFixture()
        defer { f.cleanUp() }
        try await f.db.worktrees.updateStatus(id: f.parent.id, status: .creating)

        let error = await #expect(throws: (any Error).self) {
            _ = try await f.lifecycle.beginArchiveWorktree(worktreeID: f.parent.id, moveNestedUp: true)
        }

        #expect(String(describing: error).contains("still being created"),
                "unexpected error: \(String(describing: error))")
        #expect(try await f.parentID(of: f.child) == f.parent.id, "a refused archive moved a nested row")
        #expect(try await f.status(of: f.parent) == .creating)
        #expect(f.deltas.siblingsReordered().isEmpty)
    }

    /// The field travels from the RPC to the lifecycle on the local branch of
    /// `worktree.archive`.
    @Test func rpcFieldMovesChildrenAndArchivesLocalWorktree() async throws {
        let f = try await Self.makeLocalFixture()
        defer { f.cleanUp() }

        let response = await f.router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: f.parent.id, moveNestedUp: true),
            actor: .app))

        #expect(response.success, "the archive was refused: \(response.error ?? "no error")")
        #expect(try await f.parentID(of: f.child) == nil)
        #expect(try await f.status(of: f.parent) == .archived)
        try await waitForFolderGone(f.path)
    }

    // MARK: - Remote lane

    private func archive(
        _ router: RPCRouter, _ worktree: Worktree, moveNestedUp: Bool
    ) async throws -> RPCResponse {
        await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: worktree.id, moveNestedUp: moveNestedUp),
            actor: .app))
    }

    /// A remote lane nested under `lane`, in the fixture's repo.
    private func seedNestedLane(
        _ fixture: RemoteLaneFixture, under lane: Worktree
    ) async throws -> Worktree {
        try await fixture.db.worktrees.createRemote(
            repoID: fixture.repo.id, name: "acme-nested", branch: "acme-nested-branch",
            provider: "fake", sessionID: "sess-nested", parentWorktreeID: lane.id)
    }

    @Test func remoteGuardRefusalWithFieldMovesNothing() async throws {
        let fixture = try await RemoteLaneFixture.make(
            capabilities: ["archive"], tag: "archive-move-nested-guarded")
        defer { fixture.cleanup() }
        let deltas = NestedMoveDeltas()
        deltas.record(fixture.subscriptions)
        let lane = try await fixture.seedLane(agentState: .working)
        let nested = try await seedNestedLane(fixture, under: lane)

        let response = try await archive(fixture.router(), lane, moveNestedUp: true)

        #expect(!response.success)
        #expect(response.errorCode == RPCErrorCode.remoteLaneArchiveGuarded.rawValue)
        #expect(fixture.invoker.calls == [["describe"]], "the archive verb must not run")
        #expect(try await fixture.db.worktrees.get(id: nested.id)?.parentWorktreeID == lane.id,
                "a refused archive moved a nested row")
        #expect(try await fixture.status(of: lane) == .active)
        #expect(deltas.siblingsReordered().isEmpty)
    }

    @Test func remoteArchiveWithFieldMovesChildrenBeforeFiling() async throws {
        let fixture = try await RemoteLaneFixture.make(
            capabilities: ["archive"],
            verbs: [providerOK(#"{"id": "sess-1", "state": "running", "archived": true}"#)],
            tag: "archive-move-nested")
        defer { fixture.cleanup() }
        let deltas = NestedMoveDeltas()
        deltas.record(fixture.subscriptions)
        let lane = try await fixture.seedLane()
        let nested = try await seedNestedLane(fixture, under: lane)

        let response = try await archive(fixture.router(), lane, moveNestedUp: true)

        #expect(response.success, "the archive was refused: \(response.error ?? "no error")")
        #expect(fixture.invoker.calls == [["describe"], ["archive", "sess-1"]])
        #expect(try await fixture.db.worktrees.get(id: nested.id)?.parentWorktreeID == nil)
        #expect(try await fixture.status(of: lane) == .archived)
        // Moved before the row was filed: the lane was still unarchived when
        // its group was read, and the move's delta precedes the archive's.
        let reordered = deltas.siblingsReordered()
        #expect(reordered.count == 1)
        #expect(reordered.first?.entries.map(\.worktreeID) == [nested.id, lane.id])
        let movedAt = try #require(deltas.firstSiblingsReorderedIndex())
        let archivedAt = try #require(deltas.firstArchivedIndex(of: lane.id))
        #expect(movedAt < archivedAt)
    }
}

/// Every delta a `StateSubscriptionManager` broadcasts, in order.
private final class NestedMoveDeltas: @unchecked Sendable {
    private let lock = NSLock()
    private var deltas: [StateDelta] = []

    func record(_ subscriptions: StateSubscriptionManager) {
        subscriptions.addSubscriber { [self] data in
            if let delta = try? JSONDecoder().decode(StateDelta.self, from: data) {
                append(delta)
            }
            return true
        }
    }

    private func append(_ delta: StateDelta) {
        lock.lock(); defer { lock.unlock() }
        deltas.append(delta)
    }

    func all() -> [StateDelta] {
        lock.lock(); defer { lock.unlock() }
        return deltas
    }

    func siblingsReordered() -> [WorktreeSiblingsReorderedDelta] {
        all().compactMap { delta in
            guard case .worktreeSiblingsReordered(let payload) = delta else { return nil }
            return payload
        }
    }

    func firstSiblingsReorderedIndex() -> Int? {
        all().firstIndex { delta in
            guard case .worktreeSiblingsReordered = delta else { return false }
            return true
        }
    }

    func firstArchivedIndex(of worktreeID: UUID) -> Int? {
        all().firstIndex { delta in
            guard case .worktreeArchived(let payload) = delta else { return false }
            return payload.worktreeID == worktreeID
        }
    }
}

private extension WorktreeArchiveError {
    var isHasActiveChildren: Bool {
        if case .hasActiveChildren = self { return true }
        return false
    }

    var isUncommittedChanges: Bool {
        if case .uncommittedChanges = self { return true }
        return false
    }
}

/// The archive's phase 2 never took the folder away. Thrown, so the path and
/// the budget reach the primary failure line.
private struct NestedArchiveFolderStillPresent: Error, CustomStringConvertible {
    let path: String
    let after: Duration
    var description: String {
        "the archived worktree's folder is still at \(path) after waiting \(after)"
    }
}
