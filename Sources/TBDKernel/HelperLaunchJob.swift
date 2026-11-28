import Darwin
import Foundation

/// Names of the one-shot launchd job that starts the daemon through TBD Server.
public enum HelperLaunchJob {
    /// Label prefix of a daemon launch job; the launch's UUID follows.
    public static let daemonLabelPrefix = "com.github.cheapsteak.tbd.daemon."
    /// Label prefix of jobs started by live launchd tests.
    public static let testLabelPrefix = "com.github.cheapsteak.tbd.test."
    public static let jobPlistName = "job.plist"
    public static let pidFileName = "pid"

    /// The launchd domain of a user's GUI session: `gui/<uid>`.
    public static func domain(userID: uid_t) -> String {
        "gui/\(userID)"
    }

    /// The service target of a job: `gui/<uid>/<label>`.
    public static func serviceTarget(label: String, userID: uid_t) -> String {
        "\(domain(userID: userID))/\(label)"
    }
}

/// Environment variables the launch path reads and writes.
public enum HelperLaunchEnvironment {
    public static let mode = "TBD_LAUNCH_MODE"
    public static let helperModeValue = "helper"
    public static let helperVersion = "TBD_HELPER_VERSION"
    public static let fallbackReason = "TBD_LAUNCH_FALLBACK_REASON"
}

public struct LaunchctlResult: Sendable, Equatable {
    public let status: Int32
    public let output: String
    public let errorOutput: String

    public init(status: Int32, output: String, errorOutput: String) {
        self.status = status
        self.output = output
        self.errorOutput = errorOutput
    }
}

/// Seam over `/bin/launchctl` so launch logic runs against a fake in tests.
public protocol LaunchctlRunning: Sendable {
    func run(_ arguments: [String]) async -> LaunchctlResult
}

/// Runs `/bin/launchctl`. A spawn failure is status -1 with the error text.
public struct SystemLaunchctl: LaunchctlRunning {
    public init() {}

    public func run(_ arguments: [String]) async -> LaunchctlResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice

        // Drain both pipes concurrently so a chatty child cannot fill a pipe
        // and stall before it exits.
        let collector = PipeCollector()
        out.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { collector.appendOut(data) }
        }
        err.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil } else { collector.appendErr(data) }
        }

        let spawnError: String? = await withCheckedContinuation { continuation in
            process.terminationHandler = { _ in continuation.resume(returning: nil) }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                continuation.resume(returning: "\(error)")
            }
        }
        out.fileHandleForReading.readabilityHandler = nil
        err.fileHandleForReading.readabilityHandler = nil
        if let spawnError {
            return LaunchctlResult(status: -1, output: "", errorOutput: spawnError)
        }
        // Collect whatever the handlers have not yet seen.
        collector.appendOut((try? out.fileHandleForReading.readToEnd()) ?? Data())
        collector.appendErr((try? err.fileHandleForReading.readToEnd()) ?? Data())
        let status = process.terminationStatus
        let (o, e) = collector.snapshot()
        return LaunchctlResult(
            status: status,
            output: String(decoding: o, as: UTF8.self),
            errorOutput: String(decoding: e, as: UTF8.self)
        )
    }
}

private final class PipeCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()

    func appendOut(_ data: Data) { lock.lock(); out.append(data); lock.unlock() }
    func appendErr(_ data: Data) { lock.lock(); err.append(data); lock.unlock() }
    func snapshot() -> (Data, Data) { lock.lock(); defer { lock.unlock() }; return (out, err) }
}
