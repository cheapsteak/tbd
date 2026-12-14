import Darwin
import Foundation
import os

/// `TBD Server --job`: the launchd job's program. It spawns `--serve` in a new
/// session with responsibility disclaimed, then exits at once.
///
/// Exiting at once is the point (spec, "Launch sequence" step 4): a job whose
/// own process keeps running is unloaded with the coalition that bootstrapped
/// it, and its process is SIGTERMed. `--serve` stays in the job's coalition
/// and, disclaimed, is its own responsible process rather than inheriting this
/// one, which is about to exit.
enum JobCommand {
    private static let logger = Logger(subsystem: "com.tbd.server", category: "job")

    /// Exit status: 0 once `--serve` is spawned, 1 when it could not be. A
    /// failure is also written to the launch directory as `error: <reason>`,
    /// so `--launch` learns of it before its deadline.
    static func run(launchDirectory: String, daemonPath: String, logPath: String,
                    helperExecutable: String) -> Int32 {
        let result = HelperSpawn.spawn(
            path: helperExecutable,
            arguments: ["--serve", launchDirectory, daemonPath, logPath],
            environment: ProcessInfo.processInfo.environment,
            outputFD: nil,
            options: HelperSpawn.Options(newSession: true, disclaimResponsibility: true))
        switch result {
        case .success(let pid):
            logger.info("spawned --serve, pid \(pid, privacy: .public)")
            return 0
        case .failure(let failure):
            return fail(failure.reason, launchDirectory: launchDirectory)
        }
    }

    /// Logs `reason`, writes it to the launch directory as `error: <reason>`,
    /// and returns exit status 1.
    static func fail(_ reason: String, launchDirectory: String) -> Int32 {
        logger.error("--job failed: \(reason, privacy: .public)")
        do {
            try LaunchDirectory.writeError(reason, in: URL(fileURLWithPath: launchDirectory, isDirectory: true))
        } catch {
            // `--launch` then reports its own deadline instead.
            logger.error("could not report the failure: \(error.localizedDescription, privacy: .public)")
        }
        return 1
    }
}
