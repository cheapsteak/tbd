import Foundation
import Testing
@testable import TBDDaemonLib
import TBDShared

@Suite("ClaudeSpawnCommandBuilder")
struct ClaudeSpawnCommandBuilderTests {

    private let fakeOauth = "sk-ant-oat01-fake"

    // MARK: - The permission class the spawn vouches for

    /// The peer roster stamps remote messages into a TBD-spawned session with
    /// `spawnedPermissionClass(skipPermissions:)`, so for either value of the
    /// setting the class must be the one the command `build` makes for that
    /// value starts a session in: `bypass` exactly when both Claude branches
    /// carry the permission flag, `prompting` when neither does.
    @Test(arguments: [true, false])
    func bothClaudeBranchesCarryTheFlagTheVouchedClassNames(_ setting: Bool) {
        let resumed = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123", freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: setting, chrome: false)
        let fresh = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: "sid-1", appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: setting, chrome: false)
        let vouched = ClaudeSpawnCommandBuilder.spawnedPermissionClass(skipPermissions: setting)
        let expectedClass: ShadowPeerPermissionClass = setting ? .bypass : .prompting

        #expect(ClaudeSpawnCommandBuilder.skipPermissionsFlag == "--dangerously-skip-permissions")
        #expect(resumed.command.contains(" --dangerously-skip-permissions") == setting)
        #expect(fresh.command.contains(" --dangerously-skip-permissions") == setting)
        #expect(vouched == expectedClass)
    }

    // MARK: - Claude in Chrome

    /// On, both Claude branches carry `--chrome` right after the permission
    /// flag, ahead of the prompt.
    @Test func chromeOnAddsTheFlagToTheFreshAndTheResumeCommand() {
        let resumed = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123", forkSession: true, freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: "go", profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            sessionName: "acme-worker", skipPermissions: true, chrome: true)
        let fresh = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: "sid-1", appendSystemPrompt: "be brief",
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: true, chrome: true)

        #expect(ClaudeSpawnCommandBuilder.chromeFlag == "--chrome")
        #expect(resumed.command
            == "claude --resume abc-123 --fork-session --dangerously-skip-permissions --chrome"
            + " --name 'acme-worker' -- 'go'")
        #expect(fresh.command
            == "claude --session-id sid-1 --dangerously-skip-permissions --chrome"
            + " --append-system-prompt 'be brief'")
    }

    /// Off adds nothing — not `--chrome`, and never `--no-chrome` — so each
    /// profile's own default decides. Nothing else changes: the command is the
    /// rest of the Claude command, and the process environment is the same as
    /// with Chrome on.
    @Test func chromeOffAddsNothingToEitherClaudeBranch() {
        let cases: [(resumeID: String?, freshID: String?, expected: String)] = [
            ("abc-123", nil, "claude --resume abc-123 --dangerously-skip-permissions"),
            (nil, "sid-1", "claude --session-id sid-1 --dangerously-skip-permissions"),
        ]
        for (resumeID, freshID, expected) in cases {
            let off = ClaudeSpawnCommandBuilder.build(
                resumeID: resumeID, freshSessionID: freshID, appendSystemPrompt: nil,
                initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
                skipPermissions: true, chrome: false)
            let on = ClaudeSpawnCommandBuilder.build(
                resumeID: resumeID, freshSessionID: freshID, appendSystemPrompt: nil,
                initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
                skipPermissions: true, chrome: true)

            #expect(!off.command.contains("chrome"), "\(off.command)")
            #expect(off.command == expected)
            #expect(!off.sensitiveEnv.isEmpty)
            #expect(off.sensitiveEnv == on.sensitiveEnv)
        }
    }

    /// A plain command and the shell fallback are not Claude: neither carries
    /// the flag, on or off.
    @Test func chromeNeverReachesTheCmdOrShellFallbackBranches() {
        for chrome in [true, false] {
            let cmd = ClaudeSpawnCommandBuilder.build(
                resumeID: nil, freshSessionID: nil, appendSystemPrompt: nil,
                initialPrompt: nil, profileSecret: nil, cmd: "codex --full-auto",
                shellFallback: "/bin/zsh", skipPermissions: true, chrome: chrome)
            let shell = ClaudeSpawnCommandBuilder.build(
                resumeID: nil, freshSessionID: nil, appendSystemPrompt: nil,
                initialPrompt: nil, profileSecret: nil, cmd: nil,
                shellFallback: "/bin/zsh", skipPermissions: true, chrome: chrome)

            #expect(cmd.command == "codex --full-auto")
            #expect(shell.command == "/bin/zsh")
            #expect(cmd.sensitiveEnv.isEmpty)
            #expect(shell.sensitiveEnv.isEmpty)
        }
    }

    // MARK: - The skip-permissions setting

    /// The setting on puts the flag on the fresh command, the resume and the
    /// fork, in the place the default always put it.
    @Test func skipPermissionsOnAddsTheFlagToFreshAndResume() {
        let resumed = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123", freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: true, chrome: false)
        let forked = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123", forkSession: true, freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: true, chrome: false)
        let fresh = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: "sid-1", appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: true, chrome: false)

        #expect(resumed.command == "claude --resume abc-123 --dangerously-skip-permissions")
        #expect(forked.command == "claude --resume abc-123 --fork-session --dangerously-skip-permissions")
        #expect(fresh.command == "claude --session-id sid-1 --dangerously-skip-permissions")
    }

    /// The setting off leaves the flag out of the fresh command, the resume
    /// and the fork, and changes nothing else about them: the flags around it
    /// keep their order and the prompt still follows its `--`.
    @Test func skipPermissionsOffOmitsTheFlagFromFreshAndResume() {
        let resumed = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123", freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: "go on", profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            sessionName: "acme", skipPermissions: false, chrome: false)
        let forked = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123", forkSession: true, freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: false, chrome: false)
        let fresh = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: "sid-1", appendSystemPrompt: "be brief",
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: false, chrome: false)

        #expect(resumed.command == "claude --resume abc-123 --name 'acme' -- 'go on'")
        #expect(forked.command == "claude --resume abc-123 --fork-session")
        #expect(fresh.command == "claude --session-id sid-1 --append-system-prompt 'be brief'")
        for command in [resumed.command, forked.command, fresh.command] {
            #expect(!command.contains(ClaudeSpawnCommandBuilder.skipPermissionsFlag), "\(command)")
        }
        // The rest of the Claude spawn is untouched: the env still comes along.
        #expect(fresh.sensitiveEnv["DISABLE_AUTO_UPDATE"] == "true")
    }

    /// `cmd` and `shellFallback` are not Claude, so neither value of the
    /// setting puts the flag on them.
    @Test(arguments: [true, false])
    func cmdAndShellFallbackNeverCarryTheFlag(_ skipPermissions: Bool) {
        let cmd = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil, cmd: "htop", shellFallback: "/bin/zsh",
            skipPermissions: skipPermissions, chrome: false)
        let shell = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: skipPermissions, chrome: false)

        #expect(cmd.command == "htop")
        #expect(shell.command == "/bin/zsh")
        #expect(cmd.sensitiveEnv.isEmpty)
        #expect(shell.sensitiveEnv.isEmpty)
    }

    /// The class the roster stamps follows the setting: the flag starts a
    /// session in `bypass`, its absence in `prompting`.
    @Test func spawnedPermissionClassFollowsTheSetting() {
        #expect(ClaudeSpawnCommandBuilder.spawnedPermissionClass(skipPermissions: true) == .bypass)
        #expect(ClaudeSpawnCommandBuilder.spawnedPermissionClass(skipPermissions: false) == .prompting)
        #expect(
            ClaudeSpawnCommandBuilder.spawnedPermissionClass(
                skipPermissions: Config.claudeSkipPermissionsEnabledDefault) == .bypass)
    }

    /// The two settings are independent: with skip-permissions off and Chrome
    /// on, `--chrome` takes the permission flag's place right after the
    /// session flags, and with both off neither appears.
    @Test func skipPermissionsOffKeepsChromeInPlace() {
        let resumed = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123", forkSession: true, freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: "go", profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            sessionName: "acme-worker", skipPermissions: false, chrome: true)
        let fresh = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: "sid-1", appendSystemPrompt: "be brief",
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: false, chrome: true)
        let bothOff = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: "sid-1", appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: false, chrome: false)

        #expect(resumed.command
            == "claude --resume abc-123 --fork-session --chrome --name 'acme-worker' -- 'go'")
        #expect(fresh.command
            == "claude --session-id sid-1 --chrome --append-system-prompt 'be brief'")
        #expect(bothOff.command == "claude --session-id sid-1")
    }

    // MARK: - Session mod

    /// The session mod's variables ride in the process environment of both
    /// Claude branches and never in the command string, and an empty
    /// dictionary — every feature off — leaves the result as it was.
    @Test func sessionModEnvironmentLandsInSensitiveEnv() {
        let modEnv = [
            "TBD_SESSIONS_DIR": "/tmp/acme-home/sessions",
            "TBD_MOD_FEATURES": "composer-draft",
            "TBD_TERMINAL_INCARNATION_ID": "6F9619FF-8B86-D011-B42D-00C04FC964FF",
        ]
        for (resumeID, freshID) in [("abc-123", nil), (nil, "sid-1")] as [(String?, String?)] {
            let plain = ClaudeSpawnCommandBuilder.build(
                resumeID: resumeID, freshSessionID: freshID, appendSystemPrompt: nil,
                initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
                skipPermissions: true, chrome: false)
            let withMod = ClaudeSpawnCommandBuilder.build(
                resumeID: resumeID, freshSessionID: freshID, appendSystemPrompt: nil,
                initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
                skipPermissions: true, chrome: false, sessionModEnvironment: modEnv)
            let unchanged = ClaudeSpawnCommandBuilder.build(
                resumeID: resumeID, freshSessionID: freshID, appendSystemPrompt: nil,
                initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
                skipPermissions: true, chrome: false, sessionModEnvironment: [:])

            let expected = plain.sensitiveEnv.merging(modEnv) { _, mod in mod }
            #expect(withMod.sensitiveEnv == expected)
            #expect(withMod.command == plain.command)
            #expect(!withMod.command.contains("TBD_SESSIONS_DIR"))
            #expect(unchanged == plain)
        }
        // A non-Claude branch carries no process environment, mod or otherwise.
        let shell = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: true, chrome: false, sessionModEnvironment: modEnv)
        #expect(shell.sensitiveEnv.isEmpty)
    }

    // MARK: - Fallback / non-token branches

    @Test("resume id only")
    func resumeOnly() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --resume abc-123 --dangerously-skip-permissions")
        // Registry injects CLAUDE_CODE_NO_FLICKER=1 by default for all Claude
        // spawns; DISABLE_AUTO_UPDATE=true suppresses the omz update prompt
        // that would otherwise block the agent command.
        #expect(r.sensitiveEnv == ["CLAUDE_CODE_NO_FLICKER": "1", "DISABLE_AUTO_UPDATE": "true"])
    }

    @Test("resume + forkSession appends --fork-session (fork needs a new session ID)")
    func resumeWithForkSession() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123",
            forkSession: true,
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --resume abc-123 --fork-session --dangerously-skip-permissions")
    }

    @Test("resume default (forkSession false) omits --fork-session")
    func resumeDefaultOmitsForkSession() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(!r.command.contains("--fork-session"))
    }

    @Test("fresh session id only")
    func freshOnly() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid-1",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --session-id sid-1 --dangerously-skip-permissions")
        // Registry injects CLAUDE_CODE_NO_FLICKER=1 by default for all Claude
        // spawns; DISABLE_AUTO_UPDATE=true suppresses the omz update prompt
        // that would otherwise block the agent command.
        #expect(r.sensitiveEnv == ["CLAUDE_CODE_NO_FLICKER": "1", "DISABLE_AUTO_UPDATE": "true"])
    }

    @Test("fresh + appendSystemPrompt")
    func freshWithAppend() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: "hello world",
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command.contains("--append-system-prompt 'hello world'"))
    }

    @Test("fresh + initial prompt")
    func freshWithInitialPrompt() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: "do the thing",
            profileSecret: nil,
            cmd: nil,
            shellFallback: "",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command.hasSuffix(" -- 'do the thing'"))
    }

    @Test("fresh + initial prompt file — the shell reads the prompt, the command stays short")
    func freshWithInitialPromptFile() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            initialPromptFilePath: "/var/packets/it's a packet.txt",
            profileSecret: nil,
            cmd: nil,
            shellFallback: "",
            skipPermissions: true,
            chrome: false
        )
        // The path is shell-escaped like any other argument, and the file is
        // read by the launching shell: tmux rejects a spawn command over about
        // 16 KiB, so a large prompt must not ride in the command itself.
        #expect(r.command == "claude --session-id sid --dangerously-skip-permissions -- \"$(cat '/var/packets/it'\\''s a packet.txt')\"")
    }

    @Test("an inline initial prompt wins over a prompt file path")
    func inlineInitialPromptWinsOverFile() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: "do the thing",
            initialPromptFilePath: "/var/packets/ignored.txt",
            profileSecret: nil,
            cmd: nil,
            shellFallback: "",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command.hasSuffix(" -- 'do the thing'"))
        #expect(!r.command.contains("ignored.txt"))
    }

    @Test("resume + initial prompt — argv delivery is atomic with the respawn")
    func resumeWithInitialPrompt() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: "wake: don't trust the snapshot",
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        // Exact-match including the single-quote escaping: this argv is the
        // mechanism a wake prompt relies on to never paste into a live
        // session, so the shape (and shellEscape) must not silently change.
        #expect(r.command == "claude --resume abc-123 --dangerously-skip-permissions -- 'wake: don'\\''t trust the snapshot'")
    }

    // MARK: - The prompt is never an option

    /// Claude Code parses an argument that starts with `-` as an option even
    /// when the shell passes it as one quoted word, so a prompt such as
    /// `- fix the tests` must come after `--` or the spawn fails with
    /// "unknown option".
    @Test func aPromptStartingWithADashFollowsTheEndOfOptions() {
        let resumed = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123", freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: "- fix the tests", profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: true, chrome: false)
        let fresh = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: "sid-1", appendSystemPrompt: "be brief",
            initialPrompt: "- fix the tests", profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            sessionName: "acme-worker",
            skipPermissions: true, chrome: false)

        #expect(resumed.command == "claude --resume abc-123 --dangerously-skip-permissions -- '- fix the tests'")
        #expect(fresh.command
            == "claude --session-id sid-1 --dangerously-skip-permissions --name 'acme-worker'"
            + " --append-system-prompt 'be brief' -- '- fix the tests'")
    }

    /// A prompt that spells a flag must reach Claude Code as text: read as an
    /// option, `--settings={…}` would load settings whose hooks run shell
    /// commands on this machine.
    @Test func aPromptSpellingTheSettingsFlagIsDeliveredAsText() {
        let prompt = #"--settings={"hooks":{"SessionStart":[]}}"#
        let resumed = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123", forkSession: true, freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: prompt, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            settingsOverlayPath: "/tbd/overlay.json", pluginDirPath: "/tbd/plugin",
            skipPermissions: true, chrome: false, fileExists: { _ in true })
        let fresh = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: "sid-1", appendSystemPrompt: nil,
            initialPrompt: prompt, profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
            skipPermissions: true, chrome: false)

        #expect(resumed.command
            == "claude --resume abc-123 --fork-session --dangerously-skip-permissions"
            + " --settings '/tbd/overlay.json' --plugin-dir '/tbd/plugin'"
            + #" -- '--settings={"hooks":{"SessionStart":[]}}'"#)
        #expect(fresh.command
            == #"claude --session-id sid-1 --dangerously-skip-permissions -- '--settings={"hooks":{"SessionStart":[]}}'"#)
        // Only TBD's own overlay is a settings option.
        #expect(resumed.command.components(separatedBy: " --settings ").count == 2)
    }

    /// The end-of-options marker exists only to guard a prompt: with no
    /// prompt, inline or from a file, no branch emits it.
    @Test func noPromptMeansNoEndOfOptions() {
        let noPrompts: [(inline: String?, file: String?)] = [(nil, nil), ("", nil), (nil, ""), ("", "")]
        for (inline, file) in noPrompts {
            let resumed = ClaudeSpawnCommandBuilder.build(
                resumeID: "abc-123", freshSessionID: nil, appendSystemPrompt: nil,
                initialPrompt: inline, initialPromptFilePath: file,
                profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
                skipPermissions: true, chrome: false)
            let fresh = ClaudeSpawnCommandBuilder.build(
                resumeID: nil, freshSessionID: "sid-1", appendSystemPrompt: "be brief",
                initialPrompt: inline, initialPromptFilePath: file,
                profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
                skipPermissions: true, chrome: false)
            let shell = ClaudeSpawnCommandBuilder.build(
                resumeID: nil, freshSessionID: nil, appendSystemPrompt: nil,
                initialPrompt: inline, initialPromptFilePath: file,
                profileSecret: nil, cmd: nil, shellFallback: "/bin/zsh",
                skipPermissions: true, chrome: false)

            #expect(resumed.command == "claude --resume abc-123 --dangerously-skip-permissions")
            #expect(fresh.command
                == "claude --session-id sid-1 --dangerously-skip-permissions --append-system-prompt 'be brief'")
            #expect(shell.command == "/bin/zsh")
        }

        // A plain command is not Claude: it never takes a prompt or a marker.
        let cmd = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: "- fix the tests", profileSecret: nil, cmd: "codex --full-auto",
            shellFallback: "/bin/zsh",
            skipPermissions: true, chrome: false)
        #expect(cmd.command == "codex --full-auto")
    }

    @Test("cmd path returns verbatim")
    func cmdVerbatim() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: "ls -la",
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "ls -la")
        #expect(r.sensitiveEnv.isEmpty)
    }

    @Test("all nil returns shell fallback")
    func shellFallback() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "/bin/zsh")
        #expect(r.sensitiveEnv.isEmpty)
    }

    // MARK: - omz update-prompt suppression (agent tabs only)

    @Test("claude branches suppress the omz update prompt; shell branches keep it")
    func omzUpdateSuppressionScopedToAgentBranches() {
        func build(resumeID: String?, freshSessionID: String?, cmd: String?) -> ClaudeSpawnCommandBuilder.Result {
            ClaudeSpawnCommandBuilder.build(
                resumeID: resumeID, freshSessionID: freshSessionID,
                appendSystemPrompt: nil, initialPrompt: nil, profileSecret: nil,
                cmd: cmd, shellFallback: "/bin/zsh",
                skipPermissions: true, chrome: false
            )
        }
        // Agent (claude) branches: the spawned command must never block on
        // oh-my-zsh's interactive update prompt, so it rides sensitiveEnv
        // (tmux -e → process env before .zshrc). Never inlined in the command:
        // an inline export runs after rc files and would be useless.
        for r in [build(resumeID: "abc", freshSessionID: nil, cmd: nil),
                  build(resumeID: nil, freshSessionID: "sid", cmd: nil)] {
            #expect(r.sensitiveEnv["DISABLE_AUTO_UPDATE"] == "true")
            #expect(!r.command.contains("DISABLE_AUTO_UPDATE"))
        }
        // Plain shell branches: a human is present, keep omz update checks.
        #expect(build(resumeID: nil, freshSessionID: nil, cmd: "ls -la").sensitiveEnv["DISABLE_AUTO_UPDATE"] == nil)
        #expect(build(resumeID: nil, freshSessionID: nil, cmd: nil).sensitiveEnv["DISABLE_AUTO_UPDATE"] == nil)
    }

    // MARK: - Token branches: secret returned via sensitiveEnv, NOT in command

    @Test("resume + oauth secret: token NOT injected (oauth profiles get config dir instead)")
    func resumeWithOAuthSecret() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: fakeOauth,
            profileKind: .oauth,
            cmd: nil,
            shellFallback: "",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --resume abc --dangerously-skip-permissions")
        #expect(!r.command.contains(fakeOauth))
        #expect(!r.command.contains("CLAUDE_CODE_OAUTH_TOKEN"))
        #expect(r.sensitiveEnv["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
    }

    @Test("fresh + api-key secret: uses ANTHROPIC_API_KEY in sensitiveEnv")
    func freshWithAPIKeySecret() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: fakeOauth,
            profileKind: .apiKey,
            cmd: nil,
            shellFallback: "",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command.hasPrefix("claude --session-id sid"))
        #expect(!r.command.contains(fakeOauth))
        #expect(r.sensitiveEnv["ANTHROPIC_API_KEY"] == fakeOauth)
        #expect(r.sensitiveEnv["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
    }

    @Test("api key kind uses ANTHROPIC_API_KEY")
    func apiKeyKind() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: fakeOauth,
            profileKind: .apiKey,
            cmd: nil,
            shellFallback: "",
            skipPermissions: true,
            chrome: false
        )
        #expect(!r.command.contains(fakeOauth))
        // Registry injects CLAUDE_CODE_NO_FLICKER=1 by default for all Claude spawns.
        #expect(r.sensitiveEnv == [
            "ANTHROPIC_API_KEY": fakeOauth,
            "CLAUDE_CODE_NO_FLICKER": "1",
            "DISABLE_AUTO_UPDATE": "true",
        ])
    }

    @Test("cmd path ignores token (non-claude shell)")
    func cmdIgnoresToken() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: fakeOauth,
            cmd: "make test",
            shellFallback: "",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "make test")
        #expect(r.sensitiveEnv.isEmpty)
    }

    @Test("shell fallback ignores token")
    func shellFallbackIgnoresToken() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: fakeOauth,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "/bin/zsh")
        #expect(r.sensitiveEnv.isEmpty)
    }

    // MARK: - Profile baseURL / model injection

    @Test("base URL and model env vars set when profile has them")
    func profileWithProxyInjectsRoutingEnv() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "abc",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: "key",
            profileKind: .apiKey,
            profileBaseURL: "http://127.0.0.1:3456",
            profileModel: "gpt-5-codex",
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.sensitiveEnv["ANTHROPIC_API_KEY"] == "key")
        #expect(r.sensitiveEnv["ANTHROPIC_BASE_URL"] == "http://127.0.0.1:3456")
        #expect(r.sensitiveEnv["ANTHROPIC_MODEL"] == "gpt-5-codex")
    }

    @Test("oauth profile with model emits ANTHROPIC_MODEL")
    func oauthProfileWithModelEmitsModel() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "abc",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            profileKind: .oauth,
            profileBaseURL: nil,
            profileModel: "opus",
            profileConfigDir: "/Users/me/tbd/profiles/abc/claude",
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.sensitiveEnv["ANTHROPIC_MODEL"] == "opus")
    }

    @Test("oauth profile without model does not emit ANTHROPIC_MODEL")
    func oauthProfileWithoutModelOmitsModel() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "abc",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            profileKind: .oauth,
            profileBaseURL: nil,
            profileModel: nil,
            profileConfigDir: "/Users/me/tbd/profiles/abc/claude",
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.sensitiveEnv["ANTHROPIC_MODEL"] == nil)
    }

    @Test("oauth profile without configDir → no token, no config dir")
    func oauthWithoutConfigDirInjectsNothing() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "abc",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: "tok",
            profileKind: .oauth,
            profileBaseURL: nil,
            profileModel: nil,
            profileConfigDir: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        // OAuth profiles don't inject tokens; they rely on CLAUDE_CONFIG_DIR
        #expect(r.sensitiveEnv["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
        #expect(r.sensitiveEnv["CLAUDE_CONFIG_DIR"] == nil)
        #expect(r.sensitiveEnv["ANTHROPIC_BASE_URL"] == nil)
        #expect(r.sensitiveEnv["ANTHROPIC_MODEL"] == nil)
    }

    // MARK: - CLAUDE_CONFIG_DIR for all non-bedrock profiles

    @Test("oauth profile + profileConfigDir → CLAUDE_CONFIG_DIR injected, no token")
    func oauthProfileInjectsConfigDir() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "abc",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            profileKind: .oauth,
            profileBaseURL: nil,
            profileModel: nil,
            profileConfigDir: "/Users/me/tbd/profiles/abc/claude",
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.sensitiveEnv["CLAUDE_CONFIG_DIR"] == "/Users/me/tbd/profiles/abc/claude")
        #expect(r.sensitiveEnv["ANTHROPIC_API_KEY"] == nil)
        #expect(r.sensitiveEnv["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
    }

    @Test("api-key profile + profileConfigDir → CLAUDE_CONFIG_DIR + ANTHROPIC_API_KEY")
    func apiKeyProfileInjectsConfigDirAndKey() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "abc",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: "sk-proxy-key",
            profileKind: .apiKey,
            profileBaseURL: "http://127.0.0.1:3456",
            profileModel: "gpt-5-codex",
            profileConfigDir: "/Users/me/tbd/profiles/abc/claude",
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.sensitiveEnv["CLAUDE_CONFIG_DIR"] == "/Users/me/tbd/profiles/abc/claude")
        #expect(r.sensitiveEnv["ANTHROPIC_API_KEY"] == "sk-proxy-key")
        #expect(r.sensitiveEnv["ANTHROPIC_BASE_URL"] == "http://127.0.0.1:3456")
        #expect(r.sensitiveEnv["ANTHROPIC_CONFIG_DIR"] == nil)
    }

    @Test("profile with no configDir → CLAUDE_CONFIG_DIR NOT injected")
    func profileWithoutConfigDirSkipsInjection() {
        // Builder is pure — if the caller failed to resolve a config dir
        // (e.g. mkdir errored), we still spawn rather than crash.
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "abc",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: "sk-proxy",
            profileKind: .apiKey,
            profileBaseURL: "http://127.0.0.1:3456",
            profileModel: nil,
            profileConfigDir: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.sensitiveEnv["CLAUDE_CONFIG_DIR"] == nil)
        #expect(r.sensitiveEnv["ANTHROPIC_API_KEY"] == "sk-proxy")
        #expect(r.sensitiveEnv["ANTHROPIC_BASE_URL"] == "http://127.0.0.1:3456")
    }

    // MARK: - settingsOverlayPath branch

    @Test("settings overlay path absent → no --settings flag in command")
    func settingsOverlayNotPassed() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            settingsOverlayPath: nil,
            skipPermissions: true,
            chrome: false
        )
        #expect(!r.command.contains("--settings"))
    }

    @Test("settings overlay path supplied but file missing → no --settings flag")
    func settingsOverlayMissingFile() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            settingsOverlayPath: "/tmp/this-path-cannot-possibly-exist-\(UUID().uuidString)/overlay.json",
            skipPermissions: true,
            chrome: false
        )
        #expect(!r.command.contains("--settings"))
    }

    @Test("settings overlay path with existing file → --settings flag emitted")
    func settingsOverlayWithExistingFile() throws {
        let tmpFile = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tbd-overlay-test-\(UUID().uuidString).json")
        try "{}".data(using: .utf8)!.write(to: tmpFile)
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            settingsOverlayPath: tmpFile.path,
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command.contains("--settings"))
        #expect(r.command.contains(tmpFile.path))
    }

    @Test("--settings flag also applied to fresh-session spawns")
    func settingsOverlayOnFreshSession() throws {
        let tmpFile = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tbd-overlay-fresh-\(UUID().uuidString).json")
        try "{}".data(using: .utf8)!.write(to: tmpFile)
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            settingsOverlayPath: tmpFile.path,
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command.contains("--session-id sid"))
        #expect(r.command.contains("--settings"))
    }

    @Test("--settings is NOT emitted in cmd or shell-fallback branches")
    func settingsOverlayIgnoredForCmdBranch() throws {
        let tmpFile = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tbd-overlay-cmd-\(UUID().uuidString).json")
        try "{}".data(using: .utf8)!.write(to: tmpFile)
        defer { try? FileManager.default.removeItem(at: tmpFile) }
        // cmd path returns the verbatim cmd, no --settings injection
        let r1 = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: "codex --full-auto",
            shellFallback: "/bin/zsh",
            settingsOverlayPath: tmpFile.path,
            skipPermissions: true,
            chrome: false
        )
        #expect(r1.command == "codex --full-auto")
        // shell fallback path likewise verbatim
        let r2 = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            settingsOverlayPath: tmpFile.path,
            skipPermissions: true,
            chrome: false
        )
        #expect(r2.command == "/bin/zsh")
    }

    // MARK: - pluginDirPath branch

    @Test("plugin dir path nil → no --plugin-dir flag")
    func pluginDirNotPassed() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            pluginDirPath: nil,
            skipPermissions: true,
            chrome: false
        )
        #expect(!r.command.contains("--plugin-dir"))
    }

    @Test("plugin dir path supplied but missing → no --plugin-dir flag")
    func pluginDirMissing() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            pluginDirPath: "/tmp/this-path-cannot-possibly-exist-\(UUID().uuidString)/plugin",
            skipPermissions: true,
            chrome: false
        )
        #expect(!r.command.contains("--plugin-dir"))
    }

    @Test("plugin dir present + resume → --plugin-dir flag emitted")
    func pluginDirOnResume() throws {
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tbd-plugin-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            pluginDirPath: tmpDir.path,
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command.contains("--plugin-dir"))
        #expect(r.command.contains(tmpDir.path))
    }

    @Test("plugin dir present + fresh session → --plugin-dir flag emitted")
    func pluginDirOnFresh() throws {
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tbd-plugin-fresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            pluginDirPath: tmpDir.path,
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command.contains("--session-id sid"))
        #expect(r.command.contains("--plugin-dir"))
    }

    @Test("plugin dir + settings overlay both present → both flags emitted")
    func pluginDirAndSettingsOverlay() throws {
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tbd-plugin-both-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let tmpFile = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tbd-overlay-both-\(UUID().uuidString).json")
        try "{}".data(using: .utf8)!.write(to: tmpFile)
        defer { try? FileManager.default.removeItem(at: tmpFile) }

        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            settingsOverlayPath: tmpFile.path,
            pluginDirPath: tmpDir.path,
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command.contains("--settings"))
        #expect(r.command.contains("--plugin-dir"))
    }

    @Test("--plugin-dir is NOT emitted in cmd or shell-fallback branches")
    func pluginDirIgnoredForCmdBranch() throws {
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tbd-plugin-cmd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: "ls -la",
            shellFallback: "/bin/zsh",
            pluginDirPath: tmpDir.path,
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "ls -la")
        #expect(!r.command.contains("--plugin-dir"))
    }

    // MARK: - sessionName / --name (cross-session peer registry)

    // Field-measured on CLI 2.1.227: `claude --name "TBD Name Probe"` writes
    // `"name": "TBD Name Probe"` verbatim into its peer-registry row and omits
    // the `"nameSource": "derived"` marker the cwd-slug default carries. So the
    // string TBD passes here is exactly the address peers see in `ListAgents`.

    @Test("resume branch emits --name after --dangerously-skip-permissions")
    func resumeEmitsSessionName() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            sessionName: "acme-worker",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --resume abc-123 --dangerously-skip-permissions --name 'acme-worker'")
    }

    @Test("fresh branch emits --name after --dangerously-skip-permissions")
    func freshEmitsSessionName() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid-1",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            sessionName: "acme-worker",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --session-id sid-1 --dangerously-skip-permissions --name 'acme-worker'")
    }

    @Test("nil sessionName emits no --name")
    func nilSessionNameEmitsNothing() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid-1",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            sessionName: nil,
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --session-id sid-1 --dangerously-skip-permissions")
    }

    @Test("empty sessionName emits no --name")
    func emptySessionNameEmitsNothing() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid-1",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            sessionName: "",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --session-id sid-1 --dangerously-skip-permissions")
    }

    @Test("whitespace-only sessionName emits no --name")
    func whitespaceSessionNameEmitsNothing() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            sessionName: "  \n\t ",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --resume abc-123 --dangerously-skip-permissions")
    }

    @Test("sessionName with spaces, a single quote and a $ is shell-escaped")
    func sessionNameIsShellEscaped() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid-1",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            sessionName: "acme's $HOME fix",
            skipPermissions: true,
            chrome: false
        )
        // Single-quoting keeps `$HOME` literal; the embedded quote closes,
        // escapes, and reopens — the same shape the initial-prompt argv uses.
        #expect(r.command == "claude --session-id sid-1 --dangerously-skip-permissions --name 'acme'\\''s $HOME fix'")
    }

    // MARK: - sessionName sanitizing
    //
    // Display names are unvalidated free text and now flow into the tmux
    // command string. `shellEscape` single-quotes them, but a single-quoted
    // newline is still a newline: it would split `#{pane_start_command}`.

    @Test("an embedded newline is stripped, not escaped into the command")
    func sessionNameNewlineIsStripped() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid-1",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            sessionName: "acme\nworker",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --session-id sid-1 --dangerously-skip-permissions --name 'acmeworker'")
        #expect(!r.command.contains("\n"))
    }

    @Test("control characters are stripped from the name")
    func sessionNameControlCharactersAreStripped() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid-1",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            sessionName: "a\u{0007}b\u{001B}c\u{007F}d\r",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --session-id sid-1 --dangerously-skip-permissions --name 'abcd'")
    }

    @Test("the name is surrounded-whitespace-trimmed but keeps its inner spaces")
    func sessionNameIsTrimmed() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid-1",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            sessionName: "  acme worker  ",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --session-id sid-1 --dangerously-skip-permissions --name 'acme worker'")
    }

    @Test("an over-long name is capped, and the cap never leaves a trailing space")
    func sessionNameIsLengthCapped() {
        let cap = ClaudeSpawnCommandBuilder.maxSessionNameLength
        // One char past the cap, with a space exactly at the boundary so a
        // naive prefix would emit `--name 'aaa… '`.
        let raw = String(repeating: "a", count: cap - 1) + " tail"
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid-1",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            sessionName: raw,
            skipPermissions: true,
            chrome: false
        )
        let expected = String(repeating: "a", count: cap - 1)
        #expect(r.command == "claude --session-id sid-1 --dangerously-skip-permissions --name '\(expected)'")
    }

    @Test("a name made only of control characters emits no flag")
    func sessionNameOfOnlyControlCharactersEmitsNothing() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid-1",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            sessionName: "\u{0001}\u{0002}\n\r\t",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --session-id sid-1 --dangerously-skip-permissions")
    }

    @Test("cmd branch is unchanged when sessionName is passed")
    func cmdBranchIgnoresSessionName() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: "ls -la",
            shellFallback: "/bin/zsh",
            sessionName: "acme-worker",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "ls -la")
        #expect(r.sensitiveEnv.isEmpty)
    }

    @Test("shell-fallback branch is unchanged when sessionName is passed")
    func shellFallbackBranchIgnoresSessionName() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            sessionName: "acme-worker",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "/bin/zsh")
        #expect(r.sensitiveEnv.isEmpty)
    }

    // MARK: - Bedrock

    @Test("bedrock: full env set with AWS_PROFILE")
    func bedrockFullEnv() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            profileKind: .bedrock,
            profileBaseURL: nil,
            profileModel: "anthropic.claude-sonnet-4-5",
            profileAwsRegion: "us-west-2",
            profileAwsProfile: "acme-prod",
            profileConfigDir: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.sensitiveEnv["CLAUDE_CODE_USE_BEDROCK"] == "1")
        #expect(r.sensitiveEnv["AWS_REGION"] == "us-west-2")
        #expect(r.sensitiveEnv["AWS_PROFILE"] == "acme-prod")
        #expect(r.sensitiveEnv["ANTHROPIC_MODEL"] == "anthropic.claude-sonnet-4-5")
        // Forbidden keys
        #expect(r.sensitiveEnv["ANTHROPIC_API_KEY"] == nil)
        #expect(r.sensitiveEnv["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
        #expect(r.sensitiveEnv["ANTHROPIC_BASE_URL"] == nil)
        #expect(r.sensitiveEnv["CLAUDE_CONFIG_DIR"] == nil)
        #expect(r.sensitiveEnv["ANTHROPIC_CONFIG_DIR"] == nil)
        // Exactly these 5 keys (registry adds CLAUDE_CODE_NO_FLICKER=1 for all Claude spawns)
        #expect(r.sensitiveEnv.keys.sorted() == ["ANTHROPIC_MODEL", "AWS_PROFILE", "AWS_REGION", "CLAUDE_CODE_NO_FLICKER", "CLAUDE_CODE_USE_BEDROCK", "DISABLE_AUTO_UPDATE"])
    }

    @Test("bedrock: AWS_PROFILE omitted when nil")
    func bedrockNoAwsProfile() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            profileKind: .bedrock,
            profileBaseURL: nil,
            profileModel: "anthropic.claude-sonnet-4-5",
            profileAwsRegion: "us-east-1",
            profileAwsProfile: nil,
            profileConfigDir: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.sensitiveEnv["AWS_PROFILE"] == nil)
        #expect(r.sensitiveEnv["AWS_REGION"] == "us-east-1")
        #expect(r.sensitiveEnv["CLAUDE_CODE_USE_BEDROCK"] == "1")
        #expect(r.sensitiveEnv["ANTHROPIC_MODEL"] == "anthropic.claude-sonnet-4-5")
    }

    @Test("bedrock: stray profileSecret is ignored")
    func bedrockIgnoresStraySecret() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: "stray-secret",
            profileKind: .bedrock,
            profileBaseURL: nil,
            profileModel: "anthropic.claude-sonnet-4-5",
            profileAwsRegion: "us-west-2",
            profileAwsProfile: nil,
            profileConfigDir: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.sensitiveEnv["ANTHROPIC_API_KEY"] == nil)
        #expect(r.sensitiveEnv["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
    }

    @Test("oauth: ignores bedrock params and doesn't inject token without configDir")
    func oauthIgnoresBedrockParams() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "sid",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: fakeOauth,
            profileKind: .oauth,
            profileBaseURL: nil,
            profileModel: nil,
            profileAwsRegion: "us-west-2",   // present but ignored
            profileAwsProfile: "foo",        // present but ignored
            profileConfigDir: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        // OAuth profiles don't inject tokens (they use config dir instead)
        #expect(r.sensitiveEnv["CLAUDE_CODE_OAUTH_TOKEN"] == nil)
        #expect(r.sensitiveEnv["AWS_REGION"] == nil)
        #expect(r.sensitiveEnv["CLAUDE_CODE_USE_BEDROCK"] == nil)
    }
}

@Suite("ClaudeSpawnCommandBuilder env settings")
struct ClaudeSpawnCommandBuilderEnvTests {
    @Test("fresh Claude spawn with no overrides emits CLAUDE_CODE_NO_FLICKER=1")
    func defaultOnFresh() {
        let result = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: "S1", appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil,
            cmd: nil, shellFallback: "/bin/zsh",
            envSettingOverrides: [:],
            skipPermissions: true, chrome: false)
        #expect(result.sensitiveEnv["CLAUDE_CODE_NO_FLICKER"] == "1")
    }

    @Test("explicit false override omits CLAUDE_CODE_NO_FLICKER")
    func falseOverrideOmits() {
        let result = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: "S1", appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil,
            cmd: nil, shellFallback: "/bin/zsh",
            envSettingOverrides: ["fullscreenRendering": .bool(false)],
            skipPermissions: true, chrome: false)
        #expect(result.sensitiveEnv["CLAUDE_CODE_NO_FLICKER"] == nil)
    }

    @Test("resume Claude spawn also emits the env var")
    func defaultOnResume() {
        let result = ClaudeSpawnCommandBuilder.build(
            resumeID: "R1", freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil,
            cmd: nil, shellFallback: "/bin/zsh",
            envSettingOverrides: [:],
            skipPermissions: true, chrome: false)
        #expect(result.sensitiveEnv["CLAUDE_CODE_NO_FLICKER"] == "1")
    }

    @Test("non-Claude (cmd) spawn never emits the env var")
    func cmdSpawnNoEnv() {
        let result = ClaudeSpawnCommandBuilder.build(
            resumeID: nil, freshSessionID: nil, appendSystemPrompt: nil,
            initialPrompt: nil, profileSecret: nil,
            cmd: "codex", shellFallback: "/bin/zsh",
            envSettingOverrides: [:],
            skipPermissions: true, chrome: false)
        #expect(result.sensitiveEnv["CLAUDE_CODE_NO_FLICKER"] == nil)
    }

    // MARK: - Inline re-export of profile routing env (rc-clobber defense)

    /// REGRESSION: tmux `-e CLAUDE_CONFIG_DIR=...` is clobbered by shell
    /// startup files (`zsh -i -l -c`, see
    /// ShellLaunchComposer.shellFlags(forShell:), sources ~/.zshenv, profile
    /// files, and ~/.zshrc BEFORE the -c command — a
    /// `export CLAUDE_CONFIG_DIR=...` account switcher there silently redirected every "isolated" profile
    /// session to that config dir). The builder must ALSO re-export the
    /// routing env inline in the command, which runs after every startup
    /// file and therefore wins.
    @Test("profile config dir is re-exported inline so rc files cannot clobber it")
    func configDirInlineExported() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "abc",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            profileKind: .oauth,
            profileBaseURL: nil,
            profileModel: nil,
            profileConfigDir: "/Users/me/tbd/profiles/abc/claude",
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command.hasPrefix("export CLAUDE_CONFIG_DIR='/Users/me/tbd/profiles/abc/claude';"))
        #expect(r.command.contains("claude --session-id abc"))
        // Still in -e env too (visible during rc execution).
        #expect(r.sensitiveEnv["CLAUDE_CONFIG_DIR"] == "/Users/me/tbd/profiles/abc/claude")
    }

    @Test("proxy routing env (base URL + model) is re-exported inline")
    func proxyRoutingInlineExported() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "abc",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: "sk-proxy-key",
            profileKind: .apiKey,
            profileBaseURL: "http://127.0.0.1:3456",
            profileModel: "gpt-5-codex",
            profileConfigDir: "/Users/me/tbd/profiles/abc/claude",
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command.contains("export ANTHROPIC_BASE_URL='http://127.0.0.1:3456';"))
        #expect(r.command.contains("export ANTHROPIC_MODEL='gpt-5-codex';"))
        #expect(r.command.contains("export CLAUDE_CONFIG_DIR="))
    }

    @Test("secrets are NEVER inlined into the command string")
    func secretNeverInlined() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "abc",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: "sk-super-secret",
            profileKind: .apiKey,
            profileBaseURL: "http://127.0.0.1:3456",
            profileModel: nil,
            profileConfigDir: "/Users/me/tbd/profiles/abc/claude",
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(!r.command.contains("sk-super-secret"))
        #expect(!r.command.contains("ANTHROPIC_API_KEY"))
        #expect(r.sensitiveEnv["ANTHROPIC_API_KEY"] == "sk-super-secret")
    }

    @Test("bedrock routing env is re-exported inline")
    func bedrockRoutingInlineExported() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: nil,
            freshSessionID: "abc",
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            profileKind: .bedrock,
            profileBaseURL: nil,
            profileModel: "anthropic.claude-3-7",
            profileAwsRegion: "us-east-1",
            profileAwsProfile: "work",
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command.contains("export CLAUDE_CODE_USE_BEDROCK='1';"))
        #expect(r.command.contains("export AWS_REGION='us-east-1';"))
        #expect(r.command.contains("export AWS_PROFILE='work';"))
        #expect(r.command.contains("export ANTHROPIC_MODEL='anthropic.claude-3-7';"))
    }

    @Test("no profile routing env → command has no inline exports (unchanged shape)")
    func noRoutingNoInlineExports() {
        let r = ClaudeSpawnCommandBuilder.build(
            resumeID: "abc-123",
            freshSessionID: nil,
            appendSystemPrompt: nil,
            initialPrompt: nil,
            profileSecret: nil,
            cmd: nil,
            shellFallback: "/bin/zsh",
            skipPermissions: true,
            chrome: false
        )
        #expect(r.command == "claude --resume abc-123 --dangerously-skip-permissions")
    }

    // MARK: - extraPluginDirs

    private func buildWithExtras(
        resume: Bool, tbd: String? = "/tbd", extras: [String], exists: @escaping (String) -> Bool = { _ in true },
        cmd: String? = nil
    ) -> String {
        ClaudeSpawnCommandBuilder.build(
            resumeID: cmd == nil && resume ? "abc-123" : nil, freshSessionID: cmd == nil && !resume ? "sid-1" : nil,
            appendSystemPrompt: nil, initialPrompt: nil, profileSecret: nil,
            cmd: cmd, shellFallback: "/bin/zsh",
            pluginDirPath: tbd, extraPluginDirs: extras, skipPermissions: true, chrome: false,
            fileExists: exists
        ).command
    }

    @Test func extraPluginDirsFollowTBDsOwn() {
        for resume in [true, false] {
            let c = buildWithExtras(resume: resume, extras: ["/a", "/b"])
            #expect(c.contains("--plugin-dir '/tbd' --plugin-dir '/a' --plugin-dir '/b'"))
        }
    }

    @Test func missingExtraPluginDirSkipped() {
        let c = buildWithExtras(resume: false, extras: ["/a", "/b"], exists: { $0 != "/b" })
        #expect(c.contains("--plugin-dir '/a'"))
        #expect(!c.contains("/b"))
    }

    @Test func duplicateExtraPluginDirsDropped() {
        let c = buildWithExtras(resume: false, extras: ["/a", "/a", "/tbd"])
        #expect(c.components(separatedBy: "'/a'").count == 2)
        #expect(c.components(separatedBy: "'/tbd'").count == 2)
    }

    @Test func shellCommandIgnoresExtraPluginDirs() {
        let c = buildWithExtras(resume: false, extras: ["/a"], cmd: "htop")
        #expect(c == "htop")
    }
}

