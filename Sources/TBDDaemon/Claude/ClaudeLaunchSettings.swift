import Foundation
import TBDShared
import os

private let logger = Logger(subsystem: "com.tbd.daemon", category: "claude-launch")

/// The two operator settings that decide a Claude spawn's launch flags:
/// `--dangerously-skip-permissions` (`Config.claudeSkipPermissionsEnabled`)
/// and `--chrome` (`Config.claudeChromeEnabled`). Every spawn path passes them
/// to `ClaudeSpawnCommandBuilder.build` as `skipPermissions:` and `chrome:`.
///
/// **A spawn that cannot read config adds neither flag** (`failSafe`). A failed
/// read must not start a session in bypass when the operator may have turned
/// bypass off, and without `--chrome` each profile's own "Enabled by default"
/// setting decides, as it does when Chrome is off. Only these two flags fail
/// safe; every other use of the config at a spawn site keeps its own fallback.
///
/// Designs: `docs/specs/2026-12-09-claude-skip-permissions-toggle-design.md`,
/// `docs/specs/2026-12-09-claude-chrome-default-design.md`.
struct ClaudeLaunchSettings: Equatable, Sendable {
    /// Whether both Claude branches carry `--dangerously-skip-permissions`.
    let skipPermissions: Bool
    /// Whether both Claude branches carry `--chrome`.
    let chrome: Bool

    init(skipPermissions: Bool, chrome: Bool) {
        self.skipPermissions = skipPermissions
        self.chrome = chrome
    }

    /// The operator's settings, as `config` resolves them.
    init(config: Config) {
        self.init(
            skipPermissions: config.claudeSkipPermissionsEnabled,
            chrome: config.claudeChromeEnabled)
    }

    /// What a spawn starts with when it cannot read config: no launch flag.
    static let failSafe = ClaudeLaunchSettings(skipPermissions: false, chrome: false)

    /// The settings a config read gives, without logging a failure: the
    /// operator's when the read succeeded, `failSafe` when it failed.
    ///
    /// For a path that composes its Claude command before it knows whether it
    /// launches it. A wake is one: it may adopt a holder that is still running
    /// and launch nothing. Such a path logs the failure with `FailSafeLog`
    /// once it launches. Every other path takes `forSpawn(_:context:)`.
    init(configRead: Result<Config, any Error>) {
        switch configRead {
        case .success(let config):
            self = ClaudeLaunchSettings(config: config)
        case .failure:
            self = .failSafe
        }
    }

    /// The settings a Claude spawn starts with, from its config read: the
    /// operator's when the read succeeded, `failSafe` when it failed.
    ///
    /// A failure is logged here as an error, once per call, prefixed with
    /// `context`: the spawn path and the terminal it starts. Call this only on
    /// a path that builds a Claude command, so that a shell or Codex spawn
    /// never logs it.
    static func forSpawn(
        _ configRead: Result<Config, any Error>, context: String
    ) -> ClaudeLaunchSettings {
        FailSafeLog(configRead, context: context)?.emit()
        return ClaudeLaunchSettings(configRead: configRead)
    }

    /// The error a Claude spawn logs when its config read failed, held as a
    /// value so that a path can log it at the moment it launches rather than
    /// when it composes its command.
    struct FailSafeLog: Equatable, Sendable {
        /// The spawn path and the terminal it starts, which prefix the line.
        let context: String
        /// The failed read's error, described.
        let reason: String

        /// The line a config read calls for: nil when the read succeeded.
        init?(_ configRead: Result<Config, any Error>, context: String) {
            guard case .failure(let error) = configRead else { return nil }
            self.context = context
            self.reason = String(describing: error)
        }

        /// Logs the line as an error.
        func emit() {
            logger.error("\(self.context, privacy: .public): could not read config, so this Claude spawn starts with no launch flags (no --dangerously-skip-permissions, no --chrome): \(self.reason, privacy: .public)")
        }
    }
}
