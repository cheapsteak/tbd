#!/usr/bin/env bash
# scripts/nightly-flake-stress.sh — run the historically flaky suites repeatedly
# under induced CPU load. Step 2 of the nightly workflow
# (docs/specs/2026-07-24-test-hardening-design.md §9).
#
# Each target is attached to an OPEN issue that names the flake. A failure here
# lands as a comment on that issue, so the evidence accumulates where the
# diagnosis lives instead of in a log nobody reads. Two targets: one suite with a
# known flake, and the fast-pass arm, which runs CI's four fast passes as
# `test.yml` runs them, each in its own process (see "THE FAST-PASS ARM" below).
#
# WHAT THIS CANNOT TELL YOU, stated here because the report repeats it and the
# tracking issue repeats it again: CI's nightly runner has 3 cores and runs
# nothing but this.
# The GitManagerTimeout flake's reproduction regime (#503, continued in #961) is
# loadavg ~150 on a 12-core box shared by four agents. A zero-failure night is
# NOT evidence that any of these flakes is fixed — it is one sample from a much
# gentler regime. The word "fixed" does not appear in this script's output by
# design; the numbers it reports are iterations, observed loadavg, and core
# count, so a reader can judge the regime for themselves.
#
# Usage:
#   scripts/nightly-flake-stress.sh [--iterations N] [--spinners K]
#                                   [--target NAME] [--report-dir DIR] [--no-load]
#                                   [--xunit-dir DIR] [--metrics-dir DIR]
#                                   [--log-dir DIR] [--results-tsv FILE]
#                                   [--test ID | --pass-of ID]
#
# Ad hoc targets, used by the flake fixer's verifier (spec §6.2, §6.4). ID is the
# flake ledger's xunit form, <classname>/<name>. Either replaces the TARGETS loop
# with one target, reported to REPORT_DIR/adhoc.md; they exclude each other and
# --target.
#   --test ID      that test alone, executed-test floor 1.
#   --pass-of ID   the filter, parallelism and floor of the CI pass in test.yml
#                  that runs ID, with deadlines sized for a whole pass. The quiet
#                  pass runs without induced load, as it does in CI.
#
# Structured outputs, one per RUN, a run being one `swift test` invocation (the
# flake ledger and the flake fixer's verifier read these instead of console
# text — docs/specs/2026-10-07-flake-autofix-design.md §4.1 and §6.4). Run R of
# iteration i is named for its target T, R = T, except that each pass P of the
# fast-pass arm is a run of its own, R = P/T, so its files sit in a
# subdirectory named for the pass:
#   --xunit-dir DIR      SwiftPM writes DIR/R-i.xml (XCTest cases) AND
#                        DIR/R-i-swift-testing.xml (Swift Testing cases). A
#                        reader that globs only R-i.xml sees no Swift Testing case.
#   --metrics-dir DIR    the run has TBD_RETRY_METRICS_PATH=DIR/R-i.jsonl,
#                        created EMPTY first: the writer opens it only on its first
#                        record, so a missing file would not distinguish "no .flaky
#                        test ran" from "the variable never reached the test process".
#   --log-dir DIR        keep run logs at DIR/R-i.log (default: a mktemp dir).
#   --results-tsv FILE   append one tab-separated row per run, no header:
#                        R iteration PASS|FAIL count rc load1m spinners cores seconds reason
#
# Exit: 0 = every target clean, 1 = at least one target FAILED, 2 = harness error.
#
# KILL DISCIPLINE (Tests/CLAUDE.md "The kill hazards" — every line paid for):
#   - spinner PIDs are CAPTURED AT SPAWN into an array; cleanup kills those only
#   - never `jobs -p` (job control is off in a non-interactive shell)
#   - never `trap 'kill 0'` (signals this shell's own process group)
#   - never `pkill -f <pattern>` (matches sibling worktrees' identical bundles)
#   - the deadline kills the iteration's whole process TREE, leaves first, by
#     walking `pgrep -P` from the captured pid — one level would orphan the
#     grandchild swift-frontend / test bundle under scripts/test.sh
#   - post-cleanup verification is `ps -p <captured pid>`, never `pgrep -x yes`
#   - trap on INT/TERM as well as EXIT, so an externally killed run still cleans up

set -uo pipefail

# Absolute, so the wrapper is found regardless of the caller's cwd.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# target|swift-test-filter-args|floor|issue|description
#
# Floors are MEASURED, never guessed. `swift test --filter` exits GREEN when it
# matches nothing, and the filter matches the TYPE name rather than the @Suite
# display string — so a renamed suite silently runs zero tests and passes. A
# floor copied from a grep of `@Test` is a floor that has never been checked
# against the runner.
#
# Measured 2026-07-27 on this tree (swift 6.3.3, unloaded):
#   GitManagerTimeout   6 tests
#
# The floor sits BELOW that, following test.yml's precedent: it exists to fire
# when a target collapses to near-nothing, not to break every time somebody adds
# or deletes a test. A floor pinned to the exact count would make ordinary test
# churn look like a filter defect. The fast-pass arm's floors are test.yml's own,
# one per pass, read from CI_PASSES below.
#
# No filter carries `-j`: the compile job count belongs to `scripts/swift-safe`,
# which supplies it (2 by default) and refuses a command line asking for more
# than TBD_SWIFT_JOBS allows. A hardcoded `-j 2` here would abort every
# iteration on a box whose owner lowered that bound.
#
# No field may hold a `|` except a filter (spec_field reads one), and not even
# that in TARGETS: the flake ledger reads each line's name and issue with a
# plain `IFS='|' read` (`_targets` in scripts/flake-ledger.py).
#
# THE FAST-PASS ARM. `CIFastPasses` names no filter or floor of its own: its
# filter field is FAST_PASS_ARM and its floor field `per-pass`. Each iteration
# runs every fast pass in CI_PASSES — test.yml's 1a, 1b, 2a and 2b, in
# test.yml's order — as its own `scripts/test.sh` process with that pass's
# filter, floor and own verdict, under the same spinners. Every pass runs even
# when one before it failed, as in test.yml, and the iteration fails when any
# pass does. The quiet pass is not in the arm: CI runs it serially on an idle
# runner.
#
# WHY CI'S PASSES, AND NOT EVERY FAST-PASS TEST IN ONE PROCESS. Every shared
# bound in the suite is sized against CI's passes: `TestDeadlines.saturatedPass`
# is 120 s against a worst healthy pass-2 test of 101.7 s, and `.fastPassBounded`
# is 300 s. One process holding all of them, about 16,700 tests, under this load
# is a regime those bounds do not describe. Runs of every fast-pass test in one
# process under this load, 15 iterations in the `nightly-xunit` artifacts of the
# nights from 2026-12-04 to 2026-12-10, measured passing `@MainActor` app tests
# at a median of 192–330 s and a maximum of 227–390 s an iteration, with
# 2,782–3,032 of about 3,100 over 120 s. A 120 s wait expires there on healthy
# runs: in every failing instance examined, the awaited event arrived after the
# bound and every assertion after the timed-out wait passed. What fails in that
# regime is the bound, not the tests' logic: three of the tests that failed
# there, run at pass scope under the same load in the flake fixer's
# verification runs (47281156013, 47532354665 and 48386507306), did not fail in
# 15 runs. Run as CI runs them, every failure the arm reports is one that can
# occur on CI. What
# the arm does not exercise is every fast-pass test in one process.
#
# WHAT IS NOT MEASURED: the four passes' tail under induced load on the nightly
# runner. The evidence is indirect — the verifier's pass-scope runs under this
# load (above), and CI's unloaded pass-2 tails, 41.0 s in 2a and 37.5 s in 2b.
# After the first nights, read each pass's slowest PASSING test from its
# `nightly-xunit` files, per iteration, and compare it with `saturatedPass`'
# 120 s. A pass whose healthy tests approach 120 s under this load reports
# failures that need a decision about the load or the bound, not a fix PR.
FAST_PASS_ARM=ci-fast-passes
TARGETS=(
  "GitManagerTimeout|--no-parallel --filter ^TBDDaemonLiveTests\\.GitManagerTimeoutTests|3|961|60s hang under load: polled clock handshake starved (#870 moved it to EventDrivenTestClock)"
  "CIFastPasses|$FAST_PASS_ARM|per-pass|962|CI's fast passes under load: 1a, 1b, 2a and 2b as test.yml runs them, each its own process with its own filter and floor"
)

DEFAULT_ITERATIONS=10
# The fast-pass arm runs four passes an iteration, minutes rather than seconds,
# so it gets its own much smaller count, sized from the step budget below.
# `--iterations` does not change it.
FAST_PASS_ARM_ITERATIONS=2
ITERATION_DEADLINE_S=600
# Ad hoc targets (`--test`, `--pass-of`; docs/specs/2026-10-07-flake-autofix-design.md
# §6.2 and §6.4). A test alone must execute at least itself.
TEST_SCOPE_FLOOR=1
# The execution deadline for one whole CI fast pass under induced load, every
# iteration: each pass of the fast-pass arm, and `--pass-of` for a fast pass.
#
# Measured with 3 spinners on a 3-core macOS runner like the nightly's, at pass
# scope, in the Flake fixer workflow's verification runs (47281156013 and
# 47532354665 for 2b, 48386507306 for 2a, five runs each): 2a took 51–63 s a
# run; 2b took 130–175 s, and once 277 s, on the first run after a build.
# Passes 1a and 1b are not measured under load. Unloaded, on recent green
# `main` Test runs, the four steps take 1a 56–107 s (107 s in run
# 47223197334), 1b 82–133 s, 2a 46–87 s and 2b 62–159 s.
#
# ONE BUDGET, FIRST ITERATION INCLUDED. The first run after a build carries a
# warm-up of about 115–170 s (flake-autofix spec §9). The slowest first run
# measured with it, 277 s, and every pass's estimate below with 170 s added stay
# under 600 s, so a first iteration needs no budget of its own, and a larger
# one would cost the step's budget below more than it buys. 600 s is more than
# twice the slowest pass measured under load.
#
# WHAT A WEDGE COSTS. A run is killed only at its outer deadline,
# governed_outer_deadline: the lock-wait allowance SWIFT_LOCK_TIMEOUT_S, plus
# the execution budget, plus the grace, 1800 + 600 + 30 = 2430 s. Nothing else
# on the nightly runner holds the build lock, so no run there waits for it, yet
# a wedged run is still killed only after all 2430 s: about 40 minutes, though
# its pass's budget is 600 s. Wedged runs at that outer deadline on the
# nightly runner (runs of every fast-pass test in one process, on 2026-12-02,
# 12-03, 12-05, 12-08 and 12-10) cost 44.2–44.4 minutes, 9% over 2430 s,
# because the deadline counts turns of a `sleep 1` loop and those run long
# under load.
#
# WHAT THE NIGHTLY STEP'S 120 MINUTES HOLD. `nightly.yml` runs the build,
# GitManagerTimeout's 10 iterations and this arm in one step with
# `timeout-minutes: 120`. An overrun ends the step before the arm writes its
# report, and the report step then posts only what the night left. When no
# target wrote a report, it takes the failed step for a harness error and posts
# the whole stress log to #519 as "FAILED without producing a target report
# (harness error)": so it did on the two nights that timed out, 46840468647
# and 47111057645, when GitManagerTimeout was clean. When GitManagerTimeout did
# write its report, that report alone is posted, and the arm's failures that
# night reach no issue. No deadline here can bound the step: at their outer
# deadlines, its 10 + 4 × 2 = 18 runs would take over twelve hours. The sizing
# is for a healthy night and a night with one wedged run. In minutes, the build
# and GitManagerTimeout measured over the eight nightly runs from 2026-12-02 to
# 2026-12-10 (46840468647 to 48446224311), the arm estimated:
#
#   build                                     33.0   slowest of 21.0–33.0
#   GitManagerTimeout, 10 runs                 4.4   slowest of 2.1–4.4
#   arm, 2 iterations of 4 passes             33.2   top-of-spread estimate, 18.0 + 15.2
#   healthy night                             70.6
#   one wedged run                            44.4   slowest of 44.2–44.4
#   night with one wedged run                115.0   at the estimate
#
# The arm's figure is an estimate at the top of the observed spread, not a
# bound: two of its four passes have never run under load. A warm iteration is
# 2a's 63 s and 2b's 175 s as measured, plus 1a and 1b at their slowest
# unloaded times scaled by how much slower 2b runs under load. That ratio is
# loose: it comes from one pass, 2b, whose unloaded step alone spans 62–159 s,
# so 2b's 130–175 s under load is 0.8 to 2.8 times its unloaded time,
# depending on which runs are compared. The estimate takes 2.8, which makes
# 1a 300 s and 1b 372 s, and a warm iteration 300 + 372 + 63 + 175 = 910 s,
# 15.2 minutes; the first iteration adds the 170 s warm-up, 18.0 minutes.
# The 115.0 counts the wedge on top of every healthy run, so it overstates a
# night whose wedged run would have taken minutes healthy.
#
# THE CONDITION FOR A THIRD ITERATION. A night with one wedged run fits while
# the arm takes at most 120 − 33.0 − 4.4 − 44.4 = 38.2 minutes. With F the
# minutes of the arm's first iteration and W those of a later one, observed on
# the nightly runner (each pass's console line prints its seconds), two
# iterations fit while F + W ≤ 38.2 and three while F + 2W ≤ 38.2. Raise
# FAST_PASS_ARM_ITERATIONS to 3 once the slowest night observed meets the
# second; the estimate above, 18.0 + 2 × 15.2 = 48.4, does not. A night with
# two wedged runs overruns the step at any count: on 2026-12-02 and 2026-12-03,
# a wedged run of every fast-pass test in one process was followed by another
# that had not finished when the step's timeout ended it.
PASS_DEADLINE_S=600
# The quiet pass is not in the arm: its healthy CI run takes about 2 minutes.
QUIET_FIRST_ITERATION_DEADLINE_S=1800
QUIET_ITERATION_DEADLINE_S=900
BUILD_DEADLINE_S=1800
SWIFT_LOCK_TIMEOUT_S=1800
SWIFT_DEADLINE_GRACE_S=30

# THE REMOTE VERIFICATION VALVE IS TURNED OFF FOR EVERY RUN THIS HARNESS
# GOVERNS, AND THE RIGHT FIX WAS "DON'T", NOT "WIDEN THE DEADLINE".
# (docs/specs/2026-08-16-remote-verification-valve-design.md.)
#
# `scripts/test.sh` opts into the valve when `TBD_REMOTE_VERIFY=1` is in its
# environment, and this harness invokes `test.sh`. So a night started from a shell
# that had the valve exported would route iterations to GitHub — and that is wrong
# on the merits before it is wrong on any deadline:
#
#   THIS HARNESS MEASURES LOCAL FLAKINESS UNDER CONTENTION. That is its entire
#   purpose: reproduce the regime the GitManagerTimeout flake (#503, continued in
#   #961) was characterised in — spinners pinning the cores, several agents'
#   compiles queueing on the machine-global lock — and see which suites come apart
#   under it. An iteration that leaves the local queue and gets its verdict from a
#   quiet CI runner measures NOTHING this program was built to measure, and it
#   scores a green for a regime nobody was testing.
#
# Two concrete ways the routed iteration also breaks the reporting, recorded so
# nobody "fixes" them by widening a bound instead:
#
#   THE OUTER DEADLINE CANNOT COVER A ROUND TRIP. `governed_outer_deadline` is
#   sized for lock wait + local execution — 1800 + 600 + 30 = 2430s. A valve round
#   trip is the yield (up to 300s), then correlating the dispatched run (up to
#   180s), then the run itself (ceiling ~2700s): past 3100s. The iteration is
#   killed at 2430, scored rc=124, and reported as "FAIL wedged" — a false red
#   attributed to a wedged test, which is exactly the diagnosis this harness exists
#   to produce truthfully.
#
#   THE SIGNATURES WOULD NAME THE WRONG TESTS. `failing_tests_from` greps the
#   iteration log for failure markers, and on the narrowed-red path the valve
#   prints the WHOLE suite's failures into that same log before the local re-run
#   happens. A failing iteration's "Signatures" block would then name tests outside
#   the target's filter and attach them to that target's GitHub issue.
#
# `TBD_REMOTE_VERIFY=0` because `test.sh` tests it against the literal `1`;
# clearing `TBD_SWIFT_QUEUE_YIELD_SECONDS` because it is a documented `swift-safe`
# knob in its own right, and an inherited one would make the test leg yield 76
# with the valve off — a status `test.sh` then propagates, and `judge_iteration`
# reads as a truncated log. Both are ASSIGNED rather than left alone: an inherited
# value must not decide what this harness measures.
NO_VALVE_ENV=(TBD_REMOTE_VERIFY=0 TBD_SWIFT_QUEUE_YIELD_SECONDS=)

# THE FAILURE GLYPH IS PINNED TO `✘` FOR EVERY ITERATION. `failing_tests_from`
# recognises a Swift Testing failure line by the `✘ ` it begins with, and Swift
# Testing prints a different glyph on a Mac that has the SF Pro font: it uses an
# SF Symbols private-use character (U+100884 for a failure, followed by two
# spaces) whenever /Library/Fonts/SF-Pro.ttf exists, whether or not anyone
# reads the output in a terminal. SF Pro is a separate download that developer
# Macs often carry, while CI's runner logs hold the plain `✘`, so without the
# pin a local iteration's block would name no failing test. Swift Testing
# reads `SWT_SF_SYMBOLS_ENABLED` as a flag, where `0` turns the SF Symbols off
# (`Event.ConsoleOutputRecorder.Options.for(_:)` in swift-testing). Nothing but
# Swift Testing reads the variable, so no test can observe the pin. It is
# ASSIGNED, as the valve's variables are, so an inherited value cannot decide
# what the logs look like. Colour is not pinned: `NO_COLOR` is a convention
# that any tool a test spawns may honour, so the selection removes colour codes
# instead and the tests run in the environment they always get.
TEST_OUTPUT_ENV=(SWT_SF_SYMBOLS_ENABLED=0)

SPINNER_PIDS=()
REPORT_DIR=""
FAILED_TARGETS=0
NCPU=""

# Structured per-iteration outputs; each is off when empty. See the Usage block.
XUNIT_DIR=""
METRICS_DIR=""
LOG_DIR=""
RESULTS_TSV=""
ITER_METRICS_PATH=""   # set per iteration by run_target when METRICS_DIR is set

# Set by pass_spec_of / adhoc_test_spec for an ad hoc target; empty otherwise.
ADHOC_FIRST_DEADLINE_S=""
ADHOC_DEADLINE_S=""
ADHOC_INDUCE_LOAD=1

die() { echo "nightly-flake-stress: $*" >&2; exit 2; }

# --- ad hoc targets: one test, or the CI pass that contains it ----------------
#
# THREE SPELLINGS OF ONE TEST. IDs on this script's command line are the flake
# ledger's xunit form, `<classname>/<name>`, where classname is the module and
# every enclosing suite joined by `.`. SwiftPM's `--filter` — and therefore CI's
# pass regexes — match a different string: the module and the FIRST suite joined
# by `.`, every further suite after a `/`, and a test outside any suite as
# `<module>.<name>` (spec §4.2). So every ID is converted before anything is
# matched against it. This mirrors `flake_lib.filter_id`.
#   M.S/f()    -> M.S/f()        top-level suite: the two forms agree
#   M.A.B/f()  -> M.A/B/f()      nested suite
#   M/f()      -> M.f()          no suite
filter_form_of() {
  local id="$1" classname name module rest
  name="${id##*/}"; classname="${id%/*}"
  module="${classname%%.*}"
  if [[ "$classname" == "$module" ]]; then
    printf '%s.%s' "$module" "$name"
    return
  fi
  rest="${classname#*.}"
  # `tr`, not `${rest//./\/}`: bash 3.2 keeps the backslash in that replacement.
  printf '%s.%s/%s' "$module" "$(printf '%s' "$rest" | tr . /)" "$name"
}

# `^<form>(/|$)`, the filter form with every ERE metacharacter escaped (spec
# §6.4). The start anchor stops a match inside a longer ID; the trailing group
# stops `testFoo` (an XCTest name, which has no `()`) from also matching
# `testFooBar`, while still allowing a trailing source-location component.
# (Not named `test_…`: the harness runs every function with that prefix.)
exact_id_filter() {
  printf '^%s(/|$)' "$(filter_form_of "$1" | sed -e 's/[][\.^$*+?(){}|]/\\&/g')"
}

# The TARGETS-format line for `--test ID`: that test alone, floor 1.
adhoc_test_spec() {
  ADHOC_FIRST_DEADLINE_S=""; ADHOC_DEADLINE_S=""; ADHOC_INDUCE_LOAD=1
  printf 'Test|--filter %s|%s|adhoc|ad hoc: %s alone\n' "$(exact_id_filter "$1")" "$TEST_SCOPE_FLOOR" "$1"
}

# THE CI PASSES, AS DATA: name|floor|swift-test args. These are `test.yml`'s five
# `scripts/ci/watched-test-pass.sh` invocations with CI's single quotes removed
# and the args that do not decide which tests run or how dropped:
# `--fingerprint` (it guards the developer's home directories), `--skip-build`
# (CI builds once in a step of its own, and this script builds before its first
# iteration — carrying the flag here would test whatever bundle the tree last
# built), CI's build flags (below) and the `--xunit-output` pair (this script
# adds its own).
#
# CI's build flags are the `test` job's CI_SWIFTPM_FLAGS, which every pass
# spells as the one word CI_SWIFTPM_FLAGS_WORD. They make CI compile with less
# debug information than SwiftPM's default, and this script keeps the default:
# it runs on developer machines as well as in the nightly, and its build and its
# iterations must agree. Its iterations run without `--skip-build`, so an
# iteration carrying flags its build did not use would compile the whole package
# again. The flags belong to how CI builds, never to which tests a pass runs.
#
# `check_pass_table` compares this table with the invocations parsed out of
# `test.yml`, line by line and in order, and the `script-harnesses` job runs
# that check, so a CI pass that changes or moves without this table changing
# fails. The fast-pass arm and `--pass-of` both read their passes from here.
# shellcheck disable=SC2016 # the workflow's own text, matched literally
CI_SWIFTPM_FLAGS_WORD='"${swiftpm_flags[@]}"'
CI_PASSES=(
  "fast-pass-daemon-a|1200|--parallel --filter ^TBDDaemonTests\\.[A-O]"
  "fast-pass-daemon-b|1500|--parallel --filter ^TBDDaemonTests\\. --skip ^TBDDaemonTests\\.[A-O]"
  "fast-pass-app-a|1400|--parallel --filter ^TBDAppTests\\.[A-P]"
  "fast-pass-app-b|3200|--parallel --skip ^(TBDDaemonTests\\.|TBDDaemonLiveTests\\.|TBDAppTests\\.[A-P])"
  "quiet-pass|35|--filter ^TBDDaemonLiveTests\\. --no-parallel"
)

# True when SwiftPM, given these args, would run the test whose filter form is
# $1: some `--filter` matches (or there is none) and no `--skip` does.
# `LC_ALL=C` because `[A-O]` and `[A-P]` are code-point ranges in SwiftPM's
# matcher but collation ranges in some bash locales, where they also admit
# lowercase letters.
pass_runs() {
  local id="$1" LC_ALL=C
  local -a parts
  read -r -a parts <<< "$2"
  local i has_filter=0 matched=0
  for ((i = 0; i < ${#parts[@]}; i++)); do
    case "${parts[i]}" in
      --filter) has_filter=1; [[ "$id" =~ ${parts[i + 1]} ]] && matched=1 ;;
      --skip)   [[ "$id" =~ ${parts[i + 1]} ]] && return 1 ;;
    esac
  done
  [[ "$has_filter" -eq 0 || "$matched" -eq 1 ]]
}

# The TARGETS-format line for `--pass-of ID`: the CI pass that runs ID, found by
# applying each pass's own filter and skip regexes to the ID's filter form, as
# SwiftPM does in CI. So a test outside any suite
# (`TBDDaemonTests/nilPreferredKeepsOrder()`, filter form
# `TBDDaemonTests.nilPreferredKeepsOrder()`) lands in 1b exactly as in CI, and a
# nested suite lands with its top-level parent. The passes partition the package;
# an ID that lands in no pass or in two is an error, never a guess.
#
# Also sets the ad hoc deadlines, and turns induced load OFF for the quiet pass:
# CI runs that pass serially on an otherwise quiet runner, and a failure that
# only spinners produce is not the flake the ledger saw there.
pass_spec_of() {
  local id="$1" form entry name floor args found=""
  form="$(filter_form_of "$id")"
  for entry in "${CI_PASSES[@]}"; do
    IFS='|' read -r name floor args <<< "$entry"
    pass_runs "$form" "$args" || continue
    [[ -z "$found" ]] || { echo "nightly-flake-stress: $id is run by two CI passes ($found, $name)" >&2; return 1; }
    found="$name|$floor|$args"
  done
  [[ -n "$found" ]] || { echo "nightly-flake-stress: no CI pass runs $id" >&2; return 1; }
  IFS='|' read -r name floor args <<< "$found"
  if [[ "$name" == quiet-pass ]]; then
    ADHOC_FIRST_DEADLINE_S="$QUIET_FIRST_ITERATION_DEADLINE_S"; ADHOC_DEADLINE_S="$QUIET_ITERATION_DEADLINE_S"
    ADHOC_INDUCE_LOAD=0
  else
    ADHOC_FIRST_DEADLINE_S="$PASS_DEADLINE_S"; ADHOC_DEADLINE_S="$PASS_DEADLINE_S"
    ADHOC_INDUCE_LOAD=1
  fi
  printf 'Pass-%s|%s|%s|adhoc|the CI pass %s, which runs %s\n' "$name" "$args" "$floor" "$name" "$id"
}

# The fast-pass arm's runs, one `name|floor|args` line per pass, in CI_PASSES'
# order, which is test.yml's: every CI pass but the quiet one.
fast_passes() {
  local entry
  for entry in "${CI_PASSES[@]}"; do
    [[ "${entry%%|*}" == quiet-pass ]] || printf '%s\n' "$entry"
  done
}

# The execution deadline for iteration $1 of the current target.
iteration_deadline_for() {
  if [[ "$1" -eq 1 && -n "$ADHOC_FIRST_DEADLINE_S" ]]; then
    echo "$ADHOC_FIRST_DEADLINE_S"
  elif [[ -n "$ADHOC_DEADLINE_S" ]]; then
    echo "$ADHOC_DEADLINE_S"
  else
    echo "$ITERATION_DEADLINE_S"
  fi
}

# Whether to start spinners: the caller asked for load ($1) and the target allows it.
should_induce_load() {
  [[ "$1" -eq 1 && "$ADHOC_INDUCE_LOAD" -eq 1 ]]
}

# `name|floor|args` for each `scripts/ci/watched-test-pass.sh` invocation in a
# workflow file, in the CI_PASSES form: continuation lines joined, CI's single
# quotes removed, and `--fingerprint`, `--skip-build`, CI's build flags and the
# xunit args dropped.
pass_table_from_workflow() {
  local joined name floor args tok skip_next
  local -a parts kept
  while IFS= read -r joined; do
    joined="$(printf '%s' "$joined" | sed "s/--floor-message '[^']*'//")"
    name="$(printf '%s' "$joined" | sed -n 's/.*--name \([^ ]*\).*/\1/p')"
    floor="$(printf '%s' "$joined" | sed -n 's/.*--floor \([0-9]*\).*/\1/p')"
    args="${joined#* -- }"
    args="${args//\'/}"
    read -r -a parts <<< "$args"
    kept=(); skip_next=0
    for tok in ${parts[@]+"${parts[@]}"}; do
      if [[ "$skip_next" -eq 1 ]]; then skip_next=0; continue; fi
      case "$tok" in
        --fingerprint|--skip-build|--experimental-xunit-message-failure) ;;
        "$CI_SWIFTPM_FLAGS_WORD") ;;
        --xunit-output) skip_next=1 ;;
        *) kept+=("$tok") ;;
      esac
    done
    printf '%s|%s|%s\n' "$name" "$floor" "${kept[*]:-}"
  done < <(awk '
    /^[ \t]*scripts\/ci\/watched-test-pass\.sh/ { acc = ""; on = 1 }
    on {
      line = $0
      cont = sub(/\\[ \t]*$/, "", line)
      acc = acc " " line
      if (!cont) { print acc; on = 0 }
    }' "$1")
}

# Exit 1, printing the difference, when CI_PASSES and the workflow disagree,
# order included: the fast-pass arm runs the passes in this table's order and
# promises test.yml's.
check_pass_table() {
  local ours theirs
  ours="$(printf '%s\n' "${CI_PASSES[@]}")"
  theirs="$(pass_table_from_workflow "$1")"
  if [[ -z "$theirs" || "$ours" != "$theirs" ]]; then
    echo "nightly-flake-stress: CI_PASSES does not match the watched-test-pass.sh invocations in $1" >&2
    diff <(printf '%s\n' "$ours") <(printf '%s\n' "$theirs") >&2
    return 1
  fi
}

# --- per-iteration arguments and results --------------------------------------

# Word-split a filter string into one arg per line WITHOUT pathname expansion.
# `read -a` splits on IFS and never globs; an unquoted `$filter` would, and
# `^TBDDaemonTests\.[A-O]` is a glob that a file of a matching name in the cwd
# would silently replace.
filter_args_of() {
  local -a parts
  read -r -a parts <<< "$1"
  # Guarded: an empty filter leaves no parts, which bash 3.2 calls unbound.
  printf '%s\n' ${parts[@]+"${parts[@]}"}
}

# The extra `swift test` args for iteration $2 of run $1, one per line. A run of
# the fast-pass arm is `<pass>/<target>`, so its files land in a directory named
# for the pass (run_once creates it).
iteration_args() {
  local name="$1" i="$2"
  [[ -n "$XUNIT_DIR" ]] || return 0
  printf '%s\n' --xunit-output "$XUNIT_DIR/$name-$i.xml" --experimental-xunit-message-failure
}

# Append one iteration's row to RESULTS_TSV (no-op when unset). `count` is the
# executed-test count when the verdict carried one, else empty.
record_result() {
  local name="$1" i="$2" verdict="$3" rc="$4" load="$5" spinners="$6" cores="$7" seconds="$8"
  [[ -n "$RESULTS_TSV" ]] || return 0
  local kind="${verdict%% *}" reason="${verdict#* }" count=""
  if [[ "$kind" == PASS ]]; then
    count="$reason"
  else
    count="$(printf '%s' "$reason" | sed -n 's/.*with \([0-9]*\) tests.*/\1/p; s/^ran \([0-9]*\) tests.*/\1/p' | head -1)"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$name" "$i" "$kind" "$count" "$rc" "$load" "$spinners" "$cores" "$seconds" "$reason" >> "$RESULTS_TSV"
}

# --- load generation ----------------------------------------------------------

start_spinners() {
  local count="$1" i
  for ((i = 0; i < count; i++)); do
    yes > /dev/null 2>&1 &
    SPINNER_PIDS+=("$!")          # captured at spawn — the only reliable handle
  done
  echo "load: started ${#SPINNER_PIDS[@]} spinner(s) [pids: ${SPINNER_PIDS[*]:-}]"
}

stop_spinners() {
  local pid leaked=0
  for pid in "${SPINNER_PIDS[@]:-}"; do
    [[ -n "$pid" ]] && kill "$pid" 2>/dev/null
  done
  sleep 0.5
  # VERIFY, by captured PID. `pgrep -x yes` would answer a different question:
  # a sibling worktree's spinners are not ours to count or to kill.
  for pid in "${SPINNER_PIDS[@]:-}"; do
    [[ -n "$pid" ]] || continue
    if ps -p "$pid" >/dev/null 2>&1; then
      echo "load: WARNING spinner $pid survived SIGTERM, sending SIGKILL" >&2
      kill -9 "$pid" 2>/dev/null
      leaked=$((leaked + 1))
    fi
  done
  [[ ${#SPINNER_PIDS[@]} -gt 0 ]] && echo "load: stopped ${#SPINNER_PIDS[@]} spinner(s), $leaked needed SIGKILL"
  SPINNER_PIDS=()
}

cleanup() {
  local rc=$?
  stop_spinners
  exit "$rc"
}
trap cleanup EXIT INT TERM

# --- bounded execution --------------------------------------------------------

# Every descendant of $1, deepest first, one PID per line. `pgrep -P` walks the
# parent-PID edge only — it is NOT `pkill -f <pattern>`, which matches a sibling
# worktree's identically-named bundles (Tests/CLAUDE.md "The kill hazards").
descendants_of() {
  local pid="$1" child
  for child in $(pgrep -P "$pid" 2>/dev/null); do
    descendants_of "$child"
    echo "$child"
  done
}

# Signal $1 to the whole tree rooted at $2, leaves first so nothing is orphaned
# by the death of its parent.
kill_tree() {
  local sig="$1" root="$2" pid
  for pid in $(descendants_of "$root"); do
    kill "-$sig" "$pid" 2>/dev/null
  done
  kill "-$sig" "$root" 2>/dev/null
}

# Run a command with an OUTER deadline. `.clockDriven` was measured failing to
# bound a hang (it sat past 10 minutes with the trait applied), so a stress
# harness cannot delegate its hang-guard to a test trait. Returns 124 on deadline.
run_with_deadline() {
  local deadline_s="$1" log="$2"; shift 2
  "$@" > "$log" 2>&1 &
  local pid=$!
  local waited=0
  while kill -0 "$pid" 2>/dev/null; do
    if [[ "$waited" -ge "$deadline_s" ]]; then
      # The WHOLE tree, not `pkill -P "$pid"`. $pid is `scripts/test.sh`, so
      # `swift test` is its child and swift-frontend / the test bundle are
      # GRANDchildren — one level of `pkill -P` leaves exactly the CPU burners
      # this harness exists to control orphaned to launchd. Re-enumerated
      # before the KILL pass because the TERM pass reparents survivors.
      kill_tree TERM "$pid"
      sleep 2
      kill_tree KILL "$pid"
      wait "$pid" 2>/dev/null
      return 124
    fi
    sleep 1
    waited=$((waited + 1))
  done
  wait "$pid"
  return $?
}

governed_outer_deadline() {
  local command_deadline_s="$1"
  echo $((SWIFT_LOCK_TIMEOUT_S + command_deadline_s + SWIFT_DEADLINE_GRACE_S))
}

# The command deadline starts only after swift-safe wins the machine-global
# compile slot. The outer harness deadline must therefore cover both phases;
# otherwise ordinary contention is mislabeled as a wedged test.
run_governed_swift() {
  local command_deadline_s="$1" log="$2"; shift 2
  local outer_deadline_s; outer_deadline_s="$(governed_outer_deadline "$command_deadline_s")"
  run_with_deadline "$outer_deadline_s" "$log" env \
    "${NO_VALVE_ENV[@]}" \
    TBD_SWIFT_LOCK_TIMEOUT_SECONDS="$SWIFT_LOCK_TIMEOUT_S" \
    "$SCRIPT_DIR/swift-safe" "$@"
}

# Same governance as `run_governed_swift`, but through `scripts/test.sh` so the
# run is also fenced off the developer's real `~/tbd`, `~/.claude` and
# `~/.codex`. The two wrappers are orthogonal and stack: `test.sh` sets the
# fence, pins `TBD_SWIFT_LOCK_PATH` at the shared machine-global lock so its
# scratch `TBD_HOME` cannot turn that lock private, and then invokes SwiftPM via
# `swift-safe` — so the admission lock and the lock-timeout env var below apply
# exactly as they do to `run_governed_swift`. That matters most here: an
# iteration that took a private lock would run its whole compile alongside every
# sibling worktree's, which is the load this harness is trying to CONTROL rather
# than add to. This harness is documented for local use, where an unfenced run
# would write into the real config dirs.
#
# `NO_VALVE_ENV` matters most on THIS leg, because `test.sh` is the only caller
# that opts into the remote verification valve. See its definition above for why
# an iteration must never route.
#
# `ITER_METRICS_PATH`, when run_target set it, reaches the test process as
# `TBD_RETRY_METRICS_PATH` — the only way `.flaky` writes a record.
#
# `TEST_OUTPUT_ENV` is applied on this leg only, the one whose log
# `failing_tests_from` reads; see its definition above.
run_governed_fenced() {
  local command_deadline_s="$1" log="$2"; shift 2
  local outer_deadline_s; outer_deadline_s="$(governed_outer_deadline "$command_deadline_s")"
  run_with_deadline "$outer_deadline_s" "$log" env \
    "${NO_VALVE_ENV[@]}" \
    "${TEST_OUTPUT_ENV[@]}" \
    ${ITER_METRICS_PATH:+"TBD_RETRY_METRICS_PATH=$ITER_METRICS_PATH"} \
    TBD_SWIFT_LOCK_TIMEOUT_SECONDS="$SWIFT_LOCK_TIMEOUT_S" \
    "$SCRIPT_DIR/test.sh" "$@"
}

# The 1-MINUTE load average, which LAGS: measured here, the first iterations
# after starting 6 spinners still reported ~7 while the run finished at ~24. It
# is reported as `load1m` everywhere so nobody reads an early figure as the load
# the iteration actually ran at. The induced-spinner count is the non-lagging
# half of the picture, so both are always printed together.
loadavg() { uptime | sed -n 's/.*load averages*: *\([0-9.]*\).*/\1/p'; }

# --- one iteration ------------------------------------------------------------

# Verdict is (summary present) AND (count >= floor) AND (rc == 0). Never rc alone.
# Echoes "PASS <count>" or "FAIL <reason>".
judge_iteration() {
  local rc="$1" log="$2" floor="$3" deadline_s="${4:-$ITERATION_DEADLINE_S}"
  local count
  count="$(grep -oE 'Test run with [0-9]+ tests?' "$log" | grep -oE '[0-9]+' | head -1)"

  if [[ "$rc" -eq 124 ]]; then
    echo "FAIL wedged — no completion within the governed outer deadline (lock wait + ${deadline_s}s execution budget + grace)"
    return
  fi
  # A TRUNCATED LOG IS A FAILURE, NOT A PASS. A wedged run exits with no summary
  # line and no seed, and a naive rc==0 check scores it green. This program hit
  # that repeatedly; it is the single most important line in this file.
  if [[ -z "$count" ]]; then
    echo "FAIL no 'Test run with N tests' summary — truncated log or wedged run (rc=$rc)"
    return
  fi
  if [[ "$count" -lt "$floor" ]]; then
    echo "FAIL ran $count tests, below the measured floor of $floor — the filter matched less than it should (it exits GREEN on zero matches)"
    return
  fi
  if [[ "$rc" -ne 0 ]]; then
    echo "FAIL rc=$rc with $count tests executed"
    return
  fi
  echo "PASS $count"
}

# THE ASSERTION LINES ARE THE PAYLOAD; THE SUITE LINES ARE A SUMMARY. Budget
# them separately, because a single shared cap filled in sort order discards
# exactly the wrong half. `✘ Suite` sorts ahead of `✘ Test` lexicographically,
# so on an iteration with twelve or more failing suites a single `sort -u |
# head -12` spent the entire budget on `✘ Suite "X" failed after N seconds with
# K issues` lines and cut every line naming an assertion. That is not
# hypothetical: two flakes were reported on 28 and 24 nights apiece and the
# ledger never once named a failing assertion, so the diagnosis had to be
# reconstructed from issue counts and suite durations. A whole CI pass is the
# run that hurts most, since it is also the one most likely to have many suites
# red at once.
#
# The total is bounded PER FAILING RUN: at most SIGNATURE_DETAIL_LINES +
# SIGNATURE_SUITE_LINES lines of each failing run's log reach the report, and a
# target's report is one GitHub comment. So the comment grows with the failing
# runs, and the fast-pass arm has 4 × FAST_PASS_ARM_ITERATIONS of them. One
# nightly report measured 9,173 characters for 3 failing runs, about 3,060 a
# run; at that density the arm's worst night, all 8 runs failing, comes to
# about 24,500 characters, under GitHub's 65,536-character limit on a comment.
SIGNATURE_DETAIL_LINES=12
SIGNATURE_SUITE_LINES=4

# A FAILURE LINE IS RECOGNISED BY HOW IT STARTS, NEVER BY A WORD INSIDE IT. A
# test's name is free text, repeated on every line the test prints, and dozens
# of this suite's display names contain "failed". A pattern that looks for
# "failed" anywhere in a line therefore selects `✔ Test "a connect that merely
# failed establishes nothing" passed after 34.216 seconds.` and that test's
# `◇ … started.` line, and one that looks anywhere for "Expectation failed" or
# the `✘` glyph does the same to a name containing those. Such lines sort
# ahead of most real failures and fill the detail budget: one night's block
# held twelve passing and starting lines and never named the one test that
# failed, nor its assertion. So, with colour codes and leading whitespace
# removed, a line qualifies only when it begins with one of these, and a
# passing (`✔`), starting (`◇`) or known-issue (`━`) line begins with none of
# them, whatever its test is called:
#   - `✘ ` — Swift Testing's failure glyph, which `TEST_OUTPUT_ENV` pins. It
#     begins every line Swift Testing prints for a recorded issue (`✘ Test f()
#     recorded an issue at File.swift:L:C: Expectation failed: …`, or for a
#     parameterised test `✘ Test "…" recorded an issue with 2 arguments a → 1,
#     b → 2 at …: Time limit was exceeded: 300.000 seconds`), a failed test
#     (`✘ Test "…" failed after N seconds with K issues.`, or `✘ Test "…"
#     with 2 test cases failed after …`), a failed suite, and a failed run.
#   - `Test Case '-[M.C testX]' failed (N seconds).` — an XCTest case failing.
#     Some suites are XCTestCase classes, and XCTest prints no glyph.
#   - `Test Suite 'C' failed at <time>.` — an XCTest suite failing.
#   - `/path/File.swift:L: error: -[M.C testX] : <assertion>` — the issue an
#     XCTest case records. The path is absolute because XCTest's assertions
#     default `file:` to `#filePath`. An issue with no source location, such
#     as an error the test method throws, names the file `<unknown>`:
#     `<unknown>:0: error: -[M.C testX] : failed: caught error: "…"`.
#   - `Module/File.swift:L: Precondition failed` — the Swift runtime's crash
#     line. A test that traps takes the whole test process down before the
#     test reports, so the test that was running prints no `✘` line, and this
#     line is the one that names the cause. The runtime writes the file and
#     line, then one of three kinds: `Fatal error` (`fatalError`,
#     `preconditionFailure`, `assertionFailure`, a nil unwrapped, an index out
#     of range), `Precondition failed` (`precondition`) or `Assertion failed`
#     (`assert`), then `: <message>` only when there is a message. A bare
#     `precondition`, such as NIO's check that code runs on its event loop,
#     ends the line at the kind. With no file the runtime writes `<kind>:
#     <message>`. The file part is one word, so a test whose name holds a kind
#     does not qualify: its line begins with a glyph and a space.
# `failing_lines` in scripts/flake-verify.py selects these five forms with the
# same expression, character for character, as its STRESS_FAILURE_FORMS, and
# adds build and tool errors to them.
SIGNATURE_FAILURE_ERE="^✘ |^Test Case '.*' failed \(|^Test Suite '.*' failed at |^(/.+|<unknown>):[0-9]+: error: -\[[^]]+] : |^([^ ]+: )?(Fatal error|Precondition failed|Assertion failed)(:|$)"
# THE COLOUR CODES COME OUT BEFORE A LINE IS LOOKED AT. Swift Testing colours
# its glyphs when three things hold: its output goes to a pipe, which is how
# `swift test` runs it; TERM is set to anything but `dumb`, as it is in a
# developer's shell; and NO_COLOR is unset. The line then reads
# `ESC[91m✘ESC[0m Test …` and begins with no `✘`. Each colour code is an SGR
# escape sequence, ESC `[` parameters `m`. `failing_lines` in
# scripts/flake-verify.py removes the same sequences with the same expression,
# its SGR_ESCAPE.
SIGNATURE_SGR_ERE=$'\033''\[[0-9;]*m'
# The summary lines: a suite's verdict, from either framework, and the whole
# run's. They name no test and carry no assertion, so they draw on the smaller
# budget and can never take a detail line's place.
SIGNATURE_SUMMARY_ERE="^✘ Suite |^✘ Test run with |^Test Suite '"

failing_tests_from() {
  # The failure lines of Swift Testing and XCTest, deduplicated, partitioned by
  # kind, and each partition capped so one bad run cannot produce a comment
  # nobody will read. The priority is stated here rather than inherited from
  # the glyph's sort order.
  #
  # Every step runs with LC_ALL=C and compares bytes. A test can print bytes
  # that are not UTF-8. Under a UTF-8 locale, macOS's `sed` stops at the first
  # such line ("illegal byte sequence"), losing every failure line after it,
  # and GNU `grep` withholds a matching line that contains such bytes. In bytes,
  # the `✘` in these expressions is the three bytes it is in this file, and
  # matches them.
  #
  # Every `grep` takes `-a` and reads its input as text. A test can print a NUL
  # byte too, and a `grep` that finds one treats its input as binary: macOS's
  # prints `Binary file (standard input) matches` in place of the lines, which
  # would become the whole block, and GNU's prints no line once it has found
  # the NUL.
  #
  # `sort -u` orders the lines by their bytes, and that order decides which
  # lines fill SIGNATURE_DETAIL_LINES when more qualify. Every line that begins
  # in ASCII comes first: XCTest's (`/…`, `<unknown>…`, `Test Case '…`) and the
  # runtime's crash line. A run prints few of them, and a crash line is the
  # one line that names a crashed run's cause, so they are the lines to keep
  # first. The `✘` lines follow, ordered by test, so each test's issues sit
  # beside its verdict: a quoted display name, then a function name in upper
  # case, then one in lower case. In the C locale this is the order on a Mac
  # and on CI's runner alike, whatever locale either has.
  local all detail suites
  all="$(LC_ALL=C sed -E "s/${SIGNATURE_SGR_ERE}//g; s/^[[:space:]]*//" "$1" 2>/dev/null \
    | LC_ALL=C grep -aE "$SIGNATURE_FAILURE_ERE" | LC_ALL=C sort -u)"
  [[ -n "$all" ]] || return 0

  # Detail first, so a truncated reader still sees the assertions.
  detail="$(printf '%s\n' "$all" | LC_ALL=C grep -avE "$SIGNATURE_SUMMARY_ERE" | head -"$SIGNATURE_DETAIL_LINES")"
  suites="$(printf '%s\n' "$all" | LC_ALL=C grep -aE "$SIGNATURE_SUMMARY_ERE" | head -"$SIGNATURE_SUITE_LINES")"
  printf '%s\n' "$detail" "$suites" | LC_ALL=C grep -av '^[[:space:]]*$'
}

# --- one target ---------------------------------------------------------------

# Field $2 (1-5) of a TARGETS-format line, name|filter|floor|issue|description.
# The FILTER may itself contain `|` — fast pass 2b skips
# `^(TBDDaemonTests\.|TBDDaemonLiveTests\.|TBDAppTests\.[A-P])` — so a plain
# `IFS='|' read` would split inside it and read part of the regex as the floor.
# Name is the first field and the other three are the last three; the filter is
# whatever lies between.
spec_field() {
  local spec="$1" rest name description issue floor
  name="${spec%%|*}"; rest="${spec#*|}"
  description="${rest##*|}"; rest="${rest%|*}"
  issue="${rest##*|}"; rest="${rest%|*}"
  floor="${rest##*|}"; rest="${rest%|*}"
  case "$2" in
    1) printf '%s' "$name" ;;
    2) printf '%s' "$rest" ;;
    3) printf '%s' "$floor" ;;
    4) printf '%s' "$issue" ;;
    5) printf '%s' "$description" ;;
  esac
}

# One run: `swift test` once, through the fence, for iteration $2 of run $1 —
# a target's name, or `<pass>/<target>` for a pass of the fast-pass arm — with
# filter $3, executed-test floor $4 and execution deadline $5; its row goes to
# RESULTS_TSV. Leaves RUN_VERDICT, RUN_LOG, RUN_LOAD and RUN_SECONDS for the
# caller.
run_once() {
  local run="$1" i="$2" filter="$3" floor="$4" deadline="$5" work_dir="$6"
  local line t0 rc=0
  local -a args  # non-empty: set to (--no-fingerprint ...) before its use
  RUN_LOG="${LOG_DIR:-$work_dir}/$run-$i.log"
  # Built as an array, never from an unquoted `$filter`: see filter_args_of.
  # A `while read` loop because bash 3.2 has no `mapfile`.
  args=(--no-fingerprint)
  while IFS= read -r line; do args+=("$line"); done < <(filter_args_of "$filter"; iteration_args "$run" "$i")
  ITER_METRICS_PATH="${METRICS_DIR:+$METRICS_DIR/$run-$i.jsonl}"
  # A pass of the arm writes into directories named for the pass. They are made
  # here: no writer of these files is relied on to make its own directory.
  mkdir -p "$(dirname "$RUN_LOG")" ${ITER_METRICS_PATH:+"$(dirname "$ITER_METRICS_PATH")"} \
    ${XUNIT_DIR:+"$(dirname "$XUNIT_DIR/$run")"}
  # Pre-created EMPTY, so a missing file after the run means the variable
  # never reached the test process (spec §6.4, the retry check).
  [[ -n "$ITER_METRICS_PATH" ]] && : > "$ITER_METRICS_PATH"
  RUN_LOAD="$(loadavg)"
  t0=$SECONDS
  # Through scripts/test.sh, not bare `swift test`: this script's documented
  # use is LOCAL reproduction under induced load, where a bare run writes into
  # the developer's real ~/tbd and ~/.claude. `--no-fingerprint` for the same
  # reason the pre-push hook uses it — a live daemon writes to ~/tbd
  # legitimately across the many minutes these runs take, so the detection
  # layer would report the machine rather than the run. The fence, which is
  # what actually prevents the leak, is always on.
  run_governed_fenced "$deadline" "$RUN_LOG" "${args[@]}" || rc=$?
  RUN_SECONDS=$((SECONDS - t0))
  RUN_VERDICT="$(judge_iteration "$rc" "$RUN_LOG" "$floor" "$deadline")"
  record_result "$run" "$i" "$RUN_VERDICT" "$rc" "$RUN_LOAD" "${#SPINNER_PIDS[@]}" "$NCPU" "$RUN_SECONDS"
}

run_target() {
  local spec="$1" iterations="$2" work_dir="$3"
  local name filter floor issue description
  name="$(spec_field "$spec" 1)"; filter="$(spec_field "$spec" 2)"; floor="$(spec_field "$spec" 3)"
  issue="$(spec_field "$spec" 4)"; description="$(spec_field "$spec" 5)"

  # Each iteration's runs, as `run|floor|filter` lines: the target alone, or for
  # the fast-pass arm one run per fast pass, named `<pass>/<target>`.
  local arm=0 pass pass_floor pass_args
  local -a runs=()  # non-empty: the arm checks its count before expanding it; a target is one run
  if [[ "$filter" == "$FAST_PASS_ARM" ]]; then
    arm=1
    iterations="$FAST_PASS_ARM_ITERATIONS"
    # The last variable takes the rest of the line, so 2b's `|` stays in its args.
    while IFS='|' read -r pass pass_floor pass_args; do
      runs+=("$pass/$name|$pass_floor|$pass_args")
    done < <(fast_passes)
  else
    runs=("$name|$floor|$filter")
  fi

  echo
  local attached="issue #$issue"
  [[ "$issue" == adhoc ]] && attached="ad hoc"
  if [[ "$arm" -eq 1 ]]; then
    echo "═══ $name — $attached — $iterations iteration(s) of ${#runs[@]} CI fast passes, each with its own floor"
  else
    echo "═══ $name — $attached — $iterations iteration(s), floor $floor"
  fi
  echo "    $description"

  local failures=0 signatures=() i r run run_floor run_filter deadline label failed_runs detail
  # An arm with no passes would run nothing and score clean, as a filter that
  # matches nothing would: a failure, like a run below its floor.
  if [[ "$arm" -eq 1 && "${#runs[@]}" -eq 0 ]]; then
    failures="$iterations"
    signatures+=("CI_PASSES lists no fast pass, so no iteration ran a test")
    echo "    *** CI_PASSES lists no fast pass"
  fi
  for ((i = 1; i <= iterations && ${#runs[@]} > 0; i++)); do
    failed_runs=0
    # Every run goes even when one before it failed, as test.yml's steps do.
    for r in "${runs[@]}"; do  # non-empty: the loop condition checks the count
      run="${r%%|*}"; r="${r#*|}"; run_floor="${r%%|*}"; run_filter="${r#*|}"
      if [[ "$arm" -eq 1 ]]; then
        deadline="$PASS_DEADLINE_S"; label=", ${run%%/*}"
      else
        deadline="$(iteration_deadline_for "$i")"; label=""
      fi
      run_once "$run" "$i" "$run_filter" "$run_floor" "$deadline" "$work_dir"
      if [[ "$RUN_VERDICT" == PASS* ]]; then
        printf '    %2d/%d%s  pass (%s tests in %ss, load1m %s at start, %d spinners)\n' \
          "$i" "$iterations" "$label" "${RUN_VERDICT#PASS }" "$RUN_SECONDS" "$RUN_LOAD" "${#SPINNER_PIDS[@]}"
      else
        failed_runs=$((failed_runs + 1))
        printf '    %2d/%d%s  *** %s (%ss, load1m %s at start, %d spinners)\n' \
          "$i" "$iterations" "$label" "${RUN_VERDICT#FAIL }" "$RUN_SECONDS" "$RUN_LOAD" "${#SPINNER_PIDS[@]}"
        signatures+=("iteration $i$label (load1m $RUN_LOAD at start, ${#SPINNER_PIDS[@]} spinners): ${RUN_VERDICT#FAIL }")
        detail="$(failing_tests_from "$RUN_LOG")"
        [[ -n "$detail" ]] && signatures+=("$(printf '%s' "$detail" | sed 's/^/      /')")
      fi
    done
    # An iteration fails when any of its runs does.
    [[ "$failed_runs" -eq 0 ]] || failures=$((failures + 1))
  done

  echo "    result: $failures/$iterations failed"
  [[ "$failures" -eq 0 ]] && return 0

  local first_deadline budget
  if [[ "$arm" -eq 1 ]]; then
    first_deadline="$PASS_DEADLINE_S"
    budget="Execution budget, per pass: ${PASS_DEADLINE_S}s every iteration"
  else
    first_deadline="$(iteration_deadline_for 1)"
    budget="Execution budget: ${first_deadline}s for the first iteration and $(iteration_deadline_for 2)s for each later one"
  fi
  FAILED_TARGETS=$((FAILED_TARGETS + 1))
  # One report file per FAILING target, named by the issue it attaches to.
  {
    echo "**\`$name\` failed $failures of $iterations iteration(s) under induced load.**"
    echo
    echo "- Machine: $(sysctl -n hw.ncpu 2>/dev/null || nproc) cores, ${#SPINNER_PIDS[@]} induced spinners, load1m now: $(loadavg)"
    echo "  (\`load1m\` is the 1-minute average and LAGS the induced load — early iterations under-report it. The spinner count is the reliable half.)"
    if [[ "$arm" -eq 1 ]]; then
      echo "- Each iteration runs CI's fast passes in \`test.yml\`'s order, each as its own \`scripts/test.sh --no-fingerprint\` process, and fails when any of them fails:"
      for r in ${runs[@]+"${runs[@]}"}; do
        run="${r%%|*}"; r="${r#*|}"; run_floor="${r%%|*}"; run_filter="${r#*|}"
        echo "  - \`${run%%/*}\`: \`$run_filter\`, executed-test floor $run_floor"
      done
    else
      echo "- Filter: \`scripts/test.sh --no-fingerprint $filter\`, executed-test floor $floor"
    fi
    echo "- $budget, after admission; lock wait: up to ${SWIFT_LOCK_TIMEOUT_S}s; outer backstop: $(governed_outer_deadline "$first_deadline")s"
    echo
    echo "Signatures:"
    echo
    local s
    for s in "${signatures[@]}"; do echo "$s"; done  # non-empty: every failing iteration adds one
    echo
    echo "> This is one night's sample from CI's regime (a few idle cores), not the"
    echo "> regime this flake was characterised in (loadavg ~150 on 12 shared cores)."
    echo "> Treat it as evidence the flake is still live, not as a rate."
  } >> "$REPORT_DIR/$issue.md"
  return 1
}

# --- main ---------------------------------------------------------------------

main() {
  local iterations="$DEFAULT_ITERATIONS" spinners="" only_target="" induce_load=1
  local test_id="" pass_of_id=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --iterations) iterations="${2:-}"; shift 2 ;;
      --spinners)   spinners="${2:-}"; shift 2 ;;
      --target)     only_target="${2:-}"; shift 2 ;;
      --report-dir) REPORT_DIR="${2:-}"; shift 2 ;;
      --no-load)    induce_load=0; shift ;;
      --xunit-dir)   XUNIT_DIR="${2:-}"; shift 2 ;;
      --metrics-dir) METRICS_DIR="${2:-}"; shift 2 ;;
      --log-dir)     LOG_DIR="${2:-}"; shift 2 ;;
      --results-tsv) RESULTS_TSV="${2:-}"; shift 2 ;;
      --test)        test_id="${2:-}"; shift 2 ;;
      --pass-of)     pass_of_id="${2:-}"; shift 2 ;;
      *) die "unknown argument $1" ;;
    esac
  done

  # Ad hoc modes replace the TARGETS loop with one target. Validated before
  # anything else, so a bad command line costs nothing.
  local modes=0 adhoc_id="" adhoc_spec=""
  [[ -n "$test_id" ]] && modes=$((modes + 1)) && adhoc_id="$test_id"
  [[ -n "$pass_of_id" ]] && modes=$((modes + 1)) && adhoc_id="$pass_of_id"
  [[ -n "$only_target" ]] && modes=$((modes + 1))
  [[ "$modes" -le 1 ]] || die "--test, --pass-of and --target are mutually exclusive"
  if [[ -n "$adhoc_id" ]]; then
    [[ "$adhoc_id" == ?*/?* ]] || die "a test ID is <xunit classname>/<name>, e.g. M.Suite/f(); got: $adhoc_id"
    # Each spec function also sets globals (deadlines, load), so it is called
    # once in this shell for those and once in a substitution for its line.
    if [[ -n "$test_id" ]]; then
      adhoc_test_spec "$adhoc_id" > /dev/null
      adhoc_spec="$(adhoc_test_spec "$adhoc_id")"
    else
      pass_spec_of "$adhoc_id" > /dev/null || exit 2
      adhoc_spec="$(pass_spec_of "$adhoc_id")"
    fi
  fi

  command -v swift >/dev/null 2>&1 || die "swift not found"
  [[ -n "$REPORT_DIR" ]] || REPORT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/flake-stress-reports.XXXXXX")"
  mkdir -p "$REPORT_DIR" || die "cannot create report dir $REPORT_DIR"
  local dir
  for dir in "$XUNIT_DIR" "$METRICS_DIR" "$LOG_DIR"; do
    [[ -z "$dir" ]] || mkdir -p "$dir" || die "cannot create $dir"
  done
  [[ -z "$RESULTS_TSV" ]] || mkdir -p "$(dirname "$RESULTS_TSV")" || die "cannot create the directory for $RESULTS_TSV"
  local work_dir; work_dir="$(mktemp -d "${TMPDIR:-/tmp}/flake-stress.XXXXXX")" || die "cannot create work dir"

  NCPU="$(sysctl -n hw.ncpu 2>/dev/null || nproc)"
  [[ -n "$spinners" ]] || spinners="$NCPU"

  echo "nightly-flake-stress: $NCPU cores, baseline load $(loadavg)"
  echo "logs: $work_dir   reports: $REPORT_DIR"

  # Build ONCE up front so the first iteration's timing is not dominated by the
  # compile. `swift build` alone does NOT build test targets — `--build-tests` does.
  echo
  echo "building test targets (swift-safe build --build-tests)…"
  # No `-j`: `swift-safe` supplies the machine's job count itself (2 unless
  # TBD_SWIFT_JOBS says otherwise) and REFUSES a command line above it, so a
  # box whose owner lowered TBD_SWIFT_JOBS would fail this build for a reason
  # that reads as a harness defect.
  if ! run_governed_swift "$BUILD_DEADLINE_S" "$work_dir/build.log" \
    build --build-tests; then
    echo "nightly-flake-stress: BUILD FAILED — see $work_dir/build.log" >&2
    tail -30 "$work_dir/build.log" >&2
    exit 2
  fi
  echo "build ok."

  if should_induce_load "$induce_load"; then
    start_spinners "$spinners"
  elif [[ "$induce_load" -eq 1 ]]; then
    echo "load: none — CI runs the quiet pass on an otherwise quiet runner"
  fi

  if [[ -n "$adhoc_spec" ]]; then
    # Report file: $REPORT_DIR/adhoc.md, since the spec's issue field is "adhoc".
    run_target "$adhoc_spec" "$iterations" "$work_dir"
  else
    local spec name
    for spec in "${TARGETS[@]}"; do
      name="${spec%%|*}"
      [[ -n "$only_target" && "$name" != "$only_target" ]] && continue
      run_target "$spec" "$iterations" "$work_dir"
    done
  fi

  stop_spinners

  echo
  if [[ "$FAILED_TARGETS" -eq 0 ]]; then
    echo "═══ every target clean this run."
    echo "    NOT evidence that these flakes are fixed — see the note in this script's header."
    return 0
  fi
  echo "═══ $FAILED_TARGETS target(s) FAILED; reports written to $REPORT_DIR"
  return 1
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
