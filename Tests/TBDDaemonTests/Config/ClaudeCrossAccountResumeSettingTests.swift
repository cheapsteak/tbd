import Foundation
import GRDB
import Testing
import DaemonTestSupport
import TestSupport

@testable import TBDDaemonLib
@testable import TBDShared

/// Schema, resolution and RPC guards for
/// `config.claude_cross_account_resume_enabled`, the setting that decides whether
/// TBD turns off Claude Code's account dialog on the sessions it starts
/// (docs/specs/2026-12-22-claude-account-switch-dialog-design.md). The column
/// carries no SQL default, so NULL ("never chose") stays distinct from an explicit
/// `0` or `1`, and the shipped default lives only in
/// `Config.claudeCrossAccountResumeEnabledDefault`.
@Suite("ClaudeCrossAccountResumeSetting")
struct ClaudeCrossAccountResumeSettingTests {

    /// The newest migration identifier before this setting's file.
    private static let lastIdentifierBeforeTheSetting = "20261210044049_config_claude_skip_permissions_enabled"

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

    @Test func shippedDefaultIsOn() {
        #expect(Config.claudeCrossAccountResumeEnabledDefault == true)
        #expect(Config().claudeCrossAccountResumeEnabled == true)
        #expect(DaemonCapabilitiesResult().claudeCrossAccountResumeEnabled == true)
    }

    @Test func nullBeforeAnyGesture() async throws {
        let db = try TBDDatabase(inMemory: true)
        let record = try #require(try await fetchConfigRecord(db))
        #expect(record.claude_cross_account_resume_enabled == nil,
                "claude_cross_account_resume_enabled grew a DEFAULT clause; remove it.")
        #expect(try await db.config.get().claudeCrossAccountResumeEnabled
            == Config.claudeCrossAccountResumeEnabledDefault)
    }

    /// A row that existed before the migration reads NULL afterwards, not `0`,
    /// and resolves to on. The value written before the migration survives it.
    @Test func rowWrittenBeforeTheMigrationReadsNullAndResolvesOn() throws {
        let queue = try DatabaseQueue()
        let migrator = TBDDatabase.buildMigratorForTests()
        try migrator.migrate(queue, upTo: Self.lastIdentifierBeforeTheSetting)
        try queue.write { db in
            try db.execute(
                sql: "UPDATE config SET auto_trust_worktrees = 0 WHERE id = ?",
                arguments: [ConfigStore.singletonID])
        }
        try migrator.migrate(queue)
        try queue.read { db in
            let row = try #require(try Row.fetchOne(
                db, sql: "SELECT * FROM config WHERE id = ?",
                arguments: [ConfigStore.singletonID]))
            let raw: DatabaseValue = row["claude_cross_account_resume_enabled"]
            #expect(raw.isNull)
            #expect(row["auto_trust_worktrees"] == false)
            let record = try #require(try ConfigRecord.fetchOne(db, key: ConfigStore.singletonID))
            #expect(record.toModel().claudeCrossAccountResumeEnabled == true)
        }
    }

    /// NULL follows a change to the shipped default; an explicit `false`
    /// stays off whatever the default says.
    @Test func explicitFalseSurvivesADefaultChangeWhileNullFollowsIt() async throws {
        let db = try TBDDatabase(inMemory: true)
        let untouched = try #require(try await fetchConfigRecord(db))
        #expect(untouched.toModel(claudeCrossAccountResumeDefault: true).claudeCrossAccountResumeEnabled == true)
        #expect(untouched.toModel(claudeCrossAccountResumeDefault: false).claudeCrossAccountResumeEnabled == false)

        try await db.config.setClaudeCrossAccountResumeEnabled(false)
        let off = try #require(try await fetchConfigRecord(db))
        #expect(off.claude_cross_account_resume_enabled == false)
        #expect(off.toModel(claudeCrossAccountResumeDefault: true).claudeCrossAccountResumeEnabled == false)
        #expect(off.toModel(claudeCrossAccountResumeDefault: false).claudeCrossAccountResumeEnabled == false)
        #expect(try await db.config.get().claudeCrossAccountResumeEnabled == false)
    }

    /// The mirror case: an explicit `true` stays on even if the default turns
    /// off.
    @Test func explicitTrueSurvivesADefaultChange() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await db.config.setClaudeCrossAccountResumeEnabled(true)
        let on = try #require(try await fetchConfigRecord(db))
        #expect(on.claude_cross_account_resume_enabled == true)
        #expect(on.toModel(claudeCrossAccountResumeDefault: false).claudeCrossAccountResumeEnabled == true)
        #expect(try await db.config.get().claudeCrossAccountResumeEnabled == true)
    }

    @Test func modelDecodesWithoutTheKey() throws {
        let json = #"{"primaryAgentPreference":"claude"}"#
        let config = try JSONDecoder().decode(Config.self, from: Data(json.utf8))
        #expect(config.claudeCrossAccountResumeEnabled == Config.claudeCrossAccountResumeEnabledDefault)
    }

    @Test func capabilitiesDecodeWithoutTheKey() throws {
        let json = #"{"controlModeEnabled":false,"controlModeSupported":false}"#
        let caps = try JSONDecoder().decode(DaemonCapabilitiesResult.self, from: Data(json.utf8))
        #expect(caps.claudeCrossAccountResumeEnabled == Config.claudeCrossAccountResumeEnabledDefault)
    }

    @Test(arguments: [true, false])
    func modelAndCapabilitiesRoundTripTheValue(_ value: Bool) throws {
        var config = Config()
        config.claudeCrossAccountResumeEnabled = value
        let decodedConfig = try JSONDecoder().decode(Config.self, from: JSONEncoder().encode(config))
        #expect(decodedConfig.claudeCrossAccountResumeEnabled == value)

        var caps = DaemonCapabilitiesResult()
        caps.claudeCrossAccountResumeEnabled = value
        let decodedCaps = try JSONDecoder().decode(
            DaemonCapabilitiesResult.self, from: JSONEncoder().encode(caps))
        #expect(decodedCaps.claudeCrossAccountResumeEnabled == value)
    }

    @Test func initializerCarriesTheValue() {
        #expect(Config(claudeCrossAccountResumeEnabled: false).claudeCrossAccountResumeEnabled == false)
        #expect(Config(claudeCrossAccountResumeEnabled: true).claudeCrossAccountResumeEnabled == true)
    }

    @Test func methodName() {
        #expect(RPCMethod.configSetClaudeCrossAccountResumeEnabled == "config.setClaudeCrossAccountResumeEnabled")
    }

    /// The setter RPC writes the column, and `daemon.capabilities` and
    /// `config.get` both read it back, off and on.
    @Test(arguments: [false, true])
    func setterRPCWritesTheColumnAndCapabilitiesReportIt(_ value: Bool) async throws {
        let db = try TBDDatabase(inMemory: true)
        let router = makeRouter(db)
        let setRequest = try RPCRequest(
            method: RPCMethod.configSetClaudeCrossAccountResumeEnabled,
            params: ConfigSetClaudeCrossAccountResumeParams(enabled: value))
        let set = await router.handle(setRequest)
        #expect(set.success)

        let capsResponse = await router.handle(RPCRequest(method: RPCMethod.daemonCapabilities))
        let caps = try capsResponse.decodeResult(DaemonCapabilitiesResult.self)
        #expect(caps.claudeCrossAccountResumeEnabled == value)
        #expect(try await db.config.get().claudeCrossAccountResumeEnabled == value)
        let record = try #require(try await fetchConfigRecord(db))
        #expect(record.claude_cross_account_resume_enabled == value)
    }

    /// Both values in sequence on one database: the second write replaces the
    /// first, so a toggle turned off and back on reads on.
    @Test func setterRPCRoundTripsOffThenOn() async throws {
        let db = try TBDDatabase(inMemory: true)
        let router = makeRouter(db)
        for value in [false, true] {
            let setRequest = try RPCRequest(
                method: RPCMethod.configSetClaudeCrossAccountResumeEnabled,
                params: ConfigSetClaudeCrossAccountResumeParams(enabled: value))
            let set = await router.handle(setRequest)
            #expect(set.success)
            let capsResponse = await router.handle(RPCRequest(method: RPCMethod.daemonCapabilities))
            let caps = try capsResponse.decodeResult(DaemonCapabilitiesResult.self)
            #expect(caps.claudeCrossAccountResumeEnabled == value)
        }
    }
}
