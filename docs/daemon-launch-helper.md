# Daemon launch helper (TBD Server)

On macOS 26 and later, quitting a GUI app can kill every process that app started, however
detached. TBD's daemon joins the launchd coalition of whatever starts it, TBD.app or a terminal
app, and so does every pty holder and agent the daemon spawns. When that app quits and macOS
decides it may not keep running in the background, loginwindow terminates the whole coalition
about a second later, and every session in it dies. An unattended `tbd update --auto` once killed a
live session this way while it replaced TBD.app. A Force Quit, background activity switched off for
TBD, or a GUI app an agent launched being force-quit can do the same, and so can quitting the
terminal app that started the daemon.

With `daemon_launch_helper_enabled` on, TBD starts the daemon through **TBD Server**, a small
helper app that submits it to launchd as a one-shot job. The daemon, its holders and its agents
then run in a coalition of their own, which no app's quit reaches. TBD Server is also the privacy
(TCC) identity of every session: macOS attributes a session's access to protected folders, the
local network and the microphone to TBD Server, not to TBD.app or your terminal, so TBD Server is
the app you grant those permissions to. The flag is off by default.

Design: [`specs/2026-11-22-daemon-launch-helper-design.md`](specs/2026-11-22-daemon-launch-helper-design.md).

## Turning it on

```bash
tbd config set daemon-launch-helper on
scripts/restart.sh    # in a checkout; or a tbd update that installs a build
```

The flag takes effect at the next daemon launch and never moves a running daemon, so the second
command launches one. `tbd update` launches a daemon only when it installs a build: when the
running build is already the newest, it installs nothing and the daemon keeps running. In that
case, with the TBD app running, stop the daemon with `kill "$(cat ~/tbd/tbdd.pid)"`, and the app
launches a new one through TBD Server within a few seconds. Sessions keep running in their pty
holders, and the new daemon adopts them. Then grant TBD Server the permissions below, and check
the result with `tbd doctor sessions`.

Every `tbd update` that installs a build, and every `scripts/restart.sh` that restarts the daemon,
installs TBD Server first, whatever the flag says. Each helper version is installed once, at
`~/tbd/helper/<version>/TBD Server.app`. The app never installs it. Both report what they did:

- **The install** – `tbd update` logs a `helper:` line, and `scripts/restart.sh` prints a `Helper:`
  line: `TBD Server <version> installed at <path>`, `TBD Server <version> already installed`, or a
  `warning:`. A failed install never fails the run; launches then fall back to a direct launch.
- **The launch** – after the handover, `launched through TBD Server (PID <n>)`, or a `WARNING:`
  naming why TBD Server could not launch the daemon (see "When it falls back").

## How a launch works

Four places launch a daemon, and each one asks the new daemon binary how to do it:

- `scripts/restart.sh`;
- `tbd update`, interactive and `--auto`;
- the app's auto-start, when `DaemonClient.connect` finds no daemon;
- `AppState.startDaemonAndConnect`, which the app takes after its first connect fails at launch,
  from its reconnect poll, and from the **Start Daemon** button.

The app's two paths share one launcher that runs one launch at a time, so they never start two
daemons.

The question is `TBDDaemon --launch-mode --home ~/tbd`. It reads the flag from `state.db`
read-only and prints `direct`, or `helper` and the path of the TBD Server executable for the helper
version it was built with. The launcher runs it in an empty temporary home and stops it after 5
seconds. Any failure, timeout or other output reads as `direct`.

In `helper` mode the launcher runs `TBD Server --launch`:

1. `--launch` writes a job into `~/tbd/helper/launches/<uuid>/` and bootstraps it into the GUI
   session's launchd domain as `com.github.cheapsteak.tbd.daemon.<uuid>`.
2. launchd runs the job, `TBD Server --job`, in a new coalition. `--job` spawns `TBD Server --serve`
   and exits at once.
3. `--serve` spawns the daemon. It stays as the daemon's parent and as the sessions' privacy
   identity until nothing else is left in its coalition.
4. `--launch` prints the daemon's pid, boots out the finished job and removes the launch directory.

The launcher then waits on that pid exactly as it waits on a direct launch. The daemon spawns
holders, and holders spawn agents, as before; each one inherits the job's coalition and has
`--serve` as its responsible process.

## Granting permissions to TBD Server

With the flag on, macOS asks about TBD Server whenever a session touches something protected, and
grants you gave TBD.app or your terminal app no longer reach your sessions. Each pane is under
**System Settings > Privacy & Security**:

- **Files & Folders** – Documents, Desktop, Downloads and removable volumes. TBD Server appears in
  this pane once macOS has asked on its behalf. Allow each folder in the prompt, or switch it on
  here afterwards.
- **Local Network** – for agents that reach hosts on your network, such as a dev server on another
  machine. The prompt names TBD Server and says "Agents in TBD sessions reach hosts on the local
  network." Without this grant, connections to local hosts fail with `EHOSTUNREACH`.
- **Microphone** – for voice input in an agent. TBD Server declares microphone use, so the first
  microphone request from a session prompts under TBD Server's name. Allow it there, or switch TBD
  Server on here afterwards. To clear the decision and be asked again, run
  `tccutil reset Microphone com.github.cheapsteak.tbd.server`.
- **Full Disk Access** – only where a session needs it. macOS never prompts for it: click **+**,
  press Cmd-Shift-G, enter the path of the installed helper, such as
  `~/tbd/helper/1/TBD Server.app`, and add it.

To raise the Files & Folders and Local Network prompts, run `tbd doctor sessions` in a TBD tab. It
lists `~/Documents`, `~/Desktop` and `~/Downloads` and connects to the default gateway, as a
session would.

## Checking it

Run `tbd doctor sessions` in a TBD tab. It asks the daemon how it was launched, finds the
coalition of every live session's holder, and reports what it can reach itself. Its lines, in
order:

- **`Daemon launch:`** – `helper (TBD Server <version>)`, `direct`, or
  `direct, after a failed helper launch: <reason>`.
- **`Daemon:`** – the daemon's pid and coalition, or `unknown (the pid file names no live daemon)`.
- **`Sessions:`** – how many sessions have a live holder, or `none live`. Each one follows on two
  lines: its tab label and terminal ID, then its holder's pid and coalition, marked
  `(the daemon's)` when the coalition is the daemon's own, and a verdict:
  - `protected` – a TBD Server `--serve` shares the holder's coalition and no GUI app does.
  - `exposed (no TBD Server in its coalition)` or `exposed (shares a coalition with <apps>)` – the
    session ends when an app in its coalition quits. An app here is a process LaunchServices lists
    as a running application, the kind loginwindow can quit; a command that merely runs from an
    `.app` bundle, such as a framework's `Python.app`, is not one. After a helper launch the line
    adds how to move the session under the current daemon, which depends on its tab:
    - **A Claude tab that is idle** – `park and wake it to move it under the current daemon`.
    - **A Claude tab mid-turn or waiting on a permission prompt** – `once it is idle, park and wake
      it …`, since a park refuses a running turn or a raised prompt.
    - **A Codex tab** – `exit Codex in it, then wake it …`. Exiting parks the tab, and its Wake
      button or `tbd terminal wake` resumes the session under the current daemon.
    - **Any other tab**, a shell or an agent TBD has no session to resume for, a Claude tab whose
      session id is blank included – `it cannot move: close it and open a new tab, which starts
      under the current daemon`.

    When the app is one an agent started inside the daemon's own coalition, it says instead that
    moving the session does not take it away from that app. A session outside that coalition lands
    in it when it moves, so while such an app runs there, its line says `moving it under the
    current daemon would not protect it: <apps> run in that daemon's own coalition` instead. When
    an app started in that coalition while doctor read it, and doctor found none there by name,
    the line says `moving it under the current daemon may not protect it: an application started
    in that daemon's own coalition while it was being read`, and advises no move.
  - `unknown (its coalition could not be read)`, or `unknown (the running applications could not
    be listed)` when it shares its coalition with a `--serve` but `lsappinfo` gave no answer, or
    `unknown (a process in its coalition could not be identified)` when no `--serve` is in sight
    but a running member, such as another user's process, would not give its executable's path.
- **A remedy line, after a direct launch** – printed below the sessions when there are any. With
  no fallback, it says no session the daemon starts is protected while it runs outside TBD Server,
  and gives the commands under "Turning it on". After a fallback, it says to run
  `scripts/restart.sh`, or a `tbd update` that installs a build, once the cause is fixed. Either
  way, it ends by saying how to move each exposed session: `park and wake each exposed session`
  when every one is an idle Claude tab, `close each exposed session's tab and open a new one` when
  none can move, and otherwise one clause for each kind of tab among them, as in the list above.
- **`Responsible process:`** – the process macOS attributes doctor's own access to, such as
  `TBD Server (pid <n>)`, or `unknown` when it cannot be read.
- **`~/Documents:`**, **`~/Desktop:`** and **`~/Downloads:`** – `listed`, `denied`, or
  `could not list (<reason>)`.
- **`Local network:`** – the answer to a TCP connect to the default gateway on port 80, given 2
  seconds: `allowed` when it connects or is refused, `denied` on `EHOSTUNREACH`, `unknown` on a
  timeout or any other error, each with the gateway's address; `no default gateway` when the
  routing table has no default route; `unknown (the default route could not be read:
  <reason>)` when `/sbin/route` gave no answer, a run stopped after 5 seconds included; or, with
  no connect tried, `unknown (gateway <address> is on <interface>, a VPN interface, which Local
  Network access does not cover)` when the default route goes through `utun`, `ipsec` or `ppp`
  (`the default route` stands in for `gateway <address>` when that route names no gateway).
- **A context line, after a helper launch only.** In a TBD tab, doctor runs under the sessions'
  `--serve` and shares their privacy identity, so its answers are theirs. It then notes that the
  first run there may raise macOS prompts naming TBD Server. Run anywhere else, it says its answers
  describe that shell's context, not the sessions'.

Doctor exits 2, with an `error:` line, when it cannot reach the daemon or list its sessions.

## Sessions started before the switch

- **A session keeps its coalition for life.** After you turn the flag on and relaunch, a session
  that a directly launched daemon started stays in the coalition of the app or terminal that started
  that daemon, until it ends or you move it. A wake spawns a new holder under the current daemon.
  `tbd doctor sessions` lists every such session as exposed, and says how to move each one. Move
  them before you rely on the protection, for example before quitting the terminal that ran the
  restart:
  - **A Claude tab** – once it is idle, choose **Hibernate** and then **Wake** in its tab's context
    menu.
  - **A Codex tab** – exit Codex in it. TBD parks the tab, and its **Wake** button, or
    `tbd terminal wake --terminal <id>`, resumes the session under the current daemon.
  - **A shell tab, or an agent tab TBD has no session for** – nothing can resume it, so close the
    tab and open a new one.
- **Sessions under an earlier `--serve` stay protected across a handover.** Every launch creates its
  own job, coalition and `--serve`. A handover's new daemon runs under a new `--serve`, and the
  holders the old daemon started stay under the old one, which runs until its last session ends.
  So after a few updates `ps` may show several `TBDServer --serve` processes, each kept alive by its
  own sessions.

## When it falls back

A helper launch that fails falls back to a direct launch, so a failure never leaves you without a
daemon. It costs the protection this feature adds, for that daemon and every session it starts.
The launcher removes any inherited `TBD_LAUNCH_*` labels from the daemon's environment and sets
`TBD_LAUNCH_FALLBACK_REASON` to one of these reasons:

- **`no helper at <path>`** – no TBD Server is installed for this helper version. The app never
  installs it, so an app launch before the first `tbd update` or `scripts/restart.sh` falls back
  this way.
- **`launchctl bootstrap failed (exit <n>): …`** – launchd refused the job. This is what happens
  over SSH with no GUI session: the job has no GUI domain to join, so a `tbd update` or
  `scripts/restart.sh` run there launches directly.
- **`launchctl bootstrap did not finish within 2 seconds`** – `launchctl` hung, and TBD Server
  killed it. Every `launchctl` call TBD Server makes has that limit, so a launch always ends
  within the launchers' 15 seconds.
- **TBD Server's own last error line** – for example `responsibility_spawnattrs_setdisclaim is
  unavailable`, `the daemon's pid did not arrive within 5 seconds`, `TBD Server claimed the launch
  but reported no result within a further 5 seconds`, or `the helper version directory is gone`
  (OrphanGC reclaimed that version after the launcher started it).
- **`TBD Server printed no pid`**, or **`TBD Server did not finish within 15s`**.

A `--launch-mode` question that fails is not a fallback: the launch is direct, and no reason is
recorded.

The reason shows in four places:

- **`tbd doctor sessions`** – the `Daemon launch:` line.
- **`daemon.status`** – `launchFallbackReason`, with `launchMode` absent. `tbd daemon status --json`
  prints it. A helper launch sets `launchMode` to `helper` and `helperVersion` to the version.
- **`scripts/restart.sh` and `tbd update`** – `WARNING: TBD Server could not launch the daemon
  (<reason>); launching it directly`, on stderr and in `~/tbd/updates/update.log` respectively.
- **The app** – its unified log, subsystem `com.tbd.app`, category `DaemonClient`.

## Helper versions

TBD Server is installed once per `HelperVersion`, a number the daemon and the helper are built
with, and `TBD Server --helper-version` prints it. Each version is signed ad hoc once, at install,
and never rebuilt in place. macOS ties a grant to that exact signed build, so the grants last
through every update that keeps the version.

A build that changes the helper bumps `HelperVersion`, and the next `tbd update` or
`scripts/restart.sh` installs the new version beside the old one. **A new version needs every grant
again.** Worktrees on different helper versions each launch their own, so switching between them
keeps each version's grants. A version unused for 30 days is removed, and its grants with it; an
install that brings it back needs them again.

## What lives under `~/tbd/helper/`

- **`<version>/TBD Server.app`** – an installed helper, with a `last-used` stamp beside it that
  every launch touches.
- **`launches/<uuid>/`** – one launch's private directory, mode `0700`, holding `job.plist`,
  `claim` and `pid`, each `0600`, since the plist carries the launcher's environment. `--launch`
  removes it when the launch ends, and boots out its launchd registration
  `com.github.cheapsteak.tbd.daemon.<uuid>`.
- **`versions.lock`** – keeps a launch and the removal of its version from overlapping. It is never
  removed.
- **`.install-*` and `.reclaim-*`** – what an install, or an OrphanGC removal, killed partway
  leaves.

OrphanGC reclaims all of it under `gcEnabled`: launch directories and registrations a launch left
behind, version directories and `.install-*` temporaries unused for 30 days, and `.reclaim-*`
leftovers. "Launch helper residue" in [`orphan-gc.md`](orphan-gc.md) gives the rules. `--serve`
processes need no reconciler: each runs only while another process in its coalition does.

## Turning it off

```bash
tbd config set daemon-launch-helper off
```

This too takes effect at the next daemon launch; `scripts/restart.sh`, or a `tbd update` that
installs a build, launches one now. Sessions already under TBD Server keep its coalition, and its
protection, until they end. Sessions the new daemon starts join the coalition of whatever launched
it. TBD Server stays installed, since every update installs it whatever the flag says.
