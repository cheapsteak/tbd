import Foundation
import TBDShared
import os

private let pluginDirLogger = Logger(subsystem: "com.tbd.daemon", category: "claude-overlay")

/// Builds the shell command string for spawning (or respawning) a claude terminal.
///
/// Pure function — no DB, no Keychain, no tmux. The only filesystem touch
/// is via the injectable `fileExists` parameter, which defaults to
/// `FileManager.default.fileExists(atPath:)`. Tests can pass a closure to
/// keep the function fully hermetic. The caller is responsible for
/// resolving the profile secret (if any) before invoking.
///
/// Behavior:
/// - `resumeID` non-nil → `claude --resume <id> [--dangerously-skip-permissions] [--chrome]`
///   with optional trailing initial-prompt arg (delivered atomically with the
///   resume — no post-spawn paste, so it can never land in the wrong process).
///   Every initial prompt, inline or from a file, follows a `--` so that
///   Claude Code never reads it as an option; no `--` is emitted without one.
///   With `forkSession: true`, ` --fork-session` is appended: Claude Code's
///   `--resume` REUSES the original session ID unless that flag is passed, and
///   the `.fork` swap mode needs a genuinely new ID because the source session
///   stays live (otherwise both processes write the same session JSONL).
/// - `freshSessionID` non-nil → `claude --session-id <id> [--dangerously-skip-permissions] [--chrome]`
///   with optional `--append-system-prompt` and trailing initial-prompt arg.
/// - `initialPromptFilePath` (used only when `initialPrompt` is empty) hands the
///   prompt over as `"$(cat <path>)"`, read by the launching shell. tmux packs
///   the whole spawn command into one ~16 KiB client message and refuses a
///   longer one ("command too long"), so a prompt that can exceed that must
///   travel as a file. The caller owns the file's lifetime.
/// - Otherwise → `cmd` if set, else `shellFallback`.
///
/// `skipPermissions` and `chrome` have no default, so a spawn path cannot
/// leave either out and still compile: every caller passes the operator's
/// setting as it read it for this spawn, or the shipped default
/// (`Config.claudeSkipPermissionsEnabledDefault`,
/// `Config.claudeChromeEnabledDefault`) when that read failed.
///
/// `skipPermissions` is the operator's setting
/// (`Config.claudeSkipPermissionsEnabled`, on unless the operator turns it
/// off), and decides the first bracketed flag above. True adds
/// `--dangerously-skip-permissions` to both claude branches; false leaves it
/// out, and Claude Code asks for permission as it does when run by hand. It
/// never touches `cmd` / `shellFallback`, which are not claude.
///
/// `sessionName`, when non-nil and not blank, adds ` --name <escaped>` to both
/// claude branches (never to `cmd` / `shellFallback`, which are not claude).
/// Callers pass `ClaudeSessionTitle`'s wanted title — the worktree's display
/// name, suffixed for every Claude tab after the first — so the session
/// announces itself under the name the user sees in the app; that is the
/// address peers use for Claude Code's cross-session `ListAgents` /
/// `SendMessage`. Without it a session names itself after its
/// working-directory folder slug, which never matches an app-side rename.
/// `--name` only sets the name at spawn; a later rename reaches the running
/// session through the `UserPromptSubmit` hook's `sessionTitle` on its next
/// prompt (see `ClaudeHookOverlay.sessionTitleCommand`). Display names are unvalidated free
/// text, so the name is sanitized here rather than at the rename handler (see
/// `sanitizedSessionName`) — renaming must keep meaning what the user typed.
///
/// `chrome` decides the second bracketed flag: `true` adds ` --chrome` to
/// both claude branches, right after the permission flag when there is one,
/// and never to `cmd` / `shellFallback`. Callers pass the operator's
/// `Config.claudeChromeEnabled` (on unless the operator turns it off), so
/// every Claude session TBD starts — a new tab, a resume after hibernation, a
/// revive, a profile swap, a fork — opens with Claude in Chrome whichever
/// profile it runs under. `false` adds nothing, never `--no-chrome`: each profile's own
/// "Enabled by default" setting in its `.claude.json` then decides.
///
/// If we built a claude command (resume or fresh), `sensitiveEnv` carries the
/// auth + routing env vars for the spawned session (plus
/// `DISABLE_AUTO_UPDATE=true`, an rc-affecting toggle that must reach the
/// process env before .zshrc runs so oh-my-zsh's update prompt can't block
/// the agent spawn):
/// - oauth: `CLAUDE_CONFIG_DIR=<profileDir>` (no auth token; user `/login`s into this dir)
/// - oauth token: `CLAUDE_CODE_OAUTH_TOKEN=<secret>` + `CLAUDE_CONFIG_DIR=<profileDir>`
///   (same isolated dir as oauth; the stored `claude setup-token` authenticates
///   it instead of a `/login`). The token rides the process environment only —
///   like `ANTHROPIC_API_KEY` it is never a routing key, so it never lands in
///   the session's `ps` argv.
/// - api key (direct or proxy): `ANTHROPIC_API_KEY=<secret>` + `CLAUDE_CONFIG_DIR=<profileDir>`
///   (+ `ANTHROPIC_BASE_URL`, `ANTHROPIC_MODEL` for proxy)
/// - bedrock: `CLAUDE_CODE_USE_BEDROCK=1` + `AWS_REGION` + optional `AWS_PROFILE`
///   + `ANTHROPIC_MODEL` (no token; AWS SDK credential chain handles auth)
///
/// Secrets are **never** embedded in the returned `command` string — callers
/// must pass `sensitiveEnv` through `WorktreeLifecycle.spawnTerminal(sensitiveEnv:)`,
/// which makes it the holder job's process environment, so it never appears
/// in the long-running shell command's `ps` argv.
///
/// `sessionModEnvironment` (from `SessionModSpawn.prepare`) is merged into
/// `sensitiveEnv` on both claude branches; it is empty when every session-mod
/// feature is off, which leaves the result unchanged.
///
/// `sensitiveEnv` is **not** populated when the resolved path is `cmd` or
/// `shellFallback`, since those branches are for non-claude shells.
enum ClaudeSpawnCommandBuilder {
    /// The permission flag both Claude branches carry while the
    /// skip-permissions setting is on (`build`'s `skipPermissions`).
    static let skipPermissionsFlag = "--dangerously-skip-permissions"

    /// The flag both Claude branches carry when the caller passes `chrome: true`.
    static let chromeFlag = "--chrome"

    /// The two launch settings' shipped defaults, worded for the error a spawn
    /// site logs when its config read failed and it falls back to them.
    static let shippedLaunchDefaultsSummary =
        "skip-permissions \(Config.claudeSkipPermissionsEnabledDefault ? "on" : "off"), "
        + "Chrome \(Config.claudeChromeEnabledDefault ? "on" : "off")"

    /// The permission class a session `build` launches starts in, for a given
    /// skip-permissions setting: `bypass` when the setting is on, because both
    /// Claude branches then carry `skipPermissionsFlag`; `prompting` when it is
    /// off, because they then carry no permission flag at all.
    ///
    /// Read by the peer roster (`DatabaseLocalSessionDirectory`) with the
    /// setting's current value, as the class every TBD-spawned Claude session
    /// runs as. A remote peer's message into one is stamped with it as
    /// `from-mode`; Claude Code delivers without a click only when that class
    /// equals the receiver's own. Kept beside the flag so a change to when the
    /// flag is passed means revisiting this too.
    static func spawnedPermissionClass(skipPermissions: Bool) -> ShadowPeerPermissionClass {
        skipPermissions ? .bypass : .prompting
    }

    struct Result: Equatable {
        let command: String
        /// Env vars containing secrets, routing config, or rc-affecting
        /// toggles (DISABLE_AUTO_UPDATE). Keep using tmux's `-e KEY=VALUE`
        /// flag for all of these: secrets must not leak via `ps`, and rc
        /// toggles must be set before .zshrc runs.
        let sensitiveEnv: [String: String]
    }

    static func build(
        resumeID: String?,
        forkSession: Bool = false,
        freshSessionID: String?,
        appendSystemPrompt: String?,
        initialPrompt: String?,
        initialPromptFilePath: String? = nil,
        profileSecret: String?,
        profileKind: CredentialKind? = nil,
        profileBaseURL: String? = nil,
        profileModel: String? = nil,
        profileAwsRegion: String? = nil,
        profileAwsProfile: String? = nil,
        profileConfigDir: String? = nil,
        cmd: String?,
        shellFallback: String,
        settingsOverlayPath: String? = nil,
        pluginDirPath: String? = nil,
        extraPluginDirs: [String] = [],
        envSettingOverrides: [String: ClaudeEnvValue] = [:],
        sessionName: String? = nil,
        skipPermissions: Bool,
        chrome: Bool,
        sessionModEnvironment: [String: String] = [:],
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Result {
        // Optional --settings flag merged into the claude invocation.
        // Claude's --settings flag MERGES with ~/.claude/settings.json
        // (array settings concatenated + deduplicated). So we can ship
        // a TBD-owned overlay carrying the SessionStart hook etc. without
        // touching the user's settings.json. Only emitted when an overlay
        // path was supplied AND it exists on disk — otherwise the spawn
        // would fail with "settings file not found".
        let settingsFlag: String
        if let p = settingsOverlayPath, fileExists(p) {
            settingsFlag = " --settings \(shellEscape(p))"
        } else {
            settingsFlag = ""
        }

        let ownPluginFlag: String
        if let p = pluginDirPath, fileExists(p) {
            ownPluginFlag = " --plugin-dir \(shellEscape(p))"
        } else {
            ownPluginFlag = ""
        }

        // A terminal's own plugin folders follow TBD's, in order. A folder that
        // vanished is skipped with a warning (a stale entry must not stop the
        // session from starting); repeats and TBD's own folder are dropped.
        var extraPluginFlag = ""
        var seenPluginDirs: Set<String> = pluginDirPath.map { [$0] } ?? []
        for dir in extraPluginDirs where seenPluginDirs.insert(dir).inserted {
            if fileExists(dir) {
                extraPluginFlag += " --plugin-dir \(shellEscape(dir))"
            } else {
                pluginDirLogger.warning("skipping missing plugin folder: \(dir, privacy: .public)")
            }
        }
        let pluginFlag = ownPluginFlag + extraPluginFlag

        // Session name for Claude Code's cross-session peer registry. Blank,
        // whitespace-only and control-character-only names are dropped rather
        // than passed through: `--name ''` would register an unaddressable
        // session.
        let nameFlag: String
        if let sanitized = sanitizedSessionName(sessionName) {
            nameFlag = " --name \(shellEscape(sanitized))"
        } else {
            nameFlag = ""
        }

        // The trailing initial-prompt argument. Inline text is shell-escaped
        // into the command; a file path is read by the launching shell at
        // spawn, so the prompt never has to fit in the command string.
        //
        // `--` ends Claude Code's options before the prompt. Shell quoting
        // keeps the prompt one argument, but Claude Code still parses an
        // argument that starts with `-` as an option: `- fix the tests` fails
        // with "unknown option", and a prompt of `--settings={…}` would load
        // settings whose hooks run shell commands. The prompt is user text
        // from the composer, a phone or a worktree's first message, so it is
        // never allowed to be read as a flag. No option before the `--`
        // takes a variable number of values, so nothing earlier swallows it.
        let promptArgument: String
        if let p = initialPrompt, !p.isEmpty {
            promptArgument = " -- \(shellEscape(p))"
        } else if let path = initialPromptFilePath, !path.isEmpty {
            promptArgument = " -- \"$(cat \(shellEscape(path)))\""
        } else {
            promptArgument = ""
        }

        // The operator's skip-permissions setting. Off leaves Claude Code to
        // ask for permission, as it does when run by hand.
        let permissionFlag = skipPermissions ? " \(skipPermissionsFlag)" : ""
        // Claude in Chrome, by the operator's setting. Only ever added: with
        // the setting off, each profile's own default decides.
        let chromeFlagText = chrome ? " \(chromeFlag)" : ""

        let base: String
        if let resumeID {
            let forkFlag = forkSession ? " --fork-session" : ""
            var b = "claude --resume \(resumeID)\(forkFlag)\(permissionFlag)\(chromeFlagText)"
                + "\(nameFlag)\(settingsFlag)\(pluginFlag)"
            b += promptArgument
            base = b
        } else if let sessionID = freshSessionID {
            var b = "claude --session-id \(sessionID)\(permissionFlag)\(chromeFlagText)"
                + "\(nameFlag)\(settingsFlag)\(pluginFlag)"
            if let prompt = appendSystemPrompt {
                b += " --append-system-prompt \(shellEscape(prompt))"
            }
            b += promptArgument
            base = b
        } else if let cmd {
            return Result(command: cmd, sensitiveEnv: [:])
        } else {
            return Result(command: shellFallback, sensitiveEnv: [:])
        }

        // Profile routing env. Non-secret, and ALSO re-exported inline in the
        // returned command (see `inlineExports`), so its keys are tracked here.
        var env: [String: String] = routingEnv(
            profileKind: profileKind,
            profileBaseURL: profileBaseURL,
            profileModel: profileModel,
            profileAwsRegion: profileAwsRegion,
            profileAwsProfile: profileAwsProfile,
            profileConfigDir: profileConfigDir
        )
        let routingKeys = Set(env.keys)
        // The profile's stored secret, under the env var its kind uses.
        // Secrets flow through tmux's `-e KEY=VALUE` (argv, no shell
        // parsing), so we don't need shell-escape allowlists here.
        // Storage-time validation rejects newlines / NULL bytes that would
        // break tmux's single-line arg parsing.
        // NEVER a routing key — secrets must not be inlined into the
        // command string (visible in `ps` for the pane's lifetime), which
        // is why they are assigned HERE and not in `routingEnv`.
        env.merge(credentialEnv(profileSecret: profileSecret, profileKind: profileKind)) { _, secret in secret }
        // Suppress oh-my-zsh's interactive "Would you like to update?" prompt.
        // It fires from .zshrc and would block the claude command until the
        // user answers — but an agent tab runs a command, not an interactive
        // shell for a human, so nothing should gate it. Plain shell tabs
        // (`cmd` / `shellFallback`, early-returned above) keep update checks.
        // Deliberately NOT a routing key: it must be in the process env
        // BEFORE .zshrc runs, which only tmux's `-e` flag achieves — an
        // inline export executes after all startup files and would be useless.
        env["DISABLE_AUTO_UPDATE"] = "true"
        // Registry-driven Claude spawn-env settings. This block only runs in
        // the Claude branches — the `cmd` / `shellFallback` branches return
        // earlier, before `env` exists — so non-Claude spawns are unaffected.
        for setting in ClaudeEnvRegistry.all {
            let value = envSettingOverrides[setting.id] ?? setting.defaultValue
            if let envValue = setting.emit(value) {
                env[setting.envVar] = envValue
            }
        }
        // The session mod's variables (`SessionModSpawn.prepare`), empty when
        // every feature is off. Process env only: like the registry settings
        // above they are not routing keys, so they are never inlined.
        env.merge(sessionModEnvironment) { _, mod in mod }

        // Re-export the profile ROUTING env inline, ahead of the claude
        // invocation. tmux's `-e KEY=VALUE` seeds the pane's initial process
        // environment, but the window runs `$SHELL -i -l -c <command>`
        // (see ShellLaunchComposer.shellFlags(forShell:)) and an
        // interactive login shell sources profile and rc files (~/.zshenv,
        // /etc/zprofile, ~/.zprofile, ~/.zshrc) BEFORE the -c command — any
        // `export CLAUDE_CONFIG_DIR=...` in those files silently clobbers the
        // -e value. That is exactly what broke profile login sessions for
        // users running a shell-based Claude account switcher: every
        // "isolated" session inherited the rc file's config dir instead of
        // the profile's. Inline exports execute AFTER every startup file,
        // so they deterministically win.
        //
        // Scope: only the profile routing keys (config dir, base URL, model,
        // bedrock/AWS vars) — they are non-secret and are what account
        // switchers clobber. The credential vars — ANTHROPIC_API_KEY for an
        // API-key profile, CLAUDE_CODE_OAUTH_TOKEN for a token profile — stay
        // -e-only: inlining either would leak the secret into the
        // long-running shell's `ps` argv.
        let inlineExports = env
            .filter { routingKeys.contains($0.key) }
            .sorted(by: { $0.key < $1.key })
            .map { "export \($0.key)=\(shellEscape($0.value));" }
            .joined(separator: " ")
        let command = inlineExports.isEmpty ? base : "\(inlineExports) \(base)"
        return Result(command: command, sensitiveEnv: env)
    }

    /// The **non-secret** routing environment a profile implies — which
    /// endpoint, account store and model a `claude` invocation runs against.
    /// Pure: a function of the profile fields alone, no DB, no filesystem.
    ///
    /// These are exactly the keys `build` re-exports inline into the command
    /// string (`inlineExports`), and they are safe there precisely because none
    /// of them is a credential: `ANTHROPIC_API_KEY` and `CLAUDE_CODE_OAUTH_TOKEN`
    /// come from `credentialEnv` and are never returned here, so nothing this
    /// function produces can leak a secret into `ps`.
    ///
    /// Extracted from `build` because the spawn path is no longer the only
    /// caller that has to run a session's `claude` binary the way the session
    /// runs it: `terminal.completions` probes it for the command list, and a
    /// probe that skipped these keys would run a Bedrock or custom-base-URL
    /// profile in first-party mode and answer with a list the real session does
    /// not have. The parameters mirror `build`'s, so both callers pass the same
    /// `resolvedProfile?.<field>` expressions.
    static func routingEnv(
        profileKind: CredentialKind?,
        profileBaseURL: String? = nil,
        profileModel: String? = nil,
        profileAwsRegion: String? = nil,
        profileAwsProfile: String? = nil,
        profileConfigDir: String? = nil
    ) -> [String: String] {
        var env: [String: String] = [:]
        if profileKind == .bedrock {
            env["CLAUDE_CODE_USE_BEDROCK"] = "1"
            if let r = profileAwsRegion { env["AWS_REGION"] = r }
            if let p = profileAwsProfile { env["AWS_PROFILE"] = p }
            if let m = profileModel { env["ANTHROPIC_MODEL"] = m }
            // Intentionally no ANTHROPIC_API_KEY / CLAUDE_CONFIG_DIR /
            // ANTHROPIC_BASE_URL for bedrock.
        } else {
            // For oauth profiles, no auth token — they use the isolated
            // CLAUDE_CONFIG_DIR to maintain an independent /login credential.
            if let baseURL = profileBaseURL { env["ANTHROPIC_BASE_URL"] = baseURL }
            if let model = profileModel { env["ANTHROPIC_MODEL"] = model }
            // Inject CLAUDE_CONFIG_DIR for all non-bedrock profiles that have
            // a config dir. The caller (resolveConfigDir) decides which kinds get
            // a dir, so if profileConfigDir is non-nil, inject it.
            if let configDir = profileConfigDir {
                env["CLAUDE_CONFIG_DIR"] = configDir
            }
        }
        return env
    }

    /// The credential a session on the profile authenticates with: its stored
    /// secret under the env var its kind uses. Empty for a kind that carries
    /// no TBD-stored secret, and when the secret is missing.
    ///
    /// Shared by `build` and `execEnvironment`, so a spawned session and a
    /// `tbd profile exec` child cannot disagree about which variable carries
    /// which kind's credential.
    static func credentialEnv(profileSecret: String?, profileKind: CredentialKind?) -> [String: String] {
        guard let secret = profileSecret, let kind = profileKind else { return [:] }
        switch kind {
        case .apiKey:
            return ["ANTHROPIC_API_KEY": secret]
        case .oauthToken:
            return ["CLAUDE_CODE_OAUTH_TOKEN": secret]
        case .oauth, .bedrock:
            // `.oauth` authenticates by a `/login` credential inside its
            // isolated CLAUDE_CONFIG_DIR, so a secret that somehow reached us
            // for one (a stale `<uuid>.token` file, say) is ignored rather
            // than injected — injecting it would silently outrank the dir's
            // own credential. `.bedrock` authenticates through the AWS SDK
            // credential chain and has no secret of ours to inject.
            return [:]
        }
    }

    /// The environment `tbd profile exec` gives its child: what a spawned
    /// session gets from its profile, and nothing a session gets from its
    /// terminal.
    ///
    /// The profile's routing keys and credential are layered **on top of** the
    /// merged env overrides, the order every spawn path gives a session, so an
    /// override can never clobber the account the profile names.
    ///
    /// What `build` adds beyond that is left out, because it belongs to a
    /// terminal rather than to a profile: `DISABLE_AUTO_UPDATE` exists to keep
    /// an interactive rc file from prompting, and the `ClaudeEnvRegistry`
    /// settings tune the interactive UI. A headless child has neither.
    static func execEnvironment(
        profileSecret: String?,
        profileKind: CredentialKind?,
        profileBaseURL: String? = nil,
        profileModel: String? = nil,
        profileAwsRegion: String? = nil,
        profileAwsProfile: String? = nil,
        profileConfigDir: String? = nil,
        envOverrides: [String: String] = [:]
    ) -> [String: String] {
        var env = envOverrides
        let profileEnv = routingEnv(
            profileKind: profileKind,
            profileBaseURL: profileBaseURL,
            profileModel: profileModel,
            profileAwsRegion: profileAwsRegion,
            profileAwsProfile: profileAwsProfile,
            profileConfigDir: profileConfigDir
        ).merging(credentialEnv(profileSecret: profileSecret, profileKind: profileKind)) { _, secret in secret }
        env.merge(profileEnv) { _, fromProfile in fromProfile }
        return env
    }

    /// Longest `--name` value TBD will emit. Display names are free text with
    /// no length ceiling of their own, and the whole invocation ends up in
    /// `#{pane_start_command}` and in `ps` argv; a name long enough to matter
    /// there is not an address anyone types anyway.
    static let maxSessionNameLength = 64

    /// The `--name` value for a display name, or nil when nothing addressable
    /// survives.
    ///
    /// `shellEscape` single-quotes and handles embedded apostrophes, but a
    /// single-quoted newline is still a newline: it would split
    /// `#{pane_start_command}` across lines and corrupt anything that reads the
    /// pane's command back. Control and format characters are stripped rather
    /// than escaped — they carry no meaning in an address — then the result is
    /// trimmed, length-capped, and trimmed again so a cap landing mid-space
    /// cannot leave a trailing blank.
    ///
    /// Deliberately here and not in the rename handler: sanitizing there would
    /// change what a rename means to the user, and the display name has many
    /// consumers that are perfectly happy with newlines.
    static func sanitizedSessionName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let stripped = String(String.UnicodeScalarView(
            raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        ))
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let capped = String(trimmed.prefix(maxSessionNameLength))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return capped.isEmpty ? nil : capped
    }
}
