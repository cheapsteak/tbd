import Foundation

// TBD Server's paths. The helper version guard hashes this file, so a change
// here is a change to the helper's contract and needs a `HelperVersion`
// decision (`Tests/TBDServerTests/HelperVersionGuardTests.swift`).

extension KernelPaths {
    /// The helper app bundle's directory name.
    public static let helperBundleName = "TBD Server.app"
    /// The helper's executable, inside `Contents/MacOS`.
    public static let helperExecutableName = "TBDServer"
    /// Directory name, inside the helper dir, holding one directory per launch.
    public static let helperLaunchesDirName = "launches"
    /// Stamp file, inside a version directory, recording when it was last used.
    public static let helperLastUsedName = "last-used"
    /// Lock file, inside the helper dir, serializing version installs and reclaims.
    public static let helperVersionsLockName = "versions.lock"
    /// Prefix of a version directory renamed aside for reclamation.
    public static let helperReclaimPrefix = ".reclaim-"

    /// `<configDir>/helper`. Honors `TBD_HOME`.
    public static func helperDir(environment: [String: String]) -> URL {
        configDir(environment: environment).appendingPathComponent("helper", isDirectory: true)
    }

    /// `<helperDir>/launches`.
    public static func helperLaunchesDir(environment: [String: String]) -> URL {
        helperDir(environment: environment).appendingPathComponent(helperLaunchesDirName, isDirectory: true)
    }

    /// `<helperDir>/<version>`.
    public static func helperVersionDir(version: Int, environment: [String: String]) -> URL {
        helperDir(environment: environment).appendingPathComponent(String(version), isDirectory: true)
    }

    /// `<helperDir>/<version>/TBD Server.app/Contents/MacOS/TBDServer`.
    public static func helperExecutable(version: Int, environment: [String: String]) -> URL {
        helperVersionDir(version: version, environment: environment)
            .appendingPathComponent(helperBundleName, isDirectory: true)
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("MacOS", isDirectory: true)
            .appendingPathComponent(helperExecutableName)
    }

    /// `<helperDir>/<version>/last-used`.
    public static func helperLastUsedStamp(version: Int, environment: [String: String]) -> URL {
        helperVersionDir(version: version, environment: environment).appendingPathComponent(helperLastUsedName)
    }

    /// `<helperDir>/versions.lock`.
    public static func helperVersionsLock(environment: [String: String]) -> URL {
        helperDir(environment: environment).appendingPathComponent(helperVersionsLockName)
    }
}
