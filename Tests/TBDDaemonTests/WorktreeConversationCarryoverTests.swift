import Foundation
import DaemonTestSupport
import TestSupport
import Testing
@testable import TBDDaemonLib
@testable import TBDShared

// Tier 2: uses temporary Git repositories and filesystem-backed transcript and
// note content.
//
// Nested under TBDHomeSerialized because isolateTBDHome() mutates TBD_HOME.
extension TBDHomeSerialized {
@Suite("Worktree conversation carryover")
struct WorktreeConversationCarryoverTests {
    @Test func inlineCreateCarriesConversationIntoForkedClaudePrimary() async throws {
        let (_, cleanup) = isolateTBDHome()
        defer { cleanup() }
        let (tempDir, repoDir) = try await createTestRepo()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = try TBDDatabase(inMemory: true)
        try await db.config.setPrimaryAgentPreference(.codex)
        let holder = FakeHolderLaunch()
        let claudeHome = tempDir.appendingPathComponent("claude-home", isDirectory: true)
        let lifecycle = makeCarryoverLifecycle(
            db: db, holder: holder, claudeHome: claudeHome
        )
        let repo = try await makeTestRepo(db: db, tempDir: tempDir, repoDir: repoDir)
        let pending = try await lifecycle.beginCreateWorktree(repoID: repo.id)

        let sourceSessionID = UUID().uuidString
        let notesSeed = "# Revived conversation\n\nSource session: `\(sourceSessionID)`\n"
        let carryover = ConversationCarryover(
            sourceSessionID: sourceSessionID,
            notesSeed: notesSeed
        )
        try writeSourceTranscript(
            sessionID: sourceSessionID, projectsRoot: claudeHome.appendingPathComponent("projects")
        )

        let completion = try await lifecycle.completeCreateWorktree(
            worktreeID: pending.id,
            primaryAgentPreference: .codex,
            carryover: carryover
        )
        guard case .ready = completion else {
            Issue.record("expected inline create to complete synchronously")
            return
        }

        try await assertCarriedConversation(
            db: db,
            holder: holder,
            worktree: pending,
            sourceSessionID: sourceSessionID,
            notesSeed: notesSeed,
            projectsRoot: claudeHome.appendingPathComponent("projects")
        )
    }

    /// A Claude carryover starts its primary with `--fork-session`: a new
    /// session id, never a second agent on the source. So its spawn asks no
    /// resume gate (`TmuxResumeGate`), and the create goes ahead while an
    /// unparked tmux row and a mark both name the source session and the
    /// probe says their servers may run.
    @Test func aClaudeCarryoverAsksNoResumeGateWhileATmuxRowCarriesTheSourceSession() async throws {
        let (_, cleanup) = isolateTBDHome()
        defer { cleanup() }
        let (tempDir, repoDir) = try await createTestRepo()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = try TBDDatabase(inMemory: true)
        let holder = FakeHolderLaunch()
        let claudeHome = tempDir.appendingPathComponent("claude-home", isDirectory: true)
        var lifecycle = makeCarryoverLifecycle(
            db: db, holder: holder, claudeHome: claudeHome
        )
        let probe = RecordingLeftoverTmuxProbe { _ in .running }
        lifecycle.leftoverTmuxProbe = probe.probe
        let repo = try await makeTestRepo(db: db, tempDir: tempDir, repoDir: repoDir)
        let pending = try await lifecycle.beginCreateWorktree(repoID: repo.id)

        let sourceSessionID = UUID().uuidString
        try writeSourceTranscript(
            sessionID: sourceSessionID, projectsRoot: claudeHome.appendingPathComponent("projects")
        )
        let source = try await db.worktrees.create(
            repoID: repo.id, name: "acme-source", branch: "tbd/acme-source",
            path: tempDir.appendingPathComponent("acme-source").path,
            tmuxServer: "tbd-acme-source")
        let created = try await db.terminals.create(
            worktreeID: source.id, tmuxWindowID: "@1", tmuxPaneID: "%1",
            label: TerminalLabel.claudeCode, claudeSessionID: sourceSessionID, kind: .claude,
            transport: .tmux)
        let tmuxRow = try #require(try await db.terminals.get(id: created.id))
        try await db.terminalHistory.recordLiveTmuxClose(
            terminal: Terminal(
                worktreeID: source.id, tmuxWindowID: "@2", tmuxPaneID: "%2",
                claudeSessionID: sourceSessionID, kind: .claude),
            server: source.tmuxServer)
        #expect(try await db.terminals.liveTmuxServers(sessionIDs: [sourceSessionID])
            == [source.tmuxServer])
        #expect(try await db.terminalHistory.liveOnTmuxServers(sessionIDs: [sourceSessionID])
            == [source.tmuxServer])

        let completion = try await lifecycle.completeCreateWorktree(
            worktreeID: pending.id,
            carryover: ConversationCarryover(
                sourceSessionID: sourceSessionID, notesSeed: "# Revived conversation\n")
        )
        guard case .ready = completion else {
            Issue.record("expected inline create to complete synchronously")
            return
        }

        let claude = try #require(
            try await db.terminals.list(worktreeID: pending.id).first { $0.kind == .claude })
        #expect(claude.transport == .holder)
        let command = try #require(claudeCommandLine(holder))
        #expect(command.contains("--resume \(sourceSessionID)"), "\(command)")
        #expect(command.contains("--fork-session"), "\(command)")
        #expect(probe.servers.isEmpty, "the carryover asked the resume gate: \(probe.servers)")
        #expect(try await db.terminals.get(id: tmuxRow.id) == tmuxRow)
    }

    @Test func preSessionCreateCarriesConversationAfterHookCompletes() async throws {
        let (_, cleanup) = isolateTBDHome()
        defer { cleanup() }
        let (tempDir, repoDir) = try await createTestRepo()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = try TBDDatabase(inMemory: true)
        try await db.config.setPrimaryAgentPreference(.codex)
        let holder = FakeHolderLaunch()
        let claudeHome = tempDir.appendingPathComponent("claude-home", isDirectory: true)
        let lifecycle = makeCarryoverLifecycle(
            db: db, holder: holder, claudeHome: claudeHome
        )
        let repo = try await makeTestRepo(db: db, tempDir: tempDir, repoDir: repoDir)
        try await installPreSessionHook(repoDir: repoDir)
        let pending = try await lifecycle.beginCreateWorktree(repoID: repo.id)

        let sourceSessionID = UUID().uuidString
        let notesSeed = "# Revived conversation\n\nSource session: `\(sourceSessionID)`\n"
        let carryover = ConversationCarryover(
            sourceSessionID: sourceSessionID,
            notesSeed: notesSeed
        )
        try writeSourceTranscript(
            sessionID: sourceSessionID, projectsRoot: claudeHome.appendingPathComponent("projects")
        )

        let completion = try await lifecycle.completeCreateWorktree(
            worktreeID: pending.id,
            primaryAgentPreference: .codex,
            carryover: carryover
        )
        guard case .preSessionPending(let phase3) = completion else {
            Issue.record("expected pre-session create to return its phase-3 task")
            return
        }
        try writeMarker(worktreeID: pending.id, exitCode: 0)
        await phase3.value

        try await assertCarriedConversation(
            db: db,
            holder: holder,
            worktree: pending,
            sourceSessionID: sourceSessionID,
            notesSeed: notesSeed,
            projectsRoot: claudeHome.appendingPathComponent("projects")
        )
    }

    @Test func ordinaryCreateKeepsConfiguredPrimaryWithoutNotes() async throws {
        let (_, cleanup) = isolateTBDHome()
        defer { cleanup() }
        let (tempDir, repoDir) = try await createTestRepo()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = try TBDDatabase(inMemory: true)
        try await db.config.setPrimaryAgentPreference(.codex)
        let lifecycle = makeCarryoverLifecycle(
            db: db,
            holder: FakeHolderLaunch(),
            claudeHome: tempDir.appendingPathComponent("claude-home", isDirectory: true)
        )
        let repo = try await makeTestRepo(db: db, tempDir: tempDir, repoDir: repoDir)
        let pending = try await lifecycle.beginCreateWorktree(repoID: repo.id)

        _ = try await lifecycle.completeCreateWorktree(
            worktreeID: pending.id,
            carryover: nil
        )

        let terminals = try await db.terminals.list(worktreeID: pending.id)
        #expect(terminals.filter { $0.kind == .codex }.count == 1)
        #expect(terminals.allSatisfy { $0.kind != .claude })
        #expect(try await db.notes.list(worktreeID: pending.id).isEmpty)
    }

    /// An ordinary archived-session resume never carried an initial prompt, and
    /// still must not — even when the caller supplies one. Guards the
    /// precedence in `spawnPrimaryTerminals`, which is the expression the
    /// carryover-prompt removal edited.
    @Test func archivedSessionResumeStillSendsNoInitialPrompt() async throws {
        let (_, cleanup) = isolateTBDHome()
        defer { cleanup() }
        let (tempDir, repoDir) = try await createTestRepo()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = try TBDDatabase(inMemory: true)
        let holder = FakeHolderLaunch()
        let claudeHome = tempDir.appendingPathComponent("claude-home", isDirectory: true)
        let lifecycle = makeCarryoverLifecycle(
            db: db, holder: holder, claudeHome: claudeHome
        )
        let repo = try await makeTestRepo(db: db, tempDir: tempDir, repoDir: repoDir)
        // Display name deliberately differs from `name`: the `--name` assertion
        // below would pass on either if they matched.
        let worktree = try await db.worktrees.create(
            repoID: repo.id,
            name: "resume-source",
            displayName: "Resume Source",
            branch: "tbd/resume-source",
            path: tempDir.appendingPathComponent("resume-source").path,
            tmuxServer: "tbd-test"
        )

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: worktree,
            repo: repo,
            skipClaude: false,
            archivedClaudeSessions: ["ARCHIVED-1"],
            initialPrompt: "caller prompt that a resume must ignore",
            preSessionTerminalID: nil
        )

        let command = try #require(claudeCommandLine(holder))
        #expect(command.contains("--resume ARCHIVED-1"))
        #expect(!command.contains("--fork-session"))
        #expect(
            isPromptFreeResumeInvocation(command, forkSession: false),
            "archived-session resume must carry no trailing prompt argument: \(command)"
        )
        // The one positive assertion on a REAL spawn path that `--name` is
        // emitted at all. `sessionName:` has a nil default, so dropping it from
        // a call site compiles, changes behaviour, and is invisible to the
        // builder unit tests and to the whitelist above (which makes `--name`
        // optional by design — it must tolerate the non-claude branches).
        #expect(
            command.contains("--name 'Resume Source'"),
            "resume spawn must announce the worktree display name: \(command)"
        )
    }

    /// A real spawn path carries `--chrome` exactly when the operator's
    /// setting resolves on: untouched (NULL, the shipped default), chosen on,
    /// and chosen off. The builder unit tests pass `chrome:` themselves, so
    /// only a real spawn path shows that a call site passes the setting it read.
    @Test(arguments: [nil, true, false] as [Bool?])
    func archivedSessionResumeFollowsTheChromeSetting(_ choice: Bool?) async throws {
        let (_, cleanup) = isolateTBDHome()
        defer { cleanup() }
        let (tempDir, repoDir) = try await createTestRepo()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = try TBDDatabase(inMemory: true)
        if let choice { try await db.config.setClaudeChromeEnabled(choice) }
        let holder = FakeHolderLaunch()
        let claudeHome = tempDir.appendingPathComponent("claude-home", isDirectory: true)
        let lifecycle = makeCarryoverLifecycle(
            db: db, holder: holder, claudeHome: claudeHome
        )
        let repo = try await makeTestRepo(db: db, tempDir: tempDir, repoDir: repoDir)
        let worktree = try await db.worktrees.create(
            repoID: repo.id,
            name: "chrome-source",
            displayName: "Chrome Source",
            branch: "tbd/chrome-source",
            path: tempDir.appendingPathComponent("chrome-source").path,
            tmuxServer: "tbd-test"
        )

        _ = try await lifecycle.spawnPrimaryTerminals(
            worktree: worktree,
            repo: repo,
            skipClaude: false,
            archivedClaudeSessions: ["ARCHIVED-1"],
            initialPrompt: nil,
            preSessionTerminalID: nil
        )

        let command = try #require(claudeCommandLine(holder))
        let expected = choice ?? Config.claudeChromeEnabledDefault
        #expect(command.contains(" --chrome") == expected, "\(command)")
        #expect(!command.contains("--no-chrome"), "\(command)")
    }

    /// The other side of the same expression: a fresh Claude create still
    /// delivers the caller's initial prompt as its trailing argument.
    @Test func freshClaudeCreateStillSendsItsInitialPrompt() async throws {
        let (_, cleanup) = isolateTBDHome()
        defer { cleanup() }
        let (tempDir, repoDir) = try await createTestRepo()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let db = try TBDDatabase(inMemory: true)
        try await db.config.setPrimaryAgentPreference(.claude)
        let holder = FakeHolderLaunch()
        let lifecycle = makeCarryoverLifecycle(
            db: db,
            holder: holder,
            claudeHome: tempDir.appendingPathComponent("claude-home", isDirectory: true)
        )
        let repo = try await makeTestRepo(db: db, tempDir: tempDir, repoDir: repoDir)
        let pending = try await lifecycle.beginCreateWorktree(repoID: repo.id)

        _ = try await lifecycle.completeCreateWorktree(
            worktreeID: pending.id,
            initialPrompt: "do the thing",
            carryover: nil
        )

        let command = try #require(claudeCommandLine(holder))
        #expect(command.contains("--session-id "))
        #expect(!command.contains("--resume "))
        #expect(command.hasSuffix(" 'do the thing'"))
    }

    /// Self-test for `isPromptFreeResumeInvocation`, which this suite and
    /// `WorktreeReviveFreshTests` both assert spawns with: it must actually
    /// reject a trailing prompt, or every one of those assertions would pass
    /// vacuously.
    @Test func promptFreeGuardRejectsATrailingPromptArgument() {
        let base = "export CLAUDE_CONFIG_DIR='/tmp/cfg'; claude --resume ABC-123"
            + " --fork-session --dangerously-skip-permissions --settings '/tmp/overlay.json'"
        #expect(isPromptFreeResumeInvocation(base, forkSession: true))
        #expect(!isPromptFreeResumeInvocation(base + " 'You have been moved.'", forkSession: true))
        #expect(!isPromptFreeResumeInvocation(base + " 'anything at all'", forkSession: true))

        // `--name '<worktree display name>'` is a permitted flag, not a
        // positional — its quoted value must not smuggle a prompt past the
        // guard, so the trailing-argument rejection still has to hold with it
        // present.
        let named = "export CLAUDE_CONFIG_DIR='/tmp/cfg'; claude --resume ABC-123"
            + " --fork-session --dangerously-skip-permissions --name 'acme-worker'"
            + " --settings '/tmp/overlay.json'"
        #expect(isPromptFreeResumeInvocation(named, forkSession: true))
        #expect(!isPromptFreeResumeInvocation(named + " 'You have been moved.'", forkSession: true))

        // A display name containing an apostrophe is escaped as `'acme'\''s'`.
        // The guard must accept that shape (or it would report a conforming
        // command as non-conforming) and must still reject a trailing prompt
        // after it — the escape must not become a hole.
        let escaped = "export CLAUDE_CONFIG_DIR='/tmp/cfg'; claude --resume ABC-123"
            + " --fork-session --dangerously-skip-permissions --name 'acme'\\''s worktree'"
            + " --settings '/tmp/overlay.json'"
        #expect(isPromptFreeResumeInvocation(escaped, forkSession: true))
        #expect(!isPromptFreeResumeInvocation(escaped + " 'You have been moved.'", forkSession: true))
        #expect(!isPromptFreeResumeInvocation(escaped + " 'anything at all'", forkSession: true))

        // `--chrome` is a permitted flag (on by default), not a positional:
        // with it present the trailing-argument rejection still has to hold.
        let chrome = "export CLAUDE_CONFIG_DIR='/tmp/cfg'; claude --resume ABC-123"
            + " --fork-session --dangerously-skip-permissions --chrome --name 'acme-worker'"
            + " --settings '/tmp/overlay.json'"
        #expect(isPromptFreeResumeInvocation(chrome, forkSession: true))
        #expect(!isPromptFreeResumeInvocation(chrome + " 'You have been moved.'", forkSession: true))

        // With the skip-permissions setting off the command carries no
        // permission flag at all, with or without `--chrome`; the shape still
        // conforms and a trailing prompt is still rejected.
        let prompting = "export CLAUDE_CONFIG_DIR='/tmp/cfg'; claude --resume ABC-123"
            + " --fork-session --name 'acme-worker' --settings '/tmp/overlay.json'"
        #expect(isPromptFreeResumeInvocation(prompting, forkSession: true))
        #expect(!isPromptFreeResumeInvocation(prompting + " 'You have been moved.'", forkSession: true))
        let promptingChrome = "export CLAUDE_CONFIG_DIR='/tmp/cfg'; claude --resume ABC-123"
            + " --fork-session --chrome --name 'acme-worker' --settings '/tmp/overlay.json'"
        #expect(isPromptFreeResumeInvocation(promptingChrome, forkSession: true))
        #expect(!isPromptFreeResumeInvocation(promptingChrome + " 'You have been moved.'", forkSession: true))
    }

    /// Spawns go to the holder spawn double (`holder.launches`), and a hook
    /// tab's job reads as running until the test writes its marker: the
    /// double's pids name no process.
    private func makeCarryoverLifecycle(
        db: TBDDatabase,
        holder: FakeHolderLaunch,
        claudeHome: URL
    ) -> WorktreeLifecycle {
        var lifecycle = WorktreeLifecycle(
            db: db,
            git: GitManager(),
            hooks: HookResolver(),
            configDirManager: ClaudeProfileConfigDirManager(
                baseDirectory: claudeHome.appendingPathComponent("profiles", isDirectory: true),
                hostBaseDirectory: claudeHome
            ),
            preSessionPollInterval: 0.05,
            processSignaller: ScriptedLivenessSignaller.doubleJobsRunning,
            codexExecutableResolver: CodexLaunchTestStub.executableResolver,
            codexHomeEnsurer: CodexLaunchTestStub.homeEnsurer,
            leftoverTmuxProbe: .absent
        )
        lifecycle.holderRegistry = makeHolderRegistryDouble(launch: holder)
        return lifecycle
    }

    /// The command line of the first spawn that runs claude.
    private func claudeCommandLine(_ holder: FakeHolderLaunch) -> String? {
        holder.launches.compactMap(\.commandLine).first { $0.contains("claude ") }
    }

    private func writeSourceTranscript(sessionID: String, projectsRoot: URL) throws {
        let source = projectsRoot
            .appendingPathComponent("source-project", isDirectory: true)
            .appendingPathComponent("\(sessionID).jsonl")
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try #"{"type":"user","message":{"content":"source conversation"}}"#
            .write(to: source, atomically: true, encoding: .utf8)
    }

    private func assertCarriedConversation(
        db: TBDDatabase,
        holder: FakeHolderLaunch,
        worktree: Worktree,
        sourceSessionID: String,
        notesSeed: String,
        projectsRoot: URL
    ) async throws {
        let terminals = try await db.terminals.list(worktreeID: worktree.id)
        let claudeTerminals = terminals.filter { $0.kind == .claude }
        #expect(claudeTerminals.count == 1)
        let primary = try #require(claudeTerminals.first)
        #expect(primary.claudeSessionID == sourceSessionID)

        let claudeCommands = holder.launches
            .compactMap(\.commandLine)
            .filter { $0.contains("claude ") }
        #expect(claudeCommands.count == 1)
        let command = try #require(claudeCommands.first)
        #expect(command.contains("--resume \(sourceSessionID)"))
        #expect(command.contains("--fork-session"))
        // The revived session must open idle at the composer: no trailing
        // prompt argument, so Claude does not immediately start a turn.
        #expect(
            isPromptFreeResumeInvocation(command, forkSession: true),
            "carryover spawn must carry no trailing prompt argument: \(command)"
        )

        let destination = TranscriptProjectDirSync.derivedProjectDir(
            worktreePath: worktree.localPath,
            projectsRoot: projectsRoot
        ).appendingPathComponent("\(sourceSessionID).jsonl")
        #expect(FileManager.default.fileExists(atPath: destination.path))

        let note = try #require(try await db.notes.list(worktreeID: worktree.id).first)
        #expect(note.title == "Notes")
        #expect(try await db.notes.get(id: note.id)?.content == notesSeed)
        let order = try await db.worktrees.getTabOrder(worktreeID: worktree.id)
        #expect(!order.contains(note.id))
        #expect(try await db.panelSurface.worktreePanels(worktreeID: worktree.id).isEmpty,
                "the seeded note opens no worktree panel")
        #expect(try await db.panelSurface.surfaces(worktreeID: worktree.id).isEmpty)
    }
}
}

/// Whitelists the permitted shape of a resumed Claude spawn rather than
/// blacklisting a phrase: the claude invocation may consist only of its
/// resume/fork flags plus the optional permission flag (absent while the
/// skip-permissions setting is off), `--chrome`, `--name` and file-path flags.
/// Any trailing positional argument — whatever its wording — falls outside the
/// shape and fails. Shared by the carryover and fresh-branch revive suites;
/// `WorktreeConversationCarryoverTests.promptFreeGuardRejectsATrailingPromptArgument`
/// proves it can fail.
func isPromptFreeResumeInvocation(_ command: String, forkSession: Bool) -> Bool {
    guard let start = command.range(of: "claude --resume") else { return false }
    let invocation = String(command[start.lowerBound...])
    let fork = forkSession ? " --fork-session" : ""
    let permitted = "^claude --resume [-0-9A-Za-z]+\(fork)( --dangerously-skip-permissions)?( --chrome)?"
        + "( --name \(shellEscapedWordPattern))?( --settings '[^']*')?( --plugin-dir '[^']*')?$"
    return invocation.range(of: permitted, options: .regularExpression) != nil
}

/// A single-quoted word as `shellEscape` actually emits
/// it: an apostrophe inside the value closes the quote, escapes the
/// apostrophe and reopens (`'acme'\''s'`), so a naive `'[^']*'` cannot
/// match a legitimate command whose display name contains one. The guard
/// fails closed there, so it was never a safety hole — but a guard that
/// misreads a conforming command is a guard nobody trusts.
private let shellEscapedWordPattern = #"'(?:[^']|'\\'')*'"#
