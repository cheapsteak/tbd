import Foundation
import Testing
import TestSupport
@testable import TBDDaemonLib
import TBDShared

/// Thread-safe collector for the sweep's broadcasts.
fileprivate final class RetentionBroadcasts: @unchecked Sendable {
    private let lock = NSLock()
    private var deltas: [StateDelta] = []

    func append(_ delta: StateDelta) {
        lock.lock(); defer { lock.unlock() }
        deltas.append(delta)
    }

    var remoteSessionsChangedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return deltas.filter { if case .remoteSessionsChanged = $0 { return true }; return false }.count
    }
}

/// The `OrphanGC` leg that clears the `remote_session` mirror
/// (`docs/specs/2026-12-03-remote-session-auto-clear-design.md`): it deletes a
/// gone row 7 days after TBD last saw it, and dismisses a still-listed exited
/// row once it has been reported exited for 7 days, measured to its last
/// sighting. Pinned rows and rows with an open lane are exempt from both.
///
/// Tier 2: an in-memory database and a fixed reading of now; every row's dates
/// are written through the store with literal dates. Every base the sweep could
/// walk sits under a fenced scratch root that is never created, and every sweep
/// fails `lsof` on purpose: this leg runs before that gate, so a failing
/// provider confines the sweep to the database-only legs and no other leg runs
/// against the process-wide `TBD_HOME`.
@Suite("OrphanGC clears remote sessions")
struct OrphanGCRemoteSessionRetentionTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
    private let now = OrphanGCRemoteSessionRetentionTests.fixedNow
    private let day: TimeInterval = 24 * 60 * 60
    private let provider = "acme"
    private let home = URL(fileURLWithPath: fencedScratchRoot(prefix: "tbdgcrs"), isDirectory: true)

    private func makeGC(db: TBDDatabase, broadcasts: RetentionBroadcasts = RetentionBroadcasts()) -> OrphanGC {
        let fixed = Self.fixedNow
        let environment = ["TBD_HOME": home.path]
        return OrphanGC(
            db: db, git: GitManager(),
            broadcast: { broadcasts.append($0) },
            liveCWDsProvider: { nil },
            scratchpadBase: home.appendingPathComponent("s", isDirectory: true),
            now: { fixed },
            profileDirBase: home.appendingPathComponent("p", isDirectory: true),
            hangStackBase: home.appendingPathComponent("hs", isDirectory: true),
            processSnapshotProvider: { [] },
            holdersBase: home.appendingPathComponent("h", isDirectory: true),
            attachmentsBase: home.appendingPathComponent("a", isDirectory: true),
            remoteTranscriptsEnvironment: environment,
            reposBase: TBDConstants.reposDir(environment: environment),
            sessionsBase: home.appendingPathComponent("se", isDirectory: true),
            devServersBase: home.appendingPathComponent("d", isDirectory: true),
            retainedTranscriptsBase: TBDConstants.retainedTranscriptsDir(environment: environment),
            scratchSpacesBase: TBDConstants.scratchDir(environment: environment),
            worktreesBase: TBDConstants.worktreesDir(environment: environment))
    }

    // MARK: - Row fixtures

    /// A row the provider stopped listing, last seen `age` before now.
    private func seedGone(
        _ db: TBDDatabase, _ id: String, lastSeenAge age: TimeInterval, dismissed: Bool = false
    ) async throws {
        _ = try await db.remoteSessions.applySnapshot(
            provider: provider, sessions: [RemoteSessionPayload(id: id, state: .running)],
            now: now.addingTimeInterval(-age))
        _ = try await db.remoteSessions.markGone(provider: provider, sessionID: id)
        if dismissed {
            _ = try await db.remoteSessions.dismiss(provider: provider, sessionID: id)
        }
    }

    /// A still-listed row first reported exited `exitedAge` before now and last
    /// seen, still exited, `lastSeenAge` before now.
    private func seedExited(
        _ db: TBDDatabase, _ id: String, exitedAge: TimeInterval, lastSeenAge: TimeInterval
    ) async throws {
        let session = RemoteSessionPayload(id: id, state: .exited)
        _ = try await db.remoteSessions.applySnapshot(
            provider: provider, sessions: [session], now: now.addingTimeInterval(-exitedAge))
        _ = try await db.remoteSessions.upsertOne(
            provider: provider, session: session, now: now.addingTimeInterval(-lastSeenAge))
    }

    private func row(_ db: TBDDatabase, _ id: String) async throws -> RemoteSessionRow? {
        try await db.remoteSessions.row(provider: provider, sessionID: id)
    }

    /// Whether the session still has a mirror row.
    private func exists(_ db: TBDDatabase, _ id: String) async throws -> Bool {
        try await row(db, id) != nil
    }

    /// The row's `dismissed`, or nil when the row is gone from the table.
    private func isDismissed(_ db: TBDDatabase, _ id: String) async throws -> Bool? {
        try await row(db, id)?.dismissed
    }

    private func pin(_ db: TBDDatabase, _ id: String) async throws {
        _ = try await db.remoteSessions.setPinned(
            provider: provider, sessionID: id, pinnedAt: now.addingTimeInterval(-30 * day))
    }

    /// A lane for the session: a `worktree` row naming it, with `status`.
    private func addLane(
        _ db: TBDDatabase, _ id: String, provider laneProvider: String? = nil,
        status: WorktreeStatus
    ) async throws {
        let repo = try await db.repos.create(
            path: "/tmp/acme-\(UUID().uuidString)", displayName: "acme", defaultBranch: "main")
        _ = try await db.worktrees.createRemote(
            repoID: repo.id, name: "acme-lane-\(id)", branch: "acme-branch",
            provider: laneProvider ?? provider, sessionID: id, status: status)
    }

    // MARK: - Rule 1: gone rows

    @Test func aGoneRowLastSeenMoreThanSevenDaysAgoIsDeleted() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedGone(db, "old-gone", lastSeenAge: 8 * day)

        let result = await makeGC(db: db).sweep()

        #expect(try await exists(db, "old-gone") == false, "a gone row 8 days old survived the sweep")
        #expect(result.planned.contains("REAP remote-sessions 1"))
        #expect(result.reaped == 1)
    }

    @Test func aDismissedGoneRowIsDeletedToo() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedGone(db, "old-gone-dismissed", lastSeenAge: 8 * day, dismissed: true)

        _ = await makeGC(db: db).sweep()

        #expect(try await exists(db, "old-gone-dismissed") == false, "a dismissed gone row stayed in the table")
    }

    @Test func aGoneRowInsideTheWindowIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedGone(db, "young-gone", lastSeenAge: 6 * day)

        let result = await makeGC(db: db).sweep()

        #expect(try await exists(db, "young-gone"), "a gone row 6 days old was deleted")
        #expect(result.planned.contains { $0.contains("remote-sessions") } == false)
    }

    /// The rule is strict: a gone row last seen exactly one window ago is not
    /// more than 7 days old, so it stays.
    @Test func aGoneRowExactlyAtTheCutoffIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedGone(db, "cutoff-gone", lastSeenAge: OrphanGC.remoteSessionRetention)

        _ = await makeGC(db: db).sweep()

        #expect(try await exists(db, "cutoff-gone"), "a gone row exactly 7 days old was deleted")
    }

    /// A row that is not gone is never deleted, however long ago it was seen:
    /// a running one, and a dismissed one the provider still lists.
    @Test func aRowThatIsNotGoneIsNeverDeleted() async throws {
        let db = try TBDDatabase(inMemory: true)
        _ = try await db.remoteSessions.applySnapshot(
            provider: provider,
            sessions: [
                RemoteSessionPayload(id: "old-running", state: .running),
                RemoteSessionPayload(id: "old-dismissed", state: .running),
            ],
            now: now.addingTimeInterval(-90 * day))
        _ = try await db.remoteSessions.dismiss(provider: provider, sessionID: "old-dismissed")

        let result = await makeGC(db: db).sweep()

        let running = try #require(try await row(db, "old-running"), "a listed row was deleted")
        #expect(running.dismissed == false)
        #expect(try await exists(db, "old-dismissed"), "a listed dismissed row was deleted")
        #expect(result.planned.contains { $0.contains("remote-sessions") } == false)
    }

    // MARK: - Rule 2: still-listed exited rows

    /// Exited exactly 7 days before its last sighting: the rule is "at least",
    /// so the row is dismissed, and kept in the table as a hidden marker.
    @Test func anExitedRowReportedExitedForSevenDaysIsDismissedNotDeleted() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedExited(db, "long-exited", exitedAge: 8 * day, lastSeenAge: day)

        let result = await makeGC(db: db).sweep()

        let kept = try #require(try await row(db, "long-exited"), "rule 2 deleted the row")
        #expect(kept.dismissed, "a row exited for 7 days was not dismissed")
        #expect(kept.gone == false)
        #expect(result.planned.contains("DISMISS remote-sessions 1"))
        #expect(result.planned.contains { $0.hasPrefix("REAP remote-sessions") } == false)
        #expect(result.reaped == 1)
    }

    @Test func anExitedRowInsideTheWindowIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedExited(db, "recently-exited", exitedAge: 3 * day, lastSeenAge: 0)

        let result = await makeGC(db: db).sweep()

        let kept = try #require(try await row(db, "recently-exited"))
        #expect(kept.dismissed == false, "a row exited for 3 days was dismissed")
        #expect(result.planned.contains { $0.contains("remote-sessions") } == false)
    }

    /// Measured to the last sighting, not the clock: a provider unreachable for
    /// a week left this row last seen 8 days ago, exited for one day before
    /// that. The clock is 9 days past `exitedAt`, and the row is still kept.
    @Test func aRowFromAStaleProviderIsMeasuredToItsLastSighting() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedExited(db, "stale-provider", exitedAge: 9 * day, lastSeenAge: 8 * day)

        let result = await makeGC(db: db).sweep()

        let kept = try #require(try await row(db, "stale-provider"))
        #expect(kept.dismissed == false, "rule 2 measured to the clock instead of the last sighting")
        #expect(result.planned.contains { $0.contains("remote-sessions") } == false)
    }

    /// A row that is not exited is never dismissed: one that was exited for
    /// weeks and is running again, and one that has only ever run.
    @Test func aRowThatIsNotExitedIsNeverDismissed() async throws {
        let db = try TBDDatabase(inMemory: true)
        _ = try await db.remoteSessions.applySnapshot(
            provider: provider,
            sessions: [
                RemoteSessionPayload(id: "restarted", state: .exited),
                RemoteSessionPayload(id: "always-running", state: .running),
            ],
            now: now.addingTimeInterval(-30 * day))
        _ = try await db.remoteSessions.applySnapshot(
            provider: provider,
            sessions: [
                RemoteSessionPayload(id: "restarted", state: .running),
                RemoteSessionPayload(id: "always-running", state: .running),
            ],
            now: now)

        let result = await makeGC(db: db).sweep()

        #expect(try await isDismissed(db, "restarted") == false)
        #expect(try await isDismissed(db, "always-running") == false)
        #expect(result.planned.contains { $0.contains("remote-sessions") } == false)
    }

    /// A row already exited when the column was added reads `exitedAt` NULL
    /// until its next sighting; its 7 days start then, not before.
    @Test func anExitedRowWithNoStampIsNotDismissed() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedExited(db, "unstamped", exitedAge: 30 * day, lastSeenAge: 0)
        try await db.writerForTests.write { conn in
            try conn.execute(sql: "UPDATE remote_session SET exitedAt = NULL")
        }

        _ = await makeGC(db: db).sweep()

        #expect(try await isDismissed(db, "unstamped") == false)
    }

    // MARK: - Exemptions

    @Test func aPinnedGoneRowIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedGone(db, "pinned-gone", lastSeenAge: 8 * day)
        try await pin(db, "pinned-gone")

        _ = await makeGC(db: db).sweep()

        #expect(try await exists(db, "pinned-gone"), "a pinned gone row was deleted")
    }

    @Test func aPinnedExitedRowIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedExited(db, "pinned-exited", exitedAge: 8 * day, lastSeenAge: 0)
        try await pin(db, "pinned-exited")

        _ = await makeGC(db: db).sweep()

        let kept = try #require(try await row(db, "pinned-exited"))
        #expect(kept.dismissed == false, "a pinned exited row was dismissed")
        #expect(kept.pinnedAt != nil, "the sweep dropped a pin")
    }

    @Test func aGoneRowWithAnOpenLaneIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedGone(db, "laned-gone", lastSeenAge: 8 * day)
        try await addLane(db, "laned-gone", status: .active)

        _ = await makeGC(db: db).sweep()

        #expect(try await exists(db, "laned-gone"), "a gone row with an open lane was deleted")
    }

    @Test func anExitedRowWithAnOpenLaneIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedExited(db, "laned-exited", exitedAge: 8 * day, lastSeenAge: 0)
        try await addLane(db, "laned-exited", status: .active)

        _ = await makeGC(db: db).sweep()

        #expect(try await isDismissed(db, "laned-exited") == false,
                "an exited row with an open lane was dismissed")
    }

    /// Once the lane is archived, the row follows the normal rule.
    @Test func aGoneRowWhoseLaneIsArchivedIsDeleted() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedGone(db, "archived-lane-gone", lastSeenAge: 8 * day)
        try await addLane(db, "archived-lane-gone", status: .archived)

        _ = await makeGC(db: db).sweep()

        #expect(try await exists(db, "archived-lane-gone") == false, "an archived lane kept its gone row")
    }

    @Test func anExitedRowWhoseLaneIsArchivedIsDismissed() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedExited(db, "archived-lane-exited", exitedAge: 8 * day, lastSeenAge: 0)
        try await addLane(db, "archived-lane-exited", status: .archived)

        _ = await makeGC(db: db).sweep()

        #expect(try await isDismissed(db, "archived-lane-exited") == true,
                "an archived lane kept its exited row in view")
    }

    /// A lane exempts only the provider session it names: the same session ID
    /// under another provider is a different session.
    @Test func aLaneOnAnotherProviderExemptsNothing() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedGone(db, "shared-id", lastSeenAge: 8 * day)
        try await addLane(db, "shared-id", provider: "acme-other", status: .active)

        _ = await makeGC(db: db).sweep()

        #expect(try await exists(db, "shared-id") == false, "another provider's lane exempted the row")
    }

    // MARK: - Effects

    @Test func aDeletionBroadcastsRemoteSessionsChanged() async throws {
        let db = try TBDDatabase(inMemory: true)
        let broadcasts = RetentionBroadcasts()
        try await seedGone(db, "old-gone", lastSeenAge: 8 * day)

        _ = await makeGC(db: db, broadcasts: broadcasts).sweep()

        #expect(broadcasts.remoteSessionsChangedCount == 1)
    }

    @Test func aDismissalBroadcastsRemoteSessionsChanged() async throws {
        let db = try TBDDatabase(inMemory: true)
        let broadcasts = RetentionBroadcasts()
        try await seedExited(db, "long-exited", exitedAge: 8 * day, lastSeenAge: 0)

        _ = await makeGC(db: db, broadcasts: broadcasts).sweep()

        #expect(broadcasts.remoteSessionsChangedCount == 1)
    }

    /// Rows that every rule leaves alone change nothing, so nothing is
    /// broadcast.
    @Test func noChangeBroadcastsNothing() async throws {
        let db = try TBDDatabase(inMemory: true)
        let broadcasts = RetentionBroadcasts()
        try await seedGone(db, "young-gone", lastSeenAge: 6 * day)
        try await seedExited(db, "recently-exited", exitedAge: 3 * day, lastSeenAge: 0)

        let result = await makeGC(db: db, broadcasts: broadcasts).sweep()

        #expect(broadcasts.remoteSessionsChangedCount == 0)
        #expect(result.reaped == 0)
    }

    /// A dry run counts what each rule would change and changes nothing,
    /// whatever `gcEnabled` says.
    @Test func aDryRunReportsCountsAndChangesNothing() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await db.config.setGCEnabled(false)
        let broadcasts = RetentionBroadcasts()
        try await seedGone(db, "old-gone-1", lastSeenAge: 8 * day)
        try await seedGone(db, "old-gone-2", lastSeenAge: 20 * day, dismissed: true)
        try await seedExited(db, "long-exited", exitedAge: 8 * day, lastSeenAge: 0)

        let result = await makeGC(db: db, broadcasts: broadcasts).sweep(dryRun: true)

        #expect(result.planned.contains("REAP remote-sessions 2"))
        #expect(result.planned.contains("DISMISS remote-sessions 1"))
        #expect(result.reaped == 0)
        #expect(try await exists(db, "old-gone-1"), "a dry run deleted a row")
        #expect(try await exists(db, "old-gone-2"), "a dry run deleted a row")
        #expect(try await isDismissed(db, "long-exited") == false, "a dry run dismissed a row")
        #expect(broadcasts.remoteSessionsChangedCount == 0)
    }

    @Test func withGCDisabledNothingChanges() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await db.config.setGCEnabled(false)
        let broadcasts = RetentionBroadcasts()
        try await seedGone(db, "old-gone", lastSeenAge: 8 * day)
        try await seedExited(db, "long-exited", exitedAge: 8 * day, lastSeenAge: 0)

        let result = await makeGC(db: db, broadcasts: broadcasts).sweep()

        #expect(result.planned == ["gc disabled"])
        #expect(try await exists(db, "old-gone"), "a row was deleted with gcEnabled off")
        #expect(try await isDismissed(db, "long-exited") == false,
                "a row was dismissed with gcEnabled off")
        #expect(broadcasts.remoteSessionsChangedCount == 0)
    }

    /// The leg sits before the `lsof` gate, so an `lsof` outage, which skips
    /// every leg after it, still clears rows — and the result reports it.
    @Test func theLegRunsWhenLsofFails() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedGone(db, "old-gone", lastSeenAge: 8 * day)

        let result = await makeGC(db: db).sweep()

        #expect(result.planned.contains { $0.contains("lsof unavailable") })
        #expect(try await exists(db, "old-gone") == false, "an lsof outage skipped the remote-session leg")
    }

    // MARK: - The store

    /// The count a dry run reports and the rows a real run changes come from
    /// one plan, so they agree; a second run finds nothing left to do.
    @Test func countRetentionMatchesWhatApplyRetentionChanges() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seedGone(db, "old-gone", lastSeenAge: 8 * day)
        try await seedGone(db, "young-gone", lastSeenAge: 6 * day)
        try await seedExited(db, "long-exited", exitedAge: 10 * day, lastSeenAge: 0)
        try await seedExited(db, "recently-exited", exitedAge: day, lastSeenAge: 0)
        let retention = OrphanGC.remoteSessionRetention

        let counted = try await db.remoteSessions.countRetention(now: now, retention: retention)
        let applied = try await db.remoteSessions.applyRetention(now: now, retention: retention)
        let again = try await db.remoteSessions.applyRetention(now: now, retention: retention)

        #expect(counted == RemoteSessionRetentionOutcome(deleted: 1, dismissed: 1))
        #expect(applied == counted)
        #expect(again == RemoteSessionRetentionOutcome(deleted: 0, dismissed: 0))
    }
}
