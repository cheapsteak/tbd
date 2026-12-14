import Foundation
import GRDB
import Testing
import DaemonTestSupport

@testable import TBDDaemonLib
@testable import TBDShared

/// Schema and resolution guards for `config.daemon_launch_helper_enabled`, the
/// default-off soak gate for launching the daemon through the TBD Server
/// helper app. The column carries no SQL default, so NULL ("never chose")
/// stays distinct from 0 ("off").
@Suite("DaemonLaunchHelperFlag")
struct DaemonLaunchHelperFlagTests {

    /// The newest migration identifier before this flag's file.
    private static let lastIdentifierBeforeTheFlag = "20261122144926_repo_registry_remote_hidden"

    private func fetchConfigRecord(_ db: TBDDatabase) async throws -> ConfigRecord? {
        try await db.writerForTests.read { conn in
            try ConfigRecord.fetchOne(conn, key: ConfigStore.singletonID)
        }
    }

    private func writeFlag(_ db: TBDDatabase, _ value: Bool) async throws {
        try await db.writerForTests.write { conn in
            try conn.execute(
                sql: "UPDATE config SET daemon_launch_helper_enabled = ? WHERE id = ?",
                arguments: [value, ConfigStore.singletonID])
        }
    }

    @Test func graduationWaitsForTheOnboardingUI() {
        #expect(Config.daemonLaunchHelperDefault == false, """
            daemon_launch_helper_enabled graduates only once every soak check passes, normal use \
            records no fallback, and the onboarding UI that names TBD Server's grants and opens \
            their System Settings panes has shipped with a spec of its own \
            (docs/specs/2026-11-22-daemon-launch-helper-design.md, "Graduation").
            """)
        #expect(Config().daemonLaunchHelperEnabled == false)
    }

    @Test func nullBeforeAnyGesture() async throws {
        let db = try TBDDatabase(inMemory: true)
        let record = try #require(try await fetchConfigRecord(db))
        #expect(record.daemon_launch_helper_enabled == nil,
                "daemon_launch_helper_enabled grew a DEFAULT clause; remove it.")
        #expect(try await db.config.get().daemonLaunchHelperEnabled == false)
    }

    @Test func rowWrittenBeforeTheMigrationStillReadsNull() throws {
        let queue = try DatabaseQueue()
        let migrator = TBDDatabase.buildMigratorForTests()
        try migrator.migrate(queue, upTo: Self.lastIdentifierBeforeTheFlag)
        try queue.write { db in
            try db.execute(
                sql: "UPDATE config SET queued_prompt_enabled = 1 WHERE id = ?",
                arguments: [ConfigStore.singletonID])
        }
        try migrator.migrate(queue)
        try queue.read { db in
            let row = try #require(try Row.fetchOne(
                db, sql: "SELECT * FROM config WHERE id = ?",
                arguments: [ConfigStore.singletonID]))
            let raw: DatabaseValue = row["daemon_launch_helper_enabled"]
            #expect(raw.isNull)
            #expect(row["queued_prompt_enabled"] == true)
        }
    }

    @Test func explicitFalseSurvivesADefaultFlipWhileNullFollowsIt() async throws {
        let db = try TBDDatabase(inMemory: true)
        let untouched = try #require(try await fetchConfigRecord(db))
        #expect(untouched.toModel(daemonLaunchHelperDefault: false).daemonLaunchHelperEnabled == false)
        #expect(untouched.toModel(daemonLaunchHelperDefault: true).daemonLaunchHelperEnabled == true)
        try await writeFlag(db, false)
        let off = try #require(try await fetchConfigRecord(db))
        #expect(off.daemon_launch_helper_enabled == false)
        #expect(off.toModel(daemonLaunchHelperDefault: true).daemonLaunchHelperEnabled == false)
    }

    @Test func explicitTrueSticks() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await writeFlag(db, true)
        let on = try #require(try await fetchConfigRecord(db))
        #expect(on.daemon_launch_helper_enabled == true)
        #expect(on.toModel(daemonLaunchHelperDefault: false).daemonLaunchHelperEnabled == true)
        #expect(try await db.config.get().daemonLaunchHelperEnabled == true)
    }

    @Test func modelDecodesWithoutTheKey() throws {
        let json = #"{"primaryAgentPreference":"claude"}"#
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        #expect(config.daemonLaunchHelperEnabled == Config.daemonLaunchHelperDefault)
    }

    @Test func modelRoundTripsTheValue() throws {
        var config = Config()
        config.daemonLaunchHelperEnabled = true
        let decoded = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config))
        #expect(decoded.daemonLaunchHelperEnabled == true)
    }

    @Test func theRouterPersistsAnExplicitChoice() async throws {
        let db = try TBDDatabase(inMemory: true)
        let router = RPCRouter(
            db: db,
            lifecycle: WorktreeLifecycle(db: db, git: GitManager(), hooks: HookResolver(), leftoverTmuxProbe: .absent),
            startTime: Date(), actuationLog: makeTestActuationLog())
        #expect(RPCMethod.configSetDaemonLaunchHelperEnabled == "config.setDaemonLaunchHelperEnabled")
        let response = await router.handle(try RPCRequest(
            method: RPCMethod.configSetDaemonLaunchHelperEnabled,
            params: ConfigSetDaemonLaunchHelperEnabledParams(enabled: false)))
        #expect(response.success)
        let record = try #require(try await fetchConfigRecord(db))
        #expect(record.daemon_launch_helper_enabled == false)
        #expect(try await db.config.get().daemonLaunchHelperEnabled == false)
        let on = await router.handle(try RPCRequest(
            method: RPCMethod.configSetDaemonLaunchHelperEnabled,
            params: ConfigSetDaemonLaunchHelperEnabledParams(enabled: true)))
        #expect(on.success)
        #expect(try await db.config.get().daemonLaunchHelperEnabled == true)
    }
}
