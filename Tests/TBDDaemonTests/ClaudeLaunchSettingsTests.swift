import DaemonTestSupport
import Foundation
import Testing
@testable import TBDDaemonLib
import TBDShared

/// The launch settings a Claude spawn takes from its config read: the
/// operator's two settings as read, or neither flag when the read failed.
@Suite("ClaudeLaunchSettings")
struct ClaudeLaunchSettingsTests {
    private struct ConfigUnreadable: Error {}

    /// A read config maps through as the operator set it, each setting on its
    /// own: all four combinations, through both the initializer and `forSpawn`.
    @Test(arguments: [true, false], [true, false])
    func aReadConfigMapsThroughAsSet(_ skipPermissions: Bool, _ chrome: Bool) {
        var config = Config()
        config.claudeSkipPermissionsEnabled = skipPermissions
        config.claudeChromeEnabled = chrome
        let expected = ClaudeLaunchSettings(skipPermissions: skipPermissions, chrome: chrome)

        let fromConfig = ClaudeLaunchSettings(config: config)
        let forSpawn = ClaudeLaunchSettings.forSpawn(.success(config), context: "test")

        #expect(fromConfig == expected)
        #expect(forSpawn == expected)
    }

    /// A failed read yields neither setting, though both shipped defaults are
    /// on: the spawn adds no launch flag it might have been told not to.
    @Test func aFailedReadYieldsNeitherSetting() {
        let settings = ClaudeLaunchSettings.forSpawn(
            .failure(ConfigUnreadable()), context: "test")

        #expect(settings == .failSafe)
        #expect(settings.skipPermissions == false)
        #expect(settings.chrome == false)
    }

    /// `init(configRead:)` resolves a read as `forSpawn` does, without logging:
    /// the operator's settings from a read that succeeded, the fail-safe
    /// settings from one that failed.
    @Test func theNonLoggingInitResolvesAReadAsForSpawnDoes() {
        var config = Config()
        config.claudeSkipPermissionsEnabled = true
        config.claudeChromeEnabled = false

        let fromRead = ClaudeLaunchSettings(configRead: .success(config))
        let fromFailure = ClaudeLaunchSettings(configRead: .failure(ConfigUnreadable()))

        #expect(fromRead == ClaudeLaunchSettings(skipPermissions: true, chrome: false))
        #expect(fromFailure == .failSafe)
    }

    /// A read that succeeded calls for no fail-safe log line. One that failed
    /// calls for a line that carries the spawn's context and the read's error.
    @Test func aFailSafeLogLineExistsOnlyForAFailedRead() throws {
        let afterSuccess = ClaudeLaunchSettings.FailSafeLog(
            .success(Config()), context: "wake: terminal acme")
        let afterFailure = ClaudeLaunchSettings.FailSafeLog(
            .failure(ConfigUnreadable()), context: "wake: terminal acme")

        #expect(afterSuccess == nil)
        let line = try #require(afterFailure)
        #expect(line.context == "wake: terminal acme")
        #expect(line.reason == String(describing: ConfigUnreadable()))
    }

    /// `ConfigStore.getResult()` returns a read that succeeds as the config it
    /// read, and keeps one that fails as a failure, which `forSpawn` turns
    /// into the fail-safe settings.
    @Test func theStoresReadOutcomeDecidesTheSettings() async throws {
        let db = try TBDDatabase(inMemory: true)
        try await db.config.setClaudeSkipPermissionsEnabled(true)
        try await db.config.setClaudeChromeEnabled(true)

        let readable = await db.config.getResult()
        let readableSettings = ClaudeLaunchSettings.forSpawn(readable, context: "test")
        try await db.makeConfigUnreadable()
        let unreadable = await db.config.getResult()
        let unreadableSettings = ClaudeLaunchSettings.forSpawn(unreadable, context: "test")

        #expect(readableSettings == ClaudeLaunchSettings(skipPermissions: true, chrome: true))
        #expect(throws: (any Error).self) { try unreadable.get() }
        #expect(unreadableSettings == .failSafe)
    }

    /// The fail-safe settings build both Claude branches with neither flag.
    @Test func theFailSafeSettingsBuildNeitherFlag() {
        let settings = ClaudeLaunchSettings.failSafe
        let resumed = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123", freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: settings.skipPermissions, chrome: settings.chrome)
        let fresh = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: "sid-1", appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: settings.skipPermissions, chrome: settings.chrome)

        #expect(resumed.command == "claude --resume abc-123")
        #expect(fresh.command == "claude --session-id sid-1")
    }
}
