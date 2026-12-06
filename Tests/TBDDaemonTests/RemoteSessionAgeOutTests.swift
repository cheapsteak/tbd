import Testing
import Foundation
import GRDB
@testable import TBDDaemonLib
@testable import TBDShared
import TestSupport

/// `remote.sessions` leaves out `exited` mirror rows the provider stopped
/// reporting more than the keep interval ago, unless something still needs
/// them. Read-side only: the rows stay in the table.
@Suite("remote.sessions exited age-out")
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

    @Test func pinnedArchivedAdoptedAndRetainedAreKept() async throws {
        let db = try TBDDatabase(inMemory: true)
        let age = keep * 10
        for id in ["pin", "arch", "adopt", "retain", "plain", "notArch"] {
            try await seed(db, id: id, lastSeenAge: age, archived: id == "arch" ? true : (id == "notArch" ? false : nil))
        }
        _ = try await db.remoteSessions.setPinned(provider: provider, sessionID: "pin", pinnedAt: now)
        let repo = try await db.repos.create(
            path: "/tmp/r-\(UUID().uuidString)", displayName: "r", defaultBranch: "main")
        _ = try await db.worktrees.createRemote(
            repoID: repo.id, name: "lane", branch: "b", provider: provider, sessionID: "adopt")
        try await db.retainedTranscripts.insert(
            RetainedTranscript(
                provider: provider, key: "k", bytes: 1, sourceSessionID: "retain"))
        #expect(try await ids(db) == ["pin", "arch", "adopt", "retain"])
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

    @Test func handlerHonorsInjectedClockAndKeepInterval() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await db.config.setRemoteBackendsEnabled(true)
        try await seed(db, id: "old", lastSeenAge: 3600)
        try await seed(db, id: "new", lastSeenAge: 60)
        let subs = StateSubscriptionManager()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("age-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let registry = dir.appendingPathComponent("agent-providers.json")
        try #"[{"name": "fake", "exec": "/nonexistent"}]"#.write(to: registry, atomically: true, encoding: .utf8)
        let manager = RemoteProviderManager(
            db: db, subscriptions: subs, runner: FakeProviderInvoker(script: []), registryURL: registry)
        let router = RPCRouter(
            db: db,
            lifecycle: WorktreeLifecycle(
                db: db, git: GitManager(), tmux: TmuxManager(dryRun: true), hooks: HookResolver()),
            tmux: TmuxManager(dryRun: true), startTime: Date(), subscriptions: subs,
            remoteManager: manager, actuationLog: makeTestActuationLog())
        let response = try await router.handleRemoteSessions(now: now, exitedKeepInterval: 1800)
        let result = try response.decodeResult(RemoteSessionsResult.self)
        #expect(result.sessions.map(\.payload.id) == ["new"])
    }
}
