import Foundation
import GRDB
import Testing
@testable import TBDDaemonLib
@testable import TBDShared

/// `TerminalStore.parkEndedHolderRow` as the holder-exit park calls it
/// (`docs/specs/2026-11-30-holder-exit-park-design.md`): reason `.exited` and
/// the last screen as its snapshot.
///
/// Reconcile's tests (`HolderReconcileInventoryTests`) already pin the write's
/// compare-and-set — a row woken, parked or deleted since the read is refused
/// — and the cleared pids under `.recovery`. These pin what the exit park adds:
/// the snapshot, the reason, and a row whose job pid was never recorded.
///
/// Tier 1: an in-memory database, no process, no clock.
@Suite struct TerminalStoreHolderExitParkTests {

    /// Whole seconds, so the value survives the database's millisecond text
    /// encoding exactly and an equality assertion means what it says.
    private static let parkedAt = Date(timeIntervalSince1970: 1_800_000_000)
    private static let childStartedAt = Date(timeIntervalSince1970: 1_799_990_000)
    private static let childPID: Int32 = 4002

    /// A live Claude holder row whose last report said it was working: the
    /// row the end edge finds.
    private func makeRow(
        childPID: Int32? = TerminalStoreHolderExitParkTests.childPID
    ) async throws -> (TBDDatabase, TBDShared.Terminal) {
        let database = try TBDDatabase(inMemory: true)
        let repo = try await database.repos.create(
            path: "/tmp/exit-park-repo-\(UUID().uuidString)",
            displayName: "ExitPark", defaultBranch: "main")
        let worktree = try await database.worktrees.create(
            repoID: repo.id, name: "exit-park", branch: "exit-park",
            path: "/tmp/exit-park-wt-\(UUID().uuidString)",
            tmuxServer: "tbd-exit-park")
        let created = try await database.terminals.create(
            worktreeID: worktree.id,
            tmuxWindowID: "",
            tmuxPaneID: "",
            label: "claude",
            claudeSessionID: "s-1",
            kind: .claude,
            transport: .holder,
            holderPID: 4001,
            childPID: childPID,
            holderChildStartedAt: Self.childStartedAt)
        try await database.terminals.setActivityState(
            id: created.id, activityState: .working, source: .derived)
        let row = try #require(try await database.terminals.get(id: created.id))
        return (database, row)
    }

    /// The exit park's call, with the row as read as its expected state.
    private func park(
        _ database: TBDDatabase,
        _ row: TBDShared.Terminal,
        snapshot: String? = "LAST SCREEN"
    ) async throws -> Bool {
        try await database.terminals.parkEndedHolderRow(
            id: row.id,
            expectedState: LiveHolderRowSnapshot(terminal: row),
            sessionID: "s-1",
            reason: .exited,
            snapshot: snapshot,
            at: Self.parkedAt)
    }

    @Test func storesTheSnapshotAndReasonExitedAndClearsThePids() async throws {
        let (database, before) = try await makeRow()

        #expect(try await park(database, before))

        let after = try #require(try await database.terminals.get(id: before.id))
        #expect(after.hibernatedAt == Self.parkedAt)
        #expect(after.hibernateReason == .exited)
        #expect(after.suspendedSnapshot == "LAST SCREEN")
        #expect(after.holderPID == nil)
        #expect(after.childPID == nil)
        #expect(after.holderChildStartedAt == nil)
        #expect(after.activityState == .idle)
        #expect(after.claudeSessionID == "s-1", "the park must keep the session it resumes")
        #expect(after.transport == .holder)
    }

    /// A park handed no snapshot keeps the one the row has, as
    /// `setHibernated` does: an unreadable screen costs the new snapshot,
    /// never an old one, and reconcile, which passes none, keeps it too.
    @Test func aNilSnapshotLeavesTheStoredSnapshot() async throws {
        let (database, seeded) = try await makeRow()
        try await database.writerForTests.write { db in
            try db.execute(
                sql: "UPDATE terminal SET suspendedSnapshot = ? WHERE id = ?",
                arguments: ["OLD", seeded.id.uuidString])
        }
        let before = try #require(try await database.terminals.get(id: seeded.id))
        #expect(before.suspendedSnapshot == "OLD")

        #expect(try await park(database, before, snapshot: nil))

        let after = try #require(try await database.terminals.get(id: before.id))
        #expect(after.isParked)
        #expect(after.suspendedSnapshot == "OLD")
    }

    /// A row whose job pid was never recorded — an interrupted wake leaves
    /// one — parks when the row as read names none either: NULL compares
    /// equal to NULL in the expected state.
    @Test func parksARowThatNamesNoChild() async throws {
        let (database, before) = try await makeRow(childPID: nil)
        #expect(before.childPID == nil)

        #expect(try await park(database, before))

        let after = try #require(try await database.terminals.get(id: before.id))
        #expect(after.hibernateReason == .exited)
        #expect(after.holderPID == nil)
    }

    /// A parked session must not take a scheduled resume, so the park cancels
    /// one in the same transaction, as every other park does.
    @Test func cancelsAPendingScheduledResume() async throws {
        let (database, before) = try await makeRow()
        _ = try await database.scheduledResumes.insertPending(ScheduledResume(
            terminalID: before.id, worktreeID: before.worktreeID,
            resetsAt: Self.parkedAt.addingTimeInterval(3600),
            fireAt: Self.parkedAt.addingTimeInterval(3660),
            limitType: "session", rawMessage: "m"))
        #expect(try await database.scheduledResumes.pending(terminalID: before.id) != nil)
        let armed = try #require(try await database.terminals.get(id: before.id))

        #expect(try await park(database, armed))

        #expect(try await database.scheduledResumes.pending(terminalID: before.id) == nil)
        let after = try #require(try await database.terminals.get(id: before.id))
        #expect(after.pendingResumeAt == nil)
    }
}
