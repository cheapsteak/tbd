# Launch the daemon outside any app's coalition

On macOS 26 and later, quitting a GUI app can kill every process that app started, however
detached. TBD's daemon inherits the launchd coalition of whatever starts it, TBD.app or a
terminal app, and so does every holder and agent the daemon spawns. This spec starts the daemon
through a small, stable helper app, **TBD Server**, as a one-shot launchd job. The daemon and its
sessions then sit in a coalition of their own. The helper is also the privacy (TCC) identity the
user grants protected-folder and Local Network access to, so agents keep working.

The behavior ships behind `daemon_launch_helper_enabled`, default off.

The maintainer chose the helper-app approach over the alternatives below, ad-hoc signing with a
build-once install, and onboarding by documentation and a CLI check during the soak, with an
onboarding UI as a precondition for graduation.

## Why

### The incident

On 2026-11-22 an unattended `tbd update --auto` killed live Claude session
`85F0BF14-3777-4E44-B844-36ECA4537919`. Its holder (pid 60212) and agent (pid 60213) had been
spawned by a daemon that TBD.app auto-started, so both were in the app's coalition. The unified
log shows the kill:

- **14:00:57.627** – loginwindow: `applicationDeath: app=… "TBD" (63631), has related coalition
  pids [ 60051/tmux, 60052/zsh, 60212/TBDHolder, 60213/2.1.330, … ]`.
- **14:00:57.633** – backgroundtaskmanagementd: `bundle … node has changed`, then
  `BTMCodeSignInfo initWithURL: result=-67028` ("bundle format unrecognized, invalid, or
  unsuitable"), then `checkTasksAllowedInBackgroundForAppURL: result=invalid parameter (-98)`.
  update.sh was swapping `/Applications/TBD.app` while Background Task Management (BTM) read it.
- **14:00:57.634** – loginwindow: `askBTM: Error -98 … so not allowed to run in the
  background` → `scheduling its subordinates' termination`.
- **14:00:58.701** – loginwindow: `… not allowed by BTM so terminating its subordinates` →
  `_LSForceQuitApplication` → `quitOrKillSubordinateProcesses`.
- **14:00:58.709** – the agent enters its exit handler. The holder dies by SIGTERM's default
  action and leaves its socket behind, so the new daemon's probe gets `ECONNREFUSED` at 59.493.

An hour earlier the same kind of update quit the app too. That time BTM read a whole bundle and
answered "unknown to BTM … temporarily allowed … because record not found", and nothing died.
Sessions spawned by a daemon that update.sh had started from a terminal survived both quits:
they sat in the terminal's coalition, not the app's.

### The mechanism

- **macOS polices processes that outlive their app.** WWDC25 session 246 announced that macOS
  Tahoe detects processes an app started with fork, exec or `posix_spawn` that keep running after
  it exits. Apple documents the user-facing policy in "Managing ongoing background processes in
  your Mac" and nothing below it.
- **loginwindow decides from BTM's answer.** When a foreground app dies with other processes in
  its coalition, loginwindow asks BTM whether the app may run in the background:
  - "allowed", or "unknown, temporarily allowed": the processes are kept.
  - "not allowed": about a second later loginwindow SIGTERMs every process in the coalition.
  - An error, such as -98: treated as "not allowed".
- **Force Quit takes a path with no BTM question** (`terminateAppAndSubprocesses`, reported in
  herdr#5205). Switching the app off in Login Items & Extensions also terminates its subordinates
  (t3code#26604).
- **Coalition membership survives every detachment a process can do to itself.** fork,
  `posix_spawn`, `setsid`, a double fork and `responsibility_spawnattrs_setdisclaim` all leave
  the child in its parent's coalition (diri#648 measured this with `lsappinfo`). A launchd job
  that the coalition bootstraps and that keeps running is unloaded with it (diri#742, Kaku#591,
  herdr#4920).
- **A one-shot launchd job whose process exits at once does escape.** launchd gives each job a
  coalition of its own. herdr#5236 starts its server as a job whose process forks the server and
  exits, and its maintainer verified that the server survives Cmd-Q of the terminal.

### What a fixed update does not fix

update.sh installs the new bundle before it stops the app, so `/Applications/TBD.app` holds a
complete, validly signed bundle when loginwindow checks the quit (`docs/updating.md`, "What
`tbd update` does").
That removes this incident's trigger and nothing else. Sessions in an app's coalition still die
when:

- the user Force Quits the app;
- the user switches off TBD's background activity, which the Dock menu offers after the first
  background run, so every later quit reads "not allowed";
- BTM fails for any other reason;
- a GUI app an agent launched is force-quit and takes the coalition with it (agterm#985,
  diri#693, herdr#5784).

The same holds for a terminal app's coalition. On the machine that lost the session, measured
with `proc_pidinfo(PROC_PIDCOALITIONINFO)`, the running daemon, all six holders and their
agents shared resource coalition 106897 with iTerm2. Quitting iTerm2 under a "not allowed"
answer would have killed every session.

## Constraints

### Privacy identity

macOS grants protected-folder access (`~/Documents`, `~/Desktop`, `~/Downloads`, removable
volumes), Full Disk Access and Local Network access to a process's **responsible process**, not
to the process itself.

- **Children inherit responsibility** through fork, exec and `posix_spawn` (DTS, forum 805245).
  Today an agent uses the grants of whatever started the daemon: iTerm2's, or TBD.app's.
- **A launchd job is its own responsible process.** It does not inherit the grants of the app
  that bootstrapped it. After herdr moved its server to a launchd job, its panes lost Local
  Network, Files & Folders and removable volumes (herdr#808).
- **Inheriting another app's grants requires being spawned by that app,** which puts the process
  in that app's coalition. No source found offers both.
- **Attribution reportedly breaks once the responsible process exits.** In herdr#808, LAN access
  flipped mid-run when the spawner exited; claude-code#59065 and herdr#3239 report "Failed to
  create Attribution Chain" for a daemon re-parented to launchd. These are reports, not Apple
  documentation.
- **An ad-hoc signature identifies one exact build** (TN3127), so rebuilding an ad-hoc binary
  drops its grants. Local Network also keys on the main executable's UUID (TN3179).
- **Local Network fails silently for a process with no bundle.** There is no prompt and no
  Settings entry, and connections fail with `EHOSTUNREACH` (herdr#808, forum 778457). A bundle
  with `NSLocalNetworkUsageDescription` gets a prompt that names it.

### Cost of a launchd launch

- **Latency:** about 60 ms median, 115 ms at worst, per job (herdr-core#98). TBD launches one job
  per daemon start.
- **launchd can accept a job and never run it** (diri#716). The launcher needs a deadline and a
  fallback.
- **Finished jobs stay registered until something boots them out** (wmux#2003).

## Design

### Components

**TBD Server.app**, a new helper bundle:

- built from a new executable target, `Sources/TBDServer`, with its own `Info.plist`: bundle
  identifier `com.github.cheapsteak.tbd.server`, `LSUIElement`, an
  `NSLocalNetworkUsageDescription` that says agents in TBD sessions reach hosts on the local
  network, the `NSMicrophoneUsageDescription` TBD.app carries, since macOS denies a microphone
  request silently when the responsible app declares no use, and the three folder purpose strings
  TBD.app carries, `NSDesktopFolderUsageDescription`, `NSDocumentsFolderUsageDescription` and
  `NSDownloadsFolderUsageDescription`, worded as TBD.app's are, so a folder prompt that names TBD
  Server says why it appears;
- installed at `$TBD_HOME/helper/<HelperVersion>/TBD Server.app`, outside the bundle that updates
  replace;
- ad-hoc signed once at install and never rebuilt in place, so a grant made to it lasts as long as
  that version stays installed;
- versioned by `HelperVersion`, a constant shared with the daemon. A test hashes
  `Sources/TBDServer` and fails when the sources change while `HelperVersion` does not, so a
  changed helper always installs as a new version.

The helper has three modes:

- **`--launch`** runs in the launcher's process tree. It submits the job, waits for the daemon's
  pid, cleans up and prints the pid.
- **`--job`** is the launchd job's program. It spawns `--serve` and exits.
- **`--serve`** is the daemon's parent and the sessions' privacy identity. It lives until nothing
  else is left in its coalition.

### Launch sequence

1. The launcher runs `TBD Server --launch` with the daemon's path, the log path and its own
   environment, which includes `TBD_HANDOVER_FROM_PID` during a handover.
2. `--launch` creates `$TBD_HOME/helper/launches/<uuid>/` with mode `0700` and writes
   `job.plist` into it. The plist carries the launcher's environment, which can hold tokens, so
   it and every other file `--launch` and `--serve` write in that directory are mode `0600`:
   - `Label` `com.github.cheapsteak.tbd.daemon.<uuid>`;
   - `ProgramArguments`: the helper executable, `--job`, the launch directory, the daemon path
     and the log path;
   - `RunAtLoad` true, `KeepAlive` false, `AbandonProcessGroup` true, `ProcessType`
     `Interactive`;
   - `EnvironmentVariables`: the launcher's whole environment, minus any inherited
     `TBD_LAUNCH_FALLBACK_REASON`, plus `TBD_LAUNCH_MODE=helper` and `TBD_HELPER_VERSION`;
   - `WorkingDirectory`, `Umask` and the soft and hard `NumberOfFiles` limits: the launcher's
     own.
3. `--launch` runs `launchctl bootstrap gui/<uid> <job.plist>`. launchd starts `--job` in a new
   coalition.
   - **Every `launchctl` call `--launch` makes is killed at 2 seconds,** on the injected clock, so
     a wedged `launchctl` cannot hold `--launch` past the launchers' 15-second limit. The longest
     run is a 2-second bootstrap, the 5-second pid deadline and the further 5-second wait of step
     6, then step 7's 2 seconds or a failure's 2-second bootout: 14 seconds.
   - **A bootstrap killed at its limit may have reached launchd.** So `--launch` takes the claim
     before it fails, as it does at the pid deadline in step 6, and a `--serve` that claimed first
     gets the further wait.
4. `--job` spawns `--serve` with `POSIX_SPAWN_SETSID` and responsibility disclaimed, through
   `responsibility_spawnattrs_setdisclaim`, a private symbol it looks up with `dlsym`. Then
   `--job` exits.
   - **Why `--job` exits at once:** a job whose own process keeps running is unloaded with the
     coalition that bootstrapped it, and its process is SIGTERMed. Only a job whose process has
     already exited has been shown to survive.
   - **Why `--serve` disclaims:** without it, `--serve` inherits `--job` as its responsible
     process, and `--job` is about to exit. Disclaimed, `--serve` is its own responsible process
     for as long as it lives, and it stays in the job's coalition.
5. `--serve` first claims the launch: it creates the launch directory's `claim` file with
   `O_CREAT | O_EXCL`. If the file already exists, or the launch directory is gone, `--launch`
   has given up on this launch, and `--serve` exits without spawning anything. Having claimed it,
   `--serve` opens the log path for appending, creating it if it is missing, spawns the daemon
   with that file as stdout and stderr, and writes the daemon's pid to the `pid` file (written to
   a temporary name, then renamed). If the spawn fails, it writes `error: <reason>` there instead
   and exits.
6. `--launch` checks for the `pid` file every 20 ms until a 5-second deadline on an injected
   clock. launchd starts a job in tens of milliseconds, and missing the deadline costs only a
   fallback. At the deadline `--launch` tries to create `claim` itself, the same way:
   - **It creates it:** no daemon can start from this launch, so it fails and the launcher falls
     back.
   - **`--serve` holds it already:** the spawn is under way. `--launch` waits up to a further 5
     seconds for the `pid` or `error:` result. Past that it fails anyway.

   The claim is what keeps a late helper launch and a direct fallback from both starting a
   daemon. The pid-file gate alone cannot choose between them: during a handover both carry
   `TBD_HANDOVER_FROM_PID`, which is the way past that gate. Only a `--serve` that claims and then
   stalls past both deadlines gets past the claim, and the gate's lock ("Handover and existing
   sessions") keeps that case to one daemon.
7. On success `--launch` waits for the job to finish. It runs `launchctl print` on the job every
   20 ms until the job has no running process. That wait and the bootout that follows it share 2
   seconds on the same clock, and a `launchctl` still running at the end is killed. `--job` exits
   right after its spawn, so the first check usually passes. Then `--launch` boots out the job,
   removes the launch directory and prints the pid. The launcher waits on that pid exactly as it
   waits on `$!` today.
   - **Why it waits:** booting out a job whose process is still running SIGTERMs that process.
     Only booting out a finished job has been shown to leave `--serve` and the daemon running.
   - **A job still running at the deadline,** or one whose bootout the deadline cuts off, stays
     registered. `--launch` removes the launch directory and succeeds anyway, and `OrphanGC` boots
     out the registration once it is not running.

The daemon spawns holders, and holders spawn agents, as they do today. Each one inherits the
job's coalition and has `--serve` as its responsible process. Quitting TBD.app or a terminal
cannot reach them through coalition membership, and their privacy grants are the ones the user
gives TBD Server.

### Lifetime of `--serve`

- **It waits on the daemon** with `waitpid` and logs the exit status under subsystem
  `com.tbd.server`, so a daemon crash leaves a record without a log file to reclaim.
- **It stays while anything else is in its coalition.** Every 30 seconds, on an injected clock, it
  lists processes and reads each one's coalition with `PROC_PIDCOALITIONINFO`, which needs no
  root. When it is the only member left, it exits. It stays if the listing fails, or if a listed
  process exited after the listing began, since a child that process started may be missing from
  the listing.
  - Parentage cannot answer this question. Holders outlive their daemon across handovers and
    re-parent to launchd, but they stay in the coalition.
  - A process an agent left running, a dev server say, keeps `--serve` alive. That is correct:
    the process still relies on `--serve` for its privacy attribution.
- **It forwards no signals.** Launchers stop a daemon by the daemon's own pid. A SIGTERM to
  `--serve`, at logout for example, ends only `--serve`. The sessions keep running, at worst
  without their privacy attribution.

### The flag and the launch paths

**The flag.** A `.sql` migration runs
`ALTER TABLE config ADD COLUMN daemon_launch_helper_enabled INTEGER;` with no SQL default. NULL
means nobody chose. `ConfigRecord.toModel()` resolves it as `?? Config.daemonLaunchHelperDefault`,
which is `false`. The user sets it with `tbd config set daemon-launch-helper on|off`. A change
takes effect at the next daemon launch and never moves a running daemon.

**Reading the flag before a daemon runs.** A launch happens when no daemon runs (the app's
launches) or when one is about to be replaced (handover), so a launcher cannot ask over RPC.
`TBDDaemon --launch-mode --home <path>` reads the flag and exits. `<path>` is the real TBD home,
from which it derives the database and the helper path.

Launchers run this probe fenced, the way `scripts/test.sh` fences a test run. `TBD_HOME`,
`TBD_SOCKET_PATH`, `TBD_MOD_SOCKET_PATH`, `HOME` and `CFFIXED_USER_HOME` point into an empty
temporary directory, and `TBD_HANDOVER_FROM_PID` is removed. Each socket's override wins over
`TBD_HOME`, so each is fenced by name. A probe still running after 5 seconds is killed. The fence is
for a daemon binary from before `--launch-mode`, which ignores the arguments and starts serving.
Fenced, it claims no real pid file or socket, writes nothing in a real place, and retires no
predecessor, and the time limit ends it. Launchers and binaries normally come from one build, so
this guards only mixed states, such as a script newer than the binary beside it.

- It opens the database read-only and reads only `daemon_launch_helper_enabled`. The launching
  binary is newer than the database it reads, so a database the column has not reached yet reads
  as NULL. So does a missing database.
- It resolves NULL through `Config.daemonLaunchHelperDefault`, the same constant
  `ConfigRecord.toModel()` uses. A test holds the two readers to the same answer for NULL, 0 and 1.
- It prints `direct`, or `helper` followed by the path of the helper executable for the
  `HelperVersion` it was built with, under `<path>`.

**Launchers.** Three launchers start a daemon, and each branches on `--launch-mode`:

- `restart_daemon_by_handover` in `scripts/restart-bundle-lib.sh`, which `scripts/restart.sh`
  uses;
- the handover launch in `scripts/update.sh`, both interactive and `--auto`;
- the app, through `DaemonLauncher` in `Sources/TBDApp/Helpers/DaemonLauncher.swift`. The app
  starts a daemon from two entry points, and both call `DaemonClient.launchDaemon(at:logPath:)`,
  which holds the app's one launcher:
  - `DaemonClient.connect`'s auto-start, when a connect finds no daemon;
  - `AppState.startDaemonAndConnect`, which the reconnect poll takes when the socket file is
    missing or a connect fails with no live daemon pid, which app launch takes after its first
    connect fails, and which the "Start Daemon" button calls.

  The app's launcher is single-flight. A launch can spend up to 20 seconds in the probe and
  `--launch` before any daemon exists, and both entry points can find the daemon missing in that
  window. A caller that arrives while a launch is in flight waits for that launch's outcome
  instead of starting a second daemon, and the next call after it completes launches afresh.

In `direct` mode each launches as it does today, except that it removes `TBD_LAUNCH_MODE`,
`TBD_HELPER_VERSION` and `TBD_LAUNCH_FALLBACK_REASON` from the daemon's environment. A daemon
passes its environment on to what it starts, so without that, an update a helper-launched daemon
started would label its direct launch `helper`. In `helper` mode each runs `TBD Server --launch`
and takes the daemon's pid from its output. Handover waits, readiness checks and stop-on-failure
keep working on that pid unchanged. A failing `--launch-mode` reads as `direct`.

`DaemonClient.connect`'s auto-start keeps no daemon log, and passes `/dev/null` as the log path.
`AppState.startDaemonAndConnect` logs to `/tmp/tbdd.log`: TBD Server gets that path, and a direct
launch writes there when the file exists and to the null device when it does not. A launch that a
second caller joins keeps the log path of the caller that started it.

Tests, `scripts/test.sh`, mock-mode daemons and CI never go through a launcher and are
unaffected.

### Failure and fallback

A launcher falls back when no helper is installed at the path `--launch-mode` printed, or when
`--launch` fails. `--launch` exits non-zero, with its reason on stderr, when:

- `launchctl bootstrap` fails, as it does over SSH with no GUI session, or is killed at its
  2-second limit and `--launch` takes the claim;
- the disclaim symbol is missing;
- `--serve` reports a spawn error;
- the pid deadline passes and `--launch` takes the claim, or the further wait after `--serve`
  took it passes.

`--launch` boots out the job and removes the launch directory before it exits. Unlike step 7, it
does not wait for the job to finish, since the launcher is about to start the daemon directly. A
bootout SIGTERMs only a `--job` still running. It ends neither a `--serve` nor a daemon that
`--serve` spawned: `--serve` runs in a session of its own (`POSIX_SPAWN_SETSID`), and the job
abandons its process group (`AbandonProcessGroup`), which is also what lets a successful launch's
daemon outlive step 7's bootout.

- **`--launch` took the claim:** no daemon can start from this launch, so a `--serve` that runs
  late finds the claim taken and exits without spawning anything.
- **`--serve` took the claim and gave no result:** a daemon it spawns late keeps running, and so
  does the launcher's direct one. Only the pid-file gate keeps them to one: they reach it one at a
  time, and its lock lets exactly one past. When the late daemon is the one past, the direct one
  exits at the gate, and a launcher waiting on it alone would report a failed handover while the
  late daemon serves, then roll back around it. So after a fallback that followed a `--launch`
  run, the scripts check the pid file once the direct daemon has exited. A running daemon there
  that is neither the predecessor nor the direct one is the late daemon: the handover waits on it
  instead, with a budget of its own, and stops it if the handover still fails.

The launcher logs the reason and launches the daemon directly, removing the inherited labels as
any direct launch does and setting `TBD_LAUNCH_FALLBACK_REASON` in the daemon's environment. A failed helper launch therefore costs exactly today's exposure, and never leaves
the user without a daemon.

### Handover and existing sessions

- **The pid-file gate is a compare-and-set.** `Daemon.start` takes an exclusive `flock` on
  `tbdd.pid.lock`, beside the pid file, before it reads the pid file. It releases the lock once
  its claim is written, before it retires any predecessor. Two successors that both carry
  `TBD_HANDOVER_FROM_PID` then pass the gate one at a time. The second reads the first one's pid,
  a live daemon that is not the predecessor it was sent to replace, and exits at the gate. The
  gate that reads and then writes, with no lock, lets both take over. The lock file is one fixed
  file per `TBD_HOME`, so nothing accumulates and it needs no reconciler.
- **Every launch creates its own job, coalition and `--serve`.** A handover's successor runs under
  a new `--serve`. The previous `--serve` lingers until its last holder ends, so after a few
  updates a few idle `--serve` processes may run, each bounded by its own sessions.
- **A process keeps its coalition for life.** After the flag goes on, a session that a directly
  launched daemon spawned stays exposed until it ends or the user parks and wakes it. A wake
  spawns a new holder under the current daemon. `tbd doctor sessions` lists the sessions still
  exposed.
- **update.sh runs inside the helper's coalition** when the daemon's `UpdateLauncher` starts it,
  and its own `--launch` gives the successor a fresh coalition. Quitting TBD.app during an
  update reaches neither.

### Installing the helper

update.sh and restart.sh install the helper when `$TBD_HOME/helper/<HelperVersion>/` is missing,
and only then:

1. Build the `TBDServer` product with the rest of the build. A release download carries it with
   the other products. The install learns the version from `TBD Server --helper-version`.
2. Assemble `TBD Server.app` from the binary and `Sources/TBDServer/Info.plist`, in a temporary
   `.install-*` directory beside the version directory.
3. Sign it ad hoc and verify the signature.
4. Rename it into place, then register it with Launch Services (`lsregister -f`), so that the
   Local Network prompt and System Settings show it by name.

Keying by version, rather than replacing one copy, keeps grants when the user switches between
worktrees on different helper versions. A running `--serve` of an older version also keeps its
binary.

The app never installs the helper. When it is missing, the app's launches fall back to a direct
launch.

Before anything else, `--launch` takes a shared `flock` on `$TBD_HOME/helper/versions.lock` and
holds it until it exits. Under that lock it checks that its own version directory is still at
`$TBD_HOME/helper/<HelperVersion>/`, then touches `last-used` there. A missing directory means
`OrphanGC` reclaimed it after the launcher started the binary. `--launch` then fails, and the
launcher falls back to a direct launch. The next shell launch installs the version again.

### Durable resources and their reconcilers

- **launchd job registrations and launch directories.** `--launch` removes its own on success
  and on failure, except a registration whose job is still running at step 7's deadline, or
  whose bootout that deadline cuts off. A `--launch` killed partway leaves both behind.
  `OrphanGC`, under `gcEnabled`, boots out any job labelled `com.github.cheapsteak.tbd.daemon.`
  that is not running and whose launch directory is older than `gcGraceSeconds`, then removes
  the directory. Each half is judged on its own: a registration with no launch directory is
  booted out when it is not running, and a launch directory with no registration is removed once
  it is older than `gcGraceSeconds`.
  - Booting out a finished job must leave `--serve` and the daemon running, and a live test
    proves it before this ships. If the test shows otherwise, nothing boots out finished jobs:
    they are inert and vanish at logout, and `OrphanGC` removes only the directories.
- **Helper version directories.** `OrphanGC`, under `gcEnabled`, never removes the one named for
  `HelperVersion.current`, which nothing stamps while the flag is off, and removes any other only when no running
  process executes from it and its `last-used` stamp is 30 days old. A directory with no stamp is
  dated by its own modification time. A process listing that fails, or a TBD Server process
  whose executable path cannot be read, counts as in use. Only TBD Server executes from a
  version directory, so other processes do not count. The 30 days spare the grants of a version
  that a worktree launches now and then. An install killed partway leaves its `.install-*`
  directory, which is reclaimed under the same rule as a version directory no process uses.
  - **A launch and the removal cannot overlap.** `OrphanGC` takes `versions.lock` exclusively,
    without blocking, and skips the pass when a launch holds it. Under the lock it reads the
    stamp and the process list again, and keeps the directory if either now says it is in use.
    Otherwise it renames the directory to `$TBD_HOME/helper/.reclaim-<uuid>`, releases the lock
    and removes the renamed directory. A launch that took the lock first has already touched
    the stamp, and its `--serve` runs from the directory, so the re-check keeps it. A launch
    whose binary started before the rename finds its directory gone once it holds the lock, and
    falls back.
  - **No LaunchServices record outlives a version.** An install registers the bundle with
    `lsregister -f`. Before it removes a renamed directory, `OrphanGC` runs `lsregister -u` on
    the version's old path, bounded at 10 seconds and after the lock is released, so it never
    holds up a launch. A failure is logged and the removal goes ahead: a stale record is
    harmless, and a version that could not be removed would be a leak of its own.
  - A `.reclaim-*` directory left by a killed pass is removed on the next one. `versions.lock` is
    one file that is never removed, so no lock can be taken on a file that has been unlinked.
- **`--serve` processes.** No reconciler covers them, because an orphan cannot arise: a `--serve`
  lives only while some other process in its coalition lives, and that process depends on it.
  `OrphanGC`'s process sweep keeps `TBDServer` by name beside `TBDDaemon` and `TBDApp`, so a
  `--serve` at `ppid=1` whose cwd is an archived worktree is never signalled.

### Diagnostics

- **`daemon.status`** gains optional `launchMode`, `launchFallbackReason` and `helperVersion`.
  The daemon fills them from `TBD_LAUNCH_MODE`, `TBD_LAUNCH_FALLBACK_REASON` and
  `TBD_HELPER_VERSION`.
- **`tbd doctor sessions`** is a new check. The existing `tbd doctor` keeps checking the CLI
  install. It reports:
  - how the daemon was launched, and why it fell back if it did;
  - the daemon's coalition, the coalition of each live holder TBD has a row for, and any GUI
    app that shares a holder's coalition. A GUI app is a process other than TBD Server that
    LaunchServices lists as a running application, read once per run from `lsappinfo list`:
    that is the process loginwindow polices, whose quit can take its coalition with it. The list
    is read after every coalition has been listed, so an app that checks in while the listings
    run is never missing from it. An executable that merely sits in an `.app` bundle's
    `Contents/MacOS`, such as a framework's `Python.app` run as a command, never checks in with
    LaunchServices and is not one. A live
    member whose executable the kernel will not name, such as another user's process, still
    counts: as an app when LaunchServices lists it, and otherwise as a process that might be the
    `--serve`, so a holder beside one and no `--serve` doctor can see is unknown, not exposed.
    `NSRunningApplication` would answer the same question, but it needs AppKit, which the CLI
    does not link and every `tbd` command, hooks included, would then load. A holder is protected
    when a `--serve` of any helper version is in its coalition and no GUI app is. After a
    handover, older holders stay under the previous `--serve`, and they are protected too. Any
    other holder is exposed. Doctor says how to move each exposed holder under the current
    daemon, which depends on its tab: park and wake an idle Claude tab, wait for a busy one to go
    idle first, exit Codex in a Codex tab and wake it, and close any other tab and open a new one,
    since nothing can resume it. A Claude tab whose session id is blank is closed and reopened
    too: a park accepts it, but the wake refuses it. Every move ends in the current daemon's
    coalition, so when a GUI app runs there, doctor says that no move protects the holder. When
    the listing of that coalition found no app, but one started there before the application
    list was read, the listing is no sure answer, so doctor says that a move may not protect the
    holder and advises none;
  - doctor's own responsible process, read through the private
    `responsibility_get_pid_responsible_for_pid` when it resolves, or "unknown";
  - whether it can list `~/Documents`, `~/Desktop` and `~/Downloads`;
  - whether a TCP connect to the default gateway on port 80 is allowed, with a 2-second
    timeout: refused or connected means allowed, `EHOSTUNREACH` means denied, a timeout means
    unknown. A route lookup that fails is reported as unknown, with its reason, and only a lookup
    that finds no default route says there is no default gateway. `/sbin/route` has 5 seconds
    to finish; one still running then is killed, and its lookup fails, so a routing socket that
    never answers cannot keep doctor from printing its report. A default route through a VPN
    interface (`utun`, `ipsec`, `ppp`) is reported as unknown with no connect: Local Network
    access does not cover VPN interfaces, so a connect there would only show that TCP reached
    the VPN.

  Doctor knows it runs inside a TBD session when a `--serve` shares its coalition. There it has
  `--serve` as its responsible process and shares the sessions' privacy identity, so its privacy
  answers are the sessions' real ones. Run anywhere else, it says that its answers
  describe its own context, not the sessions'. The first run inside a TBD tab may raise the macOS
  prompts that name TBD Server, which is how the user grants them.

## Placement

- **Leaving the coalition is mechanism.** No project wants its sessions killed when a terminal
  quits, and no shell construct leaves a coalition. The helper compiles because user-land cannot
  spawn with responsibility disclaimed, read coalition membership, or stay alive as a privacy
  identity.
- **The flag's resolution compiles once,** in `Config`. `--launch-mode` exposes it as a fact to
  launchers, so no script parses the database.
- **The launch decision and its fallback live in the launchers,** and two of the three launchers
  are scripts. Falling back to a direct launch is a "what instead". No consumer has asked to fail
  closed, so this spec sets the fallback and a script can change it.
- **The numbers are cost bounds, not policy.** The 30-second coalition poll costs one process
  listing. The 5-second pid deadline is far past launchd's tens of milliseconds. The 30-day
  version retention only decides when a disk directory goes.
- **Diagnosis stays in the CLI.** `tbd doctor sessions` adds facts (launch mode, coalitions,
  responsible process, probe results) and no policy.

## Residual risks

- **A `--serve` that stalls past both deadlines** can start a daemon after the launcher has
  fallen back. The gate's lock keeps that to one daemon. If the late one wins, the launcher's own
  daemon exits at the gate and the launcher reports a failed start while the late daemon serves.
  An update treats that as a failed handover.
- **GUI apps that agents launch still join the daemon's coalition.** Force-quitting one, or
  loginwindow terminating one, can take the coalition with it (herdr#5784, diri#693). Giving each
  holder a launchd job of its own would contain that at about 60 ms per spawn. That is follow-up
  work.
- **The design leans on private SPI.** `responsibility_spawnattrs_setdisclaim` is looked up at
  runtime, and its absence falls back to a direct launch.
- **The privacy evidence is partly reported, not documented.** Local Network under this pattern
  was measured by one user. Full Disk Access was not measured. The soak checks both.
- **Each helper version needs its grants again.** The helper's sources rarely change, and the
  release notes say so when they do.

## Rejected alternatives

- **A plain one-shot job that forks the daemon and exits** (herdr#5236). It leaves the coalition,
  but agents become their own privacy identity, an ad-hoc binary rebuilt on every update, and
  lose protected folders and the LAN (herdr#808).
- **Staying in TBD.app's coalition** and always launching from the app. Agents keep TBD.app's
  grants, but Force Quit, a revoked background permission and agent-launched GUI apps still kill
  sessions.
- **An `SMAppService` agent registered by TBD.app.** It needs a TBD.app signature that survives
  updates, and TBD.app is re-signed ad hoc on each one. The registration shows in Login Items as a
  persistent item. Local Network attribution on that path is unproven, and ad-hoc registrations
  reportedly pin to the build that registered them.
- **`AssociatedBundleIdentifiers` in the job plist.** It requires the job and the app to share a
  Team ID, which ad-hoc code lacks, and a DTS test found Local Network ignores it (forum 774160).
- **Disclaiming responsibility per agent,** the iTerm2 and Chromium pattern. Each agent binary
  becomes its own identity, and Claude Code's versioned install path re-prompts on every update.
- **`setsid`, a double fork, `launchctl submit`, or a job whose process keeps running.** None
  leaves the coalition, or the job is unloaded with it.
- **`open` of a background-only app bundle.** The process gets its own coalition, but it becomes an
  application loginwindow polices in its own right, and one never shown and not allowed is
  terminated with its subordinates (agterm#985).
- **One long-lived `--serve` that spawns each successor daemon on request.** It adds a protocol
  and helper-daemon version skew, and buys nothing over a `--serve` per launch.
- **Leaving the fallback race to the daemon's pid-file gate alone.** During a handover both a late
  helper daemon and the direct fallback carry `TBD_HANDOVER_FROM_PID`, the way past that gate.
  Its lock leaves one daemon, but which one is a race, and the loser may be the daemon the
  launcher waits on. The claim settles it, except for a `--serve` that stalls past both
  deadlines. Having `--serve` kill a daemon it spawned after the deadline was rejected
  too: a daemon that starts and is killed can disturb a handover in progress.
- **A marker file beside the binaries saying they understand `--launch-mode`.** It is one more
  artifact to keep in step with the binary, where the fenced probe makes an old binary harmless
  whatever it does.
- **Forwarding SIGTERM from `--serve` to the daemon.** It gives anything that signals `--serve` a
  path to stop the daemon. Launchers already stop the daemon by its pid.
- **A self-signed certificate, or an Apple Development identity, for the helper.** Either could
  keep grants across helper rebuilds. The maintainer chose ad-hoc signing with a build-once
  install: it needs no keychain setup, and helper changes are rare enough that re-granting is
  cheap.

## Testing

Every branch the flag gates is tested in both states, as `CLAUDE.md` requires.

**Unit tests**

- **Flag states:** a pre-migration row reads NULL. An explicit `false` survives a change to the
  default constant, and NULL follows it. `--launch-mode` prints `direct` for no database, a
  database without the column, NULL and `0`, and `helper` for `1`.
- **Job plist builder:** every key in step 2 of the launch sequence, with a unique label, an
  inherited fallback reason dropped, and modes `0700` and `0600`.
- **`--launch` failures,** with an injected `launchctl` runner and clock: bootstrap refused,
  bootstrap killed at its limit, disclaim symbol missing, spawn error, deadline passed with the
  claim taken by `--launch`, and deadline passed with the claim taken by `--serve` but no result.
  Each boots out the job without waiting for it to finish, removes the directory and exits
  non-zero with its reason. A killed bootstrap takes the claim first, and one that finds it taken
  by `--serve` succeeds when the pid comes.
- **`--launch` success,** with the same injected runner and clock: a job that still reports a
  running process when the pid appears is booted out only after it reports none. A job that
  still reports one at the 2-second deadline is left registered, and `--launch` removes the
  directory and succeeds. So does a launch whose `print` or `bootout` never answers: the
  deadline cancels the call.
- **The bounded `launchctl` run,** against a real child that never exits: it is killed at its
  limit on an injected clock, or when its caller is cancelled, and the run returns only after it
  has exited.
- **The claim:** `--serve` that finds `claim` already created spawns nothing. `--launch` that
  finds it taken by `--serve` waits for the result instead of failing at the first deadline.
- **The gate's lock:** two successors given the same `TBD_HANDOVER_FROM_PID` reach the gate
  together, against an injected live predecessor. Exactly one takes over, and the other exits at
  the gate.
- **`--serve` lifetime,** with an injected coalition lister and clock: it stays while another
  member remains, exits when alone, and stays when the listing fails.
- **`OrphanGC`,** with an injected `launchctl` runner, so no test registers or boots out a real
  job:
  - job registrations and launch directories: a young one kept, a running one kept, a stale one
    removed;
  - version directories: one in use kept, one with a recent stamp kept, one with unreadable
    process information kept, an old unused one removed;
  - LaunchServices, with an injected unregister seam: a removed version is unregistered while
    its renamed directory still exists, a failed unregister still removes it, and a kept
    version, an `.install-*` temporary and a dry run unregister nothing;
  - the lock: a pass skips while a launch holds `versions.lock`; a stamp touched between the
    first check and the lock keeps the directory; a leftover `.reclaim-*` directory is removed;
    and a `--launch` whose version directory is gone once it holds the lock fails with that
    reason;
  - both legs off when `gcEnabled` is off.
- **Helper-version guard:** changing `Sources/TBDServer` without bumping `HelperVersion` fails.
- **Graduation tripwire:** a test pins `Config.daemonLaunchHelperDefault == false`. Its failure
  message names the onboarding precondition under "Graduation" below.

**Script harnesses** (`scripts/restart-bundle-lib.test.sh`, `scripts/update.test.sh`)

- `direct` launches with the unchanged line, less any inherited `TBD_LAUNCH_*` labels.
- `helper` invokes the helper with the environment and the log path, and waits on the pid it
  prints.
- A missing helper, or a failed helper launch, falls back to a direct launch, logs the reason and
  sets `TBD_LAUNCH_FALLBACK_REASON`.
- A failing `--launch-mode` launches directly.
- The probe runs fenced: a stand-in daemon that ignores `--launch-mode` and starts serving sees
  only the temporary home, no `TBD_HANDOVER_FROM_PID`, and is killed at the time limit.
- An install runs only when the version directory is missing.

**App**

- `DaemonClient` takes the direct branch, the helper branch and the fallback, through an injected
  launcher, and two callers that overlap share one launch.

**Live tests,** opt-in with `TBD_LIVE_LAUNCHD=1`, using the label prefix
`com.github.cheapsteak.tbd.test.` so the live install's `OrphanGC` never touches them. Results
are recorded in the implementing PR.

- A process spawned directly stays in its caller's coalition. A helper-launched stand-in runs in
  another coalition and launchd does not restart it when it exits.
- Booting out the finished job leaves `--serve` and the stand-in running.
- `--serve` exits after the last other member of its coalition exits.
- `--serve` is its own responsible process, and the stand-in's is `--serve`. The test is skipped
  when the private reader is missing.

## Rollout

**Soak.** Enable with `tbd config set daemon-launch-helper on`, then `scripts/restart.sh` or a
`tbd update` that installs a build. Run these checks on macOS 27 and record each result in this
spec. A session started before the restart stays in the old coalition, and a quit check can kill
it. So before each quit,
`tbd doctor sessions` must report every live session protected, not only the ones under test.
Move each session it reports exposed, as its line says, or end it.

- Cmd-Q of TBD.app with live sessions: they survive.
- Quitting the terminal app that ran the restart: they survive.
- Force Quit of TBD.app: they survive.
- A `tbd update --auto` handover: they survive, and the previous `--serve` exits once its sessions
  end.
- `tbd doctor sessions` in a TBD tab: the prompts name TBD Server. After granting, it lists
  `~/Documents` and reaches the LAN, and both still work after an update that leaves
  `HelperVersion` unchanged.
- Full Disk Access: before TBD Server has the grant, a command in a TBD tab is refused a folder
  that only Full Disk Access opens. After the grant it reads that folder, and still can after an
  update that leaves `HelperVersion` unchanged.
- A voice-input (microphone) request from an agent in a TBD tab prompts under TBD Server's name,
  and after Allow the input works.
- Across a week of launches, no "Background Items Added" notification appears for a launch, and
  neither Login Items in System Settings nor the entries `sfltool dumpbtm` lists grow.
- A launch over SSH falls back to a direct launch and says why.
- Nothing TBD started remains after logout.

**Graduation.** The flag graduates when every one of these holds:

- every soak check passes;
- normal use records no fallback, and no TBD holder appears in loginwindow's
  `quitOrKillSubordinateProcesses` lines;
- **the onboarding UI ships.** It tells the user which grants TBD Server needs and opens the
  matching System Settings panes, and it gets a spec of its own.

Graduating means editing the tripwire test and changing `Config.daemonLaunchHelperDefault` to
`true`. The column has no SQL default, so no reset migration runs, and a user who turned the flag
off stays off. Deleting the flag later leaves the direct launch in place as the fallback.

## References

- Apple: WWDC25 session 246; "Managing ongoing background processes in your Mac"; TN3127
  (code-signing requirements); TN3179 (Local Network privacy); Developer Forums threads 731504,
  756510, 774160, 778457, 799162 and 805245.
- herdr: issues #808, #3239, #4228, #4920, #5205, #5784; PRs #5236 and #5406; herdr-core PR #98.
- diri: PRs #648, #693, #716, #742. Also agterm#985, Kaku#591, t3code#26604, wmux#2003,
  claude-code#59065.
- `docs/research/2026-10-30-herdr/runtime.md` §2 predicted the coalition risk this spec
  addresses.
- `docs/updating.md`, "The app's exit and the bundle at its path".
- `docs/specs/2026-08-15-named-reconciler-doctrine-design.md`.
