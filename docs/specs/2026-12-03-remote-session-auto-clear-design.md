# Remote sessions clear themselves after 7 days

TBD mirrors each agent provider's session list in the `remote_session` table. A session the
provider stops listing is marked `gone`, and an exited session the provider keeps listing stays
`exited`. Both remain in the sidebar until someone dismisses them one row at a time, and a
dismissed row stays in the table for good. This spec adds a sweep that deletes gone sessions and
dismisses long-exited ones after 7 days, and one timestamp column that the second rule needs.

## Why

- **Gone sessions never leave on their own.** A row absent from two consecutive complete
  snapshots is marked `gone` and shown with that state. The remote-backends design says such a
  row is "tombstoned after user dismissal or 7 days"
  ([`2026-07-24-remote-agent-backends-design.md`](2026-07-24-remote-agent-backends-design.md),
  Identity & drift). TBD has only ever had the dismissal half.
- **Exited sessions can stay listed indefinitely.** The provider contract asks a provider to keep
  an exited session listable for at least 24 hours and lets it keep one for as long as it likes.
  On one machine, a provider that lists every session directory on its host kept 40 exited
  sessions under its sidebar heading. Each one could be removed only by its own Dismiss.
- **The table only grows.** Dismiss sets `dismissed = 1` and keeps the row, and nothing deletes
  a row except `remote.delete`, which destroys the session on the provider.

## Design

### A new fact: when TBD first saw a session exited

`remote_session` gains `exitedAt`, a nullable `DATETIME`, added by a `.sql` migration
(`ALTER TABLE remote_session ADD COLUMN exitedAt DATETIME;`). The upsert that records each
sighting, for both full snapshots and `events` lines, maintains it:

- **A sighting whose process state is `exited`** sets `exitedAt` to the sighting's time if it is
  NULL, and otherwise leaves it alone.
- **A sighting in any other process state** sets it to NULL.
- **A first sighting** of a session that is already exited stamps it at that sighting.

"Exited" means the payload's process state, `state == exited`. The session menu applies the same
test when it offers Dismiss for an exited row. The provider's `agent_state_at` is not used: it is
optional and timestamps the agent axis, not the process state.

A row that is already exited when the migration runs reads NULL until its next sighting stamps
it, so its 7 days start at the upgrade.

`RemoteSessionInfo` gains an optional `exitedAt: Date?`, so the app and `tbd remote` can read the
fact. The GRDB record, the migration and the shared model change in one commit.

### The sweep

A new `OrphanGC` leg runs on every hourly sweep while `gcEnabled` is on. It runs after the
notification leg and before the `lsof` gate, so the remote-transcript leg later in the same sweep
sees its result. Both rules share one named constant, `remoteSessionRetention`, set to 7 days.

1. **Delete a gone row 7 days after TBD last saw it**: `gone = 1` and `lastSeen` is more than
   7 days before now. This applies whether or not the row is dismissed, so every row the
   provider has dropped eventually leaves the table.
2. **Dismiss a still-listed exited row once it has been reported exited for 7 days**:
   `gone = 0`, `dismissed = 0`, `state = 'exited'`, and `exitedAt` is at least 7 days before
   `lastSeen`. Once the provider stops listing it, rule 1 deletes it.

Two kinds of row are exempt from both rules, because each records a choice the user made:

- **A pinned row** (`pinnedAt` is not NULL). A pin says "keep this in view".
- **A row with an open lane**: a `worktree` row whose `providerName` and `providerSessionID`
  match and whose status is not `archived`. The lane's gone state and its Archive path read the
  mirror row, and archiving the lane is the user's gesture. Once the lane is archived, the row
  follows the normal rules.

Both rules run in one write transaction. When either changes a row, the leg broadcasts
`.remoteSessionsChanged`, and the sidebar and the phone refresh as they do after a manual
Dismiss. Transcript caches need no extra step: the remote-transcript leg already reclaims the
cache of a session with no undismissed row and no open lane. A dry run counts what each rule
would remove and changes nothing.

**Rule 2 measures to the last sighting, not to the clock.** `lastSeen` advances only when the
provider reports the session. If a provider is unreachable for a week, its rows are not dismissed
on a status that may have changed in the meantime. Rule 1 can measure to the clock, because a
gone row's status came from complete snapshots that no longer listed it.

**Rule 2 dismisses rather than deletes.** The provider still lists the session, and TBD adopts
any listed session it has no row for. A deleted row would come back on the next poll and start
its 7 days again. A dismissed row stays as a hidden marker until the provider drops the session.

### No flag

The sweep acts without a user gesture and hides rows, which TBD ordinarily ships behind a
default-off flag. It ships without one because it finishes the retention rule the remote-backends
design already specified. It removes only rows the user could remove by hand with Dismiss, or
rows the provider has already stopped listing. It exempts every row the user has claimed with a
pin or an open lane. The off switch is `gcEnabled`, which disables every other `OrphanGC` leg
too.

### What it does not do

- **It never calls a provider verb and never archives a lane.** Everything it changes is TBD's
  own mirror.
- **A session dismissed by rule 2 that later restarts stays hidden.** A manual Dismiss behaves
  the same way today, because upsert never clears `dismissed`.
- **A deleted session that reappears is adopted as new** and shows in the sidebar again.
- **Archived rows on an archive-horizon provider are never deleted.** Such a provider may leave
  long-archived sessions out of complete snapshots, and the absence pass skips rows last seen
  archived, so they never become `gone`. The sidebar already hides archived rows.

### Docs

- The Identity & drift bullet in the remote-backends design links here for the retention rule.
- The `OrphanGC` paragraph in the root `CLAUDE.md` gains the leg.

## Testing

- **Upsert maintains `exitedAt`:** stamped on the first exited sighting, kept on later exited
  sightings, cleared on a sighting in any other state, stamped on a first sighting that is
  already exited, and maintained the same way by an `events` upsert.
- **Rule 1:** a gone row last seen more than 7 days ago is deleted, dismissed or not; a gone row
  inside the window is kept; a row that is not gone is never deleted, however old `lastSeen` is.
- **Rule 2:** an exited row with `exitedAt` 7 days before `lastSeen` is dismissed and not
  deleted; one inside the window is kept; a row last seen 8 days ago, exited for one day before
  that, is kept even though the clock is past 7 days; a row that is not exited is never
  dismissed.
- **Exemptions:** for each rule, a pinned row is kept, a row with an open lane is kept, and a row
  whose lane is archived follows the rule.
- **Effects:** `.remoteSessionsChanged` is broadcast when a row changed and not when none did; a
  dry run reports counts and changes nothing; with `gcEnabled` off and no dry run, nothing
  changes.
- **Migration:** a row present before the migration reads `exitedAt` as NULL, and
  `RemoteSessionInfo` decodes JSON without the field.

## Rejected alternatives

- **Running the rules inside the poll's snapshot write.** It would avoid a second pass over the
  table, but rows of a provider that is unreachable or no longer registered would never age out,
  and the snapshot write today records only what the provider reported.
- **A user-land script over `tbd remote list` and `tbd remote dismiss`.** No verb deletes a mirror
  row, and TBD has no scheduler for user scripts. Adding both would expose a "forget row"
  actuation for a policy the remote-backends design had already set.
- **Deleting exited rows the provider still lists.** Adoption would bring each one back on the
  next poll.
- **Archiving a lane whose session has been gone for 7 days.** Lanes are the user's to file. An
  open lane exempts its row instead.
- **Measuring rule 2 against the clock.** It would dismiss rows on a status nobody has confirmed
  since the provider became unreachable.
- **Un-hiding a row dismissed by rule 2 when its session restarts.** It needs a column recording
  who dismissed the row, for a case that manual Dismiss does not handle either.
