# Orphan GC (product feature)

Daemon-owned garbage collection for Claude Code agent worktrees, their scratchpads, and
orphaned per-profile Claude config directories.
**Shipped product**, unlike `scripts/reclaim-build.sh`/`sweep-scratchpads.sh` (see
[`docs/reclaim-build.md`](reclaim-build.md) for the dev-script sibling and the boundary
between the two). Design background:
[`docs/superpowers/specs/2026-07-10-orphan-gc-design.md`](superpowers/specs/2026-07-10-orphan-gc-design.md),
[`docs/research/2026-07-10-agent-worktree-gc/agent-deck-worktree-lifecycle.md`](research/2026-07-10-agent-worktree-gc/agent-deck-worktree-lifecycle.md),
[`docs/research/2026-07-10-agent-worktree-gc/ecosystem-prior-art.md`](research/2026-07-10-agent-worktree-gc/ecosystem-prior-art.md).

## What it reaps

`isolation: "worktree"` subagents and Workflow runs make Claude Code create git
worktrees under `<repo-root>/.claude/worktrees/{agent-*,wf_*}`. Claude Code only
auto-removes one if it ended unchanged — the moment an agent commits, the worktree
(and its gitignored `.build`/`node_modules`/`.venv`) persists forever, and Claude
Code's own 30-day sweep permanently exempts anything with unpushed commits. Nothing
else ever cleans these up.

These get reaped:
- **Agent worktrees** — `<repo>/.claude/worktrees/agent-*` and `wf_*` whose run has
  ended (see gates below).
- **Attributable scratchpads** — `/private/tmp/claude-<uid>/<slug>` directories TBD can
  tie to a worktree path it knows about (its own, or an agent worktree it just reaped).
- **Orphaned profile config directories** — `~/tbd/profiles/<uuid>/` directories whose
  `model_profiles` row is gone; `ProfileDirCollector` is the named reconciler for that
  resource class, alongside the agent-worktree and scratchpad collectors, and it
  quarantines rather than deletes (see below).
- **Unreferenced retained transcripts** — JSONL files under `~/tbd/transcripts/` that no
  `retained_transcript` row points at, and receipt rows whose provider-stated expiry has
  passed (see below).
- **Untracked remote transcript caches** — `~/tbd/remote-transcripts/<provider>/<session>/`
  directories that no undismissed `remote_session` row or unarchived `worktree` row refers
  to and that nothing has written to within `gcGraceSeconds` (see below).
- **Stale dev-server running files** — `*.json` files in `~/.local/state/dev-servers/`
  (`DEV_SERVERS_DIR`) whose process is gone and that are older than `gcGraceSeconds`
  (see below).
- **TBD Server launch residue and stale helper versions** — `com.github.cheapsteak.tbd.daemon.`
  launchd registrations that are not running, `~/tbd/helper/launches/<uuid>/` directories older
  than `gcGraceSeconds`, and `~/tbd/helper/<version>/` directories after 30 days of `last-used` with
  no process executing from them (see below).

## Philosophy: orphaned, not idle

*Orphaned* = the owning entity is gone and nothing will programmatically return to it.
*Idle* = the owner still exists and might come back — that needs a time-judgment
policy, which stays out of the product and lives in the dev-script reaper instead. The
branch and its commits always live in the repo's shared `.git`, not the checkout —
removing the worktree directory never loses committed work. Only uncommitted/untracked
state is at risk, and the snapshot step (below) covers exactly that.

## Agent-worktree reap gates

For each directory under `<repo>/.claude/worktrees/`, gates run in this order. **Every
gate fails toward keeping** — a `nil`/error/timeout anywhere means "don't touch it":

1. **Linkage proof** — the candidate's `.git` file must resolve (via `realpath`
   canonicalization on both sides) into `<repo>/.git/worktrees/<id>`. Path shape alone
   never qualifies a directory; a decoy `mkdir`, a symlink to the repo root, or
   anything not backed by a real linked worktree is silently skipped.
2. **Not locked** — `git worktree list --porcelain` reports no `locked` for the path.
   Claude Code holds the lock for the whole live run, so this alone excludes in-flight
   agents. A leaked stale lock means the worktree is kept forever (fail-safe, logged as
   `kept: locked`).
3. **No live process** — no `lsof -d cwd` entry at or below the canonicalized path.
   **A non-zero `lsof` exit skips the entire sweep, not just this gate** — a failed or
   partial process listing is never treated as "no live processes"; same treatment as
   an `lsof` timeout. This is stricter than a per-candidate keep: one bad `lsof` run
   means nothing in the whole sweep gets reaped that pass.
4. **Grace window** — HEAD/index mtime older than `gcGraceSeconds` (default 3600s /
   1h). A settling buffer for the gap between unlock and sweep, and for a human still
   poking around right after a run — not an idle policy.
5. **Reap** — a pre-rm re-check first (see below), then snapshot if needed (see
   below), `du -sk` for the disk-usage estimate, `rm -rf`, verify the removal actually
   took, then `git worktree prune`. **The branch is never deleted** — branch cleanup
   stays a human / `clean_gone` concern.

**TOCTOU: pre-rm re-check.** Gates 2–4 run once, against lock/`lsof` data captured at
sweep start; on a large sweep a given candidate's turn to actually reap can come up
minutes later, so that data can be stale by the time it matters. Immediately before
anything destructive happens — before even the snapshot step, since snapshotting
writes into the doomed worktree's git index — the reap step re-fetches both the lock
state and a fresh `lsof` pass and re-applies the same lock/live-cwd checks. A `nil`
from the fresh `lsof` pass fails toward keeping, same sentinel semantics as the
sweep-level pass. This closes the staleness window down to the instant between the
re-check and the `rm -rf`/`removeItem` call — a race an external process would have to
land in to defeat it, not the minutes-wide window gates 2–4 alone left open.

## Snapshot & restore

**Snapshot** (only when the worktree is dirty, or its HEAD isn't reachable from any
branch — e.g. a detached-HEAD agent): stage everything with a temp index, `git
write-tree`, `git commit-tree` on top of HEAD, `git update-ref
refs/tbd/snapshots/<worktree-name>-<timestamp>`, then **verify the ref is actually
readable** before anything is deleted. A verification failure keeps the worktree
untouched. `.gitignore`d content (so `node_modules`/`.venv`) never enters the snapshot
— `git add -A` respects ignore rules. Nothing is stored outside the repo; content
dedupes into the normal object store.

**Anchor refs**: if HEAD is clean but unreachable from any branch, the ref is written
straight at `headSHA` (no new commit) purely to keep the commit alive against git's own
GC. Anchor refs for otherwise-unreachable commits are **kept indefinitely** — they're
the only thing keeping that work alive, and refs are cheap.

**Restore** (`tbd gc restore <id>` or the Reclaimed section's Restore button):
recreates the worktree with `git worktree add` — on the original branch if it still
exists, detached at the recorded HEAD SHA otherwise — then, if a snapshot ref exists,
replays it into the working tree (`git restore --source=<ref> --worktree -- .` for
tracked content, snapshot-tree files re-created for untracked content). Refuses with an
error if the original path is already occupied.

**Known limitation — deletions aren't replayed.** `git restore` re-creates files from
the snapshot tree; it does not delete files. If the dirty state being snapshotted
included files the agent had *deleted* (vs. modified or added), restore does not
reproduce those deletions — the restored worktree can end up with files present that
were gone at snapshot time. Only for `.agentWorktree` records — scratchpads have no
restore path (nothing to recreate a bare tmp dir from); restoring twice, or restoring
an already-restored record, is refused.

**Snapshot retention**: the sweep deletes `refs/tbd/snapshots/*` older than
`gcSnapshotRetentionDays` (default 30) **only** when the record was never restored
*and* its branch still exists. A record whose branch is gone keeps its ref forever —
deleting it would make the snapshot unrecoverable garbage to git itself.

## Scratchpad cleanup

A scratchpad is only ever cleaned when TBD can attribute it to a concrete worktree path
it knows — there is no slug *decoding*, only exact slug *computation*
(`path.replacingOccurrences(of: "/", with: "-")`) from paths TBD already has on hand:

- **Event-driven** — the moment TBD archives/deletes one of its own worktrees, and the
  moment an agent worktree is reaped, the exact slug's scratchpad is deleted
  immediately. This path runs independent of the hourly sweep cadence, still gated by
  `gcEnabled`.
- **Reconciliation (part of the hourly sweep)** — for archived TBD worktree rows whose
  `path` no longer exists on disk, compute the slug and remove the scratchpad. Catches
  anything missed while the daemon was down.

Non-goals: scratchpads of non-TBD projects, and scratchpads left behind by agent
worktrees Claude Code itself removed before TBD ever swept them. That residue is
`scripts/sweep-scratchpads.sh`'s territory (`docs/reclaim-build.md`).

## Profile config directories

Every non-Bedrock model profile gets an isolated Claude config directory at
`~/tbd/profiles/<uuid>/`, created lazily — on session spawn, when the profile's
`CLAUDE_CONFIG_DIR` is resolved; on OAuth login prep
(`modelProfile.prepareConfigDir`, called before `tbd profile login`); and before
`tbd profile exec` runs a command (`modelProfile.execEnvironment`). Exactly one
`model_profiles` row points at it, and it is the *only* pointer: nothing on disk records
which profile a directory belongs to beyond the UUID in its name.

That makes deletion the risk. `modelProfile.delete` cleans the Keychain items and the
directory before deleting the row — deliberately, so a daemon killed partway leaves "row
present, directory gone or present", both benign — but each cleanup step is log-only and
non-fatal. A `removeItem` that fails still deletes the row, and the row is what would
have named the leftover directory. Without a sweep, a single failed removal orphans that
directory permanently. `ProfileDirCollector` is the backstop.

**Orphan definition.** An immediate child of `~/tbd/profiles/` whose name parses as a
UUID, is a directory, and matches no `model_profiles` row. Non-UUID entries, plain files
and the `.reaped/` quarantine are never candidates. Directories are enumerated *before*
the rows are read, so a profile created mid-sweep is always in the row set and can never
be classified as an orphan.

**Flag: `gc_profile_dirs_enabled`, default off.** The flag gates *classification*: a
directory is enumerated, gated and quarantined only when `gcEnabled` **and** this flag
are both on. It does **not** gate quarantine expiry, which runs under `gcEnabled` alone —
purging `.reaped/` is cleanup of GC's own artifacts, of data the sweep already moved
aside, not a judgement about a user's resource. That split is what makes quarantining
safer than deleting: an operator who ends a soak by turning the flag off (or backs out
after a suspected misclassification) must not thereby strand credentials on disk forever,
well past the retention window. A dry run bypasses both switches, exactly as it does for
the rest of the sweep: `tbd gc sweep --dry-run` prints the `REAP profile-dir` and
`PURGE quarantine` lines this phase *would* act on with the flag off, so the decision to
enable a default-off switch can be made against real candidates rather than blind.
Planning touches neither disk nor the database. Enable it for a soak with
`tbd gc profile-dirs on` or the Settings → Cleanup toggle "Reclaim orphaned profile
config dirs" (both call `config.setGCProfileDirsEnabled`); `tbd gc profile-dirs` with no
argument prints the current value. The column carries no SQL
default, so an install nobody has touched reads NULL and resolves through
`Config.gcProfileDirsEnabledDefault` — graduation is a one-line change to that constant,
reaching everyone who never flipped the switch while preserving every explicit opt-out.

**Gates**, in order. Like the agent-worktree gates, every one fails toward keeping, and
each keep is reported in the sweep plan with its reason:

1. **Row exists** (`row-exists`) — a `model_profiles` row with this UUID is present.
2. **Terminal reference** (`terminal-reference`) — any `terminal` row's `profile_id`
   matches the UUID. `modelProfile.delete` deliberately leaves `profile_id` on terminals
   spawned with that profile's env, so a live (or hibernated, resumable) session may
   still be pointing `CLAUDE_CONFIG_DIR` at the directory. Terminal rows disappear when
   terminals close, so this converges. It is deliberately stricter than the interactive
   delete path: a background sweep yanking credentials out from under a running session
   is worse than a user doing it knowingly.
3. **Grace window** (`grace`) — the directory's creation date is younger than
   `gcGraceSeconds` (default 3600s / 1h). An unreadable creation date keeps too
   (`unknown-age`).
4. **Pre-reap re-read** (`row-appeared`, `row-read-failed`) — immediately before the
   rename, `model_profiles` is re-read for the UUID. The candidate list and the row
   snapshot are both taken at the top of the phase, so a profile recreated with this
   UUID in between must not have its directory pulled out from under it. A row that is
   found again keeps as `row-appeared`; a read that *throws* keeps as `row-read-failed`,
   distinct on purpose — "no answer" is not "no row", and collapsing the two would reap
   on the one piece of evidence that says nothing.

A failed `model_profiles` or `terminal` read skips the whole classification arm rather
than treating the empty result as "everything is an orphan".

**Quarantine, not delete.** A reap renames the directory into
`~/tbd/profiles/.reaped/<uuid>-<UTC timestamp>/`. The rename is the commit point: a
failure leaves the candidate exactly where it was for the next sweep to reconsider
(`quarantine-failed`). Both destructive filesystem calls are anchored first, and to the
collector's own base rather than to whatever the caller passed: a reap refuses any
candidate that is not a UUID-named *immediate* child of `~/tbd/profiles/` (so an
already-quarantined entry can never be re-quarantined a level deeper), and a purge
refuses any path not strictly under `.reaped/`. Apparent size is measured just before the rename, while it is
still readable at the original path. Immediately after, the path-keyed Claude Code
login-keychain item for the *original* config dir (`<uuid>/claude`) is deleted — the
rename invalidated the path its service name is derived from, so it is unreachable
garbage either way; `errSecItemNotFound` counts as success. A `.profileDir` reap record
is then written, carrying the original path and the quarantine path.

The other collectors can delete outright because what they remove is recoverable by
other means, or was never precious: an agent worktree replays from a verified snapshot
ref, and a scratchpad is disposable tmp. A profile directory is neither. It holds `.claude.json` (login identity, onboarding
state, per-profile settings), `.credentials.json` (fallback OAuth credentials when the
Keychain is unavailable), and `<slot>.profile-local` sidecars holding real pre-existing
user content that was moved aside when a slot became a host symlink — none of which has
another copy once the row is gone. A misclassification therefore has to stay
recoverable, so reaping parks the data instead of destroying it.

**Quarantine expiry.** The same phase deletes `.reaped/` entries older than
`gcSnapshotRetentionDays` (default 30), which keeps the quarantine from growing into the
disease it treats. It runs on every sweep `gcEnabled` allows, whatever
`gc_profile_dirs_enabled` says, so nothing this collector parked can outlive the
retention window. Age comes from the timestamp this collector stamped into the entry's
own name; an entry whose name carries no parsable stamp falls back to the newer of its
own creation and modification dates, and one with no readable date at all is kept rather
than guessed at. Expiry writes no new reap record — the entry already has one.

**No restore path, recovery by hand.** `tbd gc restore` accepts `.agentWorktree` records
only and rejects `.profileDir`. By the time the collector runs, the profile row — its
name, kind, endpoint — is already gone, so renaming the directory back would only
recreate an orphan for the next sweep to find. Recovery is manual and lasts as long as
the retention window: `tbd gc list` prints the quarantine location next to each record
(`quarantined→ <path>`), and the user copies out whatever they need, or recreates a
profile and moves the directory into the new UUID. The app's Reclaimed section does not
surface these records — it is per-repo, and a profile directory belongs to no repo — so
the CLI is where a quarantine path is read.

## Retained transcripts

A provider that declares `transcript.retain`, `transcript.import` or
`transcript.recall` can hold a conversation in its own durable store and hand back an opaque key; TBD records the receipt in
`retained_transcript` and a `transcript recall` writes the JSONL under
`~/tbd/transcripts/<provider>/<key>.jsonl`. Both halves are durable resources with no
owner once the thing that motivated them is gone, so `OrphanGC` is their named
reconciler — see
[`docs/specs/2026-09-02-remote-session-delete-and-transcript-exchange-design.md`](specs/2026-09-02-remote-session-delete-and-transcript-exchange-design.md),
"Reclamation".

**Why it is load-bearing rather than tidiness.** The teleport flow calls `transcript import`
and then `create`. A `create` that fails after a successful `transcript import` leaves a retained blob
on the provider and a row here that nothing will ever use, because the session it was
going to seed was never made. No creation path can close that window — the provider
commits its side before TBD learns whether the second call will succeed — so the standing
guarantee is this sweep rather than any rollback.

**Flag: `gc_retained_transcripts_enabled`, default off**, read on top of `gcEnabled`, so
both must be on for the leg to run. It ships off because it is a background sweep that
unlinks files and deletes rows, and because the exchange whose residue it reclaims exists
only on a provider declaring those capabilities. The column carries no SQL default, so an
install nobody has touched reads NULL and resolves through
`Config.gcRetainedTranscriptsEnabledDefault` — graduation is a one-line change to that
constant, reaching everyone who never flipped the switch while preserving every explicit
opt-out. A dry run bypasses the flag exactly as it bypasses `gcEnabled`:
`tbd gc sweep --dry-run` prints the `REAP retained-transcript` and
`REAP retained-transcript-row` lines the leg *would* act on, so the decision to enable it
can be made against real candidates. Enable it for a soak from the Settings → Cleanup
toggle "Reclaim unreferenced retained transcripts" or from the CLI:

```sh
tbd gc retained-transcripts on
tbd gc retained-transcripts      # prints the current value, e.g. "Retained-transcript GC: on (default off)"
```

Both call `config.setGCRetainedTranscriptsEnabled`, which writes the column and
broadcasts the config change so a running app reloads. `off` writes an explicit `0`,
which is honored through graduation rather than following the shipped default.

**What it reclaims**, in this order, from one reading of the clock through the date seam:

1. **Expired rows.** A row whose `expires_at` has passed is deleted. Whether that
   delete actually landed decides whether its file counts as referenced in step 2, so a
   dry run or a failed delete keeps both halves together rather than splitting them.
2. **Unreferenced files.** A file at `<base>/<provider>/<key>.jsonl` that no surviving
   row names — neither by its canonical `(provider, key)` path nor by the `local_path`
   the row recorded — is unlinked.

**Gates**, each failing toward keeping and each reported in the sweep plan with its
reason:

- **No stated expiry is never expiry** — an absent `expires_at` means the provider made
  no claim, not that a claim lapsed, and the key lives in that row and nowhere else,
  because the contract gives no way to enumerate a provider's keys. Dropping such a row
  strands the blob forever.
- **Grace window** (`grace`) — a file whose newer of creation and modification is younger
  than `gcGraceSeconds` (default 3600s / 1h) is kept. `transcript recall` writes the file
  before it records the path on the row, and this is the window that covers it. A file whose dates
  cannot be read keeps as `unknown-age`.
- **Unreadable rows skip the leg** (`rows-unreadable`) — never read as "no file is
  referenced".
- **Whitelist, not blacklist** — only `<base>/<provider>/<key>.jsonl` is a candidate. A
  stray file at the top level, another extension, or a deeper nesting is left alone
  rather than judged by a rule that never considered it. Emptied provider directories are
  left in place too: there is one per provider ever used.

**No reap record, and no restore.** The `ReapRecord` type is directory-shaped and keyed
by the worktree a reap removed, and neither half here has one. Nothing is lost that a
restore could return either: the transcript still lives on the provider until its own
expiry, and `tbd remote recall <key>` fetches it again.

## Remote transcript caches

`remote.transcriptSync` keeps a remote session's conversation in
`~/tbd/remote-transcripts/<provider>/<session>/` (`transcript.jsonl` beside
`state.json`), and a directory outlives the request that created it. `OrphanGC` is its
named reconciler — see
[`docs/specs/2026-09-25-remote-session-transcript-design.md`](specs/2026-09-25-remote-session-transcript-design.md),
"Reclaiming the cache". A successful `remote.delete` or `remote.dismiss` removes the
session's directory at once (`RemoteTranscriptSync.discard`, which also stops a fetch in
flight for that session from writing its page back); that is prompt cleanup, best effort,
and the sweep is the guarantee behind it.

**Under `gcEnabled` alone**, with no soak flag of its own: the cache is a rebuildable copy of
the provider's transcript, so a session un-dismissed or unarchived after its cache was
reclaimed simply refetches.
A dry run plans without touching disk, as every leg does.

A session is tracked while a `remote_session` row for it has `dismissed = 0` or a
`worktree` row for it has a status other than `archived`. A directory is reclaimed
(`REAP remote-transcript-cache`) only when all three hold:

- **No unarchived `worktree` row refers to it** by `providerName` / `providerSessionID`.
  The pairs are read as raw columns, so an unarchived row that fails to decode still
  counts.
- **No undismissed `remote_session` row refers to it.** An undismissed `gone` row still
  counts: the session is still listed.
- **Nothing in it was written within `gcGraceSeconds`** (default 3600s / 1h), the grace
  window every other leg uses — the newest creation or modification date of the directory
  and its entries, against the date seam. The window keeps a sync that raced a dismiss
  from losing its file mid-write.

Row absence alone would not do. Dismissing sets `dismissed = 1` and keeps the row, and
archiving keeps the worktree row, so a sweep that waited for rows to disappear would never
reclaim a dismissed or archived session's cache — which is what a dismiss whose eager
removal failed, or a delete that timed out after the provider acted, leaves behind.
`remote.transcriptSync` refuses a dismissed session, so a pane still open after a dismiss
cannot rebuild its cache.

Directory names are the escaped components `TBDConstants.remoteTranscriptDir` writes, so
the leg compares each row by the path that helper gives it under the same root the walk
reads, never by unescaping a name found on disk. Every doubt keeps: a tracked session
(`tracked-session`), a directory inside the grace window or undatable (`grace`,
`unknown-age`), unreadable
rows (`rows-unreadable`, which skips the leg), and a failed removal (`remove-failed`).
Only `<root>/<provider>/<session>` directories are candidates; stray files and emptied
provider directories are left alone. No reap record is written: nothing here could be
restored that a sync would not rebuild.

## Dev-server running files

A server reports its URLs by writing a running file into the shared directory
`~/.local/state/dev-servers/`, which outlives the worktree and the request that created it
(contract: [`docs/dev-servers.md`](dev-servers.md)). `OrphanGC` is its named reconciler, under
`gcEnabled` alone, with no soak flag. The leg only reads and deletes files; it never signals a
process. A file is deleted (`REAP dev-server-file`) only when its process is gone, by pid and
start time. Four things keep a file:

- **Live** (`KEEP live`) – the process exists, is not a zombie, and its start time matches.
- **Unknown** (`KEEP unknown`) – the process probe failed: the kernel read errored or returned
  no start time. A failed read is not a dead process, so the file is kept whatever its age.
- **Inside the grace** (`KEEP grace`) – the file's modification date is younger than
  `gcGraceSeconds`, or cannot be read.
- **Malformed or newer version** – a file TBD cannot decode has no defined liveness, and another
  tool may own a newer format, so it is not a candidate.

A dry run plans every line without touching disk, as every leg does.

## Launch helper residue

TBD Server launches the daemon as a one-shot launchd job (design:
[`docs/specs/2026-11-22-daemon-launch-helper-design.md`](specs/2026-11-22-daemon-launch-helper-design.md),
"Durable resources and their reconcilers"). Each launch registers a job labelled
`com.github.cheapsteak.tbd.daemon.<uuid>` and creates `~/tbd/helper/launches/<uuid>/`. `--launch`
removes the directory itself and boots out the registration, so three things leave residue: a
`--launch` killed partway leaves both, and a successful launch whose job is still running when its
2-second finish wait ends, or whose bootout that wait cuts off, leaves the registration. Each
installed helper version lives in `~/tbd/helper/<version>/`, and an install killed partway leaves
an `~/tbd/helper/.install-*` temporary beside them. `OrphanGC` is the named reconciler for all of it
(`LaunchHelperCollector`), under `gcEnabled` alone, with no soak flag of its own. The leg runs
right after the notification prune, before the `lsof` gate, because launchd and the process table
answer its questions and no live cwd does. It writes no reap record: a launch or an install
recreates anything it removes. A dry run plans every line and touches neither disk nor launchd.

**The job arm** runs only when the GC was built with a `launchctl` runner. The daemon passes the
real one, bounded at 10 seconds; tests pass a fake or none, so no test reaches real launchd. The arm reads `launchctl list`
once per sweep, and a listing that fails keeps everything (`KEEP launchctl-unavailable`). Only
labels that start with `com.github.cheapsteak.tbd.daemon.` count, so the live tests'
`com.github.cheapsteak.tbd.test.` jobs are never touched. A registration and its directory are each
judged on their own:

- **Registrations** – a running job is kept (`KEEP running`). A job that is not running is kept
  while its launch directory is younger than `gcGraceSeconds` (`KEEP grace`). Otherwise, with an
  older directory or none at all, it is booted out with `launchctl bootout gui/<uid>/<label>`
  (`REAP launch-job`). Booting out a finished job leaves `--serve` and the daemon running, which the
  opt-in live test `LaunchdLiveTests.bootingOutTheFinishedJobLeavesServeAndTheDaemonRunning` checks
  against real launchd.
- **Directories** – a directory whose job is running is kept, and so is one whose modification date
  is younger than `gcGraceSeconds` or cannot be read (`KEEP grace`). One whose bootout failed in
  this sweep waits for the next (`KEEP bootout-failed`), so the sweep never leaves a registration
  without its directory. Any other is removed (`REAP launch-dir`).

**The version arm** treats every directory directly under `~/tbd/helper/` as a version directory,
except `launches`, `.reclaim-*` and the directory named for the build's own helper version, which
it never reclaims (`KEEP current-version`) because with the flag off nothing stamps it; `.install-*` temporaries are judged by the same rule. A
directory is removed only when both of these hold:

- **Unused for 30 days** – its `last-used` stamp, which every `--launch` touches, or the directory's
  own modification date when it has no stamp, is at least 30 days old (`KEEP recent` otherwise). The
  30 days spare the privacy grants of a version that a worktree launches now and then.
- **No process executes from it** – no TBD Server process of this user has an executable path
  inside it (`KEEP in-use`). Only processes whose kernel command name is `TBDServer` count, since
  nothing else can execute from a version directory. A process table that cannot be read, or a TBD
  Server whose executable path cannot be, keeps every old version (`KEEP unknown`). The table is
  read only when some directory is old enough to remove.

A launch and the removal cannot overlap. A launch holds `~/tbd/helper/versions.lock` shared for its
whole run. The arm takes it exclusively without blocking, creating it at mode `0600` when absent, and
skips the rest of the arm when a launch holds it (`KEEP launch-in-progress`). Under the lock it reads
each candidate's stamp and the process table again and keeps any that now look in use. It renames
the rest to `~/tbd/helper/.reclaim-<uuid>` (`REAP helper-version`), releases the lock, and only then
removes the renamed directories. Before it removes each one, it unregisters the bundle an install
registered at the version's old path, `~/tbd/helper/<version>/TBD Server.app`, with
`lsregister -u`, so no LaunchServices record outlives the version. The daemon passes the GC an
`lsregister` runner bounded at 10 seconds; tests pass a fake or none, so no test reaches the real
one. A failed unregister is logged and the
directory goes anyway, since a stale record is harmless. An `.install-*` temporary was never
registered and is not unregistered. A `.reclaim-*` directory present when the arm starts is a killed
pass's leftover and is removed (`REAP reclaim-leftover`). `versions.lock` itself is never removed, so
no lock is ever taken on an unlinked file.

**`--serve` processes need no reconciler**, because an orphan cannot arise: a `--serve` lives only
while some other process in its coalition lives, and that process depends on it. The orphan-process
leg keeps `TBDServer` by name, beside `TBDDaemon` and `TBDApp`: a `--serve` runs at `ppid=1` in the
cwd its launch started in, which can be a worktree archived since.

## Cadence and the `gcEnabled` gate

`gcEnabled` (config-table boolean, **default on**) is the single master switch — it
gates the hourly sweep **and** event-driven scratchpad cleanup. When off, a non-dry-run
sweep does nothing at all — not even the `lsof` pass. Toggle it in Settings → Cleanup
("Automatically clean up orphaned agent worktrees") or via the `config.setGCEnabled`
RPC. The opt-in collector toggles listed under that switch are disabled while it is off,
since the daemon reads each of them on top of it.

### Why default-on, despite the default-off house rule

CLAUDE.md's "large or risky new behavior ships behind a default-off flag" rule names
exactly this shape (background timer, deletes persisted state), and the
`auto_hibernate_enabled` precedent (shipped on, force-disabled in v50) is the cautionary
tale. This feature is judged exempt, deliberately, per the design spec's brainstorm
decision (`docs/superpowers/specs/2026-07-10-orphan-gc-design.md` §Config):

- **Deletion here is not lossy by construction.** Nothing is deleted without a
  snapshot ref written *and verified* in the shared repo first; branches are never
  deleted; every reap is restorable from History/CLI for `gcSnapshotRetentionDays`.
  The un-gated failure mode of auto-hibernate (losing live session state) has no
  analog: the worst outcome of a wrong reap is one click to restore.
- **Orphan-only, never idle.** Every gate must *prove* the owner is gone (linkage,
  lock, live-cwd, grace) and every gate/error direction fails toward keeping — each
  direction carries a dedicated test, including the both-branch `gcEnabled` tests the
  house rule requires.
- **Default-off would un-ship the feature.** The entire point is unattended cleanup of
  worktrees nothing else GCs; the population it protects against grows silently
  (81-worktree incident). A soak already happened live during development: the first
  boot sweep reaped 11 real orphaned agent worktrees on the dev machine, all
  restorable, gates verifiably keeping every busy worktree.

The sweep itself runs:
- **Once immediately at daemon boot** (cold-start recovery), then
- **Every hour** thereafter, for as long as the daemon runs.

For an ad-hoc look without waiting for the clock, use `tbd gc sweep --dry-run` — it
computes and prints the identical plan without touching disk or the DB, regardless of
`gcEnabled` or `gc_profile_dirs_enabled`. One under-report to know about: a companion
scratchpad reap for an agent worktree that's only *planned* (not actually reaped) in a
dry run isn't planned either, since it's only computed once the agent worktree itself
has actually been removed — a real (non-dry) sweep will report more scratchpad reaps
than the preceding dry run predicted.

## Config knobs

- **`gcEnabled`** – default `true`; the Settings → Cleanup master toggle and the
  `config.setGCEnabled` RPC.
- **`gcProfileDirsEnabled`** – default `false`; `tbd gc profile-dirs [on|off]`, the
  Settings → Cleanup toggle "Reclaim orphaned profile config dirs", and the
  `config.setGCProfileDirsEnabled` RPC.
- **`gcOrphanProcessesEnabled`** – default `false`; `tbd gc orphan-processes [on|off]`,
  the Settings → Cleanup toggle "Reclaim orphaned processes", and the
  `config.setGCOrphanProcessesEnabled` RPC.
- **`~/tbd/gc-keep-processes`** – the orphan-process sweep's keep-list, one
  command-line pattern per line. The shipped defaults apply until
  `tbd gc keep-list customize` (or the Settings → Cleanup row) writes the file;
  after that the file replaces them. TBD never rewrites it. A file that cannot
  be read skips the orphan-process phase rather than falling back to defaults.
- **`gcRetainedTranscriptsEnabled`** – default `false`;
  `tbd gc retained-transcripts [on|off]`, the Settings → Cleanup toggle "Reclaim
  unreferenced retained transcripts", and the `config.setGCRetainedTranscriptsEnabled`
  RPC.
- **`gcHangStacksEnabled`** – default `false`; `tbd gc hang-stacks [on|off]`, the
  Settings → Cleanup toggle "Reclaim old hang-stack diagnostics", and the
  `config.setGCHangStacksEnabled` RPC. It also arms the app's write-time cap.
- **`gcGraceSeconds`** – default `3600` (1h); config table only, no UI.
- **`gcSnapshotRetentionDays`** – default `30`; config table only, no UI.

Each `tbd gc <collector>` subcommand prints its current value when given no argument,
e.g. `Orphan-process GC: off (default off)`, so the CLI and the Settings toggle can be
checked against each other. The four opt-in collectors only act while `gcEnabled` is on.

Deliberately **not** configurable, as safety invariants rather than knobs: whether a
dirty worktree gets snapshotted before delete (always), the detection gates
themselves, and sweep cadence.

## History (Reclaimed section)

Archived-worktrees view gets a collapsed-by-default "Reclaimed" disclosure section at
the bottom, rendered only when the repo has reap records. Header reads e.g. *"RECLAIMED
(12 · 9.4 GB)"* — the count/size covers **unrestored** records only. Rows:

- **Agent-worktree rows** — one per record, muted/distinct styling from real archived
  worktrees (no session-count or revive affordances). Shows path, branch, apparent
  size, whether a snapshot exists. Restored rows are dimmed and show "Restored
  `<date>`" instead of a Restore button.
- **Scratchpad rows** — rolled up into a single aggregate row per repo (e.g. "23
  scratchpads cleaned · 31 GB") — no restore action, so no per-row listing.

Restore is available for `agentWorktree` records only.

## CLI

```sh
tbd gc list [--repo <path>] [--json]   # list reap records (id, kind, path, size, snapshot state, restored, quarantine path)
tbd gc restore <uuid>                  # restore a reaped agent worktree
tbd gc sweep [--dry-run]               # run a sweep now; --dry-run prints the plan, mutates nothing
tbd gc profile-dirs [on|off]           # gate the profile-config-dir collector (ships off); no argument prints the current value
tbd gc orphan-processes [on|off]       # gate the orphaned-process collector (ships off); no argument prints the current value
tbd gc retained-transcripts [on|off]   # gate the retained-transcript collector (ships off); no argument prints the current value
tbd gc hang-stacks [on|off]            # gate the hang-stack reclaimer (ships off); no argument prints the current value
tbd gc keep-list                       # print the orphan-process keep-list in effect: its path, shipped defaults or your file, and each pattern
tbd gc keep-list customize             # write the shipped defaults to ~/tbd/gc-keep-processes for editing (never overwrites)
```

## Non-goals (from the design spec)

| Out of scope | Why |
|---|---|
| Idle-based reaping of anything | Stays in dev scripts (`docs/reclaim-build.md`) — needs a time-judgment policy this feature deliberately avoids |
| Deleting branches | Human / `clean_gone` concern |
| Reaping installs (`node_modules`/`.venv`/`.terraform`) or `.build` inside living TBD worktrees | Never orphaned, only idle |
| GC of non-attributable scratchpads or other Claude Code global state | No linkage to a known TBD/agent-worktree path |
| Provenance capture via Claude Code hooks (`WorktreeCreate`/`SubagentStop`) | Possible future refinement for authoritative run-ended signals; not needed for orphan detection today |

## Logging

`os.Logger` subsystem `com.tbd.daemon`, category `gc` — `.debug` for per-candidate gate
traces, `.info` for reaps/restores, with explicit `privacy:` on dynamic
interpolations. Stream live:
```sh
log stream --level debug --predicate 'subsystem == "com.tbd.daemon" AND category == "gc"'
```
