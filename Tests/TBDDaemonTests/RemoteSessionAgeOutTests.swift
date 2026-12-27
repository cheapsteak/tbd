import Testing
import Foundation
import GRDB
@testable import TBDDaemonLib
@testable import TBDShared
import DaemonTestSupport
import TestSupport

/// `remote.sessions` with `excludeRetired` leaves out `exited` mirror rows
/// that nothing needs: one whose lane is archived at once, one with no lane
/// after the keep interval. Read-side only: the rows stay in the table, and a
/// request without the param still returns them all.
@Suite("remote.sessions retired rows")
struct RemoteSessionAgeOutTests {
    private let provider = "fake"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let keep = RPCRouter.remoteExitedSessionKeepInterval

    private func seed(
        _ db: TBDDatabase, id: String, state: RemoteProcessState = .exited,
        lastSeenAge: TimeInterval, archived: Bool? = nil
    ) async throws {
        _ = try await db.remoteSessions.applySnapshot(
            provider: provider,
            sessions: [RemoteSessionPayload(id: id, state: state, archived: archived)],
            now: now.addingTimeInterval(-lastSeenAge))
    }

    private func ids(_ db: TBDDatabase, at date: Date? = nil) async throws -> Set<String> {
        let rows = try await db.remoteSessions.list(
            exitedLastSeenBefore: (date ?? now).addingTimeInterval(-keep))
        return Set(rows.map(\.sessionID))
    }

    @Test func oldExitedHiddenRecentExitedKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seed(db, id: "old", lastSeenAge: keep + 60)
        try await seed(db, id: "recent", lastSeenAge: keep - 60)
        #expect(try await ids(db) == ["recent"])
        // Non-destructive: both rows are still in the table.
        #expect(try await db.remoteSessions.list().count == 2)
    }

    @Test func boundaryExactlyAtKeepIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seed(db, id: "edge", lastSeenAge: keep)
        try await seed(db, id: "justPast", lastSeenAge: keep + 1)
        #expect(try await ids(db) == ["edge"])
    }

    @Test func nonExitedStatesAreNeverHidden() async throws {
        let db = try TBDDatabase(inMemory: true)
        let ancient = keep * 100
        try await seed(db, id: "run", state: .running, lastSeenAge: ancient)
        try await seed(db, id: "start", state: .starting, lastSeenAge: ancient)
        try await seed(db, id: "unk", state: .unknown, lastSeenAge: ancient)
        try await db.writerForTests.write { conn in
            try conn.execute(sql: "UPDATE remote_session SET state = 'martian' WHERE sessionID = 'unk'")
        }
        #expect(try await ids(db) == ["run", "start", "unk"])
    }

    @Test func goneButNotExitedIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seed(db, id: "g", state: .running, lastSeenAge: keep * 10)
        _ = try await db.remoteSessions.markGone(provider: provider, sessionID: "g")
        #expect(try await ids(db) == ["g"])
    }

    /// A lane bound to `sessionID`, archived when `archived` is true.
    @discardableResult
    private func bindLane(_ db: TBDDatabase, sessionID: String, archived: Bool) async throws -> UUID {
        let repo = try await db.repos.create(
            path: "/tmp/r-\(UUID().uuidString)", displayName: "r", defaultBranch: "main")
        let lane = try await db.worktrees.createRemote(
            repoID: repo.id, name: "lane-\(sessionID)", branch: "b", provider: provider, sessionID: sessionID)
        if archived { try await db.worktrees.archive(id: lane.id) }
        return lane.id
    }

    private func retain(_ db: TBDDatabase, sessionID: String) async throws {
        try await db.retainedTranscripts.insert(
            RetainedTranscript(provider: provider, key: "k-\(sessionID)", bytes: 1, sourceSessionID: sessionID))
    }

    @Test func pinnedProviderArchivedActiveLaneAndRetainedAreKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        let age = keep * 10
        for id in ["pin", "arch", "adopt", "retain", "plain", "notArch"] {
            try await seed(db, id: id, lastSeenAge: age, archived: id == "arch" ? true : (id == "notArch" ? false : nil))
        }
        _ = try await db.remoteSessions.setPinned(provider: provider, sessionID: "pin", pinnedAt: now)
        try await bindLane(db, sessionID: "adopt", archived: false)
        try await retain(db, sessionID: "retain")
        #expect(try await ids(db) == ["pin", "arch", "adopt", "retain"])
    }

    /// No waiting period, and the provider's `archived` flag does not keep it.
    @Test func exitedSessionOfAnArchivedLaneIsOmittedAtOnce() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seed(db, id: "flagged", lastSeenAge: 0, archived: true)
        try await seed(db, id: "unflagged", lastSeenAge: 0)
        try await seed(db, id: "loose", lastSeenAge: 0)
        try await bindLane(db, sessionID: "flagged", archived: true)
        try await bindLane(db, sessionID: "unflagged", archived: true)
        #expect(try await ids(db) == ["loose"])
        #expect(try await db.remoteSessions.list().count == 3)
    }

    @Test func archivedLaneSessionStillNeededIsKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        for id in ["pin", "retain", "plain"] { try await seed(db, id: id, lastSeenAge: keep * 10) }
        for (id, state) in [("run", RemoteProcessState.running), ("start", .starting), ("unk", .unknown)] {
            try await seed(db, id: id, state: state, lastSeenAge: keep * 10)
        }
        for id in ["pin", "retain", "plain", "run", "start", "unk"] {
            try await bindLane(db, sessionID: id, archived: true)
        }
        _ = try await db.remoteSessions.setPinned(provider: provider, sessionID: "pin", pinnedAt: now)
        try await retain(db, sessionID: "retain")
        #expect(try await ids(db) == ["pin", "retain", "run", "start", "unk"])
    }

    @Test func revivingTheLaneBringsTheSessionBack() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seed(db, id: "s", lastSeenAge: keep * 10, archived: true)
        let lane = try await bindLane(db, sessionID: "s", archived: true)
        #expect(try await ids(db).isEmpty)
        try await db.worktrees.revive(id: lane)
        #expect(try await ids(db) == ["s"])
    }

    @Test func hostilePayloadAndTimestampsDoNotThrow() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seed(db, id: "bad", lastSeenAge: keep * 10)
        try await seed(db, id: "fresh", lastSeenAge: 0)
        try await db.writerForTests.write { conn in
            try conn.execute(sql: "UPDATE remote_session SET payload = '{not json' WHERE sessionID = 'bad'")
        }
        // Malformed payload on an old exited row is just "not archived": hidden, no SQL error.
        #expect(try await ids(db) == ["fresh"])
        // A lastSeen in the future is never old.
        #expect(try await ids(db, at: now.addingTimeInterval(-keep * 100)) == ["bad", "fresh"])
    }

    private func withRouter(
        _ db: TBDDatabase, _ body: (RPCRouter) async throws -> Void
    ) async throws {
        try await db.config.setRemoteBackendsEnabled(true)
        let subs = StateSubscriptionManager()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("age-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let registry = dir.appendingPathComponent("agent-providers.json")
        try #"[{"name": "fake", "exec": "/nonexistent"}]"#.write(to: registry, atomically: true, encoding: .utf8)
        let manager = RemoteProviderManager(
            db: db, subscriptions: subs, runner: FakeProviderInvoker(script: []), registryURL: registry)
        try await body(RPCRouter(
            db: db,
            lifecycle: WorktreeLifecycle(
                db: db, git: GitManager(), hooks: HookResolver(), leftoverTmuxProbe: .absent),
            startTime: Date(), subscriptions: subs,
            remoteManager: manager, actuationLog: makeTestActuationLog()))
    }

    private func sessionIDs(_ response: RPCResponse) throws -> Set<String> {
        Set(try response.decodeResult(RemoteSessionsResult.self).sessions.map(\.payload.id))
    }

    @Test func handlerHonorsInjectedClockAndKeepInterval() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seed(db, id: "old", lastSeenAge: 3600)
        try await seed(db, id: "new", lastSeenAge: 60)
        try await withRouter(db) { router in
            let response = try await router.handleRemoteSessions(
                excludeRetired: true, now: now, exitedKeepInterval: 1800)
            #expect(try sessionIDs(response) == ["new"])
        }
    }

    /// Only a caller that asks gets the shorter list: the CLI, the phone
    /// bridge and an older app send no param and need every row.
    @Test func onlyARequestWithTheParamIsTrimmed() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await seed(db, id: "filed", lastSeenAge: 0, archived: true)
        try await seed(db, id: "live", state: .running, lastSeenAge: 0)
        try await bindLane(db, sessionID: "filed", archived: true)
        try await withRouter(db) { router in
            for params in ["{}", #"{"excludeRetired": false}"#, #"{"someLaterKey": 1}"#] {
                let response = await router.handle(RPCRequest(method: RPCMethod.remoteSessions, params: params))
                #expect(try sessionIDs(response) == ["filed", "live"], "params: \(params)")
            }
            let trimmed = await router.handle(try RPCRequest(
                method: RPCMethod.remoteSessions, params: RemoteSessionsParams(excludeRetired: true)))
            #expect(try sessionIDs(trimmed) == ["live"])
            #expect(try sessionIDs(try await router.phoneRemoteSessions()) == ["filed", "live"])
        }
    }
}
