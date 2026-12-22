import Testing
import DaemonTestSupport
import TestSupport
import Foundation
@testable import TBDDaemonLib
@testable import TBDShared

/// Router whose lifecycle and handlers share one StateSubscriptionManager,
/// with every broadcast delta captured in `deltas`. Spawns go through the
/// holder spawn double `holder`, wired into both the router and the lifecycle
/// it copies, so `scratch.create` opens its primary terminal as the daemon
/// does, and every holder teardown is recorded in `holder.abandonments`.
private func makeRouter(
    db: TBDDatabase, holder: FakeHolderLaunch = FakeHolderLaunch()
) -> (router: RPCRouter, deltas: BroadcastDeltas) {
    let deltas = BroadcastDeltas()
    let subs = StateSubscriptionManager()
    subs.addSubscriber { data in
        if let delta = try? JSONDecoder().decode(StateDelta.self, from: data) {
            deltas.append(delta)
        }
        return true
    }
    let registry = makeHolderRegistryDouble(launch: holder)
    var lifecycle = WorktreeLifecycle(
        db: db, git: GitManager(), hooks: HookResolver(),
        leftoverTmuxProbe: .absent)
    lifecycle.holderRegistry = registry
    let router = RPCRouter(
        db: db,
        lifecycle: lifecycle,
        subscriptions: subs, actuationLog: makeTestActuationLog())
    router.holderRegistry = registry
    return (router, deltas)
}

extension TBDHomeSerialized {
@Suite("scratch.archive / scratch.revive RPC")
struct ScratchArchiveReviveRPCTests {
    @Test func archiveFlipsStatusSetsArchivedAtAndLeavesFolder() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, deltas) = makeRouter(db: db)
        let created = await router.handle(try RPCRequest(method: RPCMethod.scratchCreate, params: ScratchCreateParams(name: "to-archive")))
        let wt = try created.decodeResult(Worktree.self)
        #expect(FileManager.default.fileExists(atPath: wt.localPath))

        let archive = await router.handle(try RPCRequest(method: RPCMethod.scratchArchive, params: ScratchArchiveParams(worktreeID: wt.id)))
        #expect(archive.success)

        let reloaded = try await db.worktrees.get(id: wt.id)
        #expect(reloaded?.status == .archived)
        #expect(reloaded?.archivedAt != nil)

        // Folder is left untouched on disk — unlike delete, no Trash move.
        #expect(FileManager.default.fileExists(atPath: wt.localPath))

        let archived = deltas.snapshot().filter {
            if case .worktreeArchived(let d) = $0 { return d.worktreeID == wt.id }
            return false
        }
        #expect(archived.count == 1)
        // The sessions ended with the row, so nothing takes them over.
        let namesASuccessor = archived.contains {
            if case .worktreeArchived(let d) = $0 { return d.successor != nil }
            return false
        }
        #expect(!namesASuccessor)
    }

    @Test func archiveClosesTerminalsAndTabs() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, _) = makeRouter(db: db)
        let created = await router.handle(try RPCRequest(method: RPCMethod.scratchCreate, params: ScratchCreateParams(name: "with-terminal")))
        let wt = try created.decodeResult(Worktree.self)
        // The scratch.create RPC now auto-spawns a default primary agent terminal;
        // clear it so this test controls its own terminal fixture.
        try await db.terminals.deleteForWorktree(worktreeID: wt.id)

        let terminal = try await db.terminals.create(
            worktreeID: wt.id, tmuxWindowID: "@1", tmuxPaneID: "%1")
        try await db.tabs.setLabel(tabID: terminal.id, worktreeID: wt.id, label: "my tab")

        #expect(try await db.terminals.list(worktreeID: wt.id).count == 1)
        #expect(try await db.tabs.listForWorktree(worktreeID: wt.id).count == 1)

        let archive = await router.handle(try RPCRequest(method: RPCMethod.scratchArchive, params: ScratchArchiveParams(worktreeID: wt.id)))
        #expect(archive.success)
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)
        #expect(try await db.tabs.listForWorktree(worktreeID: wt.id).isEmpty)
    }

    @Test func archiveRejectsNonScratchWorktree() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, _) = makeRouter(db: db)
        let repo = try await db.repos.create(path: "/tmp/r-\(UUID().uuidString)", displayName: "r", defaultBranch: "main")
        let wt = try await db.worktrees.create(repoID: repo.id, name: "w", branch: "b",
                                               path: "/tmp/w-\(UUID().uuidString)", tmuxServer: "tbd-x")
        let archive = await router.handle(try RPCRequest(method: RPCMethod.scratchArchive, params: ScratchArchiveParams(worktreeID: wt.id)))
        #expect(!archive.success)
    }

    @Test func reviveHappyPathFlipsBackToActiveAndClearsArchivedAt() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, deltas) = makeRouter(db: db)
        let created = await router.handle(try RPCRequest(method: RPCMethod.scratchCreate, params: ScratchCreateParams(name: "to-revive")))
        let wt = try created.decodeResult(Worktree.self)
        let archive = await router.handle(try RPCRequest(method: RPCMethod.scratchArchive, params: ScratchArchiveParams(worktreeID: wt.id)))
        #expect(archive.success)

        let revive = await router.handle(try RPCRequest(method: RPCMethod.scratchRevive, params: ScratchReviveParams(worktreeID: wt.id)))
        #expect(revive.success)

        let reloaded = try await db.worktrees.get(id: wt.id)
        #expect(reloaded?.status == .active)
        #expect(reloaded?.archivedAt == nil)

        let revived = deltas.snapshot().filter {
            if case .worktreeRevived(let d) = $0 { return d.worktreeID == wt.id }
            return false
        }
        #expect(revived.count == 1)
    }

    @Test func reviveWithMissingFolderReturnsErrorAndDoesNotFlipStatus() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, _) = makeRouter(db: db)
        let created = await router.handle(try RPCRequest(method: RPCMethod.scratchCreate, params: ScratchCreateParams(name: "to-vanish")))
        let wt = try created.decodeResult(Worktree.self)
        let archive = await router.handle(try RPCRequest(method: RPCMethod.scratchArchive, params: ScratchArchiveParams(worktreeID: wt.id)))
        #expect(archive.success)

        // Simulate the folder disappearing out from under the archived row.
        try FileManager.default.removeItem(atPath: wt.localPath)

        let revive = await router.handle(try RPCRequest(method: RPCMethod.scratchRevive, params: ScratchReviveParams(worktreeID: wt.id)))
        #expect(!revive.success)
        #expect(revive.error != nil)

        let reloaded = try await db.worktrees.get(id: wt.id)
        #expect(reloaded?.status == .archived)
    }

    @Test func deleteStillWorksOnAnAlreadyArchivedScratchRow() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, _) = makeRouter(db: db)
        let created = await router.handle(try RPCRequest(method: RPCMethod.scratchCreate, params: ScratchCreateParams(name: "archived-then-deleted")))
        let wt = try created.decodeResult(Worktree.self)
        let archive = await router.handle(try RPCRequest(method: RPCMethod.scratchArchive, params: ScratchArchiveParams(worktreeID: wt.id)))
        #expect(archive.success)
        // Terminals are already gone from the archive step — delete's cleanup
        // loop must be a no-op over zero terminals, not choke.
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)

        let del = await router.handle(try RPCRequest(method: RPCMethod.scratchDelete, params: ScratchDeleteParams(worktreeID: wt.id)))
        #expect(del.success)
        #expect(try await db.worktrees.get(id: wt.id) == nil)
        #expect(!FileManager.default.fileExists(atPath: wt.localPath))  // moved to Trash
    }
}
}

/// Thread-safe collector for broadcast StateDeltas.
private final class BroadcastDeltas: @unchecked Sendable {
    private let lock = NSLock()
    private var deltas: [StateDelta] = []

    func append(_ delta: StateDelta) {
        lock.lock(); defer { lock.unlock() }
        deltas.append(delta)
    }

    func snapshot() -> [StateDelta] {
        lock.lock(); defer { lock.unlock() }
        return deltas
    }
}

extension TBDDatabase {
    /// Makes every write that would leave a `terminal_history` entry marked
    /// with a tmux server fail, and only those, as a full disk or a locked
    /// database would fail it. An unmarked entry, a holder row's among them,
    /// is written as usual, so a test can see whether one was written before
    /// a teardown met the mark it could not write. SQLite aborts the statement
    /// from a trigger, so nothing in the daemon is substituted.
    fileprivate func failMarkedTerminalHistoryWritesForTests() async throws {
        try await writerForTests.write { db in
            try db.execute(sql: """
                CREATE TRIGGER acme_marked_history_insert_fails BEFORE INSERT ON terminal_history
                WHEN NEW.liveOnTmuxServer IS NOT NULL
                BEGIN SELECT RAISE(ABORT, 'acme marked history write failed'); END;
                CREATE TRIGGER acme_marked_history_update_fails BEFORE UPDATE ON terminal_history
                WHEN NEW.liveOnTmuxServer IS NOT NULL
                BEGIN SELECT RAISE(ABORT, 'acme marked history write failed'); END;
                """)
        }
    }
}

/// `tbd worktree archive <scratch>` used to fail with "Repository not found:
/// <worktree id>": the repo-worktree archive path resolves a repo before doing
/// anything, and a scratch row has none. `worktree.archive` and
/// `worktree.revive` now route a repo-less row to the `scratch.*` body.
/// See `docs/specs/2026-08-20-scratch-archive-routing-design.md`.
extension TBDHomeSerialized {
@Suite("worktree.archive / worktree.revive on a scratch space")
struct WorktreeArchiveScratchRoutingRPCTests {

    private func makeScratch(
        _ router: RPCRouter, name: String
    ) async throws -> Worktree {
        let created = await router.handle(try RPCRequest(
            method: RPCMethod.scratchCreate, params: ScratchCreateParams(name: name)))
        return try created.decodeResult(Worktree.self)
    }

    @Test func archiveSucceedsFlipsStatusAndLeavesFolderOnDisk() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, deltas) = makeRouter(db: db)
        let wt = try await makeScratch(router, name: "wt-archive-me")
        #expect(FileManager.default.fileExists(atPath: wt.localPath))

        let archive = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: wt.id)))
        #expect(archive.success)
        #expect(archive.error == nil)

        let reloaded = try await db.worktrees.get(id: wt.id)
        #expect(reloaded?.status == .archived)
        #expect(reloaded?.archivedAt != nil)
        // Archived, not forgotten and not deleted: the row survives...
        #expect(reloaded != nil)
        // ...and so does the folder. `worktree.archive`'s phase 2 hands the
        // directory to the deletion queue; the scratch path must never do that.
        #expect(FileManager.default.fileExists(atPath: wt.localPath))

        let archived = deltas.snapshot().filter {
            if case .worktreeArchived(let d) = $0 { return d.worktreeID == wt.id }
            return false
        }
        #expect(archived.count == 1)
    }

    @Test func archivedScratchRowAppearsInTheArchivedListing() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, _) = makeRouter(db: db)
        let wt = try await makeScratch(router, name: "wt-archive-listing")

        let archive = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: wt.id)))
        #expect(archive.success)

        let listed = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeList,
            params: WorktreeListParams(status: .archived)))
        let rows = try listed.decodeResult([Worktree].self)
        #expect(rows.contains { $0.id == wt.id })
    }

    @Test func reviveBringsTheArchivedScratchRowBackAndReturnsTheRow() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, deltas) = makeRouter(db: db)
        let wt = try await makeScratch(router, name: "wt-revive-me")
        #expect(await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: wt.id))).success)

        let revive = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeRevive,
            params: WorktreeReviveParams(worktreeID: wt.id)))
        #expect(revive.success)
        // Both the CLI and the app client decode a `Worktree` from
        // `worktree.revive`'s result, so `.ok()` would break them.
        let returned = try revive.decodeResult(Worktree.self)
        #expect(returned.id == wt.id)
        #expect(returned.status == .active)
        #expect(returned.archivedAt == nil)

        let reloaded = try await db.worktrees.get(id: wt.id)
        #expect(reloaded?.status == .active)
        #expect(reloaded?.archivedAt == nil)

        let revived = deltas.snapshot().filter {
            if case .worktreeRevived(let d) = $0 { return d.worktreeID == wt.id }
            return false
        }
        // Exactly one: the helper broadcasts, and the routed branch returns
        // before the repo path's own broadcast.
        #expect(revived.count == 1)
    }

    @Test func archiveTearsDownTerminalsAndTabs() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, _) = makeRouter(db: db)
        let wt = try await makeScratch(router, name: "wt-archive-terminals")
        // scratch.create auto-spawns a primary agent terminal; clear it so this
        // test owns its fixture.
        try await db.terminals.deleteForWorktree(worktreeID: wt.id)
        let terminal = try await db.terminals.create(
            worktreeID: wt.id, tmuxWindowID: "@1", tmuxPaneID: "%1")
        try await db.tabs.setLabel(tabID: terminal.id, worktreeID: wt.id, label: "my tab")

        #expect(await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: wt.id))).success)
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)
        #expect(try await db.tabs.listForWorktree(worktreeID: wt.id).isEmpty)
    }

    /// A scratch space whose terminals are, in list order, a Claude holder
    /// row and then a live Claude tmux row on the space's own tmux server.
    /// The terminal list orders by `createdAt` and then by id, so the holder
    /// row is created first and given the lower id: it is ahead of the tmux
    /// row whether or not the two share a timestamp.
    private func scratchWithHolderAheadOfTmuxRow(
        _ router: RPCRouter, db: TBDDatabase, name: String
    ) async throws -> (wt: Worktree, holderRow: TBDShared.Terminal, tmuxRow: TBDShared.Terminal) {
        let wt = try await makeScratch(router, name: name)
        // scratch.create opens a primary terminal; clear it so the test owns
        // the scratch space's rows.
        try await db.terminals.deleteForWorktree(worktreeID: wt.id)
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        // Pids above macOS's PID_MAX (99,999). The spawn double's teardown
        // signals nothing in any case.
        let holderRow = try await db.terminals.create(
            id: ids[0], worktreeID: wt.id, tmuxWindowID: "", tmuxPaneID: "",
            label: TerminalLabel.claudeCode, claudeSessionID: "sess-acme-scratch-holder",
            kind: .claude, transport: .holder, holderPID: 100_001, childPID: 100_002)
        let tmuxRow = try await db.terminals.create(
            id: ids[1], worktreeID: wt.id, tmuxWindowID: "@1", tmuxPaneID: "%1",
            label: TerminalLabel.claudeCode, claudeSessionID: "sess-acme-scratch",
            kind: .claude, transport: .tmux)
        let listed = try await db.terminals.list(worktreeID: wt.id).map(\.id)
        try #require(listed == [holderRow.id, tmuxRow.id],
                     "the holder row is not ahead of the tmux row in the terminal list")
        return (wt, holderRow, tmuxRow)
    }

    /// A scratch archive whose live tmux row's mark cannot be written is
    /// refused before any holder is touched or any row deleted.
    ///
    /// The holder row is ahead of the tmux row in the terminal list, and only
    /// marked history writes fail. So a teardown that went down the list in
    /// order would dispose of the holder and write its unmarked Closed
    /// Terminals entry before it reached the tmux row; closing every tmux row
    /// first does neither. The space stays active, every row stays, the tmux
    /// row among them to guard its session, and nothing is recorded.
    @Test func archiveWhoseTmuxMarkCannotBeWrittenFailsBeforeTouchingAHolder() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let holder = FakeHolderLaunch()
        let (router, deltas) = makeRouter(db: db, holder: holder)
        let (wt, holderRow, tmuxRow) = try await scratchWithHolderAheadOfTmuxRow(
            router, db: db, name: "wt-archive-unmarkable")
        try await db.failMarkedTerminalHistoryWritesForTests()

        let archive = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: wt.id)))

        #expect(!archive.success)
        // The reason in the parentheses is SQLite's, so only the text around
        // it is pinned.
        let error = archive.error ?? ""
        #expect(error.hasPrefix(
            "Tab \(tmuxRow.id) is on tmux, and its session may still be running in tmux server "
                + "\(wt.tmuxServer). The record that keeps a second agent from being started on it "
                + "could not be saved ("),
            "error: \(error)")
        #expect(error.hasSuffix(
            "), so the scratch space was not archived and that tab stays open. Try again."),
            "error: \(error)")

        #expect(holder.abandonments.isEmpty,
                "the archive disposed of a holder before the tmux row it could not close: \(holder.abandonments.map(\.terminalID))")
        let reloaded = try await db.worktrees.get(id: wt.id)
        #expect(reloaded?.status == .active)
        #expect(reloaded?.archivedAt == nil)
        #expect(try await db.terminals.list(worktreeID: wt.id).map(\.id) == [holderRow.id, tmuxRow.id])
        let entries = try await db.terminalHistory.list(worktreeID: wt.id)
        #expect(!entries.contains { $0.id == holderRow.id },
                "the archive wrote the holder row's Closed Terminals entry before the tmux row it could not close")
        #expect(entries.isEmpty)
        #expect(!deltas.snapshot().contains {
            if case .worktreeArchived(let d) = $0 { return d.worktreeID == wt.id }
            return false
        })
    }

    /// The control for the refusal above: with marks writable, the same
    /// scratch space archives, its holder is disposed of, both rows go, and
    /// both get Closed Terminals entries, the tmux row's marked with the
    /// space's tmux server and the holder row's unmarked. So the fixture does
    /// reach the holder teardown and the unmarked entry, and their absence
    /// above is the refusal's doing.
    @Test func archiveWithWritableMarksDisposesTheHolderAndMarksTheTmuxEntry() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let holder = FakeHolderLaunch()
        let (router, _) = makeRouter(db: db, holder: holder)
        let (wt, holderRow, tmuxRow) = try await scratchWithHolderAheadOfTmuxRow(
            router, db: db, name: "wt-archive-markable")

        let archive = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: wt.id)))

        #expect(archive.success, "error: \(archive.error ?? "nil")")
        #expect(try await db.worktrees.get(id: wt.id)?.status == .archived)
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)
        #expect(holder.abandonments.map(\.terminalID) == [holderRow.id])
        let entries = try await db.terminalHistory.list(worktreeID: wt.id)
        let tmuxEntry = try #require(entries.first { $0.id == tmuxRow.id })
        #expect(tmuxEntry.liveOnTmuxServer == wt.tmuxServer)
        let holderEntry = try #require(entries.first { $0.id == holderRow.id })
        #expect(holderEntry.liveOnTmuxServer == nil)
    }

    /// `--force` is accepted and changes nothing on this path. What it governs
    /// on the repo branch is the uncommitted-changes guard and phase 2's hook
    /// skip, and the scratch body deletes no folder and has no phase 2; the
    /// children refusal it does NOT govern is asserted in
    /// `archiveRefusesAScratchSpaceWithAnActiveChild`.
    @Test func forceIsAcceptedAndChangesNothingOnAScratchSpace() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, _) = makeRouter(db: db)
        let wt = try await makeScratch(router, name: "wt-archive-forced")

        let archive = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: wt.id, force: true)))
        #expect(archive.success)
        #expect(try await db.worktrees.get(id: wt.id)?.status == .archived)
        // Still on disk: `force` must never be read as license to remove
        // anything here, which is what phase 2 would have done.
        #expect(FileManager.default.fileExists(atPath: wt.localPath))
    }

    @Test func reviveRefusesWhenTheFolderVanishedAndKeepsTheRowArchived() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, _) = makeRouter(db: db)
        let wt = try await makeScratch(router, name: "wt-revive-vanished")
        #expect(await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: wt.id))).success)
        try FileManager.default.removeItem(atPath: wt.localPath)

        let revive = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeRevive,
            params: WorktreeReviveParams(worktreeID: wt.id)))
        #expect(!revive.success)
        #expect(revive.error?.contains("missing on disk") == true)
        #expect(try await db.worktrees.get(id: wt.id)?.status == .archived)
    }

    /// The false arm of `if existing.isScratch` on the archive door. Driven
    /// through a `.main` row so `beginArchiveWorktree` refuses at its very
    /// first guard: that proves the repo path ran (the scratch body's own
    /// refusal reads "Not a scratch space") while touching no tmux, no git and
    /// no disk, and above all never reaching the detached phase 2 whose
    /// deletion-queue rename would outlive this test's `TBD_HOME` isolation.
    @Test func archiveDoesNotDivertARepoWorktreeIntoTheScratchBody() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, _) = makeRouter(db: db)
        let repo = try await db.repos.create(
            path: "/tmp/r-\(UUID().uuidString)", displayName: "r", defaultBranch: "main")
        let wt = try await db.worktrees.create(
            repoID: repo.id, name: "w", branch: "b",
            path: "/tmp/w-\(UUID().uuidString)", tmuxServer: "tbd-x")
        #expect(!wt.isScratch)
        try await db.worktrees.updateStatus(id: wt.id, status: .main)

        let archive = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: wt.id)))
        #expect(!archive.success)
        #expect(archive.error?.contains("Cannot archive the main branch worktree") == true)
        #expect(archive.error?.contains("Not a scratch space") == false)
    }

    /// The false arm of `if existing.isScratch` on the revive door. An `.active`
    /// repo worktree makes `beginReviveWorktree` refuse at its status guard,
    /// before the repo lookup and before any git work; the scratch body would
    /// have answered "Not a scratch space" instead. Without this, a future
    /// refactor that widened the predicate could route repo worktrees into
    /// `reviveScratchSpace` (flipping a row `.active` with no git worktree
    /// recreated) with the whole suite green.
    @Test func reviveDoesNotDivertARepoWorktreeIntoTheScratchBody() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, _) = makeRouter(db: db)
        let repo = try await db.repos.create(
            path: "/tmp/r-\(UUID().uuidString)", displayName: "r", defaultBranch: "main")
        let wt = try await db.worktrees.create(
            repoID: repo.id, name: "w", branch: "b",
            path: "/tmp/w-\(UUID().uuidString)", tmuxServer: "tbd-x")

        let revive = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeRevive,
            params: WorktreeReviveParams(worktreeID: wt.id)))
        #expect(!revive.success)
        #expect(revive.error?.contains("Worktree is already active") == true)
        #expect(revive.error?.contains("Not a scratch space") == false)
        #expect(revive.error?.contains("Scratch space") == false)
    }

    /// A scratch space can be a parent: `ParentResolver`'s `caller` arm returns
    /// the caller id after rejecting only `.main`/`.archived`, so
    /// `tbd worktree new` run from inside a scratch space sets that row as the
    /// new worktree's parent. Archiving it out from under a live child is the
    /// refusal `assertArchivable` exists for, and the routed path must give it
    /// rather than behaving as though `--force` were always passed.
    @Test func archiveRefusesAScratchSpaceWithAnActiveChild() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, _) = makeRouter(db: db)
        let parent = try await makeScratch(router, name: "wt-scratch-parent")
        let repo = try await db.repos.create(
            path: "/tmp/r-\(UUID().uuidString)", displayName: "r", defaultBranch: "main")
        let child = try await db.worktrees.create(
            repoID: repo.id, name: "child", branch: "b",
            path: "/tmp/w-\(UUID().uuidString)", tmuxServer: "tbd-x",
            parentWorktreeID: parent.id)

        let archive = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: parent.id)))
        #expect(!archive.success)
        #expect(archive.error?.contains("Archive nested worktrees first") == true)
        #expect(try await db.worktrees.get(id: parent.id)?.status == .active)

        // `--force` must NOT bypass it, because it does not bypass it for a
        // repo worktree arriving through this same door either:
        // `handleWorktreeArchive` never passes `force` on as
        // `beginArchiveWorktree`'s own `force`, so that assertion always runs
        // there too. One flag meaning opposite things on the two branches of
        // one RPC is the divergence this asserts against.
        let forced = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: parent.id, force: true)))
        #expect(!forced.success)
        #expect(forced.error?.contains("Archive nested worktrees first") == true)
        #expect(try await db.worktrees.get(id: parent.id)?.status == .active)

        // Once the child is out of the way, the archive goes through.
        try await db.worktrees.archive(id: child.id)
        let after = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: parent.id)))
        #expect(after.success)
        #expect(try await db.worktrees.get(id: parent.id)?.status == .archived)
    }

    /// The scratch body ignores `moveNestedUp`
    /// (docs/specs/2026-12-03-archive-with-nested-worktrees-design.md
    /// "Scope"): a scratch space with an active nested worktree is still
    /// refused, and the nested worktree stays under it.
    @Test func moveNestedUpIsIgnoredOnAScratchSpace() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, deltas) = makeRouter(db: db)
        let parent = try await makeScratch(router, name: "wt-scratch-parent-move")
        let repo = try await db.repos.create(
            path: "/tmp/r-\(UUID().uuidString)", displayName: "r", defaultBranch: "main")
        let child = try await db.worktrees.create(
            repoID: repo.id, name: "child", branch: "b",
            path: "/tmp/w-\(UUID().uuidString)", tmuxServer: "tbd-x",
            parentWorktreeID: parent.id)

        let archive = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: parent.id, moveNestedUp: true)))
        #expect(!archive.success)
        #expect(archive.error?.contains("Archive nested worktrees first") == true)
        #expect(try await db.worktrees.get(id: parent.id)?.status == .active)
        #expect(try await db.worktrees.get(id: child.id)?.parentWorktreeID == parent.id)
        let moves = deltas.snapshot().filter {
            if case .worktreeSiblingsReordered = $0 { return true }
            return false
        }
        #expect(moves.isEmpty)
    }

    /// The refusal reaches the pre-existing `scratch.archive` door too, since
    /// both doors share the body. That door is the GUI's, and it carries no
    /// `force` on the wire at all, which is the other half of why the children
    /// assertion is unconditional rather than `force`-gated.
    @Test func theScratchArchiveDoorRefusesAnActiveChildToo() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, _) = makeRouter(db: db)
        let parent = try await makeScratch(router, name: "wt-scratch-parent-door")
        let repo = try await db.repos.create(
            path: "/tmp/r-\(UUID().uuidString)", displayName: "r", defaultBranch: "main")
        _ = try await db.worktrees.create(
            repoID: repo.id, name: "child", branch: "b",
            path: "/tmp/w-\(UUID().uuidString)", tmuxServer: "tbd-x",
            parentWorktreeID: parent.id)

        let archive = await router.handle(try RPCRequest(
            method: RPCMethod.scratchArchive,
            params: ScratchArchiveParams(worktreeID: parent.id)))
        #expect(!archive.success)
        #expect(archive.error?.contains("Archive nested worktrees first") == true)
        #expect(try await db.worktrees.get(id: parent.id)?.status == .active)
    }

    /// `archivedAt` is the GC grace clock `OrphanProcessCollector` reaps from,
    /// so a retry must not re-stamp it and push the reap of a wedged agent out
    /// by another grace window.
    @Test func archivingAnAlreadyArchivedScratchRowIsAnIdempotentNoOp() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, deltas) = makeRouter(db: db)
        let wt = try await makeScratch(router, name: "wt-archive-twice")
        #expect(await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: wt.id))).success)
        let firstStamp = try await db.worktrees.get(id: wt.id)?.archivedAt
        #expect(firstStamp != nil)

        let again = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: wt.id)))
        #expect(again.success)
        #expect(try await db.worktrees.get(id: wt.id)?.archivedAt == firstStamp)
        // And no second delta for a row every client already filed away.
        let archived = deltas.snapshot().filter {
            if case .worktreeArchived(let d) = $0 { return d.worktreeID == wt.id }
            return false
        }
        #expect(archived.count == 1)
    }

    /// The one refusal that can follow a committed write. Forced deterministically
    /// with a trigger rather than raced: the in-memory store is a single-connection
    /// `DatabaseQueue`, so an AFTER UPDATE trigger that deletes the row as the
    /// status flips reproduces exactly what a concurrent `scratch.delete` would do
    /// between `revive()` and the re-read.
    ///
    /// The property under test is the ORDERING: the re-read sits ahead of the
    /// broadcast, so this failure must not have told every subscriber the revive
    /// happened while telling the caller it did not.
    @Test func reviveRefusesAndBroadcastsNothingIfTheRowVanishesMidWrite() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, deltas) = makeRouter(db: db)
        let wt = try await makeScratch(router, name: "wt-vanish-mid-revive")
        #expect(await router.handle(try RPCRequest(
            method: RPCMethod.worktreeArchive,
            params: WorktreeArchiveParams(worktreeID: wt.id))).success)

        try await db.writerForTests.write { conn in
            try conn.execute(sql: """
                CREATE TRIGGER vanish_on_revive AFTER UPDATE ON worktree
                WHEN new.status = '\(WorktreeStatus.active.rawValue)'
                BEGIN
                    DELETE FROM worktree WHERE id = new.id;
                END;
                """)
        }

        let revive = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeRevive,
            params: WorktreeReviveParams(worktreeID: wt.id)))
        #expect(!revive.success)
        #expect(revive.error?.contains("vanished while reviving") == true)
        #expect(try await db.worktrees.get(id: wt.id) == nil)
        #expect(!deltas.snapshot().contains {
            if case .worktreeRevived(let d) = $0 { return d.worktreeID == wt.id }
            return false
        })
    }

    /// A promoted scratch row is retired, not archived-and-revivable. Promotion
    /// leaves `repoID` NULL, so `isScratch` still holds and only the moved
    /// folder incidentally blocked this before the explicit guard.
    @Test func reviveRefusesAPromotedScratchRow() async throws {
        let (_, cleanup) = isolateTBDHome(); defer { cleanup() }
        let db = try TBDDatabase(inMemory: true)
        let (router, _) = makeRouter(db: db)
        let wt = try await makeScratch(router, name: "wt-promoted")
        // The production retirement path: it archives the scratch row and sets
        // `promotedToRepoID` while leaving `repoID` NULL, which is exactly the
        // shape that keeps `isScratch` true for a row that must not revive.
        let repo = try await db.repos.create(
            path: "/tmp/r-\(UUID().uuidString)", displayName: "r", defaultBranch: "main")
        let main = try await db.worktrees.create(
            repoID: repo.id, name: "main", branch: "main",
            path: "/tmp/main-\(UUID().uuidString)", tmuxServer: "tbd-y", status: .main)
        try await db.worktrees.promoteScratchMigration(
            scratchID: wt.id, mainWorktreeID: main.id, repoID: repo.id, tmuxServer: "tbd-y")
        // Recreate a directory at the stale scratch path, so the fileExists
        // check cannot be what refuses this.
        try FileManager.default.createDirectory(
            atPath: wt.localPath, withIntermediateDirectories: true)

        let revive = await router.handle(try RPCRequest(
            method: RPCMethod.worktreeRevive,
            params: WorktreeReviveParams(worktreeID: wt.id)))
        #expect(!revive.success)
        #expect(revive.error?.contains("promoted") == true)
        #expect(try await db.worktrees.get(id: wt.id)?.status == .archived)
    }
}
}

/// The message that shipped the bug read "Repository not found: <worktree id>":
/// one guard covered two different failures, and the `?? worktreeID` fallback
/// named an object nothing had looked up.
@Suite("WorktreeLifecycleError repo-less rendering")
struct WorktreeLifecycleRepoErrorMessageTests {
    @Test func aRepoLessRowRendersAsSuchAndNamesTheWorktree() {
        let worktreeID = UUID()
        let message = WorktreeLifecycleError.worktreeHasNoRepo(worktreeID).description
        #expect(message.contains(worktreeID.uuidString))
        #expect(message.lowercased().contains("no repository"))
        #expect(!message.contains("Repository not found"))
    }

    @Test func repoNotFoundStillMeansAMissingRepoRow() {
        let repoID = UUID()
        #expect(WorktreeLifecycleError.repoNotFound(repoID).description
            == "Repository not found: \(repoID)")
    }
}
