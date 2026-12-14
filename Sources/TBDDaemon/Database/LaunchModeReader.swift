import Foundation
import GRDB
import SQLite3
import TBDKernel
import TBDShared

/// Answers `TBDDaemon --launch-mode --home <home>`: reads the
/// `daemon_launch_helper_enabled` flag read-only from `<home>/state.db`. It
/// never creates a file and never reads the process environment, which a
/// launcher has fenced.
public enum LaunchModeReader {
    /// nil: no file, no column, NULL, or any error.
    public static func storedFlag(databasePath: String) -> Bool? {
        guard FileManager.default.fileExists(atPath: databasePath) else { return nil }
        if let flag = readOnlyFlag(databasePath: databasePath) { return flag }
        // Apple's SQLite refuses a read-only open of a WAL database whose `-shm`
        // is gone, which a daemon that is not running can leave behind. With no
        // `-wal` there are no uncheckpointed writes, so the main file holds the
        // whole state and an `immutable=1` open (read-only, creates nothing) is
        // sound. The flag only matters at the next launch, so a writer starting
        // meanwhile at worst costs a read from just before its write.
        guard !FileManager.default.fileExists(atPath: databasePath + "-wal") else { return nil }
        return immutableFlag(databasePath: databasePath)
    }

    private static func readOnlyFlag(databasePath: String) -> Bool? {
        var configuration = Configuration()
        configuration.readonly = true
        do {
            let queue = try DatabaseQueue(path: databasePath, configuration: configuration)
            return try queue.read { db in
                try Bool.fetchOne(
                    db, sql: "SELECT daemon_launch_helper_enabled FROM config WHERE id = 'singleton'")
            }
        } catch {
            return nil
        }
    }

    /// One read through the SQLite C API, because GRDB does not open URI filenames.
    private static func immutableFlag(databasePath: String) -> Bool? {
        var components = URLComponents()
        components.scheme = "file"
        components.path = databasePath
        components.queryItems = [URLQueryItem(name: "immutable", value: "1")]
        guard let uri = components.string else { return nil }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let handle else {
            sqlite3_close(handle)
            return nil
        }
        defer { sqlite3_close(handle) }
        var statement: OpaquePointer?
        let sql = "SELECT daemon_launch_helper_enabled FROM config WHERE id = 'singleton'"
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, sqlite3_column_type(statement, 0) != SQLITE_NULL else {
            return nil
        }
        return sqlite3_column_int64(statement, 0) != 0
    }

    public static func resolve(
        stored: Bool?, shippedDefault: Bool = Config.daemonLaunchHelperDefault
    ) -> Bool {
        stored ?? shippedDefault
    }

    public static func mode(home: String) -> DaemonLaunchMode {
        let environment = ["TBD_HOME": home]
        let stored = storedFlag(databasePath: TBDConstants.databasePath(environment: environment))
        guard resolve(stored: stored) else { return .direct }
        return .helper(executablePath: KernelPaths.helperExecutable(
            version: HelperVersion.current, environment: environment).path)
    }
}
