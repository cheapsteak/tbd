# Claude sessions continue on another account without asking

When TBD resumes a Claude session under a different account, the session continues there without
Claude Code's "This session belongs to another account" dialog. A checkbox in Settings, on by
default, turns this off.

## Why

TBD resumes a session under another account when the user switches a tab's profile, or wakes a tab
whose profile changed while it was parked. Claude Code answers such a resume with a dialog that
asks whether to copy the conversation to the new account.

- **The user already answered.** They picked the other profile in TBD.
- **The dialog is invisible to TBD.** It opens before any hook runs, so the tab looks idle instead
  of blocked.
- **Accepting it changes the session's identity.** Claude Code copies the conversation into a new
  session with a new name, so other sessions can no longer reach it by its old name.

### Evidence

Measured on Claude Code 2.1.356, moving one session between two accounts.

- **Without the variable,** an in-place profile switch stopped at the dialog, before any hook.
  Choosing "Copy to \<account\> and continue" asked a second time. The tab then had a new session
  id and a new name, made from its first prompt plus "(Branch)". Its old name stopped resolving in
  `ListAgents` and `SendMessage`. TBD's terminal id did not change.
- **With `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1`,** `claude --resume <id> --name <name>` under the
  other account asked nothing. It kept the session id and the name, and answered from the earlier
  conversation. A `SendMessage` to the old name was accepted into its inbox. This run was made by
  hand, not through `terminal.swapProfile`.
- **In both cases** Claude cannot reuse its earlier thinking from the other organization, so the
  first reply may be slower and use more tokens.

## What the user gives up

**The conversation, including files Claude read, is shared with the new account without a prompt.**
With the dialog off, nothing asks before that happens. The checkbox's help text says so. A user who
moves between accounts that must not see each other's work should turn the setting off.

## Design

### The setting

- **Settings → General → Claude** has a checkbox, **"Continue sessions on another account without
  asking"**, under "Launch claude with --chrome". It is on by default.
- **On:** TBD sets `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG=1`, Claude Code's documented switch for the
  dialog, on every Claude process it starts.
- **Off:** TBD adds nothing, and Claude Code asks.
- **A change applies at the next start.** Every spawn path reads the setting when it starts a
  session. A running session keeps what it started with. No daemon restart is needed.
- **Scope:** new tabs, resumes, wakes, in-place profile switches, forks, reopened tabs and revived
  worktrees. Shell and Codex tabs never get the variable from TBD, and neither do cloud or remote
  sessions.

This is an operator preference, not a soak flag. It acts only when a session starts, after a user
chose the account. It is on by default because the user asked for no dialog.

### Storage

- **Column:** `config.claude_cross_account_resume_enabled INTEGER`, added with no `DEFAULT` clause.
  NULL means nobody has chosen; `0` and `1` mean somebody did.
- **Default:** `Config.claudeCrossAccountResumeEnabledDefault = true`, applied in
  `ConfigRecord.toModel()`. An install that never touched the checkbox follows the constant, and an
  explicit choice survives a change to it.
- **RPC:** `config.setClaudeCrossAccountResumeEnabled` writes the column. `config.get` and
  `daemon.capabilities` carry the resolved value. The `tbd` CLI has no command for it, as it has
  none for the `--chrome` setting.

### The session's environment

`ClaudeLaunchSettings` carries the value beside the skip-permissions and `--chrome` settings, so it
reaches the same spawn paths. Each path composes the process environment with
`ClaudeLaunchSettings.processEnvironment(overrides:builder:)`, in rising order of precedence:

1. the variable this setting adds;
2. the user's env overrides (global, then repo, then profile);
3. the auth and routing variables of the command builder.

So a user's own override of `CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG` wins over the value TBD adds.

**A failed config read adds nothing.** A spawn path that cannot read config uses
`ClaudeLaunchSettings.failSafe`, as it does for the launch flags. TBD then cannot tell whether the
user kept the dialog, and must not share a conversation on a guess.

**The variable is not inherited through the daemon.** A daemon restarted from inside a TBD Claude
tab inherits that tab's environment. `SpawnBaseEnvironment` drops the variable from what the daemon
passes on. Otherwise it would reach shell and Codex tabs, and would stay in force after the user
turned the setting off. A value set with `launchctl setenv` is dropped too; a value in a shell
startup file or in TBD's env overrides still applies.

## Testing

- **Config:** NULL reads as unset and follows the default; an explicit `false` survives a change to
  the default; the RPC round-trips both values.
- **Environment:** on sets the variable to `1`, off does not, a failed read does not, and a user's
  override wins.
- **Spawn paths:** each path that starts a Claude session is run with the setting untouched, on and
  off. A profile switch of a parked tab followed by its wake runs through the real swap and wake
  code, and a live test covers the in-place switch. Shell and Codex tabs never carry the variable.
- **App:** the checkbox's setter sends both values, and the help text states what is shared.

## Rejected alternatives

- **Answering the dialog with keystrokes.** TBD would have to read the screen to know the dialog is
  open, which the repo forbids, and it would break whenever the dialog's text or order changes. The
  answer would also still produce the new session id and name.
- **Repairing the tab's name after the copy.** The copy is a new session with a new id, so TBD would
  have to rename it and update every record of the old id. Messages sent to the old name in the
  meantime would be lost, and the dialog would still block the tab.
- **An entry in `ClaudeEnvRegistry`.** It needs no column, but its values are layered over the
  user's env overrides, and it applies its default when config cannot be read. Both are wrong here.
- **Setting the variable only when the account changes.** TBD would have to work out which account a
  session last ran under. The variable has no effect on a session that stays on its account, so
  setting it everywhere is simpler and misses no path.
