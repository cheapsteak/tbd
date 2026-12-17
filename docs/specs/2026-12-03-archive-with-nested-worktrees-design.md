# Archiving a worktree that has nested worktrees

**Date:** 2026-12-03
**Status:** Approved design, pending implementation
**Builds on:** [`2026-11-02-parallel-selection-archive-design.md`](2026-11-02-parallel-selection-archive-design.md) (the bulk run), [`2026-08-16-remote-lane-archive-design.md`](2026-08-16-remote-lane-archive-design.md) (remote lane guards)

## Problem

A worktree with an active or creating nested worktree cannot be archived. The
row menu shows a disabled "Archive (has children)" with the help text "Archive
nested worktrees first". The archive shortcut (Cmd+Shift+A) sends the call
anyway, and the daemon refuses it with `WorktreeArchiveError.hasActiveChildren`
(`WorktreeStore.assertArchivable`).

The way out is to find each nested worktree, archive it or drag it out, and then
come back to the parent. That is slow, and it is hardest when the nested rows
are remote lanes: they are easy to forget, and the user may not know they still
count. A parent with eleven archived nested rows and two remote lanes still
running stays stuck until the user finds those two.

The user wants to choose, at the moment of archiving, what happens to the
nested worktrees: archive them too, or keep them and move them out from under
the archived row. When the nested worktrees are all remote lanes, the answer
is nearly always to keep them, so the user wants that row archived like any
other.

## User-facing behavior

### The row menu

A row with one or more active or creating nested worktrees, at least one of
its direct ones local, shows two items in place of the disabled "Archive (has
children)":

- **Archive with Nested Worktrees** – archives the row and every nested
  worktree below it, at every level.
- **Archive, Move Nested to Top Level** – archives the row alone. Its direct
  nested worktrees take its place first.

When the row is itself nested, the second item reads **Archive, Move Nested Up
One Level**, because its nested worktrees move under its own parent, not to the
top level.

When every active or creating direct nested worktree is a remote lane, the row
shows neither item. It shows the plain **Archive**, enabled, which does what
the move item does: it archives the row alone, and the lanes take its place,
at the top level for a top-level row and under the row's own parent for a
nested one. A remote lane under a row is usually an agent session the user
wants to keep, so archiving it with the row is rarely the intent, and offering
the choice would be noise. Only the direct nested worktrees count: a local
worktree below a lane moves with the lane, as it does with the move item. One
local direct nested worktree among the lanes brings back both items. The menu
and the shortcut decide this by one rule (`NestedArchive.allRemote`), so they
cannot disagree. Such a row offers no "Archive with Nested Worktrees": to
archive its lanes with it, the user selects the row and its nested worktrees
together and uses Archive Selection.

A row with no active or creating nested worktree keeps the plain "Archive". A
menu that acts on a multi-row selection keeps its single "Archive Selection".

Neither item asks for confirmation from the menu. Each label states what it
does, and the bulk run's summary alert reports anything that was not archived.
The plain "Archive" of a row whose nested worktrees are all remote lanes asks
for none either: it archives no lane, and each lane it moves stays active where
the row stood.

### The archive shortcut

Cmd+Shift+A on one selected row with active or creating nested worktrees, at
least one of its direct ones local, shows an alert before it sends anything:

- **Title:** `Archive "<row name>"?`
- **Body:** `It has 2 nested worktrees: <name> (remote), <name>.` It names each
  direct nested worktree and marks each remote lane with "(remote)". When those
  rows have nested worktrees of their own, a second sentence gives the count:
  `They have 3 more nested worktrees below them.`
- **Buttons, in order:**
  1. **Archive, Move Nested to Top Level** (or **Up One Level**, as in the menu).
     It is first, so the Return key takes it: it archives only the row the user
     selected.
  2. **Archive with Nested Worktrees**.
  3. **Cancel**, which the Escape key takes.

The buttons use the menu's words, so each choice has one name everywhere.

A row whose active or creating direct nested worktrees are all remote lanes
gets no alert. The shortcut archives it as the row menu's plain "Archive"
does: the single-row archive with the move field set, so the lanes take the
row's place. A row with a local direct nested worktree among the lanes gets
the alert.

A multi-row selection keeps its current shortcut behavior (the bulk run over
the selection) and shows no alert. So does a scratch space (see
[Scope](#scope)).

### Archive with Nested Worktrees

- **Scope.** The run covers the row and every active or creating worktree below
  it, at every depth. Archived rows below it are left alone. Archiving only the
  first level would leave the deeper rows blocking their own parents.
- **Order.** The nested rows run as a bulk run, as Archive Selection runs:
  deepest rows first, up to `SelectionArchive.maxConcurrentArchives` (four)
  calls at once, each parent after its nested rows. The daemon applies its
  usual guards to every row.
- **The row itself goes last, through the single-row archive.** Once every
  nested row is archived, the row the user acted on takes
  `AppState.archiveWorktree(id:)`, with its usual prompts: the
  discard-uncommitted-changes confirm for a local worktree, and Archive anyway
  for a remote lane's guard refusal. The user chose to archive that row, so it
  gets the same prompts the plain Archive gives.
- **A nested row that is not archived.** When the daemon refuses a nested row
  (a remote agent still working, uncommitted changes in a local folder), that
  row stays, every row above it stays, and the row the user acted on is not
  attempted. One alert at the end lists what was not archived and why, using
  the bulk run's summary. As in Archive Selection, the run offers no Archive
  anyway and no discard for nested rows. The user archives the stuck row on its
  own, where those prompts appear, and then tries again.
- **When the item is disabled.** Before the run, the subtree is checked with
  `SelectionArchive.archivableIDs`. When a nested row can never be archived by
  the run – it is still being created, or it is a remote lane whose provider
  has no `archive` verb – the item is disabled, and its help text names the
  first such row and the reason. On the shortcut's alert, the **Archive with
  Nested Worktrees** button is left out in that case, and the body adds a
  sentence that names the row and the reason.
- **Ownership.** The run takes part in the bulk run's ownership rules: one run
  at a time, a second gesture plays `refusalBeep`, and a row the run owns
  refuses the single-row archive until its own call ends. The run also owns
  the row the user acted on, from the moment the item is picked, before the
  run reads the subtree, until the row's own archive is sent, so neither the
  plain Archive nor the move choice can archive or move that row while its
  nested rows go, and no other bulk run starts while the run waits to read
  the subtree. The archive shortcut plays `refusalBeep`, shows no alert and
  sends nothing on a row the run owns, and on any row with nested worktrees
  while a run goes, whether it would ask about the row or move its remote
  lanes up unasked, so no alert opens over a running archive and no nested
  worktree moves under one. On a row the run does not own that the shortcut
  would neither ask about nor move lanes up for, it takes the single-row
  archive during a run as at any other time.
- **The summary names the row.** When a nested row that still sits below the
  row the user acted on is not archived, the summary lists the row the user
  acted on first, as not archived because of the first such nested row in run
  order, and counts it in the total. Listed first, its line is never folded
  into the closing "…and N more." line.
- **A lost connection leaves the row.** When the run loses the connection to
  the daemon, the row the user acted on is not sent, since its archive would
  fail too, and its alert would replace the summary. The run has lost it when
  one of its own calls failed for a lost connection, or when the app noticed
  the loss after the run began (`AppState.isConnected`), as when a drag's
  `worktree.moveMany` and the refresh that follows its failure both failed for
  it while the run waited before the row. Unless a nested row below it was not
  archived, the summary counts it among the rows not attempted, and the
  summary is shown for that line alone when nothing else failed.
- **A nested row dragged out during the run.** The run archives only rows
  that still sit below the row the user acted on when their turn comes, by
  their parent links in the app's lists. A nested row the user drags out of
  the subtree before its turn, to keep it, is left where it went: it is not
  attempted, not counted, and holds back no row above it, as a row that has
  left the sidebar by its turn. Rows below it go with it, so they are not
  attempted either. A nested row the daemon refused that the user then drags
  out, before the run ends, is still listed as not archived, but it holds back
  neither the row the user acted on nor that row's line in the summary. The
  nested row it was nested under, which the run would skip for that failure,
  starts after all when, by its turn, no active or creating row sits under it
  any more, since the daemon would no longer refuse it. A dragged-out row that
  is back below the row the user acted on when the run ends, as a drag whose
  move failed puts it, holds that row back again. Rows the run never started
  after losing the connection are counted as not attempted only while they
  still sit below the row. A row whose call has already started is archived
  wherever it is dragged, and a row this run has archived still counts where
  it last stood in the app's lists, even when the daemon's notice that it was
  archived took it out of them before its call's reply. So a nested row
  dragged under it while its call was in flight is still archived, and one
  dragged under it after it was itself dragged out of the subtree is not.
  Archive Selection acts on no single row, so it attempts each selected row
  wherever it sits; it too starts a selected parent whose not-archived
  children have all left it by its turn.
- **A drag that races the run.** A drag moves the rows in the app's lists at
  once and sends `worktree.moveMany` from a task of its own, so the daemon may
  not have committed it when the run reaches a row the drag touched. So the
  run waits until no move of this app is in flight, a move sent during the
  wait included, each with the refresh that follows a failed one: before it
  reads the subtree, so its targets are the rows the daemon has below the
  row; before it starts a nested row that a dragged-out row was nested under;
  and before it sends the row the user acted on. Otherwise the daemon could
  take that row's archive first and refuse it ("Archive nested worktrees
  first.") for the nested worktree that had already left it in the sidebar.
  A move that fails puts its rows back, so after each wait the run decides
  again. A nested row about to start that has an active or creating row
  nested under it again is skipped without a call, naming that row, as a
  nested failure would hold it back: the daemon would refuse a local worktree
  for it, and would archive a remote lane with that row still under it, since
  its remote path has no nested-worktree guard. A nested row the run did not
  archive that is back below the row the user acted on leaves that row
  unarchived, and the summary names that nested row as the reason. A wait
  costs nothing when no move is in flight, so the run takes the waits before
  reading the subtree and before the row the user acted on whether or not a
  nested row was dragged out.
- **The row archived elsewhere during the run.** The run keeps this app's
  gestures off the row, not the daemon: the CLI can archive it once its
  nested rows are gone. When the row has left the app's lists, or is
  archived, by the time the nested rows are done, the app sends nothing for
  it.

### Archive, Move Nested to Top Level

- **Which rows move.** The row's direct nested worktrees with status active or
  creating. Rows below them stay nested under their own parent. Archived nested
  rows keep their parent link; if one is revived later,
  `WorktreeStore.nullOrphanedParents` moves it to the top level, as it does
  today.
- **Where they go.** Into the archived row's place: under the row's own parent
  (the top level for a top-level row), at the row's position, in their current
  order. A nested worktree from another repo whose destination is the top
  level goes to the end of its own repo's top level instead, because the row's
  place is in a group it cannot join.
- **A parent that is missing or archived.** A row whose parent row is missing
  or archived is treated as a top-level row: its nested worktrees go to the
  top level, since no row can be nested under an archived parent. The row
  itself is not in the top-level group, so its place does not exist there,
  and they go to the end of their repo's top level. The menu item and the
  shortcut's button read "to Top Level" for such a row.
- **Auto-archive on the new parent.** A parent that gains the moved rows has
  active nested worktrees, so its auto-archive on merge is turned off, as a
  drop under it or a nested create does. A move to the top level turns off
  nothing.
- **When they move.** The daemon moves them inside the archive call, once the
  guards that refuse a row before it changes anything have passed, and before
  anything else changes (see [The RPC field](#the-rpc-field)). So when one of
  those guards refuses the row, or the user cancels the
  discard-uncommitted-changes confirm, nothing moves.
- **Prompts.** It is the single-row archive with the new field set, so it keeps
  every prompt the plain Archive has. A retry after a prompt sends the field
  again.
- **The plain Archive of a row with only remote lanes nested** is this same
  archive, with the same field, placement and prompts; only its title
  differs.

### Precedence in the row menu

A regular row's archive items follow this precedence:

1. A remote lane whose provider has no `archive` verb cannot be archived
   whatever happens to its nested worktrees. For such a row the menu shows the
   disabled "Archive (provider can't archive)" alone, even when it has nested
   worktrees, and even when they are all remote lanes: every item that deals
   with nested worktrees still archives the row, and none gets past a missing
   verb. For the same reason the archive shortcut shows no alert for such a
   row, moves nothing, and takes the plain single-row route.
2. A row whose active or creating direct nested worktrees are all remote lanes
   shows the plain "Archive" that moves them into its place.
3. Any other row with active or creating nested worktrees shows "Archive with
   Nested Worktrees" and the move item.
4. Any other row shows the plain "Archive".

## The RPC field

`WorktreeArchiveParams` gains one optional field:

- **`moveNestedUp: Bool?`** – when `true`, the daemon does not refuse the row
  for active or creating direct nested worktrees. Once the guards that refuse
  the row before it changes anything have passed, it moves those nested
  worktrees into the row's place, then archives the row. `nil` reads as
  `false`, so a client that predates the field gets today's refusal.

Behavior by row kind:

- **A local worktree.** `beginArchiveWorktree` skips `assertArchivable` when
  the field is set. Right after the uncommitted-changes check passes, and
  before the branch sync, the HEAD capture and the status flip, it moves the
  nested rows in one write transaction, through the same placement as
  `WorktreeStore.moveMany(worktreeIDs:newParentID:before:)`: the rows in their
  current sort order, the row's own parent as `newParentID`, and the row
  itself as `before`, which places them where the row stands. When the
  destination is the top level, rows from another repo are carried in a
  separate placement with no `before`, to the end of their own repo's top
  level. When the row's parent is missing or archived, the destination is the
  top level and no placement has a `before`.
- **A remote lane.** `archiveRemoteLane` moves the nested rows the same way,
  once `RemoteLaneLifecycle.archiveDecision` returns `.proceed` and before
  `performArchive` invokes the provider's `archive` verb or files the row. The
  remote path never refused a lane for nested worktrees, so without the field
  its behavior is unchanged.
- **A scratch space.** The scratch path ignores the field and still refuses a
  scratch space that has nested worktrees (see [Scope](#scope)).

The move happens only for a row whose archive goes ahead: one that is active,
or failed. `WorktreeStore.archive` checks the row's status after the move, so
the move checks it first and moves nothing for any other row. A row still
being created is refused with nothing moved. An already-archived row, whose
archive returns at once, moves nothing; a nested worktree under it reaches the
top level at the next reconcile, through `WorktreeStore.nullOrphanedParents`.

`moveMany` already spends a moved remote lane's adoption assignment
(`remote_parent_assigned = 1`), so the remote adopter does not nest a moved
lane back under another row. After the move commits, the daemon broadcasts the
same `worktreeSiblingsReordered` delta the `worktree.moveMany` handler sends,
with a fresh `moveID`, so the app places the moved rows at once rather than at
its next poll. That delta travels on another socket than the archive's reply,
so on success the app also applies the same placement to its own lists
before it removes the row (`AppState.moveNestedIntoPlaceLocally`), and raises
its worktree fetch fence as a drag's move does once its reply arrives: a
worktree fetch sent before the archive replied may have read the nested rows
still under the row, and its lists are discarded rather than allowed to put
them back under a row the app no longer lists.

The move commits in its own transaction. If a later step of the archive fails
after the move, the nested rows stay where they moved to, and the row stays
active. They are still visible and usable, so the daemon does not try to move
them back. A worktree nested under the row in the moment between the move and
the status flip ends up under an archived row; `nullOrphanedParents` moves it
to the top level on the next reconcile, as it does today for that shape.

### Why the move is in the daemon

Only the daemon runs the uncommitted-changes check and the remote lane guards.
If the app moved the nested rows first and then sent the archive, a refusal or
a cancelled confirm would leave them moved for an archive that never happened,
and moving them back would need the app to restore sort orders that another
writer may have changed. Done in the daemon, the move comes after those
guards, so an archive they refuse changes nothing.

Archive with Nested Worktrees needs no daemon change. It is a sequence of
ordinary `worktree.archive` calls, which the app's bulk run already makes.

## Rollout

Neither part ships behind a feature flag, on separate grounds.

### The two nested-archive items

The owner decided on 2026-12-02 that this ships without a feature flag. Both
actions start only from a gesture that names the choice, and every row passes
the daemon's existing guards. Of the two, only the move item moves a row, and
its label says so. The two items take the place of the disabled "Archive (has
children)", so on a row that shows them they add actions and take none away.
Archive Selection shipped without a flag on the same grounds.

### The remote-lane rule

A row whose active or creating direct nested worktrees are all remote lanes
gets neither nested-archive item from the row menu and no alert from the
shortcut: both archive it as the plain "Archive", which moves the lanes into
its place (see [The row menu](#the-row-menu)). So such a row offers no
"Archive with Nested Worktrees". The rule needs no flag for three reasons:

- **It starts only from the Archive gesture.** Nothing runs on a timer or in
  the background: the user picks Archive from the row or title menu, or
  presses Cmd+Shift+A on the row.
- **It moves the lanes and never archives one.** Each lane stays active where
  the row stood, so a gesture made by mistake costs a drag to put a lane back
  under another row, and loses nothing.
- **Archiving the row with its lanes in one go stays possible.** Selecting
  the row and its nested worktrees together and using Archive Selection, from
  the row menu or the shortcut, archives them together, each parent after the
  rows nested under it, under the same guards "Archive with Nested Worktrees"
  meets.

### A daemon that predates the field

An app paired with a daemon that predates `moveNestedUp` gets the daemon's
existing refusal ("Archive nested worktrees first.") from the move choice on a
local worktree, and from the plain "Archive" of a local worktree whose nested
worktrees are all remote lanes, and works again once the daemon restarts on
the new build. On a remote lane such a daemon ignores the field and archives
the lane, since its remote path never refused a lane for nested worktrees. The
nested rows then stay under an archived row until the next reconcile moves
them to the top level (`WorktreeStore.nullOrphanedParents`).

## Scope

- **Scratch spaces keep today's behavior.** A scratch space can be a parent:
  `tbd worktree new` run inside one nests the new worktree under it. Its menu
  keeps the disabled "Archive (has children)", even when its nested worktrees
  are all remote lanes, and the archive shortcut on it shows no alert and
  moves nothing. The app archives a scratch space through `scratch.archive`,
  a separate RPC this design leaves alone.
- **No migration and no new durable resource.** The field travels in a
  request; the move changes existing parent links and sort orders.
- **The CLI is unchanged.** `tbd worktree archive` still refuses a worktree
  with active nested worktrees, with "Archive nested worktrees first." The
  field makes a later flag cheap, but none ships here.
- **Auto-archive on merge is unchanged.** It still skips a worktree while
  nested worktrees exist.
- **Only the app's single-row archive has the remote-lane rule.** The row
  menu, the title menu (both built from `RowActionMenu`) and the archive
  shortcut on one row archive a row whose nested worktrees are all remote
  lanes with the move. The daemon, the CLI, auto-archive on merge and Archive
  Selection's bulk run treat nested lanes as they treat any nested worktree.

## Testing

- **Row menu (pure, `RowActionMenu`).**
  - A top-level row with an active local nested worktree shows "Archive with
    Nested Worktrees" and "Archive, Move Nested to Top Level", both enabled,
    and no "Archive (has children)".
  - A nested row with an active local nested worktree shows "Archive, Move
    Nested Up One Level".
  - A row with no active nested worktree shows the plain "Archive".
  - "Archive with Nested Worktrees" is disabled, with help text naming the row
    and the reason, when a nested row is creating and when a nested remote
    lane's provider has no `archive` verb. The move item stays enabled in both
    cases.
  - A remote lane without the `archive` verb shows only "Archive (provider
    can't archive)", with or without nested worktrees, and when they are all
    remote lanes; one with the verb and only lanes nested shows the plain
    "Archive" that moves them up.
  - A row whose active nested worktrees are all remote lanes shows exactly
    one archive item, "Archive", enabled and destructive, that takes the
    move, whether the row is top level or nested, and no "Archive with Nested
    Worktrees". A row with a local nested worktree among them keeps both
    items. With no active nested worktree the remote-only flag changes
    nothing: the row shows the plain "Archive" that moves nothing.
  - A scratch space whose nested worktrees are all remote lanes still shows
    the disabled "Archive (has children)".
- **Remote-only rule (pure, `NestedArchive.allRemote`).** False for no nested
  rows, true for lanes only, and false with one local row among the lanes.
- **Row menu built from live state (`RowActionMenuActions`).** A row whose
  direct nested rows are all lanes is marked so, a local row below a lane
  notwithstanding, names no blocker even when a lane's provider cannot
  archive it, and shows the plain "Archive"; adding a local direct nested
  row brings back both items, with that lane as the blocker.
- **Subtree targets (pure, `SelectionArchive`).** The run's targets cover
  every active or creating row below the row, in deepest-first order, and leave
  out archived rows.
- **Shortcut alert (pure copy and routing).** The body names each direct nested
  row with "(remote)" where it applies, adds the deeper count only when there
  are deeper rows, and lists the buttons in the stated order. A row with no
  nested worktrees takes today's single-row route with no alert. A multi-row
  selection takes the bulk route with no alert.
- **Shortcut on a row with only remote lanes nested (`AppState`, stubbed
  archiver).** No alert is shown, and one single-row archive is sent for the
  row with the move field set. A row with a local nested worktree among the
  lanes gets the alert. While a run owns the row, or any run goes, the
  shortcut beeps and sends nothing. A lane whose provider cannot archive it
  takes the plain single-row route without the field, even with only lanes
  nested. A scratch space with only lanes nested takes the scratch archive,
  shows no alert and sends nothing with the field.
- **Run behavior (`AppState`, stubbed archiver).** The row itself is archived
  through the single-row path only after every nested row succeeds. A nested
  failure leaves the row unattempted and appears in the summary, which lists
  the row too, first, even past the summary's line limit. While the nested
  rows go, the plain Archive and the move choice on the row send nothing, and
  the row is archived once after the run. The shortcut on a row a run owns
  shows no alert. A nested row moved out of the subtree before its turn gets
  no call, nor does an unstarted row below it, and the row is still archived,
  while Archive Selection still archives a selected row moved mid-run. A
  nested row that fails and is then dragged out is listed but does not hold
  the row back. A row dragged under a nested row whose call was in flight is
  still archived after that row is. After a lost connection, a row dragged
  out is not counted as not attempted, and a lost connection with nothing
  left below the row sends no call for the row. A row a dragged-out row left
  starts only once the drag's `worktree.moveMany` has ended, and so does a
  row the run would skip for a failed nested row that is dragged out before
  the row's turn; when that move fails and puts the dragged-out row back, the
  row it left is skipped without a call, naming it. The row itself is sent
  only once the move of a nested row dragged out from below it has ended,
  whether that nested row failed first or was not yet started; when that move
  fails, the row is not sent and the summary names the nested row back below
  it. The row is sent only once no move is in flight, a move sent while the
  run waits included, and a connection lost during that wait, seen through a
  failed move's refresh, leaves the row unsent and counted as not attempted.
  The run reads the subtree only once the drags in flight when the item is
  picked have ended, and holds the row meanwhile. A nested row whose archive's
  delta arrives before its call's reply counts where it stood when it left
  the lists. A row that leaves the app's lists during the run gets no call.
  `isRow(_:below:archivedParents:)` ends on a parent that does not resolve
  and on parent links that loop.
- **Parent resolution (`AppState`).** A row whose parent is not listed or is
  archived offers "Archive, Move Nested to Top Level".
- **The app's own move (`AppState`, stubbed archiver).** A successful move
  choice puts the nested rows in the row's place; a row whose parent is not
  listed or is archived sends them to the end of the top level; a nested row
  from another repo goes to the end of its own repo's top level; a refused
  move choice leaves the lists as they were; and a worktree fetch sent before
  the archive replied does not put the nested rows back under the row.
- **Daemon.**
  - `WorktreeArchiveParams` without the field decodes with `moveNestedUp` nil,
    and the archive is still refused for active nested worktrees.
  - With the field, a top-level row's direct nested rows end up at the top
    level in the row's place and in their old order; a nested row's end up
    under its parent in its place; rows below them keep their parent.
  - With the field, an uncommitted-changes refusal moves nothing.
  - With the field, a row still being created is refused and moves nothing,
    and an archived row moves nothing; a failed row's nested rows move.
  - With the field, a remote lane's guard refusal moves nothing, and a lane
    that passes its guards has its nested rows moved before the row is filed.
  - A row whose parent is archived has its nested rows moved to the top
    level.
  - A move under a parent turns off that parent's auto-archive on merge; a
    move with nothing to move leaves it on.
  - With the field, a scratch space with nested worktrees is still refused,
    and nothing moves.
