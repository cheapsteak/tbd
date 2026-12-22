import Foundation
import Testing
import DaemonTestSupport
import TestSupport
import TBDKernel
@testable import TBDDaemonLib
@testable import TBDShared

/// A `ClaudeProfileConfigDirManager` pointed at fresh temp dirs, so the
/// wake/revive transcript-sync ambient fallback lists a sandbox — never the
/// developer's real `~/.claude/projects`. Every `WorktreeLifecycle`/`RPCRouter`
/// construction in this file must pass one.
private func isolatedConfigDirManager() -> ClaudeProfileConfigDirManager {
    let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("tbd-spawn-claude-\(UUID().uuidString)", isDirectory: true)
    return ClaudeProfileConfigDirManager(
        baseDirectory: home.appendingPathComponent("profiles", isDirectory: true),
        hostBaseDirectory: home.appendingPathComponent("claude-host", isDirectory: true)
    )
}

/// What the holder spawn double was asked to run, in the two shapes the
/// tests in this file search.
private extension FakeHolderLaunch {
    /// The launches from position `start` on, one per line: each one's process
    /// environment as `K=V` — where a spawn's `sensitiveEnv` lands — then its
    /// argv, whose last element is the command line with the spawn's `env`
    /// exported in front of it.
    func spawned(from start: Int = 0) -> String {
        launches.dropFirst(start).map { launch in
            let environment = launch.request.environment
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
            return (environment + launch.argv).joined(separator: " ")
        }.joined(separator: "\n")
    }

    /// The argv of the launches from position `start` on, one per line: what
    /// `ps` shows for a job's whole life, so a secret must never be in it.
    func spawnedArgv(from start: Int = 0) -> String {
        launches.dropFirst(start)
            .map { $0.argv.joined(separator: " ") }
            .joined(separator: "\n")
    }

    /// The launches from position `start` on that start Claude, in order.
    func claudeLaunches(from start: Int = 0) -> [Launch] {
        launches.dropFirst(start)
            .filter { $0.commandLine?.contains("claude --") ?? false }
    }

    /// The command lines of `claudeLaunches(from:)`.
    func claudeCommands(from start: Int = 0) -> [String] {
        claudeLaunches(from: start).compactMap(\.commandLine)
    }
}

/// One of the operator settings every Claude spawn path reads from config at
/// launch, and the flag or environment variable it decides. The spawn-path
/// tests run each path with each setting untouched (the shipped default),
/// chosen on and chosen off.
enum ClaudeLaunchSetting: String, CaseIterable, Sendable {
    case skipPermissions
    case chrome
    case crossAccountResume

    /// Whether `launch` carries what the setting adds while it is on: its flag
    /// in the command line, or its variable in the process environment.
    func isCarried(by launch: FakeHolderLaunch.Launch) -> Bool {
        let words = (launch.commandLine ?? "").split(separator: " ").map(String.init)
        switch self {
        case .skipPermissions: return words.contains(ClaudeSpawnCommandBuilder.skipPermissionsFlag)
        case .chrome: return words.contains(ClaudeSpawnCommandBuilder.chromeFlag)
        case .crossAccountResume:
            return launch.request.environment[ClaudeLaunchSettings.accountDialogVariable] != nil
        }
    }

    /// What the setting resolves to on an install that never touched it.
    var shippedDefault: Bool {
        switch self {
        case .skipPermissions: return Config.claudeSkipPermissionsEnabledDefault
        case .chrome: return Config.claudeChromeEnabledDefault
        case .crossAccountResume: return Config.claudeCrossAccountResumeEnabledDefault
        }
    }

    /// Writes `choice` to config. `nil` writes nothing, so the column stays
    /// NULL and the shipped default decides.
    func choose(_ choice: Bool?, in db: TBDDatabase) async throws {
        guard let choice else { return }
        switch self {
        case .skipPermissions: try await db.config.setClaudeSkipPermissionsEnabled(choice)
        case .chrome: try await db.config.setClaudeChromeEnabled(choice)
        case .crossAccountResume: try await db.config.setClaudeCrossAccountResumeEnabled(choice)
        }
    }
}

// Nested under TBDHomeSerialized: several tests mutate the process-global
// `TBD_HOME` env var (via setenv/unsetenv) to isolate the overlay/runtime dir.
// Nesting prevents cross-suite races with the other TBD_HOME-mutating suites.
// See TBDHomeSerializedSuites.swift.
extension TBDHomeSerialized {
@Suite("Claude Token Spawn + Swap")
struct ModelProfileSpawnTests {
    private struct ExpectedCodexPreparationFailure: Error {}

    /// A router and its lifecycle wired to one holder spawn double, so every
    /// session the test opens is recorded in the returned `FakeHolderLaunch`
    /// instead of started.
    private func makeFixture() -> (RPCRouter, TBDDatabase, FakeHolderLaunch) {
        let db = try! TBDDatabase(inMemory: true)
        let holder = FakeHolderLaunch()
        let registry = makeHolderRegistryDouble(launch: holder)
        var lifecycle = WorktreeLifecycle(
            db: db, git: GitManager(), hooks: HookResolver(),
            configDirManager: isolatedConfigDirManager(),
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            leftoverTmuxProbe: .absent)
        lifecycle.holderRegistry = registry
        let router = RPCRouter(
            db: db,
            lifecycle: lifecycle,
            startTime: Date(),
            usageFetcher: StubClaudeUsageFetcher(),
            configDirManager: isolatedConfigDirManager(),
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            actuationLog: makeTestActuationLog()
        )
        router.holderRegistry = registry
        return (router, db, holder)
    }

    private func seedRepoAndWorktree(_ db: TBDDatabase) async throws -> (Repo, Worktree) {
        let repo = try await db.repos.create(
            path: "/tmp/r-\(UUID().uuidString)",
            displayName: "r",
            defaultBranch: "main"
        )
        // terminal.create refuses to spawn into a missing directory, so the
        // worktree path must actually exist on disk.
        let wtPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("wt-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(
            atPath: wtPath, withIntermediateDirectories: true)
        let wt = try await db.worktrees.create(
            repoID: repo.id,
            name: "wt",
            branch: "main",
            path: wtPath,
            tmuxServer: "tbd-test"
        )
        return (repo, wt)
    }

    private func seedOAuthProfile(_ db: TBDDatabase, name: String) async throws -> ModelProfile {
        let row = try await db.modelProfiles.create(name: name, kind: .oauth)
        return row
    }

    /// A token profile plus its stored secret. The secret goes through the real
    /// `ModelProfileKeychain` because the spawn path reads it back through the
    /// same static store — this suite runs under `TBDHomeSerialized` so that
    /// file lands inside the harness fence. `cleanup(_:)` reclaims it.
    private func seedTokenProfile(_ db: TBDDatabase, name: String,
                                  secret: String) async throws -> ModelProfile {
        let row = try await db.modelProfiles.create(name: name, kind: .oauthToken)
        try ModelProfileKeychain.store(id: row.id.uuidString, token: secret)
        return row
    }

    private func cleanup(_ db: TBDDatabase) async {
        let toks = (try? await db.modelProfiles.list()) ?? []
        for t in toks { try? ModelProfileKeychain.delete(id: t.id.uuidString) }
    }

    // MARK: - Spawn: no token configured

    @Test("spawn: no tokens → no env prefix, profileID nil")
    func spawnNoToken() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)

        let req = try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        )
        let resp = await router.handle(req)
        #expect(resp.success)
        let term = try resp.decodeResult(Terminal.self)
        #expect(term.profileID == nil)
        #expect(!holder.spawned().contains("CLAUDE_CODE_OAUTH_TOKEN"))
        #expect(!holder.spawned().contains("CLAUDE_CONFIG_DIR"))
    }

    // MARK: - Spawn paths: the launch settings
    //
    // Every path that starts a Claude session reads the launch settings from
    // config when it builds the command and its environment. The unit tests
    // pass the values themselves, so only a real spawn path shows
    // that its call site passes the settings it read. Each test below runs one
    // path with each setting untouched (NULL, the shipped default), chosen on
    // and chosen off.

    /// Every launch in `launches` carries what `setting` adds exactly when the
    /// setting resolves on — `choice`, or the shipped default when untouched —
    /// and none carries `--no-chrome`, which TBD never passes.
    private func expectLaunchSetting(
        _ setting: ClaudeLaunchSetting, _ choice: Bool?, in launches: [FakeHolderLaunch.Launch],
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        let expected = choice ?? setting.shippedDefault
        #expect(!launches.isEmpty, "no Claude command was launched", sourceLocation: sourceLocation)
        for launch in launches {
            let command = launch.commandLine ?? ""
            let carried = setting.isCarried(by: launch)
            #expect(carried == expected, "\(setting): \(command)", sourceLocation: sourceLocation)
            #expect(!command.contains("--no-chrome"), "\(command)", sourceLocation: sourceLocation)
        }
    }

    @Test("terminal.create: the Claude command follows the launch settings",
          arguments: ClaudeLaunchSetting.allCases, [nil, true, false] as [Bool?])
    func terminalCreateFollowsTheLaunchSettings(
        _ setting: ClaudeLaunchSetting, _ choice: Bool?
    ) async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        try await setting.choose(choice, in: db)

        let resp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        #expect(resp.success, "\(resp.error ?? "")")
        let commands = holder.claudeCommands()
        #expect(commands.count == 1)
        #expect(commands.allSatisfy { $0.contains("claude --session-id") }, "\(commands)")
        expectLaunchSetting(setting, choice, in: holder.claudeLaunches())
    }

    /// Reopening a closed Claude tab from Closed Terminals resumes its session
    /// under a new terminal.
    @Test("revive: the reopened Claude command follows the launch settings",
          arguments: ClaudeLaunchSetting.allCases, [nil, true, false] as [Bool?])
    func reviveFollowsTheLaunchSettings(
        _ setting: ClaudeLaunchSetting, _ choice: Bool?
    ) async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        try await setting.choose(choice, in: db)
        // A Claude tab written straight to the database, so nothing was ever
        // spawned for it, then closed into history.
        let sessionID = UUID().uuidString
        let closing = try await db.terminals.create(
            worktreeID: wt.id, tmuxWindowID: "@\(sessionID)", tmuxPaneID: "%\(sessionID)",
            label: TerminalLabel.claudeCode, claudeSessionID: sessionID, kind: .claude)
        await db.terminalHistory.recordOnClose(terminal: closing, capture: nil)
        try await db.terminals.delete(id: closing.id)

        let resp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalHistoryRevive,
            params: TerminalHistoryReviveParams(worktreeID: wt.id, id: closing.id)))
        #expect(resp.success, "\(resp.error ?? "")")
        let reopened = try resp.decodeResult(Terminal.self)
        let launch = try #require(holder.launch(for: reopened.id))
        let command = try #require(launch.commandLine)
        #expect(command.contains("claude --resume \(sessionID)"), "\(command)")
        expectLaunchSetting(setting, choice, in: [launch])
    }

    /// The swap's resume arm: a fork of a session with a conversation resumes
    /// it with `--fork-session` in a new tab.
    @Test("swap resume: the forked Claude command follows the launch settings",
          arguments: ClaudeLaunchSetting.allCases, [nil, true, false] as [Bool?])
    func swapResumeFollowsTheLaunchSettings(
        _ setting: ClaudeLaunchSetting, _ choice: Bool?
    ) async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        let a = try await seedOAuthProfile(db, name: "A")
        let b = try await seedOAuthProfile(db, name: "B")
        try await db.config.setDefaultProfileID(a.id)
        try await setting.choose(choice, in: db)
        let source = try await seedNonBlankClaudeTerminal(router, db, worktreeID: wt.id)
        let transcriptPath = try #require(try await db.terminals.get(id: source.id)?.transcriptPath)
        defer {
            try? FileManager.default.removeItem(
                at: URL(fileURLWithPath: transcriptPath).deletingLastPathComponent())
        }
        let sessionID = try #require(source.claudeSessionID)
        let beforeSwap = holder.launches.count

        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: source.id, newProfileID: b.id, mode: .fork)
        ))
        #expect(swapResp.success, "\(swapResp.error ?? "")")
        let commands = holder.claudeCommands(from: beforeSwap)
        #expect(commands.count == 1)
        #expect(commands.allSatisfy { $0.contains("claude --resume \(sessionID) --fork-session") },
                "\(commands)")
        expectLaunchSetting(setting, choice, in: holder.claudeLaunches(from: beforeSwap))
    }

    /// The swap's fresh arm: a fork of a blank session starts a new session
    /// in a new tab.
    @Test("swap fresh: the new Claude command follows the launch settings",
          arguments: ClaudeLaunchSetting.allCases, [nil, true, false] as [Bool?])
    func swapFreshFollowsTheLaunchSettings(
        _ setting: ClaudeLaunchSetting, _ choice: Bool?
    ) async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        let a = try await seedOAuthProfile(db, name: "A")
        let b = try await seedOAuthProfile(db, name: "B")
        try await db.config.setDefaultProfileID(a.id)
        try await setting.choose(choice, in: db)
        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        #expect(createResp.success, "\(createResp.error ?? "")")
        let source = try createResp.decodeResult(Terminal.self)
        let blankDir = try await seedBlankTranscript(db, source)
        defer { try? FileManager.default.removeItem(at: blankDir) }
        let beforeSwap = holder.launches.count

        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: source.id, newProfileID: b.id, mode: .fork)
        ))
        #expect(swapResp.success, "\(swapResp.error ?? "")")
        let fork = try swapResp.decodeResult(Terminal.self)
        let forkSessionID = try #require(fork.claudeSessionID)
        #expect(forkSessionID != source.claudeSessionID)
        let commands = holder.claudeCommands(from: beforeSwap)
        #expect(commands.count == 1)
        #expect(commands.allSatisfy { $0.contains("claude --session-id \(forkSessionID)") },
                "\(commands)")
        expectLaunchSetting(setting, choice, in: holder.claudeLaunches(from: beforeSwap))
    }

    /// A wake from hibernation resumes the parked session.
    @Test("wake: the resumed Claude command follows the launch settings",
          arguments: ClaudeLaunchSetting.allCases, [nil, true, false] as [Bool?])
    func wakeFollowsTheLaunchSettings(
        _ setting: ClaudeLaunchSetting, _ choice: Bool?
    ) async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        try await setting.choose(choice, in: db)
        // A holder row parked the way hibernation leaves one, written straight
        // to the database: it names no process, so the wake starts a new one.
        let sessionID = UUID().uuidString
        let parked = try await db.terminals.create(
            worktreeID: wt.id, tmuxWindowID: "", tmuxPaneID: "",
            label: TerminalLabel.claudeCode, claudeSessionID: sessionID, kind: .claude,
            transport: .holder)
        try await db.terminals.setHibernated(id: parked.id, sessionID: sessionID)
        await router.hibernationCoordinator.setHolderRegistry(router.holderRegistry)

        let result = await router.hibernationCoordinator.wake(terminalID: parked.id)
        #expect(result.isOk, "\(result)")
        let commands = holder.claudeCommands()
        #expect(commands.count == 1)
        #expect(commands.allSatisfy { $0.contains("claude --resume \(sessionID)") }, "\(commands)")
        expectLaunchSetting(setting, choice, in: holder.claudeLaunches())
    }

    /// A new worktree's Claude primary, through the lifecycle's spawn of the
    /// primary terminals.
    @Test("worktree create: the primary Claude command follows the launch settings",
          arguments: ClaudeLaunchSetting.allCases, [nil, true, false] as [Bool?])
    func worktreeCreatePrimaryFollowsTheLaunchSettings(
        _ setting: ClaudeLaunchSetting, _ choice: Bool?
    ) async throws {
        let (lifecycle, db, holder) = makeLifecycleFixture()
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        try await db.config.setPrimaryAgentPreference(.claude)
        try await setting.choose(choice, in: db)

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: wt, repo: repo, skipClaude: false, preSessionTerminalID: nil
        )

        let commands = holder.claudeCommands()
        #expect(commands.count == 1)
        #expect(commands.allSatisfy { $0.contains("claude --session-id") }, "\(commands)")
        expectLaunchSetting(setting, choice, in: holder.claudeLaunches())
    }

    /// A worktree brought back with two archived Claude sessions: the first
    /// resumes as the primary, the second through the restore of the remaining
    /// sessions — two call sites, both checked.
    @Test("worktree revive: every restored Claude command follows the launch settings",
          arguments: ClaudeLaunchSetting.allCases, [nil, true, false] as [Bool?])
    func archivedSessionRestoreFollowsTheLaunchSettings(
        _ setting: ClaudeLaunchSetting, _ choice: Bool?
    ) async throws {
        let (lifecycle, db, holder) = makeLifecycleFixture()
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        try await db.config.setPrimaryAgentPreference(.claude)
        try await setting.choose(choice, in: db)

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: wt, repo: repo, skipClaude: false,
            archivedClaudeSessions: ["ARCHIVED-1", "ARCHIVED-2"],
            preSessionTerminalID: nil
        )

        let commands = holder.claudeCommands()
        #expect(commands.count == 2)
        #expect(commands.contains { $0.contains("claude --resume ARCHIVED-1") }, "\(commands)")
        #expect(commands.contains { $0.contains("claude --resume ARCHIVED-2") }, "\(commands)")
        expectLaunchSetting(setting, choice, in: holder.claudeLaunches())
    }

    // MARK: - Spawn paths: a config read that fails

    /// Each launch in `launches` carries nothing a launch setting adds: no
    /// `--dangerously-skip-permissions`, no `--chrome` and no account-dialog
    /// variable, as when a spawn path cannot read config. Every setting is on
    /// before the read starts to fail, and every shipped default is on, so a
    /// path that fell back to either would carry them.
    private func expectNoLaunchSetting(
        in launches: [FakeHolderLaunch.Launch], sourceLocation: SourceLocation = #_sourceLocation
    ) {
        for setting in ClaudeLaunchSetting.allCases {
            expectLaunchSetting(setting, false, in: launches, sourceLocation: sourceLocation)
        }
    }

    /// Every launch setting chosen on, then the config made unreadable.
    private func chooseAllOnThenFailTheConfigRead(_ db: TBDDatabase) async throws {
        for setting in ClaudeLaunchSetting.allCases { try await setting.choose(true, in: db) }
        try await db.makeConfigUnreadable()
    }

    @Test("terminal.create: a failed config read starts Claude with no launch setting")
    func terminalCreateFailsSafeOnAFailedConfigRead() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        try await chooseAllOnThenFailTheConfigRead(db)

        let resp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        #expect(resp.success, "\(resp.error ?? "")")
        let commands = holder.claudeCommands()
        #expect(commands.count == 1)
        #expect(commands.allSatisfy { $0.contains("claude --session-id") }, "\(commands)")
        expectNoLaunchSetting(in: holder.claudeLaunches())
    }

    @Test("revive: a failed config read reopens Claude with no launch setting")
    func reviveFailsSafeOnAFailedConfigRead() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        let sessionID = UUID().uuidString
        let closing = try await db.terminals.create(
            worktreeID: wt.id, tmuxWindowID: "@\(sessionID)", tmuxPaneID: "%\(sessionID)",
            label: TerminalLabel.claudeCode, claudeSessionID: sessionID, kind: .claude)
        await db.terminalHistory.recordOnClose(terminal: closing, capture: nil)
        try await db.terminals.delete(id: closing.id)
        try await chooseAllOnThenFailTheConfigRead(db)

        let resp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalHistoryRevive,
            params: TerminalHistoryReviveParams(worktreeID: wt.id, id: closing.id)))
        #expect(resp.success, "\(resp.error ?? "")")
        let reopened = try resp.decodeResult(Terminal.self)
        let launch = try #require(holder.launch(for: reopened.id))
        let command = try #require(launch.commandLine)
        #expect(command.contains("claude --resume \(sessionID)"), "\(command)")
        expectNoLaunchSetting(in: [launch])
    }

    @Test("swap resume: a failed config read forks Claude with no launch setting")
    func swapResumeFailsSafeOnAFailedConfigRead() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        let a = try await seedOAuthProfile(db, name: "A")
        let b = try await seedOAuthProfile(db, name: "B")
        try await db.config.setDefaultProfileID(a.id)
        let source = try await seedNonBlankClaudeTerminal(router, db, worktreeID: wt.id)
        let transcriptPath = try #require(try await db.terminals.get(id: source.id)?.transcriptPath)
        defer {
            try? FileManager.default.removeItem(
                at: URL(fileURLWithPath: transcriptPath).deletingLastPathComponent())
        }
        let sessionID = try #require(source.claudeSessionID)
        try await chooseAllOnThenFailTheConfigRead(db)
        let beforeSwap = holder.launches.count

        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: source.id, newProfileID: b.id, mode: .fork)
        ))
        #expect(swapResp.success, "\(swapResp.error ?? "")")
        let commands = holder.claudeCommands(from: beforeSwap)
        #expect(commands.count == 1)
        #expect(commands.allSatisfy { $0.contains("claude --resume \(sessionID) --fork-session") },
                "\(commands)")
        expectNoLaunchSetting(in: holder.claudeLaunches(from: beforeSwap))
    }

    // The swap's in-place holder arm parks the session before it launches, and
    // a park needs a reader over a real pty, which the holder double never
    // publishes. That arm's failed-read test is in the live suite:
    // `HolderProfileSwapLiveTests.inPlaceSwapWhoseConfigReadFailsResumesWithNoLaunchSetting`.

    /// The swap's fresh arm: a fork of a blank session starts a new session.
    @Test("swap fresh: a failed config read starts the new Claude with no launch setting")
    func swapFreshFailsSafeOnAFailedConfigRead() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        let a = try await seedOAuthProfile(db, name: "A")
        let b = try await seedOAuthProfile(db, name: "B")
        try await db.config.setDefaultProfileID(a.id)
        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        #expect(createResp.success, "\(createResp.error ?? "")")
        let source = try createResp.decodeResult(Terminal.self)
        let blankDir = try await seedBlankTranscript(db, source)
        defer { try? FileManager.default.removeItem(at: blankDir) }
        try await chooseAllOnThenFailTheConfigRead(db)
        let beforeSwap = holder.launches.count

        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: source.id, newProfileID: b.id, mode: .fork)
        ))
        #expect(swapResp.success, "\(swapResp.error ?? "")")
        let fork = try swapResp.decodeResult(Terminal.self)
        let forkSessionID = try #require(fork.claudeSessionID)
        #expect(forkSessionID != source.claudeSessionID)
        let commands = holder.claudeCommands(from: beforeSwap)
        #expect(commands.count == 1)
        #expect(commands.allSatisfy { $0.contains("claude --session-id \(forkSessionID)") },
                "\(commands)")
        expectNoLaunchSetting(in: holder.claudeLaunches(from: beforeSwap))
    }

    @Test("wake: a failed config read resumes Claude with no launch setting")
    func wakeFailsSafeOnAFailedConfigRead() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        let sessionID = UUID().uuidString
        let parked = try await db.terminals.create(
            worktreeID: wt.id, tmuxWindowID: "", tmuxPaneID: "",
            label: TerminalLabel.claudeCode, claudeSessionID: sessionID, kind: .claude,
            transport: .holder)
        try await db.terminals.setHibernated(id: parked.id, sessionID: sessionID)
        await router.hibernationCoordinator.setHolderRegistry(router.holderRegistry)
        try await chooseAllOnThenFailTheConfigRead(db)

        let result = await router.hibernationCoordinator.wake(terminalID: parked.id)
        #expect(result.isOk, "\(result)")
        let commands = holder.claudeCommands()
        #expect(commands.count == 1)
        #expect(commands.allSatisfy { $0.contains("claude --resume \(sessionID)") }, "\(commands)")
        expectNoLaunchSetting(in: holder.claudeLaunches())
    }

    // MARK: - Spawn paths: the account-dialog setting

    /// A parked holder row, written straight to the database, whose profile is
    /// then switched to `profile` by the real cold swap. It names no process,
    /// so the wake that follows starts a new one under `profile`.
    private func seedParkedTabSwitched(
        to profile: ModelProfile, _ router: RPCRouter, _ db: TBDDatabase,
        worktreeID: UUID, sessionID: String
    ) async throws -> UUID {
        let parked = try await db.terminals.create(
            worktreeID: worktreeID, tmuxWindowID: "", tmuxPaneID: "",
            label: TerminalLabel.claudeCode, claudeSessionID: sessionID, kind: .claude,
            transport: .holder)
        try await db.terminals.setHibernated(id: parked.id, sessionID: sessionID)
        await router.hibernationCoordinator.setHolderRegistry(router.holderRegistry)
        let swap = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: parked.id, newProfileID: profile.id)))
        #expect(swap.success, "\(swap.error ?? "")")
        #expect(try await db.terminals.get(id: parked.id)?.profileID == profile.id)
        return parked.id
    }

    /// The case the setting exists for: a parked tab moves to another account
    /// and wakes there. On, the resumed session is told not to ask, by the
    /// exact value Claude Code documents; off, TBD adds nothing.
    @Test("cold swap then wake: the resumed session is told not to ask about the account only while the setting is on",
          arguments: [true, false])
    func wakeOnAnotherAccountFollowsTheAccountDialogSetting(_ enabled: Bool) async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        let destination = try await seedOAuthProfile(db, name: "B")
        try await db.config.setClaudeCrossAccountResumeEnabled(enabled)
        let sessionID = UUID().uuidString
        let terminalID = try await seedParkedTabSwitched(
            to: destination, router, db, worktreeID: wt.id, sessionID: sessionID)

        let result = await router.hibernationCoordinator.wake(terminalID: terminalID)
        #expect(result.isOk, "\(result)")

        let launch = try #require(holder.launch(for: terminalID))
        let command = try #require(launch.commandLine)
        #expect(command.contains("claude --resume \(sessionID)"), "\(command)")
        let configDir = try #require(launch.request.environment["CLAUDE_CONFIG_DIR"])
        #expect(configDir.lowercased().contains(destination.id.uuidString.lowercased()))
        let expected: String? = enabled ? "1" : nil
        #expect(launch.request.environment["CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG"] == expected)
    }

    /// The user's own override of the variable reaches the session unchanged
    /// while the setting is on, here from the destination profile's overrides.
    @Test("wake: a user's override of the account-dialog variable wins over the setting")
    func anOverrideOfTheAccountDialogVariableWins() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        let destination = try await seedOAuthProfile(db, name: "B")
        try await db.modelProfiles.setEnvOverrides(
            id: destination.id, overrides: ["CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG": "0"])
        try await db.config.setClaudeCrossAccountResumeEnabled(true)
        let terminalID = try await seedParkedTabSwitched(
            to: destination, router, db, worktreeID: wt.id, sessionID: UUID().uuidString)

        let result = await router.hibernationCoordinator.wake(terminalID: terminalID)
        #expect(result.isOk, "\(result)")

        let launch = try #require(holder.launch(for: terminalID))
        #expect(launch.request.environment["CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG"] == "0")
    }

    @Test("terminal.create: a shell or Codex tab never gets the account-dialog variable",
          arguments: [TerminalCreateType.shell, .codex])
    func otherTerminalsNeverGetTheAccountDialogVariable(_ type: TerminalCreateType) async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        defer { try? FileManager.default.removeItem(atPath: wt.localPath) }
        try await db.config.setClaudeCrossAccountResumeEnabled(true)

        let resp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: type)))
        #expect(resp.success, "\(resp.error ?? "")")

        #expect(holder.launches.count == 1)
        for launch in holder.launches {
            #expect(launch.request.environment["CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG"] == nil)
        }
    }

    // MARK: - Spawn: global default

    @Test("spawn: global default oauth → CLAUDE_CONFIG_DIR + profileID, no token")
    func spawnWithGlobalDefaultOAuth() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let tok = try await seedOAuthProfile(db, name: "Default")
        try await db.config.setDefaultProfileID(tok.id)

        let req = try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        )
        let resp = await router.handle(req)
        #expect(resp.success)
        let term = try resp.decodeResult(Terminal.self)
        #expect(term.profileID == tok.id)
        // OAuth profiles inject CLAUDE_CONFIG_DIR, not a token.
        #expect(!holder.spawned().contains("CLAUDE_CODE_OAUTH_TOKEN"))
        // The config dir is a path derived from the profile UUID, in the job's
        // process environment.
        let launch = try #require(holder.launch(for: term.id))
        #expect(launch.request.environment["CLAUDE_CONFIG_DIR"] != nil)
        #expect(!holder.spawnedArgv().contains("CLAUDE_CODE_OAUTH_TOKEN"))
    }

    // MARK: - Spawn: repo override beats default

    @Test("spawn: repo override beats global default")
    func spawnRepoOverride() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        let a = try await seedOAuthProfile(db, name: "A")
        let b = try await seedOAuthProfile(db, name: "B")
        try await db.config.setDefaultProfileID(a.id)
        try await db.repos.setProfileOverride(id: repo.id, profileID: b.id)

        let req = try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        )
        let resp = await router.handle(req)
        #expect(resp.success)
        let term = try resp.decodeResult(Terminal.self)
        #expect(term.profileID == b.id)
        // OAuth profiles inject CLAUDE_CONFIG_DIR, not a token.
        #expect(!holder.spawned().contains("CLAUDE_CODE_OAUTH_TOKEN"))
        #expect(holder.spawned().contains("CLAUDE_CONFIG_DIR="))
    }

    // MARK: - Spawn: non-claude type ignores token

    @Test("spawn: non-claude type ignores token")
    func spawnNonClaudeIgnoresToken() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let tok = try await seedOAuthProfile(db, name: "A")
        try await db.config.setDefaultProfileID(tok.id)

        let req = try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, cmd: "ls", type: .shell)
        )
        let resp = await router.handle(req)
        #expect(resp.success)
        let term = try resp.decodeResult(Terminal.self)
        #expect(term.profileID == nil)
        #expect(!holder.spawned().contains("CLAUDE_CODE_OAUTH_TOKEN"))
    }

    // MARK: - Spawn: token profiles (CredentialKind.oauthToken)

    /// The whole security property of a token profile in one assertion pair:
    /// the secret reaches the session as its process environment, and it is
    /// nowhere in the command string, which is `ps`-visible for as long as the
    /// session lives.
    @Test("builder: oauthToken injects CLAUDE_CODE_OAUTH_TOKEN via env only")
    func builderOAuthTokenInjectsViaEnvOnly() {
        let secret = "sk-ant-oat01-TESTTOKEN"
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: secret,
            profileKind: .oauthToken,
            profileConfigDir: "/tmp/profiles/abc/claude",
            cmd: nil,
            shellFallback: "",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.sensitiveEnv["CLAUDE_CODE_OAUTH_TOKEN"] == secret)
        #expect(!r.command.contains(secret))
        #expect(!r.command.contains("CLAUDE_CODE_OAUTH_TOKEN"))
        // ...and it is not an api-key profile, so the other secret var stays
        // unset: the two kinds pick one variable each, never both.
        #expect(r.sensitiveEnv["ANTHROPIC_API_KEY"] == nil)
    }

    /// The config dir *is* a routing key while the token is not: rc files
    /// clobber CLAUDE_CONFIG_DIR, so it must be re-exported inline after every
    /// startup file, and a secret must never be.
    @Test("builder: oauthToken still inlines CLAUDE_CONFIG_DIR")
    func builderOAuthTokenStillInlinesConfigDir() {
        let secret = "sk-ant-oat01-TESTTOKEN"
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: secret,
            profileKind: .oauthToken,
            profileConfigDir: "/tmp/profiles/abc/claude",
            cmd: nil,
            shellFallback: "",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command.contains("export CLAUDE_CONFIG_DIR="))
        #expect(r.sensitiveEnv["CLAUDE_CONFIG_DIR"] == "/tmp/profiles/abc/claude")
        #expect(!r.command.contains(secret))
    }

    /// Off-branch: a signed-in profile is authenticated by the credential in
    /// its config dir, so a secret that somehow reached the builder for one —
    /// a stale `<uuid>.token` file, say — must NOT be injected. Injecting it
    /// would silently outrank the dir's own login.
    @Test("builder: oauth profile with a stray secret injects nothing")
    func builderOAuthWithStraySecretInjectsNothing() {
        let stray = "sk-ant-oat01-STRAY"
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: stray,
            profileKind: .oauth,
            profileConfigDir: "/tmp/profiles/abc/claude",
            cmd: nil,
            shellFallback: "",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.sensitiveEnv["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
        #expect(r.sensitiveEnv["ANTHROPIC_API_KEY"] == nil)
        #expect(!r.command.contains(stray))
    }

    /// Off-branch: a token profile whose secret is missing spawns with the
    /// config dir and no token, rather than with an empty one.
    @Test("builder: oauthToken with no secret injects no token")
    func builderOAuthTokenWithoutSecretInjectsNothing() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            profileKind: .oauthToken,
            profileConfigDir: "/tmp/profiles/abc/claude",
            cmd: nil,
            shellFallback: "",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.sensitiveEnv["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
        #expect(r.sensitiveEnv["CLAUDE_CONFIG_DIR"] == "/tmp/profiles/abc/claude")
    }

    /// The same property end to end, through the real spawn path: the stored
    /// secret is read by the resolver, injected as the job's process
    /// environment, and absent from the long-running shell command.
    @Test("spawn: oauthToken default → token in the process env, never in the argv")
    func spawnWithTokenProfile() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let secret = "sk-ant-oat01-\(UUID().uuidString)"
        let profile = try await seedTokenProfile(db, name: "Acme (token)", secret: secret)
        try await db.config.setDefaultProfileID(profile.id)

        let req = try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        )
        let resp = await router.handle(req)
        #expect(resp.success)
        let term = try resp.decodeResult(Terminal.self)
        #expect(term.profileID == profile.id)

        let launch = try #require(holder.launch(for: term.id))
        // Delivered as the job's process environment...
        #expect(launch.request.environment["CLAUDE_CODE_OAUTH_TOKEN"] == secret)
        // ...and a token profile still gets its isolated config dir.
        #expect(launch.request.environment["CLAUDE_CONFIG_DIR"] != nil)
        // The argv is what `ps` shows for the job's whole life.
        let argv = launch.argv.joined(separator: " ")
        #expect(!argv.contains(secret))
        #expect(!argv.contains("CLAUDE_CODE_OAUTH_TOKEN"))
    }

    /// Off-branch of the same path: a signed-in profile spawned the same way
    /// carries no token at all, not even when a secret file exists for it.
    @Test("spawn: oauth default with a stray stored secret → no token injected")
    func spawnOAuthWithStrayStoredSecret() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let profile = try await seedOAuthProfile(db, name: "SignedIn")
        let stray = "sk-ant-oat01-\(UUID().uuidString)"
        try ModelProfileKeychain.store(id: profile.id.uuidString, token: stray)
        try await db.config.setDefaultProfileID(profile.id)

        let resp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)))
        #expect(resp.success)
        #expect(!holder.spawned().contains("CLAUDE_CODE_OAUTH_TOKEN"))
        #expect(!holder.spawned().contains(stray))
    }

    @Test("terminal.create prepares Codex home before any spawn or terminal mutation")
    func terminalCreateCodexHomeFailurePrecedesMutation() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        router.codexExecutableResolver = { "/opt/test/bin/codex" }
        router.codexHomeEnsurer = {
            throw ExpectedCodexPreparationFailure()
        }

        let response = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .codex)))

        #expect(!response.success)
        #expect(holder.launches.isEmpty)
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)
    }

    @Test("terminal.create spawns the injected absolute Codex executable")
    func terminalCreateUsesResolvedAbsoluteCodexExecutable() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        router.codexExecutableResolver = { "/opt/TBD Codex/bin/codex" }
        router.codexHomeEnsurer = {
            FileManager.default.temporaryDirectory.appendingPathComponent(
                "tbd-test-codex-home-\(UUID().uuidString)", isDirectory: true)
        }

        let response = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .codex)))

        #expect(response.success)
        #expect(holder.spawnedArgv().contains("'/opt/TBD Codex/bin/codex'"))
        #expect(!holder.spawnedArgv().contains("; codex --profile"))
    }

    // MARK: - Spawn: Codex free-form env overrides (branch-test rule)

    /// Build a lifecycle fixture wired to a holder spawn double. Unlike
    /// `makeFixture`, this exposes the `WorktreeLifecycle` so tests can drive
    /// `spawnPrimaryTerminals` directly — the chokepoint where the
    /// env-injection branches live. A real `ModelProfileResolver` is attached
    /// so the Claude branch resolves the worktree's effective profile (Codex
    /// tests ignore it — Codex resolves no profile).
    private func makeLifecycleFixture(
        codexExecutableResolver: @escaping @Sendable () throws -> String = {
            "/usr/bin/true"
        },
        codexHomeEnsurer: @escaping @Sendable () throws -> URL = {
            FileManager.default.temporaryDirectory.appendingPathComponent(
                "tbd-test-codex-home-\(UUID().uuidString)", isDirectory: true)
        }
    ) -> (WorktreeLifecycle, TBDDatabase, FakeHolderLaunch) {
        let db = try! TBDDatabase(inMemory: true)
        let holder = FakeHolderLaunch()
        let resolver = ModelProfileResolver(
            profiles: db.modelProfiles, repos: db.repos, config: db.config
        )
        var lifecycle = WorktreeLifecycle(
            db: db, git: GitManager(), hooks: HookResolver(),
            modelProfileResolver: resolver,
            configDirManager: isolatedConfigDirManager(),
            codexExecutableResolver: codexExecutableResolver,
            codexHomeEnsurer: codexHomeEnsurer,
            leftoverTmuxProbe: .absent
        )
        lifecycle.holderRegistry = makeHolderRegistryDouble(launch: holder)
        return (lifecycle, db, holder)
    }

    /// Codex's primary spawn carries the merged free-form env overrides
    /// (global ∪ repo) in its process environment. Covers the
    /// `primarySensitiveEnv = mergedEnvOverrides` branch in spawnPrimaryTerminals.
    @Test("spawn: Codex primary receives merged global+repo env overrides in its process env")
    func codexReceivesMergedEnvOverrides() async throws {
        let codexHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-codex-home-\(UUID().uuidString)")
        let priorCodexHome = setCodexTestHome(codexHome.path)
        defer {
            restoreCodexTestHome(priorCodexHome)
            try? FileManager.default.removeItem(at: codexHome)
        }

        let (lifecycle, db, holder) = makeLifecycleFixture()
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        try await db.config.setPrimaryAgentPreference(.codex)
        // DISABLE_AUTO_UPDATE=false is deliberately included: the omz-update
        // suppression is FORCED on agent tabs (a user "false" would silently
        // reintroduce the spawn-blockage bug), so it must be overridden to true.
        try await db.config.setEnvOverrides(["FOO": "bar", "DISABLE_AUTO_UPDATE": "false"])
        try await db.repos.setEnvOverrides(id: repo.id, overrides: ["REPO_VAR": "rv"])
        // Re-fetch so the repo passed to spawnPrimaryTerminals carries its
        // freshly-persisted envOverrides (the spawn reads repo.envOverrides
        // from the argument, not the DB).
        let freshRepo = try #require(try await db.repos.get(id: repo.id))

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: wt, repo: freshRepo, skipClaude: false, preSessionTerminalID: nil
        )

        // Both scopes reach the Codex job's process environment.
        #expect(holder.spawned().contains("FOO=bar"))
        #expect(holder.spawned().contains("REPO_VAR=rv"))
        // The forced omz suppression wins over the user's explicit "false";
        // other override keys merged untouched above.
        #expect(holder.spawned().contains("DISABLE_AUTO_UPDATE=true"))
        #expect(!holder.spawned().contains("DISABLE_AUTO_UPDATE=false"))
    }

    /// With no env overrides configured, the only variable the Codex primary
    /// spawn adds to its process environment is the omz update-prompt
    /// suppression (the empty-config off branch injects no user overrides).
    @Test("spawn: empty config → Codex primary gets only omz suppression as process env")
    func codexEmptyConfigInjectsNothing() async throws {
        let codexHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-codex-home-\(UUID().uuidString)")
        let priorCodexHome = setCodexTestHome(codexHome.path)
        defer {
            restoreCodexTestHome(priorCodexHome)
            try? FileManager.default.removeItem(at: codexHome)
        }

        let (lifecycle, db, holder) = makeLifecycleFixture()
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        try await db.config.setPrimaryAgentPreference(.codex)
        // No global or repo env overrides configured.

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: wt, repo: repo, skipClaude: false, preSessionTerminalID: nil
        )

        // The Codex launch exists, and the only variable it adds to the
        // environment every holder job inherits is the omz update-prompt
        // suppression — an agent tab runs a command and must never block on
        // the interactive "Would you like to update?" prompt. No user
        // overrides leak in.
        let rows = try await db.terminals.list(worktreeID: wt.id)
        let codexRows = rows.filter { $0.kind == .codex }
        #expect(codexRows.count == 1)
        let codexRow = try #require(codexRows.first)
        let codexLaunch = try #require(holder.launch(for: codexRow.id))
        let registry = try #require(lifecycle.holderRegistry)
        let base = SpawnBaseEnvironment.inheriting(registry.environment)
        let added = codexLaunch.request.environment.filter { base[$0.key] != $0.value }
        #expect(added == ["DISABLE_AUTO_UPDATE": "true"],
                "the codex launch must suppress the oh-my-zsh update prompt in its process env, and add nothing else")
        #expect(!holder.spawned().contains("FOO=bar"))
    }

    @Test("spawn: missing Codex executable fails before any spawn or terminal mutation")
    func codexResolutionFailurePrecedesSpawnMutation() async throws {
        let expected = CodexExecutableResolutionError.notFound(
            searchPath: "/missing",
            fallbackPath: CodexExecutableResolver.chatGPTBundlePath)
        let (lifecycle, db, holder) = makeLifecycleFixture(
            codexExecutableResolver: { throw expected })
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        try await db.config.setPrimaryAgentPreference(.codex)

        await #expect(throws: expected) {
            _ = try await lifecycle.spawnPrimaryTerminals(
                worktree: wt,
                repo: repo,
                skipClaude: false,
                preSessionTerminalID: nil)
        }

        #expect(holder.launches.isEmpty)
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)
    }

    // MARK: - Spawn: per-create Codex model override (branch-test rule)

    /// A Codex primary created with `codexModelOverride` launches with
    /// `-c 'model="<id>"'` between the profile selection and the bypass flag.
    @Test("spawn: Codex primary with a model override passes -c model=<id>")
    func codexPrimaryReceivesModelOverride() async throws {
        let codexHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-codex-home-\(UUID().uuidString)")
        let priorCodexHome = setCodexTestHome(codexHome.path)
        defer {
            restoreCodexTestHome(priorCodexHome)
            try? FileManager.default.removeItem(at: codexHome)
        }

        let (lifecycle, db, holder) = makeLifecycleFixture()
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        try await db.config.setPrimaryAgentPreference(.codex)

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: wt, repo: repo, skipClaude: false, preSessionTerminalID: nil,
            codexModelOverride: "acme-model"
        )

        #expect(holder.spawnedArgv().contains(
            #"tbd -c 'model="acme-model"' --no-daemon --dangerously-bypass-approvals-and-sandbox"#))
        // Recorded on the primary's row, so a relaunch in that tab keeps it.
        let codexRow = try await db.terminals.list(worktreeID: wt.id)
            .first { $0.kind == .codex }
        #expect(codexRow?.codexLaunchOptions == CodexLaunchOptions(model: "acme-model"))
    }

    /// Without an override the Codex primary command carries no `-c` at all.
    @Test("spawn: Codex primary without a model override passes no -c")
    func codexPrimaryWithoutModelOverrideIsUnchanged() async throws {
        let codexHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-codex-home-\(UUID().uuidString)")
        let priorCodexHome = setCodexTestHome(codexHome.path)
        defer {
            restoreCodexTestHome(priorCodexHome)
            try? FileManager.default.removeItem(at: codexHome)
        }

        let (lifecycle, db, holder) = makeLifecycleFixture()
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        try await db.config.setPrimaryAgentPreference(.codex)

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: wt, repo: repo, skipClaude: false, preSessionTerminalID: nil
        )

        #expect(holder.spawnedArgv().contains(
            " tbd --no-daemon --dangerously-bypass-approvals-and-sandbox"))
        #expect(!holder.spawnedArgv().contains("model="))
        let codexRow = try await db.terminals.list(worktreeID: wt.id)
            .first { $0.kind == .codex }
        #expect(codexRow != nil)
        #expect(codexRow?.codexLaunchOptions == nil)
    }

    /// The override is scoped to the Codex arm: a Claude primary ignores it
    /// rather than treating it as a second agent-selection mechanism.
    @Test("spawn: Claude primary ignores a Codex model override")
    func claudePrimaryIgnoresCodexModelOverride() async throws {
        let (lifecycle, db, holder) = makeLifecycleFixture()
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        try await db.config.setPrimaryAgentPreference(.claude)

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: wt, repo: repo, skipClaude: false, preSessionTerminalID: nil,
            codexModelOverride: "acme-model"
        )

        #expect(!holder.launches.isEmpty)
        #expect(!holder.spawned().contains("acme-model"))
    }

    /// A Codex terminal's model keeps its Codex meaning: `-c model=` on the
    /// launch, kept in its launch options, and never `ANTHROPIC_MODEL` or the
    /// saved Claude values.
    @Test("terminal.create passes a Codex model override to the Codex launch")
    func terminalCreateCodexModelUnchanged() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        router.codexExecutableResolver = { "/opt/test/bin/codex" }
        router.codexHomeEnsurer = {
            FileManager.default.temporaryDirectory.appendingPathComponent(
                "tbd-test-codex-home-\(UUID().uuidString)", isDirectory: true)
        }

        let response = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: .codex, model: "acme-model")))

        #expect(response.success)
        #expect(holder.spawnedArgv().contains(
            #"tbd -c 'model="acme-model"' --no-daemon --dangerously-bypass-approvals-and-sandbox"#))
        #expect(!holder.spawned().contains("ANTHROPIC_MODEL"))
        let terminal = try response.decodeResult(TBDShared.Terminal.self)
        #expect(terminal.codexLaunchOptions?.model == "acme-model")
        #expect(terminal.claudeSpawnExtras == nil)
    }

    @Test("terminal.create gives only the requested Codex tab its guarded home")
    func terminalCreateCodexHomeOverride() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        router.codexExecutableResolver = { "/opt/test/bin/codex" }
        // A free-form override naming another home must not replace the guarded one.
        try await db.config.setEnvOverrides(["CODEX_HOME": "/synthetic/elsewhere"])
        let home = try makeGuardedCodexHome()
        defer { try? FileManager.default.removeItem(at: home) }

        let response = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreateGuardedCodex,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: .codex, prompt: "synthetic prompt",
                model: "acme-model", codexHome: home.path)))

        #expect(response.success, "create failed: \(response.error ?? "nil")")
        let terminal = try response.decodeResult(Terminal.self)
        let launch = try #require(holder.launch(for: terminal.id))
        #expect(launch.request.environment["CODEX_HOME"] == home.path)
        #expect(!holder.spawned().contains("/synthetic/elsewhere"))
        #expect(holder.spawnedArgv().contains(
            #"-c 'model="acme-model"' --no-daemon --dangerously-bypass-approvals-and-sandbox --dangerously-bypass-hook-trust -- 'synthetic prompt'"#))
        #expect(FileManager.default.fileExists(atPath: home.appendingPathComponent("tbd.config.toml").path))
        #expect(try await db.terminals.get(id: terminal.id)?.codexLaunchOptions
            == CodexLaunchOptions(model: "acme-model", codexHome: home.path))
    }

    /// A canonical temporary home with one command PreToolUse hook.
    private func makeGuardedCodexHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-test-guarded-home-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try #"{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"exit 2"}]}]}}"#
            .write(to: home.appendingPathComponent("hooks.json"), atomically: true, encoding: .utf8)
        try "".write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
        return home
    }

    @Test("terminal.create refuses turning off either hook feature in a guarded tab",
          arguments: ["hooks", "codex_hooks"])
    func terminalCreateRefusesHooksOffWithGuardedHome(feature: String) async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let home = try makeGuardedCodexHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let response = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreateGuardedCodex,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: .codex,
                codexDisabledFeatures: ["computer_use", feature], codexHome: home.path)))
        #expect(!response.success)
        #expect(response.error?.contains("--codex-disable \(feature)") == true)
        #expect(holder.launches.isEmpty)
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)
    }

    @Test("terminal.create rejects an unusable Codex home before making a tab")
    func terminalCreateRejectsMissingCodexGuard() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-test-no-guard-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let response = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreateGuardedCodex,
            params: TerminalCreateParams(worktreeID: wt.id, type: .codex, codexHome: home.path)))
        #expect(!response.success)
        #expect(holder.launches.isEmpty)
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)
    }

    @Test("guarded RPC refuses a missing home before making a tab")
    func guardedRPCRequiresHome() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let response = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreateGuardedCodex,
            params: TerminalCreateParams(worktreeID: wt.id, type: .codex)))
        #expect(!response.success)
        #expect(holder.launches.isEmpty)
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)
    }

    @Test("ordinary RPC refuses a guarded home field")
    func ordinaryRPCRejectsGuardedHome() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let response = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: .codex, codexHome: "/synthetic/home")))
        #expect(!response.success)
        #expect(holder.launches.isEmpty)
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)
    }

    @Test("terminal.create refuses Codex home for non-Codex terminals",
          arguments: [TerminalCreateType?.none, .claude, .shell])
    func terminalCreateRefusesCodexHomeForNonCodex(type: TerminalCreateType?) async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let response = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreateGuardedCodex,
            params: TerminalCreateParams(worktreeID: wt.id, type: type, codexHome: "/synthetic/home")))
        #expect(!response.success)
        #expect(response.error == TerminalCreateParams.codexHomeRequiresCodexMessage)
        #expect(holder.launches.isEmpty)
    }

    /// A Claude terminal takes `model` as its Claude model (see
    /// `ClaudeSpawnExtrasSpawnPathTests`); only a shell has none.
    @Test("terminal.create refuses a model for a shell terminal",
          arguments: [TerminalCreateType?.none, .shell])
    func terminalCreateShellModelRefused(type: TerminalCreateType?) async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)

        let response = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: type, model: "acme-model")))

        #expect(!response.success)
        #expect(response.error == TerminalCreateParams.modelRequiresAgentMessage)
        #expect(holder.launches.isEmpty)
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)
    }

    @Test("terminal.create passes validated disabled features to Codex, de-duplicated in order")
    func terminalCreatePassesDisabledFeatures() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)

        let response = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: .codex,
                codexDisabledFeatures: ["computer_use", "apps", "computer_use"])))

        #expect(response.success)
        #expect(holder.spawnedArgv().contains(
            "tbd --disable 'computer_use' --disable 'apps' --no-daemon --dangerously-bypass-approvals-and-sandbox"))
    }

    @Test("terminal.create refuses disabled features for non-Codex terminals",
          arguments: [TerminalCreateType?.none, .claude, .shell])
    func terminalCreateRefusesDisabledFeaturesForNonCodex(type: TerminalCreateType?) async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)

        let response = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: type, codexDisabledFeatures: ["computer_use"])))

        #expect(!response.success)
        #expect(response.error == TerminalCreateParams.codexDisableRequiresCodexMessage)
        #expect(holder.launches.isEmpty)
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)
    }

    @Test("terminal.create refuses a malformed disabled feature name")
    func terminalCreateRefusesMalformedDisabledFeature() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)

        let response = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: .codex, codexDisabledFeatures: ["x; rm -rf ~"])))

        #expect(!response.success)
        #expect(holder.launches.isEmpty)
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)
    }

    // MARK: - Spawn: Claude free-form env overrides (branch-test rule)

    /// Claude's primary spawn carries the merged free-form env overrides from
    /// all three scopes (global ∪ repo ∪ resolved-profile) in its process
    /// environment. Covers the
    /// `primarySensitiveEnv = mergedEnvOverrides.merging(spawn.sensitiveEnv)`
    /// branch in spawnPrimaryTerminals.
    @Test("spawn: Claude primary receives merged global+repo+profile env overrides in its process env")
    func claudeReceivesMergedEnvOverrides() async throws {
        let (lifecycle, db, holder) = makeLifecycleFixture()
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        try await db.config.setPrimaryAgentPreference(.claude)

        // Profile scope: an OAuth profile carrying a free-form var, set as the
        // global default so resolve(repoID:) returns it for this worktree.
        let profile = try await seedOAuthProfile(db, name: "WithEnv")
        try await db.modelProfiles.setEnvOverrides(id: profile.id, overrides: ["PROFILE_VAR": "pv"])
        try await db.config.setDefaultProfileID(profile.id)

        // Global + repo scopes.
        try await db.config.setEnvOverrides(["GLOBAL_VAR": "gv"])
        try await db.repos.setEnvOverrides(id: repo.id, overrides: ["REPO_VAR": "rv"])
        // Re-fetch so the repo passed in carries its persisted envOverrides
        // (the spawn reads repo.envOverrides from the argument, not the DB).
        let freshRepo = try #require(try await db.repos.get(id: repo.id))

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: wt, repo: freshRepo, skipClaude: false, preSessionTerminalID: nil
        )

        // All three scopes reach the Claude job's process environment.
        #expect(holder.spawned().contains("GLOBAL_VAR=gv"))
        #expect(holder.spawned().contains("REPO_VAR=rv"))
        #expect(holder.spawned().contains("PROFILE_VAR=pv"))
    }

    /// The Claude builder's structured auth/routing env is layered ON TOP of the
    /// free-form overrides, so a free-form var that collides with an auth var
    /// cannot win. Exercises the auth-final invariant at the real spawn site
    /// (not just `Dictionary.merging` in isolation): a Bedrock profile sets
    /// AWS_REGION=us-west-2 while a free-form override tries AWS_REGION=us-east-1.
    @Test("spawn: Claude auth/routing env wins over a free-form collision")
    func claudeAuthEnvWinsOverFreeFormCollision() async throws {
        let (lifecycle, db, holder) = makeLifecycleFixture()
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        try await db.config.setPrimaryAgentPreference(.claude)

        // Bedrock profile emits AWS_REGION=us-west-2 + CLAUDE_CODE_USE_BEDROCK=1
        // from its structured auth/routing fields. Its free-form override
        // deliberately collides on AWS_REGION.
        let bedrock = try await db.modelProfiles.create(
            name: "Bedrock", kind: .bedrock, awsRegion: "us-west-2"
        )
        try await db.modelProfiles.setEnvOverrides(id: bedrock.id, overrides: ["AWS_REGION": "us-east-1"])
        try await db.config.setDefaultProfileID(bedrock.id)

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: wt, repo: repo, skipClaude: false, preSessionTerminalID: nil
        )

        // Builder's structured AWS_REGION is final; the free-form value loses.
        #expect(holder.spawned().contains("AWS_REGION=us-west-2"))
        #expect(!holder.spawned().contains("AWS_REGION=us-east-1"))
        #expect(holder.spawned().contains("CLAUDE_CODE_USE_BEDROCK=1"))
    }

    // MARK: - Spawn: per-creation model override (picker model buttons)

    /// A worktree-create spawn with a model override injects it as
    /// ANTHROPIC_MODEL, winning over the profile's own model for this spawn.
    @Test("spawn: modelOverride wins over the profile's model as ANTHROPIC_MODEL")
    func spawnModelOverrideWinsOverProfileModel() async throws {
        let (lifecycle, db, holder) = makeLifecycleFixture()
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        try await db.config.setPrimaryAgentPreference(.claude)
        let profile = try await db.modelProfiles.create(
            name: "WithModel", kind: .oauth, model: "claude-opus-4-8"
        )
        try await db.config.setDefaultProfileID(profile.id)

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: wt, repo: repo, skipClaude: false,
            preSessionTerminalID: nil,
            modelOverride: "claude-fable-5"
        )

        #expect(holder.spawned().contains("ANTHROPIC_MODEL=claude-fable-5"))
        #expect(!holder.spawned().contains("ANTHROPIC_MODEL=claude-opus-4-8"))
    }

    /// Branch guard: with no override, the profile's own model is injected
    /// unchanged (today's behavior).
    @Test("spawn: nil modelOverride keeps the profile's model")
    func spawnNilModelOverrideKeepsProfileModel() async throws {
        let (lifecycle, db, holder) = makeLifecycleFixture()
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        try await db.config.setPrimaryAgentPreference(.claude)
        let profile = try await db.modelProfiles.create(
            name: "WithModel", kind: .oauth, model: "claude-opus-4-8"
        )
        try await db.config.setDefaultProfileID(profile.id)

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: wt, repo: repo, skipClaude: false,
            preSessionTerminalID: nil
        )

        #expect(holder.spawned().contains("ANTHROPIC_MODEL=claude-opus-4-8"))
        #expect(!holder.spawned().contains("claude-fable-5"))
    }

    /// Branch guard: an override on a profile WITHOUT a model still injects
    /// the override (the `??` fallback isn't required for injection).
    @Test("spawn: modelOverride injects even when the profile has no model")
    func spawnModelOverrideWithoutProfileModel() async throws {
        let (lifecycle, db, holder) = makeLifecycleFixture()
        defer { Task { await cleanup(db) } }
        let (repo, wt) = try await seedRepoAndWorktree(db)
        try await db.config.setPrimaryAgentPreference(.claude)
        let profile = try await seedOAuthProfile(db, name: "NoModel")
        try await db.config.setDefaultProfileID(profile.id)

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: wt, repo: repo, skipClaude: false,
            preSessionTerminalID: nil,
            modelOverride: "claude-sonnet-5"
        )

        #expect(holder.spawned().contains("ANTHROPIC_MODEL=claude-sonnet-5"))
    }

    // MARK: - Spawn: fallbackModels overlay routing

    @Test("spawn: profile WITHOUT fallbackModels uses the global overlay path")
    func spawnWithoutFallbackModelsUsesGlobalOverlay() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-spawn-test-\(UUID().uuidString)")
        let priorTBDHome = setTBDHome(tmp.path)
        defer {
            restoreTBDHome(priorTBDHome)
            try? FileManager.default.removeItem(at: tmp)
        }
        // The --settings flag is only emitted when the overlay file exists.
        ClaudeHookOverlay.writeOverlay()

        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let tok = try await seedOAuthProfile(db, name: "NoFallback")
        try await db.config.setDefaultProfileID(tok.id)

        let resp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        #expect(resp.success)

        let bodies = holder.spawnedArgv()
        #expect(bodies.contains("--settings"))
        // Uses the shared global overlay, NOT a per-session file.
        #expect(bodies.contains(ClaudeHookOverlay.overlayPath))
        #expect(!bodies.contains("claude-overlay-session-"))
    }

    @Test("spawn: profile WITH fallbackModels uses a per-session overlay path")
    func spawnWithFallbackModelsUsesPerSessionOverlay() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-spawn-test-\(UUID().uuidString)")
        let priorTBDHome = setTBDHome(tmp.path)
        defer {
            restoreTBDHome(priorTBDHome)
            try? FileManager.default.removeItem(at: tmp)
        }
        ClaudeHookOverlay.writeOverlay()

        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let tok = try await db.modelProfiles.create(
            name: "WithFallback", kind: .oauth,
            fallbackModels: ["claude-haiku-4-5-20251001"]
        )
        try await db.config.setDefaultProfileID(tok.id)

        let resp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        #expect(resp.success)

        let bodies = holder.spawnedArgv()
        #expect(bodies.contains("--settings"))
        // A per-session overlay file is used, NOT the shared global overlay.
        #expect(bodies.contains("claude-overlay-session-"))
        #expect(!bodies.contains(" --settings \(ClaudeHookOverlay.overlayPath)"))
    }

    @Test("delete: removes the per-session fallbackModel overlay on terminal teardown")
    func deleteRemovesPerSessionOverlay() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-spawn-test-\(UUID().uuidString)")
        let priorTBDHome = setTBDHome(tmp.path)
        defer {
            restoreTBDHome(priorTBDHome)
            try? FileManager.default.removeItem(at: tmp)
        }
        ClaudeHookOverlay.writeOverlay()

        let (router, db, _) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let tok = try await db.modelProfiles.create(
            name: "WithFallback", kind: .oauth,
            fallbackModels: ["claude-haiku-4-5-20251001"]
        )
        try await db.config.setDefaultProfileID(tok.id)

        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        #expect(createResp.success)
        let term = try createResp.decodeResult(Terminal.self)

        // The per-session overlay was written, keyed by the terminal id.
        let overlayPath = ClaudeHookOverlay.perSessionOverlayPath(sessionKey: term.id.uuidString)
        #expect(FileManager.default.fileExists(atPath: overlayPath))

        // Deleting the terminal reclaims the per-session overlay.
        let delResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalDelete,
            params: TerminalDeleteParams(terminalID: term.id)
        ))
        #expect(delResp.success)
        #expect(!FileManager.default.fileExists(atPath: overlayPath))
        // The shared global overlay is left intact.
        #expect(FileManager.default.fileExists(atPath: ClaudeHookOverlay.overlayPath))
    }

    // MARK: - Swap: to a different token

    @Test("fork on blank session: forks into a new tab with a fresh session id and new token")
    func swapToDifferentToken() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let a = try await seedOAuthProfile(db, name: "A")
        let b = try await seedOAuthProfile(db, name: "B")
        try await db.config.setDefaultProfileID(a.id)

        // Spawn original claude terminal with token A. The session is "blank" —
        // its JSONL exists but holds no conversation — so swap should pick the
        // fresh path. (A MISSING JSONL refuses a fork instead; see
        // `forkOverMissingTranscriptIsRefused`.)
        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        #expect(createResp.success)
        let oldTerm = try createResp.decodeResult(Terminal.self)
        let blankDir = try await seedBlankTranscript(db, oldTerm)
        defer { try? FileManager.default.removeItem(at: blankDir) }
        #expect(oldTerm.profileID == a.id)
        let oldSessionID = oldTerm.claudeSessionID

        let beforeSwap = holder.launches.count

        // FORK to B → returns a NEW terminal row, old one untouched.
        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: oldTerm.id, newProfileID: b.id, mode: .fork)
        ))
        #expect(swapResp.success)
        let newTerm = try swapResp.decodeResult(Terminal.self)
        #expect(newTerm.id != oldTerm.id)
        #expect(newTerm.profileID == b.id)
        // Blank session → fresh spawn with a NEW session id (not a resume of the old one).
        #expect(newTerm.claudeSessionID != nil)
        #expect(newTerm.claudeSessionID != oldSessionID)

        // Old terminal row is unchanged
        let oldAfter = try await db.terminals.get(id: oldTerm.id)
        #expect(oldAfter?.profileID == a.id)

        // The fork started exactly one session, the new tab's, and never tore
        // down the source session.
        let forkedIDs = holder.launches.dropFirst(beforeSwap).map { $0.terminalID }
        #expect(forkedIDs == [newTerm.id])
        let abandonedIDs = holder.abandonments.map { $0.terminalID }
        #expect(!abandonedIDs.contains(oldTerm.id))
        // The new tab was spawned with B's CLAUDE_CONFIG_DIR, and its command
        // line contains --session-id <newSessionID> (fresh path), never --resume.
        let joined = holder.spawned(from: beforeSwap)
        #expect(joined.contains("CLAUDE_CONFIG_DIR="))
        #expect(joined.contains("claude --session-id \(newTerm.claudeSessionID!)"))
        #expect(!joined.contains("claude --resume"))
        #expect(joined.contains("--dangerously-skip-permissions"))
        // Negative: secrets and tokens must NOT appear in the new job's argv.
        #expect(!holder.spawnedArgv(from: beforeSwap).contains("CLAUDE_CODE_OAUTH_TOKEN"))
    }

    // MARK: - Swap over a NON-BLANK session: resume + --fork-session flag

    /// Seed a real claude terminal, then give its session a NON-blank transcript
    /// on disk (via `transcriptPath`) so `ClaudeSessionScanner.isSessionBlank`
    /// returns false and `planTerminalSwap` picks the `.resume` branch. Returns
    /// the created terminal.
    private func seedNonBlankClaudeTerminal(
        _ router: RPCRouter, _ db: TBDDatabase, worktreeID: UUID
    ) async throws -> Terminal {
        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: worktreeID, type: .claude)
        ))
        #expect(createResp.success)
        let term = try createResp.decodeResult(Terminal.self)
        let sessionID = try #require(term.claudeSessionID)

        // Write a transcript carrying a real user message; point the row at it so
        // isSessionBlank reads content (not the empty projects scan) → non-blank.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-swap-transcript-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("\(sessionID).jsonl")
        try #"{"type":"user","message":{"role":"user","content":"hello there"}}"#
            .write(to: file, atomically: true, encoding: .utf8)
        try await db.terminals.updateSession(id: term.id, sessionID: sessionID, transcriptPath: file.path)
        return term
    }

    /// REGRESSION (PR #480): a `.fork` swap over a NON-BLANK session must reach
    /// the `.resume` plan AND emit `--fork-session`, so the fork gets a genuinely
    /// new session id while the source session keeps writing its own JSONL. The
    /// blank-session sibling (`swapToDifferentToken`) can't catch this — it takes
    /// the `.fresh` path, which never adds the flag.
    @Test("fork on non-blank session: router emits claude --resume WITH --fork-session")
    func forkOverNonBlankEmitsForkSessionFlag() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let a = try await seedOAuthProfile(db, name: "A")
        let b = try await seedOAuthProfile(db, name: "B")
        try await db.config.setDefaultProfileID(a.id)

        let oldTerm = try await seedNonBlankClaudeTerminal(router, db, worktreeID: wt.id)

        let beforeSwap = holder.launches.count
        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: oldTerm.id, newProfileID: b.id, mode: .fork)
        ))
        #expect(swapResp.success)

        let joined = holder.spawned(from: beforeSwap)
        // Non-blank → resume plan, and .fork adds --fork-session.
        #expect(joined.contains("claude --resume \(oldTerm.claudeSessionID!)"),
                "fork over a non-blank session must resume the source id; got: \(joined)")
        #expect(joined.contains("--fork-session"),
                "fork mode must append --fork-session so the fork gets a new id; got: \(joined)")
    }

    /// Give `term`'s session a BLANK transcript on disk: the file exists and
    /// carries only a metadata line, so the scanner answers `.blank` (not
    /// `.missing`) and a fork plans a fresh spawn rather than being refused.
    /// Returns the directory holding it, for the caller to remove.
    private func seedBlankTranscript(_ db: TBDDatabase, _ term: Terminal) async throws -> URL {
        let sessionID = try #require(term.claudeSessionID)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-swap-blank-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("\(sessionID).jsonl")
        try #"{"type":"permission-mode","permissionMode":"default"}"#
            .write(to: file, atomically: true, encoding: .utf8)
        try await db.terminals.updateSession(id: term.id, sessionID: sessionID, transcriptPath: file.path)
        return dir
    }

    // MARK: - Fork over a MISSING transcript: refused

    /// A fork of a session with NO transcript on disk must be refused, not
    /// quietly turned into a blank fresh tab presented as a fork. The refusal
    /// names the session and the path that was looked for, spawns nothing,
    /// creates no row, and is recorded as a refused actuation.
    @Test("fork over a missing transcript: refused, nothing spawned, no row, refusal recorded")
    func forkOverMissingTranscriptIsRefused() async throws {
        let holder = FakeHolderLaunch()
        let registry = makeHolderRegistryDouble(launch: holder)
        let db = try TBDDatabase(inMemory: true)
        defer { Task { await cleanup(db) } }
        let logDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-fork-missing-log-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: logDir) }
        let logPath = logDir.appendingPathComponent("actuations.jsonl").path
        var lifecycle = WorktreeLifecycle(
            db: db, git: GitManager(), hooks: HookResolver(),
            configDirManager: isolatedConfigDirManager(),
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            leftoverTmuxProbe: .absent)
        lifecycle.holderRegistry = registry
        let router = RPCRouter(
            db: db,
            lifecycle: lifecycle,
            startTime: Date(),
            usageFetcher: StubClaudeUsageFetcher(),
            configDirManager: isolatedConfigDirManager(),
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            actuationLog: ActuationLog(path: logPath))
        router.holderRegistry = registry
        let (_, wt) = try await seedRepoAndWorktree(db)
        let b = try await seedOAuthProfile(db, name: "B")

        // A freshly created session: no JSONL anywhere, no transcriptPath.
        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        #expect(createResp.success)
        let oldTerm = try createResp.decodeResult(Terminal.self)
        let sessionID = try #require(oldTerm.claudeSessionID)
        #expect(oldTerm.transcriptPath == nil)

        let beforeSwap = holder.launches.count
        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: oldTerm.id, newProfileID: b.id, mode: .fork)
        ))

        #expect(!swapResp.success)
        let error = try #require(swapResp.error)
        #expect(error.contains(sessionID), "refusal must name the session: \(error)")
        #expect(error.contains("no transcript to fork"), "refusal must say why: \(error)")
        #expect(error.contains("\(sessionID).jsonl"), "refusal must name the looked-for path: \(error)")

        // Nothing spawned, and the only row in the worktree is the source.
        #expect(holder.launches.count == beforeSwap,
                "a refused fork spawned a session: \(holder.spawned(from: beforeSwap))")
        let rows = try await db.terminals.list(worktreeID: wt.id)
        #expect(rows.map(\.id) == [oldTerm.id], "a refused fork left a row behind")
        #expect(try await db.terminals.get(id: oldTerm.id)?.profileID == oldTerm.profileID)

        // The actuation record: one request, one refused outcome naming why.
        let contents = try String(contentsOfFile: logPath, encoding: .utf8)
        let records = try contents.split(separator: "\n", omittingEmptySubsequences: true).map {
            try #require(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        let swapRecords = records.filter { ($0["method"] as? String) == RPCMethod.terminalSwapProfile }
        #expect(swapRecords.count == 1, "the refused fork should open one request row: \(records)")
        let outcome = try #require(records.last)
        #expect(outcome["result"] as? String == "refused", "outcome: \(outcome)")
        #expect(outcome["reason"] as? String == "not-found", "outcome: \(outcome)")
        #expect((outcome["error"] as? String)?.contains(sessionID) == true, "outcome: \(outcome)")
    }

    /// The transcript scan looks in the host store; a session whose transcript
    /// lives only under the SOURCE config dir (the one the transcript carry
    /// searches) must not be refused as missing — it has a conversation, so the
    /// fork resumes it with `--fork-session`.
    @Test("fork: transcript found only under the source config dir is resumed, not refused")
    func forkFindsTranscriptUnderSourceConfigDir() async throws {
        let holder = FakeHolderLaunch()
        let registry = makeHolderRegistryDouble(launch: holder)
        let db = try TBDDatabase(inMemory: true)
        defer { Task { await cleanup(db) } }
        let manager = isolatedConfigDirManager()
        defer { try? FileManager.default.removeItem(at: manager.ambientConfigDirectory.deletingLastPathComponent()) }
        var lifecycle = WorktreeLifecycle(
            db: db, git: GitManager(), hooks: HookResolver(),
            configDirManager: manager,
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            leftoverTmuxProbe: .absent)
        lifecycle.holderRegistry = registry
        let router = RPCRouter(
            db: db,
            lifecycle: lifecycle,
            startTime: Date(),
            usageFetcher: StubClaudeUsageFetcher(),
            configDirManager: manager,
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            actuationLog: makeTestActuationLog())
        router.holderRegistry = registry
        let (_, wt) = try await seedRepoAndWorktree(db)

        // Ambient session (no default profile), transcriptPath nil, transcript
        // only under the router's ambient config dir's projects/ tree.
        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        let oldTerm = try createResp.decodeResult(Terminal.self)
        #expect(oldTerm.profileID == nil)
        let sessionID = try #require(oldTerm.claudeSessionID)
        let projectDir = ClaudeProjectDirectory.expectedDirectory(
            worktreePath: wt.localPath,
            projectsBase: manager.ambientConfigDirectory.appendingPathComponent("projects", isDirectory: true))
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try #"{"type":"user","message":{"role":"user","content":"hello there"}}"#
            .write(to: projectDir.appendingPathComponent("\(sessionID).jsonl"), atomically: true, encoding: .utf8)

        let beforeSwap = holder.launches.count
        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: oldTerm.id, newProfileID: nil, mode: .fork)
        ))
        #expect(swapResp.success, "\(swapResp.error ?? "")")
        let joined = holder.spawned(from: beforeSwap)
        #expect(joined.contains("claude --resume \(sessionID)"), "got: \(joined)")
        #expect(joined.contains("--fork-session"), "got: \(joined)")
    }

    /// The slug lookup is not the last word before a refusal. A transcript
    /// the slug cannot reach — written under a project dir named for a path
    /// the worktree no longer has, or hidden behind a cached miss — is still
    /// found by the by-session-ID scan, so the fork resumes it.
    @Test("fork: transcript under a stale slug or behind a cached miss is resumed, not refused",
          arguments: [false, true])
    func forkFindsTranscriptTheSlugLookupMisses(cachedMiss: Bool) async throws {
        let holder = FakeHolderLaunch()
        let registry = makeHolderRegistryDouble(launch: holder)
        let db = try TBDDatabase(inMemory: true)
        defer { Task { await cleanup(db) } }
        let manager = isolatedConfigDirManager()
        defer { try? FileManager.default.removeItem(at: manager.ambientConfigDirectory.deletingLastPathComponent()) }
        var lifecycle = WorktreeLifecycle(
            db: db, git: GitManager(), hooks: HookResolver(),
            configDirManager: manager,
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            leftoverTmuxProbe: .absent)
        lifecycle.holderRegistry = registry
        let router = RPCRouter(
            db: db,
            lifecycle: lifecycle,
            startTime: Date(),
            usageFetcher: StubClaudeUsageFetcher(),
            configDirManager: manager,
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            actuationLog: makeTestActuationLog())
        router.holderRegistry = registry
        let (_, wt) = try await seedRepoAndWorktree(db)

        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        let oldTerm = try createResp.decodeResult(Terminal.self)
        #expect(oldTerm.profileID == nil)
        #expect(oldTerm.transcriptPath == nil)
        let sessionID = try #require(oldTerm.claudeSessionID)
        let projectsBase = manager.ambientConfigDirectory.appendingPathComponent("projects", isDirectory: true)

        let projectDir: URL
        if cachedMiss {
            // Resolve before the project dir exists: the resolver caches the
            // miss for 30 s, and the dir created next is the CURRENT slug.
            try FileManager.default.createDirectory(at: projectsBase, withIntermediateDirectories: true)
            #expect(ClaudeProjectDirectory.resolve(worktreePath: wt.localPath, projectsBase: projectsBase) == nil)
            projectDir = ClaudeProjectDirectory.expectedDirectory(
                worktreePath: wt.localPath, projectsBase: projectsBase)
        } else {
            // A slug no tier of the resolver maps the current path to.
            projectDir = projectsBase.appendingPathComponent("-old-home-of-this-worktree-\(UUID().uuidString.prefix(8))")
        }
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        try #"{"type":"user","message":{"role":"user","content":"hello there"}}"#
            .write(to: projectDir.appendingPathComponent("\(sessionID).jsonl"), atomically: true, encoding: .utf8)

        let beforeSwap = holder.launches.count
        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: oldTerm.id, newProfileID: nil, mode: .fork)
        ))
        #expect(swapResp.success, "\(swapResp.error ?? "")")
        let joined = holder.spawned(from: beforeSwap)
        #expect(joined.contains("claude --resume \(sessionID)"), "got: \(joined)")
        #expect(joined.contains("--fork-session"), "got: \(joined)")
    }

    // MARK: - Swap: to nil

    @Test("fork: to nil forks new tab with no env prefix; old tab untouched")
    func swapToNil() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let a = try await seedOAuthProfile(db, name: "A")
        try await db.config.setDefaultProfileID(a.id)

        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        let oldTerm = try createResp.decodeResult(Terminal.self)
        #expect(oldTerm.profileID == a.id)
        let blankDir = try await seedBlankTranscript(db, oldTerm)
        defer { try? FileManager.default.removeItem(at: blankDir) }

        let beforeSwap = holder.launches.count

        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: oldTerm.id, newProfileID: nil, mode: .fork)
        ))
        #expect(swapResp.success)
        let newTerm = try swapResp.decodeResult(Terminal.self)
        #expect(newTerm.id != oldTerm.id)
        #expect(newTerm.profileID == nil)
        // Old terminal still has its original token
        let oldAfter = try await db.terminals.get(id: oldTerm.id)
        #expect(oldAfter?.profileID == a.id)

        let joined = holder.spawned(from: beforeSwap)
        // Blank session → fresh --session-id, never --resume.
        #expect(joined.contains("claude --session-id"))
        #expect(!joined.contains("claude --resume"))
        #expect(!joined.contains("CLAUDE_CODE_OAUTH_TOKEN"))
        #expect(!joined.contains("CLAUDE_CONFIG_DIR"))
        // The old tab's session is never torn down.
        let abandonedIDs = holder.abandonments.map { $0.terminalID }
        #expect(!abandonedIDs.contains(oldTerm.id))
    }

    // MARK: - Swap: non-claude terminal errors

    @Test("swap: on non-claude terminal returns error")
    func swapOnNonClaude() async throws {
        let (router, db, _) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)

        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, cmd: "ls", type: .shell)
        ))
        let term = try createResp.decodeResult(Terminal.self)
        #expect(term.claudeSessionID == nil)

        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: term.id, newProfileID: nil)
        ))
        #expect(!swapResp.success)
        #expect(swapResp.error?.contains("not a Claude terminal") == true)
    }

    /// A shell tab with a Claude session id on its row — what `SessionStart`
    /// leaves when a Claude started by hand inside a shell tab carries TBD's
    /// hook — is still a shell tab. A swap would replace whatever the tab runs
    /// with a bare `claude --resume` under the new account, dropping however
    /// that Claude was launched. So the swap refuses before it touches
    /// anything: one line of reason, no spawn, no new row, no profile change.
    ///
    /// The transcript is non-blank on purpose: it is the shape that, without
    /// the guard, plans a `claude --resume` of the session id.
    @Test(
        "swap: a shell tab carrying a session id is refused, and nothing is spawned",
        arguments: [TerminalSwapMode.inPlace, .fork])
    func swapRefusesShellTabCarryingSessionID(mode: TerminalSwapMode) async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let target = try await seedOAuthProfile(db, name: "B")
        let shell = try await seedShellTerminalCarryingSessionID(router, db, worktreeID: wt.id)
        let rowsBefore = try await db.terminals.list(worktreeID: wt.id).count
        let launchesBefore = holder.launches.count

        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(
                terminalID: shell.id, newProfileID: target.id, mode: mode)
        ))

        #expect(!swapResp.success, "a shell tab was swapped as if it were a Claude tab")
        let reason = try #require(swapResp.error)
        #expect(!reason.contains("\n"), "the refusal must be one line; got: \(reason)")
        #expect(reason.contains("shell"), "the refusal must name the tab's kind; got: \(reason)")
        #expect(holder.launches.count == launchesBefore,
                "the refused swap spawned something: \(holder.spawned(from: launchesBefore))")
        #expect(holder.abandonments.isEmpty, "the refused swap tore the tab's session down")
        #expect(try await db.terminals.list(worktreeID: wt.id).count == rowsBefore,
                "the refused swap created a row")
        let after = try #require(try await db.terminals.get(id: shell.id))
        #expect(after.profileID == shell.profileID, "the refused swap re-homed the row")
        #expect(after.claudeSessionID == shell.claudeSessionID)
    }

    /// The cold path — a PARKED row is re-homed without a wake — is a swap
    /// too: it rewrites the account the next wake resumes under. A parked
    /// shell tab carrying a session id is refused the same way.
    @Test("swap: a parked shell tab carrying a session id is refused, not re-homed")
    func swapRefusesParkedShellTabCarryingSessionID() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let target = try await seedOAuthProfile(db, name: "B")
        let shell = try await seedShellTerminalCarryingSessionID(router, db, worktreeID: wt.id)
        let sessionID = try #require(shell.claudeSessionID)
        try await db.terminals.setHibernated(id: shell.id, sessionID: sessionID, reason: .exited)
        let launchesBefore = holder.launches.count

        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: shell.id, newProfileID: target.id)
        ))

        #expect(!swapResp.success, "a parked shell tab was re-homed as if it were a Claude tab")
        let after = try #require(try await db.terminals.get(id: shell.id))
        #expect(after.profileID == nil, "the refused cold swap moved the row to another account")
        #expect(after.isParked)
        #expect(holder.launches.count == launchesBefore, "the refused cold swap spawned something")
    }

    /// A shell terminal whose row carries a Claude session id and a non-blank
    /// transcript, exactly as `SessionStart` would leave it for a Claude run by
    /// hand inside the tab.
    private func seedShellTerminalCarryingSessionID(
        _ router: RPCRouter, _ db: TBDDatabase, worktreeID: UUID
    ) async throws -> Terminal {
        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: worktreeID, cmd: "ls", type: .shell)
        ))
        let created = try createResp.decodeResult(Terminal.self)
        #expect(created.kind == .shell)
        let sessionID = UUID().uuidString.lowercased()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tbd-swap-shell-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("\(sessionID).jsonl")
        try #"{"type":"user","message":{"role":"user","content":"hello there"}}"#
            .write(to: file, atomically: true, encoding: .utf8)
        try await db.terminals.updateSession(
            id: created.id, sessionID: sessionID, transcriptPath: file.path)
        return try #require(try await db.terminals.get(id: created.id))
    }

    // MARK: - A tab joined by descent is still the kind of tab it is

    /// The holder-descent join (`HolderDescentIndex`, which `tbd peer list`
    /// walks) places a Claude started inside a SHELL tab in that tab. That is a
    /// view: it writes nothing onto the row, and the row stays a shell tab to
    /// every path that decides whether to resume one. So the tab the join
    /// names is still refused by a swap, and a wake of it resumes nothing —
    /// including in the worst case, where something else has put a session id
    /// on the row.
    @Test("a shell tab joined by descent is still refused by swap and not resumed by wake")
    func shellTabJoinedByDescentIsStillRefusedBySwapAndWake() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let target = try await seedOAuthProfile(db, name: "B")
        let tab = try await db.terminals.create(
            worktreeID: wt.id, tmuxWindowID: "", tmuxPaneID: "",
            label: TerminalLabel.shell, kind: .shell,
            transport: .holder, holderPID: 9000, childPID: 9001)
        // holder → the tab's shell → a launcher → the Claude it started.
        let processes = ProcessTableSnapshot(entries: [
            9000: .init(parent: 1, startedAt: tab.createdAt),
            9001: .init(parent: 9000, startedAt: tab.createdAt),
            9002: .init(parent: 9001, startedAt: tab.createdAt),
            9003: .init(parent: 9002, startedAt: tab.createdAt),
        ])
        func joinedTab() async throws -> UUID? {
            HolderDescentIndex(
                terminals: try await db.terminals.list(), processes: processes
            ).descent(of: 9003)?.terminalID
        }

        #expect(try await joinedTab() == tab.id, "the join did not place the Claude in its tab")
        let afterJoin = try #require(try await db.terminals.get(id: tab.id))
        #expect(afterJoin.claudeSessionID == nil, "the join wrote a session id onto the row")
        #expect(afterJoin.kind == .shell)

        let launchesBefore = holder.launches.count
        let plainSwap = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: tab.id, newProfileID: target.id)))
        #expect(!plainSwap.success, "a joined shell tab was swapped")

        // The worst case: a session id on the shell row all the same.
        try await db.terminals.updateSession(
            id: tab.id, sessionID: "by-hand", transcriptPath: nil)
        #expect(try await joinedTab() == tab.id)
        let swap = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: tab.id, newProfileID: target.id)))
        #expect(!swap.success, "a joined shell tab carrying a session id was swapped")
        #expect(swap.error?.contains("shell") == true, "got: \(swap.error ?? "nil")")

        try await db.terminals.setHibernated(id: tab.id, sessionID: "by-hand", reason: .exited)
        let wake = await router.handle(try RPCRequest(
            method: RPCMethod.terminalWake,
            params: TerminalWakeParams(terminalID: tab.id)))
        #expect(!wake.success, "a joined shell tab was woken as a Claude session")
        #expect(wake.error?.contains("shell") == true, "got: \(wake.error ?? "nil")")

        let after = try #require(try await db.terminals.get(id: tab.id))
        #expect(after.isParked, "the refused wake un-parked the row")
        #expect(after.profileID == nil, "a refused swap re-homed the row")
        #expect(after.holderPID == nil || after.holderPID == 9000,
                "the refused wake recorded a new holder")
        #expect(after.pendingSessionIncarnationID == nil,
                "the refused wake reserved a replacement launch")
        #expect(holder.launches.count == launchesBefore,
                "something was spawned: \(holder.spawned(from: launchesBefore))")
    }

    // MARK: - Swap: unknown token id

    @Test("swap: unknown token id returns error")
    func swapUnknownToken() async throws {
        let (router, db, _) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)

        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        let term = try createResp.decodeResult(Terminal.self)

        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: term.id, newProfileID: UUID())
        ))
        #expect(!swapResp.success)
    }

    // MARK: - Cold profile swap (parked session re-home without waking)

    /// Swapping a PARKED (hibernated) session's profile must NOT wake it:
    /// nothing is spawned or torn down, the profile_id updates, and the parked
    /// timestamps + snapshot are left untouched.
    @Test("cold swap: parked (hibernated) session re-homes profile without respawn")
    func coldSwapParkedDoesNotRespawn() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let a = try await seedOAuthProfile(db, name: "A")
        let b = try await seedOAuthProfile(db, name: "B")
        try await db.config.setDefaultProfileID(a.id)

        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        let term = try createResp.decodeResult(Terminal.self)
        #expect(term.profileID == a.id)

        // Park it (hibernated) with a snapshot backdrop.
        try await db.terminals.setHibernated(
            id: term.id, sessionID: term.claudeSessionID ?? "s", snapshot: "FROZEN")
        let parkedBefore = try await db.terminals.get(id: term.id)
        let hibAt = parkedBefore?.hibernatedAt

        let beforeSwap = holder.launches.count
        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: term.id, newProfileID: b.id)
        ))
        #expect(swapResp.success)
        let result = try swapResp.decodeResult(Terminal.self)

        // profile flipped, but the session stays parked (result reads as parked).
        #expect(result.profileID == b.id)
        #expect(result.isParked, "cold swap must leave the session parked")

        // No spawn of any kind, and the parked session's holder is left alone.
        #expect(holder.launches.count == beforeSwap,
                "cold swap must not spawn; got: \(holder.spawned(from: beforeSwap))")
        #expect(holder.abandonments.isEmpty, "cold swap must not tear the parked session down")

        // Parked timestamps + snapshot untouched.
        let after = try await db.terminals.get(id: term.id)
        #expect(after?.profileID == b.id)
        #expect(after?.hibernatedAt == hibAt, "hibernatedAt must be untouched")
        #expect(after?.suspendedSnapshot == "FROZEN", "snapshot backdrop must survive")
    }

    /// A legacy-parked session (only `suspendedAt` set) also gets a cold swap,
    /// not a respawn.
    @Test("cold swap: legacy-suspended session also re-homes without respawn")
    func coldSwapLegacySuspendedDoesNotRespawn() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let a = try await seedOAuthProfile(db, name: "A")
        let b = try await seedOAuthProfile(db, name: "B")
        try await db.config.setDefaultProfileID(a.id)

        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        let term = try createResp.decodeResult(Terminal.self)

        // Legacy park: only suspendedAt.
        try await db.terminals.setSuspended(id: term.id, sessionID: term.claudeSessionID ?? "s")

        let beforeSwap = holder.launches.count
        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: term.id, newProfileID: b.id)
        ))
        #expect(swapResp.success)
        let result = try swapResp.decodeResult(Terminal.self)
        #expect(result.profileID == b.id)
        #expect(result.isParked)

        #expect(holder.launches.count == beforeSwap,
                "cold swap must not spawn; got: \(holder.spawned(from: beforeSwap))")
        #expect(holder.abandonments.isEmpty, "cold swap must not tear the parked session down")

        let after = try await db.terminals.get(id: term.id)
        #expect(after?.suspendedAt != nil, "legacy suspendedAt stays set (still parked)")
        #expect(after?.profileID == b.id)
    }

    /// After a cold swap, waking the session resumes under the NEW profile's
    /// config dir — verified by the wake's launch carrying B's CLAUDE_CONFIG_DIR.
    @Test("cold swap then wake: resumes under the new profile's config dir")
    func wakeAfterColdSwapUsesNewProfileConfigDir() async throws {
        let (router, db, holder) = makeFixture()
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let a = try await seedOAuthProfile(db, name: "A")
        let b = try await seedOAuthProfile(db, name: "B")
        try await db.config.setDefaultProfileID(a.id)

        let createResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude)
        ))
        let term = try createResp.decodeResult(Terminal.self)
        // Parked as the coordinator's park leaves a holder session: its holder
        // let go first, so the wake below starts a new one. A row parked in the
        // database alone would still name the live session, and the registry
        // refuses a second spawn of a live id.
        let started = try #require(holder.launch(for: term.id))
        let registry = try #require(router.holderRegistry)
        await registry.abandon(terminalID: term.id, handle: started.handle, reason: .park)
        try await db.terminals.setHibernated(id: term.id, sessionID: "sess-cold")

        // Cold swap to B.
        _ = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: term.id, newProfileID: b.id)
        ))
        #expect(try await db.terminals.get(id: term.id)?.profileID == b.id)

        // Now wake via the unified coordinator (the router's own instance),
        // wired to the same holder spawn double the router spawns through.
        await router.hibernationCoordinator.setHolderRegistry(router.holderRegistry)
        let beforeWake = holder.launches.count
        let wakeResult = await router.hibernationCoordinator.wake(terminalID: term.id)
        #expect(wakeResult.isOk, "\(wakeResult)")

        let joined = holder.spawned(from: beforeWake)
        // Wake must launch `claude --resume` under B's config dir. The config
        // dir path embeds the profile's (lowercased) UUID, so asserting B's UUID
        // appears in the launch proves the resume targets B — not A.
        #expect(joined.contains("claude --resume sess-cold"))
        #expect(joined.contains("CLAUDE_CONFIG_DIR="),
                "wake must inject a profile config dir; got: \(joined)")
        #expect(joined.lowercased().contains(b.id.uuidString.lowercased()),
                "wake after cold swap must resume under B's config dir (B's UUID); got: \(joined)")
        #expect(!joined.lowercased().contains(a.id.uuidString.lowercased()),
                "wake must NOT reference A's config dir after a cold swap to B")
    }

    /// A FORK of a parked session is a fork, not a cold swap. It opens a new
    /// tab that resumes the parked conversation with `--fork-session` under
    /// the requested profile's config dir, with the parked transcript copied
    /// into it, and leaves the parked session as it was: on its
    /// own profile, still parked, with the same session and backdrop. The
    /// cold re-home is `.inPlace`'s alone (`coldSwapParkedDoesNotRespawn`).
    /// Both kinds of parked row: hibernated, and legacy suspended.
    @Test("fork of a parked session: a new tab on the new profile, the parked session left on its own",
          arguments: [false, true])
    func forkOfParkedSessionForksAndLeavesItParked(legacySuspended: Bool) async throws {
        // One config-dir manager for the router and the lifecycle, so the
        // test can look inside profile B's config dir for the carried
        // transcript (as `forkFindsTranscriptUnderSourceConfigDir` does).
        let holder = FakeHolderLaunch()
        let registry = makeHolderRegistryDouble(launch: holder)
        let db = try TBDDatabase(inMemory: true)
        defer { Task { await cleanup(db) } }
        let manager = isolatedConfigDirManager()
        defer { try? FileManager.default.removeItem(at: manager.ambientConfigDirectory.deletingLastPathComponent()) }
        var lifecycle = WorktreeLifecycle(
            db: db, git: GitManager(), hooks: HookResolver(),
            configDirManager: manager,
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            leftoverTmuxProbe: .absent)
        lifecycle.holderRegistry = registry
        let router = RPCRouter(
            db: db,
            lifecycle: lifecycle,
            startTime: Date(),
            usageFetcher: StubClaudeUsageFetcher(),
            configDirManager: manager,
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            actuationLog: makeTestActuationLog())
        router.holderRegistry = registry
        let (_, wt) = try await seedRepoAndWorktree(db)
        let a = try await seedOAuthProfile(db, name: "A")
        let b = try await seedOAuthProfile(db, name: "B")
        try await db.config.setDefaultProfileID(a.id)

        let oldTerm = try await seedNonBlankClaudeTerminal(router, db, worktreeID: wt.id)
        #expect(oldTerm.profileID == a.id)
        let sessionID = try #require(oldTerm.claudeSessionID)
        if legacySuspended {
            try await db.terminals.setSuspended(id: oldTerm.id, sessionID: sessionID, snapshot: "FROZEN")
        } else {
            try await db.terminals.setHibernated(id: oldTerm.id, sessionID: sessionID, snapshot: "FROZEN")
        }
        let parked = try #require(try await db.terminals.get(id: oldTerm.id))
        #expect(parked.isParked)
        let transcriptPath = try #require(parked.transcriptPath)
        let transcript = URL(fileURLWithPath: transcriptPath)
        defer { try? FileManager.default.removeItem(at: transcript.deletingLastPathComponent()) }

        let beforeSwap = holder.launches.count
        let swapResp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSwapProfile,
            params: TerminalSwapProfileParams(terminalID: oldTerm.id, newProfileID: b.id, mode: .fork)
        ))
        #expect(swapResp.success, "\(swapResp.error ?? "")")
        let forked = try swapResp.decodeResult(TBDShared.Terminal.self)

        // A new tab, awake, on B.
        #expect(forked.id != oldTerm.id, "the fork answered with the parked session's own row")
        #expect(forked.profileID == b.id)
        #expect(!forked.isParked)
        let rows = try await db.terminals.list(worktreeID: wt.id)
        let rowIDs = Set(rows.map { $0.id })
        let expectedRowIDs: Set<UUID> = [oldTerm.id, forked.id]
        #expect(rowIDs == expectedRowIDs, "the fork did not leave exactly the parked row and one new row")

        // It resumes the parked conversation as a fork, in one new session,
        // and never touches the parked one.
        let forkedIDs = holder.launches.dropFirst(beforeSwap).map { $0.terminalID }
        #expect(forkedIDs == [forked.id], "the fork did not start exactly one new session")
        let joined = holder.spawned(from: beforeSwap)
        #expect(joined.contains("claude --resume \(sessionID)"), "got: \(joined)")
        #expect(joined.contains("--fork-session"), "got: \(joined)")
        let abandonedIDs = holder.abandonments.map { $0.terminalID }
        #expect(!abandonedIDs.contains(oldTerm.id), "the fork tore down the parked session")

        // The new tab runs under B's config dir. The config dir path embeds
        // the profile's lowercased UUID, so B's UUID in the spawn, and A's
        // absent from it, shows the resume targets B and not the parked
        // session's own profile.
        #expect(joined.contains("CLAUDE_CONFIG_DIR="), "the fork injected no config dir; got: \(joined)")
        #expect(joined.lowercased().contains(b.id.uuidString.lowercased()),
                "the fork must run under B's config dir (B's UUID); got: \(joined)")
        #expect(!joined.lowercased().contains(a.id.uuidString.lowercased()),
                "the fork must not run under the parked session's own config dir (A's UUID); got: \(joined)")

        // The parked transcript was carried into B's config dir, at the same
        // project dir and file name, so the resume under B finds the
        // conversation. It is a copy: the parked session's file stays.
        let carried = manager.configDirectory(forProfileID: b.id)
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(transcript.deletingLastPathComponent().lastPathComponent, isDirectory: true)
            .appendingPathComponent(transcript.lastPathComponent)
        #expect(FileManager.default.fileExists(atPath: carried.path),
                "the parked transcript was not carried into B's config dir at \(carried.path)")
        #expect(FileManager.default.fileExists(atPath: transcript.path),
                "the fork moved the parked transcript instead of copying it")

        // The parked session is as it was.
        let after = try #require(try await db.terminals.get(id: oldTerm.id))
        #expect(after.profileID == a.id, "the fork moved the parked session to the fork's profile")
        #expect(after.isParked, "the fork woke the parked session")
        #expect(after.hibernatedAt == parked.hibernatedAt)
        #expect(after.suspendedAt == parked.suspendedAt)
        #expect(after.suspendedSnapshot == "FROZEN", "the parked backdrop must survive the fork")
        #expect(after.claudeSessionID == sessionID)
        #expect(after.transcriptPath == parked.transcriptPath)
    }

    // MARK: - Login sessions (Settings → "Open login session")

    /// Every delta the router broadcast, decoded.
    final class DeltaRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _deltas: [StateDelta] = []
        var profilesChangedCount: Int {
            lock.lock(); defer { lock.unlock() }
            return _deltas.filter {
                if case .modelProfilesChanged = $0 { return true }
                return false
            }.count
        }
        func record(_ delta: StateDelta) {
            lock.lock(); defer { lock.unlock() }
            _deltas.append(delta)
        }
    }

    private struct LoginFixture {
        let router: RPCRouter
        let db: TBDDatabase
        let holder: FakeHolderLaunch
        let deltas: DeltaRecorder
        let configDirManager: ClaudeProfileConfigDirManager
    }

    /// Writes the account email Claude Code records after `/login` into the
    /// profile's isolated config dir, which is what makes it logged in.
    private static func logIn(
        _ profile: ModelProfile, in configDirManager: ClaudeProfileConfigDirManager
    ) throws {
        let configDir = configDirManager.configDirectory(forProfileID: profile.id)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try Data(#"{"oauthAccount":{"emailAddress":"person@acme.example"}}"#.utf8)
            .write(to: configDir.appendingPathComponent(".claude.json"))
    }

    /// Fixture whose identity watcher is test-tuned (50 ms poll, bounded life
    /// so tests don't leave 30-minute poll tasks behind), whose sessions open
    /// on a holder spawn double, and whose broadcasts are recorded.
    ///
    /// `identityPollTimeout` is short by default: only the badge test needs the
    /// watcher alive long enough to see a credential appear.
    ///
    /// `touches`, when given, gets every seam `HolderTouchRecorder` covers:
    /// the router's and the lifecycle's process seams, passed at their
    /// initializers, the router's screen and input seams, and the registry,
    /// which still spawns through the fixture's holder spawn double.
    private func makeLoginFixture(
        identityPollTimeout: Duration = .milliseconds(250),
        touches: HolderTouchRecorder? = nil
    ) async -> LoginFixture {
        let db = try! TBDDatabase(inMemory: true)
        let configDirManager = isolatedConfigDirManager()
        let subscriptions = StateSubscriptionManager()
        let deltas = DeltaRecorder()
        subscriptions.addSubscriber { data in
            if let delta = try? JSONDecoder().decode(StateDelta.self, from: data) {
                deltas.record(delta)
            }
            return true
        }
        let holder = FakeHolderLaunch()
        // Typed as the initializers take them, and chosen here rather than
        // inside the calls, so the calls infer nothing.
        let registry: HolderRegistry
        let processSignaller: any ProcessSignaller
        let processTableReader: @Sendable () -> ProcessTableSnapshot?
        if let touches {
            registry = await touches.registryDouble(launch: holder)
            processSignaller = touches.signaller
            processTableReader = touches.processTableReader
        } else {
            registry = makeHolderRegistryDouble(launch: holder)
            processSignaller = ProductionProcessSignaller()
            processTableReader = { ProcessTableSnapshot.read() }
        }
        var lifecycle = WorktreeLifecycle(
            db: db, git: GitManager(), hooks: HookResolver(),
            configDirManager: configDirManager,
            processSignaller: processSignaller,
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            leftoverTmuxProbe: .absent)
        lifecycle.holderRegistry = registry
        let router = RPCRouter(
            db: db,
            lifecycle: lifecycle,
            startTime: Date(),
            subscriptions: subscriptions,
            usageFetcher: StubClaudeUsageFetcher(),
            configDirManager: configDirManager,
            loginSessions: LoginSessionCoordinator(delays: .init(
                identityPollInterval: .milliseconds(50),
                identityPollTimeout: identityPollTimeout
            )),
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            processSignaller: processSignaller,
            actuationLog: makeTestActuationLog(),
            processTableReader: processTableReader
        )
        router.holderRegistry = registry
        touches?.install(on: router)
        return LoginFixture(
            router: router, db: db, holder: holder, deltas: deltas, configDirManager: configDirManager)
    }

    /// Carries the observed count on the primary failure line
    /// (assertion-hygiene rule 4 in `Tests/CLAUDE.md`).
    private struct BadgeRefreshTimeout: Error, CustomStringConvertible {
        let baseline: Int
        let observed: Int
        let timeout: Duration
        var description: String {
            "no .modelProfilesChanged broadcast after the credential appeared — "
                + "observed \(observed) against a baseline of \(baseline) after polling up to \(timeout)"
        }
    }

    /// REGRESSION (profile env clobbered by shell rc files): the profile's
    /// CLAUDE_CONFIG_DIR must ride in the shell command as an inline `export`
    /// (post-rc, can't be clobbered by ~/.zshenv account switchers), not only
    /// as process env. Also pins the login-session shape: label=login,
    /// profileID persisted on the DB row.
    @Test("login session: label=login, profileID persisted, config dir inline-exported")
    func loginSessionSpawn() async throws {
        let fixture = await makeLoginFixture()
        let (router, db, holder) = (fixture.router, fixture.db, fixture.holder)
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let profile = try await seedOAuthProfile(db, name: "Login")

        let resp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: .claude,
                overrideProfileID: profile.id, loginSession: true
            )
        ))
        #expect(resp.success)
        let term = try resp.decodeResult(Terminal.self)
        #expect(term.label == TerminalLabel.login)
        #expect(term.profileID == profile.id)

        // The DB row is persisted with the profile id (no ghost terminals).
        let row = try #require(try await db.terminals.get(id: term.id))
        #expect(row.profileID == profile.id)
        #expect(row.label == TerminalLabel.login)

        // Inline export survives rc files; the process env carries it too.
        let launch = try #require(holder.launch(for: term.id))
        #expect(launch.commandLine?.contains("export CLAUDE_CONFIG_DIR=") == true)
        #expect(launch.request.environment["CLAUDE_CONFIG_DIR"] != nil)
    }

    /// Branch guard: the same spawn WITHOUT the loginSession flag keeps the
    /// normal Claude Code label. Outside a login session an explicit OAuth
    /// profile must be logged in, so this one is.
    @Test("login session flag off: label stays Claude Code")
    func loginSessionFlagOff() async throws {
        let fixture = await makeLoginFixture()
        let (router, db) = (fixture.router, fixture.db)
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let profile = try await seedOAuthProfile(db, name: "Plain")
        try Self.logIn(profile, in: fixture.configDirManager)

        let resp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: .claude, overrideProfileID: profile.id
            )
        ))
        #expect(resp.success)
        let term = try resp.decodeResult(Terminal.self)
        #expect(term.label == TerminalLabel.claudeCode)
    }

    /// A login tab is a credentials errand, never a titled session: it keeps
    /// the bare display name as its `--name` (what every spawn passed before
    /// tab suffixes), takes no number, records no title, and is never handed
    /// one on a prompt. See docs/specs/2026-10-14-session-title-sync-design.md.
    @Test("login session: bare --name, never recorded, counted or titled on a prompt")
    func loginSessionIsNeverTitled() async throws {
        let fixture = await makeLoginFixture()
        let (router, db, holder) = (fixture.router, fixture.db, fixture.holder)
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let profile = try await seedOAuthProfile(db, name: "Login")
        // An existing Claude tab, so a login tab that took a position would be
        // second and get ` · 2`.
        _ = try await db.terminals.create(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            worktreeID: wt.id, tmuxWindowID: "@seed", tmuxPaneID: "%seed",
            label: TerminalLabel.claudeCode, claudeSessionID: UUID().uuidString, kind: .claude)
        let titles = router.lifecycle.sessionTitles

        let resp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: .claude,
                overrideProfileID: profile.id, loginSession: true)))
        #expect(resp.success)
        let login = try resp.decodeResult(Terminal.self)
        #expect(holder.spawnedArgv().contains("--name 'wt'"))
        #expect(!holder.spawnedArgv().contains("--name 'wt · "))
        #expect(await titles.lastApplied(terminalID: login.id) == nil)
        #expect(await titles.isReserved(terminalID: login.id) == false)

        // A prompt from the login tab asks for a title and gets none.
        let prompt = await router.handle(try RPCRequest(
            method: RPCMethod.terminalSessionTitle,
            params: TerminalSessionTitleParams(
                terminalID: login.id,
                sessionIncarnationID: login.sessionIncarnationID)))
        #expect(prompt.success)
        #expect(try prompt.decodeResult(TerminalSessionTitleResult.self).sessionTitle == nil)
        #expect(await titles.lastApplied(terminalID: login.id) == nil)

        // The open login tab holds no number: the next Claude tab is second.
        // That tab is not a login session, so its profile must be logged in.
        try Self.logIn(profile, in: fixture.configDirManager)
        let next = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: .claude, overrideProfileID: profile.id)))
        #expect(next.success)
        #expect(holder.spawnedArgv().contains("--name 'wt · 2'"))
    }

    @Test("login session: missing/unknown profile fails loud, nothing spawned")
    func loginSessionUnknownProfile() async throws {
        let fixture = await makeLoginFixture()
        let (router, db, holder) = (fixture.router, fixture.db, fixture.holder)
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)
        let missing = UUID()

        let resp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: .claude,
                overrideProfileID: missing, loginSession: true
            )
        ))
        #expect(!resp.success)
        #expect(resp.error == "Model profile \(missing.uuidString) does not exist. Run tbd profile list to see the profiles.")
        // Nothing was spawned and no row inserted.
        #expect(holder.launches.isEmpty)
        #expect(try await db.terminals.list(worktreeID: wt.id).isEmpty)
    }

    @Test("login session: requires overrideProfileID")
    func loginSessionRequiresProfile() async throws {
        let fixture = await makeLoginFixture()
        let (router, db) = (fixture.router, fixture.db)
        defer { Task { await cleanup(db) } }
        let (_, wt) = try await seedRepoAndWorktree(db)

        let resp = await router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(worktreeID: wt.id, type: .claude, loginSession: true)
        ))
        #expect(!resp.success)
        #expect(resp.error?.contains("require a profile") == true)
    }

    /// A login tab is left to the person: the daemon neither reads its screen
    /// nor types into it. The badge-flip test below is the positive leg — the
    /// same spawn does arm the identity watcher.
    ///
    /// The fixture wires every seam `HolderTouchRecorder` covers into
    /// `touches`: the router's screen resolver and injection courier, its
    /// process probes and process-table reader, the lifecycle's signaller, and
    /// the registry's own signaller and adoptions. The last assertion
    /// shows each of them was wired, so the empty record speaks for all of
    /// them.
    @Test("login session: the screen is never read and nothing is typed into it")
    func loginSessionTypesNothing() async throws {
        let touches = HolderTouchRecorder()
        let fixture = await makeLoginFixture(touches: touches)
        defer { Task { await cleanup(fixture.db) } }
        let (_, wt) = try await seedRepoAndWorktree(fixture.db)
        let profile = try await seedOAuthProfile(fixture.db, name: "Manual")

        let resp = await fixture.router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: .claude,
                overrideProfileID: profile.id, loginSession: true
            )
        ))
        #expect(resp.success, "\(resp.error ?? "")")
        let term = try resp.decodeResult(Terminal.self)
        #expect(term.label == TerminalLabel.login)
        #expect(fixture.holder.launches.map(\.terminalID) == [term.id])

        // Anything armed by the spawn has had the whole window to act on the
        // session. Three seconds is sized against a pump of the shape this
        // guards against — a first read after a 2 s settle, then a 1 s poll —
        // which would read and type inside it. Wall time rather than a virtual
        // clock because nothing on the spawn path sleeps for a test to advance
        // past: a clock-driven window would only cover a pump that happened to
        // sleep on the same clock.
        //
        // `pollUntilTrue` bounds the window by reading `ContinuousClock`, so
        // it lasts three seconds of wall time however late each poll sleep
        // resumes under load. A cancelled wait still read the condition
        // fresh, so only `.satisfied` means the session was touched.
        let touched = await pollUntilTrue(timeout: .seconds(3), pollInterval: .milliseconds(50)) {
            !touches.events.isEmpty
        }
        #expect(touched != .satisfied,
                "the login session's screen was read or typed into: \(touches.events)")
        #expect(touches.events.isEmpty)

        // The control: every seam the empty record above speaks for was
        // wired on this fixture, so reaching it would have recorded.
        let unwired = await touches.unwiredSeams(of: fixture.router)
        #expect(unwired.isEmpty,
                "left unwired, so the empty record says nothing about them: \(unwired)")
    }

    /// The identity watcher is what a login tab still arms: once the profile's
    /// isolated `.claude.json` gains an `oauthAccount`, the daemon broadcasts
    /// `.modelProfilesChanged` so the Settings badge flips to "Logged in as …".
    @Test("login session: the badge refresh fires when the profile's credential appears")
    func loginSessionIdentityWatcherBroadcasts() async throws {
        let fixture = await makeLoginFixture(identityPollTimeout: TestDeadlines.saturatedPass)
        defer { Task { await cleanup(fixture.db) } }
        let (_, wt) = try await seedRepoAndWorktree(fixture.db)
        let profile = try await seedOAuthProfile(fixture.db, name: "Badge")

        let resp = await fixture.router.handle(try RPCRequest(
            method: RPCMethod.terminalCreate,
            params: TerminalCreateParams(
                worktreeID: wt.id, type: .claude,
                overrideProfileID: profile.id, loginSession: true
            )
        ))
        #expect(resp.success, "\(resp.error ?? "")")
        let baseline = fixture.deltas.profilesChangedCount

        // Not logged in yet — the watcher is polling and has nothing to say.
        #expect(fixture.configDirManager.loginIdentity(forProfileID: profile.id) == nil)

        // The person completes `/login`: Claude writes the account into the
        // profile's isolated config dir.
        let configDir = fixture.configDirManager.configDirectory(forProfileID: profile.id)
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let claudeJSON = #"{"oauthAccount":{"emailAddress":"person@acme.example"}}"#
        try Data(claudeJSON.utf8).write(to: configDir.appendingPathComponent(".claude.json"))

        // The deadline is the shared saturated-pass budget, not a literal: the
        // broadcast comes from the coordinator's own detached watcher task,
        // which runs on the cooperative pool behind the whole fast pass
        // (`gateHoldingTask` in `Tests/TestSupport/BoundedGateSupport.swift`).
        let refreshed = await pollUntilTrue(
            timeout: TestDeadlines.saturatedPass, pollInterval: .milliseconds(10)
        ) {
            fixture.deltas.profilesChangedCount > baseline
        }
        if refreshed == .timedOut {
            Issue.record(BadgeRefreshTimeout(
                baseline: baseline,
                observed: fixture.deltas.profilesChangedCount,
                timeout: TestDeadlines.saturatedPass))
        }
    }
}
}
