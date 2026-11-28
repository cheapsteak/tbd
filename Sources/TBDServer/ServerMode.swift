import Foundation

/// The command line did not name a mode TBD Server has.
struct ServerUsageError: LocalizedError, Equatable {
    let message: String

    var errorDescription: String? { message }
}

/// What one invocation of TBD Server was asked to do.
///
/// The helper app runs in three roles, selected by the first argument, plus a
/// version query the installer and the release smoke check use. Parsing is the
/// whole of this file: each mode's work lives with the mode, so the grammar can
/// be exercised without running anything.
enum ServerMode: Equatable {
    case launch(daemonPath: String, logPath: String)
    case job(launchDirectory: String, daemonPath: String, logPath: String)
    case serve(launchDirectory: String, daemonPath: String, logPath: String)
    case helperVersion

    static let usage = """
    usage: TBDServer --launch <daemon-path> <log-path>
           TBDServer --job <launch-directory> <daemon-path> <log-path>
           TBDServer --serve <launch-directory> <daemon-path> <log-path>
           TBDServer --helper-version

    """

    static func parse(_ arguments: [String]) throws -> ServerMode {
        guard let flag = arguments.first else {
            throw ServerUsageError(message: "no mode given")
        }
        let rest = Array(arguments.dropFirst())
        switch (flag, rest.count) {
        case ("--launch", 2):
            return .launch(daemonPath: rest[0], logPath: rest[1])
        case ("--job", 3):
            return .job(launchDirectory: rest[0], daemonPath: rest[1], logPath: rest[2])
        case ("--serve", 3):
            return .serve(launchDirectory: rest[0], daemonPath: rest[1], logPath: rest[2])
        case ("--helper-version", 0):
            return .helperVersion
        default:
            throw ServerUsageError(message: "unrecognized arguments for \(flag)")
        }
    }
}
