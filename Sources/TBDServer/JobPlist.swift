import Darwin
import Foundation
import TBDKernel

/// The one-shot launchd job `--launch` submits: launchd runs `--job` from it,
/// in a coalition of its own.
///
/// It carries the launcher's environment, which can hold tokens, so the file
/// it is written to is private (`LaunchDirectory.fileMode`).
struct JobPlist: Equatable {
    /// What the job takes from the launcher's own process, so the daemon starts
    /// where and as it would have started directly.
    struct ProcessContext: Equatable, Sendable {
        var workingDirectory: String
        var umask: Int
        var softFileLimit: UInt64
        var hardFileLimit: UInt64
    }

    /// `RLIM_INFINITY`, which Swift does not import: `(1 << 63) - 1`.
    static let unlimited = UInt64(Int64.max)

    let label: String
    let programArguments: [String]
    let environment: [String: String]
    let workingDirectory: String
    let umask: Int
    /// nil is `RLIM_INFINITY`: the key is omitted and launchd's own limit applies.
    let softFileLimit: UInt64?
    /// nil is `RLIM_INFINITY`: the key is omitted and launchd's own limit applies.
    let hardFileLimit: UInt64?

    static func make(launchID: UUID, labelPrefix: String, helperExecutable: String, launchDirectory: String,
                     daemonPath: String, logPath: String, launcherEnvironment: [String: String], helperVersion: Int,
                     workingDirectory: String, umask: Int, fileLimits: (soft: UInt64, hard: UInt64)) -> JobPlist {
        // A reason inherited from an earlier direct launch would misreport this
        // one, which is a helper launch.
        var environment = launcherEnvironment
        environment.removeValue(forKey: HelperLaunchEnvironment.fallbackReason)
        environment[HelperLaunchEnvironment.mode] = HelperLaunchEnvironment.helperModeValue
        environment[HelperLaunchEnvironment.helperVersion] = String(helperVersion)
        return JobPlist(
            label: labelPrefix + launchID.uuidString,
            programArguments: [helperExecutable, "--job", launchDirectory, daemonPath, logPath],
            environment: environment,
            workingDirectory: workingDirectory,
            umask: umask,
            softFileLimit: finite(fileLimits.soft),
            hardFileLimit: finite(fileLimits.hard)
        )
    }

    /// The launcher's working directory, umask and open-file limits.
    ///
    /// Reading the umask means setting it, so this briefly changes the
    /// process-wide mask. Call it only from TBD Server's own `main`, before it
    /// starts any other work, never from a test process.
    static func currentProcessContext() -> ProcessContext {
        let currentDirectory = FileManager.default.currentDirectoryPath
        let mask = Darwin.umask(0)
        Darwin.umask(mask)
        var limits = rlimit()
        let haveLimits = getrlimit(RLIMIT_NOFILE, &limits) == 0
        return ProcessContext(
            workingDirectory: currentDirectory.isEmpty ? "/" : currentDirectory,
            umask: Int(mask),
            softFileLimit: haveLimits ? limits.rlim_cur : unlimited,
            hardFileLimit: haveLimits ? limits.rlim_max : unlimited
        )
    }

    func propertyList() -> [String: Any] {
        var plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": programArguments,
            "RunAtLoad": true,
            "KeepAlive": false,
            // When `--job` exits, launchd otherwise kills whatever is left in
            // its process group.
            "AbandonProcessGroup": true,
            "ProcessType": "Interactive",
            "EnvironmentVariables": environment,
            "WorkingDirectory": workingDirectory,
            "Umask": umask,
        ]
        if let softFileLimit {
            plist["SoftResourceLimits"] = ["NumberOfFiles": Int(softFileLimit)]
        }
        if let hardFileLimit {
            plist["HardResourceLimits"] = ["NumberOfFiles": Int(hardFileLimit)]
        }
        return plist
    }

    func xmlData() throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: propertyList(), format: .xml, options: 0)
    }

    /// A limit launchd can be given, or nil for `RLIM_INFINITY`. Every finite
    /// limit is below it, so it also fits the plist's signed integer.
    private static func finite(_ limit: UInt64) -> UInt64? {
        limit >= unlimited ? nil : limit
    }
}
