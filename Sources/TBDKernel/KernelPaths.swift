import Foundation

/// The three paths the helper programs resolve: the config directory, the
/// holders directory inside it, and the host Claude store. Each honors its
/// environment override. `TBDConstants` forwards its members of the same names
/// here, so the logic exists once.
public enum KernelPaths {
    /// Base config directory resolved from the given environment dictionary.
    /// Honors `TBD_HOME`; falls back to `~/tbd` when the key is absent or empty.
    public static func configDir(environment: [String: String]) -> URL {
        if let override = environment["TBD_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("tbd")
    }

    /// Directory holding one socket and one lock file per live pty holder:
    /// `~/tbd/holders`. Honors TBD_HOME.
    ///
    /// Deliberately shallow and directly under the config dir: every holder
    /// socket path must fit Darwin's ~104-byte `sun_path`, and nesting is the
    /// thing that breaks that budget first. `HolderRendezvous` composes the
    /// per-session names inside it and enforces the budget.
    public static func holdersDir(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        configDir(environment: environment).appendingPathComponent("holders")
    }

    /// The host Claude store — `TBD_CLAUDE_HOST_HOME` when set, `~/.claude`
    /// otherwise — resolved from the given environment dictionary.
    ///
    /// **The single resolution point for that override, package-wide.** It
    /// lives in `TBDKernel` because the peer helper's `ShadowPeerRecordStore`
    /// resolves it, and `TBDConstants` forwards to it for `TBDApp`, which does
    /// not link `TBDDaemonLib`:
    /// `LegacyHookSettingsPath` hand-built `homeDirectoryForCurrentUser/.claude`
    /// for a dialog body, which is display-only today but shows the wrong path
    /// under any override and is the exact shape of the leak
    /// `LegacyHookScanner.globalSettingsPath` had.
    /// `ClaudeProfileConfigDirManager.resolveHostBaseDirectory` delegates here.
    public static func claudeHostHome(environment: [String: String]) -> URL {
        if let override = environment["TBD_CLAUDE_HOST_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
    }
}

// MARK: - TBD Server (the launch helper)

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
