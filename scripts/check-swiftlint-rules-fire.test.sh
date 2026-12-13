#!/usr/bin/env bash
# Tests for scripts/check-swiftlint-rules-fire.sh, the SwiftLint canary.
# Run: bash scripts/check-swiftlint-rules-fire.test.sh [test_name...]
#
# ZERO BUILDS. Every case runs the canary, which lints a scratch tree of about
# fifteen files. The cases that mutate an input copy the repository's SwiftLint
# configs and fixture tree into a scratch directory, change the copy, and point
# the canary at it with `--repo-root`; nothing in the checkout is touched.
#
# WHICH SWIFTLINT. Whatever the canary is given: SWIFTLINT_IMAGE runs the
# pinned image through docker, as CI does, and SWIFTLINT_BIN a local binary.
# With neither set the harness sets SWIFTLINT_BIN to the swiftlint on PATH.
#
# It needs bash 3.2 or later, perl, python3 and that SwiftLint; it runs under
# macOS's /bin/bash and on Linux.
#
# Name cases as arguments to run only those; with none, every `test_*` runs.
# shellcheck disable=SC2329 # test_* are dispatched dynamically via `declare -F` below
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$HERE/.."
SCRIPT="$HERE/check-swiftlint-rules-fire.sh"
FIXTURES="scripts/swiftlint-rule-fixtures"

if [ -z "${SWIFTLINT_BIN:-}" ] && [ -z "${SWIFTLINT_IMAGE:-}" ]; then
  SWIFTLINT_BIN="$(command -v swiftlint)" || {
    echo "check-swiftlint-rules-fire.test.sh: set SWIFTLINT_IMAGE or SWIFTLINT_BIN, or put swiftlint on PATH" >&2
    exit 2
  }
  export SWIFTLINT_BIN
fi

FAIL=0
assert_rc()       { if [[ "$3" == "$2" ]]; then echo "ok   - $1"; else echo "FAIL - $1: expected exit $2, got $3"; printf '%s\n' "$4" | sed 's/^/       /'; FAIL=1; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; else echo "FAIL - $1: output lacks [$3]"; printf '%s\n' "$2" | sed 's/^/       /'; FAIL=1; fi; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/check-swiftlint-rules-fire-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# A copy of what the canary reads: the root config, the nested configs and the
# fixture tree. Echoes its root.
copy_inputs() {
  local d config rel
  d="$(mktemp -d "$WORK/repo.XXXXXX")"
  mkdir -p "$d/scripts"
  cp "$REPO/.swiftlint.yml" "$d/"
  for config in "$REPO"/Tests/*/.swiftlint.yml; do
    rel="${config#"$REPO"/}"
    mkdir -p "$d/$(dirname "$rel")"
    cp "$config" "$d/$rel"
  done
  cp -R "$REPO/$FIXTURES" "$d/scripts/"
  echo "$d"
}

# Run the canary with the given arguments. Sets RUN_OUT (stdout and stderr) and
# RUN_RC. Variables assigned on the call's line reach the canary, as with any
# command: `SWIFTLINT_BIN=/usr/bin/false run_canary`.
run_canary() {
  RUN_OUT="$(bash "$SCRIPT" "$@" 2>&1)"
  RUN_RC=$?
}

test_the_fixture_tree_passes() {
  run_canary
  assert_rc "the checkout's configs and fixtures pass" 0 "$RUN_RC" "$RUN_OUT"
  assert_contains "and say so" "$RUN_OUT" "SwiftLint canary passed"
  local d; d="$(copy_inputs)"
  run_canary --repo-root "$d"
  assert_rc "an unchanged copy passes, so every mutation below starts green" 0 "$RUN_RC" "$RUN_OUT"
}

test_a_removed_fixture_fails_naming_its_rule() {
  local d; d="$(copy_inputs)"
  rm "$d/$FIXTURES/Sources/TBDApp/Panes/Transcript/CanaryCard.swift.fixture"
  run_canary --repo-root "$d"
  assert_rc "the transcript card's fixture removed: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names its rule" "$RUN_OUT" "no_scrollview_in_transcript_cards fired on no fixture; named in .swiftlint.yml"
}

test_a_removed_nested_fixture_fails_naming_its_config() {
  local d; d="$(copy_inputs)"
  rm "$d/$FIXTURES/Tests/TBDCLITests/CanaryTests.swift.fixture"
  run_canary --repo-root "$d"
  assert_rc "a nested target's fixture removed: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names its config" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml governs no \`canary: fires\` line"
}

test_a_custom_rule_with_no_fixture_fails() {
  local d; d="$(copy_inputs)"
  perl -pi -e '$_ .= "  canary_unplanted:\n    regex: \x27canary_unplanted_token\x27\n" if /^custom_rules:/' "$d/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "a custom rule added to the root config: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names it" "$RUN_OUT" "canary_unplanted fired on no fixture; named in .swiftlint.yml"
}

test_a_nested_rule_with_no_fixture_fails() {
  local d; d="$(copy_inputs)"
  perl -pi -e '$_ .= "  - canary_unplanted_nested\n" if /^only_rules:/' "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "a rule added to a nested config's only_rules: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names it" "$RUN_OUT" "canary_unplanted_nested fired on no fixture; named in Tests/TBDCLITests/.swiftlint.yml"
}

test_a_planted_line_that_does_not_fire_is_named() {
  local d; d="$(copy_inputs)"
  # The rule still fires in every other fixture, so only the line check sees it.
  perl -pi -e 's/_ = TestClock\(\)/_ = EventDrivenTestClock()/' "$d/$FIXTURES/Tests/TBDCLITests/CanaryTests.swift.fixture"
  run_canary --repo-root "$d"
  assert_rc "a nested target's planted line no longer fires: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names the line" "$RUN_OUT" "$FIXTURES/Tests/TBDCLITests/CanaryTests.swift.fixture:9 plants no_polling_test_clock, which did not fire there"
}

test_a_negative_case_that_fires_is_named() {
  local d; d="$(copy_inputs)"
  # Without its nested config the folder falls under the root config, which runs force_cast.
  rm "$d/Tests/TBDDaemonTests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "TBDDaemonTests' nested config removed: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names the force cast" "$RUN_OUT" "$FIXTURES/Tests/TBDDaemonTests/CanaryTests.swift.fixture:15 is a negative case, and fired force_cast"

  d="$(copy_inputs)"
  perl -pi -e 's|^    // print\("named in a comment"\)|    print("named in code") //|' "$d/$FIXTURES/Sources/TBDApp/Canary.swift.fixture"
  run_canary --repo-root "$d"
  assert_rc "a near miss in a comment turned into code: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names it" "$RUN_OUT" "$FIXTURES/Sources/TBDApp/Canary.swift.fixture:17 is a negative case, and fired no_print_in_sources"
}

test_sourcekit_disabled_fails() {
  SWIFTLINT_DISABLE_SOURCEKIT=1 run_canary
  assert_rc "SwiftLint with SourceKit disabled: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and quotes the skip" "$RUN_OUT" "SwiftLint skipped rules: warning: Skipping enabled rule 'custom_rules'"
  assert_contains "and names a rule that did not fire" "$RUN_OUT" "no_print_in_sources fired on no fixture"
}

test_a_swiftlint_that_fails_to_run_fails() {
  SWIFTLINT_BIN=/usr/bin/false SWIFTLINT_IMAGE='' run_canary
  assert_rc "a SwiftLint that exits 1 with no report: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names its exit status" "$RUN_OUT" "SwiftLint exited 1;"
}

test_a_config_form_it_cannot_read_fails() {
  local d; d="$(copy_inputs)"
  printf '%s\n' 'only_rules: [no_polling_test_clock]' > "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "a flow-style only_rules: fails rather than reading no rules" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and says why" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml:1: only_rules is read as a block"
}

test_usage_and_environment_errors_exit_2() {
  SWIFTLINT_BIN='' SWIFTLINT_IMAGE='' run_canary
  assert_rc "neither SWIFTLINT_BIN nor SWIFTLINT_IMAGE" 2 "$RUN_RC" "$RUN_OUT"
  SWIFTLINT_BIN=swiftlint SWIFTLINT_IMAGE=example/swiftlint run_canary
  assert_rc "both set" 2 "$RUN_RC" "$RUN_OUT"
  SWIFTLINT_BIN="$WORK/no-such-swiftlint" SWIFTLINT_IMAGE='' run_canary
  assert_rc "a SWIFTLINT_BIN that does not exist" 2 "$RUN_RC" "$RUN_OUT"
  run_canary --no-such-flag
  assert_rc "an unknown argument" 2 "$RUN_RC" "$RUN_OUT"
  run_canary --repo-root "$WORK"
  assert_rc "a --repo-root with no .swiftlint.yml" 2 "$RUN_RC" "$RUN_OUT"
}

# ---------------------------------------------------------------------------
# Runner
# ---------------------------------------------------------------------------

if [ $# -gt 0 ]; then
  CASES="$*"
else
  CASES=$(declare -F | awk '{print $3}' | grep '^test_' | sort)
fi
for case_name in $CASES; do
  if ! declare -F "$case_name" >/dev/null; then
    echo "FAIL - no such case: $case_name"
    FAIL=1
    continue
  fi
  echo "--- $case_name"
  "$case_name"
done

if [ "$FAIL" -ne 0 ]; then
  echo "check-swiftlint-rules-fire.test.sh: FAILURES"
  exit 1
fi
echo "check-swiftlint-rules-fire.test.sh: all green"
