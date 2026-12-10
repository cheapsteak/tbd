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
        switch configRead {
        case .success(let config):
            return ClaudeLaunchSettings(config: config)
        case .failure(let error):
            logger.error("\(context, privacy: .public): could not read config, so this Claude spawn starts with no launch flags (no --dangerously-skip-permissions, no --chrome): \(String(describing: error), privacy: .public)")
            return .failSafe
        }
    }
}
