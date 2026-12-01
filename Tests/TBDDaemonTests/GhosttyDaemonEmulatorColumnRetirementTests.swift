import DaemonTestSupport
import Foundation
import GRDB
import TBDShared
import Testing
@testable import TBDDaemonLib

/// The daemon emulator soak flag's column, `config.ghostty_daemon_emulator_enabled`,
/// is retired at schema epoch 10: the daemon always runs libghostty-vt,
/// nothing reads or writes the column, and `RetiredColumnReconciler` drops it
/// once the kept rollback bundle no longer uses it. See "Retiring a column" in
/// `Sources/TBDDaemon/Database/CLAUDE.md`.
@Suite struct GhosttyDaemonEmulatorColumnRetirementTests {

    private static let entry = RetiredColumn(
        table: "config", column: "ghostty_daemon_emulator_enabled", epoch: 10)

    @Test func theColumnIsRetiredAtEpochTen() throws {
        #expect(SchemaEpoch.current >= 10)
        let index = try #require(RetiredColumns.all.firstIndex(of: Self.entry))
        // Appended, never inserted: nothing before it was retired later.
        let earlierEntriesAreNoLater = RetiredColumns.all[..<index].allSatisfy { $0.epoch <= Self.entry.epoch }
        #expect(earlierEntriesAreNoLater, "a retirement is appended, never inserted")
        let everyEpochIsReached = RetiredColumns.all.allSatisfy { $0.epoch <= SchemaEpoch.current }
        #expect(everyEpochIsReached, "an entry names an epoch this tree has not reached")
    }

    /// Dropped once the kept bundle was built from a tree that had retired the
    /// column (epoch 10), and kept while the bundle still reads it.
    @Test func theColumnDropsAtEpochTenAndHoldsBelow() {
        #expect(RetiredColumnReconciler.decision(
            for: Self.entry, keptBundle: KeptBundle(path: "/kept/TBD.app", schemaEpoch: 10)) == .drop)
        #expect(RetiredColumnReconciler.decision(
            for: Self.entry, keptBundle: KeptBundle(path: "/kept/TBD.app", schemaEpoch: 9)) == .hold)
        #expect(RetiredColumnReconciler.decision(
            for: Self.entry, keptBundle: KeptBundle(path: "/kept/TBD.app", schemaEpoch: nil)) == .hold)
        #expect(RetiredColumnReconciler.decision(for: Self.entry, keptBundle: nil) == .drop)
    }

    /// A GRDB record writes every property it declares, so a record that
    /// still declared the column would fail every write once it is dropped.
    /// `composer_draft_enabled` is the control: the reflection does see the
    /// record's columns.
    @Test func configRecordNoLongerDeclaresTheColumn() {
        let labels = Mirror(reflecting: ConfigRecord(id: "unstored")).children.compactMap(\.label)
        #expect(labels.contains("composer_draft_enabled"))
        #expect(!labels.contains("ghostty_daemon_emulator_enabled"))
    }

    /// The shared model and the capabilities reply lose the field the column
    /// fed. `composerDraftEnabled` and `sessionRestoreEnabled` are the
    /// controls.
    @Test func theSharedModelsNoLongerCarryTheSetting() {
        let config = Mirror(reflecting: Config()).children.compactMap(\.label)
        #expect(config.contains("composerDraftEnabled"))
        #expect(!config.contains("ghosttyDaemonEmulatorEnabled"))
        let capabilities = Mirror(reflecting: DaemonCapabilitiesResult()).children.compactMap(\.label)
        #expect(capabilities.contains("sessionRestoreEnabled"))
        #expect(!capabilities.contains("ghosttyDaemonEmulatorEnabled"))
    }

    /// The setter is gone from the router: a client built before the
    /// retirement gets an unknown-method error, not a write.
    @Test func theSetterIsAnUnknownMethod() async throws {
        let db = try TBDDatabase(inMemory: true)
        let router = RPCRouter(
            db: db,
            lifecycle: WorktreeLifecycle(
                db: db, git: GitManager(), hooks: HookResolver(),
                leftoverTmuxProbe: .absent),
            startTime: Date(), actuationLog: makeTestActuationLog())
        let response = await router.handle(RPCRequest(
            method: "config.setGhosttyDaemonEmulator", params: #"{"enabled":false}"#))
        #expect(!response.success)
        #expect(response.error == "Unknown method: config.setGhosttyDaemonEmulator")
    }

    /// The config row is written through the record and the store, and read
    /// back, against a schema the column has been dropped from.
    @Test func theConfigRowRoundTripsWithoutTheColumn() async throws {
        let db = try TBDDatabase(inMemory: true)
        let record = try await db.writerForTests.write { conn -> ConfigRecord? in
            try conn.execute(sql: "ALTER TABLE config DROP COLUMN ghostty_daemon_emulator_enabled")
            return try ConfigRecord.fetchOne(conn, key: ConfigStore.singletonID)
        }
        let seeded = try #require(record)
        try await db.writerForTests.write { conn in
            _ = try ConfigRecord.deleteOne(conn, key: ConfigStore.singletonID)
            try seeded.insert(conn)
        }
        try await db.config.setQueuedPrompt(true)

        #expect(try await db.config.get().queuedPromptEnabled)
    }

    /// A daemon built before the retirement still sends
    /// `ghosttyDaemonEmulatorEnabled` in every `Config`. A newer client ignores
    /// the key rather than failing the decode.
    @Test func aConfigThatStillCarriesTheSettingDecodes() throws {
        let data = try JSONEncoder().encode(Config())
        var object = try #require(
            try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["ghosttyDaemonEmulatorEnabled"] = false
        let withSetting = try JSONSerialization.data(withJSONObject: object)

        let expected = try JSONDecoder().decode(Config.self, from: data)
        #expect(try JSONDecoder().decode(Config.self, from: withSetting) == expected)
    }

    /// A daemon built before the retirement still reports the flag in its
    /// capabilities. A newer client ignores it; `holderClaimReconcileEnabled`
    /// shows the rest of the reply still decodes.
    @Test func aCapabilitiesReplyThatStillCarriesTheSettingDecodes() throws {
        let json = #"{"ghosttyDaemonEmulatorEnabled":false,"holderClaimReconcileEnabled":true}"#
        let decoded = try JSONDecoder().decode(DaemonCapabilitiesResult.self, from: Data(json.utf8))
        #expect(decoded.holderClaimReconcileEnabled)
    }
}
