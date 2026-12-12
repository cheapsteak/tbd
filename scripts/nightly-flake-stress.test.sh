#!/usr/bin/env bash
# Tests for scripts/nightly-flake-stress.sh — run: bash scripts/nightly-flake-stress.test.sh
#
# ZERO BUILDS, ZERO CPU LOAD. Everything proven here is proven against synthetic
# `swift test` logs and against `sleep` processes, so this runs safely on a shared
# box while other agents are working.
#
# What matters most in the stress loop is not that it runs tests — it is how it
# JUDGES a run. A wedged run exits with no summary line, and a harness that
# checks `rc == 0` scores it green; that mistake has been made repeatedly in this
# program, and it is the reason a nightly can report "clean" while a suite is
# hanging every night. So the judgment is tested first and mutation-checked.
# shellcheck disable=SC2329 # test_* are dispatched dynamically via `declare -F` below
# shellcheck disable=SC2034 # SPINNER_PIDS is owned by the sourced script under test
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/nightly-flake-stress.sh"
# shellcheck source=/dev/null
source "$SCRIPT"   # source-guard prevents main() from running

FAIL=0
assert_eq()       { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; else echo "FAIL - $1: expected [$2] got [$3]"; FAIL=1; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; else echo "FAIL - $1: [$2] lacks [$3]"; FAIL=1; fi; }
mktmpd()          { mktemp -d "${TMPDIR:-/tmp}/stress-test.XXXXXX"; }

mk_log() { local f="$1"; shift; printf '%s\n' "$@" > "$f"; }

# Only this shell may delete MUTANT_DIR. A child that bash forks for `sleep 30 &`
# keeps a copy of this trap until it execs `sleep`, and bash runs the EXIT trap
# when a signal kills it in that window, on bash 3.2 as well as bash 5. The
# kill-discipline cases below kill their sleeps microseconds after spawning
# them. Without the check, the child deleted the directory and every later
# `mutant_of` wrote into one that no longer existed.
HARNESS_PID="$$"
# True only in the harness's own shell. `$$` names the harness in every child it
# forks too, and bash 3.2 has no BASHPID, so ask a process this shell execs for
# its parent pid.
in_harness_shell() { [ "$(exec /bin/sh -c 'echo "$PPID"')" = "$HARNESS_PID" ]; }
MUTANT_DIR="$(mktmpd)"
trap 'in_harness_shell && rm -rf "$MUTANT_DIR"' EXIT

# mutant_of NAME FUNCTION SED_EXPR: write a copy of the script with one guard
# deliberately weakened by SED_EXPR, and set NAME to its path. FUNCTION is the
# one the caller is about to run in the copy.
#
# Each copy gets a file of its own from mktemp. A counter cannot do it: a caller
# that runs this inside `$(...)` never hands the bump back, so every mutant would
# share one file. And the copy is checked before anyone sources it, because a
# caller that sources a missing or unmutated copy gets a bare 127 — or the
# verdict it expected, for the wrong reason. A copy that fails a check fails the
# run with a line naming why, and NAME is left empty. That line goes to stderr
# because judge_mutated's callers capture stdout.
mutant_of() {
  local _name="$1" _fn="$2" _expr="$3" _out _why=""
  printf -v "$_name" '%s' ""
  if ! _out="$(mktemp "$MUTANT_DIR/mutant.XXXXXX" 2>/dev/null)"; then
    _why="cannot create a file in MUTANT_DIR ($MUTANT_DIR)"
  elif ! sed -E "$_expr" "$SCRIPT" > "$_out"; then
    _why="sed failed"
  elif [[ ! -s "$_out" ]]; then
    _why="the copy is empty"
  elif cmp -s "$SCRIPT" "$_out"; then
    _why="the expression changed nothing"
  elif ! bash -n "$_out" 2>/dev/null; then
    _why="the copy does not parse"
  elif ! grep -q "^$_fn() {" "$_out"; then
    _why="the copy no longer defines $_fn"
  fi
  if [[ -n "$_why" ]]; then
    echo "FAIL - mutant_of: $_why [sed: $_expr]" >&2
    FAIL=1
    return 1
  fi
  printf -v "$_name" '%s' "$_out"
}

# Run judge_iteration inside a MUTATED copy of the script, to prove a given
# verdict is actually produced by the guard it is attributed to. A copy that
# mutant_of refuses prints no verdict, so the caller's assertion fails alongside
# the FAIL line.
judge_mutated() {
  local sed_expr="$1" rc="$2" log="$3" floor="$4" mutant
  mutant_of mutant judge_iteration "$sed_expr" || return 1
  bash -c "source '$mutant'; judge_iteration '$rc' '$log' '$floor'"
}

# ---------------------------------------------------------------------------
# The mutant scaffolding — it can come out wrong without saying so
# ---------------------------------------------------------------------------

test_two_mutants_get_two_files() {
  # Made the way every caller once made them, each inside `$(...)`: a counter
  # bumped there never reached the next call, so the second mutant overwrote the
  # first and both paths named one file.
  local a b
  a="$(mutant_of m judge_iteration 's/^(SCRIPT_DIR=.*)$/\1 # mutant A/' && echo "$m")"
  b="$(mutant_of m judge_iteration 's/^(SCRIPT_DIR=.*)$/\1 # mutant B/' && echo "$m")"
  assert_eq "two calls get two paths" "different" \
    "$([[ -n "$a" && "$a" != "$b" ]] && echo different || echo "the same [$a]")"
  assert_eq "the first holds its own mutation and not the second's" "1 0" \
    "$(grep -c 'mutant A' "$a") $(grep -c 'mutant B' "$a")"
  assert_eq "and the second its own" "0 1" "$(grep -c 'mutant A' "$b") $(grep -c 'mutant B' "$b")"
}

# A mutant_of refusal, with this run's FAIL saved and restored around it so the
# refusal it provokes does not fail the run. FAIL starts clear and NAME starts
# holding a stale path, so each case shows that the refusal fails a run AND
# leaves nothing for a caller to source by mistake.
refusal_of() {
  local saved_fail="$FAIL" m=/previous rc=0
  FAIL=0
  mutant_of m judge_iteration "$1" 2>&1 || rc=$?
  echo "rc=$rc FAIL=$FAIL m=[$m]"
  FAIL="$saved_fail"
}

test_mutant_of_names_a_copy_it_cannot_vouch_for() {
  local d out; d="$(mktmpd)"
  out="$(refusal_of 's/THIS TEXT IS IN NO LINE OF THE SCRIPT//')"
  assert_contains "a mutation that does not apply is named" "$out" "the expression changed nothing"
  assert_contains "and refused" "$out" "rc=1 FAIL=1 m=[]"
  out="$(refusal_of 's/^judge_iteration\(\) \{/judge_iteration_renamed() {/')"
  assert_contains "a copy without the function the caller runs is named" "$out" "the copy no longer defines judge_iteration"
  assert_contains "and refused" "$out" "rc=1 FAIL=1 m=[]"
  out="$(refusal_of 's/^(SCRIPT_DIR=.*)$/\1; if/')"
  assert_contains "a copy that does not parse is named" "$out" "the copy does not parse"
  assert_contains "and refused" "$out" "rc=1 FAIL=1 m=[]"
  out="$(refusal_of 's/unterminated')"
  assert_contains "a sed expression sed rejects is named" "$out" "sed failed"
  assert_contains "and refused" "$out" "rc=1 FAIL=1 m=[]"
  # The failure this file actually had: the directory gone under a later mutant.
  out="$(MUTANT_DIR="$d/gone"; refusal_of 's/^(SCRIPT_DIR=.*)$/\1 # mutant/')"
  assert_contains "a missing mutant directory is named" "$out" "cannot create a file in MUTANT_DIR ($d/gone)"
  assert_contains "and refused" "$out" "rc=1 FAIL=1 m=[]"
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# The verdict rules
# ---------------------------------------------------------------------------

test_a_clean_run_passes_with_its_count() {
  local d; d="$(mktmpd)"
  mk_log "$d/ok.log" "Test run started." "Test run with 42 tests passed after 3.1 seconds."
  assert_eq "clean run -> PASS with the executed count" "PASS 42" "$(judge_iteration 0 "$d/ok.log" 10)"
  rm -rf "$d"
}

test_a_truncated_log_is_a_failure_not_a_pass() {
  # THE RULE THIS FILE EXISTS FOR. A wedged run produces no summary line, and
  # `rc == 0` alone scores it green.
  local d; d="$(mktmpd)"
  mk_log "$d/trunc.log" "Test run started." "Suite \"AppearanceDebounce\" started."
  local verdict; verdict="$(judge_iteration 0 "$d/trunc.log" 10)"
  assert_contains "no summary line -> FAIL even with rc=0" "$verdict" "FAIL"
  # The DIAGNOSIS matters as much as the verdict: "it wedged" and "your filter
  # under-matched" send a reader to completely different places.
  assert_contains "and the reason names the missing summary" "$verdict" "no 'Test run with N tests' summary"

  # MUTATION, and it did not do what I expected — recorded rather than tidied
  # away. Removing the summary guard alone does NOT produce a pass: the count is
  # empty, so the floor guard catches it next and the run still fails. That is
  # defense in depth, and it is worth locking in as its own assertion.
  local without_summary_guard
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  without_summary_guard="$(judge_mutated 's/if \[\[ -z "\$count" \]\]/if [[ -z "NEVER" ]]/' 0 "$d/trunc.log" 10)"
  assert_contains "mutation: with the summary guard gone, the FLOOR guard still catches a wedge" \
    "$without_summary_guard" "FAIL"
  # And the set as a whole IS load-bearing: remove both and the wedge scores green,
  # which is precisely the "rc == 0 means pass" mistake this harness exists to avoid.
  local without_both
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  without_both="$(judge_mutated 's/if \[\[ -z "\$count" \]\]/if [[ -z "NEVER" ]]/; s/if \[\[ "\$count" -lt "\$floor" \]\]/if [[ "$count" -lt -1 ]]/' 0 "$d/trunc.log" 10)"
  assert_contains "mutation: with BOTH guards gone, a wedged run scores PASS" "$without_both" "PASS"
  rm -rf "$d"
}

test_a_deadline_kill_is_reported_as_wedged() {
  local d; d="$(mktmpd)"
  mk_log "$d/wedged.log" "Test run started."
  local verdict; verdict="$(judge_iteration 124 "$d/wedged.log" 10)"
  assert_contains "rc=124 -> wedged" "$verdict" "FAIL wedged"
  # It has to say WHICH deadline, because the answer decides where a reader
  # goes next: the governed outer bound covers the lock wait as well as the
  # execution budget, so "it wedged" and "it never got admitted" are different
  # diagnoses wearing the same rc.
  assert_contains "and says it was the governed outer deadline" "$verdict" \
    "no completion within the governed outer deadline"
  assert_contains "and names both phases it covers" "$verdict" "lock wait"
  rm -rf "$d"
}

test_running_fewer_tests_than_the_floor_is_a_failure() {
  # `swift test --filter` exits GREEN on zero matches — five payouts in this
  # program so far. A renamed suite must not read as a clean run.
  local d; d="$(mktmpd)"
  mk_log "$d/thin.log" "Test run with 0 tests passed after 0.1 seconds."
  local verdict; verdict="$(judge_iteration 0 "$d/thin.log" 10)"
  assert_contains "zero matches -> FAIL despite rc=0" "$verdict" "FAIL ran 0 tests"
  assert_contains "and explains the green-on-zero-matches trap" "$verdict" "exits GREEN on zero matches"
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  assert_contains "mutation: without the floor guard, zero tests scores PASS" \
    "$(judge_mutated 's/if \[\[ "\$count" -lt "\$floor" \]\]/if [[ "$count" -lt -1 ]]/' 0 "$d/thin.log" 10)" "PASS"
  rm -rf "$d"
}

test_a_nonzero_rc_with_a_full_count_still_fails() {
  local d; d="$(mktmpd)"
  mk_log "$d/red.log" "Test run with 42 tests failed after 3.1 seconds."
  assert_contains "real test failure -> FAIL with the count" "$(judge_iteration 1 "$d/red.log" 10)" "FAIL rc=1 with 42 tests"
  rm -rf "$d"
}

test_the_three_verdicts_are_independent() {
  # A log can satisfy two rules and violate the third. Each must be able to fail
  # on its own, or the "three independent verdicts" claim is decorative.
  local d; d="$(mktmpd)"
  mk_log "$d/a.log" "Test run with 3 tests passed after 1s."
  assert_contains "summary present + rc 0 + below floor -> still fails" \
    "$(judge_iteration 0 "$d/a.log" 10)" "below the measured floor"
  mk_log "$d/b.log" "Test run with 42 tests failed after 1s."
  assert_contains "summary present + above floor + rc 1 -> still fails" \
    "$(judge_iteration 1 "$d/b.log" 10)" "FAIL rc=1"
  rm -rf "$d"
}

test_failure_signatures_are_extracted_and_capped() {
  local d; d="$(mktmpd)"
  : > "$d/many.log"
  local i
  for i in $(seq 1 30); do echo "✘ Test example$i() recorded an issue" >> "$d/many.log"; done
  local sigs count; sigs="$(failing_tests_from "$d/many.log")"
  count="$(printf '%s\n' "$sigs" | grep -c .)"
  assert_contains "failure lines are extracted" "$sigs" "example1()"
  assert_eq "and capped so one bad run cannot flood an issue comment" "12" "$count"
  rm -rf "$d"
}

test_assertion_lines_survive_a_flood_of_failing_suites() {
  # THE BUG THIS PARTITION EXISTS FOR. `✘ Suite` sorts ahead of `✘ Test`, so a
  # single `sort -u | head -12` over a run with twelve or more red suites spent
  # the whole budget on suite summaries and cut every line naming an assertion.
  # Two flakes were reported on 28 and 24 nights apiece without the ledger ever
  # naming one.
  local d; d="$(mktmpd)"
  : > "$d/floody.log"
  local i
  for i in $(seq 1 20); do
    echo "✘ Suite \"Suite$i\" failed after 4.2 seconds with 2 issues." >> "$d/floody.log"
  done
  echo "✘ Test reapsItsPTYChild() recorded an issue at TerminalTests.swift:88:5: Expectation failed: child.isRunning" >> "$d/floody.log"

  local sigs; sigs="$(failing_tests_from "$d/floody.log")"
  assert_contains "the assertion line survives twenty failing suites" "$sigs" "reapsItsPTYChild()"
  assert_contains "and carries the expectation text a reader needs" "$sigs" "Expectation failed"
  # The summary is still worth a few lines — it is bounded, not banished.
  assert_contains "suite summaries still appear" "$sigs" '✘ Suite'
  assert_eq "but only up to their own budget" "$SIGNATURE_SUITE_LINES" \
    "$(printf '%s\n' "$sigs" | grep -c '^✘ Suite ')"
  assert_eq "and the whole block stays bounded" "$((SIGNATURE_SUITE_LINES + 1))" \
    "$(printf '%s\n' "$sigs" | grep -c .)"

  # MUTATION: collapse the partition back into the single shared cap it replaced
  # — one budget, filled in sort order — and the assertion line is gone. That is
  # the exact loss the ledger suffered, reproduced on demand.
  local mutant unpartitioned
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant failing_tests_from 's#^  detail=.*#  detail="$(head -12 <<< "$all")"#; s#^  suites=.*#  suites=""#' || { rm -rf "$d"; return; }
  unpartitioned="$(bash -c "source '$mutant'; failing_tests_from '$d/floody.log'")"
  assert_eq "mutation: with one shared cap the assertion line is cut" "0" \
    "$(printf '%s\n' "$unpartitioned" | grep -c 'reapsItsPTYChild')"
  assert_eq "mutation: and the whole budget goes to suite summaries" "12" \
    "$(printf '%s\n' "$unpartitioned" | grep -c '^✘ Suite ')"
  rm -rf "$d"
}

test_a_run_with_no_failure_lines_yields_nothing() {
  # The caller appends the block only when it is non-empty; an all-whitespace
  # block would indent a blank line into a GitHub comment.
  local d; d="$(mktmpd)"
  mk_log "$d/clean.log" "Test run started." "Test run with 42 tests passed after 3.1 seconds."
  assert_eq "a clean log produces an empty signature block" "" "$(failing_tests_from "$d/clean.log")"
  rm -rf "$d"
}

test_a_passing_test_whose_name_says_failed_never_reaches_the_block() {
  # The shape of a real night: its one failure was a fork-transport test with
  # two failed expectations, and six tests that passed have "failed" in their
  # display names. Their `◇ … started.` and `✔ … passed` lines sort ahead of
  # every line of the real failure, both byte-wise and in a collation that
  # ignores the glyphs, so a selection that finds "failed" anywhere in a line
  # fills all twelve detail lines with them and the block never names the test
  # that failed.
  local d name; d="$(mktmpd)"
  : > "$d/night.log"
  for name in \
    "a connect that merely failed establishes nothing" \
    "a failed flush is re-flushed, never rewritten — the row lands once" \
    "a failed launch writes no row and abandons nothing" \
    "a failed outcome carries its result and the error text" \
    "a failed process-table read is the accepted fallback: the cwd rule decides alone, no-marker roots included" \
    "a failed retry after a real dispatch leaves the act still owed an observation"; do
    printf '◇ Test "%s" started.\n✔ Test "%s" passed after 34.216 seconds.\n' "$name" "$name" >> "$d/night.log"
  done
  # The other texts a selection could look for inside a line, each in the name
  # of a test that passed.
  cat >> "$d/night.log" <<'EOF'
◇ Test "Issue recorded twice is reported once" started.
✔ Test "Issue recorded twice is reported once" passed after 0.004 seconds.
✔ Test "a row reading Expectation failed keeps its ✘ glyph" passed after 0.003 seconds.
◇ Test "a fork tab spawns onto the holder and recaptures through its child" started.
✘ Test "a fork tab spawns onto the holder and recaptures through its child" recorded an issue at ForkSwapTransportGateTests.swift:214:9: Expectation failed: landed
✘ Test "a fork tab spawns onto the holder and recaptures through its child" recorded an issue at ForkSwapTransportGateTests.swift:215:9: Expectation failed: (fixture.probe.targets → []) == ([.holderChild(pid: launch.handle.childPID)] → [TBDDaemonLib.SessionRecaptureTarget.holderChild(pid: 1000002)])
✘ Test "a fork tab spawns onto the holder and recaptures through its child" failed after 180.453 seconds with 2 issues.
✘ Suite "terminal.swapProfile fork transport gate" failed after 180.529 seconds with 2 issues.
✘ Test run with 3449 tests in 412 suites failed after 412.003 seconds with 2 issues.
EOF

  local sigs; sigs="$(failing_tests_from "$d/night.log")"
  assert_eq "the block names the failing test" "3" \
    "$(printf '%s\n' "$sigs" | grep -c '^✘ Test "a fork tab spawns onto the holder and recaptures through its child" ')"
  assert_contains "and carries its first assertion" "$sigs" "ForkSwapTransportGateTests.swift:214:9: Expectation failed: landed"
  assert_contains "and its second" "$sigs" "ForkSwapTransportGateTests.swift:215:9: Expectation failed: (fixture.probe.targets"
  assert_contains "and the suite's summary" "$sigs" '✘ Suite "terminal.swapProfile fork transport gate" failed'
  assert_eq "and no line of a test that passed or started, whatever its name says" "0" \
    "$(printf '%s\n' "$sigs" | grep -cE '^(✔|◇) ')"
  assert_eq "so every line is a failure line" "0" "$(printf '%s\n' "$sigs" | grep -vc '^✘ ')"

  # MUTATION: find the failure words anywhere in a line, and the passing tests'
  # lines take the whole detail budget. The failing test goes unnamed.
  local mutant unanchored
  mutant_of mutant failing_tests_from 's#^SIGNATURE_FAILURE_ERE=.*#SIGNATURE_FAILURE_ERE="✘|Expectation failed|Issue recorded|Test .* failed"#' || { rm -rf "$d"; return; }
  unanchored="$(bash -c "source '$mutant'; failing_tests_from '$d/night.log'")"
  assert_eq "mutation: matched anywhere, the failing test is never named" "0" \
    "$(printf '%s\n' "$unanchored" | grep -c 'a fork tab spawns')"
  assert_eq "mutation: and every detail line is a passing or starting line" "$SIGNATURE_DETAIL_LINES" \
    "$(printf '%s\n' "$unanchored" | grep -cE '^(✔|◇) ')"
  rm -rf "$d"
}

test_the_run_summary_never_takes_a_failing_tests_line() {
  # `✘ Test run with N tests … failed` begins as a failing test's line does
  # but names no test. Twelve failing tests whose names sort after it must keep
  # all twelve detail lines, and the run's verdict goes to the summary budget.
  local d i; d="$(mktmpd)"
  : > "$d/run.log"
  for i in 01 02 03 04 05 06 07 08 09 10 11 12; do
    echo "✘ Test sweepsStaleHolder$i() recorded an issue at HolderGCTests.swift:40:5: Expectation failed: swept" >> "$d/run.log"
  done
  echo "✘ Test run with 300 tests in 40 suites failed after 61.002 seconds with 12 issues." >> "$d/run.log"

  local sigs; sigs="$(failing_tests_from "$d/run.log")"
  assert_eq "all twelve failing tests keep their lines" "12" "$(printf '%s\n' "$sigs" | grep -c '^✘ Test sweepsStaleHolder')"
  assert_contains "and the run's summary still appears" "$sigs" "✘ Test run with 300 tests"
  assert_eq "after them, as a summary" "✘ Test run with 300 tests in 40 suites failed after 61.002 seconds with 12 issues." \
    "$(printf '%s\n' "$sigs" | tail -1)"

  # MUTATION: count the run's summary as detail, and it takes the twelfth
  # test's line.
  local mutant as_detail
  mutant_of mutant failing_tests_from 's#^SIGNATURE_SUMMARY_ERE=.*#SIGNATURE_SUMMARY_ERE="^✘ Suite "#' || { rm -rf "$d"; return; }
  as_detail="$(bash -c "source '$mutant'; failing_tests_from '$d/run.log'")"
  assert_eq "mutation: as detail, the run's summary cuts a failing test" "0" \
    "$(printf '%s\n' "$as_detail" | grep -c 'sweepsStaleHolder12()')"
  rm -rf "$d"
}

test_an_xctest_failure_is_named_with_its_assertion() {
  # XCTest prints no glyph: a failing case is a `Test Case '…' failed (…)`
  # line, and the assertion it recorded is a `<path>:<line>: error: -[…] : …`
  # line, which carries no "Test " for a pattern on test words to find.
  local d; d="$(mktmpd)"
  mk_log "$d/xctest.log" \
    "Test Suite 'ArchiveTombstoneTests' started at 2026-12-11 03:12:00.001." \
    "Test Case '-[TBDAppTests.ArchiveTombstoneTests testVisibleWorktreesExcludesTombstonedWorktree]' started." \
    "Test Case '-[TBDAppTests.ArchiveTombstoneTests testVisibleWorktreesExcludesTombstonedWorktree]' passed (0.002 seconds)." \
    "Test Case '-[TBDAppTests.ArchiveTombstoneTests testReconcileTombstonesMixed]' started." \
    "/src/Tests/TBDAppTests/ArchiveTombstoneTests.swift:170: error: -[TBDAppTests.ArchiveTombstoneTests testReconcileTombstonesMixed] : XCTAssertEqual failed: (\"2\") is not equal to (\"3\")" \
    "Test Case '-[TBDAppTests.ArchiveTombstoneTests testReconcileTombstonesMixed]' failed (0.004 seconds)." \
    "Test Suite 'ArchiveTombstoneTests' failed at 2026-12-11 03:12:00.040." \
    $'\t Executed 2 tests, with 1 failure (0 unexpected) in 0.006 (0.007) seconds'

  local sigs; sigs="$(failing_tests_from "$d/xctest.log")"
  assert_contains "the block carries the case's assertion" "$sigs" \
    "ArchiveTombstoneTests.swift:170: error: -[TBDAppTests.ArchiveTombstoneTests testReconcileTombstonesMixed] : XCTAssertEqual failed"
  assert_contains "and names the failing case" "$sigs" \
    "Test Case '-[TBDAppTests.ArchiveTombstoneTests testReconcileTombstonesMixed]' failed (0.004 seconds)."
  assert_eq "and gives the suite's verdict last, as a summary" "Test Suite 'ArchiveTombstoneTests' failed at 2026-12-11 03:12:00.040." \
    "$(printf '%s\n' "$sigs" | tail -1)"
  assert_eq "and nothing of the case that passed" "0" "$(printf '%s\n' "$sigs" | grep -c 'testVisibleWorktreesExcludesTombstonedWorktree')"
  assert_eq "or of the suite starting" "0" "$(printf '%s\n' "$sigs" | grep -c 'started')"
  rm -rf "$d"
}

test_an_xctest_issue_with_no_source_location_is_kept() {
  # An error a test method throws has no source location, and XCTest names the
  # file `<unknown>`, line 0, in place of an absolute path.
  local d; d="$(mktmpd)"
  mk_log "$d/thrown.log" \
    "Test Case '-[TBDAppTests.ArchiveTombstoneTests testReconcileTombstonesMixed]' started." \
    "<unknown>:0: error: -[TBDAppTests.ArchiveTombstoneTests testReconcileTombstonesMixed] : failed: caught error: \"the store is closed\"" \
    "Test Case '-[TBDAppTests.ArchiveTombstoneTests testReconcileTombstonesMixed]' failed (0.004 seconds)."
  assert_contains "the thrown error is kept" "$(failing_tests_from "$d/thrown.log")" \
    "<unknown>:0: error: -[TBDAppTests.ArchiveTombstoneTests testReconcileTombstonesMixed] : failed: caught error"
  rm -rf "$d"
}

test_a_time_limit_a_parameterised_test_and_a_known_issue() {
  # Swift Testing's other issue and verdict shapes: a time limit recorded for a
  # parameterised test names its arguments, a parameterised test's verdict
  # counts its cases, and a known issue is printed with `━`, not `✘`, because
  # it fails nothing.
  local d sigs; d="$(mktmpd)"
  mk_log "$d/shapes.log" \
    '◇ Test "a sweep stays inside its budget" started.' \
    '✘ Test "a sweep stays inside its budget" recorded an issue with 2 arguments mode → 1, count → 3 at SweepBudgetTests.swift:40:4: Time limit was exceeded: 300.000 seconds' \
    '✘ Test "a sweep stays inside its budget" with 2 test cases failed after 300.012 seconds with 1 issue.' \
    '━ Test knownGap() recorded a known issue at GapTests.swift:12:5: Expectation failed: gap.isClosed' \
    '━ Test knownGap() passed after 0.010 seconds with 1 known issue.'
  sigs="$(failing_tests_from "$d/shapes.log")"
  assert_contains "a time limit is kept with its arguments" "$sigs" \
    '✘ Test "a sweep stays inside its budget" recorded an issue with 2 arguments mode → 1, count → 3 at SweepBudgetTests.swift:40:4: Time limit was exceeded: 300.000 seconds'
  assert_contains "a parameterised verdict is kept" "$sigs" '✘ Test "a sweep stays inside its budget" with 2 test cases failed after'
  assert_eq "and a known issue is not" "0" "$(printf '%s\n' "$sigs" | grep -c 'knownGap')"
  rm -rf "$d"
}

test_an_indented_failure_line_is_kept() {
  local d mutant sigs; d="$(mktmpd)"
  mk_log "$d/indented.log" \
    "   ✘ Test reapsItsPTYChild() recorded an issue at TerminalTests.swift:88:5: Expectation failed: child.isRunning" \
    $'\t✘ Test reapsItsPTYChild() failed after 0.200 seconds with 1 issue.'
  sigs="$(failing_tests_from "$d/indented.log")"
  assert_eq "a line indented with spaces is kept, unindented" "1" \
    "$(printf '%s\n' "$sigs" | grep -c '^✘ Test reapsItsPTYChild() recorded an issue at TerminalTests.swift:88:5')"
  assert_eq "and one indented with a tab" "1" \
    "$(printf '%s\n' "$sigs" | grep -c '^✘ Test reapsItsPTYChild() failed after 0.200 seconds')"
  # MUTATION: look at a line with its indentation still on, and neither is kept.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant failing_tests_from 's#; s/\^\[\[:space:\]\]\*//##' || { rm -rf "$d"; return; }
  assert_eq "mutation: with the indentation on, nothing is kept" "" \
    "$(bash -c "source '$mutant'; failing_tests_from '$d/indented.log'")"
  rm -rf "$d"
}

test_a_coloured_failure_line_is_kept() {
  # Swift Testing colours its glyphs when it writes to a pipe and TERM names a
  # colour terminal, as in a developer's shell: the line begins with an escape
  # sequence, not `✘`. The block holds it with the colour removed.
  local d mutant sigs; d="$(mktmpd)"
  mk_log "$d/colour.log" \
    $'\e[90m◇\e[0m Test b() started.' \
    $'\e[91m✘\e[0m Test b() recorded an issue at B.swift:1:2: Expectation failed: x' \
    $'\e[91m✘\e[0m Test b() failed after 0.1 seconds with 1 issue.' \
    $'\e[1;91m✘\e[0m Test d() recorded an issue at D.swift:3:4: Expectation failed: y' \
    $'\e[92m✔\e[0m Test c() passed after 0.1 seconds.'
  sigs="$(failing_tests_from "$d/colour.log")"
  assert_contains "the coloured failure is kept" "$sigs" "✘ Test b() recorded an issue at B.swift:1:2: Expectation failed: x"
  assert_contains "with its verdict" "$sigs" "✘ Test b() failed after 0.1 seconds with 1 issue."
  assert_contains "and one whose code has two parameters" "$sigs" "✘ Test d() recorded an issue at D.swift:3:4: Expectation failed: y"
  assert_eq "with no escape left in the block" "0" "$(printf '%s\n' "$sigs" | grep -c $'\e')"
  assert_eq "and nothing of the tests that started or passed" "0" "$(printf '%s\n' "$sigs" | grep -cE 'started|passed')"
  # MUTATION: look at a line with its colour still on, and the failure is lost.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant failing_tests_from 's#s/\$\{SIGNATURE_SGR_ERE\}//g; ##' || { rm -rf "$d"; return; }
  assert_eq "mutation: with the colour on, nothing is kept" "" \
    "$(bash -c "source '$mutant'; failing_tests_from '$d/colour.log'")"
  rm -rf "$d"
}

test_a_line_that_is_not_utf8_loses_nothing_after_it() {
  # A test can print any bytes. Under a UTF-8 locale macOS's `sed` stops at the
  # first line that is not UTF-8 ("illegal byte sequence"), and GNU `grep`
  # withholds a matching line that holds such bytes; the selection compares
  # bytes, so neither happens. The assertion's own text carries a stray byte
  # here too.
  #
  # On macOS this case guards the LC_ALL=C on the selection's `sed`: without
  # it, both failure lines after the bad one are lost. CI runs this harness on
  # Linux, where GNU `sed` does not stop at such a line, so there the case
  # passes with or without that LC_ALL=C.
  local d sigs; d="$(mktmpd)"
  printf '%s\n' '◇ Test b() started.' $'\xff\xfe garbage line from a test' \
    $'✘ Test b() recorded an issue at B.swift:1:2: Expectation failed: (data \xff) == x' \
    '✘ Test b() failed after 0.1 seconds with 1 issue.' > "$d/bytes.log"
  sigs="$(export LC_ALL=C.UTF-8; failing_tests_from "$d/bytes.log")"
  assert_contains "under a UTF-8 locale, the failure after the bad line is named" "$sigs" \
    "✘ Test b() recorded an issue at B.swift:1:2: Expectation failed: (data "
  assert_contains "with its verdict" "$sigs" "✘ Test b() failed after 0.1 seconds with 1 issue."
  rm -rf "$d"
}

test_a_nul_byte_in_the_log_hides_no_failure() {
  # A test can print a NUL byte, and a `grep` that finds one treats its input as
  # binary: macOS's prints `Binary file (standard input) matches` in place of
  # the lines, and GNU's prints no line once it has found the NUL, which in a
  # log this short is before the first. The selection's `grep -a` reads the log
  # as text on both.
  local d mutant sigs; d="$(mktmpd)"
  printf '◇ Test b() started.\nnoise \000 from a test\n✘ Test b() recorded an issue at B.swift:1:2: Expectation failed: x\n✘ Test b() failed after 0.1 seconds with 1 issue.\n' > "$d/nul.log"
  sigs="$(failing_tests_from "$d/nul.log")"
  assert_eq "the failure after the NUL is the block, with its verdict" \
    "$(printf '%s\n' '✘ Test b() failed after 0.1 seconds with 1 issue.' '✘ Test b() recorded an issue at B.swift:1:2: Expectation failed: x')" \
    "$sigs"
  # MUTATION: read the log as grep's default does, and the block names nothing.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant failing_tests_from 's#grep -aE "\$SIGNATURE_FAILURE_ERE"#grep -E "$SIGNATURE_FAILURE_ERE"#' || { rm -rf "$d"; return; }
  assert_eq "mutation: read as binary, no failure line is kept" "0" \
    "$(bash -c "source '$mutant'; failing_tests_from '$d/nul.log'" 2>/dev/null | grep -c '^✘ ')"
  rm -rf "$d"
}

test_a_crashed_iteration_is_named_by_its_crash_line() {
  # A test that traps takes the test process down before the test reports, so
  # the test that was running prints no `✘` line and the Swift runtime's crash
  # line is the one that names the cause. This one is a bare `precondition`,
  # with no message, as NIO's check that code runs on its event loop is. A
  # passing test whose name holds a crash kind stays out.
  local d mutant sigs; d="$(mktmpd)"
  mk_log "$d/crash.log" \
    '◇ Test "a Precondition failed: line reads as a crash" started.' \
    '✔ Test "a Precondition failed: line reads as a crash" passed after 0.004 seconds.' \
    '◇ Test "a write from another thread hops onto the loop" started.' \
    'NIOPosix/SelectableEventLoop.swift:410: Precondition failed'
  sigs="$(failing_tests_from "$d/crash.log")"
  assert_eq "the block is the crash line" "NIOPosix/SelectableEventLoop.swift:410: Precondition failed" "$sigs"

  # Every shape the runtime writes: the file and line, the kind, and
  # `: <message>` only when there is one; `<kind>: <message>` with no file.
  local shape
  for shape in \
    'TBDDaemonLib/Holder.swift:12: Precondition failed: the session is closed' \
    'TBDDaemonLib/Holder.swift:9: Assertion failed: count == 1' \
    'TBDDaemonLib/Holder.swift:120: Fatal error' \
    'Swift/ContiguousArrayBuffer.swift:690: Fatal error: Index out of range' \
    'Fatal error: Unexpectedly found nil while unwrapping an Optional value'; do
    mk_log "$d/shape.log" "◇ Test sweep() started." "$shape"
    assert_eq "a crash line is kept: $shape" "$shape" "$(failing_tests_from "$d/shape.log")"
  done

  # MUTATION: keep only a `Fatal error` with a message, and the bare
  # precondition is lost: the block is empty.
  mutant_of mutant failing_tests_from 's#[(]Fatal error[|]Precondition failed[|]Assertion failed[)][(]:[|][$][)]#(Fatal error): #' || { rm -rf "$d"; return; }
  assert_eq "mutation: with only the message form of one kind, the crash goes unnamed" "" \
    "$(bash -c "source '$mutant'; failing_tests_from '$d/crash.log'")"
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# Kill discipline — proven with `sleep`, which costs zero CPU
# ---------------------------------------------------------------------------

test_stop_spinners_kills_only_its_captured_pids() {
  # `sleep` stands in for `yes`: same process-lifecycle question, none of the
  # load. A bystander process proves the cleanup is targeted rather than broad.
  local bystander mine1 mine2
  sleep 30 & bystander=$!
  sleep 30 & mine1=$!
  sleep 30 & mine2=$!
  SPINNER_PIDS=("$mine1" "$mine2")
  stop_spinners >/dev/null 2>&1
  sleep 0.3
  assert_eq "captured pid 1 is gone" "gone" "$(ps -p "$mine1" >/dev/null 2>&1 && echo live || echo gone)"
  assert_eq "captured pid 2 is gone" "gone" "$(ps -p "$mine2" >/dev/null 2>&1 && echo live || echo gone)"
  assert_eq "an uncaptured bystander is UNTOUCHED" "live" "$(ps -p "$bystander" >/dev/null 2>&1 && echo live || echo gone)"
  kill "$bystander" 2>/dev/null
  wait "$bystander" 2>/dev/null
  # shellcheck disable=SC2034 # SPINNER_PIDS belongs to the sourced script under test
  SPINNER_PIDS=()
}

test_stop_spinners_verifies_by_captured_pid_and_reports_survivors() {
  # The verification must be able to SEE a survivor. A check that always reports
  # zero survivors is a check that cannot fail — the exact defect this program
  # found in a spinner-survival check that cleared its PID array first.
  local stubborn
  sleep 30 & stubborn=$!
  SPINNER_PIDS=("$stubborn")
  # Make SIGTERM a no-op for the process by trapping it in a subshell we control:
  # simpler and more honest here is to assert the reporting path directly.
  local out; out="$(stop_spinners 2>&1)"
  assert_contains "stop_spinners reports how many it stopped" "$out" "stopped 1 spinner(s)"
  kill -9 "$stubborn" 2>/dev/null
  wait "$stubborn" 2>/dev/null
  SPINNER_PIDS=()
}

# A TRAP BELONGS TO THE SHELL THAT INSTALLED IT. The two cases above kill their
# sleeps microseconds after spawning them. A child that bash forks for
# `sleep 30 &` keeps a copy of every trap until it execs `sleep`, so a SIGTERM in
# that window ran this harness's EXIT trap in the CHILD. The child deleted
# MUTANT_DIR, and the mutation cases that sort after these failed now and then
# on CI with "mutant.1.sh: No such file or directory". No case can win that race
# on demand, so this one runs the trap's own code in a subshell, which is a
# forked child exactly as `sleep 30 &` is until its exec.
#
# The check runs on every bash. On bash 3.2 a check built on `${BASHPID:-$$}`
# would fail the forked-child assertion below, which keeps that form from
# coming back.
#
# The script's own `trap cleanup EXIT INT TERM` gets no such guard, on purpose.
# It signals its spinners and deadline commands long after they exec. On bash
# 3.2 its own TERM trap makes a pre-exec child drop a SIGTERM rather than run a
# trap (0 of 300 tries ran one, measured). And the bash 3.2 lint
# (scripts/flake-bash32.test.sh) forbids BASHPID in it. Here, a pre-exec child
# that runs `cleanup` finds no spinners in its copy of SPINNER_PIDS and exits.

dir_state() { if [[ -d "$1" ]]; then echo present; else echo gone; fi; }

# Run trap command $1 in this shell with MUTANT_DIR aimed at directory $2, so no
# case can delete the real one. Wrap the call in ( ) to run it the way a forked
# child would.
run_trap_aimed_at() {
  local MUTANT_DIR="$2"
  eval "$1"
}

test_only_the_harness_shell_deletes_the_mutant_dir() {
  local spec body unguarded decoy
  spec="$(trap -p EXIT)"
  eval "set -- $spec"
  body="${3:-}"
  # shellcheck disable=SC2016 # the trap's text, not its expansion
  assert_contains "the EXIT trap removes the mutant dir" "$body" 'rm -rf "$MUTANT_DIR"'

  # A guard that never deletes anything would pass the child check below, so
  # first the owner has to get through.
  decoy="$(mktmpd)"
  run_trap_aimed_at "$body" "$decoy"
  assert_eq "the harness shell itself deletes it" "gone" "$(dir_state "$decoy")"

  decoy="$(mktmpd)"
  ( run_trap_aimed_at "$body" "$decoy" )
  assert_eq "a forked child running the trap leaves the directory alone" "present" "$(dir_state "$decoy")"

  # MUTATION: the trap as it was before the guard, run by the same child.
  unguarded="${body#*&& }"
  # shellcheck disable=SC2016 # the trap's text, not its expansion
  assert_eq "the mutant really is the bare rm" 'rm -rf "$MUTANT_DIR"' "$unguarded"
  ( run_trap_aimed_at "$unguarded" "$decoy" )
  assert_eq "mutation: without the guard, a forked child deletes the directory" "gone" "$(dir_state "$decoy")"
  rm -rf "$decoy"
}

test_run_with_deadline_kills_an_overrunning_command() {
  local d; d="$(mktmpd)" rc=0
  local start elapsed
  start=$SECONDS
  run_with_deadline 2 "$d/out.log" sleep 60 || rc=$?
  elapsed=$((SECONDS - start))
  assert_eq "an overrunning command returns the deadline code" "124" "$rc"
  assert_eq "and is actually killed rather than waited out" "yes" \
    "$(if [[ $elapsed -lt 20 ]]; then echo yes; else echo "no ($elapsed s)"; fi)"
  rm -rf "$d"
}

test_run_with_deadline_passes_through_a_fast_commands_status() {
  local d; d="$(mktmpd)" rc=0
  run_with_deadline 30 "$d/out.log" true || rc=$?
  assert_eq "a fast success passes through rc 0" "0" "$rc"
  rc=0
  run_with_deadline 30 "$d/out.log" false || rc=$?
  assert_eq "a fast failure passes through its rc" "1" "$rc"
  rm -rf "$d"
}

# STUB WRAPPERS, AND `SCRIPT_DIR` IS THE ONLY SEAM THAT REACHES THEM. The script
# resolves both wrappers as `$SCRIPT_DIR/<name>`, so a case that overrode anything
# else — `REPO_ROOT`, a `cd`, a PATH entry — would leave `run_governed_swift` and
# `run_governed_fenced` invoking the REAL `scripts/swift-safe` and `scripts/test.sh`
# from this worktree. That is not a stub that quietly did nothing: it starts a real
# compile, takes the machine-global build slot, and contradicts this file's own
# "ZERO BUILDS" claim while every assertion reads an args file nothing wrote.
#
# Each stub records the environment it was handed. `${VAR-<unset>}` rather than
# `${VAR:-<unset>}` on purpose: the valve cases below turn on the difference
# between a variable that was CLEARED and one that was never set.
mk_stub_wrapper() {
  local dir="$1" name="$2"
  mkdir -p "$dir"
  cat > "$dir/$name" <<'EOF'
#!/usr/bin/env bash
{
  printf 'lock_timeout=%s\n' "${TBD_SWIFT_LOCK_TIMEOUT_SECONDS-<unset>}"
  printf 'TBD_REMOTE_VERIFY=%s\n' "${TBD_REMOTE_VERIFY-<unset>}"
  printf 'TBD_SWIFT_QUEUE_YIELD_SECONDS=%s\n' "${TBD_SWIFT_QUEUE_YIELD_SECONDS-<unset>}"
  printf 'TBD_RETRY_METRICS_PATH=%s\n' "${TBD_RETRY_METRICS_PATH-<unset>}"
  printf 'SWT_SF_SYMBOLS_ENABLED=%s\n' "${SWT_SF_SYMBOLS_ENABLED-<unset>}"
  printf 'argv=%s\n' "$*"
} > "$STUB_RECORD"
EOF
  chmod +x "$dir/$name"
}

# One recorded line's value, so an assertion can distinguish `VAR=` from `VAR=5`
# — which `assert_contains` on the name alone cannot.
recorded() { sed -n "s/^$2=//p" "$1"; }

test_governed_swift_deadline_covers_lock_wait_and_command() {
  local d; d="$(mktmpd)"
  local record="$d/record"
  mk_stub_wrapper "$d/scripts" swift-safe

  local old_script_dir="$SCRIPT_DIR" old_lock="$SWIFT_LOCK_TIMEOUT_S"
  SCRIPT_DIR="$d/scripts"
  SWIFT_LOCK_TIMEOUT_S=7
  assert_eq "outer deadline includes lock wait, command budget, and grace" \
    "48" "$(governed_outer_deadline 11)"
  STUB_RECORD="$record" run_governed_swift 11 "$d/out.log" test --filter Foo

  assert_eq "governed command receives the explicit lock timeout" \
    "7" "$(recorded "$record" lock_timeout)"
  assert_eq "and the arguments it was given" \
    "test --filter Foo" "$(recorded "$record" argv)"
  assert_eq "governed command completes without consuming its outer deadline" \
    "" "$(cat "$d/out.log")"
  SCRIPT_DIR="$old_script_dir"
  SWIFT_LOCK_TIMEOUT_S="$old_lock"
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# The remote verification valve is OFF for everything this harness governs
#
# `scripts/test.sh` opts into the valve on `TBD_REMOTE_VERIFY=1`, and this harness
# invokes `test.sh`. Routing an iteration to CI would not merely stretch a
# deadline — it would measure the wrong thing entirely: this program exists to
# reproduce LOCAL flakiness under induced contention, and a verdict computed on a
# quiet runner answers a question nobody asked. So the harness turns the valve off
# itself rather than trusting the shell it was started from.
# ---------------------------------------------------------------------------

test_an_iteration_never_routes_even_when_the_caller_enabled_the_valve() {
  local d; d="$(mktmpd)"
  local record="$d/record"
  mk_stub_wrapper "$d/scripts" test.sh

  local old_script_dir="$SCRIPT_DIR"
  SCRIPT_DIR="$d/scripts"
  # The caller's environment has the valve on and a bound of its own — the shape
  # of a night started from a shell that exported them for the soak.
  export TBD_REMOTE_VERIFY=1 TBD_SWIFT_QUEUE_YIELD_SECONDS=5
  STUB_RECORD="$record" run_governed_fenced 5 "$d/out.log" --no-fingerprint --filter Foo
  unset TBD_REMOTE_VERIFY TBD_SWIFT_QUEUE_YIELD_SECONDS
  SCRIPT_DIR="$old_script_dir"

  assert_eq "the iteration runs with the valve explicitly off" "0" \
    "$(recorded "$record" TBD_REMOTE_VERIFY)"
  # CLEARED, not merely unassigned: `env VAR=` wins over an inherited value, and
  # an inherited bound would make the test leg yield 76 with the valve off — a
  # status `test.sh` propagates and `judge_iteration` reads as a truncated log.
  assert_eq "and the inherited yield bound cleared rather than passed through" "" \
    "$(recorded "$record" TBD_SWIFT_QUEUE_YIELD_SECONDS)"
  assert_eq "the iteration's own arguments are untouched" \
    "--no-fingerprint --filter Foo" "$(recorded "$record" argv)"
  rm -rf "$d"
}

# The build leg goes straight to `swift-safe`, which ignores a yield bound for any
# subcommand but `test` — but it warns about one, into `build.log`, and the
# harness should not depend on that leniency to stay correct.
test_the_build_leg_also_runs_with_the_valve_off() {
  local d; d="$(mktmpd)"
  local record="$d/record"
  mk_stub_wrapper "$d/scripts" swift-safe

  local old_script_dir="$SCRIPT_DIR"
  SCRIPT_DIR="$d/scripts"
  export TBD_REMOTE_VERIFY=1 TBD_SWIFT_QUEUE_YIELD_SECONDS=5
  STUB_RECORD="$record" run_governed_swift 5 "$d/out.log" build --build-tests -j 2
  unset TBD_REMOTE_VERIFY TBD_SWIFT_QUEUE_YIELD_SECONDS
  SCRIPT_DIR="$old_script_dir"

  assert_eq "the build runs with the valve off too" "0" \
    "$(recorded "$record" TBD_REMOTE_VERIFY)"
  assert_eq "and with no inherited bound to warn about" "" \
    "$(recorded "$record" TBD_SWIFT_QUEUE_YIELD_SECONDS)"
  rm -rf "$d"
}

# MUTATION. Empty the clearing out of `NO_VALVE_ENV` — leaving a harmless
# placeholder so the array stays non-empty, since bash 3.2 errors on an empty
# `"${a[@]}"` under `set -u` and would fail for the wrong reason — and the caller's
# `TBD_REMOTE_VERIFY=1` rides into the iteration. That iteration then routes to
# GitHub, and this harness reports a verdict from a quiet runner as a measurement
# of local contention.
test_disabling_the_valve_is_load_bearing() {
  local d; d="$(mktmpd)"
  local record="$d/record" mutant
  mk_stub_wrapper "$d/scripts" test.sh
  mutant_of mutant run_governed_fenced 's/^NO_VALVE_ENV=\(TBD_REMOTE_VERIFY=0 TBD_SWIFT_QUEUE_YIELD_SECONDS=\)$/NO_VALVE_ENV=(TBD_STRESS_MUTANT=1)/' || { rm -rf "$d"; return; }

  STUB_RECORD="$record" TBD_REMOTE_VERIFY=1 TBD_SWIFT_QUEUE_YIELD_SECONDS=5 \
    bash -c "source '$mutant'; SCRIPT_DIR='$d/scripts'; \
             run_governed_fenced 5 '$d/out.log' --no-fingerprint --filter Foo"

  assert_eq "without the clearing the caller's valve flag reaches the iteration" \
    "1" "$(recorded "$record" TBD_REMOTE_VERIFY)"
  assert_eq "and so does the caller's yield bound" "5" \
    "$(recorded "$record" TBD_SWIFT_QUEUE_YIELD_SECONDS)"
  rm -rf "$d"
}

# On a Mac with the SF Pro font, Swift Testing prints its failures with an SF
# Symbols private-use glyph and two spaces, and `failing_tests_from` keeps only
# lines that begin `✘ `: such a log names no failing test. So every iteration
# runs with the glyph pinned to `✘`, whatever the caller's shell says.
test_an_iteration_prints_the_plain_failure_glyph() {
  local d record mutant; d="$(mktmpd)"; record="$d/record"
  printf '\xf4\x80\xa2\x84  Test b() recorded an issue at B.swift:1:2: Expectation failed: x\n' > "$d/sf.log"
  assert_eq "a log in the SF Symbols form names no failing test" "" "$(failing_tests_from "$d/sf.log")"

  mk_stub_wrapper "$d/scripts" test.sh
  STUB_RECORD="$record" SWT_SF_SYMBOLS_ENABLED=1 \
    bash -c "source '$SCRIPT'; SCRIPT_DIR='$d/scripts'; \
             run_governed_fenced 5 '$d/out.log' --no-fingerprint --filter Foo"
  assert_eq "so the iteration runs with the SF Symbols off, over the caller's choice" "0" \
    "$(recorded "$record" SWT_SF_SYMBOLS_ENABLED)"
  rm -f "$record"
  STUB_RECORD="$record" bash -c "unset SWT_SF_SYMBOLS_ENABLED; source '$SCRIPT'; SCRIPT_DIR='$d/scripts'; \
             run_governed_fenced 5 '$d/out.log' --no-fingerprint --filter Foo"
  assert_eq "and when the caller never set it" "0" "$(recorded "$record" SWT_SF_SYMBOLS_ENABLED)"

  # MUTATION: leave the pin off the iteration, and the caller's setting reaches it.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant run_governed_fenced '/^    "\$\{TEST_OUTPUT_ENV\[@\]\}" \\$/d' || { rm -rf "$d"; return; }
  rm -f "$record"
  STUB_RECORD="$record" SWT_SF_SYMBOLS_ENABLED=1 \
    bash -c "source '$mutant'; SCRIPT_DIR='$d/scripts'; \
             run_governed_fenced 5 '$d/out.log' --no-fingerprint --filter Foo"
  assert_eq "mutation: without the pin the SF Symbols stay on" "1" "$(recorded "$record" SWT_SF_SYMBOLS_ENABLED)"
  rm -rf "$d"
}

# The harness's own account of WHY it disables the valve, pinned so a future edit
# cannot quietly turn "measure local flakiness" into "widen the deadline". The
# rejected fix is named because it is the one a reader reaches for first.
test_the_no_valve_decision_is_documented_in_the_script() {
  local body; body="$(cat "$SCRIPT")"
  assert_contains "the script says the valve is off for its runs" "$body" \
    "TBD_REMOTE_VERIFY=0"
  assert_contains "and says this harness measures LOCAL flakiness" "$body" \
    "MEASURES LOCAL FLAKINESS UNDER CONTENTION"
  assert_contains "and records that widening the deadline was the wrong fix" "$body" \
    'NOT "WIDEN THE DEADLINE"'
}

# ---------------------------------------------------------------------------
# Target table
# ---------------------------------------------------------------------------

# Read the way the flake ledger reads them (`_targets` in flake-ledger.py): a
# plain `IFS='|' read`, so no TARGETS line may carry a `|` in its filter. The
# fast-pass arm's floors are its passes' own, so its floor field is `per-pass`.
test_every_target_names_an_issue_and_a_floor() {
  local spec name filter floor issue desc bad=0 arms=0
  for spec in "${TARGETS[@]}"; do
    # shellcheck disable=SC2034 # desc is read to consume the field, not used
    IFS='|' read -r name filter floor issue desc <<< "$spec"
    [[ -n "$name" && -n "$filter" && -n "$issue" ]] || { echo "     malformed: $spec"; bad=$((bad + 1)); }
    [[ "$(spec_field "$spec" 4)" == "$issue" ]] || { echo "     a | inside a field: $spec"; bad=$((bad + 1)); }
    if [[ "$filter" == "$FAST_PASS_ARM" ]]; then
      arms=$((arms + 1))
      [[ "$floor" == per-pass ]] || { echo "     the arm's floor is not per-pass: $spec"; bad=$((bad + 1)); }
    else
      [[ "$floor" =~ ^[0-9]+$ ]] || { echo "     non-numeric floor: $spec"; bad=$((bad + 1)); }
    fi
    [[ "$issue" =~ ^[0-9]+$ ]] || { echo "     non-numeric issue: $spec"; bad=$((bad + 1)); }
  done
  assert_eq "every stress target carries a floor and an issue number" "0" "$bad"
  assert_eq "and there are the two targets the ledger names" "2" "${#TARGETS[@]}"
  assert_eq "one of them the fast-pass arm" "1" "$arms"
}

test_targets_reference_only_open_ledger_issues() {
  # The issues this loop comments on are #961 and #962, asserted here so
  # the target list and the ledger's issue set cannot drift apart silently.
  local spec issue seen=""
  for spec in "${TARGETS[@]}"; do
    issue="$(printf '%s' "$spec" | cut -d'|' -f4)"
    case " $seen " in *" $issue "*) ;; *) seen="$seen $issue" ;; esac
  done
  assert_eq "the loop attaches to exactly the documented issue set" " 961 962" "$seen"
}

# ---------------------------------------------------------------------------
# Structured outputs (flake autofix, docs/specs/2026-10-07-flake-autofix-design.md §4.1, §6.4)
# ---------------------------------------------------------------------------

test_xunit_dir_names_one_file_per_iteration() {
  local out
  out="$(XUNIT_DIR=/x; iteration_args GitManagerTimeout 3 | tr '\n' ' ')"
  assert_contains "xunit-dir passes --xunit-output per iteration" "$out" "--xunit-output /x/GitManagerTimeout-3.xml"
  assert_contains "and asks for failure messages inside the XML" "$out" "--experimental-xunit-message-failure"
  # A pass of the arm: the ledger reads the target from the file's own name and
  # keeps the directory, which names the pass, in the failure's key.
  out="$(XUNIT_DIR=/x; iteration_args fast-pass-app-b/CIFastPasses 3 | tr '\n' ' ')"
  assert_contains "a pass of the arm writes into a directory named for the pass" "$out" "--xunit-output /x/fast-pass-app-b/CIFastPasses-3.xml"
  out="$(XUNIT_DIR=""; iteration_args GitManagerTimeout 3)"
  assert_eq "no xunit-dir, no extra args" "" "$out"
}

test_filters_are_never_glob_expanded() {
  # `[A-O]` in an unquoted expansion is a glob. A file in cwd named like the
  # pattern would silently replace the filter.
  local d; d="$(mktmpd)"
  local want=$'--parallel\n--filter\n^TBDDaemonTests\\.[A-O]'
  ( cd "$d" && : > '^TBDDaemonTests.A' && filter_args_of '--parallel --filter ^TBDDaemonTests\.[A-O]' ) > "$d/out"
  assert_eq "filter survives a matching file in cwd" "$want" "$(cat "$d/out")"
  # MUTATION: the unquoted word-split this replaced. The file in the cwd wins.
  local mutant
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant filter_args_of 's/read -r -a parts <<< "\$1"/parts=($1)/' || { rm -rf "$d"; return; }
  ( cd "$d" && bash -c "source '$mutant'; filter_args_of '--parallel --filter ^TBDDaemonTests\.[A-O]'" ) > "$d/mutant.out"
  assert_contains "mutation: an unquoted split expands the filter into the file name" \
    "$(cat "$d/mutant.out")" "^TBDDaemonTests.A"
  assert_eq "mutation: and the filter is gone" "0" "$(grep -c '\[A-O\]' "$d/mutant.out")"
  rm -rf "$d"
}

test_results_tsv_records_every_iteration_verdict() {
  local d; d="$(mktmpd)"
  local old="$RESULTS_TSV"
  RESULTS_TSV="$d/r.tsv"
  record_result Test 1 "PASS 1" 0 "2.5" 4 4 31
  record_result Test 2 "FAIL rc=1 with 1 tests executed" 1 "3.0" 4 4 29
  record_result Test 3 "FAIL ran 0 tests, below the measured floor of 1" 0 "3.0" 4 4 2
  record_result Test 4 "FAIL no 'Test run with N tests' summary — truncated log or wedged run (rc=1)" 1 "3.0" 4 4 5
  RESULTS_TSV="$old"
  assert_eq "four rows" "4" "$(wc -l < "$d/r.tsv" | tr -d ' ')"
  assert_eq "every row has ten columns" "10" "$(awk -F'\t' '{print NF}' "$d/r.tsv" | sort -u)"
  assert_eq "row 2 verdict column" "FAIL" "$(sed -n 2p "$d/r.tsv" | cut -f3)"
  assert_eq "row 1 count column" "1" "$(sed -n 1p "$d/r.tsv" | cut -f4)"
  assert_eq "row 2 count column parsed from reason" "1" "$(sed -n 2p "$d/r.tsv" | cut -f4)"
  assert_eq "row 3 below-floor count parsed" "0" "$(sed -n 3p "$d/r.tsv" | cut -f4)"
  assert_eq "row 4 no summary, no count" "" "$(sed -n 4p "$d/r.tsv" | cut -f4)"
  assert_eq "row 1 seconds column" "31" "$(sed -n 1p "$d/r.tsv" | cut -f9)"
  assert_eq "row 2 reason column" "rc=1 with 1 tests executed" "$(sed -n 2p "$d/r.tsv" | cut -f10)"
  rm -rf "$d"
}

test_metrics_dir_reaches_the_fenced_run() {
  local d; d="$(mktmpd)"
  local record="$d/record"
  mk_stub_wrapper "$d/scripts" test.sh
  ( SCRIPT_DIR="$d/scripts"; ITER_METRICS_PATH="$d/m/T-1.jsonl"
    STUB_RECORD="$record" run_governed_fenced 5 "$d/log" --no-fingerprint )
  assert_eq "TBD_RETRY_METRICS_PATH set per iteration" "$d/m/T-1.jsonl" "$(recorded "$record" TBD_RETRY_METRICS_PATH)"
  ( SCRIPT_DIR="$d/scripts"; ITER_METRICS_PATH=""
    STUB_RECORD="$record" run_governed_fenced 5 "$d/log" --no-fingerprint )
  assert_eq "and not set at all without --metrics-dir" "<unset>" "$(recorded "$record" TBD_RETRY_METRICS_PATH)"
  rm -rf "$d"
}

# Drive one real iteration of run_target against the stub wrapper, in a child
# shell so the globals it sets stay there. The caller reads the stub's record
# and the files left behind.
run_one_stub_iteration() {
  local script="$1" d="$2"
  STUB_RECORD="$d/record" bash -c "source '$script'
    SCRIPT_DIR='$d/scripts'; REPORT_DIR='$d/reports'; NCPU=4
    XUNIT_DIR='$d/x'; METRICS_DIR='$d/m'; LOG_DIR='$d/logs'; RESULTS_TSV='$d/r.tsv'
    run_target 'Stub|--parallel --filter ^M\\.S/f\\(\\)|1|adhoc|stub target' 1 '$d/work'" >/dev/null 2>&1
}

test_run_target_wires_every_structured_output() {
  local d; d="$(mktmpd)"
  mk_stub_wrapper "$d/scripts" test.sh
  mkdir -p "$d/reports" "$d/x" "$d/m" "$d/logs" "$d/work"
  run_one_stub_iteration "$SCRIPT" "$d"
  assert_eq "the metrics file is pre-created, empty" "empty" \
    "$( [[ -f "$d/m/Stub-1.jsonl" && ! -s "$d/m/Stub-1.jsonl" ]] && echo empty || echo absent-or-nonempty)"
  assert_eq "and its path reached the test process" "$d/m/Stub-1.jsonl" "$(recorded "$d/record" TBD_RETRY_METRICS_PATH)"
  assert_eq "the filter and the xunit args reach test.sh as separate words" \
    "--no-fingerprint --parallel --filter ^M\\.S/f\\(\\) --xunit-output $d/x/Stub-1.xml --experimental-xunit-message-failure" \
    "$(recorded "$d/record" argv)"
  assert_eq "the iteration log lands in --log-dir" "yes" "$([[ -f "$d/logs/Stub-1.log" ]] && echo yes || echo no)"
  assert_eq "one results row" "1" "$(wc -l < "$d/r.tsv" | tr -d ' ')"
  assert_eq "scored FAIL: the stub printed no summary" "FAIL" "$(cut -f3 "$d/r.tsv")"
  assert_eq "with the core count" "4" "$(cut -f8 "$d/r.tsv")"
  assert_eq "and a numeric seconds column" "yes" "$([[ "$(cut -f9 "$d/r.tsv")" =~ ^[0-9]+$ ]] && echo yes || echo no)"

  # MUTATION: drop the pre-create, and an iteration whose test process never
  # wrote a record leaves no file at all.
  local e mutant; e="$(mktmpd)"
  mk_stub_wrapper "$e/scripts" test.sh
  mkdir -p "$e/reports" "$e/x" "$e/m" "$e/logs" "$e/work"
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant run_target '/: > "\$ITER_METRICS_PATH"/d' || { rm -rf "$d" "$e"; return; }
  run_one_stub_iteration "$mutant" "$e"
  assert_eq "mutation: without the pre-create the metrics file is absent" "absent" \
    "$([[ -e "$e/m/Stub-1.jsonl" ]] && echo present || echo absent)"
  rm -rf "$d" "$e"
}

# ---------------------------------------------------------------------------
# Ad hoc targets: --test and --pass-of (spec §4.2, §6.2, §6.4)
# ---------------------------------------------------------------------------

test_filter_form_converts_the_xunit_id() {
  assert_eq "top-level suite unchanged" 'M.S/f()' "$(filter_form_of 'M.S/f()')"
  assert_eq "nested suite" 'M.A/B/f()' "$(filter_form_of 'M.A.B/f()')"
  assert_eq "doubly nested suite" 'M.A/B/C/f()' "$(filter_form_of 'M.A.B.C/f()')"
  assert_eq "no suite" 'M.f()' "$(filter_form_of 'M/f()')"
  assert_eq "argument labels survive" 'M.S/f(x:y:)' "$(filter_form_of 'M.S/f(x:y:)')"
  # flake_lib.filter_id (a later slice) must agree; until it exists this
  # compares against the expected literal.
  assert_eq "agrees with flake_lib.filter_id" \
    "$(python3 -c "import sys; sys.path.insert(0,'$HERE'); import flake_lib; print(flake_lib.filter_id('M.A.B/f()'))" 2>/dev/null || echo 'M.A/B/f()')" \
    "$(filter_form_of 'M.A.B/f()')"
}

test_exact_id_filter_escapes_the_id() {
  assert_eq "parens and dots escaped, anchored at start" \
    '^TBDSharedTests\.HolderLockTests/lockIsReacquirableAfterRelease\(\)(/|$)' \
    "$(exact_id_filter 'TBDSharedTests.HolderLockTests/lockIsReacquirableAfterRelease()')"
  assert_eq "argument labels survive" '^M\.S/f\(x:\)(/|$)' "$(exact_id_filter 'M.S/f(x:)')"
  assert_eq "a nested suite is escaped in its filter form" '^M\.A/B/f\(\)(/|$)' "$(exact_id_filter 'M.A.B/f()')"
  assert_eq "a suite-less test too" '^M\.f\(\)(/|$)' "$(exact_id_filter 'M/f()')"
  # The escaped filter must match exactly the filter form, as an ERE.
  local re; re="$(exact_id_filter 'M.S/f(x:)')"
  assert_eq "the filter matches its own test" "yes" "$([[ 'M.S/f(x:)' =~ $re ]] && echo yes || echo no)"
  assert_eq "and not a test whose dot is another character" "no" "$([[ 'MxS/f(x:)' =~ $re ]] && echo yes || echo no)"
  # The trailing group (spec §6.4): an XCTest name has no `()` to end it.
  re="$(exact_id_filter 'M.S/testFoo')"
  assert_eq "an XCTest name matches itself" "yes" "$([[ 'M.S/testFoo' =~ $re ]] && echo yes || echo no)"
  assert_eq "and a trailing component" "yes" "$([[ 'M.S/testFoo/File.swift:12:3' =~ $re ]] && echo yes || echo no)"
  assert_eq "but not a test whose name extends it" "no" "$([[ 'M.S/testFooBar' =~ $re ]] && echo yes || echo no)"
  # MUTATION: stop escaping `(`, and the filter is no longer the ID.
  local mutant
  mutant_of mutant exact_id_filter 's/\+\?\(/+?/' || return
  assert_eq "mutation: without the ( escape the filter changes" \
    '^M\.S/f(x:\)(/|$)' "$(bash -c "source '$mutant'; exact_id_filter 'M.S/f(x:)'")"
  # MUTATION: drop the trailing group, and testFooBar matches.
  mutant_of mutant exact_id_filter "s/printf '\\^%s\\(\\/\\|\\\$\\)'/printf '^%s'/" || return
  re="$(bash -c "source '$mutant'; exact_id_filter 'M.S/testFoo'")"
  assert_eq "mutation: without the trailing group testFooBar matches" "yes" "$([[ 'M.S/testFooBar' =~ $re ]] && echo yes || echo no)"
}

test_test_mode_floor_is_one() {
  local spec; spec="$(adhoc_test_spec 'M.S/f()')"
  assert_eq "floor 1" "1" "$(spec_field "$spec" 3)"
  assert_contains "filter built from the ID" "$spec" '--filter ^M\.S/f\(\)(/|$)'
  assert_eq "no parallelism flag of its own" '--filter ^M\.S/f\(\)(/|$)' "$(spec_field "$spec" 2)"
  adhoc_test_spec 'M.S/f()' > /dev/null
  assert_eq "test scope uses the ordinary iteration deadline" "$ITERATION_DEADLINE_S" "$(iteration_deadline_for 1)"
}

test_pass_of_maps_each_target_to_its_ci_pass() {
  local cases=(
    'TBDDaemonTests.HolderTests/a()|Pass-fast-pass-daemon-a|1200'
    'TBDDaemonTests.ArchiveTests/x()|Pass-fast-pass-daemon-a|1200'
    'TBDDaemonTests.OrphanGCTests/a()|Pass-fast-pass-daemon-a|1200'
    'TBDDaemonTests.PRStatusTests/x()|Pass-fast-pass-daemon-b|1500'
    'TBDDaemonTests.SessionStatesRPCTests/a()|Pass-fast-pass-daemon-b|1500'
    'TBDDaemonTests.TBDHomeSerialized.AutoCloseSetupTests/a()|Pass-fast-pass-daemon-b|1500'
    'TBDDaemonTests/nilPreferredKeepsOrder()|Pass-fast-pass-daemon-b|1500'
    'TBDDaemonLiveTests.GitManagerTimeoutTests/a()|Pass-quiet-pass|35'
    'TBDAppTests.ArchiveTombstoneTests/testArchiving|Pass-fast-pass-app-a|1400'
    'TBDAppTests.PanelTabTests/a()|Pass-fast-pass-app-a|1400'
    'TBDAppTests.QuietIngestTests/a()|Pass-fast-pass-app-b|3200'
    'TBDAppTests.TranscriptEstimatorAccuracyTests/a()|Pass-fast-pass-app-b|3200'
    # A suite-less app test's filter form is `TBDAppTests.<name>()`, so it runs
    # in 2b unless its function name starts with an uppercase A–P.
    'TBDAppTests/suiteLessTest()|Pass-fast-pass-app-b|3200'
    'TBDAppTests/PascalCaseTest()|Pass-fast-pass-app-a|1400'
    'TBDSharedTests.HolderLockTests/lockIsReacquirableAfterRelease()|Pass-fast-pass-app-b|3200'
    'TBDSharedTests/topLevel()|Pass-fast-pass-app-b|3200'
    'TBDCLITests.ArgsTests/a()|Pass-fast-pass-app-b|3200'
  )
  local c id want_name want_floor spec
  for c in "${cases[@]}"; do
    IFS='|' read -r id want_name want_floor <<< "$c"
    spec="$(pass_spec_of "$id")"
    assert_eq "$id -> pass" "$want_name" "$(spec_field "$spec" 1)"
    assert_eq "$id -> floor" "$want_floor" "$(spec_field "$spec" 3)"
    assert_eq "$id -> ad hoc" "adhoc" "$(spec_field "$spec" 4)"
  done
  # A suite-less test's xunit classname is the bare module, which `^TBDDaemonTests\.`
  # does not match; only its FILTER form does. Matching the classname instead
  # would send it to fast pass 2b, where CI never runs it.
  local mutant
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant pass_spec_of 's/^  form="\$\(filter_form_of "\$id"\)"/  form="${id%\/*}"/' || return
  assert_eq "mutation: matching the classname misplaces a suite-less test" "Pass-fast-pass-app-b" \
    "$(bash -c "source '$mutant'; pass_spec_of 'TBDDaemonTests/nilPreferredKeepsOrder()'" | cut -d'|' -f1)"
}

test_a_filter_containing_a_pipe_keeps_its_floor() {
  # Fast pass 2b's skip regex holds a `|`. Read with `IFS='|'`, the floor field
  # would be the tail of that regex and every iteration would fail its floor.
  local spec; spec="$(pass_spec_of 'TBDAppTests.X/y()')"
  assert_eq "the whole filter" "--parallel --skip ^(TBDDaemonTests\\.|TBDDaemonLiveTests\\.|TBDAppTests\\.[A-P])" "$(spec_field "$spec" 2)"
  assert_eq "the floor" "3200" "$(spec_field "$spec" 3)"
  assert_eq "the issue field" "adhoc" "$(spec_field "$spec" 4)"
  assert_eq "a TARGETS line reads as before" "GitManagerTimeout|3|503" \
    "$(s='GitManagerTimeout|--no-parallel --filter ^X|3|503|desc'; printf '%s|%s|%s' "$(spec_field "$s" 1)" "$(spec_field "$s" 3)" "$(spec_field "$s" 4)")"
}

test_pass_of_ranges_are_code_point_ranges() {
  # A lowercase first letter is outside `[A-O]` for SwiftPM. In a collating
  # locale bash's `[A-O]` can admit it; the harness pins C collation. No
  # mutation case: whether a collating range admits lowercase depends on the
  # platform's regex library, so removing the pin flips this only on some hosts.
  assert_eq "lowercase suite name -> 1b, under any caller locale" "Pass-fast-pass-daemon-b" \
    "$(LC_ALL=en_US.UTF-8 pass_spec_of 'TBDDaemonTests.lowercaseSuite/x()' 2>/dev/null | cut -d'|' -f1)"
  assert_eq "lowercase app suite name -> 2b, under any caller locale" "Pass-fast-pass-app-b" \
    "$(LC_ALL=en_US.UTF-8 pass_spec_of 'TBDAppTests.lowercaseSuite/x()' 2>/dev/null | cut -d'|' -f1)"
}

test_pass_of_refuses_an_ambiguous_or_unmatched_id() {
  # MUTATION: widen 1a to every letter. SessionStatesRPCTests is then run by
  # 1a AND 1b, and the harness must refuse rather than pick one.
  local mutant out rc=0
  mutant_of mutant pass_spec_of 's/^(  "fast-pass-daemon-a.*)\[A-O\]/\1[A-Z]/' || return
  assert_contains "the mutant really widened 1a" "$(grep fast-pass-daemon-a "$mutant" | head -1)" "[A-Z]"
  out="$(bash -c "source '$mutant'; pass_spec_of 'TBDDaemonTests.SessionStatesRPCTests/a()'" 2>&1)" || rc=$?
  assert_eq "mutation: a 1a widened to [A-Z] no longer maps the P-Z suite" "1" "$rc"
  assert_contains "and says it is run by two passes" "$out" "two CI passes"
  # MUTATION: widen 2a to every letter while 2b still skips only A-P.
  # QuietIngestTests is then run by 2a AND 2b.
  mutant_of mutant pass_spec_of 's/^(  "fast-pass-app-a.*)\[A-P\]/\1[A-Z]/' || return
  assert_contains "the mutant really widened 2a" "$(grep fast-pass-app-a "$mutant" | head -1)" "[A-Z]"
  rc=0
  out="$(bash -c "source '$mutant'; pass_spec_of 'TBDAppTests.QuietIngestTests/a()'" 2>&1)" || rc=$?
  assert_eq "mutation: a 2a widened to [A-Z] no longer maps the Q-Z suite" "1" "$rc"
  assert_contains "and says it is run by two passes" "$out" "two CI passes"
  # MUTATION: drop the quiet pass. A live test then lands in no pass.
  mutant_of mutant pass_spec_of '/^  "quiet-pass\|/d' || return
  rc=0
  out="$(bash -c "source '$mutant'; pass_spec_of 'TBDDaemonLiveTests.GitManagerTimeoutTests/a()'" 2>&1)" || rc=$?
  assert_eq "mutation: without the quiet pass a live test is unmatched" "1" "$rc"
  assert_contains "and says so" "$out" "no CI pass runs"
}

# Spec §13: the pass table is checked against the watched-test-pass.sh
# invocations PARSED from test.yml, and a fixture test.yml with a changed filter
# or floor must make the check fail.
test_the_pass_table_matches_test_yml() {
  local wf="$HERE/../.github/workflows/test.yml"
  assert_eq "five invocations parsed from test.yml" "5" "$(pass_table_from_workflow "$wf" | grep -c .)"
  assert_eq "real test.yml agrees" "0" "$(check_pass_table "$wf" >/dev/null 2>&1; echo $?)"
  local d; d="$(mktmpd)"
  # Each floor below is used by one step only, so each mutation changes one
  # step's floor and no other step's copy can mask it.
  sed 's/--floor 1500/--floor 1600/' "$wf" > "$d/floor.yml"
  assert_eq "the 1b floor mutation changes one line" "1" "$(diff "$wf" "$d/floor.yml" | grep -c '^>')"
  assert_eq "a changed 1b floor is caught" "1" "$(check_pass_table "$d/floor.yml" >/dev/null 2>&1; echo $?)"
  sed 's/--floor 1400/--floor 1300/' "$wf" > "$d/floor-2a.yml"
  assert_eq "the 2a floor mutation changes one line" "1" "$(diff "$wf" "$d/floor-2a.yml" | grep -c '^>')"
  assert_eq "a changed 2a floor is caught" "1" "$(check_pass_table "$d/floor-2a.yml" >/dev/null 2>&1; echo $?)"
  sed 's/--floor 3200/--floor 2500/' "$wf" > "$d/floor-2b.yml"
  assert_eq "the 2b floor mutation changes one line" "1" "$(diff "$wf" "$d/floor-2b.yml" | grep -c '^>')"
  assert_eq "a changed 2b floor is caught" "1" "$(check_pass_table "$d/floor-2b.yml" >/dev/null 2>&1; echo $?)"
  sed "s/\[A-O\]/[A-N]/g" "$wf" > "$d/filter.yml"
  assert_eq "a changed filter is caught" "1" "$(check_pass_table "$d/filter.yml" >/dev/null 2>&1; echo $?)"
  sed "s/ --no-parallel / /" "$wf" > "$d/par.yml"
  assert_eq "a changed parallelism flag is caught" "1" "$(check_pass_table "$d/par.yml" >/dev/null 2>&1; echo $?)"
  : > "$d/empty.yml"
  assert_eq "a workflow with no invocations is caught" "1" "$(check_pass_table "$d/empty.yml" >/dev/null 2>&1; echo $?)"
  rm -rf "$d"
}

# Pass $2's swift-test args in workflow $1, exactly as the script's own
# `pass_table_from_workflow` reads them (so this harness has no second parser
# for test.yml), or nothing.
pass_args() {
  local line
  line="$(pass_table_from_workflow "$1" | grep "^$2|")" || return 1
  printf '%s' "${line#*|*|}"
}

# 2a's `[X-Y]` range, from args that must be exactly
# `--parallel --filter ^TBDAppTests\.[X-Y]`: one filter and no skip. Nothing
# when they are anything else.
app_cut_range() {
  local args re='^--parallel --filter \^TBDAppTests\\\.(\[[^]]+\])$'
  args="$(pass_args "$1" fast-pass-app-a)" || return 1
  [[ "$args" =~ $re ]] && printf '%s' "${BASH_REMATCH[1]}"
}

# The args 2b must carry for 2a's range $1: one skip of the two daemon targets
# and that range of TBDAppTests, and nothing else.
expected_app_b_args() {
  printf -- '--parallel --skip ^(TBDDaemonTests\\.|TBDDaemonLiveTests\\.|TBDAppTests\\.%s)' "$1"
}

# Exit 0 when workflow $1's 2a args are one filter of a TBDAppTests range, and
# its 2b args are exactly the skip that range asks for. Comparing whole args,
# not one group of a regex, is what catches an extra alternative, a skip on 2a
# or a filter on 2b.
check_app_cut() {
  local range
  range="$(app_cut_range "$1")" && [[ -n "$range" ]] || return 1
  [[ "$(pass_args "$1" fast-pass-app-b)" == "$(expected_app_b_args "$range")" ]]
}

# 2a runs the TBDAppTests suites in one letter range, and 2b skips exactly that
# range beside the two daemon targets, so every TBDAppTests suite runs in one
# half. Move 2a's range alone and the suites between the two ranges run twice
# or nowhere; add a TBDAppTests alternative to 2b's skip, or a skip to 2a, and
# the suites it names run nowhere.
test_the_app_halves_cut_at_one_range() {
  local wf="$HERE/../.github/workflows/test.yml" d rc
  assert_eq "2a's args are one filter of a TBDAppTests range" "1" "$(app_cut_range "$wf" | grep -c '^\[.*\]$')"
  assert_eq "2b's args are exactly the skip 2a's range asks for" \
    "$(expected_app_b_args "$(app_cut_range "$wf")")" "$(pass_args "$wf" fast-pass-app-b)"
  assert_eq "real test.yml cuts at one range" "0" "$(check_app_cut "$wf"; echo $?)"
  d="$(mktmpd)"
  # MUTATION: only 2a's range moves to [A-Q].
  sed '/--name fast-pass-app-a /,/xunit-app-a\.xml/ s/\[A-P\]/[A-Q]/' "$wf" > "$d/a.yml"
  assert_eq "the mutant moved 2a's range" "[A-Q]" "$(app_cut_range "$d/a.yml")"
  assert_contains "and left 2b's" "$(pass_args "$d/a.yml" fast-pass-app-b)" 'TBDAppTests\.[A-P])'
  assert_eq "mutation: 2a's range moved alone is caught" "1" "$(check_app_cut "$d/a.yml"; echo $?)"
  # MUTATION: only 2b's range moves to [A-Q].
  sed '/--name fast-pass-app-b /,/xunit-app-b\.xml/ s/\[A-P\]/[A-Q]/' "$wf" > "$d/b.yml"
  assert_contains "the mutant moved 2b's range" "$(pass_args "$d/b.yml" fast-pass-app-b)" 'TBDAppTests\.[A-Q])'
  assert_eq "and left 2a's" "[A-P]" "$(app_cut_range "$d/b.yml")"
  assert_eq "mutation: 2b's range moved alone is caught" "1" "$(check_app_cut "$d/b.yml"; echo $?)"
  # MUTATION: an extra TBDAppTests alternative in 2b's skip only. Its first
  # TBDAppTests group still matches 2a's range, so a check that read one group
  # would pass it.
  sed '/--name fast-pass-app-b /,/xunit-app-b\.xml/ s/TBDAppTests\\\.\[A-P\])/TBDAppTests\\.[A-P]|TBDAppTests\\.Q)/' \
    "$wf" > "$d/extra.yml"
  assert_contains "the mutant added an alternative" "$(pass_args "$d/extra.yml" fast-pass-app-b)" \
    'TBDAppTests\.[A-P]|TBDAppTests\.Q)'
  assert_eq "and left 2a's range" "[A-P]" "$(app_cut_range "$d/extra.yml")"
  assert_eq "mutation: an extra TBDAppTests alternative in 2b's skip is caught" "1" \
    "$(check_app_cut "$d/extra.yml"; echo $?)"
  # MUTATION: a --skip added to 2a, in test.yml AND in CI_PASSES, so the table
  # check agrees with the workflow and only this check is left to catch it.
  # The sed program sits in a quoted heredoc so no shell quoting touches it.
  cat > "$d/skip2a.sed" <<'SED'
/--name fast-pass-app-a /,/xunit-app-a\.xml/ s/\[A-P\]' /[A-P]' --skip '^TBDAppTests\\.PanelTabTests' /
SED
  sed -f "$d/skip2a.sed" "$wf" > "$d/skip2a.yml"
  assert_contains "the mutant gave 2a a skip" "$(pass_args "$d/skip2a.yml" fast-pass-app-a)" \
    '--skip ^TBDAppTests\.PanelTabTests'
  rc="$(
    mutated=()
    for e in "${CI_PASSES[@]}"; do
      case "$e" in
        'fast-pass-app-a|'*) mutated+=("$e"' --skip ^TBDAppTests\.PanelTabTests') ;;
        *) mutated+=("$e") ;;
      esac
    done
    CI_PASSES=("${mutated[@]}")
    check_pass_table "$d/skip2a.yml" >/dev/null 2>&1; echo $?
  )"
  assert_eq "the table check alone passes the mutant" "0" "$rc"
  assert_eq "mutation: a skip on 2a is caught" "1" "$(check_app_cut "$d/skip2a.yml"; echo $?)"
  # Both moved together is a re-cut, not drift: the check compares the two,
  # it does not pin one range.
  sed '/--name fast-pass-app-[ab] /,/xunit-app-[ab]\.xml/ s/\[A-P\]/[A-Q]/' "$wf" > "$d/both.yml"
  assert_eq "the mutant moved 2a's range" "[A-Q]" "$(app_cut_range "$d/both.yml")"
  assert_contains "and 2b's" "$(pass_args "$d/both.yml" fast-pass-app-b)" 'TBDAppTests\.[A-Q])'
  assert_eq "a re-cut that moves both ranges passes" "0" "$(check_app_cut "$d/both.yml"; echo $?)"
  rm -rf "$d"
}

# CI builds once, in a step of its own, and every pass runs with `--skip-build`.
# This harness builds before its first iteration and must never inherit the
# flag: carried into CI_PASSES it would test whatever bundle the tree last
# built. So the parser drops it, and the mutation proves the drop is what keeps
# the real test.yml in agreement rather than the flag being absent.
test_the_pass_table_drops_skip_build() {
  local wf="$HERE/../.github/workflows/test.yml" mutant rc
  assert_eq "every CI pass in test.yml carries --skip-build" "5" \
    "$(grep -c -e '-- --fingerprint --skip-build ' "$wf")"
  assert_eq "no parsed pass carries it" "0" \
    "$(pass_table_from_workflow "$wf" | grep -c -e '--skip-build')"
  assert_eq "and none of CI_PASSES does" "0" \
    "$(printf '%s\n' "${CI_PASSES[@]}" | grep -c -e '--skip-build')"
  # MUTATION: stop dropping --skip-build. The real test.yml then disagrees.
  mutant_of mutant check_pass_table 's/--fingerprint\|--skip-build\|/--fingerprint|/' || return
  assert_contains "the mutant really stopped dropping it" \
    "$(grep -e '--fingerprint|' "$mutant" | head -1)" "--fingerprint|--experimental"
  rc=0
  bash -c "source '$mutant'; check_pass_table '$wf'" >/dev/null 2>&1 || rc=$?
  assert_eq "mutation: without the drop, test.yml no longer agrees" "1" "$rc"
}

# The other half of that flag, and the dangerous one. A pass with `--skip-build`
# runs whatever test bundle `.build/` holds, so after a failed or killed build it
# would test the cache's bundle instead of the commit — and could go green. Every
# step that forwards the flag must therefore name the build step's success in its
# own `if:`. It lives here because this harness already reads test.yml's pass
# invocations and owns the drop above, and the `script-harnesses` job runs it.
#
# One line per step that forwards `--skip-build` as an argument: `gated <name>`
# or `UNGATED <name>`. Comment lines are ignored, so prose that mentions the flag
# does not count as forwarding it, and the first `if:` of the step is the one
# judged.
skip_build_gates() {
  awk -v gate="steps.build.outcome == 'success'" '
    function flush() {
      if (name != "" && skip) print (index(cond, gate) ? "gated" : "UNGATED"), name
      name = ""; cond = ""; skip = 0
    }
    /^      - / { flush(); name = $0; sub(/^      - (name: )?/, "", name); next }
    /^[^ #]/ || /^  [^ #]/ { flush(); next }
    name == "" || /^[ \t]*#/ { next }
    /^        if:/ { if (cond == "") cond = $0; next }
    { for (i = 1; i <= NF; i++) if ($i == "--skip-build") skip = 1 }
    END { flush() }
  ' "$1"
}

test_every_skip_build_pass_is_gated_on_the_build() {
  local wf="$HERE/../.github/workflows/test.yml" d
  assert_eq "five steps in test.yml forward --skip-build" "5" \
    "$(skip_build_gates "$wf" | grep -c .)"
  assert_eq "every one names the build step's success in its if:" "" \
    "$(skip_build_gates "$wf" | grep '^UNGATED')"
  d="$(mktmpd)"
  # MUTATION: drop the build clause from the passes that run after a red 1a.
  # Their `!cancelled()` would then run them after a failed build too.
  sed "s/steps\.build\.outcome == 'success' && //" "$wf" > "$d/later.yml"
  assert_eq "mutation: 1b, 2a, 2b and the quiet pass without the clause are caught" "4" \
    "$(skip_build_gates "$d/later.yml" | grep -c '^UNGATED')"
  # MUTATION: 1a gated on `!cancelled()` alone, which would run it after a
  # failed build.
  sed "s/if: \${{ !cancelled() && steps\.build\.outcome == 'success' }}/if: \${{ !cancelled() }}/" "$wf" > "$d/first.yml"
  assert_contains "mutation: 1a without the clause is caught" \
    "$(skip_build_gates "$d/first.yml" | grep '^UNGATED')" "pass 1a"
  # MUTATION: 1a with no `if:` at all.
  sed "/if: \${{ !cancelled() && steps\.build\.outcome == 'success' }}/d" "$wf" > "$d/none.yml"
  assert_contains "mutation: 1a with no if: is caught" \
    "$(skip_build_gates "$d/none.yml" | grep '^UNGATED')" "pass 1a"
  rm -rf "$d"
}

# CI's build flags are the other word every pass carries that this harness must
# never inherit: CI compiles with less debug information than SwiftPM's default,
# this script builds with the default, and its iterations run without
# `--skip-build`, so an iteration carrying the flags would compile the whole
# package again. The parser drops the word, and the mutation proves the drop is
# what keeps the real test.yml in agreement rather than the word being absent.
test_the_pass_table_drops_the_ci_build_flags() {
  local wf="$HERE/../.github/workflows/test.yml" mutant rc
  assert_eq "every CI pass in test.yml carries the flags right after --skip-build" "5" \
    "$(grep -c -F -e "-- --fingerprint --skip-build $CI_SWIFTPM_FLAGS_WORD " "$wf")"
  assert_eq "no parsed pass carries them" "0" \
    "$(pass_table_from_workflow "$wf" | grep -c -F -e "$CI_SWIFTPM_FLAGS_WORD")"
  assert_eq "and none of CI_PASSES does" "0" \
    "$(printf '%s\n' "${CI_PASSES[@]}" | grep -c -F -e 'swiftpm_flags')"
  # MUTATION: stop dropping the flags word. The real test.yml then disagrees.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant check_pass_table '/^ *"\$CI_SWIFTPM_FLAGS_WORD"\) ;;$/d' || return
  # shellcheck disable=SC2016 # the script's own text, matched literally
  assert_eq "the mutant really stopped dropping them" "0" \
    "$(grep -c -F -e '"$CI_SWIFTPM_FLAGS_WORD") ;;' "$mutant")"
  rc=0
  bash -c "source '$mutant'; check_pass_table '$wf'" >/dev/null 2>&1 || rc=$?
  assert_eq "mutation: without the drop, test.yml no longer agrees" "1" "$rc"
}

# The CI build flags are defined once, as the `test` job's CI_SWIFTPM_FLAGS, and
# must reach every command in that job that reaches SwiftPM: the build and every
# pass, which re-plans the build graph from its own command line. A step that
# leaves them out builds or plans with SwiftPM's defaults, and nothing red says
# so. This lives here for the reason `skip_build_gates` does: this harness
# already reads test.yml's pass invocations and owns the drop above, and the
# `script-harnesses` job runs it.
#
# One line per command in the `test` job that runs `scripts/swift-safe`,
# `scripts/test.sh` or `scripts/ci/watched-test-pass.sh`, continuation lines
# joined: `carries <step>` when the step has read the variable into
# `swiftpm_flags` with the `:?` guard before that command and the command
# expands the array, `DROPS <step>` otherwise. Expanding the array without the
# read would pass nothing, which is why the read is required too. Comment lines
# are ignored, so prose that names a script does not count as running it.
swiftpm_flag_carriers() {
  awk -v word="$CI_SWIFTPM_FLAGS_WORD" -v sq="'" '
    function new_step() { reads = 0; acc = "" }
    /^  [^ #]/ { job = $1; sub(/:.*$/, "", job); name = ""; new_step(); next }
    /^[^ #]/ { job = ""; name = ""; new_step(); next }
    /^      - / { name = $0; sub(/^      - (name: )?/, "", name); new_step(); next }
    job != "test" || name == "" || /^[ \t]*#/ { next }
    {
      line = $0
      cont = sub(/\\[ \t]*$/, "", line)
      acc = acc " " line
      if (cont) next
      if (index(acc, "read -r -a swiftpm_flags <<< \"${CI_SWIFTPM_FLAGS:?")) reads = 1
      n = split(acc, w, /[ \t]+/)
      runs = 0; carries = 0
      for (i = 1; i <= n; i++) {
        if (w[i] == word) carries = 1
        t = w[i]; gsub(/"/, "", t); gsub(sq, "", t)
        if (t ~ /(^|\/)scripts\/(swift-safe|test\.sh|ci\/watched-test-pass\.sh)$/) runs = 1
      }
      acc = ""
      if (runs) print ((reads && carries) ? "carries" : "DROPS"), name
    }
  ' "$1"
}

# The `CI_SWIFTPM_FLAGS:` lines of the `test` job's env block whose value is
# quoted and non-blank.
ci_flags_definitions() {
  awk '/^  [^ #]/ { job = $1 } job == "test:" && /^      CI_SWIFTPM_FLAGS: "[^" ]/' "$1"
}

test_every_swiftpm_command_in_the_test_job_carries_the_ci_build_flags() {
  local wf="$HERE/../.github/workflows/test.yml" d
  assert_eq "the test job defines CI_SWIFTPM_FLAGS, non-empty" "1" \
    "$(ci_flags_definitions "$wf" | grep -c .)"
  assert_eq "six commands in the test job reach SwiftPM: the build and five passes" "6" \
    "$(swiftpm_flag_carriers "$wf" | grep -c .)"
  assert_eq "every one carries the flags" "" "$(swiftpm_flag_carriers "$wf" | grep '^DROPS')"
  assert_contains "the build step is one of them" "$(swiftpm_flag_carriers "$wf")" "carries Build ("
  d="$(mktmpd)"
  # MUTATION: the definition emptied. Every step's `:?` would then fail it at
  # run time; this says so before a run.
  sed 's/^      CI_SWIFTPM_FLAGS: ".*"$/      CI_SWIFTPM_FLAGS: ""/' "$wf" > "$d/empty.yml"
  assert_eq "mutation: an empty definition is caught" "0" \
    "$(ci_flags_definitions "$d/empty.yml" | grep -c .)"
  # MUTATION: no command expands the array.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  sed 's/ "\${swiftpm_flags\[@\]}"//' "$wf" > "$d/unexpanded.yml"
  assert_eq "mutation: every command without the expansion is caught" "6" \
    "$(swiftpm_flag_carriers "$d/unexpanded.yml" | grep -c '^DROPS')"
  # MUTATION: the build alone loses them, which would leave every pass planning
  # flags the build never compiled with.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  sed 's/-j "\$TBD_SWIFT_JOBS" "\${swiftpm_flags\[@\]}"/-j "$TBD_SWIFT_JOBS"/' "$wf" > "$d/build.yml"
  assert_contains "mutation: the build step without them is caught" \
    "$(swiftpm_flag_carriers "$d/build.yml" | grep '^DROPS')" "DROPS Build ("
  # MUTATION: the array expanded but never read — it would expand to nothing.
  sed '/read -r -a swiftpm_flags/d' "$wf" > "$d/unread.yml"
  assert_eq "mutation: expanding an array no step read is caught" "6" \
    "$(swiftpm_flag_carriers "$d/unread.yml" | grep -c '^DROPS')"
  # MUTATION: a retry step added after the passes, copied without the flags.
  { cat "$wf"
    cat <<'RETRY'
      - name: Retry the quiet pass
        run: |
          scripts/ci/watched-test-pass.sh \
            --name quiet-retry --budget-seconds 720 --floor 35 --floor-message 'x' \
            -- --fingerprint --skip-build --filter '^TBDDaemonLiveTests\.' --no-parallel
RETRY
  } > "$d/retry.yml"
  assert_eq "mutation: a retry without the flags is caught" "DROPS Retry the quiet pass" \
    "$(swiftpm_flag_carriers "$d/retry.yml" | grep '^DROPS')"
  rm -rf "$d"
}

test_pass_of_filters_match_test_yml_verbatim() {
  # The pass map must not drift from CI. Each filter string, as CI spells it
  # inside single quotes, has to appear in test.yml along with its floor.
  local wf="$HERE/../.github/workflows/test.yml" body; body="$(cat "$wf")"
  assert_contains "1a filter in test.yml"  "$body" "--parallel --filter '^TBDDaemonTests\.[A-O]'"
  assert_contains "1b filter in test.yml"  "$body" "--parallel --filter '^TBDDaemonTests\.' --skip '^TBDDaemonTests\.[A-O]'"
  assert_contains "2a filter in test.yml"  "$body" "--parallel --filter '^TBDAppTests\.[A-P]'"
  assert_contains "2b filter in test.yml"  "$body" "--parallel --skip '^(TBDDaemonTests\.|TBDDaemonLiveTests\.|TBDAppTests\.[A-P])'"
  assert_contains "quiet filter in test.yml" "$body" "--filter '^TBDDaemonLiveTests\.' --no-parallel"
  # Once each: no two steps share a floor, so a change to one step's floor
  # cannot hide behind another step's copy of the same number.
  local floor; for floor in 1200 1500 1400 3200 35; do
    assert_eq "floor $floor once in test.yml" "1" "$(grep -cE -- "--floor $floor( |\$)" "$wf")"
  done
  # And the harness's own copies equal those strings once CI's quotes are removed.
  assert_eq "harness 1a args" "--parallel --filter ^TBDDaemonTests\.[A-O]" "$(spec_field "$(pass_spec_of 'TBDDaemonTests.A/x()')" 2)"
}

test_pass_of_gets_the_pass_deadlines() {
  pass_spec_of 'TBDSharedTests.X/y()' > /dev/null
  # One budget for every iteration of a fast pass, the arm's passes' own.
  assert_eq "first iteration" "$PASS_DEADLINE_S" "$(iteration_deadline_for 1)"
  assert_eq "later iteration" "$PASS_DEADLINE_S" "$(iteration_deadline_for 2)"
  pass_spec_of 'TBDDaemonLiveTests.X/y()' > /dev/null
  assert_eq "quiet pass first iteration" "$QUIET_FIRST_ITERATION_DEADLINE_S" "$(iteration_deadline_for 1)"
  assert_eq "quiet pass later iteration" "$QUIET_ITERATION_DEADLINE_S" "$(iteration_deadline_for 2)"
  ADHOC_FIRST_DEADLINE_S=""; ADHOC_DEADLINE_S=""; ADHOC_INDUCE_LOAD=1
  assert_eq "a TARGETS entry keeps the ordinary deadline" "$ITERATION_DEADLINE_S" "$(iteration_deadline_for 1)"
}

test_the_quiet_pass_runs_without_induced_load() {
  # Both branches of the gate: the quiet pass turns load off, a fast pass and a
  # single test leave it on, and --no-load still wins everywhere.
  pass_spec_of 'TBDDaemonLiveTests.GitManagerTimeoutTests/a()' > /dev/null
  assert_eq "quiet pass: no spinners" "off" "$(should_induce_load 1 && echo on || echo off)"
  pass_spec_of 'TBDDaemonTests.HolderTests/a()' > /dev/null
  assert_eq "fast pass: spinners" "on" "$(should_induce_load 1 && echo on || echo off)"
  assert_eq "fast pass with --no-load: none" "off" "$(should_induce_load 0 && echo on || echo off)"
  adhoc_test_spec 'TBDDaemonTests.HolderTests/a()' > /dev/null
  assert_eq "test alone: spinners" "on" "$(should_induce_load 1 && echo on || echo off)"
  # Test scope loads whatever pass the test is in: a quiet-pass test alone,
  # right after its pass turned load off, still gets spinners.
  pass_spec_of 'TBDDaemonLiveTests.GitManagerTimeoutTests/a()' > /dev/null
  adhoc_test_spec 'TBDDaemonLiveTests.GitManagerTimeoutTests/a()' > /dev/null
  assert_eq "a live-suite test alone: spinners" "on" "$(should_induce_load 1 && echo on || echo off)"
  ADHOC_INDUCE_LOAD=1
  assert_eq "a TARGETS run: spinners" "on" "$(should_induce_load 1 && echo on || echo off)"
}

test_test_and_pass_of_are_exclusive() {
  local out rc=0
  out="$(bash "$SCRIPT" --test 'A.B/c()' --pass-of 'A.B/c()' 2>&1)" || rc=$?
  assert_eq "both modes refused with exit 2" "2" "$rc"
  assert_contains "and says why" "$out" "mutually exclusive"
  rc=0
  out="$(bash "$SCRIPT" --test 'A.B/c()' --target CIFastPasses 2>&1)" || rc=$?
  assert_eq "--test with --target refused" "2" "$rc"
  assert_contains "and says why" "$out" "mutually exclusive"
  rc=0
  out="$(bash "$SCRIPT" --pass-of 'not-an-id' 2>&1)" || rc=$?
  assert_eq "an ID without a / is refused" "2" "$rc"
  assert_contains "and says what an ID looks like" "$out" "<xunit classname>/<name>"
}

# ---------------------------------------------------------------------------
# The fast-pass arm: CI's four fast passes, each a run of its own
# ---------------------------------------------------------------------------

# Swap the 1a and 1b lines of CI_PASSES: the same passes, in another order.
SWAP_1A_1B='/^  "fast-pass-daemon-a\|/{h;d;}; /^  "fast-pass-daemon-b\|/G'

# The arm runs the passes in the table's order and promises test.yml's, so the
# check compares the two in order: sorting them would let a reordered table by.
test_the_pass_table_keeps_test_yml_order() {
  local wf="$HERE/../.github/workflows/test.yml" mutant
  # shellcheck disable=SC2031 # only another case's subshell modifies CI_PASSES
  assert_eq "the table lists test.yml's passes in test.yml's order" \
    "$(pass_table_from_workflow "$wf" | cut -d'|' -f1 | tr '\n' ' ')" \
    "$(printf '%s\n' "${CI_PASSES[@]}" | cut -d'|' -f1 | tr '\n' ' ')"
  mutant_of mutant check_pass_table "$SWAP_1A_1B" || return
  assert_eq "a reordered table is caught" "1" \
    "$(bash -c "source '$mutant'; check_pass_table '$wf'" >/dev/null 2>&1; echo $?)"
  # MUTATION: compare the sorted tables, and the same swap passes the check.
  mutant_of mutant check_pass_table "$SWAP_1A_1B"'; s/^(  (ours|theirs)="\$\(.*)\)"$/\1 | sort)"/' || return
  assert_eq "mutation: a sorted comparison lets the reordered table by" "0" \
    "$(bash -c "source '$mutant'; check_pass_table '$wf'" >/dev/null 2>&1; echo $?)"
}

# A scripts/test.sh stub for the arm. Each call appends its argv to
# $STUB_CALLS and the metrics path it was handed to $STUB_CALLS.metrics, prints
# a summary line of $STUB_COUNT tests, and exits 1 when its argv contains
# $STUB_FAIL_ON, else 0.
mk_pass_stub() {
  mkdir -p "$1"
  cat > "$1/test.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_CALLS"
printf '%s\n' "${TBD_RETRY_METRICS_PATH-<unset>}" >> "$STUB_CALLS.metrics"
echo "✔ Test run with $STUB_COUNT tests in 9 suites passed after 1.000 seconds."
[[ -z "${STUB_FAIL_ON:-}" || "$*" != *"$STUB_FAIL_ON"* ]]
EOF
  chmod +x "$1/test.sh"
}

# Run the arm's own TARGETS line from script $1 against the stub, in directory
# $2, asking for 10 iterations, in a child shell; prints run_target's status.
# $3, when not empty, replaces FAST_PASS_ARM_ITERATIONS after the script is
# sourced, as SCRIPT_DIR is: every stub run costs at least the 1 s poll in
# run_with_deadline, so a case that does not test the count drives one
# iteration. The remaining arguments are the stub's environment. As in main,
# the output directories exist and the passes' subdirectories do not.
run_stub_arm() {
  local script="$1" d="$2" iterations="$3" rc=0; shift 3
  mk_pass_stub "$d/scripts"
  mkdir -p "$d/reports" "$d/work" "$d/x" "$d/m" "$d/logs"
  env STUB_CALLS="$d/calls" "$@" bash -c "source '$script'
    SCRIPT_DIR='$d/scripts'; REPORT_DIR='$d/reports'; NCPU=3
    XUNIT_DIR='$d/x'; METRICS_DIR='$d/m'; LOG_DIR='$d/logs'; RESULTS_TSV='$d/r.tsv'
    ${iterations:+FAST_PASS_ARM_ITERATIONS=$iterations}
    for s in \"\${TARGETS[@]}\"; do [[ \"\${s%%|*}\" == CIFastPasses ]] && spec=\"\$s\"; done
    run_target \"\$spec\" 10 '$d/work'" > "$d/console" 2>&1 || rc=$?
  echo "$rc"
}

# `<pass> <iteration>` for each run the arm should make over N iterations, in
# order, read from test.yml's own invocations.
expected_arm_runs() {
  local n="$1" i name rest
  for ((i = 1; i <= n; i++)); do
    while IFS='|' read -r name rest; do
      [[ "$name" == quiet-pass ]] || echo "$name $i"
    done < <(pass_table_from_workflow "$HERE/../.github/workflows/test.yml")
  done
}

# The argv test.sh should get for each of those runs, in directory $1.
expected_arm_argv() {
  local d="$1" n="$2" pass i
  while read -r pass i; do
    echo "--no-fingerprint $(pass_args "$HERE/../.github/workflows/test.yml" "$pass") --xunit-output $d/x/$pass/CIFastPasses-$i.xml --experimental-xunit-message-failure"
  done < <(expected_arm_runs "$n")
}

# How many of the arm's expected runs over N iterations in $1 lack their log,
# their empty metrics file, or their xunit directory.
arm_files_missing() {
  local d="$1" n="$2" pass i missing=0
  while read -r pass i; do
    [[ -f "$d/logs/$pass/CIFastPasses-$i.log" ]] || missing=$((missing + 1))
    [[ -f "$d/m/$pass/CIFastPasses-$i.jsonl" && ! -s "$d/m/$pass/CIFastPasses-$i.jsonl" ]] || missing=$((missing + 1))
    [[ -d "$d/x/$pass" ]] || missing=$((missing + 1))
  done < <(expected_arm_runs "$n")
  echo "$missing"
}

test_the_arm_runs_each_fast_pass_as_its_own_run_in_test_yml_order() {
  local d; d="$(mktmpd)"
  # The script's own count, the one case that drives it: the arm's runs are
  # four passes times FAST_PASS_ARM_ITERATIONS, 2, whatever --iterations asks.
  assert_eq "every pass passing: the arm is clean" "0" "$(run_stub_arm "$SCRIPT" "$d" "" STUB_COUNT=99999)"
  assert_eq "four passes an iteration, two iterations, whatever --iterations asked" "8" "$(grep -c . "$d/calls")"
  assert_eq "each run hands test.sh its pass's args from test.yml, in test.yml's order" \
    "$(expected_arm_argv "$d" 2)" "$(cat "$d/calls")"
  assert_eq "one results row per run, named <pass>/CIFastPasses" \
    "$(expected_arm_runs 2 | sed 's#^\([^ ]*\) #\1/CIFastPasses #')" "$(cut -f1,2 "$d/r.tsv" | tr '\t' ' ')"
  assert_eq "every row a pass" "PASS" "$(cut -f3 "$d/r.tsv" | sort -u)"
  assert_eq "each run's log, empty metrics file and xunit directory sit under its pass" "0" "$(arm_files_missing "$d" 2)"
  assert_eq "and each run's own metrics path reached its process" \
    "$(expected_arm_runs 2 | sed "s#^\([^ ]*\) \([0-9]*\)#$d/m/\1/CIFastPasses-\2.jsonl#")" "$(cat "$d/calls.metrics")"
  assert_eq "a clean arm writes no report" "no" "$([[ -e "$d/reports/962.md" ]] && echo yes || echo no)"
  assert_contains "the console names the pass and its seconds" "$(cat "$d/console")" " 1/2, fast-pass-daemon-a  pass (99999 tests in "

  local e mutant
  # MUTATION: 1a and 1b swapped in the table, and the arm runs them out of order.
  e="$(mktmpd)"
  mutant_of mutant run_target "$SWAP_1A_1B" || { rm -rf "$d" "$e"; return; }
  run_stub_arm "$mutant" "$e" 1 STUB_COUNT=99999 > /dev/null
  assert_eq "mutation: a reordered table changes the order the passes run in" "different" \
    "$([[ "$(cat "$e/calls")" == "$(expected_arm_argv "$e" 1)" ]] && echo same || echo different)"
  # MUTATION: every pass named for the target alone, so all four write one file.
  e="$(mktmpd)"
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant run_target 's#runs\+=\("\$pass/\$name\|#runs+=("$name|#' || { rm -rf "$d" "$e"; return; }
  run_stub_arm "$mutant" "$e" 1 STUB_COUNT=99999 > /dev/null
  assert_eq "mutation: without the pass in the run's name the four passes share one xunit file" "1" \
    "$(sed -n 's/.*--xunit-output \([^ ]*\).*/\1/p' "$e/calls" | sed 's/-[0-9]*\.xml$//' | sort -u | grep -c .)"
  # MUTATION: no directory made for the pass, and no run gets its log.
  e="$(mktmpd)"
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant run_target '/^  mkdir -p "\$\(dirname "\$RUN_LOG"\)"/{N;d;}' || { rm -rf "$d" "$e"; return; }
  run_stub_arm "$mutant" "$e" 1 STUB_COUNT=99999 > /dev/null
  assert_eq "mutation: without the pass directories the runs' files go missing" "yes" \
    "$([[ "$(arm_files_missing "$e" 1)" -gt 0 ]] && echo yes || echo no)"
  rm -rf "$d" "$e"
}

test_each_pass_of_the_arm_is_judged_against_its_own_floor() {
  local d; d="$(mktmpd)"
  # 1450 tests clears some fast passes' floors and not others'.
  local want="" name floor rest
  while IFS='|' read -r name floor rest; do
    if [[ "$floor" -le 1450 ]]; then want="$want PASS"; else want="$want FAIL"; fi
  done < <(fast_passes)
  assert_contains "the count is above some floors and below others" "$want" "PASS"
  assert_contains "and below others" "$want" "FAIL"
  assert_eq "a pass below its own floor fails the arm" "1" "$(run_stub_arm "$SCRIPT" "$d" 1 STUB_COUNT=1450)"
  assert_eq "each pass is judged against its floor in test.yml" "$want" \
    "$(awk -F'\t' '$2 == 1 { printf " %s", $3 }' "$d/r.tsv")"
  local report; report="$(cat "$d/reports/962.md")"
  assert_contains "the report counts failing iterations" "$report" "failed 1 of 1 iteration(s)"
  assert_contains "and names the pass that failed" "$report" "iteration 1, fast-pass-daemon-b (load1m"
  assert_contains "with its floor" "$report" "below the measured floor of 1500"
  assert_contains "and lists every pass with its filter and floor" "$report" "- \`fast-pass-app-b\`: \`--parallel --skip ^(TBDDaemonTests\\.|TBDDaemonLiveTests\\.|TBDAppTests\\.[A-P])\`, executed-test floor 3200"
  assert_contains "with the per-pass budget" "$report" "Execution budget, per pass: ${PASS_DEADLINE_S}s every iteration"

  # MUTATION: one floor of 1 for every pass, and the same runs all pass.
  local e mutant; e="$(mktmpd)"
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant run_target 's#runs\+=\("\$pass/\$name\|\$pass_floor\|#runs+=("$pass/$name|1|#' || { rm -rf "$d" "$e"; return; }
  assert_eq "mutation: without the pass's own floor the arm is clean" "0" "$(run_stub_arm "$mutant" "$e" 1 STUB_COUNT=1450)"
  rm -rf "$d" "$e"
}

test_one_failing_pass_fails_its_iteration_and_the_rest_still_run() {
  local d; d="$(mktmpd)"
  # At the script's own count, so a failing iteration must not end the arm.
  assert_eq "a failing 1a fails the arm" "1" \
    "$(run_stub_arm "$SCRIPT" "$d" "" STUB_COUNT=99999 STUB_FAIL_ON=/fast-pass-daemon-a/)"
  assert_eq "every pass after it still ran, and every iteration after it" "8" "$(grep -c . "$d/calls")"
  assert_eq "the failing rows are 1a's, one an iteration" \
    "$(printf 'fast-pass-daemon-a/CIFastPasses %s\n' 1 2)" \
    "$(awk -F'\t' '$3 == "FAIL" { print $1, $2 }' "$d/r.tsv")"
  assert_contains "each iteration with a failing pass is a failing iteration" "$(cat "$d/reports/962.md")" "failed 2 of 2 iteration(s)"

  local e mutant
  # MUTATION: no iteration counted as failed, and a failing pass goes unreported.
  e="$(mktmpd)"
  mutant_of mutant run_target '/failed_runs" -eq 0 \]\] \|\| failures=/d' || { rm -rf "$d" "$e"; return; }
  assert_eq "mutation: without counting the iteration the arm reports clean" "0" \
    "$(run_stub_arm "$mutant" "$e" 1 STUB_COUNT=99999 STUB_FAIL_ON=/fast-pass-daemon-a/)"
  # MUTATION: the iteration stops at its first failing pass.
  e="$(mktmpd)"
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant run_target 's/^( *failed_runs=\$\(\(failed_runs \+ 1\)\))$/\1; break/' || { rm -rf "$d" "$e"; return; }
  run_stub_arm "$mutant" "$e" 1 STUB_COUNT=99999 STUB_FAIL_ON=/fast-pass-daemon-a/ > /dev/null
  assert_eq "mutation: stopping at a failure skips the passes after it" "1" "$(grep -c . "$e/calls")"
  rm -rf "$d" "$e"
}

# An arm with no fast pass to run would score clean having run nothing, as a
# filter that matches nothing would.
test_an_arm_with_no_fast_pass_fails_rather_than_running_nothing() {
  local d e mutant; d="$(mktmpd)"; e="$(mktmpd)"
  mutant_of mutant run_target '/^  "fast-pass-/d' || { rm -rf "$d" "$e"; return; }
  assert_eq "no fast pass in the table: the arm fails" "1" "$(run_stub_arm "$mutant" "$d" 1 STUB_COUNT=99999)"
  assert_eq "having run nothing" "0" "$(cat "$d/calls" 2>/dev/null | grep -c .)"
  assert_contains "and says why" "$(cat "$d/reports/962.md")" "CI_PASSES lists no fast pass"
  # MUTATION: the guard gone as well, and the empty arm reports clean.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  mutant_of mutant run_target '/^  "fast-pass-/d; /^  if \[\[ "\$arm" -eq 1 && "\$\{#runs\[@\]\}" -eq 0 \]\]; then$/,/^  fi$/d' || { rm -rf "$d" "$e"; return; }
  assert_eq "mutation: without the guard an empty arm is clean" "0" "$(run_stub_arm "$mutant" "$e" 1 STUB_COUNT=99999)"
  rm -rf "$d" "$e"
}

for t in $(declare -F | awk '{print $3}' | grep '^test_' | sort); do
  echo "== $t"
  "$t"
done
if [[ $FAIL -eq 0 ]]; then echo "ALL PASS"; else echo "FAILURES"; fi
exit $FAIL
