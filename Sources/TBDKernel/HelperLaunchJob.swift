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
    /// The status of a run `SystemLaunchctl` killed at its time limit. A spawn
    /// failure is -1.
    public static let cutOffStatus: Int32 = -2

    public let status: Int32
    public let output: String
    public let errorOutput: String

    public init(status: Int32, output: String, errorOutput: String) {
        self.status = status
        self.output = output
        self.errorOutput = errorOutput
    }

    /// Whether the run was killed at its time limit, its outcome unknown.
    public var wasCutOff: Bool { status == Self.cutOffStatus }
}

/// Seam over `/bin/launchctl` so launch logic runs against a fake in tests.
public protocol LaunchctlRunning: Sendable {
    func run(_ arguments: [String]) async -> LaunchctlResult
}

/// Runs `/bin/launchctl` through `BoundedRun`, so a wedged `launchctl` is
/// killed at `timeout` instead of holding its caller. A run killed at the
/// limit, or because its caller was cancelled, is `cutOffStatus` with
/// "did not finish within <n> seconds" as its error output; a spawn failure is
/// status -1 with the error text.
public struct SystemLaunchctl: LaunchctlRunning {
    public static let executable = "/bin/launchctl"

    let executable: String
    let timeout: Duration
    let clock: any Clock<Duration>

    public init(timeout: Duration, clock: any Clock<Duration> = ContinuousClock()) {
        self.init(executable: Self.executable, timeout: timeout, clock: clock)
    }

    /// Runs `executable` in place of `launchctl`. Only tests pass another.
    init(executable: String, timeout: Duration, clock: any Clock<Duration> = ContinuousClock()) {
        self.executable = executable
        self.timeout = timeout
        self.clock = clock
    }

    public func run(_ arguments: [String]) async -> LaunchctlResult {
        switch await BoundedRun.run(executable: executable, arguments: arguments, limit: timeout, clock: clock) {
        case .exited(let status, let output, let errorOutput):
            return LaunchctlResult(status: status, output: output, errorOutput: errorOutput)
        case .cutOff:
            return LaunchctlResult(status: LaunchctlResult.cutOffStatus, output: "",
                                   errorOutput: "did not finish within \(Self.describe(timeout))")
        case .spawnFailed(let reason):
            return LaunchctlResult(status: -1, output: "", errorOutput: reason)
        }
    }

    /// "2 seconds", or "1.5 seconds" for a limit with a fraction.
    static func describe(_ duration: Duration) -> String {
        let (seconds, attoseconds) = duration.components
        if attoseconds == 0 { return seconds == 1 ? "1 second" : "\(seconds) seconds" }
        let value = Double(seconds) + Double(attoseconds) / 1e18
        return "\(value) seconds"
    }
}
