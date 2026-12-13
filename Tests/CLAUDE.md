# Tests

## Shared-box hazards

Reproducing a flake means inducing load, and this box runs several agent
worktrees at once. Every entry below was paid for during the test-hardening
program. They are one family, not four anecdotes — the next variant will be a
fifth way to kill or mismeasure something you did not mean to.

### The kill hazards

**One rule covers all of them: kill by captured PID or by your own process
tree (`pkill -P $$`). Never by name pattern, never by process group.**

- **`kill $(jobs -p)`** — job control is OFF in the non-interactive tool shell,
  so `jobs -p` returns nothing, `kill` reaps nothing, and every backgrounded
  `&` child orphans to launchd and runs forever. (Once leaked 22 `yes`
  processes at ~850% CPU for a week.)
- **`trap 'kill 0' EXIT`** — signals the whole process group, which includes
  your own tool shell. This file used to recommend it; it does not any more.
  It cost this program a stress run, and two slices had it in their plans.
- **`pkill -f <pattern>`** — matches **across worktrees**. Every worktree
  builds identically-named bundles, so `pkill -f TBDPackageTests` kills a
  sibling agent's test run. Cost: ~70 minutes of someone else's work.
- **Orphaned subagent subtrees** — stopping a parent *orphans* its children
  rather than killing them, and the orphans keep obeying the rules that were
  in force when they were spawned. An agent audited its own load, stopped the
  subagent it knew about, verified `pgrep` was clean, and still contaminated
  the box.

That last one generalizes into three habits worth more than the rule itself:

1. When a coordination rule lands, enumerate what is actually **running** —
   processes, not your mental model of your agents.
2. A stop is not a guarantee the subtree is gone. **Re-check after stopping.**
3. Judge by **capability, not current behaviour**. An idle child that can fire
   a build is a load generator that happens to be between jobs — `pgrep` came
   back clean only because the children were momentarily between builds.

For a long-lived helper, prefer the Bash tool's `run_in_background` option,
which the harness tracks and reaps. The `jobs -p` shape is also blocked
mechanically at PreToolUse time by the `background-jobs` rule in
`.claude/hooks/guardrails`.

### The same class, without a signal: the machine lying in your vocabulary

A shared box also breaks builds in ways that read as broken code.

- **Disk at 100%** surfaces as `generate-dSYM command failed` and `link
  command failed` — errors that look exactly like a bad diff. **If a build or
  link dies strangely, check `df` before debugging the diff.**
- **Load average in the hundreds** turns clock-driven suites red on their
  arming handshake, and CI-contention reds look like real assertion failures.

Same family as the kill hazards and as the instrument-calibration failures
below: the machine failing in the vocabulary of your own code. When your slice
merges and you stand down, delete your own `.build` — and reclaim only your
own, never a sibling's, because a rebuild costs them ~2 minutes and silently
invalidates any measurement they are midway through.

## Running the suite — `scripts/test.sh`, never bare `swift test`

Every invocation in this file, in `test.yml` and in the pre-push hook goes
through `scripts/test.sh`, which forwards its arguments to `swift test` behind a
scratch `TBD_HOME` / `TBD_SOCKET_PATH` / `TBD_CLAUDE_HOST_HOME` /
`TBD_TEST_CODEX_HOME` / `DEV_SERVERS_DIR`, plus a `TBD_TEST_SCRATCH_ROOT`
naming that scratch dir itself — the one the EXIT trap deletes — for the few
fixtures that must mint a short socket-bearing root of their own and need it
reclaimed even on a killed run. Bare `swift test` writes into the developer's
real `~/tbd`, `~/.claude` and `~/.codex` — 18k orphan profile dirs and ~2.9k
fake worktrees accumulated that way before anyone noticed. `DEV_SERVERS_DIR`
keeps tests out of the shared dev-server running-file directory, which other
tools on the machine read. Read `swift test …` below as `scripts/test.sh …`.

**One of the things a run leaves behind is a process, and no amount of path
fencing touches it.** A `TBDHolder` outlives the test process that spawned it
*by design* — it calls `setsid()` and ignores `SIGHUP` so it can survive the
daemon's death (`Sources/TBDHolder/Holder.swift`), which means it survives a
dead test process just as well, re-parents to launchd, and keeps its job
running. Nothing in the product reclaims a fixture's holder: `OrphanGC`'s
rowless-holder collector enumerates the real `~/tbd/holders`, and
`AgentReaper`'s holder leg works from `terminal` rows an in-memory fixture
database never had. One measured instance ran for 24 hours with its job still
looping. Three layers cover the three ways one can be left behind, and each
covers exactly one:

- **A teardown that runs** kills what its rows name, then sweeps the pids it
  remembers — refusing any whose kernel start time no longer matches the one
  recorded at spawn. That identity check is what makes remembering a pid safe:
  a pid is free the instant its corpse is collected, and on this box the next
  process to take it is somebody else's. It is the same answer `AgentReaper`
  gives to the same question.
- **A run that dies without reaching a teardown** leaves its rendezvous sockets
  behind, and `cleanup` kills whoever `lsof` says owns each one before the
  `rm -rf`. **By resource, never by pattern**: the socket path is unique to the
  run, while a `pkill` on the holder's name would end live production holders
  and other agents' sessions on the same machine. Note the ordering this
  implies — a teardown that ran and removed its scratch root has taken the
  socket with it, which is precisely why the layer above exists.
- **A wrapper that is SIGKILLed**, where not even the EXIT trap runs, is
  reclaimed by the *next* run: `reclaim_abandoned_run_roots` gives every sibling
  `/tmp/tbd-test-home.*` that is both older than a day and has no live owner the
  same holder sweep, then removes it. Every run being a sweep is what makes the
  machine heal as soon as anybody tests again, with no timer and no daemon. It
  is the named reconciler for fixture holders in the sense
  `docs/specs/2026-08-15-named-reconciler-doctrine-design.md` means it.

  **Age is not the whole discriminator, and the missing half is the dangerous
  one.** No run lasts a day, so age says nobody is coming back — but a run that
  WEDGES stops writing, so its root ages exactly like an abandoned one while its
  holder and its `TBD_HOME` are still in use. So every run claims its own root
  on the way in, writing its pid and that pid's kernel start time into
  `<root>/.run-owner`, and the reconciler skips any root whose claim still
  checks out. Same identity check as everywhere else here: a pid alone
  would be a number the kernel is free to reissue. A root with no claim in it
  predates the mechanism and is reclaimed on age — the one arm that is
  deliberately not keep-biased, because immortal roots are the leak.

Those variables only fence code that *asks* where its store is. The wrapper
also sets `HOME` and `CFFIXED_USER_HOME` at a **separate** scratch home whose
`tbd`, `.claude` and `.codex` entries are pre-created mode `000`. That covers
the code that assembles a path out of the home directory instead of asking: it
gets `EACCES` at the call site, inside the failing test, with the offending
path in the error.

**So if a test fails with "You don't have permission to save the file …" on a
path ending in `/tbd/…`, `/.claude/…` or `/.codex/…`, read it as: this code
hand-built a home path instead of going through `TBDConstants` (for TBD's own
dirs and, via `claudeHostHome`, the host Claude store) or `CodexHomeManager`
(for the Codex store).** On a developer box the same line writes into the real
store. Fix the resolution; never relax the decoy.

That scratch home is itself checked before anything is chmod'd: it must be a
real directory (never a symlink) owned by the calling uid, and it lives under
`$TMPDIR`, which darwin makes per-user. Under `/tmp` — mode 1777 — anyone could
pre-create the path as a symlink, and `mkdir -p` through a symlink-to-a-directory
succeeds silently while `chmod` resolves straight through it; pointed at `$HOME`
that turned the decoy loop into `chmod 000` on the developer's real `~/tbd` and
`~/.claude`. The decoys are re-checked *after* the run too, since code inside it
owns them and can chmod them back.

Two things the fence does *not* cover, so the existing disciplines stay
load-bearing: `UserDefaults` and the Keychain, which breaks rather than
redirects under `CFFIXED_USER_HOME` — Keychain-touching code must be reached
through an injection seam such as `ClaudeCredentialsKeychainDeleting`.

`cfprefsd` resolves preferences over XPC, so a suite's backing plist is written
to the **real** `~/Library/Preferences` whatever the wrapper exports, and
`removePersistentDomain(forName:)` leaves it there as a 42-byte husk. No
in-process teardown fixes that: six unlink orderings were measured, ten trials
each, and all 60 files reappeared after the process exited (whether CF's
exit-time sync or `cfprefsd` writes them back was not established). So mint
every suite through `TestDefaultsSuite` / `withTestDefaults`
(`Tests/TestSupport/UserDefaultsTestSupport.swift`), which names it
`TBDTests.suites/<label>.<uuid>`; the `/` puts every file in one container that
`scripts/test.sh` removes once the process is gone. With detection on it then
watches the path briefly, because a sweeper started the instant the process
exited still lost 1 in 10 to a trailing write; without detection a late write
is left for the next run's pre-run reclaim. To check for leftovers, stat that one path or list the
container — never enumerate `~/Library/Preferences`, which can hold hundreds of
thousands of entries.

Account-database home lookups
(`getpwuid`/`getpwnam`/`getpwent`, `NSHomeDirectoryForUser(_:)`,
`FileManager.homeDirectory(forUser:)`) and hardcoded `/Users/<name>/` paths
escape both variables outright and are rejected mechanically by the
`no_passwd_home_lookup` and `no_hardcoded_users_path` SwiftLint rules — the
second covers `Tests/TBDSharedTests`, `Tests/TBDKernelTests` and
`Tests/TBDAppTests` as well, matches the dash-encoded `-Users-<name>-` form
Claude Code scratchpad paths use, and fires in comments too, because a real
username in a doc comment is a leak in a public repo even though it cannot open
a file. Use `me` / `acme` / `x` / `test`
in examples.

Neither of those is the shape the leaks actually took, so a third rule covers
it. Every one of them went through the ordinary, fence-*honouring*
`homeDirectoryForCurrentUser` / `NSHomeDirectory()` and then appended `tbd`,
`.claude` or `.codex` — which resolves to the real store because it never
consults `TBD_HOME` / `TBD_CLAUDE_HOST_HOME` / `TBD_TEST_CODEX_HOME` at all.
`no_home_relative_store_path` fires on a home lookup followed within 80
characters by one of those three as a whole path component, which is narrow
enough to leave the ~20 legitimate home lookups (tilde-abbreviation for
display, `~/Library` fallbacks, defaulted injection seams, `~/.ssh/tbd-agent.sock`)
untouched. Three sites carry a reasoned inline suppression: `KernelPaths.swift`
is excluded outright as the file that *defines* the resolvers, with
`Constants.swift`, whose `TBDConstants` forwards to them, beside it, and
`CodexHomeManager`, `ModelProfileKeychain.legacyStorageDir` and the frozen v-24
conductors migration name a real path deliberately. Its limit is worth knowing
before trusting it: the home value has to be visible near the append, so a path
built from a `home` that arrived as a parameter matches nothing. It narrows the
shape rather than closing it.

The wrapper's detection layer, a before/after fingerprint of five real roots,
is on when `$CI` is set and off otherwise; `--fingerprint` opts in locally and
`--no-fingerprint` forces it off. The default follows the argument rather than
contradicting it: a live daemon and sibling worktrees write to `~/tbd`
legitimately for the whole duration of a local run, and any concurrent agent
session starting in a new directory mints a fresh
`~/.claude/projects/<cwd-hash>`. It is a backstop, not the primary guard: it
compares directory *listings*, so a leak that writes to a fixed path — or one
that cleans up after itself in a `defer` — is invisible to it, while the
tripwire fails on the permission check every run regardless.
The fifth root, `~/Library/Preferences`, has no fence half. What guards it is
the SwiftLint rule `no_raw_userdefaults_suite`, which keeps every suite on the
helper, and the helper's own test asserting that the backing file lands at the
exact path inside `TBDTests.suites`; the fingerprint's count of plists in that
container is the run-level backstop, and the container is reclaimed before and
after every run whether or not detection is on. Full rationale is in the
wrapper's header.

The wrapper's own guards are regression-tested by `scripts/test.test.sh`. CI
runs it in `Lint macOS self-tests` when a pull request or a push to `main`
changes one of that job's inputs, and nightly. It drives the symlink and
ownership refusals on the fake home, the post-run mode-000 recheck, the
fingerprint's seven arms (five roots, two of which are read twice), the
preferences reclaim, its three refusals and its post-run settle, the holder
sweep and the abandoned-run-root reconciler, and the shared-lock pin against
fixture directories with a stub `swift`, so it takes ~11 s, builds nothing,
and touches no real store. **Every case there is mutation-checked** — the
assertion is shown going red against a deliberately weakened copy of the
script. If you change a guard, change its case; if you add one, add a case.
The guards were proven once by hand when they landed, and that is not a
regression test.

## Test tiers

Three tiers, defined by what a test may touch: tier 1 (deterministic,
in-process state only — no real sleeps, subprocesses, network, or `~/tbd`),
tier 2 (in-process integration — real concurrency, real filesystem, real git
subprocesses, deadlines only via bounded waits), tier 3 (live-external — real
`TBDHolder` processes, real `ps`, spawned processes, the kernel's process
table, the replay firehose). Full taxonomy:
`docs/specs/2026-07-24-test-hardening-design.md` §3.

Tier 3 suites live in `Tests/TBDDaemonLiveTests/`. A suite belongs there if
and only if its runtime depends on an external process it does not fully
control — it spawns a real holder, shells out to `ps`, spawns a child
racing a deadline, or drives the replay firehose — or it checks the quiet
pass's own process. CI runs that target serially on an otherwise-idle
machine, in a separate step from the fast parallel pass.

One suite qualifies by the second clause:
`Tests/TBDDaemonLiveTests/HostSIGPIPECheckLiveTests.swift`. It is tier 1 (it
reads one signal disposition and spawns nothing), and it sits in this target
because the quiet pass runs this target alone, in a process of its own: a
check of that process's SIGPIPE handler can run nowhere else. Leave it here.

That step passes `--no-parallel` explicitly. Omitting `--parallel` is **not**
equivalent: SwiftPM's `--parallel` governs XCTest's process-level sharding,
while Swift Testing parallelizes suites in-process regardless. Measured here,
the difference is all 17 live suites starting simultaneously versus running
one at a time.

The failure asymmetry is the thing reviewers get wrong: leaving a heavy suite
in the parallel pass is merely the status quo, but moving a fast
deterministic suite into the serial pass taxes every PR forever. When in
doubt, leave it in the parallel pass.

## Opt-in harnesses — `TBD_HARNESSES`

Some suites exist for a person to run by hand: render harnesses that write
PNGs to look at, benchmarks that print timings, oracle runs over a real
session. Each is inert unless an environment variable asks for it, but an
inert test still compiles into `TBDAppTests` on every run and still takes a
turn in the pass. So these files compile only under the `TBD_HARNESSES`
compilation condition:

```sh
scripts/test.sh -Xswiftc -DTBD_HARNESSES --filter <Suite>
```

`-Xswiftc` reaches every target, so the first such run rebuilds the package.
Run it with `TBD_REMOTE_VERIFY` unset: the remote valve verifies on CI, which
builds without the condition, so a green verdict from it says nothing about a
harness.
The condition only makes a harness exist; most also keep their own variable,
so compiling them all does not start any of them. Each file's header names its
variable and gives the full command:

- **`TableTranscriptHarness`** – `TBD_TABLE_HARNESS=1`; set
  `TBD_COMPARE_THIS_SESSION` to a session JSONL to run the real-session tests
  over it. Its headless pane tests, which do run in CI, are
  `TableTranscriptPaneTests`, and the two share `TableTranscriptScene`.
- **`TranscriptEagerMeasureBench`** – `TBD_PERF_BENCH=1`.
- **`ComposerRenderHarness`** – `TBD_COMPOSER_SHOTS_DIR=<dir>`.
- **`SidebarRenderHarness`** – `TBD_SIDEBAR_SHOTS_DIR=<dir>`.
- **`WorkbenchSnapshotTests`** – no variable. A normal run renders one
  configuration as a smoke test, and the condition adds the rest of the size
  and appearance matrix.

Nothing in CI builds with the condition, so a refactor can break a harness
without anything going red. Whoever next enables one fixes it. A new
harness that only a person reads belongs behind the same condition; a test
whose assertions guard behaviour does not, however slow it is.

## Population is the scheduler, and it is a moving target

Swift Testing runs every non-serialized test in **one process with no
concurrency cap**, and all targets compile into that process. So per-test
scheduling latency scales with the *total* population, not with the suite you
are looking at. Mined CI runs put p50 per-test reported duration at ~1/3 of
total wall time on green runs as well as red — a trivial test "takes" 16–29 s
because it is mostly suspended waiting for a turn. Population went 3013 → 4536
in three weeks. Two consequences, both load-bearing.

**The fast pass is four sequential steps in one job.** `test.yml` runs
`--filter '^TBDDaemonTests\.[A-O]'` (1a), then that filter's complement within
the daemon target (1b), then `--filter '^TBDAppTests\.[A-P]'` (2a), then
`--skip '^(TBDDaemonTests\.|TBDDaemonLiveTests\.|TBDAppTests\.[A-P])'` (2b),
all sharing one build. Pass 1 means 1a and 1b, and pass 2 means 2a and 2b.
Halving the in-flight population halves the tail: measured under induced load
with arms interleaved, means over 5 iterations, p90 26.4 s → 14.6 s and p50
8.8 s → 7.6 s, for **+26 s** of wall time (56 s → 82 s — the second invocation
re-pays SPM's no-op build check and process startup). Quote that figure, not the
+6 s a single iteration showed; it did not survive the other four. Each further
split pays that startup cost again and buys the same halving on the pass where
the tail lives. **Where pass 1's cut goes is
measured, not guessed:** cut at `[A-L]` the two halves executed 1918 and 3703,
which is a third and two thirds rather than a halving, so the cut moved to
`[A-O]`. A local count of `@Test` attributed to the top-level suite that
declares it predicted 1919 for that same cut, so use it — it is accurate to
within a test — and re-cut from the counts CI prints whenever the halves drift
apart again. This is not
the "sharding across runners" that
`docs/specs/2026-07-24-test-hardening-design.md` §1 rejected and §2 lists as a
non-goal — that was about extra *jobs* paying the 5-concurrent-macOS-job cap and
a second ~2 min build. **Steps 1b and 2b are complements, not enumerations, and
that is deliberate.** `--filter` lists would have reintroduced the hazard
the spec's §3 names when it calls the target boundary "compiler-enforced, cannot
silently zero-match like a `--filter` regex": `swift test --filter` exits GREEN
on zero matches, so a new `TBDFooTests` named in no list would run in
**no** pass with nothing going red — and the floors could not catch that,
because adding a target reduces no existing step's count. Written as
complements, 1b absorbs any daemon suite that falls outside `[A-O]` (including
one renamed to start with a digit), and 2b, one `--skip` regex, absorbs any new
target and any app suite outside `[A-P]`, so the five passes partition the
package by construction. A suite-less app test runs in 2b unless its function
name starts with an uppercase A–P: its ID is `TBDAppTests.Name()`, which 2a's
filter also matches. Swift function names are normally lowercase, so in
practice those tests run in 2b. The per-step floors have a
narrower job: catching a target that *is* named in one of these regexes
collapsing or being renamed, where the regex would zero-match or over-skip its
way to a green run of nothing. Keep them updated.

**Pass 2 is split by main-thread time, because the main thread binds it.** Its
`@MainActor` tests run one at a time (see the main-thread stall below), so a
test's reported time is mostly the main-actor work queued ahead of it. Measured
on five green runs with pass 2 as one step, its slowest test reported 67.2–94.5
s. The spread follows the runner: one runner finished pass 1a in 52 s and still
put 94.5 s on pass 2's slowest test. The trigger to split is a green maximum
near 102 s, which is `saturatedPass`'s 120 s less the ~18 s margin below. 94.5
s is within about 8 s of it, and pass 2's timing tests flake in that tail; one
failed after 94.2 s. A split does not reduce the main-thread work, and it adds
an invocation's startup, about 26 s. What it buys is a shorter tail, because a
test queues behind only its own half's main-actor work. So the cut halves
main-thread time, not test count. Through `P`, TBDAppTests holds 51.6% and
53.6% of pass 2's main-thread samples in two whole-pass profiles, and 52% of
its own tests. Measured on one green run with the split, 2a executed 2,501
tests and 2b 4,739, because 2b also holds the targets that do little on the
main thread. The slowest test reported 41.0 s in 2a (p99 40.9 s) and 37.5 s in
2b (p99 36.0 s), against 67.2–94.5 s with one step. The two steps took 61 s and
57 s, 118 s together, against 87–123 s for the single step on recent runs of
`main`, so on that run the split cost no measurable job time: halving the
main-thread queue saved about what the extra startup costs. That is one run.
When the halves' tails drift apart, re-cut from a whole-pass profile, not from
test counts.

**Wall-clock handshake deadlines are hang-catchers sized against the population
of the day.** `ciSafeDeadline` (the deadline of the daemon tests' `waitFor`),
the `timeout` of `EventDrivenTestClock`'s arming waits
(`Tests/TestSupport/EventDrivenTestClock.swift`) and `.clockDriven`'s limit
(`Tests/TestSupport/ClockTestSupport.swift`) bound a hang; they assert nothing
and cost passing runs nothing. They are the first things to re-derive when the
population moves materially — that is what turned the `ControlModeInputHealth`,
`ControlModeInputRouter` and "Archived search debounce" reds into a ~42% red
rate on `main` with **zero** logic assertions failing.

**Derive the three together, and know the invariant.** They are
`ciSafeDeadline` 120 s (`TestDeadlines.saturatedPass`), the arming waits 45 s,
`.clockDriven` `.timeLimit(.minutes(5))` = 300 s. The suite limit and the two
wait deadlines race each other for real wherever a `.clockDriven` suite also
consumes `ciSafeDeadline`, as `HibernationCoordinatorTests` and
`PRStatusManagerBindingTests` do. Every `waitFor` call site is unguarded —
`waitFor` is `@discardableResult` and non-throwing on timeout, so the test
continues and chained waits are real (the `try` covers only the inner
`Task.sleep`).

The rule is **not** "all N chained waits must fit inside the suite limit". That
was never satisfiable — a test with a chain of 6 waits, 6 × 30 s, already blew
the old one-minute limit. The rule is:

> The suite limit must afford the **first** full deadline plus the rest of an
> ordinary test. The first timeout's `Issue.record` fires immediately and
> carries the named diagnostic, so it always survives even if the limit later
> truncates the test. Chains beyond the first belong to a test that is already
> failing; truncating those is acceptable and deliberate.

Checked against 300 s: one `waitFor` + one arming wait = 165 s ✓; two
`waitFor` = 240 s ✓; two arming waits = 90 s ✓ (this is the "a test that
waits twice must afford both waits" property the old pairing was reasoned
from); one gate held to `TestGate.deadline` (150 s) leaves 150 s for the rest
of the test ✓.

**Past that pair the margin is thin — 300 s is not roomy, and the real numbers
are worth knowing before someone reaches for a raise.**
**Count each arming wait as one 45 s guard, and count `advanceUntil` as one
too.** `advanceUntil` applies its `timeout` to every arming wait it makes, but
the first one that times out throws, so a single call can pay at most one guard.

**A single advance is the wrong instrument for a poll-and-re-arm loop, and the
failure it produces is a hang, not a red.** `requireAdvanceWhenArmed` proves a
sleeper was armed when it advanced; it cannot prove the loop *observes* the
state the test just created on the probe that follows. Where the code under test
probes external state and re-arms if it is not there yet, one advance stakes the
run on one probe, and a probe that reads "keep waiting" re-arms a sleep nothing
will ever advance again. A broken-pipe repair test wedged
in CI that way for a full 240 s limit — one write, `repairing` still set —
and had already done so once before, on a diff that touched only
`Sources/TBDCLI`. Drive those with `EventDrivenTestClock.advanceUntil`, which
steps the loop one armed sleeper at a time until its condition holds (see "The
event-driven clock" below). Keep explicit single advances, or an explicit ladder
of `requireAdvanceWhenArmed` closed by a `requireSleeperArmed`, where the
*number* of advances is the property under test.

On that basis, the deepest chains in the tree are the poller tests, and their
paper tallies leave little room under the ceiling:

- `GatedIntervalSleepTests.returnsAfterExpectedPollCount` — 3
  `requireAdvanceWhenArmed` + 2 `requireSleeperArmed` + 1 `FireRecorder.next()`
  = **6** guards, 270 s, 30 s under the 300 s limit — one more guard, or any
  `ciSafeDeadline` wait, would carry it past.
- `GatedIntervalSleepTests.boundaryIsExact` (3 + 1 + 1) — **5** guards,
  225 s.

Paper is the operative word, and the arithmetic that matters is different:
**at most one guard can elapse in any single run of these.** Both chains
are on `EventDrivenTestClock`'s **strict** waits, where a missed arming throws
before anything advances, so the chain stops at the first bad step and nothing
after it runs. The one non-throwing guard in each chain — `FireRecorder.next()`,
which records and continues — sits *last*, with no wait behind it to inherit the
run. So the real worst case is one 45 s guard, and the 270 s tally describes a
run that cannot happen — the 30 s of room under the limit is not what keeps it
safe. That is a property of these chains' *shape*, not of strictness alone:
put a `next()` mid-chain and its 45 s becomes payable on top of whatever
follows. And counting each `ciSafeDeadline` wait at 120 s plus each clock wait
at 45 s, any test with three `waitFor`s has a worst case above 300 s. Every such
test is still consistent with the invariant, because only an already-failing
test walks a full chain of timeouts and the first diagnostic is already recorded
by then.

**The remedy if they start tripping is to shorten the chain, not to raise the
limit.** The limit is derived from `TestDeadlines.saturatedPass` through the
invariant above and moves only when that constant does; a chain that trips it
is shortened, never answered by raising the limit. "Keep advance chains short —
single digits" below is already the rule, and a 5-deep chain sits at its edge;
inject pacing values and cross the threshold in 2–3 advances. Raising 300 s
buys room only for tests that are already failing, and taxes every genuinely
wedged test with a longer wait before it gets attributed.

**All three are sized for the fast parallel pass, so tier 3 opts out.** The
quiet pass (`--no-parallel`, idle machine) never sees the saturation that forced
`.clockDriven` up, and a tier-3 suite whose time limit is its *regression
detector* rather than a hang guard is actively harmed by the raise — it disarms
a mutation-verified proof with nothing going red. Those pin their own
`.timeLimit(.minutes(1))`: `SubprocessTimeoutStarvationTests` (a `sleep 90`
child must outlive the limit), `GitManagerTimeoutTests` and
`SubprocessTimeoutTests` (a regressed EOF-waiting drain must outlive it). Don't
"tidy" them back to `.clockDriven`; the residual — that a 45 s arming guard makes
two chained waits exceed 60 s — is acceptable only because none
of those suites chains two and a healthy handshake there returns in
milliseconds. The 45 s guard is also what keeps `GitManagerTimeoutTests`
attributable: a guard that fires at 45 s reports a named `NoSleeperArmed` before
the 60 s limit cuts the test off unattributed, and raising it to
`TestDeadlines.saturatedPass` would put the diagnostic past the limit.

**No bounded wait in a fast-pass target carries a literal deadline, and no
fast-pass suite carries a hand-written `.timeLimit`.** A wait takes its deadline
from `TestDeadlines` (`saturatedPass` as a `Duration`, `saturatedPassSeconds` as
a `TimeInterval`), and a suite or test hang guard takes `.fastPassBounded` —
which `.clockDriven` is an alias of, so there is one dial. The SwiftLint rule
`no_literal_time_limit_in_fast_pass` enforces the `.timeLimit` half in every
Swift file under `Tests/` except the tier-3 target `Tests/TBDDaemonLiveTests/`,
whose suites pin their own limit as described above, and
`Tests/TestSupport/ClockTestSupport.swift`, which defines the shared trait.
The evidence is what the passes' own numbers say about a small number.
Measured on five **green**
CI runs with pass 2 as one step: fast pass 2 (everything outside the two daemon
targets, ~7200 tests) reported a slowest test of 67.2–94.5 s, with p90
55–79 s and p99 66–93 s, and runner noise alone moves its tail by about twenty
seconds. Fast pass 1a (`^TBDDaemonTests\.[A-O]`, ~3200 tests) reported a
slowest test of 51.7–74.2 s, and fast pass 1b (~3900 tests) 22.5–34.2 s.
Measured on one green run with pass 2 split, 2a (`^TBDAppTests\.[A-P]`, 2,501
tests) reported p90 34.1 s, p99 40.9 s and a slowest test of 41.0 s, and 2b
(4,739 tests) p90 29.4 s, p99 36.0 s and 37.5 s. On a slow runner, in a run
that went red on two unrelated flakes, the slowest tests reported 86.5 s in 1a
(p99 74.7 s), 38.5 s in 1b, 43.5 s in 2a and 35.7 s in 2b, so pass 1a's range
on recent runs is 51.7–86.5 s. Reported duration is almost
entirely time suspended behind other runnable tests. In pass 1 it also
includes the time a test waits for its body to start at all, which no bound
inside the body pays, so pass 1's figures bound a wait only loosely. Pass 2 as
one step set the tail `saturatedPass` is sized against (the derivation is at
`ciSafeDeadline`). A 2–30 s hand-rolled wait therefore sits well below the
healthy latency of the very hop it is guarding, and a one-minute suite limit
sits inside pass 1a's range of slowest tests and below the p99 of pass 2 as
one step on every run measured. Both fire on healthy runs, and both did. Three
exceptions, and only these: a **negative-assertion window** ("nothing fires
within X") is the assertion and is never lengthened; a **registration retry
window** (the `attemptWindow` in `FileWatcherTests.writeUntilArmed` and in
`MarkdownStylesheetTests`) decides only when one attempt counts as lost to the
dispatch-source registration race and earns another write, so it fails nothing
by itself, is not a hang guard, and leaves the wait that can fail on the shared
constant; and a **gate's own self-release
cap** takes `TestGate.deadline`,
which is sized to dominate `saturatedPass` so the hold cannot expire mid-
observation. Everything else — including a wait reached only through production
code that hands its work to `Task.detached`, where `gateHoldingTask` cannot
follow and only the bound is yours (see "Thread-blocking gates" below) — takes
the shared constant.

**`saturatedPass` stays at 120 s.** The sizing rule clears the worst green
tail by about 18 s, because runner noise alone moves that tail by about twenty
seconds. The rule is applied to pass 2's tail, not pass 1's, because pass 1's
reported time includes the time a test waits for its body to start, which no
bounded wait inside the body pays. 120 s clears the worst green pass-2 maximum
on record, 101.7 s with pass 2 as one step (cited under "Clock and date seams"
below), by about 18 s. It clears the worst measured with the stall remedies
below in place, 94.5 s, by about 25 s. Split into 2a and 2b, pass 2's slowest
tests reported 41.0 s and 37.5 s on one green run. The deadline is sized
against the record and is not re-derived from those halves. Re-deriving it
would also move the values coupled to it: `TestGate.deadline`, the
`.fastPassBounded` limit, and the tier-3 suite limits summed from chains of
`saturatedPass` waits. Pass 1's figures are evidence, not the sizing input. Its
1a tail is 51.7–86.5 s on recent runs. On green runs where every in-memory
database ran the whole migration chain, pass 1 reported 111.7 s in 1a and
107.4 s in 1b, so the template copy in `TBDDatabase.init(inMemory:)` (see the
pool stall below) is what keeps pass 1 clear of 120 s.

One more thing a reader should not have to mine a log for: the **"72 known
issues" pass 1 reports on every run, and the 9 in pass 2, are deliberate
self-tests wrapped in `withKnownIssue`, not hidden failures.** Pass 1's are
almost all `EventDrivenTestClockSelfTests` driving its own hang guards to their
diagnostics, plus `BoundedGateWaitTests`' unsignalled gate and
`FlakyQuarantineSelfTests.retriesUntilPass`. Pass 2's are the excess-publish
records of the suites in `AppStatePublishFrequencyTests.swift`, plus one
teardown self-test, and each lands in the half its suite's name selects:

- **2a reports 4** – `DeltaIngestionTests` 3 and `NotificationDeltaTests` 1.
- **2b reports 5** – `TerminalPollTickTests` 2, `RemoteRefreshTests` 1,
  `SelectionCascadeTests` 1, and `UserDefaultsTestSupportTests`' "teardown
  records a refused name as a failure and leaves the suite alone" 1.

Three remedies are already refuted; don't re-litigate them.

- **Per-suite `.serialized`.** "Archived search debounce" is already
  `.clockDriven, .serialized` and still failed twice in CI. The contention is
  process-global, so serializing one suite does not shrink the queue its waiter
  sits behind. (The remedy for
  `TestClock`'s polling handshake starving is `EventDrivenTestClock` — see
  "Clock and date seams".)
- **`TASK_MEGA_YIELD_COUNT=1`.** Measured across interleaved runs: p90
  26.5/31.2 → 26.0/29.4, p99 26.6 → 27.0. Noise. Real but secondary
  contributor; resolves the open question in issue #496.
- **Blanket retry.** Banned in every tier — see "Quarantine" below.

**The measurement method is the transferable part.** Arms must be
**interleaved, not batched**, with population held constant. An earlier attempt
at this same comparison ran each arm as a block and was invalidated by
uncontrolled load drift from sibling agents on the shared box — the arms
measured different machines, not different configurations.

**A stall is a spell of a second or more in which almost no test starts or
finishes.** Most last 1–20 s; held main-actor work has stalled pass 2b for
40–100 s (see the main thread below). Unlike the wedge the stall watchdog
bounds (`scripts/ci/watched-test-pass.sh`), it ends on its own, but every test
queued behind it waits it out. The fast passes show
two shapes. In each, a thread that every other test is queued on is held by
work that does not suspend.

**The cooperative pool, held by synchronous CPU work.** CI's pool has three
threads, so three test bodies that compute for seconds without suspending stop
the pass. Running the whole migration chain in every
`TBDDatabase.init(inMemory:)` is what held it in the daemon passes. Stack
samples taken in stalls found all three pool threads inside it. A whole-pass
profile put it at 29.8% of all pool time in pass 1a and 24.4% in 1b, about 55%
and 65% of the pool's busy time. So `init(inMemory:)` copies a template
migrated once per process (`Sources/TBDDaemon/Database/Database.swift`).
Measured on CI, a run's gaps of 1 s or more summed to 42–85 s in pass 1a and
26–53 s in 1b with a migration per init, and to 12–24 s and 4–6 s with the
template. Some pool stalls remain: `posix_spawn` of git, through
`GitManager.run` and `runBoundedProcess`, at 1–3% of pool time.

**The main thread, held by main-actor work.** Pass 2 is bound by the main
thread. `@MainActor` tests run one at a time, so a test that does long
synchronous work on the main actor holds up every other one. A whole-pass
profile found the main thread inside a test body for 90.7% of the pass, while
the pool sat idle for 82.5% of it. Moving work that does not need the main
thread off it cut the main thread's samples by about 24%, from 8,693 to 6,591.
`ComposerImagePreparerTests` runs its image work on `GateExecutor.shared`
through `withTaskExecutorPreference` and checks the thread's name there.
`TranscriptEstimatorAccuracyTests` renders each message once per arm rather than
once per width, shares one measurer, and measures every row kind once per
process for the two tests that read the result.
`AppState` writes `skipAccountPicker` back only when its value changes. Of
what is left on the main thread, about 10 s is synchronous `cfprefsd` XPC from
per-test defaults suites, and about 7 s is sleep inside `RunLoopPump` turns.

**Work that must stay on the main actor turns it over.** `@MainActor` tests
take turns on the main actor at their suspension points. A body that runs a
long loop without suspending holds every other main-actor test until the loop
ends, including the completions of tests whose bodies have already run. Stack
samples of a pass-2b stall of 40–100 s on the 3-core runner show this:

- **The pass stopped, then burst.** About 4,400 tests finished in the first
  15 s, then almost none finished until about 1,700 finished at once. The
  trivial `@MainActor` tests had run their bodies early; their completions
  queued behind long synchronous main-actor bodies.
- **The pool was idle and the main thread was not.** The cooperative pool was
  parked in 99% of its samples. The main thread was busy in over 99%, in two
  suites.
- **`TableTranscriptPaneTests` held it early in the stall**, at 81% of the main
  thread. `TableTranscriptScene.settle()`'s loop of `RunLoopPump` turns was 36%
  of main-thread time, 16% of it asleep in `mach_msg` with the main actor held,
  and `precomputeBottomWindow` was another 18%.
- **`TranscriptEstimatorAccuracyTests` held it later.** Inside
  `measureEveryKind()`, `estimate` took 41%, realizing every row 27% and
  `AppState` init 16%. The sampled build ran it twice, once for each of the
  two tests that read its result. While the generated corpus ran,
  `MessageBlockMeasurer.blockHeights` was the whole of the main thread.
- **Timing-sensitive tests missed their deadlines behind it**:
  `MacNotificationManagerClickTests`' held-click tests at about 75 s, and a 45 s
  `FireRecorder` wait in `SessionHistoryTailFirstOpenTests`. Both turned `main`
  and pull requests red.
- **Thread priority was not the lever.** Three CPU-heavy corpus suites, on
  threads of their own, kept all three cores busy, so the main thread was
  runnable but got 30–65% of a core. Lowering those threads' priority did not
  help.

So a long `@MainActor` test body yields in its loops, `await Task.yield()` every
row or every few rows. Other main-actor work then interleaves with the loop and
none of it waits for the whole loop. A yield does not shorten the work; it
bounds each hold, and a queued completion or a deadline waits on the hold. This
is the "yield to release something you hold" case under "`@MainActor` tests:
suspend to drain, never pump" below. Two suites are the precedent:

- **`TranscriptEstimatorAccuracyTests`, for measuring loops.** Each loop yields
  after every row or message, and its two fixture tests share one
  `measureEveryKind()` per process, held as a task so the second awaits the
  first's run. A failed `#require` inside the run is recorded against the test
  that started it alone, so a test that awaited a failed run records an issue
  naming that test, and the failed run is cleared rather than shared.
- **`TableTranscriptPaneTests`, for run-loop driving.** Its async tests settle
  with `TableTranscriptScene.settleYielding()`, which yields before every turn,
  and prime, park and realize through `primeYielding(nodes:)`,
  `parkYielding(row:below:)` and `realizeAllRowsYielding(_:count:)`.

A yield runs the main queue, so a block the code under test deferred with
`DispatchQueue.main.async` runs at the yield. Yield only where no assertion
depends on such a block still being queued. That is why `settle()` stays
synchronous: synchronous tests call it, and so do
`TranscriptRealizeAboveViewportTests` and `PromptRailJumpTests`, whose subject
is when a held anchor's deferred re-pin runs.

**So a new fixture keeps both threads free.** Do no long synchronous CPU work
on the cooperative pool. Do no work on the main actor that does not need the
main actor, and yield inside any long loop that does. Build an expensive fixture
once and share it where it is immutable; the in-memory database template is the
precedent. Run heavy CPU work on threads the tests own, through
`withTaskExecutorPreference(GateExecutor.shared)`.

**Find a stall by measuring it, in four steps.** The method is what transfers;
no tooling for it lives in the repo.

- **Sum the gaps.** Add up every gap of 1 s or more between consecutive
  timestamped lines of a fast pass's Swift Testing log. The runner's
  timestamps match NSLog's in-process ones to within 14 ms, so a gap in the
  log is a gap in the process.
- **Rule out the VM.** Run a heartbeat process outside the test process that
  ticks every 100 ms. If it never freezes, the VM is not pausing.
- **Sample during stalls.** Whenever the log has been quiet for 1 s, run
  `sample <pid> 2 10` on the `swiftpm-testing-helper` process. Classify what the
  pool threads and the main thread are doing.
- **Sample the whole pass.** Take one `sample` of the helper across the whole
  pass. Credit each sample to the outermost test function above it. That ranks
  the tests by how much pool or main-thread time they hold.

New tests should state their tier. Tier-1 tests put no real sleep in the
*behaviour under test* — the code under test is driven entirely by virtual
time. The scheduling handshake that observes it may still sleep; see "Clock and
date seams" below for why that is not a tier violation.

## Thread-blocking gates run off the cooperative pool

Some seams can only be held still by blocking the thread that reaches them —
a synchronous date provider, a sink called from a receive loop, a teardown
closure. `DispatchSemaphore` is the right primitive there; **which thread it
blocks is the safety question.**

Swift's cooperative pool is only as wide as the machine has cores, and CI's
`macos-26-arm64` runner has 3. Every suspended task in the process draws on
that pool, including the statement that would release the gate. Park as many
gates as the pool is wide and nothing can reach a `signal()`: the run goes
silent and dies on the step's `timeout-minutes` with zero failing tests, and no
per-test `.timeLimit` fires, because a blocked thread is where cooperative
cancellation cannot reach. Bounding the wait converts the wedge into
starvation, not into health — a bounded holder still owns its thread for the
whole deadline, and innocent suites blow their own `TestDeadlines.saturatedPass`
and `TestGate.deadline` hang-catchers first.

So start the side that will be held with `gateHoldingTask`
(`Tests/TestSupport/BoundedGateSupport.swift`), which pins it and every
default-actor hop it makes to threads the tests own. A gate already reached
from a dedicated `Thread` or a `DispatchQueue` needs nothing. Bound every wait
with `waitForGate` regardless: it is the net under the rule, naming the gate
instead of leaving an anonymous job timeout. `BoundedGateWaitTests` reproduces
the wedge on any machine by deriving its holder count from
`activeProcessorCount`.

**A hold spans only the hop it exists to observe.** `TestGate.deadline` is
derived to dominate one saturated-pass observation, and a cooperative-pool hop
at pass start costs the pass's per-test latency. A test that holds gates across
a pool-side poll loop — every `Task.sleep` in `pollUntilTrue` is such a hop —
or releases them only after its own body has been rescheduled has put more of
that latency inside the hold than the bound covers, and every holder then
expires on a merely slow run: 64 identical `never signalled within 120 s`
lines from `BoundedGateWaitTests` on 19 nights of the flake-stress ledger, and
once on ordinary CI with the observation itself having succeeded. So that
suite's dispatch test runs its whole observation from a `gateHoldingTask`,
whose preference survives each resumption inside the polls, and its pool test
releases from inside the probe task, the instant the probe is served.

**The preference stops at an unstructured task; what moves it is the callee,
not the call site, and where the test does not own the callee only the bound
is left.** SE-0417 carries a task executor preference into child
tasks and default actors and *not* into `Task {}` or `Task.detached`. Several
production seams hand their work to an unstructured task on purpose —
`ShutdownLatch` does, so a cancelled signal handler cannot abandon a shutdown
other callers await — and that work is then scheduled on the cooperative pool
however the test started the call. It is not pinning a thread, and no
`gateHoldingTask` can move it. Where the test owns the callee, inject the
executor into the callee instead: `ShutdownLatch(executor:)` and
`SocketServer`'s `shutdownExecutor:` (which forwards to its latch) are those
seams, and `ServerShutdownLatchTests` and `SocketServerSocketOwnershipTests`
build on `GateExecutor.shared` so their work leaves the shared queue
altogether. Injecting at one seam reaches everything behind it: the preference
carries from the unstructured task into every default actor it calls, so a
single seam can take a whole pipeline off the pass's queue. Each seam is pinned
by a test that reads `Thread.current.name` from inside the moved work, so
dropping the argument goes red instead of quietly returning to the pool.

**What starves such a handshake is hop count, not priority.** Every task in a
test pass runs at one priority: a test body, a `Task { }`, a `Task.detached { }`
and a `gateHoldingTask { }` all read medium (21), measured on the 3-core CI
runner and pinned by `TaskPriorityParityTests`
(`Tests/TBDDaemonTests/TaskPriorityParityTests.swift`). So nothing in the pass
is queued *behind higher-priority work* — the pool's queue is FIFO among the
thousands of tasks the pass keeps runnable, and one suspension hop on a green
run can cost up to about the pass's own per-test tail: up to 94.5 s with fast
pass 2 as one step, and 41.0 s in 2a on one green run with the split (see
"Population is the scheduler" for why pass 2 is the measure). A handshake that
needs *k* hops therefore costs up to *k* × that, and the uninjected latch needs
three or four — each caller starting, reaching the
latch and awaiting the run; the run's own unstructured task starting; then
every caller resuming. Measured against a 90 s bound with pass 2 as one step,
CI saw 0 of 8 callers
back after 90 s while the test's own polling task, already runnable, kept
reporting on time: 90 s was one hop's worth of budget for a four-hop
handshake. **A bound cannot buy a hop its turn** — sizing one to fit four hops
taxes every healthy run, while injecting the executor removes the hops from the
shared queue and costs nothing. (The one
deliberate exception to the single priority is swift-clocks' `megaYield`, which
creates background-QoS tasks on purpose; see "Clock and date seams".)

Where the test reaches the hop through production code that offers no such
seam — a server whose `stop()` builds its latch with the default — the bound is
all that is left: release a gate from beyond it at
`TestDeadlines.saturatedPass` (120 s) and give the outer observation a strictly
larger budget, so a genuinely lost handshake still reports before the wedge
does. Keep that ordering of bounds even where the seam exists. A snappier inner
bound reports starvation the outer bound was sized to tolerate — which is
exactly how `SocketServerSocketOwnershipTests` went red on a 30 s staging gate
while every assertion in the test passed.

**Wait on a gate from a task, not a bare `Thread`, whenever the test owns the
thread.** `Test.current` and `Configuration.current` are task-locals; without
them Swift Testing names an expired gate «unknown» and, rather than lose an
event it cannot route, posts it to every registered event handler — so one
expiry prints as several identical lines and names no test. `gateHoldingTask`
is still off the cooperative pool and carries both, so it costs nothing to
prefer. Where production code owns the thread, «unknown» is unavoidable and
the test's own downstream assertions are what name the failure.

## Quarantine — `.flaky(issue:)`

There is no blanket retry policy, in any tier, and there will not be one:
a retry that nobody named hides a regression, because a test that started
failing 40% of the time when someone broke the code is indistinguishable from
one that was always 40% flaky. A tier-2 test that genuinely needs a retry gets
named quarantine instead.

```swift
@Test(.flaky(issue: 512))
func attachRacesSupersession() async { … }
```

The body re-runs up to 3 times total; the first two failures are suppressed as
known issues and the third is surfaced normally, with its real source location.
**The issue number is required — that is the entire honesty mechanism**, and it
is what lets the nightly audit flag a `.flaky` whose issue is closed, or one
that passed first-try all week, for removal. Anonymous quarantine is a
permanent blind spot. The audit flags only a quarantine still in the tree:
one whose issue number some `.flaky(` in a Swift file under `Tests/` gives as
`issue:` and a decimal literal, whitespace and line breaks allowed between
them, in a comment or a string as well as in code. A test whose records carry
no issue number named that way is a lifted quarantine, listed as information
until its records leave the audit's window; a test whose records carry more
than one is reported under the newest record's issue that the tree names. If
any `.flaky(` gives its issue another way, such as a constant, an expression,
a hex literal or a comment between the parts, or the scan cannot read a file
under `Tests/` or meets a symbolic link there, the audit cannot tell, and
treats no quarantine as lifted. `.flaky(issue:)` with nothing after the colon
is the function's name, not a trait, so a trait made through a stored
reference to the function goes unseen.

Rules:

- **Tier 2 only.** A red tier-1 test is a bug, full stop. Tier 3 already has
  its own serial target. Never quarantine either.
- **Open the issue first**, and put the diagnosis in it. Quarantine is a
  deadline, not a resting place.
- The trait is `TestTrait` only, never `SuiteTrait` — a quarantined *suite*
  would let one annotation silence twenty tests.
- **Do not quarantine a test that reports failures from an escaping `Task`.**
  Suppression is scoped to the task tree, and it breaks in both directions
  there. Full detail is in the trait's doc comment,
  `Tests/TestSupport/FlakyTestSupport.swift`.

Every execution of a `.flaky` test — including clean first-try passes, which
are what prove a flake is fixed — appends one JSONL record to
`$TBD_RETRY_METRICS_PATH` (set at the job level in CI, unset locally, where the
trait does no work). Keys: `schema`, `testID`, `issue`, `attempts`, `outcome`
(`passedFirstTry` | `passedOnRetry` | `failed`), `file`, `line`. **That schema
is a consumed API** — the nightly quarantine audit reads it, so adding a key is
fine and changing or removing one means bumping `schema`.

One record in that ledger is *not* a flake report:
`TBDDaemonTests.FlakyQuarantineSelfTests/retriesUntilPass()` is the mechanism's
own self-test, which fails once and passes on retry by design on every run so
that a quarantine mechanism that silently stopped retrying cannot look
identical to a working one. Its issue (#499) is a permanently-open fixture
anchor. **The audit must exclude that exact test ID and no other.**

The same file's `alwaysFails()` fixture shares issue #499 and is deliberately
**not** excluded. It is gated off by `TBD_FLAKY_SELFTEST_FAILURE` and nothing in
CI sets that, so it should contribute no records at all — if `failed` records
for it ever appear in the ledger, the gate has leaked into CI, and the audit
should **report that** rather than filter it away. An exclusion list that grew
to cover it would turn a broken gate into silence.

## Assertion hygiene

Five rules. Each traces to a real flake — provenance kept so the rule sticks.

1. **Assert contracts, not incidents.** Prefer membership (`contains`) over
   `.last` or positional/ordering assertions unless ordering is the
   documented contract. (The paste-failure flake: `delete-buffer` and the
   follow-up keystroke are order-independent effects, so pinning `.last`
   pinned an incident.)
2. **No wall-clock freshness windows.** Bracket with `[before, after]`
   captured around the call, or inject the date. (`resolve_success_bumpsLastUsedAt`
   blew a 5-second window by 0.11 s under CI load.)
3. **No bare `Task.sleep(for:)` as a synchronization primitive in tests.**
   Tier 1 advances a test clock; tiers 2–3 use bounded polling with a
   deadline (`waitFor` style). In `Sources/` this is now mechanical — the
   `no_raw_task_sleep` SwiftLint rule rejects any unsuppressed `Task.sleep`.
   In `Tests/` it stays a review rule: the lint rule deliberately does not
   cover test code, where tier-2/3 bounded polling is legitimate. See
   "Clock and date seams" below for the seam the rule pushes you toward.
4. **Timeout errors must report observed state, not just expected — and the
   report has to survive into the CI summary.** Two halves; the second is the
   one you satisfy accidentally-wrong.

   *Observed, not expected.* `fileBytesMismatch(expected: 6150, actual: 6150)`
   re-read the file *after* the deadline and therefore lied about what it saw;
   `fileBytesUnmatched(expected:observed:correctPrefix:)` is the corrected
   shape.

   *Reaching the summary.* Only `Issue.record(_: some Error)` puts your text on
   the **primary** failure line. Both `#expect(cond, "message")` and
   `Issue.record(String)` demote the message to a trailing `↳` line that **CI
   summaries drop** — measured with a render probe, not assumed. So the
   thrown-`Error` shape this rule already cites is **load-bearing, not
   incidental**: the error is what carries the diagnostic to the place you will
   read it. The failure that established this arrived in CI as bare
   `condition(value → 0)` and `condition(value → 2)`, distinguishable only by
   column number, from two `#expect` calls whose message strings were perfect.
   Verified rendering of the corrected shape:

   ```
   Caught error: FileWatcher: exactly one FD closed (baseline 0) — observed 1
   after polling up to 25.0 seconds
   ```

   Scope: this applies to **timeout and bounded-wait diagnostics**, where the
   expression (`condition(value → 0)`) is uninformative by construction and the
   message *is* the whole finding. It is not a ban on `#expect(cond, "…")` for
   ordinary assertions whose expression already describes itself. There is no
   lint rule for it, deliberately — nothing can mechanically tell a timeout
   diagnostic from an ordinary assertion, and a rule that fired on both would
   be one people disable.

   Consequence for tooling: anything that reads a **CI summary** to extract
   diagnostics will not find them in the `#expect` form. (Readers of the full
   tee'd log are unaffected — the `↳` line is present there.)

5. **Do not hand-write a bounded poll — call `pollUntilTrue`
   (`Tests/TestSupport/BoundedPoll.swift`).** It is the only such loop in the
   suite, and the reason it is the only one is that nine helpers wrote it
   independently and between them got two things wrong. The rule below is what
   it encodes; you need it to review a wait, not to write one.

   **A bounded wait's verdict must come from a probe taken *after* the
   deadline test — never from the loop's exit.** The loop shape everyone writes
   tests the deadline before the condition:

   ```swift
   while ContinuousClock.now < deadline {
       if condition() { return }
       try? await Task.sleep(for: .milliseconds(5))
   }
   Issue.record(Timeout(...))          // WRONG: reports a sample up to `timeout` old
   ```

   `Task.sleep` is a floor, not a ceiling. When the resumption lands past the
   deadline the loop exits having last looked at the top — possibly before the
   task it is waiting on ever ran — and reports "never became true" about a
   condition that has been true the whole time. Under the fast parallel pass
   that is the *expected* path, not an exotic one: Swift Testing starts every
   non-serialized test in one process with no concurrency cap, and mined CI
   xUnit puts p50 per-test latency at 56-70 s against a 123-158 s pass, so a
   5 ms step aside routinely returns its turn tens of seconds later. The verdict
   has to be a fresh read:

   ```swift
   if condition() { return }
   Issue.record(Timeout(...))
   ```

   Two corollaries the same flake earned. **Report elapsed, not just the
   budget** — "still not true after 30.0 s" reads identically whether the wait
   polled steadily or got one turn and came back 45 s later, and only the
   second is a scheduling gap. And **`try?` around the poll sleep swallows
   cancellation**, which throws instantly: without a `Task.isCancelled` check
   the loop stops suspending and busy-spins its whole budget away on a
   cooperative thread (measured: 33.7M condition reads in 30 s), then blames the
   call site for a harness cancellation.

   `pollUntilTrue` does all three, and returns `PollOutcome` rather than a
   `Bool` so a caller cannot forget the third case: report a diagnostic on
   `.timedOut` only. `.cancelled` means the harness ended the test, so a
   non-throwing waiter returns silently and a throwing one rethrows
   `CancellationError` — never a fabricated timeout, which would pin the failure
   on an innocent call site. `advanceUntil` is the one wait that cannot delegate,
   because it advances the clock rather than only reading it; it carries the
   guard itself.

   (Provenance: PR #716 attempts 1 and 2, where all nine `waitUntil` call sites
   in `EventDrivenTestClockSelfTests` recorded a 30 s timeout while every
   downstream assertion in those same tests passed — including two 50 ms hang
   guards that would each have recorded a second issue had the handshake
   genuinely been missing. **That contrast is the triage rule**: when a
   handshake genuinely misses, the assertions after it fail too; when only the
   wait fails and the rest of the test passes, the wait is lying.)

Full rationale: `docs/specs/2026-07-24-test-hardening-design.md` §6.

## `@MainActor` tests: suspend to drain, never pump

A `@MainActor` test body **is** a block executing on the serial main queue, and in
this test process that queue is drained by libdispatch's own main-thread drain,
not by CFRunLoop. So for as long as the body runs synchronously, nothing else on
that queue runs — including the deferred work the body is trying to observe.

**Never spin a nested run loop to wait for something.** A nested
`RunLoop.current.run(until:)` cannot re-enter the main queue, so it drains none
of it. Three things were measured here — each against a loop kept alive by an
attached timer, so it genuinely spun for its full duration rather than returning
early — and all three hold both bare and after `NSApplication.shared` exists: a
block enqueued with `DispatchQueue.main.async` immediately before a 0.3 s nested
run loop had **still not run** when the loop returned; a suspended `@MainActor`
task was **not** resumed by it; and neither was a task parked on a continuation
resumed from a background queue — the shape a test awaiting a bounded-poll
helper has.

**Suspending is the only thing that returns the queue.** `await Task.yield()`
hands the main actor back, the queued block runs, and only then does the
continuation resume — so the test observes the effect it came to assert.

Two shapes, and they are not interchangeable. `drainMainQueue()`
(`Tests/TBDAppTests/TableTranscriptScene+Driving.swift`) is the minimal one — a
few bare `Task.yield()`s, no condition and no sleep. That is enough when the work is
already on the queue and handing it back is all that was missing, but it checks
nothing and so **carries no failure signal**: if the work needs longer than the
yields it gets, the test proceeds as though it arrived. Use it only where the
work is certainly enqueued. When you are waiting on something that may never
arrive — a decode, a file read — poll instead (assertion-hygiene rule 3 above):
`Task.sleep` between checks of a done condition, against an iteration cap, so a
no-show fails an assertion rather than passing quietly.
`TranscriptImageAttachmentTests.pump(_:until:)` is that shape.

This does not contradict the warning under "Clock and date seams" below that
spinning `Task.yield()` **does not converge**. The two describe opposite
situations. There, the waiter needs *scheduling progress somewhere else* before
it can proceed, and yielding does not produce it — that section owns the
queueing mechanics and the measurement behind them. Here the work is already
enqueued on the queue this body is holding, so releasing that queue is the
entire remedy, and the surrounding loop exists only to bound how long you wait
for a decode that may never arrive. **Yield to release something you hold;
never to hurry something you don't.**

**The failure shape is why this rule is written down.** The deferred work does
not vanish; it runs once the body ends, inside whatever test is running by then.
So the offending test **passes in isolation** and reds a *sibling* — the reported
failure names innocent code. Shared process-wide state makes it concrete: a
block that repopulates `TranscriptImageService.shared` after another test called
`clearCaches()` corrupts that test, not its own. **`.serialized` does not help**,
because it orders test *bodies* and this work escaped one.

**What a nested run loop legitimately does** is run-loop-scheduled work only:
`NSTimer`, `CFRunLoopSource`, AppKit display and layout. Driving those from a
synchronous body is its one honest use, and `RunLoopPump`
(`Tests/TBDAppTests/Support/OffscreenHost.swift`) exists for it: one turn capped
at `OffscreenHostDefaults.runLoopSpin`, and a turn-bounded `until`. It is never a
synchronization primitive for `DispatchQueue.main.async` or Swift concurrency —
if a helper's docstring claims to "drain" either, the claim is false.

**And it can be a silent no-op.** `run(until:)` returns immediately when no
input source or timer is attached to the loop — measured 0.000 s bare against
0.321 s once a timer was added. A pump that appears to be doing something may be
doing nothing at all, at either end of the range. So a pump waits on a
condition and counts turns, never elapsed time: `TableTranscriptScene.settle()`
turns until the table's geometry holds still, and `AppStateObservationTests`'
probe turns until the evaluation it asserts has happened. The exception is a
positive control for a negative assertion: it gets exactly the negative's fixed
window, because a control that waited longer would pass while the negative
watched too short a window to see anything.

The compiler already closes the worst half. `NSRunLoop.h` annotates every
spinning method — `run`, `run(until:)`, `run(_:before:)`,
`acceptInput(for:before:)` — plus the `current` property itself with
`NS_SWIFT_UNAVAILABLE_FROM_ASYNC`; `main` is deliberately not annotated, so the
methods are the enforcement point and `RunLoop.main.run(until:)` is refused
just the same. A nested loop can therefore only appear in a synchronous body or
helper — exactly the context that can never suspend.
**Reaching for one from an `async` test and finding it won't compile is the
signal to yield, not to hoist the spin into a sync helper.**

There is no lint rule for this, deliberately, and for the same reason rule 4
above has none: nothing mechanical can tell "drive AppKit layout" from "wait for
a callback" at a `RunLoop.run` call site. A rule banning the syntax would fire
on both, would start life fully suppressed against the legitimate sites, and
would be one people disable.

## AppKit and Swift Testing traps

The code most people write first fails each of these, and only a build or a
CI run reveals it. Brief an agent that does not build locally with them up
front.

- **A test process can exit 0 in the middle of a run.** The test bundle's
  entry point is an async `main`, which runs `CFRunLoopRun()` and calls
  `exit(0)` when it returns. Anything that stops the main run loop while its
  outermost activation is current ends the process with success, no summary
  and no xUnit results. CI then reports `fast-pass-app-a ran no tests` (or
  `-b`), with no failed test and no signal.
  `Tests/TestProcessDefaults/MainRunLoopGuard.m`
  restarts the loop and writes `TBD test host: something stopped the main run
  loop…` to stderr, so search a CI log for that line before suspecting a
  crash. What stops the loop is unidentified: nothing in the repo calls
  `CFRunLoopStop` or `NSApp.stop`.
- **Never set SIGPIPE's disposition in a test.** The test host catches
  SIGPIPE with a handler (`Tests/TestProcessDefaults/SIGPIPEHandler.c`), so a
  write to a closed pipe or socket fails with `EPIPE` instead of killing the
  pass, as one did on CI with "unexpected signal code 13". A
  `signal(SIGPIPE, SIG_IGN)` in a test replaces that handler for every suite in
  the process, and `SIG_IGN`, unlike a handler, survives `exec` into every
  child a plain `posix_spawn` or `forkpty` starts afterwards. Blocking it in
  a signal mask is the same mistake: the mask is inherited across `exec` too.
  The SwiftLint rule `no_sigpipe_disposition_in_tests` rejects
  `signal(SIGPIPE, …)` (also spelled with `13` or `Int32(SIGPIPE)`), a
  `sigaction(SIGPIPE, …)` that sets one, `sigaddset(…, SIGPIPE)`, and a
  `pthread_sigmask` or `sigprocmask` line that names SIGPIPE. Reading the
  disposition with `sigaction(SIGPIPE, nil, &current)` is fine.
- **`TBD test host: caught SIGPIPE: …` in a CI log is always a finding: a
  write lacks `SO_NOSIGPIPE` or `F_SETNOSIGPIPE`.** It reached a closed pipe or
  socket, and only the handler kept the pass alive; if the write is the app's,
  the app has no such handler and dies of it. XNU raises the signal at the
  process, not the writing thread, so it can also interrupt another suite's
  blocked call with `EINTR`, and the line names neither the test nor the
  thread: the suspects are the tests started and not yet finished around it in
  the log. Find the write and protect its descriptor where it is created: an
  app socket through `SocketSIGPIPE.suppress(on:)`, a daemon pipe's write end
  through `PipeSIGPIPE.suppress(on:)` (`Sources/TBDDaemon/Base`), a fixture's
  socket with `SO_NOSIGPIPE`, a fixture's pipe write end with `F_SETNOSIGPIPE`.

  No test raises a SIGPIPE on purpose. Every pipe the daemon writes through to
  a child's stdin is marked `F_SETNOSIGPIPE` where it is
  created, and each has a test that reads the flag back on that descriptor:
  - **Bounded runner's stdin** –
    `BoundedProcessRunnerTests.childExitingBeforeReadingLargeStdinFailsTheCallNotTheProcess`.
  - **Peer link's stdin pipe** –
    `PeerLinkSupervisorTests.aFrameWrittenAfterTheProviderClosesItsStdinFailsWithEPIPEAndRaisesNoSIGPIPE`.
  - **Shadow peer helper's stdin** –
    `ShadowPeerHelperSpawnerSIGPIPETests`.
  - **Codex app-server connection's stdin** –
    `CodexSessionImporterTests.connectionMarksItsStdinWriteEndNoSIGPIPE`.
  - **Codex usage session's stdin** –
    `CodexUsageFetcherLifecycleTests.stdinWriteEndIsMarkedNoSIGPIPE`.

  A test that writes into a closed pipe or socket proves it raised no SIGPIPE
  the same way:
  - **The flag is the proof.** Read it on the descriptor the write uses:
    `fcntl(fd, F_GETNOSIGPIPE)` for a pipe, `getsockopt(… SO_NOSIGPIPE …)` for
    a socket. When the code under test keeps the write end to itself and hands
    out the read end, or hands it to a child as stdin,
    `pipeWriteEnd(peerOf:inProcess:)` (`TestSupport`) finds the write end
    from it.
  - **The count is a cross-check, asserted only where it is sound.**
    `TBDTestHostSIGPIPECount()` counts the whole process, so another suite's
    write can raise it in the same window, and it can lag, since the handler
    runs on whichever thread the kernel picks. A test in a parallel pass does
    not assert it, because a stray from another suite would fail that test
    for someone else's write. Assert it only across a window that holds the
    write and nothing else that runs at the same time, as the peer link's test
    does in the serial quiet pass, and say in the message that a passing flag
    check puts the signal on someone else's write.
- **An `NSDraggingInfo` stub must not declare
  `namesOfPromisedFilesDropped(atDestination:)`.** A deprecated `NSObject`
  category already declares it, so the stub's own version fails with
  "overriding declaration requires an 'override' keyword", and the inherited
  one satisfies the protocol. Use `Tests/TBDAppTests/Support/StubDraggingInfo.swift`,
  and never hand a stub to AppKit's own `super` drag handlers.
- **Don't pass a key path or a function to a `rethrows` method inside
  `#expect` or `#require`.** `#expect(rows.allSatisfy(\.isSelected))` fails
  to compile, because the macro reads the call as one that can throw.
  Evaluate into a `let` and assert on that. Keep anonymous `$0` closures out
  of `#require` arguments for the same reason.
- **`needsDisplay` does not read back what you set.** Right after
  `view.needsDisplay = true`, the property reads `false` — measured with a
  standalone probe on a plain `NSView` and an `NSTableRowView`, in offscreen
  and onscreen windows, layer-backed or not — although the view does redraw
  on the next run-loop turn. And `window.displayIfNeeded()` or `display()`
  draws nothing in the offscreen host. So a test that reads the flag back
  fails on correct code. Prove a redraw by its effect instead: turn the run
  loop with `RunLoopPump.until` until the draw has refilled something it
  fills, such as a cache, or a draw counter on a test-only view laid over the
  one under test, as
  `SidebarGuideLineTests.systemColorsChangeRedrawsTheRowsDrawingTheTint` does.
- **Don't post an app-wide notification on `NotificationCenter.default`.**
  Every suite runs in the one test process, so an
  `NSColor.systemColorsDidChangeNotification` posted there reaches every
  observer in every suite running at the time. Give the code under test a
  `NotificationCenter` parameter that defaults to `.default`, and post on a
  private `NotificationCenter()` of the test's own, as
  `SidebarGuideLine.HighlightTintCache(center:)` lets its test do.

## Clock and date seams

Governing rule: **`Duration` is behavior, `Date` is data.** The two seams are
not interchangeable — picking the wrong one is how a test ends up measuring
elapsed wall time on a loaded runner instead of asserting behavior.

### Behavior — delays, debounces, timers, polling intervals, timeouts

```swift
init(..., clock: any Clock<Duration> = ContinuousClock())
```

Last initializer parameter, named `clock`, defaulted so no call site changes
and the migration is behavior-preserving by construction. **Existential, not
generic**, and not named `scheduler`: these subsystems are actors carrying
`Sendable` conformances, and a generic parameter would infect their types.

Tests pass `EventDrivenTestClock` and drive time with its strict waits —
`requireAdvanceWhenArmed(by:)` and `requireSleeperArmed()` — which buys exact
virtual timings instead of tolerance windows. `ImmediateClock` stays available
for code whose sleeps should simply return. swift-clocks' `TestClock` is used
nowhere, and no test helper wraps it: the SwiftLint rule `no_polling_test_clock`
covers every file under `Tests/`, with no exclusions, and fails
`swiftlint --strict` on any construction of it and on any call to a polling
suspension probe — swift-clocks' `checkSuspension`, or an arming wait named
`advanceWhenSuspended` or `waitForSuspension`. No file carries a suppression of
that rule, and adding one draws the same review scrutiny as a new
`no_raw_task_sleep` suppression.
See "The event-driven clock" below and
`docs/specs/2026-10-14-retire-polling-test-clock-design.md`.

**Where the real sleeps went — the distinction to keep straight.** "No real
sleeps" applies to the *behaviour under test*: it never waits on wall time, so
its assertions are exact and load-independent. It does **not** mean the process
never sleeps. The test has to observe that the code under test has actually
reached its `sleep`, and that is real task scheduling, not virtual time, bounded
by a real deadline. Spinning `Task.yield()` there instead does not converge: it
keeps the waiter runnable and re-queues it behind the very task it is waiting
for, and raising the budget makes it worse, not better.

**Why `TestClock` is retired: its handshake starves under load.**
`advanceWhenSuspended` learns that a sleeper is armed by polling
`checkSuspension()`, and each probe — like each `TestClock.advance(to:)`, which
megaYields twice — is a `Task.megaYield()`: 20 serially awaited background-QoS
tasks. A large population of clock-driven tests running in parallel floods the
pool with exactly the low-priority work each one is waiting on, and they starve
each other until the 45 s arming guard fires on logic that is correct. In the
flake ledger's first week of records, 529 of the 850 recorded failures (62%)
carried that guard's message, and 21 of the 32 test files then using
`TestClock` had at least one test that hit it. `@Suite(.serialized)` narrows a
suite starving *itself* (measured on the appearance suite, it was reliable and
faster), but the contention is process-global, and an already-`.serialized`
suite still flaked (see "Population is the scheduler" above). Nor does the
probe need a crowd of other probes to starve. Background-QoS work runs only
when nothing of higher QoS is runnable, so a probe waits for the whole pass's
default-QoS work to drain: `advanceWhenSuspended`'s own two self-tests, with
no other polling caller in the pass, finished in the last 0.1–0.4 s of fast pass 1a on
three of four green runs of `main` checked, and both went red together when a
CPU-bound suite kept the cores busy past their 120 s arming guard. A wait as
long as the rest of the pass admits no safe bound, so the tree keeps no
`TestClock` helper at all. `EventDrivenTestClock`
signals arming from inside the critical section that registers the sleeper, so
its wait is a continuation, not a poll, and adds no work to the pool.

**Keep advance chains short — single digits.** If crossing a threshold would
take many production-sized intervals, **inject the pacing values** (that is
what the interval init parameters are for) and cross it in 2–3 advances rather
than 100.

Measured: 100 tight `advanceWhenSuspended` iterations, accumulating a 5 s
threshold out of 50 ms production intervals, passed in **0.626 s unloaded and
hung past 10 minutes under 12 spinners**. The helper was behaving exactly as
specified — it was non-throwing by design, so under load, if the code under test
did not re-park within its yield budget, it recorded an `Issue` and *continued*;
`advance` then moved `now` with no sleeper registered, and the sleep that
arrived afterwards was scheduled against the new `now` and never fired.
Permanent desync. The defect is emergent, not a helper bug: one advance has a
small miss probability, one hundred makes it near-certain. That is a property
of the *usage*, which is why it is a written rule rather than a helper fix.

**The mechanism is record-and-continue desync**, and naming it says which chains
are exposed. `EventDrivenTestClock`'s strict waits — `requireSleeperArmed`,
`requireAdvanceWhenArmed` — do not share it: a missed arming throws *before*
anything advances, so the chain stops at the first bad step, nothing later runs
against a desynced clock, and the failure is a named diagnostic rather than a
hang. **The rule is not lifted for strict callers.** A short chain is cheaper
to read and to bound, and a test that seems to need a long chain needs injected
pacing instead. A future case with a real need can argue it on evidence now
that the mechanism is written down.

**The counter-rule, because following the above naively degrades coverage.**
Shortening a chain silently buys a weaker assertion — and it degrades
invisibly, because the test still passes. One migrated test named for having
"no deadline" ended up running 4 iterations totalling 150 ms virtual and never
reaching the 5 s threshold its own docstring claimed. Whenever you shorten a
chain, check that the test still crosses the thresholds its name and docstring
claim; if it does not, inject pacing sized to span them within the same 3–5
advance budget. Short chain *and* strong claim — you do not have to trade them.

**The failure signature is the part to internalize:** this did not present as a
red test. It presented as a **hang**, and in the stress log as a silently
truncated iteration with no `Test run with N tests` summary line — which a
naive `rc == 0` check counts as a pass. It was caught only because the harness
asserted the executed test count per iteration. **A truncated log or a missing
summary line is a failure, not a pass.** Any harness, corpus runner, or stress
loop must treat "no summary" as red.

**The existential pins `Duration`, not `Instant`** — so it can express delays
but not deadlines:

| Compiles | Does **not** compile (`#ExistentialMemberAccess`) |
|---|---|
| `try await clock.sleep(for: .seconds(1))` | `clock.sleep(until:tolerance:)` |
| `clock.now`, storage in an `actor` | `instant.duration(to:)` |

Write timeout-shaped code duration-relative, as a task-group race:

```swift
group.addTask { try await work() }
group.addTask { try await clock.sleep(for: limit); return nil }
let first = try await group.next()
group.cancelAll()
```

This is also the better *test* shape: "time out after X" is directly
advanceable on a test clock, while "sleep until instant Y" invites `Instant`
arithmetic that drifts back toward wall-clock reasoning. If you hit a case
that genuinely needs `Instant` math, raise it rather than switching the
subsystem to a generic clock parameter.

### Data — timestamps that get persisted or compared

Two shapes, also not interchangeable:

- **One-shot stamp** (`lastUsedAt`, hibernation stamps): a defaulted method
  parameter, `func touchLastUsed(at date: Date = Date())`. Tests pass a
  literal. No clock object needed to stamp a row.
- **Repeated "what time is it now" reads**: `now: @Sendable () -> Date` on the
  type. Tests back it with `TestDateSource`.

### Shared test helpers — `Tests/TestSupport/ClockTestSupport.swift`

Don't roll your own test clock wrapper, advance helper, `.timeLimit` default,
or date box. This file and the test clock with its advance helpers,
`EventDrivenTestClock` (`Tests/TestSupport/EventDrivenTestClock.swift`, below),
are the whole shared surface. Nothing in either wraps swift-clocks'
`TestClock`, and `no_polling_test_clock` keeps it that way. This file holds:

- `@Suite(.fastPassBounded)` — the one suite/test hang guard for the fast
  parallel pass: a five-minute time limit (Swift Testing expresses limits in
  whole minutes, so that is the dial). A hang-catcher, not a perf budget; its
  value is derived from the pass's measured per-test latency, and every
  fast-pass suite that needs a limit takes it unless the limit is itself the
  regression detector.
- `@Suite(.clockDriven)` — the same value under the name a clock-driven suite
  wants at its call site, because there the hang being caught is a test-clock
  sleep nobody advances. See "Population is the scheduler" above for the
  triple, its invariant, and the three tier-3 live suites that pin their own
  `.timeLimit` instead because their limit is a regression detector.
- `TestDateSource` — a lock-guarded box behind the `now: @Sendable () -> Date`
  seam. Deliberately a class with a lock rather than an actor, because that
  seam is a *synchronous* `() -> Date`.

**The failure mode to design against:** a tier-1 test awaiting a test-clock
sleep that nobody advances hangs forever. Two mitigations, use both —
`.clockDriven` on the suite bounds the hang, and `requireAdvanceWhenArmed` turns
"the code under test never armed its timer" from an infinite hang into a named
`NoSleeperArmed` failure. Convention: **put the advance immediately next to the assertion it
unblocks**, not in a setup block far away.

**`.clockDriven` is not a reliable backstop on its own** — known limitation,
measured: a desynced advance chain hung past 10 minutes with the trait applied
and the then one-minute limit never fired (the hung work most likely sits in a
detached task the time limit cannot cancel). It usually works and is worth
keeping. Do not make it your *only* hang guard: stress harnesses, corpus
runners and fuzzers need an outer timeout of their own.

One caution on waiters that record an `Issue` and continue rather than
throwing: that is safe *only* for a waiter that returns no value. A
non-throwing waiter that does return something — the daemon tests' `waitFor`
(PR #415) — also keeps going after recording, so anything you index out of its
result must be `#require`-guarded or the test crashes instead of failing
cleanly. Don't generalize "non-throwing" into "no `#require` needed".

**And the crash is the *good* case.** The nastier one is that execution
continues far enough to produce a second, plausible-looking assertion failure
that misattributes the cause. A real instance: a waiter timed out having
collected one event instead of two, the discarded `false` return let the test
carry on, and the visible failure was `[42] == [42, 42]` — which reads as a
generation-numbering bug and sends the reader to the wrong line entirely. A
crash announces itself; this does not. **The tell was the duration**: 62 s for
what should have been a fast assertion failure, i.e. two bounded waits timing
out back to back against a 30 s `ciSafeDeadline` (with `ciSafeDeadline` at
120 s the same signature is ~240 s). When an assertion failure took far longer
than an assertion failure should, suspect a swallowed waiter before you believe
the message.

### The event-driven clock — `Tests/TestSupport/EventDrivenTestClock.swift`

`EventDrivenTestClock` is the clock for any test that drives an injected
`any Clock<Duration>` through sleeps. It signals arming from inside the same
critical section that registers the sleeper, so `requireAdvanceWhenArmed(by:)`
parks on a continuation instead of polling `checkSuspension()` and its
megaYield. The trade to know: its `advance` does **no** yielding, so it never accidentally runs the resumed task's
post-sleep code for you. Positive assertions must await the paired
`FireRecorder.next()`; negative ones read `values` (or `hasSleeper`) and stay
one-sided as they always were — and a negative of the shape "production must
arm no timer here" belongs on `watchForSleeper(on:upTo:)` rather than
`settle()`, because a fixed settle samples once at the end of its window and can
miss an arming that lands late under exactly the load that makes the assertion
worth having.

**Re-arming follows from the same no-yielding property, and it is the sharper
edge.** A task that fires and immediately re-sleeps — any poller loop — cannot
have re-registered by the time `advance` returns, so after a fire the *next*
advance must go through `advanceWhenArmed(by:)`. A bare `advance` moves `now`
past a deadline that is not in the ledger yet; the re-armed sleep is then
measured from the new `now` and never fires, and the suite desyncs permanently —
the same hang described above for `TestClock` under load, except deterministic
rather than probabilistic. It is the first thing to get right in a poller
suite, where every advance past the first is a re-arm.

**Each wait comes in two forms, split like `#expect` / `#require`.**
`requireSleeperArmed` / `requireAdvanceWhenArmed` throw a named
`NoSleeperArmed` diagnostic; `sleeperArmed` / `advanceWhenArmed` record the same
miss and continue. Tests use the strict pair, and are declared `throws` to do
so: a missed arming ends the test at its cause with one clear failure, where the
soft pair lets one starvation show up as a cascade of follow-on failures that
point elsewhere. Both suppress the diagnostic on *cancellation*: the wait ends, but attribution belongs to whatever cancelled
the test. Design:
`docs/specs/2026-08-13-poller-suite-clock-migration-design.md`.

**Two strict helpers cover the shapes a single arming cannot.**
`requireSleepersArmed(count:)` waits until that many sleepers are registered at
once, released by the registration that reaches the count — use it before
advancing past several timers armed together. `advanceUntil(_:by:)` steps a
re-arming loop one armed sleeper at a time until its condition holds; it never
advances with an empty ledger, throws `NoSleeperArmed` when nothing re-arms,
throws again once `maxSteps` advances pass with the loop still re-arming, and
watches the condition while waiting so a loop whose last tick does not re-arm
still ends the call. Design:
`docs/specs/2026-10-14-retire-polling-test-clock-design.md` §4.

**To learn that a sleep has ended, wait on the observable the test already
holds, not on clock state.** `hasSleeper` is a snapshot, and `advance` does no
yielding, so reading it says nothing about whether the resumed task has run.
Await the positive fact instead — `FireRecorder.next()` on the effect, or
joining the task — rather than a weaker negative.

**Count each `FireRecorder.next()` in the
`.clockDriven` tally too**: it carries its own 45 s hang guard, exactly like an
arming wait, so a test with 2 `advanceWhenArmed` + 2 `next()` has a
180 s worst case against the 300 s limit, a figure that assumes every wait takes
its default and scales with any explicit `next(timeout:)` or
`requireAdvanceWhenArmed(by:timeout:)` budget. And `next()` is **non-throwing** — it
records and returns `nil` — so it does not stop a chain the way a strict arming
wait does: a `next()` that times out mid-chain leaves every guard after it
payable in the same run. Put it last, which is what makes the poller chains
above cost one guard in practice rather than their paper tally.

**Both guards take `TestDeadlines.saturatedPass` (120 s) where the code under
test is `@MainActor`.** A `@MainActor` debouncer fires through
`Task { @MainActor }`, so its timer arms only once that task has had a turn on
the main actor — a process-wide queue every `@MainActor` test body in the pass
is waiting on, deepest at pass start — and the fire needs the main actor again
after `advance`. Measured on green runs with fast pass 2 as one step: the same
shape took 84 s to arm
(`ComposerSendCoordinatorTests.theHoldTimesOutOnTheInjectedClock`), about 30%
of the pass's tests reported over 45 s, and the slowest test of a
green run reported 101.7 s; at 45 s the first test of both debounce suites went
red on ordinary CI with every logic assertion a consequence and every sibling
test passing in milliseconds. With pass 2 split, one green run measured p90
34.1 s and 29.4 s and p99 40.9 s and 36.0 s in 2a and 2b. A 45 s guard sits
only about 4–9 s above those tails, and runner noise alone has moved a pass's
tail by about 20 s; on a slow runner 2a's slowest test reported 43.5 s. So 45 s
still fires on a healthy slow runner. 120 s clears the halves' slowest tests
by more than 75 s and the one-step record by about 18 s, which is why these
guards take `saturatedPass`. Pass the budget through the strict
`requireAdvanceWhenArmed(by:timeout:)` and `next(timeout:)`, so a missed
arming ends the test instead of paying the
recorder's guard as well — a two-step chain then costs at most two guards,
240 s, inside the 300 s limit.

Worked examples, by shape:

- **`@MainActor` debouncers** – `SearchQueryDebouncerTests`, which
  reproduced the polling starvation in a full-suite soak.
- **Poller chains** – `GatedIntervalSleepTests`, whose chains on the polling
  helpers each paid five wall-clock guards (225 s) and on the strict waits
  cost at most one.
- **Arming behind an unstructured task, tier 3** – `GitManagerTimeoutTests`,
  whose sleeper arms inside `runBoundedProcess`. Its polled handshake starved
  past the test's own real `/bin/sleep 30` child under induced load, so the
  call returned normally instead of throwing, at 1–3 of 10 targeted nightly
  iterations (#503).

The polling probe can also fail without any diagnostic:
`ProvisionalRowPublishTests` and the `--keys` tests in
`TerminalSendDispatchTests` hit a 240 s `.clockDriven` limit with nothing
recorded on the nightly stress loop, because a single `megaYield` probe never
returned and the 45 s guard, checked only between probes, never ran (#503).
Design: `docs/specs/2026-08-11-event-driven-test-clock-design.md` (the clock)
and `docs/specs/2026-10-14-retire-polling-test-clock-design.md` (the rule).

`PollerClock` is **not** this seam and must not be copied as a template — see
its doc comment. Full rationale:
`docs/specs/2026-07-24-test-hardening-design.md` §5.
