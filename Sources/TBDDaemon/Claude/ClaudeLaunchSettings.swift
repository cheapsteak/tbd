import Foundation
import TBDShared
import os

private let logger = Logger(subsystem: "com.tbd.daemon", category: "claude-launch")

/// The operator settings every Claude spawn path applies at launch.
///
/// Two decide launch flags: `--dangerously-skip-permissions`
/// (`Config.claudeSkipPermissionsEnabled`) and `--chrome`
/// (`Config.claudeChromeEnabled`). Every spawn path passes them to
/// `ClaudeSpawnCommandBuilder.build` as `skipPermissions:` and `chrome:`.
///
/// The third decides an environment variable, `accountDialogVariable`
/// (`Config.claudeCrossAccountResumeEnabled`). Every spawn path composes the
/// session's process environment with `processEnvironment(overrides:builder:)`,
/// which adds it.
///
/// **A spawn that cannot read config adds none of them** (`failSafe`). A failed
/// read must not start a session in bypass when the operator may have turned
/// bypass off, nor share a conversation with another account unasked when the
/// operator may have kept the dialog; and without `--chrome` each profile's own
/// "Enabled by default" setting decides, as it does when Chrome is off. Only
/// these settings fail safe; every other use of the config at a spawn site
/// keeps its own fallback.
///
/// Designs: `docs/specs/2026-12-09-claude-skip-permissions-toggle-design.md`,
/// `docs/specs/2026-12-09-claude-chrome-default-design.md`,
/// `docs/specs/2026-12-22-claude-account-switch-dialog-design.md`.
struct ClaudeLaunchSettings: Equatable, Sendable {
    /// Claude Code's own switch for its "This session belongs to another
    /// account" dialog: `1` turns the dialog off.
    static let accountDialogVariable = SpawnBaseEnvironment.claudeAccountDialogVariable

    /// Whether both Claude branches carry `--dangerously-skip-permissions`.
    let skipPermissions: Bool
    /// Whether both Claude branches carry `--chrome`.
    let chrome: Bool
    /// Whether the session's environment turns Claude Code's account dialog
    /// off, so a resume under another account continues without asking, whether
    /// the user or TBD picked that account.
    let crossAccountResume: Bool

    init(skipPermissions: Bool, chrome: Bool, crossAccountResume: Bool) {
        self.skipPermissions = skipPermissions
        self.chrome = chrome
        self.crossAccountResume = crossAccountResume
    }

    /// The operator's settings, as `config` resolves them.
    init(config: Config) {
        self.init(
            skipPermissions: config.claudeSkipPermissionsEnabled,
            chrome: config.claudeChromeEnabled,
            crossAccountResume: config.claudeCrossAccountResumeEnabled)
    }

    /// What a spawn starts with when it cannot read config: no launch flag,
    /// and Claude Code's account dialog left as it is.
    static let failSafe = ClaudeLaunchSettings(
        skipPermissions: false, chrome: false, crossAccountResume: false)

    /// The process environment a Claude spawn runs with, in rising order of
    /// precedence: the variable these settings add, the user's merged env
    /// overrides, then the command builder's auth and routing environment.
    ///
    /// The settings' variable goes underneath, so a user's own override of
    /// `accountDialogVariable`, at any scope, wins over the value TBD adds.
    ///
    /// - Parameter overrides: the free-form overrides, merged across scopes
    ///   (`EnvOverrideResolver.merge`).
    /// - Parameter builder: `ClaudeSpawnCommandBuilder.Result.sensitiveEnv`.
    func processEnvironment(
        overrides: [String: String], builder: [String: String]
    ) -> [String: String] {
        var environment: [String: String] = [:]
        if crossAccountResume { environment[Self.accountDialogVariable] = "1" }
        environment.merge(overrides) { _, user in user }
        environment.merge(builder) { _, built in built }
        return environment
    }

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
            logger.error("\(self.context, privacy: .public): could not read config, so this Claude spawn starts with no launch flags (no --dangerously-skip-permissions, no --chrome) and Claude Code's account dialog left on: \(self.reason, privacy: .public)")
        }
    }
}
