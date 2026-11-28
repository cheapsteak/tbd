import Foundation
import GRDB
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
