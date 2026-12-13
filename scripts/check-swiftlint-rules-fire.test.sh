#!/usr/bin/env bash
# Tests for scripts/check-swiftlint-rules-fire.sh, the SwiftLint canary.
# Run: bash scripts/check-swiftlint-rules-fire.test.sh [test_name...]
#
# ZERO BUILDS. Every case runs the canary, which lints a scratch tree of about
# fifteen files. The cases that mutate an input copy the repository's SwiftLint
# configs and fixture tree into a scratch directory, change the copy, and point
# the canary at it with `--repo-root`; nothing in the checkout is touched. A
# copy is searched for configs, except the one case that makes it a git
# repository so the canary lists its tracked configs, as it does in a checkout.
#
# WHICH SWIFTLINT. Whatever the canary is given: SWIFTLINT_IMAGE runs the
# pinned image through docker, as CI does, and SWIFTLINT_BIN a local binary.
# With neither set the harness sets SWIFTLINT_BIN to the swiftlint on PATH.
#
# WHICH BASH. The canary runs under the bash running this harness, so
# `/bin/bash scripts/check-swiftlint-rules-fire.test.sh` tests it under
# macOS's bash 3.2.
#
# It needs bash 3.2 or later, git, perl, python3 and that SwiftLint; it runs
# under macOS's /bin/bash and on Linux.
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

# The checkout's SwiftLint configs, one relative path per line.
CONFIGS="$(git -C "$REPO" ls-files -- ':(glob)**/.swiftlint.yml')" || {
  echo "check-swiftlint-rules-fire.test.sh: cannot list the SwiftLint configs in $REPO" >&2
  exit 2
}
CONFIG_COUNT="$(printf '%s\n' "$CONFIGS" | grep -c .)"

FAIL=0
assert_rc()       { if [[ "$3" == "$2" ]]; then echo "ok   - $1"; else echo "FAIL - $1: expected exit $2, got $3"; printf '%s\n' "$4" | sed 's/^/       /'; FAIL=1; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; else echo "FAIL - $1: output lacks [$3]"; printf '%s\n' "$2" | sed 's/^/       /'; FAIL=1; fi; }
assert_lacks()    { if [[ "$2" != *"$3"* ]]; then echo "ok   - $1"; else echo "FAIL - $1: output has [$3]"; printf '%s\n' "$2" | sed 's/^/       /'; FAIL=1; fi; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/check-swiftlint-rules-fire-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# A copy of what the canary reads: every config and the fixture tree. Echoes
# its root.
copy_inputs() {
  local d rel
  d="$(mktemp -d "$WORK/repo.XXXXXX")"
  mkdir -p "$d/scripts"
  while IFS= read -r rel; do
    mkdir -p "$d/$(dirname "$rel")"
    cp "$REPO/$rel" "$d/$rel"
  done <<< "$CONFIGS"
  cp -R "$REPO/$FIXTURES" "$d/scripts/"
  echo "$d"
}

# `put <file> <line>...`: write the lines to the file, making its folder.
put() {
  local file="$1"; shift
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "$@" > "$file"
}

# Run the canary under this harness's bash with the given arguments. Sets
# RUN_OUT (stdout and stderr) and RUN_RC. Variables assigned on the call's line
# reach the canary, as with any command: `SWIFTLINT_BIN=/usr/bin/false run_canary`.
run_canary() {
  RUN_OUT="$("$BASH" "$SCRIPT" "$@" 2>&1)"
  RUN_RC=$?
}

# `cast_fired <folder>`: what the canary says when the `as!` cast in the
# folder's fixture fires, the negative case every nested fixture holds.
cast_fired() {
  local fixture="$FIXTURES/$1/CanaryTests.swift.fixture"
  echo "$fixture:$(awk '/as! Int/ { print NR; exit }' "$REPO/$fixture") is a negative case, and fired force_cast"
}

test_the_fixture_tree_passes() {
  run_canary
  assert_rc "the checkout's configs and fixtures pass" 0 "$RUN_RC" "$RUN_OUT"
  assert_contains "and say so" "$RUN_OUT" "SwiftLint canary passed"
  assert_contains "with the checkout's tracked configs" "$RUN_OUT" "SwiftLint configs: $CONFIG_COUNT, tracked in the checkout"
  local d; d="$(copy_inputs)"
  run_canary --repo-root "$d"
  assert_rc "an unchanged copy passes, so every mutation below starts green" 0 "$RUN_RC" "$RUN_OUT"
  assert_contains "with the copy's configs found by a search" "$RUN_OUT" "SwiftLint configs: $CONFIG_COUNT, found by searching $d"
  put "$d/.build/checkouts/Dependency/.swiftlint.yml" 'only_rules:' '  - force_cast'
  put "$d/.claude/worktrees/other/.swiftlint.yml" 'only_rules:' '  - force_cast'
  run_canary --repo-root "$d"
  assert_rc "a copy with configs under .build and .claude still passes: the search skips both" 0 "$RUN_RC" "$RUN_OUT"
}

test_a_removed_fixture_fails_naming_its_rule() {
  local d; d="$(copy_inputs)"
  rm "$d/$FIXTURES/Sources/TBDApp/Panes/Transcript/CanaryCard.swift.fixture"
  run_canary --repo-root "$d"
  assert_rc "the transcript card's fixture removed: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names its rule" "$RUN_OUT" "no_scrollview_in_transcript_cards fired on no fixture that .swiftlint.yml governs"
}

test_a_removed_nested_fixture_fails_naming_its_config() {
  local d; d="$(copy_inputs)"
  rm "$d/$FIXTURES/Tests/TBDCLITests/CanaryTests.swift.fixture"
  run_canary --repo-root "$d"
  assert_rc "a nested target's fixture removed: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names its config" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml governs no \`canary: fires\` line"
}

test_a_config_outside_tests_is_read() {
  local d; d="$(copy_inputs)"
  put "$d/Sources/TBDDaemon/.swiftlint.yml" 'disabled_rules: [custom_rules]'
  run_canary --repo-root "$d"
  assert_rc "a Sources/TBDDaemon config that disables the custom rules: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names the planted line it silenced" "$RUN_OUT" "$FIXTURES/Sources/TBDDaemon/Canary.swift.fixture:6 plants actuation_primitive_allowlist, which did not fire there"
  assert_contains "and the root rule it silences under the root" "$RUN_OUT" "actuation_primitive_allowlist fired on no fixture that .swiftlint.yml governs"
}

test_a_tracked_config_below_a_test_target_is_read() {
  local d; d="$(copy_inputs)"
  put "$d/Tests/TBDDaemonTests/Sub/.swiftlint.yml" 'only_rules:' '  - force_cast'
  git -C "$d" init -q
  git -C "$d" add -A
  # Untracked, so a checkout's listing leaves it out where a search would not.
  put "$d/Tests/TBDDaemonTests/Untracked/.swiftlint.yml" 'only_rules:' '  - force_cast'
  run_canary --repo-root "$d"
  assert_rc "a tracked config in a folder with no fixture, in a git checkout: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "with the configs git tracks" "$RUN_OUT" "SwiftLint configs: $((CONFIG_COUNT + 1)), tracked in the checkout"
  assert_contains "and names it" "$RUN_OUT" "Tests/TBDDaemonTests/Sub/.swiftlint.yml governs no \`canary: fires\` line"
  assert_contains "and the rule it names" "$RUN_OUT" "force_cast fired on no fixture that Tests/TBDDaemonTests/Sub/.swiftlint.yml governs"
  assert_lacks "and not the untracked one" "$RUN_OUT" "Tests/TBDDaemonTests/Untracked/.swiftlint.yml"
}

test_a_config_naming_another_config_fails() {
  local d; d="$(copy_inputs)"
  put "$d/extra.yml" 'custom_rules:' '  canary_child_rule:' "    regex: 'canary_child_token'"
  perl -pi -e 'print "child_config: extra.yml\n" if $. == 1' "$d/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "a root child_config: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names the key, saying what to write" "$RUN_OUT" ".swiftlint.yml:1: child_config names a config file this canary neither copies nor reads; write what that file holds into this one, or teach the canary to follow child_config first"
  assert_contains "and quotes SwiftLint ignoring the file" "$RUN_OUT" "SwiftLint warned: A local configuration at"
  assert_contains "the file it names" "$RUN_OUT" "extra.yml was not found. Ignoring this part of the configuration."

  d="$(copy_inputs)"
  put "$d/parent.yml" 'only_rules:' '  - force_cast'
  perl -pi -e 'print "parent_config: ../../parent.yml\n" if $. == 1' "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "a nested parent_config: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names the key, saying what to write" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml:1: parent_config names a config file this canary neither copies nor reads; write what that file holds into this one, or teach the canary to follow parent_config first"
}

test_a_custom_rule_with_no_fixture_fails() {
  local d; d="$(copy_inputs)"
  perl -pi -e '$_ .= "  canary_unplanted:\n    regex: \x27canary_unplanted_token\x27\n" if /^custom_rules:/' "$d/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "a custom rule added to the root config: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names it" "$RUN_OUT" "canary_unplanted fired on no fixture that .swiftlint.yml governs"
}

test_a_nested_rule_with_no_fixture_fails() {
  local d; d="$(copy_inputs)"
  perl -pi -e '$_ .= "  - canary_unplanted_nested\n" if /^only_rules:/' "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "an unknown rule added to a nested config's only_rules: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names it" "$RUN_OUT" "canary_unplanted_nested fired on no fixture that Tests/TBDCLITests/.swiftlint.yml governs"
  assert_contains "and quotes SwiftLint's warning" "$RUN_OUT" "SwiftLint warned: warning: 'canary_unplanted_nested' is not a valid rule identifier"
  assert_lacks "and leaves out the list of every rule identifier" "$RUN_OUT" "swiftlint: accessibility_label_for_image"
}

test_a_rule_that_cannot_fire_where_it_is_named_fails() {
  local d; d="$(copy_inputs)"
  # The rule fires in TBDAppTests and TestSupport; its own `included:` leaves TBDCLITests out.
  perl -pi -e '$_ .= "  - no_daemon_import_in_app_tests\n" if /^only_rules:/' "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "a nested config naming a rule that cannot reach its folder: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names the rule and the config" "$RUN_OUT" "no_daemon_import_in_app_tests fired on no fixture that Tests/TBDCLITests/.swiftlint.yml governs"
}

test_a_planted_line_that_does_not_fire_is_named() {
  local d; d="$(copy_inputs)"
  # The rule still fires in every other fixture, so only the line check sees it.
  perl -pi -e 's/_ = TestClock\(\)/_ = EventDrivenTestClock()/' "$d/$FIXTURES/Tests/TBDCLITests/CanaryTests.swift.fixture"
  run_canary --repo-root "$d"
  assert_rc "a nested target's planted line that does not fire: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names the line" "$RUN_OUT" "$FIXTURES/Tests/TBDCLITests/CanaryTests.swift.fixture:9 plants no_polling_test_clock, which did not fire there"
}

test_a_nested_config_that_stops_applying_fails() {
  local d rel folder
  # Without its config a folder falls under the root config, which runs force_cast.
  d="$(copy_inputs)"
  rm "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "TBDCLITests' config removed: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names its cast" "$RUN_OUT" "$(cast_fired Tests/TBDCLITests)"

  d="$(copy_inputs)"
  while IFS= read -r rel; do
    [ "$rel" = .swiftlint.yml ] || rm "$d/$rel"
  done <<< "$CONFIGS"
  run_canary --repo-root "$d"
  assert_rc "every nested config removed: fails" 1 "$RUN_RC" "$RUN_OUT"
  while IFS= read -r rel; do
    [ "$rel" = .swiftlint.yml ] && continue
    folder="$(dirname "$rel")"
    assert_contains "and names the cast in $folder" "$RUN_OUT" "$(cast_fired "$folder")"
  done <<< "$CONFIGS"
}

test_a_near_miss_turned_into_code_is_named() {
  local d; d="$(copy_inputs)"
  perl -pi -e 's|^    // print\("named in a comment"\)|    print("named in code") //|' "$d/$FIXTURES/Sources/TBDApp/Canary.swift.fixture"
  run_canary --repo-root "$d"
  assert_rc "a near miss in a comment turned into code: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names it" "$RUN_OUT" "$FIXTURES/Sources/TBDApp/Canary.swift.fixture:17 is a negative case, and fired no_print_in_sources"
}

test_sourcekit_disabled_fails() {
  SWIFTLINT_DISABLE_SOURCEKIT=1 run_canary
  assert_rc "SwiftLint with SourceKit disabled: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and quotes the skip" "$RUN_OUT" "SwiftLint warned: warning: Skipping enabled rule 'custom_rules'"
  assert_contains "and names a rule that did not fire" "$RUN_OUT" "no_print_in_sources fired on no fixture that .swiftlint.yml governs"
}

test_a_swiftlint_that_fails_to_run_fails() {
  SWIFTLINT_BIN=/usr/bin/false SWIFTLINT_IMAGE='' run_canary
  assert_rc "a SwiftLint that exits 1 with no report: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and names its exit status" "$RUN_OUT" "SwiftLint exited 1;"
}

test_config_forms_it_cannot_read_fail() {
  local d config
  d="$(copy_inputs)"
  config="$d/Tests/TBDCLITests/.swiftlint.yml"
  printf '%s\n' 'only_rules: [no_polling_test_clock]' > "$config"
  run_canary --repo-root "$d"
  assert_rc "a flow-style only_rules: fails rather than reading no rules" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and says what to write" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml:1: only_rules is read in block style only, and its value here is '[no_polling_test_clock]'; write \`only_rules:\` followed by one indented \`- rule_name\` line per rule"

  d="$(copy_inputs)"
  config="$d/Tests/TBDCLITests/.swiftlint.yml"
  perl -pi -e 's/^only_rules:/"only_rules":/' "$config"
  run_canary --repo-root "$d"
  assert_rc "a quoted only_rules key: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and says what to write" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml:7: only_rules is read only as a plain \`only_rules:\` at column 0, and is written here as '\"only_rules\":'; write it that way"

  d="$(copy_inputs)"
  config="$d/Tests/TBDCLITests/.swiftlint.yml"
  perl -pi -e 's/^/  /' "$config"
  run_canary --repo-root "$d"
  assert_rc "a config indented as a whole: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and says what to write" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml:7: only_rules is read only as a plain \`only_rules:\` at column 0, and is written here as '  only_rules:'; write it that way"

  d="$(copy_inputs)"
  config="$d/Tests/TBDCLITests/.swiftlint.yml"
  perl -pi -e 's/^  - no_polling_test_clock$/  - no_polling_test_clock extra/' "$config"
  printf '%s\n' 'custom_rules:' '  - canary_listed_rule' >> "$config"
  run_canary --repo-root "$d"
  assert_rc "entries it cannot read: fail" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and an only_rules entry says what to write" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml:9: cannot read '- no_polling_test_clock extra' as an entry of only_rules; write \`only_rules:\` followed by one indented \`- rule_name\` line per rule"
  assert_contains "and a custom_rules entry says what to write" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml:13: cannot read '- canary_listed_rule' as an entry of custom_rules; write \`custom_rules:\` followed by one indented \`rule_name:\` line per rule, its settings indented below it"
}

test_document_markers_pass() {
  local d; d="$(copy_inputs)"
  perl -0pi -e 's/\A/---\n/; s/\z/...\n/' "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "a config between --- and ... markers: passes" 0 "$RUN_RC" "$RUN_OUT"
  assert_contains "with its rules read" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml
  no_literal_time_limit_in_fast_pass"
}

# `flow_refusal <line> <text>`: what the canary says of the text at column 0
# on that line of TBDCLITests's config, inside a flow collection that
# `excluded:` opens on line 12.
flow_refusal() {
  echo "Tests/TBDCLITests/.swiftlint.yml:$1: cannot read '$2' at column 0, inside the flow collection that \`excluded:\` opens on line 12; a line at column 0 is read only as a plain \`key:\`, so write \`excluded:\` in block style, followed by one indented \`- item\` line per entry"
}

test_a_flow_list_reaching_column_0_fails() {
  local d
  d="$(copy_inputs)"
  printf '%s\n' 'excluded: [' '  Nothing,' ']' >> "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "a flow list closed at column 0: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and says to write it in block style" "$RUN_OUT" "$(flow_refusal 14 ']')"

  d="$(copy_inputs)"
  printf '%s\n' 'excluded: [Nothing,' 'Other]' >> "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "a flow list continued at column 0: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and says to write it in block style" "$RUN_OUT" "$(flow_refusal 13 'Other]')"

  d="$(copy_inputs)"
  perl -pi -e 'print "excluded: [\n  Nothing,\n  ]\n" if /^only_rules:/' "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "a flow list over indented lines, ahead of only_rules: passes" 0 "$RUN_RC" "$RUN_OUT"
  assert_contains "with the rules after it read" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml
  no_literal_time_limit_in_fast_pass"
}

test_a_section_in_flow_style_over_several_lines_fails() {
  local d
  d="$(copy_inputs)"
  # The config ends with its only_rules block, so the list closes at the end.
  perl -pi -e 's/^only_rules:$/only_rules: [/; s/^  - (.*)/  $1,/; $_ .= "]\n" if eof' "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "only_rules as a flow list over several lines: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and says what to write" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml:7: only_rules is read in block style only, and its value here is '['; write \`only_rules:\` followed by one indented \`- rule_name\` line per rule"
  assert_lacks "once, not again for its closing line" "$RUN_OUT" "cannot read ']'"

  d="$(copy_inputs)"
  printf '%s\n' 'custom_rules: {' '  canary_flow_rule: {regex: canary_flow_token}' '}' >> "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "custom_rules as a flow mapping over several lines: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and says what to write" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml:12: custom_rules is read in block style only, and its value here is '{'; write \`custom_rules:\` followed by one indented \`rule_name:\` line per rule, its settings indented below it"
  assert_lacks "once, not again for its closing line" "$RUN_OUT" "cannot read '}'"
}

test_brackets_that_open_no_flow_collection_are_text() {
  local d; d="$(copy_inputs)"
  # Ahead of only_rules, in TBDCLITests: a bracket inside a plain value, inside
  # a quoted string in a one-line flow list, and in a comment after a plain
  # value; in TBDHolderTests, one inside a quoted value and one in a comment
  # after a one-line flow list. Each would open a collection if read as code.
  perl -pi -e 'print "cache_path: .swiftlint-cache[local\nexcluded: [\"Nothing[at-all\"]\nallow_zero_lintable_files: false # [\n" if /^only_rules:/' "$d/Tests/TBDCLITests/.swiftlint.yml"
  perl -pi -e 'print "cache_path: \"a[b\"\nexcluded: [Nothing] # [\n" if /^only_rules:/' "$d/Tests/TBDHolderTests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "brackets in plain and quoted values and in comments: passes" 0 "$RUN_RC" "$RUN_OUT"
  assert_contains "with TBDCLITests' rules after them read" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml
  no_literal_time_limit_in_fast_pass"
  assert_contains "and TBDHolderTests'" "$RUN_OUT" "Tests/TBDHolderTests/.swiftlint.yml
  no_literal_time_limit_in_fast_pass"
}

test_a_flow_list_behind_a_tag_reaching_column_0_fails() {
  local d; d="$(copy_inputs)"
  # The reader does not follow a collection behind a tag; its closing `]` at
  # column 0 is held to the rule for column 0, which refuses it.
  printf '%s\n' 'excluded: !!seq [' '  Nothing,' ']' >> "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "a tagged flow list closed at column 0: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and refuses its closing line" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml:14: cannot read ']' at column 0; a line at column 0 is read only as a plain \`key:\`, a \`-\` entry of the key above it, or a document marker, \`---\` or \`...\`; write the key as a plain \`key:\`, unquoted, with its value in block style below it"
}

# A copy whose TBDCLITests config names no_raw_userdefaults_suite and whose
# fixture does not plant it, so the canary fails only if it reads that
# config's rules. Echoes the copy's root.
copy_with_an_unplanted_rule() {
  local d; d="$(copy_inputs)"
  perl -ni -e 'print unless /canary: fires no_raw_userdefaults_suite/' "$d/$FIXTURES/Tests/TBDCLITests/CanaryTests.swift.fixture"
  echo "$d"
}

test_a_byte_order_mark_is_read_past() {
  local d; d="$(copy_with_an_unplanted_rule)"
  # The comments go, so the mark sits right in front of `only_rules:`.
  perl -0pi -e 's/\A(?:#[^\n]*\n)*/\xEF\xBB\xBF/' "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "a config that starts with a byte order mark: its rules are read" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and the unplanted one is named" "$RUN_OUT" "no_raw_userdefaults_suite fired on no fixture that Tests/TBDCLITests/.swiftlint.yml governs"
}

test_a_complex_key_at_column_0_fails() {
  local d; d="$(copy_with_an_unplanted_rule)"
  perl -pi -e 's/^only_rules:$/? only_rules\n:/' "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "only_rules written as a complex key: fails rather than reading no rules" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and says what to write" "$RUN_OUT" "Tests/TBDCLITests/.swiftlint.yml:7: cannot read '? only_rules' at column 0; a line at column 0 is read only as a plain \`key:\`, a \`-\` entry of the key above it, or a document marker, \`---\` or \`...\`; write the key as a plain \`key:\`, unquoted, with its value in block style below it"
}

test_only_rules_entries_at_column_0_are_read() {
  local d; d="$(copy_with_an_unplanted_rule)"
  perl -pi -e 's/^  - /- /' "$d/Tests/TBDCLITests/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "only_rules entries at the key's own indent: read" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and the unplanted one is named" "$RUN_OUT" "no_raw_userdefaults_suite fired on no fixture that Tests/TBDCLITests/.swiftlint.yml governs"
  assert_lacks "and none is refused" "$RUN_OUT" "cannot read"
}

test_a_fixture_swiftlint_never_linted_is_named_first() {
  local d; d="$(copy_inputs)"
  # A new target with its config and fixture, and no entry in the root config's `included:`.
  mkdir -p "$d/Tests/TBDCanaryNewTests" "$d/$FIXTURES/Tests/TBDCanaryNewTests"
  cp "$d/Tests/TBDCLITests/.swiftlint.yml" "$d/Tests/TBDCanaryNewTests/"
  cp "$d/$FIXTURES/Tests/TBDCLITests/CanaryTests.swift.fixture" "$d/$FIXTURES/Tests/TBDCanaryNewTests/"
  run_canary --repo-root "$d"
  assert_rc "a new target missing from the root config's included: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and the first failure names the fixture SwiftLint never linted" "$RUN_OUT" "FAILED:
  - $FIXTURES/Tests/TBDCanaryNewTests/CanaryTests.swift.fixture was not linted; is its folder, Tests/TBDCanaryNewTests, in the root config's \`included:\`?"
  perl -pi -e '$_ .= "  - Tests/TBDCanaryNewTests\n" if /^  - Tests\/TestSupport$/' "$d/.swiftlint.yml"
  run_canary --repo-root "$d"
  assert_rc "with the folder added to included:, it passes" 0 "$RUN_RC" "$RUN_OUT"
}

test_a_swiftlint_that_lists_no_linted_files_fails() {
  local fake="$WORK/swiftlint-without-benchmark"
  put "$fake" '#!/bin/sh' "echo '[]'"
  chmod +x "$fake"
  SWIFTLINT_BIN="$fake" SWIFTLINT_IMAGE='' run_canary
  assert_rc "a SwiftLint that writes no benchmark file: fails" 1 "$RUN_RC" "$RUN_OUT"
  assert_contains "and says it cannot tell what was linted" "$RUN_OUT" "SwiftLint wrote no benchmark_files_*.txt, so the canary cannot tell which fixtures it linted"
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
