# The skip-permissions toggle controls the spawn

Settings → General → Claude has a toggle, "Launch claude with --dangerously-skip-permissions". It
has never controlled anything. This spec connects it: the toggle decides whether TBD passes the
flag, and the peer roster reports the permission class that follows from it.

## Why

- **The toggle is not read.** The app stores it in `UserDefaults` under `skipPermissions`, and no
  code reads that key. The daemon builds every Claude command in `ClaudeSpawnCommandBuilder`, and
  both Claude branches carry `--dangerously-skip-permissions` unconditionally. An operator who
  turns the toggle off still gets sessions that skip every permission prompt.
- **The daemon cannot read app preferences.** The value has to live where the spawn command is
  built.

## Design

### The setting

- The toggle keeps its place and its label, and is on by default.
- **On:** both Claude branches carry `--dangerously-skip-permissions`, as they do today. That
  covers a new tab, a resume (after hibernation, a revive, or a profile swap) and a fork.
- **Off:** TBD omits the flag, and Claude Code asks for permission as it does when run by hand.
- **A change applies at the next start.** Every spawn path reads the setting when it builds the
  command. A running session keeps the mode it started in until it starts or resumes again. No
  daemon restart is needed.
- **Scope:** Claude sessions only. Codex sessions, remote sessions and cloud sessions do not
  change.
- The help text says what the toggle covers: every Claude session TBD starts or resumes, from
  the next start.

### Storage

- **Column:** `claude_skip_permissions_enabled INTEGER` in `config`, added by a `.sql` migration
  with no `DEFAULT` clause. NULL means nobody has chosen; `0` and `1` mean somebody did.
- **Default:** `Config.claudeSkipPermissionsEnabledDefault = true`, resolved as
  `claude_skip_permissions_enabled ?? Config.claudeSkipPermissionsEnabledDefault` in
  `ConfigRecord.toModel()`.
- **Model:** `Config.claudeSkipPermissionsEnabled: Bool`, decoded with the default when absent.
  The migration, the GRDB record and the shared model change in one commit.
- **RPC:** `config.setClaudeSkipPermissionsEnabled` with
  `ConfigSetClaudeSkipPermissionsParams { enabled }`, and `claudeSkipPermissionsEnabled`
  in `DaemonCapabilitiesResult`. Both follow the "Trust repos you add…" setting
  (`config.setAutoTrustWorktrees`, `DaemonCapabilitiesResult.autoTrustWorktrees`).
- **The old app value is ignored.** The app stops reading and writing the `skipPermissions`
  `UserDefaults` key and binds the toggle to the daemon value instead. The old value never
  changed a spawn, so every install starts at on, which is the behavior every install already
  has. An operator who had turned the old toggle off turns the new one off again.

This is a bug fix to an existing operator setting, not a feature flag: it restores what the
toggle already claims to do.

### The spawn command

- `ClaudeSpawnCommandBuilder.build` takes `skipPermissions: Bool` with no default, so a spawn
  path that leaves it out does not compile. When it is false, the builder leaves
  `--dangerously-skip-permissions` out of both Claude branches. The `cmd` and `shellFallback`
  branches are not Claude and never carried it.
- Each call site that builds a Claude command passes `config.claudeSkipPermissionsEnabled`, read
  together with the Chrome setting as `ClaudeLaunchSettings`. Worktree create is the one spawn
  path that reads config with `try`: a failed read fails the whole create, so it never spawns
  without the setting.
- **A failed config read adds no launch flag.** A spawn path that cannot read config passes
  neither `--dangerously-skip-permissions` nor `--chrome` (`ClaudeLaunchSettings.failSafe`), and
  logs an error that names the failed read and says the session starts with no launch flags. A
  failed read must not start a session in bypass when the operator may have turned bypass off.
  Every other use of the config at that call site keeps its own fallback. A hibernation wake logs
  the error only when it launches: a wake that adopts a holder that is still running starts no
  session and logs nothing. An in-place profile swap logs when it builds its command, before its
  wake runs, so it can log for a wake that is then refused or adopts a live holder.

### The peer roster

The roster (`DatabaseLocalSessionDirectory` in `RosterWatcher.swift`) reports a permission class
for every TBD-spawned Claude session, from
`ClaudeSpawnCommandBuilder.spawnedPermissionClass(skipPermissions:)`. A remote peer's message
into the session carries that class as `from-mode`.

- The static becomes a function of the setting: `bypass` when skip-permissions is on,
  `prompting` when it is off.
- The roster reads the setting's current value from the config store each time it lists
  sessions, and stamps every session with the class that value gives. It records no mode per
  session.
- **A stale class fails closed, in both directions.** When the operator changes the toggle
  while a session runs, that session's real class differs from the one the roster stamps until
  the session restarts. So does a session spawned while its config read failed: it starts with
  no permission flag, in `prompting`, while the roster stamps `bypass` once reads work again and
  the setting is on. TBD uses the stamp in one place only: as the class of the receiving
  local session on a message coming in from a remote peer
  (`ShadowPeerAttribution.grantedClass(forReceiver:)`). It is never attested on a message the
  session sends; the far side stamps those with its own receiver's class. So a stale stamp
  always differs from the real class of the session it describes: `prompting` into a session
  still in bypass, or `bypass` into a session that prompts. Claude Code holds a message whose
  class differs from the receiver's as `mode-mismatch` until a human approves it, so a stale
  stamp delays a message and cannot make any receiver deliver one it would not have delivered
  on its own. The roster already accepts this delay for a session whose mode drifts after
  launch.
- **A failed config read stamps `prompting`**, the class TBD stamps for any receiver it cannot
  vouch for (`ShadowPeerAttribution.unvouchedReceiverClass`). `prompting` never confers delivery
  a receiver would not grant on its own: a receiver that prompts delivers it, and a receiver in
  bypass holds it as `mode-mismatch` for a human to approve. It is also the class a session
  starts in when its own spawn cannot read config, since that spawn adds no permission flag.
- **The roster logs a run of failed reads once.** It lists sessions on every scan, so a config
  that stays unreadable would otherwise log the same error on each one. It logs the first failed
  read as an error and stays quiet through the failures after it. The first read that succeeds
  after them ends the run and is logged as a notice, so the next failure logs again.

## Testing

- **Builder:** on adds `--dangerously-skip-permissions` to the fresh and the resume command; off
  leaves it out of both; `cmd` and `shellFallback` never carry it.
- **Config:** the three states stay distinct. A row written before the migration reads NULL and
  resolves to on. An explicit `false` survives a change to
  `Config.claudeSkipPermissionsEnabledDefault`, while NULL follows it.
- **RPC:** setting the value round-trips through the config store and appears in
  `DaemonCapabilitiesResult`, both on and off.
- **Spawn paths:** each path that starts a Claude session carries
  `--dangerously-skip-permissions` exactly when the setting resolves on, and a path whose config
  read fails carries neither launch flag.
- **Roster:** with the setting on, sessions are stamped `bypass`; with it off, `prompting`; when
  the config read fails, `prompting`. Two failed listings in a row log one failure.
- **App:** the setter sends the new value, both on and off.

## Rejected alternatives

- **Carrying the old `skipPermissions` value into the daemon.** That value never changed a
  spawn. An operator who had turned it off long ago would suddenly get permission prompts after
  the upgrade, from a choice they could not see working.
- **Recording each session's mode on its terminal row at spawn.** The roster would always be
  right, at the cost of a second column and a write on every spawn path. A stale class already
  fails closed, so the record buys only fewer held messages after a toggle change.
- **Removing the toggle.** The operator asked for the toggle to work.
- **The shipped defaults on a failed config read.** Both defaults are on, so a spawn that fell
  back to them would start in bypass, and the roster would stamp `bypass`, for an operator who
  had turned bypass off.
