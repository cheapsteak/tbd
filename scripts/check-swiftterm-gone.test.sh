#!/usr/bin/env bash
# Tests for scripts/check-swiftterm-gone.sh — run: bash scripts/check-swiftterm-gone.test.sh [test_name...]
#
# ZERO BUILDS, AND IT NEVER READS THE REAL TREE. Every case makes a small git
# repository under one scratch directory, writes a few files into it, stages
# them (git grep searches tracked files only) and runs the check against it
# with `--repo-root`. `Lint on Linux` runs the check on the real tree.
#
# EVERY ALLOWLIST ENTRY HAS A NEAR MISS. Each entry is shown to pass, and then
# one or more lines or paths a character or a word away from it are shown to
# fail, so an entry that grew wider than its reason would redden here.
#
# It needs only bash 3.2 and up, git and awk. CI runs it on Linux in the
# `script-harnesses` job; it runs under macOS's /bin/bash and awk as well.
#
# Name cases as arguments to run only those; with none, every `test_*` runs.
# shellcheck disable=SC2329 # test_* are dispatched dynamically via `declare -F` below
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/check-swiftterm-gone.sh"

IDENTITY="Sources/TBDGhosttyCore/TerminalDeviceIdentity.swift"
MIGRATION="Sources/TBDDaemon/Database/Migrations/20261113231818_config_ghostty_daemon_emulator.sql"
SPEC="docs/specs/2026-11-13-swiftterm-retirement-design.md"
ATTRIBUTION="Adapted from SwiftTerm (MIT, Copyright (c) 2019-2026 Miguel de Icaza)"

FAIL=0
assert_rc()       { if [[ "$3" == "$2" ]]; then echo "ok   - $1"; else echo "FAIL - $1: expected exit $2, got $3"; echo "$4" | sed 's/^/       /'; FAIL=1; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; else echo "FAIL - $1: output lacks [$3]"; echo "$2" | sed 's/^/       /'; FAIL=1; fi; }
assert_lacks()    { if [[ "$2" != *"$3"* ]]; then echo "ok   - $1"; else echo "FAIL - $1: output contains [$3]"; echo "$2" | sed 's/^/       /'; FAIL=1; fi; }

# One scratch directory holds every fixture and goes on exit. Fixtures are
# made inside `$(...)`, a subshell, so a single parent directory needs no list.
WORK="$(mktemp -d "${TMPDIR:-/tmp}/check-swiftterm-gone-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# A fresh repository with one clean source file, a clean test and a clean
# Package.swift, all staged. Echoes its root.
mkrepo() {
  local d; d="$(mktemp -d "$WORK/repo.XXXXXX")"
  git -C "$d" init -q
  mkdir -p "$d/Sources/App" "$d/Tests/AppTests"
  printf '%s\n' 'let cells = 80' > "$d/Sources/App/Grid.swift"
  printf '%s\n' 'func testGrid() {}' > "$d/Tests/AppTests/GridTests.swift"
  printf '%s\n' '// swift-tools-version: 6.0' > "$d/Package.swift"
  git -C "$d" add -A
  echo "$d"
}

# Write a file into a fixture and stage it. `put <root> <path> <line>...`
put() {
  local d="$1" path="$2"; shift 2
  mkdir -p "$(dirname "$d/$path")"
  printf '%s\n' "$@" > "$d/$path"
  git -C "$d" add -A
}

# Run the check against a fixture. Sets RUN_OUT (stdout and stderr) and RUN_RC.
run_check() {
  RUN_OUT="$(bash "$SCRIPT" --repo-root "$1" 2>&1)"
  RUN_RC=$?
}

# `passes <label> <path> <line>`: a fresh repo with <line> in <path> passes.
passes() {
  local d; d="$(mkrepo)"
  put "$d" "$2" "$3"
  run_check "$d"
  assert_rc "$1: passes" 0 "$RUN_RC" "$RUN_OUT"
}

# `fails <label> <path> <line>`: a fresh repo with <line> in <path> fails and
# lists the hit as `path:1:line`.
fails() {
  local d; d="$(mkrepo)"
  put "$d" "$2" "$3"
  run_check "$d"
  assert_rc "$1: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "$1: and is listed" "$RUN_OUT" "  $2:1:$3"
}

# ---------------------------------------------------------------------------
# The plain verdicts
# ---------------------------------------------------------------------------

test_a_clean_tree_passes() {
  local d; d="$(mkrepo)"
  run_check "$d"
  assert_rc "a tree that never names SwiftTerm passes" 0 "$RUN_RC" "$RUN_OUT"
  assert_contains "and says so" "$RUN_OUT" "nothing under Sources, Tests or Package.swift names SwiftTerm"
}

test_a_hit_in_each_searched_place_fails() {
  fails "a comment in Sources" Sources/App/Grid.swift '// Cells are as wide as SwiftTerm makes them.'
  fails "an identifier in Tests" Tests/AppTests/GridTests.swift 'func swiftTermCell() {}'
  fails "a dependency in Package.swift" Package.swift '.product(name: "SwiftTerm", package: "SwiftTerm"),'
}

test_the_match_ignores_case() {
  fails "all lower case" Sources/App/Grid.swift 'let swiftterm = 1'
  fails "all upper case" Sources/App/Grid.swift '// SWIFTTERM'
}

test_hits_outside_the_searched_places_pass() {
  passes "a doc" docs/notes.md 'SwiftTerm drew the old terminal.'
  passes "a script" scripts/diag/probe.py '# SwiftTerm engine mode'
  passes "the README" README.md 'SwiftTerm'
  passes "a folder whose name starts like Sources" SourcesOld/App.swift '// SwiftTerm'
}

test_an_untracked_file_is_not_searched() {
  local d; d="$(mkrepo)"
  printf '%s\n' '// SwiftTerm' > "$d/Sources/App/Scratch.swift"
  run_check "$d"
  assert_rc "an untracked file is not searched, as git grep does not" 0 "$RUN_RC" "$RUN_OUT"
}

test_every_remaining_hit_is_listed_with_a_count_and_a_fix() {
  local d; d="$(mkrepo)"
  put "$d" Sources/App/Grid.swift '// One SwiftTerm.' 'let cells = 80' '// Two SwiftTerm.'
  put "$d" "$IDENTITY" 'let xtversion = "SwiftTerm+b4db5b0ecd62:"'
  run_check "$d"
  assert_rc "two hits fail" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "the count leaves the allowlisted hit out" "$RUN_OUT" "2 line(s) under Sources, Tests or Package.swift name SwiftTerm"
  assert_contains "the first is listed" "$RUN_OUT" "  Sources/App/Grid.swift:1:// One SwiftTerm."
  assert_contains "the second is listed" "$RUN_OUT" "  Sources/App/Grid.swift:3:// Two SwiftTerm."
  assert_lacks "the allowlisted one is not" "$RUN_OUT" "$IDENTITY"
  assert_contains "the message says how to fix a hit" "$RUN_OUT" "state what TBD does"
  assert_contains "the message gives the attribution form" "$RUN_OUT" "// $ATTRIBUTION"
  assert_contains "the message says how to allowlist one" "$RUN_OUT" "goes on the allowlist in"
}

test_only_allowlisted_hits_pass_and_say_so() {
  local d; d="$(mkrepo)"
  put "$d" "$IDENTITY" '/// The bytes SwiftTerm answered with.'
  run_check "$d"
  assert_rc "a tree with only allowlisted hits passes" 0 "$RUN_RC" "$RUN_OUT"
  assert_contains "and says so" "$RUN_OUT" "only allowlisted lines"
}

test_a_binary_file_that_matches_fails() {
  local d; d="$(mkrepo)"
  mkdir -p "$d/Tests/Fixtures"
  printf 'a\000b SwiftTerm c\n' > "$d/Tests/Fixtures/recording.vt"
  git -C "$d" add -A
  run_check "$d"
  assert_rc "a binary file that names SwiftTerm fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and is listed" "$RUN_OUT" "Tests/Fixtures/recording.vt"
}

test_it_fails_closed_outside_a_repository() {
  local d; d="$(mktemp -d "$WORK/not-a-repo.XXXXXX")"
  # GIT_CEILING_DIRECTORIES keeps git from finding a repository above the
  # scratch directory, such as the one this harness lives in.
  RUN_OUT="$(GIT_CEILING_DIRECTORIES="$WORK" bash "$SCRIPT" --repo-root "$d" 2>&1)"
  RUN_RC=$?
  assert_rc "a directory git grep cannot search is an error, not a pass" 2 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names git grep" "$RUN_OUT" "git grep failed"
}

test_a_bad_argument_is_an_error() {
  RUN_OUT="$(bash "$SCRIPT" --frobnicate 2>&1)"; RUN_RC=$?
  assert_rc "an unknown argument exits 2" 2 "$RUN_RC" "$RUN_OUT"
  RUN_OUT="$(bash "$SCRIPT" --repo-root 2>&1)"; RUN_RC=$?
  assert_rc "--repo-root with no directory exits 2" 2 "$RUN_RC" "$RUN_OUT"
}

# ---------------------------------------------------------------------------
# The allowlist, each entry with its near misses
# ---------------------------------------------------------------------------

test_the_device_identity_file_is_allowlisted_whole() {
  passes "a comment in the identity file" "$IDENTITY" '/// The DCS string SwiftTerm writes.'
  passes "the frozen reply in the identity file" "$IDENTITY" 'static let xtversion = "SwiftTerm+b4db5b0ecd62:"'
  fails "the same line in a file beside it" Sources/TBDGhosttyCore/TerminalDeviceIdentityPin.swift '// SwiftTerm'
  fails "the same name in another target" Sources/TBDGhosttyTerminal/TerminalDeviceIdentity.swift '// SwiftTerm'
  fails "the same name under Tests" Tests/TBDGhosttyCore/TerminalDeviceIdentity.swift '// SwiftTerm'
  fails "the same name in a subfolder" Sources/TBDGhosttyCore/Identity/TerminalDeviceIdentity.swift '// SwiftTerm'
  fails "a path that differs only at the dot" Sources/TBDGhosttyCore/TerminalDeviceIdentity_swift '// SwiftTerm'
}

test_the_frozen_migration_is_allowlisted_whole() {
  passes "the frozen migration" "$MIGRATION" '-- headless SwiftTerm'
  fails "another migration" Sources/TBDDaemon/Database/Migrations/20261113231819_config_ghostty_daemon_emulator.sql '-- headless SwiftTerm'
  fails "the same name in another folder" Sources/TBDDaemon/Database/20261113231818_config_ghostty_daemon_emulator.sql '-- headless SwiftTerm'
}

test_the_attribution_line_is_allowlisted_in_its_fixed_form() {
  passes "the bare attribution" Sources/App/Grid.swift "// $ATTRIBUTION"
  passes "the attribution as a doc comment" Sources/App/Grid.swift "/// $ATTRIBUTION"
  passes "the attribution indented" Sources/App/Grid.swift "        // $ATTRIBUTION"
  passes "with the revision and source file" Sources/App/Grid.swift "// $ATTRIBUTION b4db5b0, AppleTerminalView.swift computeFontDimensions"
  passes "in a test" Tests/AppTests/GridTests.swift "/// $ATTRIBUTION b4db5b0, CellGeometry.swift"
}

test_near_misses_of_the_attribution_fail() {
  fails "another year range" Sources/App/Grid.swift '// Adapted from SwiftTerm (MIT, Copyright (c) 2019-2025 Miguel de Icaza)'
  fails "another case" Sources/App/Grid.swift '// adapted from SwiftTerm (MIT, Copyright (c) 2019-2026 Miguel de Icaza)'
  fails "no comment marker" Sources/App/Grid.swift "let credit = \"$ATTRIBUTION\""
  fails "text before it" Sources/App/Grid.swift "// Code $ATTRIBUTION"
  fails "code before it" Sources/App/Grid.swift "let a = 1 // $ATTRIBUTION"
  fails "a block comment" Sources/App/Grid.swift "/* $ATTRIBUTION */"
  fails "four slashes" Sources/App/Grid.swift "//// $ATTRIBUTION"
  fails "no space after the marker" Sources/App/Grid.swift "//$ATTRIBUTION"
  fails "a trailing full stop" Sources/App/Grid.swift "// $ATTRIBUTION."
  fails "another revision" Sources/App/Grid.swift "// $ATTRIBUTION 9c2518e, Terminal.swift"
  fails "the revision with nothing after it" Sources/App/Grid.swift "// $ATTRIBUTION b4db5b0, "
  fails "a source path that names SwiftTerm" Sources/App/Grid.swift "// $ATTRIBUTION b4db5b0, Sources/SwiftTerm/Apple/AppleTerminalView.swift"
  fails "prose after it that names SwiftTerm" Sources/App/Grid.swift "// $ATTRIBUTION b4db5b0, Terminal.swift, as SwiftTerm draws it"
  fails "the attribution twice" Sources/App/Grid.swift "// $ATTRIBUTION b4db5b0, $ATTRIBUTION"
}

test_a_spec_citation_is_allowlisted() {
  passes "a citation alone" Sources/App/Grid.swift "/// Design: \`$SPEC\`, stream C."
  passes "a citation in a test" Tests/AppTests/GridTests.swift "// $SPEC"
  passes "a citation twice on a line" Sources/App/Grid.swift "// $SPEC and $SPEC"
}

test_near_misses_of_the_spec_citation_fail() {
  fails "a citation with SwiftTerm elsewhere on the line" Sources/App/Grid.swift "/// \`$SPEC\` (\"D – SwiftTerm goes\")"
  fails "another spec's date" Sources/App/Grid.swift '// docs/specs/2026-11-14-swiftterm-retirement-design.md'
  fails "the file name without its folder" Sources/App/Grid.swift '// 2026-11-13-swiftterm-retirement-design.md'
  fails "the path in another case" Sources/App/Grid.swift '// docs/specs/2026-11-13-SwiftTerm-retirement-design.md'
  fails "another file in the spec's name" Sources/App/Grid.swift '// docs/specs/2026-11-13-swiftterm-retirement-design.md.bak/SwiftTerm'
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
  echo "check-swiftterm-gone.test.sh: FAILURES"
  exit 1
fi
echo "check-swiftterm-gone.test.sh: all green"
