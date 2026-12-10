# Claude sessions start with Chrome on

TBD starts every Claude session with `--chrome` unless the operator turns that off in Settings.
Claude in Chrome lets a session drive the operator's own Chrome through the browser extension.

## Why

- **Chrome depended on which profile a session used.** Claude Code turns Chrome on at start-up
  in one of three ways: the `--chrome` flag, `CLAUDE_CODE_ENABLE_CFC=1` in the environment it
  starts with, or the "Enabled by default" setting (`claudeInChromeDefaultEnabled`) in its global
  config file, `.claude.json`. TBD passed neither the flag nor the variable, so the setting
  decided. Under TBD each model profile has its own `CLAUDE_CONFIG_DIR` and so its own
  `.claude.json`, because that file holds the login. A session that moved to a profile where
  nobody had turned the setting on lost its Chrome tools. Field case: a session moved from a
  profile with the setting on to one where it was off, and the Chrome tools were gone after the
  restart.
- **The fix by hand does not last.** Setting `claudeInChromeDefaultEnabled` in each profile's
  `.claude.json` works, but it has to be done again for every new profile, and it edits a file
  that Claude Code owns and rewrites while it runs.

## Design

### The setting

- **Settings → General → Claude** gets a toggle, **"Launch claude with --chrome"**, directly
  under "Launch claude with --dangerously-skip-permissions". It is on by default.
- **On:** every Claude session TBD starts gets `--chrome`. That covers a new tab, a resume (after
  hibernation, a revive, or a profile swap) and a fork.
- **Off:** TBD adds nothing. Each profile's own "Enabled by default" setting decides, as it did
  before this change. TBD never passes `--no-chrome`.
- **A change applies at the next start.** Every spawn path reads the setting when it builds the
  command, so a running session keeps what it started with and picks up a change the next time
  it starts or resumes. No daemon restart is needed.
- **Scope:** Claude sessions only. Codex sessions, remote sessions and cloud sessions are not
  started by `ClaudeSpawnCommandBuilder` and do not change.

### Storage

The daemon builds the spawn command, so the setting lives in the daemon's `config` table, not
in the app's `UserDefaults`.

- **Column:** `claude_chrome_enabled INTEGER`, added by a `.sql` migration with no `DEFAULT`
  clause. NULL means nobody has chosen; `0` and `1` mean somebody did.
- **Default:** `Config.claudeChromeEnabledDefault = true`, resolved as
  `claude_chrome_enabled ?? Config.claudeChromeEnabledDefault` in `ConfigRecord.toModel()`. That
  constant is the one place the default lives. An install that never touched the toggle follows
  it, and an explicit choice survives any later change to it.
- **Model:** `Config.claudeChromeEnabled: Bool`, decoded with the default when absent, so older
  JSON still decodes. The migration, the GRDB record and the shared model change in one commit.
- **RPC:** `config.setClaudeChromeEnabled` with `ConfigSetClaudeChromeEnabledParams { enabled }`
  writes the column. `DaemonCapabilitiesResult` carries `claudeChromeEnabled` so the app can show
  the current value. Both follow the existing "Trust repos you add…" setting
  (`config.setAutoTrustWorktrees`, `DaemonCapabilitiesResult.autoTrustWorktrees`).

This is an operator preference, not a feature flag. It acts only when a session starts, kills
nothing, deletes nothing and moves no UI, so the default-off rule for risky behavior does not
apply. The default is on because the operator asked for Chrome in every session.

### The spawn command

- `ClaudeSpawnCommandBuilder.build` takes `chrome: Bool` with no default, so a spawn path that
  leaves it out does not compile. When it is true, the builder adds ` --chrome` to both Claude
  branches, `claude --resume …` and `claude --session-id …`. It never adds the flag to the `cmd`
  or `shellFallback` branches, which are not Claude.
- Each call site that builds a Claude command passes `config.claudeChromeEnabled`, read
  together with the skip-permissions setting as `ClaudeLaunchSettings`. Worktree create is the one
  spawn path that reads config with `try`: a failed read fails the whole create, so it never
  spawns without the setting.
- **A failed config read adds no launch flag.** A spawn path that cannot read config passes
  neither `--chrome` nor `--dangerously-skip-permissions` (`ClaudeLaunchSettings.failSafe`), and
  logs an error that names the failed read and says the session starts with no launch flags. The
  read cannot tell what the operator chose, and a failed read must not start a session in bypass
  the operator may have turned off; without `--chrome`, each profile's own "Enabled by default"
  setting decides, as it does when the toggle is off. Every other use of the config at that call
  site keeps its own fallback. A hibernation wake logs the error only when it launches: a wake
  that adopts a holder that is still running starts no session and logs nothing. An in-place
  profile swap logs when it builds its command, before its wake runs, so it can log for a wake
  that is then refused or adopts a live holder.

### Placement

The flag is part of the `claude` argv, and no user-land surface edits that argv: env overrides,
hooks and the per-repo files under `~/tbd/repos/<repoID>/` cannot add a flag. So the flag is
compiled, and the choice of whether to pass it is an operator setting with a UI toggle.

## Known risk

A logged-in profile that has never shown Claude in Chrome shows a one-time "Claude in Chrome"
info screen when a session starts with `--chrome` ("enter to continue · esc to close"). Claude
Code records `hasCompletedClaudeInChromeOnboarding` in that profile's `.claude.json` as soon as
the screen appears, so each profile shows it once, ever. Measured on Claude Code 2.1.341: two
profiles that had never shown it showed it on the first `--chrome` start and had the key set
afterwards; a profile with no working login showed no screen.

The operator accepted the screen. One interaction follows from it. A first message that TBD
types into a new session is pasted after the `SessionStart` hook plus a one-second settle, and
the column that holds it is cleared on the paste. If the info screen is still open then, the
paste lands in the screen, and that message is lost rather than kept for recovery. This can
happen at most once per profile: on the first TBD session with Chrome on, for a profile that has
never shown the screen, and only when that session gets a typed first message.
A session that TBD starts with nobody watching, such as one the opt-in session restore brings back
after a restart, types nothing into the pane, so it loses nothing: it waits on the screen until
someone opens it and presses Enter. Whether the
screen opens before or after `SessionStart` was not measured. TBD does not pre-answer this screen
the way it pre-answers folder trust: the screen is Claude Code's notice about what Chrome access
allows, and the operator should read it once.

## Testing

- **Builder:** on adds `--chrome` to the fresh and the resume command; off adds nothing; the
  `cmd` and `shellFallback` branches never carry it, on or off.
- **Spawn paths:** each path that starts a Claude session carries `--chrome` exactly when the
  setting resolves on, and a path whose config read fails carries neither launch flag.
- **Config:** the three states stay distinct. A row written before the migration reads NULL and
  resolves to on. An explicit `false` survives a change to `Config.claudeChromeEnabledDefault`,
  while NULL follows it.
- **RPC:** setting the value round-trips through the config store and appears in
  `DaemonCapabilitiesResult`, both on and off.
- **App:** the setter sends the new value, both on and off.

## Rejected alternatives

- **`CLAUDE_CODE_ENABLE_CFC=1` in the session environment.** It is not in `claude --help`, and
  every child process inherits it, so a `claude -p` that the session runs in a shell would try to
  connect to Chrome as well. An operator can already set it through the global env overrides
  without any new code.
- **Writing `claudeInChromeDefaultEnabled` into each profile's `.claude.json`.** TBD already
  writes that file to pre-answer folder trust, so the write itself is possible. But it would
  replace each profile's own Chrome choice with TBD's, and "off" could then only be expressed by
  overwriting that choice again. The flag keeps TBD's decision in TBD's config and leaves every
  profile's own setting as the operator left it, which is what "off" falls back to.
- **`--no-chrome` when the toggle is off.** It would override a profile whose own setting is on.
  Off means TBD does not decide, which keeps the behavior from before this change.
- **Per-repo or per-profile overrides.** Nothing asks for them yet.
