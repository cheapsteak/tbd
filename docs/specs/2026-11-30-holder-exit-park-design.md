# Park a holder session when its job ends

## Summary

When the job of a holder-backed Claude or Codex tab ends while the daemon is
running, the daemon parks the tab's row within about a second. The parked tab
shows its last screen and stays parked until a person wakes it: the Wake
button, or for a Claude tab a send from the composer or the phone. A send
restarts the session with the message as its first prompt.

The daemon already parks these rows when it starts and when someone runs
`tbd cleanup` (`WorktreeLifecycle+Reconcile`, `sweepTerminals`). This design
does the same thing earlier: when the job ends.

## The problem

A holder row has two states that a reader of the row can see: live and parked.
A job that ends while the daemon is running leaves its row in neither state
honestly:

- `HolderRegistry.reclaimIfSessionEnded` confirms that the job exited, records
  the exit status and releases the daemon's reader.
- Nothing writes the row. It keeps `hibernatedAt` null, the dead holder and
  child pids, and whatever activity it last reported, which can be `working`.

Every consumer of the row then treats a dead session as a live one:

- `ComposerState.resolve` answers `.running`. The phone's `message.send`, the
  transcript composer and `tbd terminal send` all route to
  `HolderInjectionCourier`, which finds no reader and fails with "the daemon
  holds no descriptor for session X's pty — nothing was typed". If the row were
  parked, the same send would take the wake path and restart the session with
  the message.
- The phone's sessions list and the sidebar show the session as running, or
  working.
- `HibernationCoordinator.classifyUnparkedHolderWake` answers a wake with
  `.sessionGone` and does not repair the row.
- An attach answers `ended`, and the tab shows "This session's terminal process
  has ended… Close the tab, then reopen it from Session History → Closed
  Terminals".

The row stays this way until the next daemon start or `tbd cleanup`, whose
reconcile pass parks it. So the same fact, a job that has ended, gives two
different row states, depending on whether the daemon was running at that
moment.

Field evidence: during one `tbd update`, macOS killed 31 sessions. The new
daemon started at 13:55:53, adopted 17 of those holders while they were still
alive, and saw them die at 13:55:54–55. Its startup reconcile had already run,
so all 17 rows stayed live-looking for a day. Sends to them from the phone
failed with the error above. `tbd cleanup` parked all 17.

## What a person sees

- **Which tabs.** A Claude or Codex tab whose row has a session to resume
  (`Terminal.recoveryResumePlan` is non-nil). That is the same set the startup
  reconcile parks. Shell tabs, dev-server tabs and tabs with no session ID keep
  their current behavior.
- **When.** About a second after the job ends, whether or not the tab is open in
  the app.
- **What the tab shows.** The session's last screen, frozen under the usual
  parked notice, as for any other parked tab.
- **How it comes back.** Only by a gesture: the Wake button or
  `tbd terminal wake`, and for a Claude tab also a composer send or a phone
  send, which carries the message as the first prompt. A Codex tab takes no
  send from the composer or the phone, and its wake takes no prompt. Opening
  the worktree or the tab does not wake it. TBD cannot tell a deliberate `/exit` from a kill: Claude exits
  cleanly on the soft kill macOS sends, so the transcript of a killed session
  looks like the transcript of a deliberate exit. A deliberate exit must stay
  exited, so no exit wakes by itself.

## Design

### Park at the end edge

`HolderRegistry.reclaimIfSessionEnded` is the one place where the daemon
establishes, from a holder's answer or from its provable absence, that a
session's job has exited. It calls `sessionEndedObserver` with the status and
the reader, then releases the reader. Today the dev-server recorder is the only
observer.

`Daemon.swift` installs a second step behind the same observer: a park step,
which it hands to the registry as a closure. The registry sits in the `Holder`
layer and the park belongs to `Lifecycle`. The closure keeps `Holder` from
naming `Lifecycle`, as `scripts/daemon-layers.txt` requires. The observer is
installed before startup adoption, as the recorder is, so a session that ends
just after the daemon adopts it is parked too.

The park step runs before the release, because it reads the reader's screen for
the snapshot. It does nothing when any of these is true:

- A wake, a hibernate or an in-place profile swap is in flight for the row
  (`HibernationCoordinator.transitionInFlight`).
- The registry holds a let-go mark for the session (`HolderRegistry.letGo`),
  with either reason. `.teardown` means a tab close, an archive, a transport
  move or an undone create is removing the row. `.park` means a park ended
  the job on purpose and owns the row.
- The row is gone, already parked, or not on the holder transport.
- The row has no session to resume.
- The row names a `child_pid` that is not the pid of the job whose reader just
  ended. A respawn that raced the exit has written a new pid. The child pid is
  the check because the registry always knows it (`HolderAdoptedProcess`),
  while the kernel may decline to name the holder. A row whose pids were lost
  names no child, and is parked.

The last three conditions are checked again inside the write as a
compare-and-set, so the check and the write cannot be split by another writer.

The write sets what the reconcile park sets, in one transaction:

- `hibernatedAt` to now, and a new session incarnation;
- `activityState` to `idle`, with its source and timestamps;
- `holder_pid`, `child_pid` and `holder_child_started_at` to null, because the
  holder and its job are gone and the kernel may reuse their pids.

It differs from the reconcile park in two values:

- **`hibernateReason` is `.exited`, not `.recovery`.** The app's focus-wake and
  tab-activation wake skip `.exited` (`terminalIDToWakeOnFocus`,
  `terminalIDsToWakeOnTabActivation`), which gives the gesture-only wake above.
  The tmux exit stamp (`TerminalStore.stampSessionExited`) uses the same reason
  for the same fact: the process left, the tab stays, the session ID is known.
- **`suspendedSnapshot` is the last screen.** The step reads it through
  `HibernationCoordinator.holderParkSnapshot`, the capture every holder park
  uses, while the reader is still in its slot. A screen that cannot be read
  costs the snapshot, never the park.

After the write, the park step:

- records an actuation on a new rail, `holder-exit`, with kind `hibernate`, as
  the reconcile rail records its own park;
- broadcasts the hibernation delta through
  `HibernationCoordinator.broadcastHibernation`, carrying the snapshot and the
  reason, so the app flips the tab to its parked view without a refetch;
- clears the terminal's pending questions and broadcasts the change, as the
  reconcile park does.

### The tab that is open in the app

While a tab is open in the app, the app reads the session's pty and the daemon's
reader is suspended. A suspended reader never reaches the end of the output, so
the end edge above does not fire. Without more, an open tab freezes on its last
screen, and sends to it fail, until the app hands the session back.

So the app hands the session back when its own output ends:

- `HolderStreamReader` (`TBDApp/Terminal/HolderAttachClient.swift`) reports
  when its read loop ended by itself — end of file, `EIO` or `POLLHUP` — and
  not because `stop()` asked it to.
- On that report, `TerminalPanelView`'s coordinator runs its existing
  `detachHolderSession`, which waits for the reader to close, captures the
  screen as the handback preamble and sends `pane.detach`.
- The daemon resumes its own reader. The reader drains what is left, reaches the
  end of the output, and the end edge parks the row. The hibernation delta then
  flips the tab to its parked view, whose snapshot is the screen the panel
  handed back.

A job can close its terminal and keep running. Its holder then answers "alive",
the registry keeps its reader, nothing is parked, and the tab keeps its last
screen, as it does today. A tab that is not resumable, such as a shell tab,
also keeps its last screen.

### Clearer error text

When the courier finds no reader for a session and the registry's
`lastKnownStatus` says the job exited, the error says that the session has
ended and what to do, not "the daemon holds no descriptor". After this change a
send reaches that branch only for a tab this design does not park, such as a
shell tab, or in the second between a job's exit and its park.

## Testing

Daemon:

- The happy path parks a Claude row with reason `.exited`, the snapshot, null
  pids, idle activity and a new incarnation, and broadcasts one hibernation
  delta.
- A Codex row with a session ID parks the same way.
- Each skip condition leaves the row unchanged: a transition in flight, each
  let-go reason, an already parked row, a deleted row, a tmux row, a row with
  no session, and a `child_pid` that does not match.
- A row whose holder is respawned between the exit and the write is not parked.
- After the park, a phone `message.send` to the row takes the wake path, not the
  courier.
- The courier's error names an ended session when the registry remembers the
  exit.

App:

- A reader whose loop ends by itself calls the handback.
- A reader stopped by `stop()` does not.

## Rollout

The change ships on, with no flag. The repository rule asks for a default-off
flag for behavior that changes saved state without a user gesture. This change
is exempt by an explicit decision: the startup reconcile and `tbd cleanup`
already park these same rows on the same evidence, so the change moves an
existing outcome earlier and adds no new kind of outcome. The pull request
states this.

No migration and no new column. The change creates no new kind of durable
resource; it writes a state on an existing row, so no reconciler is added.

## Rejected alternatives

- **Park lazily, when something touches the row.** A send, an attach or a wake
  would park first when the registry remembers the exit. The sidebar and the
  phone's list would still show the session as running, even working, until
  then.
- **Run the reconcile's holder pass on a timer.** It could be up to an interval
  late, and it asks every holder each round. The holder transport design
  rejects a timer for the same moment: the end of the output is an edge, not a
  state a sweep can sample.
- **Park with `.recovery`, as the startup reconcile does.** Opening the tab would
  restart a session the person ended on purpose.
- **Delete rows that have nothing to resume, as the startup reconcile does.** A
  shell tab would vanish when its shell exits, which removes something a person
  is looking at.
- **Fix only the daemon side.** An open tab is the common place for a person to
  end a session, and it would keep freezing until the app handed it back.
