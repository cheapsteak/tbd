# Test Hardening — Staged Design

**Date:** 2026-07-24
**Status:** Approved design, pending implementation
**Predecessors:** the 2026-07-09 testing-redesign roadmap (endorsed during the PR #415 flake investigation) and the PR #488 flake fixes (resolver wall-clock window, paste-failure `.last` coupling, `fileBytesUnmatched` error truthfulness).

## 1. Problem

The suite is healthy in the large (~3,100 tests, 15–20 s locally, strong seam culture), but CI flakes recur because three structural defects keep getting re-instantiated rather than fixed once:

1. **No clock seam as a convention.** Production code stamps `Date()` and arms real timers internally, forcing tests into wall-clock assertions ("happened within 5 s") that measure elapsed time on a loaded runner, not behavior. Each instance gets patched ad hoc; any new `Task.sleep` mints the next flake. There are currently 60 raw `Task.sleep` call sites in `Sources/` (59 legacy + 1 sanctioned `PollerClock`; the "64" in earlier drafts was a naive grep that also counted `Task.sleep` mentions inside comments).
2. **Deadline tests share a starved machine with heavyweight tests.** All test targets compile into one process and Swift Testing runs suites in parallel across all of them, so live-tmux suites, `ps` scans, and the replay firehose contend for the same 3–4 runner cores (at `-j 2`, the OOM floor) while timeout-sensitive tests tick. Nothing marks "needs real tmux and quiet CPU" vs "pure unit test", so CI cannot schedule them apart.
3. **Assertions pin incidental facts.** `.last`-write ordering, exact counts, and freshness windows hold only when timing is quiet and were never guaranteed by the code under test.

Sharding across runners was considered and rejected: public-repo minutes are free but the real quota is the 5-concurrent-macOS-job cap, each shard re-pays the ~2 min build (SPM #7715 workaround + compile) to run a slice of a 20 s suite, and no amount of sharding fixes class 1 — a dedicated shard is still a small VM with noisy-neighbor CPU steal.

## 2. Goals and non-goals

**Goals**

- Kill the three flake classes at the source: virtual time for class 1, tier isolation for class 2, written contract rules + review enforcement for class 3.
- Make the *defaults* safe: a naive new test or new production timer gets caught mechanically (lint rule, target boundary), not by the next CI red.
- Quantify and regression-guard the attach/supersession TOCTOU residuals that today live only in orchestrator comments.
- Replace tribal rerun lore with named, audited quarantine.

**Non-goals**

- Sharding tests across runners.
- Blanket CI retries for any tier.
- Rewriting healthy tests wholesale (migration is by payoff, not completeness-for-its-own-sake).
- Touching the `-j 2` build cap (separate re-validation candidate; see the comment in `test.yml`).

## 3. Tier taxonomy

Three tiers, defined by what a test may touch:

| Tier | May touch | Scheduling | Retry policy |
|---|---|---|---|
| **1 — deterministic** (~95% of suite) | In-process state only. No real sleeps, subprocesses, tmux, network, or `~/tbd`. Time only via injected clock. | Fully parallel | **Zero.** A red tier-1 test is a bug, full stop. |
| **2 — in-process integration** | Real concurrency, real filesystem in tmp dirs, real git subprocesses. Deadlines only via bounded waits (`ciSafeDeadline` style). | Fully parallel | No blanket retry. A tier-2 test that needs one gets an explicit `.flaky(issue:)` quarantine trait (§7). |
| **3 — live-external** | Real tmux server, real `ps`, spawned processes, the replay firehose. | **Serial, on a quiet machine** | None; generous deadlines instead. |

This deviates from the original roadmap sketch ("tier 2 gets one retry") deliberately: blanket retry hides regressions, quarantine names them.

**Enforcement mechanism = target boundary.** Tier 3 physically moves to a new `TBDDaemonLiveTests` test target (all current live suites are daemon-side; other modules can grow sibling `*LiveTests` targets if ever needed). Tiers 1 and 2 stay co-resident in the existing targets — their distinction is behavioral and enforced by convention + review, since they schedule fine together. The target boundary is the load-bearing one: compiler-enforced, cannot silently zero-match like a `--filter` regex, and gives CI an unambiguous handle. CI does now select targets with `--filter`/`--skip` regexes (§4), so the zero-match hazard is live in the *invocation* even though the boundary itself is sound — which is why the fast pass's second step is expressed as a complement (`--skip`) rather than an enumeration: a target nobody listed still runs.

## 4. CI topology

The existing `test` job keeps one build (no extra runner drawn from the 5-job macOS pool) and splits the test run into three sequential steps:

1. **Fast parallel pass 1/2:** `swift test --parallel -j 2 --filter '^TBDDaemonTests\.'`
2. **Fast parallel pass 2/2:** `swift test --parallel -j 2 --skip '^(TBDDaemonTests|TBDDaemonLiveTests)\.'`
3. **Quiet pass:** the `TBDDaemonLiveTests` target run serially (`--no-parallel`), with the machine otherwise idle.

The fast pass was a single step originally; it was split in two to halve the in-flight test population, because Swift Testing runs every non-serialized test in one process with no concurrency cap and per-test scheduling latency scales with that total. Measured interleaved under induced load with population held constant: p90 26.4 s → 14.6 s, at a cost of +26 s of wall time (the second invocation re-pays SPM's no-op build check and process startup). This is not the cross-runner sharding §1 rejected — one job, one build, two sequential invocations.

Step 2 is expressed as a **complement** (`--skip`) rather than an enumeration of the remaining targets, specifically to preserve §3's fail-safe property: `swift test --filter` exits green on zero matches, so a new test target listed in neither filter would run in no pass at all, and the count floors below cannot catch that (adding a target reduces no existing step's count). As a complement, the three steps partition the package exhaustively by construction and a new target lands in step 2 automatically.

Guard rails:

- Every step parses the executed-test count from output and **fails below a floor** (`swift test --filter`/`--skip` exits green on zero matches; a renamed or collapsed target must not silently fall out of its pass). The floors catch collapse and rename; the complement shape above is what catches an unlisted *new* target.
- Every step gets an explicit `timeout-minutes` so a wedged tmux test — or a wedged clock-driven suite, whose per-test limit is now 4 minutes — cannot eat the job's 6 h default.

PR CI never runs randomized anything. A new scheduled `nightly.yml` workflow (§9) carries fuzzing, the flake-ledger stress loop, and the quarantine audit.

## 5. Clock standardization

Governing rule: **`Duration` is behavior, `Date` is data.**

- **Behavior** — delays, debounces, timers, polling intervals, deadlines: production types take a clock, defaulted so call sites don't change:

  ```swift
  init(..., clock: any Clock<Duration> = ContinuousClock())
  ```

  Tests inject `TestClock` from pointfree's `swift-clocks` (**test-target-only dependency**) and drive time with `await clock.advance(by:)`. A debounce test asserts *exact* virtual timings instead of tolerance windows.

  **Amended by slice C1 (measured):** "no sleeping, no load sensitivity" holds for the *behaviour under test*, not for the process. Observing that the code under test has reached its `sleep` is real task scheduling, so the shared `advanceWhenSuspended` helper polls with a real `Task.sleep` against a deadline; yield-spinning there provably does not converge (a budget of 5000 turned a 17 s run into 577 s and still failed). And because `TestClock.advance(to:)` calls `Task.megaYield()` twice per advance — 20 background-QoS tasks each — a large parallel population of clock-driven tests starves itself. Clock-driven suites are therefore load-**tolerant**, not load-**independent**; `@Suite(.serialized)` is the per-suite remedy. True independence would need a megaYield-free virtual clock replacing `TestClock`.
- **Data** — timestamps that get persisted or compared (`lastUsedAt`, hibernation stamps): the existing lightweight seam, a defaulted `date: Date = Date()` / `now: @Sendable () -> Date` parameter (the `touchLastUsed(at:)` pattern). No clock object needed to stamp a row.
- **`PollerClock` stays untouched** — chunked, suspend-aware wall-deadline sleeping is a genuinely different job (Darwin's `Task.sleep` uses the suspending clock; see its doc comment) — but it stops being the template. A doc comment points new code at the standard seam.

**Enforcement is a ratchet, not a flag day.** A SwiftLint custom rule `no_raw_task_sleep` (same shape as `no_print_in_sources`) forbids `Task.sleep` in `Sources/`. The existing sites get explicit per-line `swiftlint:disable:next` suppressions in the ratchet PR, so every legacy site is greppable and the count only goes down. (`:next`, not `:this`, per the slicing doc's fixed contract; it also matches the house style of every pre-existing suppression in `Sources/`. The trailing prose must be separated by an ASCII `" - "`, not an em-dash: SwiftLint tokenizes everything after the rule name as further rule names unless it sees that separator, which trips `superfluous_disable_command` on every site.) New code cannot add an unseamed sleep without a visible suppression, which the PR review gate treats as a finding.

**Migration order (by flake payoff):**

1. Subsystems behind the known flake ledger: appearance debounce, `DaywatchRunner`, `GitManager`/`Subprocess` timeout machinery, `FileWatcher`.
2. Control-mode/attach ready-timer (precondition for the interleaving harness, §8).
3. The mechanical remainder, in small batches.

**Known failure mode:** a tier-1 test awaiting a `TestClock` sleep that nobody advances hangs forever. Mitigations: suite-level `.timeLimit` traits on migrated suites, and the convention that `advance(by:)` calls sit next to the assertion they unblock.

## 6. Assertion hygiene

Five rules, landing in `Tests/CLAUDE.md` at Stage 0 (the reviewer bot inherits them by reading the file). Each traces to a real flake:

1. **Assert contracts, not incidents.** Membership (`contains`) over `.last`/ordering unless ordering is the documented contract. (Paste-failure flake: `delete-buffer` vs follow-up keystroke are order-independent effects.)
2. **No wall-clock freshness windows.** Bracket with `[before, after]` around the call, or inject the date. (`resolve_success_bumpsLastUsedAt` blew a 5 s window by 0.11 s under load.)
3. **No bare `Task.sleep(for:)` as a synchronization primitive in tests.** Tier 1: `TestClock.advance`. Tiers 2–3: bounded polling with a deadline (`waitFor` style).
4. **Timeout errors must report observed state, not just expected.** (`fileBytesMismatch(expected: 6150, actual: 6150)` was re-reading the file after the deadline and lying; `fileBytesUnmatched(expected:observed:correctPrefix:)` is the corrected shape.)
5. **Bounded polls live in one helper, `pollUntilTrue` (`Tests/TestSupport/BoundedPoll.swift`); a wait's verdict must come from a probe taken *after* the deadline test, never from the loop's exit.** The usual loop tests the deadline first and the condition second, so a resumption that lands past the deadline exits it without looking again and reports "never became true" about a condition that already holds. Corollaries: report elapsed as well as the budget, since the two are indistinguishable in the message but only a gap between them is a scheduling problem; and guard the poll sleep with `Task.isCancelled`, because `try?` cannot tell cancellation from expiry and an unguarded loop busy-spins its whole budget on a cooperative thread. (Nine waits in `EventDrivenTestClockSelfTests` reported a 30 s timeout while every downstream assertion in the same tests passed — the discriminator being that a genuine miss also fails the assertions after the wait.)

## 7. Quarantine and retry metrics

A custom Swift Testing trait:

```swift
.flaky(issue: 501)   // issue number is REQUIRED — no anonymous quarantine
```

Semantics: re-run the test body up to 2 extra times; record a pass-on-retry event; fail outright only if all attempts fail.

Honesty mechanisms so quarantine cannot become a landfill:

- The trait requires an issue number.
- The nightly job audits the quarantine list: a `.flaky` referencing a **closed** issue, or one whose test passed first-try all week, is flagged for removal in the nightly report. Only a `.flaky` still in the tree is flagged: one whose issue number some `.flaky(` in a Swift file under `Tests/` gives as `issue:` and a decimal literal, in comments and strings as well as code. A test with records in the audit's window whose issue numbers no `.flaky(` names is a lifted quarantine, reported as information until those records leave the window; a test whose records carry more than one issue is judged by the newest record's issue that the tree names. If any `.flaky(` gives its issue another way, such as a constant, an expression or a hex literal, or the scan cannot read every file under `Tests/` or meets a symbolic link there, the audit cannot tell, and treats no quarantine as lifted.

Metrics: retry events are written to a JSON artifact per CI run; the nightly job aggregates them into a single rolling tracking-issue comment. That is the entire "dashboard" — no external service.

## 8. Interleaving invariant harness

**Target:** the attach/supersession machinery — the code whose orchestrator comments document accepted TOCTOU residuals and whose hand-enumerated schedule tests were the #415 flake source.

- **Event vocabulary:** the injectable actions the existing fake-correlator seam supports — attach, detach, `%pause`, replay-begin/complete, EOF, successor-attach — plus clock advances. A seeded PRNG (the seed is the test's only input) draws a schedule of N events; the real orchestrator consumes them over the fake correlator with the §5 `TestClock` supplying time. A given seed therefore replays identically, every run, on any machine. **This is why the harness stages after the control-mode clock migration:** without virtual time, seeds aren't reproducible and the harness would be a new flake generator.
- **Invariant oracle**, checked after *every* event (so the failing step is in the failure message, alongside the seed):
  1. Exactly one `continue` per sequence.
  2. No `continue` inside a successor's pause window.
  3. Gate only after own replay.
  4. No EOF delivered to a healthy successor.
- **Failure workflow:** a failing seed is committed to a corpus file (an array of seeds, each with a comment linking the fixing PR). PR CI runs the corpus plus a handful of pinned known-nasty seeds — deterministic, fast, no randomness. The corpus grows only via reproduced failures (a fuzzer's regression corpus, in miniature).
- **Nightly fuzz:** time-boxed (~10 min) randomized-seed run. On failure the workflow opens/updates a GitHub issue containing the seed, step index, and violated invariant — instantly reproducible locally by adding the seed to the corpus.
- **Stretch goal (not MVP):** schedule shrinking via delta-debugging. Seed + step index is usually enough to diagnose.

## 9. Nightly workflow

One scheduled `nightly.yml` job (one macOS slot, off-peak; public-repo minutes are free), three steps:

1. Interleaving fuzz pass (§8) — added in Stage 4; the workflow ships earlier without it.
2. **Flake-ledger stress loop:** the historically flaky suites run repeatedly under induced CPU load (PID-captured cleanup per `Tests/CLAUDE.md` — never `jobs -p`).
3. Quarantine audit (§7).

Failures land as issue comments — never as PR noise.

## 10. Stage plan

Each stage is independently shippable; order front-loads flake payoff per unit effort.

| Stage | Contents | Payoff |
|---|---|---|
| **0** | `TBDDaemonLiveTests` target + two-step CI split + quiet-pass count guard + assertion rules in `Tests/CLAUDE.md` | Contention class contained; hygiene rules live for all future reviews. No production code touched. |
| **1** | `swift-clocks` test-only dep + clock-seam convention + `no_raw_task_sleep` ratchet + migrate the ledger subsystems (debounce, Daywatch, Git/Subprocess timeouts, FileWatcher) — one small PR each | Known repeat-offenders become deterministic; new unseamed sleeps impossible without a visible suppression. |
| **2** | Migrate control-mode/attach timers to injected clock; burn down remaining suppressions in mechanical batches | Wall-clock class structurally dead; harness precondition met. |
| **3** | `.flaky(issue:)` trait + retry-metrics artifact + `nightly.yml` (ledger stress loop, quarantine audit; fuzz slot empty) | Rerun lore replaced by named, audited quarantine; regressions in "fixed" flakes caught nightly, not by the next unlucky PR. |
| **4** | Interleaving harness MVP + corpus in PR CI + nightly fuzz wired into the existing workflow | Attach/supersession TOCTOU residuals quantified and permanently regression-guarded. |

**Dependency edges:** Stage 4 needs Stage 2 (virtual time in the orchestrator). Stage 3's nightly workflow is extended, not created, by Stage 4. Everything else is independent — Stage 0 can land immediately, and Stage 1's per-subsystem PRs can interleave with anything.

## 11. Risks and mitigations

- **TestClock hangs on un-advanced sleeps** → `.timeLimit` traits on migrated suites; advance-next-to-assertion convention (§5).
- **Quiet pass silently runs nothing** → executed-test count guard in CI (§4).
- **Quarantine landfill** → required issue numbers + nightly audit (§7).
- **Harness becomes its own flake source** → hard dependency on virtual time (Stage 2 before Stage 4); PR CI runs only pinned seeds.
- **Lint ratchet friction** → suppressions are pre-seeded on all 59 legacy sites in one mechanical PR; developers only encounter the rule on genuinely new sleeps.
