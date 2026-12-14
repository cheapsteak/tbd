# Agents in TBD terminals can read ~/Downloads

A TBD install tells the person to allow Downloads access when macOS asks, explains the
folder prompts in the prompts themselves, and gives `tbd doctor` a check that finds a denied
Downloads grant and prints the fix.

## Why

- **Every program in a TBD terminal uses TBD's folder grants.** macOS grants access to
  protected folders (`~/Downloads`, `~/Desktop`, `~/Documents`) to a process's responsible
  process. For a TBD session that is the app that started the TBD daemon, normally TBD.app,
  or TBD Server when the daemon was launched through it
  ([`docs/specs/2026-11-22-daemon-launch-helper-design.md`](2026-11-22-daemon-launch-helper-design.md),
  "Privacy identity"). One "Don't Allow" therefore blocks the folder for every agent and every
  shell in every TBD terminal.
- **A denied Downloads grant looks like a broken file system.** Field case: an agent needed an
  OAuth client file the person had just downloaded with Chrome. `ls ~/Downloads` failed with
  `Operation not permitted` and globs there matched nothing, while `test -f` on the exact path
  succeeded and reading or moving the file failed. The person got the same error running `mv`
  in their own TBD terminal. tccd's log named the cause:

  ```
  Handling access request to kTCCServiceSystemPolicyDownloadsFolder, from Sub:{com.github.cheapsteak.tbd}
  Resp:{TCCDProcess: identifier=com.github.cheapsteak.tbd, ... responsible_path=/Applications/TBD.app/Contents/MacOS/TBDApp,
  binary_path=.../bin/coreutils}, ReqResult(Auth Right: Denied (User Consent), promptType: 1, DB Action:None)
  ```

  Turning on **System Settings > Privacy & Security > Files and Folders > TBD > Downloads
  Folder** fixed it at once, with no restart.
- **TBD's own docs gave the advice that caused it.** [`docs/tcc-signing.md`](../tcc-signing.md)
  told the reader to click **Don't Allow** on folder prompts, on the grounds that Claude only
  probes those folders. Agents do more than probe Downloads: they routinely need a file the
  person just downloaded.
- **The prompt gives no reason and arrives at a random moment.** Claude Code looks in the home
  folders when a session starts, so the prompt appears while the person is doing something
  unrelated. `Resources/TBDApp.Info.plist` has no purpose string for these folders, so the
  prompt does not say why TBD asks.
- **Nothing tells a person where to look.** The note the first signed install prints names
  only Screen Recording, and `README.md` says nothing about privacy grants. The signing
  identity makes a decision permanent across rebuilds, so a "Don't Allow" given once stays.

## Design

### The recommendation

- **Downloads: click Allow.** Agents often need a file the person just downloaded: a config,
  a log, a credential file. Every doc and message below says this.
- **Desktop and Documents: the person's choice.** Allow lets every program in a TBD terminal
  read and change what is kept there. Don't Allow keeps agents out, and they get
  `Operation not permitted`. TBD states the trade-off and recommends neither.
- **Changing a decision later.** System Settings > Privacy & Security > Files and Folders >
  TBD. The deep link `x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders`
  opens that pane. A change applies at once. `tccutil reset SystemPolicyDownloadsFolder
  com.github.cheapsteak.tbd` clears TBD's decision, so macOS asks again on next use; another
  app's entry takes that app's bundle ID.
- **Which app's entry counts.** The decision belongs to the app that started the TBD daemon.
  That is TBD when the TBD app started it, which it does whenever no daemon is running, or
  when `scripts/restart.sh` or `tbd update` ran in a terminal already charged to TBD. Those
  two start the new daemon from the shell they run in, so run in another terminal app, such
  as iTerm2, they charge every session they start to that app, and that app's entry in Files
  and Folders is the one that counts. A TBD terminal opened under such a daemon is charged to
  that app as well. A session keeps the app it started under, since its pty holder outlives
  a daemon handover, so tabs opened before and after a restart can differ. A terminal app
  that disclaims responsibility for its programs (iTerm2's experimental "Disclaim ownership
  of children" setting) leaves the daemon charged as itself, an unsigned binary whose grants
  do not survive a rebuild. With `daemon_launch_helper_enabled` on, TBD Server launches the
  daemon, whatever ran the launch, and holds the decision for every session that daemon
  starts. Each message that gives the fix says which app's entry counts. The doc says how to
  make it TBD's: with the flag off, stop the daemon so that the TBD app starts a new one, or
  run `scripts/restart.sh` or `tbd update` in a tab already charged to TBD.

### Purpose strings

`Resources/TBDApp.Info.plist` gets three keys, so the folder prompt says why it appears. They
follow the wording of the existing `NSMicrophoneUsageDescription`:

- `NSDownloadsFolderUsageDescription`: "Programs running in TBD terminals, such as coding
  agents, use files you download."
- `NSDesktopFolderUsageDescription`: "Programs running in TBD terminals, such as coding agents,
  use files on your Desktop."
- `NSDocumentsFolderUsageDescription`: "Programs running in TBD terminals, such as coding
  agents, use files in your Documents folder."

The strings explain the request and stay neutral; the docs carry the recommendation. macOS
prompts for these folders with or without the keys, so adding them changes only the prompt's
text. Decisions already recorded are kept.

### Docs and the first-install note

- **`docs/tcc-signing.md`** gets a "Folder access" section that states the recommendation
  above, the symptom of a denied grant (`Operation not permitted` on reads and listings, while
  `test -f` on an exact path succeeds), how to change a decision, which app's entry counts, and
  `tbd doctor`. The "Don't Allow" advice at the end of "Granting permissions again, once" is
  removed; that section points to the new one.
- **`provision_signing_identity`** in `scripts/restart-bundle-lib.sh` prints its note when it
  creates the signing identity, which is the first install on a machine. The note gains lines
  saying that programs in TBD terminals use the folder permissions of the app that started the
  daemon, normally the terminal app the install ran in, and macOS asks under that app's name;
  to click Allow for Downloads; that Desktop and Documents are the person's choice; and the
  deep link and `docs/tcc-signing.md` for changing a decision later.
- **Existing installs** do not see that note, since their identity already exists. An install
  that followed the old "Don't Allow" advice learns of the change from `README.md`,
  `docs/tcc-signing.md` or `tbd doctor`.
- **`README.md`** gets a short "Privacy permissions" section after "Build & Run" with the same
  recommendation, the System Settings path, `tbd doctor`, and a link to `docs/tcc-signing.md`.

### `tbd doctor` checks Downloads

No public API reads a folder grant. The only test is to try the folder: list it, and see
whether macOS refuses. A try made while the person has not decided yet shows the prompt and
waits for the answer.

- **Where it runs.** The `tbd` process itself lists `~/Downloads` (opens the directory and
  reads an entry). Its access is charged to the same responsible process as every other program
  in the terminal it runs in, so the result is true for agents only inside a TBD terminal.
- **When it runs.** Only when `TBD_WORKTREE_ID` is set, which every TBD terminal sets.
  Elsewhere the check is skipped and says to run `tbd doctor` in a TBD terminal; it never
  touches `~/Downloads`, because that would test, and possibly prompt for, another app's grant.
- **Before the daemon.** The check runs first and does not need the daemon, so an unreachable
  daemon does not hide it. It runs under `--dry-run` too: it only reads. Before trying, doctor
  prints that macOS may ask now, so a prompt that appears has a visible cause.
- **Results**, printed in doctor's existing `Label: value` layout as `Downloads access:`:
  - **OK** – the listing succeeded.
  - **DENIED** – the listing failed with `EPERM`, the error macOS privacy controls return.
    Doctor's first line names what failed; the next lines give the fix: turn on Downloads
    Folder in Files and Folders under the app that holds the grant, with the deep link as an
    `open` command to paste. That app is TBD Server when the terminal's environment carries
    `TBD_LAUNCH_MODE=helper`, which a daemon launched through TBD Server passes to every
    session it starts. Otherwise it is the app that started the TBD daemon: TBD, or the
    terminal app that ran `scripts/restart.sh` or `tbd update`.
    A sandbox refuses with `EPERM` too, so an agent running doctor in a sandboxed shell can
    see DENIED from its sandbox; the output says so and says to run doctor in a TBD
    terminal's own shell to be sure.
  - **NO FOLDER** – `ENOENT`: there is no `~/Downloads` to check.
  - **UNKNOWN** – any other error, printed as its message. `EACCES` lands here: it comes from
    ordinary file permissions, not from macOS privacy controls.
  - **SKIPPED** – not in a TBD terminal.
- **Exit status.** The CLI-link checks keep their exit codes, 2 to 5. If they pass and
  Downloads is DENIED, doctor exits 6. Every other Downloads result leaves the exit status
  as it was.
- **It does not open System Settings.** Agents run `tbd doctor` too, and a window opening
  under the person's cursor because an agent ran a diagnostic is worse than a printed link.
- **The command's help text** names both checks.

The check lives in a small type in `TBDCLI` that takes the environment, the folder path and
the listing function as parameters, so tests drive every branch without touching a real
folder.

## Placement

The recommendation is a theory (which folders to open to agents), and it lives in user-land
surfaces: docs, the install note and README. The doctor check reports a fact (macOS refuses the
listing) and prints the actuation (the System Settings link); it compiles because `tbd doctor`
is where the CLI's diagnostics already live, and it changes no state.

## Flag, migration, reconciler

- **No flag.** Every part is additive: the doctor check runs only when a person or agent runs
  `tbd doctor`, reads one directory and changes no state, and the purpose strings change only a
  prompt's text.
- **No migration**, no config column.
- **No durable resource** is created, so no reconciler question arises.

## Testing

- **`Tests/TBDCLITests`**: the check's type, with an injected environment and listing function.
  - `TBD_WORKTREE_ID` unset gives SKIPPED, and the listing function is never called.
  - `TBD_WORKTREE_ID` set calls the listing function once, on the path given.
  - Success gives OK; `EPERM` gives DENIED; `ENOENT` gives NO FOLDER; `EACCES` gives UNKNOWN.
  - The DENIED output contains the deep link and names the sandbox case.
  - Exit status: DENIED asks for exit 6; every other result asks for no failure exit.
- **`scripts/restart-bundle-lib.test.sh`**: the existing assertion that
  `NSMicrophoneUsageDescription` reaches the assembled bundle's `Info.plist` covers the three
  folder keys too.
- **By hand, on a machine where Downloads is allowed**: `tbd doctor --dry-run` in a TBD terminal
  prints `Downloads access: OK`. The DENIED path is checked by turning the Downloads Folder
  switch off, running doctor, and turning it back on.

## Rejected alternatives

- **The daemon tries the folder over RPC.** The result would be true from any terminal, but
  it needs a new RPC method in the daemon and shared code. The CLI run in a TBD terminal is
  charged the same way as the agents, which is the case that matters.
- **Read the TCC database.** `~/Library/Application Support/com.apple.TCC/TCC.db` needs Full
  Disk Access to read, and its format is private.
- **Name the charged app with `responsibility_get_pid_responsible_for_pid`.** That is private
  API. The messages name both cases instead: TBD, or the app that started the daemon.
- **Detect a sandbox and report UNKNOWN instead of DENIED.** `sandbox_check` is private API,
  and the markers agent CLIs leave in a sandboxed shell's environment differ from one CLI to
  the next. The DENIED output names the sandbox case instead.
- **The app tries `~/Downloads` at launch to raise the prompt early.** It acts with no gesture,
  moves the surprise to a different moment rather than explaining it, and tests TBD.app's own
  grant even when the sessions are charged to another app.
- **Doctor also checks Desktop and Documents.** Each try can raise a prompt for a folder the
  person may want kept closed, and those two are the person's choice.
- **Doctor opens System Settings on DENIED.** Agents run doctor; a printed link leaves the
  person in control of their screen.
