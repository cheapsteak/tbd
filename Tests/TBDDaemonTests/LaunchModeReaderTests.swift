import Foundation
import GRDB
import Testing
import TestSupport
import TBDKernel
@testable import TBDDaemonLib
@testable import TBDShared

@Suite("LaunchModeReader")
struct LaunchModeReaderTests: ~Copyable {
    let root: String
    let home: String

    init() throws {
        root = fencedScratchRoot(prefix: "tbdlm")
        home = root + "/acme home/tbd"
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(atPath: root) }

    private var databasePath: String { TBDConstants.databasePath(environment: ["TBD_HOME": home]) }

    private func setFlag(_ sql: String) throws {
        let queue = try DatabaseQueue(path: databasePath)
        try queue.write { try $0.execute(sql: sql) }
    }

    @Test func noDatabaseReadsDirectAndCreatesNothing() {
        #expect(LaunchModeReader.mode(home: home) == .direct)
        #expect(!FileManager.default.fileExists(atPath: databasePath))
    }

    @Test func aDatabaseWithoutTheColumnReadsDirect() throws {
        let queue = try DatabaseQueue(path: databasePath)
        try queue.write {
            try $0.execute(sql: "CREATE TABLE config (id TEXT PRIMARY KEY)")
            try $0.execute(sql: "INSERT INTO config (id) VALUES ('singleton')")
        }
        #expect(LaunchModeReader.mode(home: home) == .direct)
    }

    @Test func nullReadsDirect() throws {
        _ = try TBDDatabase(path: databasePath)
        try setFlag("UPDATE config SET daemon_launch_helper_enabled = NULL")
        #expect(LaunchModeReader.mode(home: home) == .direct)
    }

    @Test func zeroReadsDirect() throws {
        _ = try TBDDatabase(path: databasePath)
        try setFlag("UPDATE config SET daemon_launch_helper_enabled = 0")
        #expect(LaunchModeReader.mode(home: home) == .direct)
    }

    @Test func oneReadsHelperAtTheBuiltVersion() throws {
        _ = try TBDDatabase(path: databasePath)
        try setFlag("UPDATE config SET daemon_launch_helper_enabled = 1")
        let expected = KernelPaths.helperExecutable(
            version: HelperVersion.current, environment: ["TBD_HOME": home]).path
        #expect(LaunchModeReader.mode(home: home) == .helper(executablePath: expected))
    }

    @Test func aColdWALDatabaseStillReads() throws {
        do {
            let queue = try DatabaseQueue(path: databasePath)
            try queue.writeWithoutTransaction { db in
                try db.execute(sql: "PRAGMA journal_mode = WAL")
                try db.execute(sql: "CREATE TABLE config (id TEXT PRIMARY KEY, daemon_launch_helper_enabled INTEGER)")
                try db.execute(sql: "INSERT INTO config VALUES ('singleton', 1)")
                try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
            }
        }
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: databasePath + suffix)
            #expect(!FileManager.default.fileExists(atPath: databasePath + suffix))
        }
        let expected = KernelPaths.helperExecutable(
            version: HelperVersion.current, environment: ["TBD_HOME": home]).path
        #expect(LaunchModeReader.mode(home: home) == .helper(executablePath: expected))
        for suffix in ["-wal", "-shm"] {
            #expect(!FileManager.default.fileExists(atPath: databasePath + suffix))
        }
    }

    @Test(arguments: [nil, false, true] as [Bool?], [false, true])
    func bothReadersAgree(stored: Bool?, shippedDefault: Bool) {
        var record = ConfigRecord(id: "singleton")
        record.daemon_launch_helper_enabled = stored
        #expect(LaunchModeReader.resolve(stored: stored, shippedDefault: shippedDefault)
            == record.toModel(daemonLaunchHelperDefault: shippedDefault).daemonLaunchHelperEnabled)
    }
}
