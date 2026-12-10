import Foundation
import GRDB
import Testing
import DaemonTestSupport
import TestSupport

@testable import TBDDaemonLib
@testable import TBDShared

/// Schema, resolution and RPC guards for `config.claude_chrome_enabled`, the
/// operator preference that adds `--chrome` to every Claude command TBD
/// builds (docs/specs/2026-12-09-claude-chrome-default-design.md). It ships
/// on, and its column carries no SQL default, so NULL ("never chose") stays
/// distinct from 0 ("off") and 1 ("on").
@Suite("ClaudeChromeFlag")
struct ClaudeChromeFlagTests {

    /// The newest migration identifier before this column's file.
    private static let lastIdentifierBeforeTheColumn = "20261203203203_add_remote_session_exited_at"

    private func fetchConfigRecord(_ db: TBDDatabase) async throws -> ConfigRecord? {
        try await db.writerForTests.read { conn in
            try ConfigRecord.fetchOne(conn, key: ConfigStore.singletonID)
        }
    }

    private func makeRouter(_ db: TBDDatabase) -> RPCRouter {
        RPCRouter(
            db: db,
            lifecycle: WorktreeLifecycle(db: db, git: GitManager(), hooks: HookResolver(), leftoverTmuxProbe: .absent),
            startTime: Date(), actuationLog: makeTestActuationLog())
    }

    // MARK: - The three states

    @Test func shippedDefaultIsOn() {
        #expect(Config.claudeChromeEnabledDefault == true)
        #expect(Config().claudeChromeEnabled == true)
    }

    @Test func nullBeforeAnyGestureResolvesToTheDefault() async throws {
        let db = try TBDDatabase(inMemory: true)
        let record = try #require(try await fetchConfigRecord(db))
        #expect(record.claude_chrome_enabled == nil,
                "claude_chrome_enabled grew a DEFAULT clause; remove it.")
        #expect(try await db.config.get().claudeChromeEnabled == Config.claudeChromeEnabledDefault)
    }

    /// A row that existed before the migration ran reads NULL afterwards —
    /// the migration backfilled nothing — and resolves on.
    @Test func rowWrittenBeforeTheMigrationReadsNullAndResolvesOn() throws {
        let queue = try DatabaseQueue()
        let migrator = TBDDatabase.buildMigratorForTests()
        try migrator.migrate(queue, upTo: Self.lastIdentifierBeforeTheColumn)
        try queue.write { db in
            try db.execute(
                sql: "UPDATE config SET session_restore_enabled = 1 WHERE id = ?",
                arguments: [ConfigStore.singletonID])
        }
        try migrator.migrate(queue)
        try queue.read { db in
            let row = try #require(try Row.fetchOne(
                db, sql: "SELECT * FROM config WHERE id = ?",
                arguments: [ConfigStore.singletonID]))
            let raw: DatabaseValue = row["claude_chrome_enabled"]
            #expect(raw.isNull)
            #expect(row["session_restore_enabled"] == true)
            let record = try #require(try ConfigRecord.fetchOne(db, key: ConfigStore.singletonID))
            #expect(record.toModel().claudeChromeEnabled == true)
        }
    }

    /// NULL follows a change to the shipped default; an explicit `false`
    /// does not.
    @Test func explicitFalseSurvivesADefaultChangeWhileNullFollowsIt() async throws {
        let db = try TBDDatabase(inMemory: true)
        let untouched = try #require(try await fetchConfigRecord(db))
        #expect(untouched.toModel(claudeChromeDefault: true).claudeChromeEnabled == true)
        #expect(untouched.toModel(claudeChromeDefault: false).claudeChromeEnabled == false)

        try await db.config.setClaudeChromeEnabled(false)
        let off = try #require(try await fetchConfigRecord(db))
        #expect(off.claude_chrome_enabled == false)
        #expect(off.toModel(claudeChromeDefault: true).claudeChromeEnabled == false)
        #expect(off.toModel(claudeChromeDefault: false).claudeChromeEnabled == false)
        #expect(try await db.config.get().claudeChromeEnabled == false)
    }

    @Test func explicitTrueSurvivesADefaultChange() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await db.config.setClaudeChromeEnabled(true)
        let on = try #require(try await fetchConfigRecord(db))
        #expect(on.claude_chrome_enabled == true)
        #expect(on.toModel(claudeChromeDefault: false).claudeChromeEnabled == true)
        #expect(try await db.config.get().claudeChromeEnabled == true)
    }

    // MARK: - Codable

    @Test func modelDecodesWithoutTheKey() throws {
        let json = #"{"primaryAgentPreference":"claude"}"#
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        #expect(config.claudeChromeEnabled == Config.claudeChromeEnabledDefault)
    }

    @Test func capabilitiesDecodeWithoutTheKey() throws {
        let json = #"{"controlModeEnabled":false,"controlModeSupported":false}"#
        let caps = try JSONDecoder().decode(DaemonCapabilitiesResult.self, from: Data(json.utf8))
        #expect(caps.claudeChromeEnabled == Config.claudeChromeEnabledDefault)
    }

    /// Off is the value that differs from the default, so it is the one a
    /// dropped key would lose.
    @Test func modelAndCapabilitiesRoundTripOff() throws {
        var config = Config()
        config.claudeChromeEnabled = false
        let decodedConfig = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config))
        #expect(decodedConfig.claudeChromeEnabled == false)

        var caps = DaemonCapabilitiesResult()
        caps.claudeChromeEnabled = false
        let decodedCaps = try JSONDecoder().decode(
            DaemonCapabilitiesResult.self, from: JSONEncoder().encode(caps))
        #expect(decodedCaps.claudeChromeEnabled == false)
    }

    @Test func initializerCarriesTheValue() {
        #expect(Config(claudeChromeEnabled: false).claudeChromeEnabled == false)
        #expect(Config(claudeChromeEnabled: true).claudeChromeEnabled == true)
    }

    // MARK: - RPC

    @Test func methodName() {
        #expect(RPCMethod.configSetClaudeChromeEnabled == "config.setClaudeChromeEnabled")
    }

    @Test func capabilitiesReportOnForAnUntouchedInstall() async throws {
        let db = try TBDDatabase(inMemory: true)
        let router = makeRouter(db)
        let response = await router.handle(RPCRequest(method: RPCMethod.daemonCapabilities))
        let caps = try response.decodeResult(DaemonCapabilitiesResult.self)
        #expect(caps.claudeChromeEnabled == true)
    }

    /// Off first: the default is on, so an on-only pass could not tell a
    /// working setter from one that wrote nothing.
    @Test func setterRPCWritesTheColumnAndCapabilitiesReportIt() async throws {
        let db = try TBDDatabase(inMemory: true)
        let router = makeRouter(db)
        for value in [false, true] {
            let setRequest = try RPCRequest(
                method: RPCMethod.configSetClaudeChromeEnabled,
                params: ConfigSetClaudeChromeEnabledParams(enabled: value))
            let set = await router.handle(setRequest)
            #expect(set.success)
            let capsResponse = await router.handle(RPCRequest(method: RPCMethod.daemonCapabilities))
            let caps = try capsResponse.decodeResult(DaemonCapabilitiesResult.self)
            #expect(caps.claudeChromeEnabled == value)
            #expect(try await db.config.get().claudeChromeEnabled == value)
            let record = try #require(try await fetchConfigRecord(db))
            #expect(record.claude_chrome_enabled == value)
        }
    }
}
