import Foundation
import GRDB
import Testing
@testable import TBDDaemonLib
import TBDShared

/// `remote_session.exitedAt`: when TBD first saw a session in process state
/// `exited` (`docs/specs/2026-12-03-remote-session-auto-clear-design.md`).
/// The upsert behind both full snapshots and `events` lines maintains it.
///
/// Tier 1: an in-memory database and literal dates, so every stamp is exact.
@Suite("RemoteSessionStore maintains exitedAt")
struct RemoteSessionExitedAtTests {
    private let provider = "acme"
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let hour: TimeInterval = 60 * 60

    private func at(_ hours: Double) -> Date { t0.addingTimeInterval(hours * hour) }

    private func payload(_ id: String, _ state: RemoteProcessState) -> RemoteSessionPayload {
        RemoteSessionPayload(id: id, state: state)
    }

    private func snapshot(
        _ db: TBDDatabase, _ id: String, _ state: RemoteProcessState, at date: Date
    ) async throws -> SnapshotOutcome {
        try await db.remoteSessions.applySnapshot(
            provider: provider, sessions: [payload(id, state)], now: date)
    }

    private func event(
        _ db: TBDDatabase, _ id: String, _ state: RemoteProcessState, at date: Date
    ) async throws -> SnapshotOutcome {
        try await db.remoteSessions.upsertOne(
            provider: provider, session: payload(id, state), now: date)
    }

    private func exitedAt(_ db: TBDDatabase, _ id: String) async throws -> Date? {
        let row = try await db.remoteSessions.row(provider: provider, sessionID: id)
        return try #require(row, "no mirror row for \(id)").exitedAt
    }

    // MARK: - Full snapshots

    @Test func aRunningSightingLeavesExitedAtNil() async throws {
        let db = try TBDDatabase(inMemory: true)
        _ = try await snapshot(db, "s1", .running, at: at(0))

        #expect(try await exitedAt(db, "s1") == nil)
    }

    @Test func theFirstExitedSightingStampsIt() async throws {
        let db = try TBDDatabase(inMemory: true)
        _ = try await snapshot(db, "s1", .running, at: at(0))
        _ = try await snapshot(db, "s1", .exited, at: at(1))

        #expect(try await exitedAt(db, "s1") == at(1))
    }

    @Test func laterExitedSightingsKeepTheFirstStamp() async throws {
        let db = try TBDDatabase(inMemory: true)
        _ = try await snapshot(db, "s1", .running, at: at(0))
        _ = try await snapshot(db, "s1", .exited, at: at(1))
        _ = try await snapshot(db, "s1", .exited, at: at(5))
        _ = try await snapshot(db, "s1", .exited, at: at(48))

        #expect(try await exitedAt(db, "s1") == at(1))
        let row = try #require(try await db.remoteSessions.row(provider: provider, sessionID: "s1"))
        #expect(row.lastSeen == at(48), "lastSeen did not advance with the sightings")
    }

    /// Every process state other than `exited` clears the stamp, and the next
    /// exited sighting starts a fresh one.
    @Test(arguments: [RemoteProcessState.starting, .running, .unknown])
    func aSightingInAnyOtherStateClearsIt(_ state: RemoteProcessState) async throws {
        let db = try TBDDatabase(inMemory: true)
        _ = try await snapshot(db, "s1", .exited, at: at(0))
        #expect(try await exitedAt(db, "s1") == at(0))

        _ = try await snapshot(db, "s1", state, at: at(2))
        #expect(try await exitedAt(db, "s1") == nil, "a \(state.rawValue) sighting kept exitedAt")

        _ = try await snapshot(db, "s1", .exited, at: at(3))
        #expect(try await exitedAt(db, "s1") == at(3))
    }

    @Test func aFirstSightingThatIsAlreadyExitedIsStampedAtThatSighting() async throws {
        let db = try TBDDatabase(inMemory: true)
        _ = try await snapshot(db, "s1", .exited, at: at(7))

        #expect(try await exitedAt(db, "s1") == at(7))
    }

    /// Absence bookkeeping is not a sighting: a row that drops out of complete
    /// snapshots keeps the stamp it had.
    @Test func goingMissingLeavesTheStampAlone() async throws {
        let db = try TBDDatabase(inMemory: true)
        _ = try await snapshot(db, "s1", .exited, at: at(0))
        _ = try await db.remoteSessions.applySnapshot(provider: provider, sessions: [], now: at(1))
        _ = try await db.remoteSessions.applySnapshot(provider: provider, sessions: [], now: at(2))

        let row = try #require(try await db.remoteSessions.row(provider: provider, sessionID: "s1"))
        #expect(row.gone)
        #expect(row.exitedAt == at(0))
    }

    // MARK: - Events

    @Test func anEventsUpsertMaintainsItTheSameWay() async throws {
        let db = try TBDDatabase(inMemory: true)

        _ = try await event(db, "first-exited", .exited, at: at(0))
        #expect(try await exitedAt(db, "first-exited") == at(0), "first exited event did not stamp")

        _ = try await event(db, "s1", .running, at: at(0))
        #expect(try await exitedAt(db, "s1") == nil)
        _ = try await event(db, "s1", .exited, at: at(1))
        #expect(try await exitedAt(db, "s1") == at(1), "exited event did not stamp")
        _ = try await event(db, "s1", .exited, at: at(4))
        #expect(try await exitedAt(db, "s1") == at(1), "a later exited event moved the stamp")
        _ = try await event(db, "s1", .running, at: at(5))
        #expect(try await exitedAt(db, "s1") == nil, "a running event kept the stamp")
    }

    // MARK: - Change detection

    /// A row that was already exited when the column was added reads NULL; its
    /// next sighting stamps it, and that is a change clients must hear about
    /// even though the payload is identical.
    @Test func stampingARowThatPredatesTheColumnIsAChange() async throws {
        let db = try TBDDatabase(inMemory: true)
        _ = try await snapshot(db, "s1", .exited, at: at(0))
        try await db.writerForTests.write { conn in
            try conn.execute(sql: "UPDATE remote_session SET exitedAt = NULL")
        }

        let outcome = try await snapshot(db, "s1", .exited, at: at(1))

        #expect(outcome.changed, "stamping exitedAt was not reported as a change")
        #expect(try await exitedAt(db, "s1") == at(1))
    }

    /// The other branch: an identical exited sighting of a stamped row changes
    /// nothing, so it broadcasts nothing.
    @Test func anIdenticalExitedSightingOfAStampedRowIsNoChange() async throws {
        let db = try TBDDatabase(inMemory: true)
        _ = try await snapshot(db, "s1", .exited, at: at(0))

        let outcome = try await snapshot(db, "s1", .exited, at: at(1))

        #expect(outcome.changed == false)
        #expect(try await exitedAt(db, "s1") == at(0))
    }

    // MARK: - Migration

    /// A row written before the column existed reads `exitedAt` as NULL after
    /// the migration that adds it, and every other column reads back unchanged.
    @Test func aRowPresentBeforeTheMigrationReadsExitedAtAsNull() throws {
        let queue = try DatabaseQueue()
        let migrator = TBDDatabase.buildMigratorForTests()
        try migrator.migrate(queue, upTo: SchemaBaselineDriftTests.frozenBlockLastIdentifier)

        let seen = Date(timeIntervalSince1970: 1_700_000_000)
        try queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO remote_session
                        (provider, sessionID, payload, state, agentState,
                         firstSeen, lastSeen, missingCount, gone, dismissed)
                    VALUES ('acme', 's1', '{"id":"s1","state":"exited"}', 'exited', 'exited',
                            ?, ?, 0, 0, 0)
                    """,
                arguments: [seen, seen])
        }

        try migrator.migrate(queue, upTo: "20261203203203_add_remote_session_exited_at")

        let isNull = try queue.read { db in
            try Bool.fetchOne(db, sql: "SELECT exitedAt IS NULL FROM remote_session")
        }
        #expect(isNull == true)
        let fetched = try queue.read { db in
            try RemoteSessionRow.filter(Column("sessionID") == "s1").fetchOne(db)
        }
        let row = try #require(fetched, "the row did not read back after the migration")
        #expect(row.exitedAt == nil)
        #expect(row.state == "exited")
        #expect(row.lastSeen == seen)
    }
}
