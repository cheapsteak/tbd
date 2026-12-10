import Foundation
import GRDB
@testable import TBDDaemonLib

// MARK: - An unreadable config row

extension TBDDatabase {
    /// Drops the config table, so every later read of the config row fails,
    /// as a database read that fails does.
    public func makeConfigUnreadable() async throws {
        try await writerForTests.write { conn in
            try conn.execute(sql: "DROP TABLE config")
        }
    }
}
