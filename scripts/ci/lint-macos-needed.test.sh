#!/usr/bin/env bash
# Tests for scripts/ci/lint-macos-needed.sh — run:
#   bash scripts/ci/lint-macos-needed.test.sh
#   /bin/bash scripts/ci/lint-macos-needed.test.sh
#
# Six kinds of case, all needed:
#
#   - THE RULE, through `--classify`: each kind of input alone runs the macOS
#     self-tests, a path that is no input skips them, and the input handling
#     drops no path.
#   - THE PULL REQUEST AND PUSH PATHS, against throwaway repositories:
#     three-dot against whichever branch the base is, `before..after` on a
#     push however many commits it carried, `--no-renames`, and every
#     can't-answer-honestly shape answering `macos=true` out loud.
#   - EVERY OTHER EVENT AND THE OUTPUT CONTRACT: `schedule`, a dispatch and an
#     unknown event always run, a skip never happens without its record, the
#     answer is written once and last, and a malformed invocation exits 64.
#   - THE VERDICT, through `--verdict`, fed the `needs` context `Lint` sees:
#     it passes when `lint-linux` succeeded and `lint-macos` succeeded or was
#     skipped by a gate that succeeded and answered exactly `false`, and fails
#     on every other shape.
#   - THE DRIFT CHECK, against THIS checkout: every file the `lint-macos`
#     job's self-tests run, load or read — gathered from its steps the way the
#     Swift suite gate's drift check gathers, plus the files its harnesses
#     name through `$REPO_ROOT/…` or `$HERE/…`, plus the bash 3.2 checks'
#     fixed inputs and what flake-bash32 names through `$ROOT/…` or
#     `$HERE/…` — must be on the gate's input list, and on this checkout the
#     gathering finds exactly that list. Mutations on a copy of the tree
#     prove each leg.
#   - THE WIRING, read from this checkout's `.github/workflows/`: no fixture
#     can evaluate a GitHub expression, and the lines that make the gate fail
#     closed and the verdict see every result are what make the skip safe, so
#     they are pinned as written. So is the shape of the `lint-macos` job,
#     whose steps the drift check reads its roots from: nothing may reach
#     the job but the scripts those steps name.
#
# EVERY GUARD IS MUTATION-CHECKED: a case runs against the file it guards —
# the gate, `lint.yml`, or a copy of this checkout's tree — where it must pass,
# and against a copy with the guard removed or turned, where it must fail. A
# mutation whose text does not occur exactly once in its file fails the run,
# so a guard that moves cannot leave its mutation proving nothing.
#
# RUN UNDER BOTH BASHES. `Lint on Linux` runs it under bash 5 on every pull
# request, for the drift check; `Lint macOS self-tests` runs it under
# `/bin/bash`, Apple's bash 3.2, to prove the gate stays runnable by hand on a
# Mac, where it is replayed over merged PRs' file lists. Every nested run of
# the gate goes through `$BASH`, this harness's own interpreter, so the whole
# run stays on whichever bash started it. It relies on no flag that only the
# BSD or only the GNU tools have.
#
# ZERO BUILDS. The real things read are this checkout's `.github/workflows/`,
# `scripts/` and the files the self-tests read as text. Every case that needs
# files mints a throwaway directory under `mktemp -d`; nothing is written
# outside one. The verdict cases need `jq`, and the mutations `perl`.
#
# THE FIXTURE REPOS ARE FENCED OFF FROM THE DEVELOPER'S GIT CONFIG: global and
# system config are not read, each repo sets its own identity, and each turns
# rename detection ON, so the `--no-renames` cases test the flag rather than
# whatever `diff.renames` the machine happens to have.
# shellcheck disable=SC2329 # test_* and case_* are dispatched dynamically
# shellcheck disable=SC2016 # literal $VAR and ${{ }} text must NOT expand here
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/lint-macos-needed.sh"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
WORKFLOWS="$REPO_ROOT/.github/workflows"
LINT_YML="$WORKFLOWS/lint.yml"
TAB="$(printf '\t')"
# Byte order and byte-wise character classes, so `sort` and the name patterns
# behave the same on every machine.
export LC_ALL=C
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

# In CI this harness runs inside a step whose own `$GITHUB_OUTPUT` and
# `$GITHUB_STEP_SUMMARY` are live. A case that does not set them must not write
# into them, and must read the answer from stdout instead. A git hook's own
# `GIT_DIR` and friends would point every fixture's `git` at this checkout.
unset GITHUB_OUTPUT GITHUB_STEP_SUMMARY EVENT_NAME BASE_REF NEEDS RUNNER_TEMP \
      PUSH_BEFORE PUSH_AFTER PUSH_FORCED GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

FAIL=0
assert_eq() { if [ "$2" = "$3" ]; then echo "ok   - $1"; else echo "FAIL - $1: expected [$2] got [$3]"; FAIL=1; fi; }
mktmpd()    { mktemp -d "${TMPDIR:-/tmp}/lint-macos-needed-test.XXXXXX"; }

# The fixture register is a FILE, not a variable: every fixture is minted inside
# a command substitution, so a subshell's assignment would be lost and the trap
# would reclaim nothing. Mutations that did not land are recorded the same way.
STATE="$(mktmpd)"
FIXTURE_LIST="$STATE/fixtures"
BAD_MUTATIONS="$STATE/bad-mutations"
: > "$FIXTURE_LIST"
: > "$BAD_MUTATIONS"
cleanup() {
  local dir
  while read -r dir; do
    [ -n "$dir" ] && rm -rf "$dir"
  done < "$FIXTURE_LIST"
  rm -rf "$STATE"
}
trap cleanup EXIT

# A registered scratch directory. Echoes its path, so diagnostics go to stderr.
scratch() {
  local d; d="$(mktmpd)"
  echo "$d" >> "$FIXTURE_LIST"
  echo "$d"
}

# Succeeds when TEXT holds LINE as one whole line.
has_line() {
  case "
$1
" in
    *"
$2
"*) return 0 ;;
  esac
  return 1
}

# Succeeds when TEXT holds PART anywhere.
contains() { case "$1" in *"$2"*) return 0 ;; esac; return 1; }

# FILE's lines that are not `#` comments.
code_lines() { grep -v '^[[:space:]]*#' "$1" 2>/dev/null; }

# The checks a case is made of. Each succeeds when it holds and otherwise says
# what differed, so a case that fails against the real file explains itself.
want()       { [ "$2" = "$3" ] && return 0; echo "$1: expected [$2] got [$3]"; return 1; }
want_in()    { contains "$2" "$3" && return 0; echo "$1: [$2] lacks [$3]"; return 1; }
want_line()  { has_line "$2" "$3" && return 0; echo "$1: no line [$3] in [$2]"; return 1; }
want_empty() { [ -z "$2" ] && return 0; echo "$1: [$2]"; return 1; }

# ---------------------------------------------------------------------------
# Mutation checks
# ---------------------------------------------------------------------------

# A copy of FILE, under its own name in a scratch directory, with OLD replaced
# by NEW. Echoes the copy's path. OLD must occur in FILE exactly once: a
# mutation that changes nothing, or the wrong place, would prove nothing, so
# it is recorded and fails the run.
mutant() {
  local file="$1" old="$2" new="$3" d count
  d="$(scratch)"
  count="$(OLD="$old" perl -0777 -ne '$n = () = /\Q$ENV{OLD}\E/g; print $n' "$file")"
  if [ "$count" != 1 ]; then
    printf '%s\n' "[$old] occurs ${count:-0} times in $file, not once" >> "$BAD_MUTATIONS"
  fi
  OLD="$old" NEW="$new" perl -0777 -pe 's/\Q$ENV{OLD}\E/$ENV{NEW}/' "$file" > "$d/$(basename "$file")"
  echo "$d/$(basename "$file")"
}

# verify_on FILE LABEL CASE [WHY OLD NEW]...: CASE, a function that takes a
# file and succeeds when the behaviour holds, passes against FILE, and fails
# against each copy of FILE with OLD replaced by NEW, the mutation WHY names.
verify_on() {
  local file="$1" label="$2" case="$3" out m
  shift 3
  if out="$("$case" "$file" 2>&1)"; then
    echo "ok   - $label"
  else
    echo "FAIL - $label"
    printf '%s\n' "$out" | sed 's/^/       /'
    FAIL=1
  fi
  while [ "$#" -ge 3 ]; do
    m="$(mutant "$file" "$2" "$3")"
    if "$case" "$m" >/dev/null 2>&1; then
      echo "FAIL - mutation: $label still holds when $1"
      FAIL=1
    else
      echo "ok   - mutation: $label fails when $1"
    fi
    shift 3
  done
}
verify()    { verify_on "$SCRIPT" "$@"; }
verify_wf() { verify_on "$LINT_YML" "$@"; }

# ---------------------------------------------------------------------------
# 1. The rule, through --classify
# ---------------------------------------------------------------------------

# The answer the gate at $1 gives `--classify` for the paths after it.
classify() { local gate="$1"; shift; printf '%s\n' "$@" | "$BASH" "$gate" --classify 2>/dev/null; }
# The answer for exactly the bytes in $2, a printf format.
classify_bytes() {
  # shellcheck disable=SC2059 # the argument is the format: it spells NULs and newlines
  printf "$2" | "$BASH" "$1" --classify 2>/dev/null
}

# Paths that are no input skip, judged by their whole path: a path beside an
# input, in the same directory, is not that input.
WHOLE_PATH='membership is by directory rather than by whole path'
WHOLE_PATH_OLD='    [ "$1" = "$input" ] && return 0'
WHOLE_PATH_NEW='    [ "${1%%/*}" = "${input%%/*}" ] && return 0'
NEVER_SKIP='the gate never answers false'
NEVER_SKIP_OLD='  answer false "None of the'
NEVER_SKIP_NEW='  answer true "None of the'

case_docs_only() {
  want "docs only" macos=false "$(classify "$1" docs/specs/2026-01-01-example-design.md docs/reclaim-build.md README.md)"
}
case_swift_file() {
  want "a Swift file under Sources/TBDApp/" macos=false "$(classify "$1" Sources/TBDApp/App.swift)"
}
case_test_yml() {
  want ".github/workflows/test.yml" macos=false "$(classify "$1" .github/workflows/test.yml)"
}
test_1_paths_that_are_no_input_skip() {
  verify "docs only skips" case_docs_only \
    "$WHOLE_PATH" "$WHOLE_PATH_OLD" "$WHOLE_PATH_NEW" \
    "$NEVER_SKIP" "$NEVER_SKIP_OLD" "$NEVER_SKIP_NEW"
  verify "a Swift file under Sources/TBDApp/ skips" case_swift_file \
    "$WHOLE_PATH" "$WHOLE_PATH_OLD" "$WHOLE_PATH_NEW"
  verify ".github/workflows/test.yml skips: no macOS self-test reads it" case_test_yml \
    "$WHOLE_PATH" "$WHOLE_PATH_OLD" "$WHOLE_PATH_NEW"
}

# Each input alone runs, and dropping it from INPUTS reddens its case: the
# paths are spelled out here rather than read from `--list-inputs`, so a list
# that shrinks cannot shrink the check with it.
case_input_runs() {
  want "$INPUT alone" macos=true "$(classify "$1" "$INPUT")"
}
input_runs() {
  INPUT="$1"
  verify "$1 runs: $2" case_input_runs \
    "it is dropped from INPUTS" "
  $1
" "
"
}
test_1_each_kind_of_input_runs() {
  input_runs scripts/update.test.sh "a self-test harness"
  input_runs scripts/dsym-prune-lib.sh "a script a harness runs"
  input_runs docs/updating.md "a file a harness reads as text"
  input_runs Package.swift "a file a harness reads as text"
  input_runs .github/workflows/flake-fixer.yml "an input of a bash 3.2 check"
  input_runs scripts/ci/swift-suite-needed.sh "an input of a bash 3.2 check"
  input_runs .github/workflows/lint.yml "the workflow that defines the job"
  input_runs scripts/ci/lint-macos-needed.sh "the gate itself"
  input_runs scripts/ci/lint-macos-needed.test.sh "the gate's harness"
}

case_an_input_among_others() {
  want "an input among docs" macos=true "$(classify "$1" docs/a.md scripts/update.sh README.md)"
}
test_1_one_input_among_others_runs() {
  verify "one input among paths that are none runs" case_an_input_among_others \
    "every path must be an input" '  if [ "$inputs" -gt 0 ]; then' '  if [ "$inputs" -eq "$total" ]; then'
}

# A path dropped on the floor could be the one input.
case_empty_input() {
  want "empty input" macos=true "$(classify_bytes "$1" '')" &&
    want "input of blank lines" macos=true "$(classify_bytes "$1" '\n\n')"
}
case_unterminated() {
  want "an unterminated last line" macos=true "$(classify_bytes "$1" 'docs/a.md\nscripts/update.sh')" &&
    want "an unterminated last NUL record" macos=true "$(classify_bytes "$1" 'docs/a.md\000scripts/update.sh')"
}
case_nul_separated() {
  want "NUL-separated input with an input" macos=true "$(classify_bytes "$1" 'docs/a.md\000scripts/update.sh\000')" &&
    want "a newline inside a NUL-separated path stays one path" macos=false \
      "$(classify_bytes "$1" 'docs/a\nscripts/update.sh\000README.md\000')"
}
case_blank_lines_between() {
  want "blank lines between paths are ignored" macos=false "$(classify_bytes "$1" 'docs/a.md\n\nREADME.md\n')"
}
test_1_input_handling() {
  verify "an empty input, or one of blank lines, runs" case_empty_input \
    "an empty list is not refused" '  if [ "$total" -eq 0 ]; then' '  if false; then' \
    "blank lines count as paths" '    [ -n "$path" ] || continue' '    :'
  verify "an unterminated last entry is judged" case_unterminated \
    "the last entry needs a terminator" 'path || [ -n "$path" ]; do' 'path; do'
  verify "NUL-separated input is read as NUL-separated" case_nul_separated \
    "NULs are not taken as separators" "    delim=''" "    delim=\$'\\n'"
  verify "blank lines between paths are ignored" case_blank_lines_between
}

# ---------------------------------------------------------------------------
# 2. The pull request path, against throwaway repositories
# ---------------------------------------------------------------------------

# A fixture holding `repo/`, a clone-shaped repository whose `origin/main` is
# its first commit and whose `feature` branch is checked out. Echoes the
# fixture directory.
mkrepo() {
  local d; d="$(scratch)"
  mkdir -p "$d/repo/docs" "$d/repo/Sources/TBDApp" "$d/repo/scripts"
  echo "# a"           > "$d/repo/docs/a.md"
  echo "struct App {}" > "$d/repo/Sources/TBDApp/App.swift"
  echo "# readme"      > "$d/repo/README.md"
  echo "true"          > "$d/repo/scripts/update.test.sh"
  echo "true"          > "$d/repo/scripts/update.sh"
  (
    cd "$d/repo" || exit 1
    git -c init.defaultBranch=main init -q .
    git config user.email "harness@example.invalid"
    git config user.name "Lint Gate Harness"
    git config commit.gpgsign false
    git config diff.renames true
    git add -A
    git commit -q -m "base"
    git update-ref refs/remotes/origin/main HEAD
    git checkout -q -b feature
  ) || echo "fixture repo $d could not be created" >&2
  echo "$d"
}

# Commit a one-line change to a path inside the fixture's repo.
commit_change() {
  local d="$1" path="$2"
  mkdir -p "$(dirname "$d/repo/$path")"
  echo "// touched $RANDOM" >> "$d/repo/$path"
  (
    cd "$d/repo" || exit 1
    git add -A
    git commit -q -m "touch $path"
  )
}

# Run the gate at $1 in fixture $2's repo with the NAME=value words after them
# as its environment. Sets OUT (what reached $GITHUB_OUTPUT), SUMMARY, RC.
run_gate() {
  local gate="$1" d="$2"
  shift 2
  : > "$d/output"
  : > "$d/summary"
  (
    cd "$d/repo" || exit 99
    env "$@" GITHUB_OUTPUT="$d/output" GITHUB_STEP_SUMMARY="$d/summary" \
      "$BASH" "$gate" >"$d/stdout" 2>"$d/stderr"
  )
  RC=$?
  OUT="$(cat "$d/output")"
  SUMMARY="$(cat "$d/summary")"
}

case_pr_docs_only() {
  local d; d="$(mkrepo)"
  commit_change "$d" docs/a.md
  commit_change "$d" docs/new.md
  run_gate "$1" "$d" EVENT_NAME=pull_request BASE_REF=main
  want "exit status" 0 "$RC" &&
    want "a docs-only PR writes exactly one line" macos=false "$OUT" &&
    want "nothing on stdout" "" "$(cat "$d/stdout")" &&
    want_line "the summary names each file and that it is no input" "$SUMMARY" "- not an input – \`docs/new.md\`"
}
case_pr_input() {
  local d; d="$(mkrepo)"
  commit_change "$d" docs/a.md
  commit_change "$d" scripts/update.test.sh
  run_gate "$1" "$d" EVENT_NAME=pull_request BASE_REF=main
  want "a PR changing a harness" macos=true "$OUT" &&
    want_line "the summary marks the input" "$SUMMARY" "- input – \`scripts/update.test.sh\`" &&
    want_line "and the path that is none" "$SUMMARY" "- not an input – \`docs/a.md\`"
}
test_2_pr_judges_its_own_diff() {
  verify "a docs-only pull request skips" case_pr_docs_only \
    "a pull request never skips" '  pull_request)
    pull_request_paths ;;' '  pull_request)
    answer true "mutant" ;;'
  verify "a pull request that changes a harness runs" case_pr_input \
    "the harness is not an input" "
  scripts/update.test.sh
" "
"
}

# The case that proves `--no-renames`: with rename detection on, `--name-only`
# prints only `docs/update.test.sh`, which is no input.
case_pr_rename_into_docs() {
  local d; d="$(mkrepo)"
  (
    cd "$d/repo" || exit 1
    git mv scripts/update.test.sh docs/update.test.sh
    git commit -q -m "move a harness into docs"
  )
  run_gate "$1" "$d" EVENT_NAME=pull_request BASE_REF=main
  want "an input renamed into docs/" macos=true "$OUT" &&
    want_line "the summary lists the old path" "$SUMMARY" "- input – \`scripts/update.test.sh\`"
}
case_pr_empty_diff() {
  local d; d="$(mkrepo)"
  run_gate "$1" "$d" EVENT_NAME=pull_request BASE_REF=main
  want "an empty diff" macos=true "$OUT" && want_in "the summary says why" "$SUMMARY" "The diff is empty"
}
case_pr_unresolvable_base() {
  local d; d="$(mkrepo)"
  commit_change "$d" docs/a.md
  run_gate "$1" "$d" EVENT_NAME=pull_request BASE_REF=no-such-branch
  want "a base that does not resolve" macos=true "$OUT" &&
    want_in "the summary names the unresolved ref" "$SUMMARY" "\`origin/no-such-branch\` does not resolve" &&
    run_gate "$1" "$d" EVENT_NAME=pull_request BASE_REF= &&
    want "an empty BASE_REF" macos=true "$OUT"
}
# Writes DIR/bin/git: a `git` that, asked for a diff, prints a path that is no
# input and then fails, and hands everything else to the real one. First on
# PATH, it lets both ends resolve and only the diff fail, so a gate that read
# on past the failure would answer `false` from what the diff printed.
failing_git() {
  local real; real="$(command -v git)"
  mkdir -p "$1/bin"
  cat > "$1/bin/git" <<EOF
#!/bin/sh
if [ "\$1" = diff ]; then printf 'docs/a.md\\000'; exit 128; fi
exec "$real" "\$@"
EOF
  chmod +x "$1/bin/git"
}
case_pr_failing_diff() {
  local d; d="$(mkrepo)"
  commit_change "$d" docs/a.md
  failing_git "$d"
  run_gate "$1" "$d" "PATH=$d/bin:$PATH" EVENT_NAME=pull_request BASE_REF=main
  want "a failing git diff" macos=true "$OUT" &&
    want_in "the summary says the diff failed" "$SUMMARY" "against \`origin/main\` failed"
}
test_2_pr_cannot_answer_runs() {
  verify "an input renamed into docs/ runs" case_pr_rename_into_docs \
    "the pull request diff detects renames" \
    'git diff -z --name-only --no-renames "origin/$base...HEAD"' 'git diff -z --name-only "origin/$base...HEAD"'
  verify "an empty diff runs" case_pr_empty_diff \
    "an empty list is not refused" '  if [ "$total" -eq 0 ]; then' '  if false; then'
  verify "a base that does not resolve runs" case_pr_unresolvable_base \
    "the base is not checked" '! git rev-parse --verify --quiet "origin/$base"' '! true'
  verify "a failing git diff runs" case_pr_failing_diff \
    "a failing diff is read on" '    answer true "\`git diff\` against' '    : "\`git diff\` against'
}

# Three-dot: the base moving on after the PR forked must not count as the PR's
# change. A two-dot diff would list the base's change to a harness and run.
case_pr_base_moves_on() {
  local d; d="$(mkrepo)"
  commit_change "$d" docs/a.md
  (
    cd "$d/repo" || exit 1
    git checkout -q main
    echo "# on main" >> scripts/update.test.sh
    git commit -q -am "main moves on"
    git update-ref refs/remotes/origin/main HEAD
    git checkout -q feature
  )
  run_gate "$1" "$d" EVENT_NAME=pull_request BASE_REF=main
  want "a harness change on the base after the fork, with a docs-only PR" macos=false "$OUT"
}
# The shape a `pull_request` run checks out: the PR merged into the base's tip.
case_pr_merge_commit() {
  local d; d="$(mkrepo)"
  commit_change "$d" docs/a.md
  (
    cd "$d/repo" || exit 1
    git checkout -q main
    echo "# more" >> scripts/update.test.sh
    git commit -q -am "main moves on"
    git update-ref refs/remotes/origin/main HEAD
    git checkout -q --detach refs/remotes/origin/main
    git merge -q --no-ff --no-edit feature
  )
  run_gate "$1" "$d" EVENT_NAME=pull_request BASE_REF=main
  want "a docs-only PR's merge commit" macos=false "$OUT"
}
# A stacked PR: its base is another PR's branch, which changed a harness since
# `main`. The PR on top of it changed only docs. A gate that diffed against
# `main` whatever the base would run.
case_pr_stacked_base() {
  local d base; d="$(mkrepo)"
  for base in feature-base acme/feature-base; do
    (
      cd "$d/repo" || exit 1
      git checkout -q -b "$base" main
      echo "# base" >> scripts/update.test.sh
      git commit -q -am "the base PR changes a harness"
      git update-ref "refs/remotes/origin/$base" HEAD
      git checkout -q -b "on-$base"
      echo "# on top" >> docs/a.md
      git commit -q -am "the stacked PR changes docs"
    )
    run_gate "$1" "$d" EVENT_NAME=pull_request "BASE_REF=$base"
    want "a docs-only PR on base '$base'" macos=false "$OUT" || return 1
  done
}
test_2_pr_is_judged_against_its_own_base() {
  verify "the base moving on after the fork does not count" case_pr_base_moves_on \
    "the diff is two-dot" '"origin/$base...HEAD" > "$WORK/paths"' '"origin/$base..HEAD" > "$WORK/paths"'
  # A shape, not a guard: the checkout a `pull_request` run makes. No one line
  # of the gate decides it, so it has no mutation of its own.
  verify "a docs-only PR's merge commit skips" case_pr_merge_commit
  verify "a stacked PR is judged against its own base" case_pr_stacked_base \
    "the diff is always against main" '"origin/$base...HEAD" > "$WORK/paths"' '"origin/main...HEAD" > "$WORK/paths"'
}

# ---------------------------------------------------------------------------
# 3. The push path, against throwaway repositories
# ---------------------------------------------------------------------------

# A fixture whose repo is on `main`, with the commit before the push recorded
# in $d/before: the state a push run checks out, `main` at the pushed commit.
mkpush() {
  local d; d="$(mkrepo)"
  (
    cd "$d/repo" || exit 1
    git checkout -q main
    git rev-parse HEAD > ../before
  )
  echo "$d"
}

# Commit to main in fixture $1, one commit per path after it.
push_commits() {
  local d="$1" path
  shift
  for path in "$@"; do commit_change "$d" "$path"; done
}

# One end of fixture $1's push: `before` is the commit recorded before it,
# `after` the commit it brought, and anything else is itself.
push_end() {
  case "$2" in
    before) cat "$1/before" ;;
    after) git -C "$1/repo" rev-parse HEAD ;;
    *) printf '%s' "$2" ;;
  esac
}

# Run the gate at $1 as the push run of fixture $2, with PUSH_BEFORE and
# PUSH_AFTER the ends $3 and $4 name, and PUSH_FORCED $5.
run_push() {
  run_gate "$1" "$2" EVENT_NAME=push "PUSH_BEFORE=$(push_end "$2" "$3")" \
    "PUSH_AFTER=$(push_end "$2" "$4")" "PUSH_FORCED=$5"
}

case_push_input() {
  local d; d="$(mkpush)"
  push_commits "$d" scripts/update.sh
  run_push "$1" "$d" before after false
  want "a push changing an input" macos=true "$OUT" &&
    want_line "the summary marks the input" "$SUMMARY" "- input – \`scripts/update.sh\`"
}
case_push_no_input() {
  local d; d="$(mkpush)"
  push_commits "$d" docs/a.md Sources/TBDApp/App.swift
  run_push "$1" "$d" before after false
  want "a push changing no input" macos=false "$OUT" &&
    want_line "the summary lists each file" "$SUMMARY" "- not an input – \`Sources/TBDApp/App.swift\`"
}
case_push_several_commits() {
  local d; d="$(mkpush)"
  push_commits "$d" scripts/update.test.sh docs/a.md README.md
  run_push "$1" "$d" before after false
  want "a push whose earlier commit changed an input" macos=true "$OUT"
}
case_push_rename_into_docs() {
  local d; d="$(mkpush)"
  (
    cd "$d/repo" || exit 1
    git mv scripts/update.sh docs/update.sh
    git commit -q -m "move a script into docs"
  )
  run_push "$1" "$d" before after false
  want "a push that moves an input into docs/" macos=true "$OUT"
}
test_3_push_is_judged_by_what_it_brought() {
  verify "a push that changes an input runs" case_push_input \
    "the push diff is not what is judged" '"$before..$after" > "$WORK/paths"' '"$after..$after" > "$WORK/paths"'
  verify "a push that changes no input skips" case_push_no_input \
    "every push runs without reading a diff" '  push)
    push_paths ;;' '  push)
    answer true "mutant" ;;'
  verify "a push of several commits is judged by all of them" case_push_several_commits \
    "only the last commit is judged" '"$before..$after" > "$WORK/paths"' '"$after~1..$after" > "$WORK/paths"'
  verify "a push that moves an input into docs/ runs" case_push_rename_into_docs \
    "the push diff detects renames" \
    'git diff -z --name-only --no-renames "$before..$after"' 'git diff -z --name-only "$before..$after"'
}

case_push_zeros() {
  local d; d="$(mkpush)"
  push_commits "$d" docs/a.md
  run_push "$1" "$d" 0000000000000000000000000000000000000000 after false
  want "an all-zeros PUSH_BEFORE" macos=true "$OUT" && want_in "the summary says why" "$SUMMARY" "all zeros"
}
case_push_unresolvable_before() {
  local d; d="$(mkpush)"
  push_commits "$d" docs/a.md
  run_push "$1" "$d" 1234567890abcdef1234567890abcdef12345678 after false
  want "a PUSH_BEFORE that does not resolve" macos=true "$OUT" &&
    want_in "the summary names it" "$SUMMARY" "PUSH_BEFORE \`1234567890abcdef1234567890abcdef12345678\` does not resolve" &&
    run_push "$1" "$d" "" after false &&
    want "an empty PUSH_BEFORE" macos=true "$OUT"
}
# Only a full object name is handed to git: a ref name or an abbreviation that
# git would resolve is refused, so no value can reach git as anything else.
case_push_before_not_an_object_name() {
  local d long short; d="$(mkpush)"
  long="gggggggggggggggggggggggggggggggggggggggg"
  git -C "$d/repo" branch "$long" "$(cat "$d/before")"
  push_commits "$d" docs/a.md
  run_push "$1" "$d" "$long" after false
  want "a 40-character branch name as PUSH_BEFORE" macos=true "$OUT" || return 1
  short="$(cut -c1-12 "$d/before")"
  run_push "$1" "$d" "$short" after false
  want "an abbreviated object name as PUSH_BEFORE" macos=true "$OUT"
}
case_push_unresolvable_after() {
  local d; d="$(mkpush)"
  push_commits "$d" docs/a.md
  run_push "$1" "$d" before 1234567890abcdef1234567890abcdef12345678 false
  want "a PUSH_AFTER that does not resolve" macos=true "$OUT" && want_in "the summary names it" "$SUMMARY" "PUSH_AFTER"
}
case_push_forced() {
  local d; d="$(mkpush)"
  push_commits "$d" docs/a.md
  run_push "$1" "$d" before after true
  want "a forced push that changed no input" macos=true "$OUT" && want_in "the summary says why" "$SUMMARY" "forced"
}
case_push_forced_unknown() {
  local d forced; d="$(mkpush)"
  push_commits "$d" docs/a.md
  for forced in "" True 1; do
    run_push "$1" "$d" before after "$forced"
    want "PUSH_FORCED [$forced]" macos=true "$OUT" || return 1
    want_in "the summary says why" "$SUMMARY" "PUSH_FORCED is [$forced]" || return 1
  done
}
case_push_empty_range() {
  local d; d="$(mkpush)"
  push_commits "$d" docs/a.md
  run_push "$1" "$d" after after false
  want "an empty range" macos=true "$OUT" && want_in "the summary says why" "$SUMMARY" "The diff is empty"
}
case_push_failing_diff() {
  local d; d="$(mkpush)"
  push_commits "$d" docs/a.md
  failing_git "$d"
  run_gate "$1" "$d" "PATH=$d/bin:$PATH" EVENT_NAME=push "PUSH_BEFORE=$(push_end "$d" before)" \
    "PUSH_AFTER=$(push_end "$d" after)" PUSH_FORCED=false
  want "a push whose git diff fails" macos=true "$OUT" &&
    want_in "the summary says the diff failed" "$SUMMARY" "\`git diff\` from"
}
test_3_push_cannot_answer_runs() {
  verify "an all-zeros PUSH_BEFORE runs" case_push_zeros \
    "all zeros is read on" '      answer true "PUSH_BEFORE is all zeros' '      : "PUSH_BEFORE is all zeros'
  verify "a PUSH_BEFORE that does not resolve runs" case_push_unresolvable_before \
    "PUSH_BEFORE is not checked" '  if ! is_commit "$before"; then' '  if false; then'
  verify "a PUSH_BEFORE that is not a full object name runs" case_push_before_not_an_object_name \
    "a name that is not hex is handed to git" "    ''|*[!0-9a-f]*) return 1 ;;" "    '') return 1 ;;" \
    "an abbreviation is handed to git" '  [ "${#1}" -eq 40 ] || [ "${#1}" -eq 64 ] || return 1' '  :'
  verify "a PUSH_AFTER that does not resolve runs" case_push_unresolvable_after \
    "PUSH_AFTER is not checked" '  if ! is_commit "$after"; then' '  if false; then'
  verify "a forced push runs, even when no input changed" case_push_forced \
    "a forced push is read on" '      answer true "The push was forced.' '      : "The push was forced.'
  verify "a PUSH_FORCED that is neither true nor false runs" case_push_forced_unknown \
    "an unknown PUSH_FORCED is read on" '      answer true "PUSH_FORCED is [' '      : "PUSH_FORCED is ['
  verify "an empty range runs" case_push_empty_range \
    "an empty list is not refused" '  if [ "$total" -eq 0 ]; then' '  if false; then'
  verify "a push whose git diff fails runs" case_push_failing_diff \
    "a failing diff is read on" '    answer true "\`git diff\` from' '    : "\`git diff\` from'
}

# ---------------------------------------------------------------------------
# 4. Every other event, and the output contract
# ---------------------------------------------------------------------------

case_scheduled_and_dispatched_run() {
  local d event; d="$(mkrepo)"
  commit_change "$d" docs/a.md
  for event in schedule workflow_dispatch; do
    run_gate "$1" "$d" "EVENT_NAME=$event" BASE_REF=main
    want "a $event run" macos=true "$OUT" || return 1
    want_in "the summary says no diff was read" "$SUMMARY" "no diff was read" || return 1
  done
}
case_unknown_event() {
  local d event; d="$(mkrepo)"
  commit_change "$d" docs/a.md
  for event in pull_request_target merge_group ""; do
    run_gate "$1" "$d" "EVENT_NAME=$event" BASE_REF=main
    want "a '${event:-empty}' event" macos=true "$OUT" || return 1
  done
  : > "$d/output"
  ( cd "$d/repo" && GITHUB_OUTPUT="$d/output" "$BASH" "$1" >/dev/null 2>&1 )
  want "an unset EVENT_NAME" macos=true "$(cat "$d/output")"
}
test_4_other_events_run() {
  verify "a schedule or workflow_dispatch run runs without reading a diff" case_scheduled_and_dispatched_run \
    "they are judged like a pull request" '  schedule|workflow_dispatch)
    answer true' '  schedule|workflow_dispatch)
    answer false'
  verify "an unknown event runs" case_unknown_event \
    "an unknown event skips" '    answer true "A \`${event:-unnamed}\` run is not' '    answer false "A \`${event:-unnamed}\` run is not'
}

# A skip with no record of why is refused: the answer turns to `true`.
case_unwritable_summary() {
  local d; d="$(scratch)"
  printf 'docs/a.md\n' |
    GITHUB_OUTPUT="$d/output" GITHUB_STEP_SUMMARY="$d/no-such-dir/summary" "$BASH" "$1" --classify >/dev/null 2>&1
  want "an unwritable summary turns a skip into a run" macos=true "$(cat "$d/output")"
}
# With the summary and the output in one file, the order of the writes shows:
# the account first, then exactly one answer, last.
case_written_once_and_last() {
  local d; d="$(scratch)"
  printf 'docs/a.md\n' |
    GITHUB_OUTPUT="$d/both" GITHUB_STEP_SUMMARY="$d/both" "$BASH" "$1" --classify >/dev/null 2>&1
  want "the number of answers" 1 "$(grep -c '^macos=' "$d/both")" &&
    want "the last line" macos=false "$(tail -n 1 "$d/both")" &&
    want_in "the first line" "$(head -n 1 "$d/both")" "### Lint gate"
}
case_scratch_dir_unavailable() {
  local d out; d="$(scratch)"
  out="$(printf 'docs/a.md\n' | RUNNER_TEMP="$d/no-such-dir" "$BASH" "$1" --classify 2>&1)"
  want_line "with nowhere to put the paths, the answer" "$out" macos=true &&
    want_in "and the account says why" "$out" "Could not make a scratch directory"
}
# With no GITHUB_OUTPUT the answer goes to stdout, and a write that fails
# there fails the gate, as one to GITHUB_OUTPUT does.
case_stdout_closed() {
  local rc
  printf 'docs/a.md\n' | "$BASH" "$1" --classify >&- 2>/dev/null
  rc=$?
  want "the gate's exit with stdout closed" 1 "$rc" &&
    want "with stdout open, the answer on stdout" macos=false "$(classify "$1" docs/a.md)"
}
OUTPUT_WRITE="    printf 'macos=%s\\n' \"\$macos\" >> \"\$GITHUB_OUTPUT\" || exit 1"
test_4_output_contract() {
  verify "an answer that cannot be written to stdout fails the gate" case_stdout_closed \
    "a failed write to stdout is ignored" '"$macos" || exit 1' '"$macos"'
  verify "an unwritable step summary turns a skip into a run" case_unwritable_summary \
    "the skip stands" '      macos=true
' ''
  verify "the answer is written once, after the account" case_written_once_and_last \
    "it is written twice" "$OUTPUT_WRITE" "$OUTPUT_WRITE
    printf 'macos=%s\\n' \"\$macos\" >> \"\$GITHUB_OUTPUT\"" \
    "the account is written after it" "$OUTPUT_WRITE" "$OUTPUT_WRITE
    printf 'more\\n' >> \"\$GITHUB_STEP_SUMMARY\""
  verify "with no scratch directory for the paths, the gate runs" case_scratch_dir_unavailable \
    "a missing scratch directory is read on" \
    'new_work_dir || answer true "Could not make a scratch directory to read' \
    'new_work_dir || : "Could not make a scratch directory to read'
}

case_malformed_invocations() {
  local d rc arg; d="$(scratch)"
  : > "$d/output"
  for arg in --wat "" "--classify extra" "--list-inputs extra" "--verdict extra"; do
    # Unquoted on purpose: "--classify extra" is two arguments.
    # shellcheck disable=SC2086
    if [ -z "$arg" ]; then
      GITHUB_OUTPUT="$d/output" "$BASH" "$1" "" </dev/null >"$d/stdout" 2>/dev/null
    else
      GITHUB_OUTPUT="$d/output" "$BASH" "$1" $arg </dev/null >"$d/stdout" 2>/dev/null
    fi
    rc=$?
    want "[$arg] exits" 64 "$rc" || return 1
    want "[$arg] writes no answer" "" "$(cat "$d/output" "$d/stdout")" || return 1
  done
}
test_4_malformed_invocations_exit_64() {
  verify "a malformed invocation exits 64 and answers nothing" case_malformed_invocations \
    "usage exits 0" '  exit 64' '  exit 0'
}

test_4_list_inputs() {
  local out rc
  out="$("$BASH" "$SCRIPT" --list-inputs 2>/dev/null)"
  rc=$?
  assert_eq "--list-inputs exits 0" 0 "$rc"
  if has_line "$out" scripts/update.test.sh && has_line "$out" .github/workflows/lint.yml; then
    echo "ok   - --list-inputs prints the input list, one path per line"
  else
    echo "FAIL - --list-inputs printed [$out]"
    FAIL=1
  fi
  assert_eq "--list-inputs writes no answer" "" "$(printf '%s\n' "$out" | grep '^macos=')"
}

# ---------------------------------------------------------------------------
# 5. The verdict
# ---------------------------------------------------------------------------

# The `needs` context `Lint` sees: the gate's result and outputs (a JSON
# object), then `lint-linux`'s and `lint-macos`'s results.
needs() {
  printf '{"changes":{"result":"%s","outputs":%s},"lint-linux":{"result":"%s","outputs":{}},"lint-macos":{"result":"%s","outputs":{}}}' \
    "$1" "$2" "$3" "$4"
}
SAID_FALSE='{"macos":"false"}'
SAID_TRUE='{"macos":"true"}'

# Run `--verdict` of the gate at $1 with NEEDS=$2. Sets V_RC, V_SUMMARY and
# V_ERR.
run_verdict() {
  local d; d="$(scratch)"
  NEEDS="$2" GITHUB_STEP_SUMMARY="$d/summary" "$BASH" "$1" --verdict >"$d/stdout" 2>"$d/stderr"
  V_RC=$?
  V_SUMMARY="$(cat "$d/summary" 2>/dev/null)"
  V_ERR="$(cat "$d/stderr")"
}
# Succeeds when the verdict of the gate at $1 on NEEDS=$3 exits $2.
verdict_is() {
  run_verdict "$1" "$3"
  want "the verdict on $3" "$2" "$V_RC"
}

case_v_both_succeed()       { verdict_is "$1" 0 "$(needs success "$SAID_TRUE" success success)"; }
case_v_gate_skipped_macos() { verdict_is "$1" 0 "$(needs success "$SAID_FALSE" success skipped)"; }
case_v_failed_gate_ran_all() { verdict_is "$1" 0 "$(needs failure '{}' success success)"; }
test_5_verdict_passes() {
  verify "verdict: Linux and macOS success pass" case_v_both_succeed \
    "a macOS success is not a pass" '    success)
' '    success-never)
'
  verify "verdict: Linux success, macOS skipped by a gate that succeeded with false, passes" case_v_gate_skipped_macos \
    "no skip is accepted" '      if gate_skipped_it; then' '      if false; then'
  verify "verdict: Linux and macOS success after a failed gate pass" case_v_failed_gate_ran_all \
    "a failed gate fails the verdict" '  [ "$linux" = success ] || ok=0' '  [ "$linux" = success ] && [ "$result" = success ] || ok=0'
}

case_v_skip_empty_answer() {
  verdict_is "$1" 1 "$(needs success '{}' success skipped)" &&
    verdict_is "$1" 1 "$(needs success '{"macos":""}' success skipped)" &&
    verdict_is "$1" 1 '{"changes":{"result":"success"},"lint-linux":{"result":"success"},"lint-macos":{"result":"skipped"}}'
}
case_v_skip_true()          { verdict_is "$1" 1 "$(needs success "$SAID_TRUE" success skipped)"; }
case_v_skip_failed_gate()   { verdict_is "$1" 1 "$(needs failure "$SAID_FALSE" success skipped)"; }
case_v_skip_not_the_string() {
  verdict_is "$1" 1 "$(needs success '{"macos":false}' success skipped)" &&
    verdict_is "$1" 1 "$(needs success '{"macos":"False"}' success skipped)" &&
    verdict_is "$1" 1 "$(needs success '{"macos":"false\n"}' success skipped)"
}
case_v_macos_cancelled()    { verdict_is "$1" 1 "$(needs success "$SAID_TRUE" success cancelled)"; }
case_v_macos_failed()       { verdict_is "$1" 1 "$(needs success "$SAID_TRUE" success failure)" && verdict_is "$1" 1 "$(needs success "$SAID_TRUE" success '')"; }
case_v_linux_failed()       { verdict_is "$1" 1 "$(needs success "$SAID_TRUE" failure success)"; }
case_v_linux_skipped()      { verdict_is "$1" 1 "$(needs success "$SAID_FALSE" skipped skipped)" && verdict_is "$1" 1 "$(needs success "$SAID_TRUE" skipped success)"; }
case_v_wrong_jobs() {
  verdict_is "$1" 1 '{"changes":{"result":"success","outputs":{"macos":"true"}},"lint-linux":{"result":"success"},"lint-macos":{"result":"success"},"lint-extra":{"result":"failure"}}' &&
    want_in "the failure names the jobs it must need" "$V_ERR" "must need exactly: changes lint-linux lint-macos" &&
    verdict_is "$1" 1 '{"changes":{"result":"success","outputs":{"macos":"true"}},"lint-linux":{"result":"success"}}' &&
    want_in "a missing job fails for the same reason" "$V_ERR" "must need exactly"
}
case_v_not_one_object() {
  local needs
  for needs in '' 'not json' '[]' 'null' "$(needs success "$SAID_TRUE" success success) {}"; do
    verdict_is "$1" 1 "$needs" || return 1
    want_in "the failure says why" "$V_ERR" "NEEDS is not one JSON object" || return 1
  done
  verdict_is "$1" 1 '{"changes":{"result":"success","outputs":{}},"lint-linux":"success","lint-macos":{"result":"success"}}'
}
# Without jq nothing can be read, so nothing passes.
case_v_no_jq() {
  local d rc; d="$(scratch)"
  mkdir "$d/empty-path"
  NEEDS="$(needs success "$SAID_TRUE" success success)" PATH="$d/empty-path" \
    "$BASH" "$1" --verdict >/dev/null 2>"$d/stderr"
  rc=$?
  want "no jq" 1 "$rc" && want_in "the failure says why" "$(cat "$d/stderr")" "jq is not installed"
}
test_5_verdict_fails() {
  verify "verdict: macOS skipped with no answer fails" case_v_skip_empty_answer \
    "only a true answer keeps a skip out" '.changes.outputs.macos == "false"' '.changes.outputs.macos != "true"'
  verify "verdict: macOS skipped although the gate answered true fails" case_v_skip_true \
    "any skip is accepted" '      if gate_skipped_it; then' '      if true; then'
  verify "verdict: macOS skipped after a failed gate that answered false fails" case_v_skip_failed_gate \
    "the gate's result is not read" '.changes.result == "success" and ' ''
  verify "verdict: only the string false skips" case_v_skip_not_the_string \
    "any false-looking answer skips" '.changes.outputs.macos == "false"' '(.changes.outputs.macos | tostring | ascii_downcase | startswith("false"))'
  verify "verdict: macOS cancelled fails" case_v_macos_cancelled \
    "a cancellation passes" '    success)
' '    success|cancelled)
'
  verify "verdict: macOS failed, or with no result, fails" case_v_macos_failed \
    "a failure passes" '    success)
' '    success|failure|"")
'
  verify "verdict: Linux failed fails" case_v_linux_failed \
    "the Linux result is not read" '  [ "$linux" = success ] || ok=0' '  :'
  verify "verdict: Linux skipped fails" case_v_linux_skipped \
    "a Linux skip passes" '  [ "$linux" = success ] || ok=0' '  case "$linux" in success|skipped) ;; *) ok=0 ;; esac'
  verify "verdict: a fourth job in NEEDS, or one of the three missing, fails" case_v_wrong_jobs \
    "the job list is not checked" '  if ! needs_jq -e --arg want' '  if false && needs_jq -e --arg want'
  verify "verdict: a NEEDS that is not one JSON object fails" case_v_not_one_object \
    "the shape is not checked" "  needs_jq -e -s 'length == 1" "  true || needs_jq -e -s 'length == 1"
  verify "verdict: no jq fails" case_v_no_jq \
    "jq is not looked for" '  command -v jq >/dev/null 2>&1 || fail' '  true || fail'
}

test_5_verdict_names_each_job() {
  run_verdict "$SCRIPT" "$(needs success "$SAID_FALSE" success skipped)"
  assert_eq "verdict: a passing run exits 0" 0 "$V_RC"
  if has_line "$V_SUMMARY" "### Lint: pass" &&
     has_line "$V_SUMMARY" "- changes (the gate): success – it answered \`false\`" &&
     has_line "$V_SUMMARY" "- lint-linux: success" &&
     has_line "$V_SUMMARY" "- lint-macos: skipped – the gate succeeded and answered \`false\`, so the gate skipped it"; then
    echo "ok   - verdict: the summary leads with the decision and names each job"
  else
    echo "FAIL - verdict: the summary of a pass is [$V_SUMMARY]"
    FAIL=1
  fi
  run_verdict "$SCRIPT" "$(needs failure '{}' success skipped)"
  assert_eq "verdict: a failing run exits 1" 1 "$V_RC"
  if has_line "$V_SUMMARY" "### Lint: fail" &&
     has_line "$V_SUMMARY" "- changes (the gate): failure – it answered nothing" &&
     has_line "$V_SUMMARY" "- lint-macos: skipped – only the gate's \`false\`, from a gate that succeeded, may skip it"; then
    echo "ok   - verdict: the summary of a failure names the job that failed it"
  else
    echo "FAIL - verdict: the summary of a failure is [$V_SUMMARY]"
    FAIL=1
  fi
  case "$V_ERR" in
    *"::error::Lint fails"*) echo "ok   - verdict: a failure is an ::error::" ;;
    *) echo "FAIL - verdict: a failure wrote [$V_ERR]"; FAIL=1 ;;
  esac
}

# ---------------------------------------------------------------------------
# Workflow readers
# ---------------------------------------------------------------------------
#
# They take a workflow as this repo writes them: two-space indentation, one
# key per line, each step a `      - ` item. A workflow written another way
# gives them nothing to match, and every pin on it fails rather than passes.

# FILE's code lines, with trailing whitespace stripped.
wf_code() { code_lines "$1" | sed 's/[[:space:]]*$//'; }

# The non-blank lines on stdin below the line exactly HEAD, up to the next
# non-blank line indented no deeper than HEAD.
under() {
  awk -v head="$1" '
    BEGIN { match(head, /^ */); depth = RLENGTH }
    !NF { next }
    inside { match($0, /^ */); if (RLENGTH <= depth) inside = 0 }
    $0 == head { inside = 1; next }
    inside { print }
  '
}

# The lines of top-level key KEY in workflow FILE, such as `on`.
top_lines() { wf_code "$1" | under "$2:"; }

# The lines of job JOB in workflow FILE.
job_lines() { wf_code "$1" | under "jobs:" | under "  $2:"; }

# The job-level key lines of job JOB in workflow FILE.
job_keys() { job_lines "$1" "$2" | grep -E '^    [^[:space:]]'; }

# The job IDs of workflow FILE, one per line.
job_ids() {
  wf_code "$1" | under "jobs:" | grep -E '^  [^[:space:]]' | sed -E 's/^  ([^:]*):.*$/\1/'
}

# The lines of the first step in job JOB of workflow FILE that holds the key
# line WANT, such as `id: decide` — or, when the fourth argument is `prefix`,
# a key line that starts with WANT. The step's first line is printed with its
# `- ` turned into two spaces, so each of its keys reads at the same
# indentation whichever comes first.
step_lines() {
  job_lines "$1" "$2" | awk -v want="$3" -v prefix="${4:-}" '
    function flush() {
      if (open && hit && !done) { printf "%s", block; done = 1 }
      open = 0; block = ""
    }
    /^    [^[:space:]]/ { flush(); insteps = ($0 == "    steps:"); next }
    !insteps { next }
    /^      - / { flush(); open = 1; hit = 0; $0 = "        " substr($0, 9) }
    open {
      block = block $0 "\n"
      if ($0 == "        " want || (prefix == "prefix" && index($0, "        " want) == 1)) hit = 1
    }
    END { flush() }
  '
}

# The first line of each step in job JOB of workflow FILE that lacks the key
# line WANT, then a last line `steps=<how many steps the job has>`.
steps_lacking() {
  job_lines "$1" "$2" | awk -v want="$3" '
    function flush() { if (open && !hit) print first; open = 0 }
    /^    [^[:space:]]/ { flush(); insteps = ($0 == "    steps:"); next }
    !insteps { next }
    /^      - / { flush(); n++; open = 1; hit = 0; first = $0; $0 = "        " substr($0, 9) }
    open && $0 == ("        " want) { hit = 1 }
    END { flush(); print "steps=" (n + 0) }
  '
}

# ---------------------------------------------------------------------------
# 6. The drift check
# ---------------------------------------------------------------------------

# Every file under ROOT/scripts, one repo-relative path per line: the index
# that `names_in` matches bare file names against. Symlinks are followed, so
# a file reached through one is indexed under the path that reaches it, and
# the drift check names that path rather than missing the file.
script_index() { ( cd "$1" && find -L scripts -type f ) 2>/dev/null; }

# The three `lint-macos` steps that exist to check bash 3.2 compatibility.
# Their inputs are fixed, recorded by `gather_inputs` below, and the scripts
# they run are not roots: the two gates' harnesses name scripts and read
# workflows as data for their own drift and wiring checks.
BASH32_CHECKS='scripts/flake-bash32.test.sh scripts/ci/swift-suite-needed.test.sh scripts/ci/lint-macos-needed.test.sh'
is_bash32_check() {
  case " $BASH32_CHECKS " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# The repository path of FILE, an existing file under ROOT, with every `.`,
# `..` and empty segment resolved: the spelling a diff gives it, and so the
# only one the gate can match. Prints nothing, and fails, for a file that
# resolves outside ROOT.
repo_path() {
  local real dir rel
  real="$(cd "$1" && pwd -P)" || return 1
  dir="$(cd "$(dirname "$2")" 2>/dev/null && pwd -P)" || return 1
  case "$dir" in
    "$real"|"$real"/*) ;;
    *) return 1 ;;
  esac
  rel="${dir#"$real"}"
  rel="${rel#/}"
  printf '%s\n' "${rel:+$rel/}$(basename "$2")"
}

# PATH, the spelling of an existing file under ROOT, as the drift check
# records it. A path that is, or passes through, a symlink stays as spelled,
# so the check names it: resolving its `..` first could land on a listed path
# that is not the file read, since the kernel takes `link/..` to the parent
# of the link's target. Any other path is recorded with its `.`, `..` and
# empty segments resolved, the spelling a diff gives it.
as_recorded() {
  if through_link "$1" "$2"; then
    printf '%s\n' "$2"
  else
    case "$2" in
      ./*|../*|*/./*|*/../*|*//*) repo_path "$1" "$1/$2" ;;
      *) printf '%s\n' "$2" ;;
    esac
  fi
}

# The scripts named on the lines read from stdin: a full `scripts/…` path that
# exists under ROOT, recorded by `as_recorded`, or the bare file name — ending
# in `.sh` or `.py`, or `swift-safe` — of a file under ROOT/scripts (INDEX
# lists them, one repo-relative path per line). A file loaded with `source` or
# `.` is named on the line that loads it, so it counts the same way.
names_in() {
  local root="$1" index="$2" text tok
  text="$(cat)"
  {
    printf '%s\n' "$text" | grep -oE 'scripts/[A-Za-z0-9_./-]+' | sort -u | while IFS= read -r tok; do
      while [ "${tok%.}" != "$tok" ]; do tok="${tok%.}"; done
      [ -f "$root/$tok" ] || continue
      as_recorded "$root" "$tok"
    done
    printf '%s\n' "$text" | grep -oE '[A-Za-z0-9_.-]+\.(sh|py)|swift-safe' | sort -u |
      awk -F/ 'NR == FNR { want[$0] = 1; next } $NF in want' - "$index"
  } | sort -u
}

# Append `<path><TAB><origin>` to FOUND unless PATH is already there. Succeeds
# only when it was new. One `awk` over the file rather than `cut | grep -q`:
# under `pipefail`, `grep -q` exiting early can SIGPIPE the writer and turn a
# match into a miss.
record_found() {
  if awk -F'\t' -v p="$2" '$1 == p { seen = 1 } END { exit !seen }' "$1"; then
    return 1
  fi
  printf '%s\t%s\n' "$2" "$3" >> "$1"
}

# The code lines of the `lint-macos` job in the tree at ROOT.
macos_job_code() { job_lines "$1/.github/workflows/lint.yml" lint-macos; }

# The roots: every script the `lint-macos` job's code lines name, but the
# three bash 3.2 checks.
macos_roots() {
  local root="$1" index="$2" path
  macos_job_code "$root" | names_in "$root" "$index" | while IFS= read -r path; do
    is_bash32_check "$path" || printf '%s\n' "$path"
  done
}

# The repository files that the code lines of harness HARNESS, a path relative
# to ROOT, name through the variable that holds the repository root — VAR,
# `REPO_ROOT` unless given — or through its own directory, `HERE` (`$HERE/../…`
# included), one path per line, recorded by `as_recorded`. Each variable may be
# braced and may be quoted on its own: `$HERE/…`, `${HERE}/…`, `"$HERE"/…`,
# `"${HERE}"/…`.
# Only a harness is read this way: a library's `$repo_root/…` names a file
# under whatever root its caller passes, and in a harness that root is a
# fixture.
path_literals_in() {
  local root="$1" harness="$2" var="${3:-REPO_ROOT}" tok rest path
  code_lines "$root/$harness" |
    grep -oE "\\\$($var|\\{$var\\}|HERE|\\{HERE\\})\"?/\"?[A-Za-z0-9_./-]+" | sort -u |
    while IFS= read -r tok; do
      tok="${tok//\"/}"
      while [ "${tok%.}" != "$tok" ]; do tok="${tok%.}"; done
      rest="${tok#*/}"
      case "$tok" in
        '$HERE/'*|'${HERE}/'*) path="$(dirname "$harness")/$rest" ;;
        *) path="$rest" ;;
      esac
      [ -f "$root/$path" ] || continue
      as_recorded "$root" "$path"
    done | sort -u
}

# The entries of `flake-bash32.test.sh`'s MACOS_SCRIPTS array in the tree at
# ROOT, as repository paths. Read from the harness itself, so the two lists
# cannot drift apart.
macos_scripts_of() {
  awk '
    /^MACOS_SCRIPTS=\(/ { inside = 1; next }
    inside && /^\)/ { exit }
    inside { sub(/#.*/, ""); for (i = 1; i <= NF; i++) print "scripts/" $i }
  ' "$1/scripts/flake-bash32.test.sh" 2>/dev/null
}

# One `<path><TAB><where it was found>` line per input of the `lint-macos`
# job in the tree at ROOT.
#
# The roots, then every script they name, and every script those name, to a
# fixpoint: the Swift suite gate's rule. Then the files the roots name through
# `$REPO_ROOT/…` or `$HERE/…`, which are recorded and not followed; then the
# bash 3.2 checks' fixed inputs, the files flake-bash32 names through its own
# `$ROOT/…` or `$HERE/…`, and the workflow.
gather_inputs() {
  local root="$1" work index path file
  work="$(scratch)"
  index="$work/index"
  script_index "$root" > "$index"
  : > "$work/found"
  : > "$work/next"

  macos_roots "$root" "$index" > "$work/roots"
  while IFS= read -r path; do
    record_found "$work/found" "$path" "run by a lint-macos step" && echo "$path" >> "$work/next"
  done < "$work/roots"

  while [ -s "$work/next" ]; do
    mv "$work/next" "$work/now"
    : > "$work/next"
    while IFS= read -r file; do
      code_lines "$root/$file" | names_in "$root" "$index" |
        while IFS= read -r path; do
          record_found "$work/found" "$path" "named by $file" && echo "$path" >> "$work/next"
        done
    done < "$work/now"
  done

  while IFS= read -r file; do
    path_literals_in "$root" "$file" | while IFS= read -r path; do
      record_found "$work/found" "$path" "read as text by $file"
    done
  done < "$work/roots"

  for path in scripts/flake-bash32.test.sh .github/workflows/flake-fixer.yml; do
    record_found "$work/found" "$path" "checked by the flake fixer's bash 3.2 step"
  done
  macos_scripts_of "$root" | while IFS= read -r path; do
    record_found "$work/found" "$path" "in flake-bash32.test.sh's MACOS_SCRIPTS"
  done
  path_literals_in "$root" scripts/flake-bash32.test.sh ROOT | while IFS= read -r path; do
    record_found "$work/found" "$path" "read or run by scripts/flake-bash32.test.sh"
  done
  for path in scripts/ci/swift-suite-needed.sh scripts/ci/swift-suite-needed.test.sh; do
    record_found "$work/found" "$path" "checked by the Swift suite gate's bash 3.2 step"
  done
  for path in scripts/ci/lint-macos-needed.sh scripts/ci/lint-macos-needed.test.sh; do
    record_found "$work/found" "$path" "checked by the Lint gate's bash 3.2 step"
  done
  record_found "$work/found" .github/workflows/lint.yml "the workflow that defines lint-macos"
  cat "$work/found"
}

# THE DRIFT CHECK on the tree at ROOT, against the input list in LIST, one
# path per line. Prints what it finds wrong, and fails when anything is.
drift_check() {
  local root="$1" list="$2" bad=0 index gathered missing linked unreadable
  if [ -z "$(macos_job_code "$root")" ]; then
    echo "found no lint-macos job in .github/workflows/lint.yml to read, so nothing would be gathered"
    return 1
  fi
  index="$(scratch)/index"
  script_index "$root" > "$index"
  if [ -z "$(macos_roots "$root" "$index")" ]; then
    echo "the lint-macos job names no self-test, so nothing would be gathered"
    bad=1
  fi
  if [ -z "$(macos_scripts_of "$root")" ]; then
    echo "found no MACOS_SCRIPTS array in scripts/flake-bash32.test.sh to read"
    bad=1
  fi
  gathered="$(gather_inputs "$root")"
  missing="$(printf '%s\n' "$gathered" | while IFS="$TAB" read -r path origin; do
    [ -n "$path" ] || continue
    grep -qxF -- "$path" "$list" || printf '  %s (%s)\n' "$path" "$origin"
  done)"
  if [ -n "$missing" ]; then
    echo "the macOS self-tests read files the gate does not list, so a PR changing only one of them would skip them:"
    printf '%s\n' "$missing"
    echo "Add each to INPUTS in scripts/ci/lint-macos-needed.sh."
    bad=1
  fi
  linked="$(printf '%s\n' "$gathered" | while IFS="$TAB" read -r path origin; do
    [ -n "$path" ] || continue
    through_link "$root" "$path" && printf '  %s (%s)\n' "$path" "$origin"
  done)"
  if [ -n "$linked" ]; then
    echo "the macOS self-tests read paths that are, or pass through, a symlink. A diff names the file a link leads to, never the link, so a PR changing only that file would skip them:"
    printf '%s\n' "$linked"
    echo "Name each file by its own path, with no symlink in it."
    bad=1
  fi
  unreadable="$(printf '%s\n' "$gathered" | while IFS="$TAB" read -r path origin; do
    [ -n "$path" ] || continue
    [ -r "$root/$path" ] || printf '  %s (%s)\n' "$path" "$origin"
  done)"
  if [ -n "$unreadable" ]; then
    echo "the drift check cannot read these files, so what they name goes unfollowed:"
    printf '%s\n' "$unreadable"
    echo "Make each readable."
    bad=1
  fi
  return "$bad"
}

# Succeeds when PATH, relative to ROOT, is a symlink or passes through one.
# Each leading part is tested on its own, so a link anywhere in the path counts.
through_link() {
  local root="$1" rest="$2" part=""
  while [ -n "$rest" ]; do
    part="${part:+$part/}${rest%%/*}"
    [ -L "$root/$part" ] && return 0
    case "$rest" in
      */*) rest="${rest#*/}" ;;
      *) rest="" ;;
    esac
  done
  return 1
}

# The input list, in a file. Fails the run when it is empty, since every check
# against it would then pass by checking nothing.
input_list() {
  local f; f="$(scratch)/inputs"
  "$BASH" "$SCRIPT" --list-inputs > "$f" 2>/dev/null
  if [ ! -s "$f" ]; then
    echo "FAIL - --list-inputs printed no list to check against" >&2
    return 1
  fi
  echo "$f"
}

# THE CHECK ITSELF, on this checkout.
test_6_drift_check_on_this_checkout() {
  local list out path origin
  list="$(input_list)" || { FAIL=1; return; }
  echo "     the macOS self-tests read:"
  gather_inputs "$REPO_ROOT" | while IFS="$TAB" read -r path origin; do
    echo "       $path ($origin)"
  done
  if out="$(drift_check "$REPO_ROOT" "$list")"; then
    echo "ok   - every file the macOS self-tests read is on the gate's input list"
  else
    echo "FAIL - the drift check failed on this checkout:"
    printf '%s\n' "$out" | sed 's/^/       /'
    FAIL=1
  fi
}

# On this checkout the gathering finds exactly the list. A broken gatherer that
# found nothing would pass the drift check, and this case does not let it.
test_6_gathers_exactly_the_input_list() {
  local list gathered listed
  list="$(input_list)" || { FAIL=1; return; }
  gathered="$(gather_inputs "$REPO_ROOT" | cut -f1 | sort)"
  listed="$(sort "$list")"
  if [ "$gathered" = "$listed" ]; then
    echo "ok   - on this checkout the drift check gathers exactly the input list ($(printf '%s\n' "$listed" | grep -c .) paths)"
  else
    echo "FAIL - the drift check's gathering and the input list differ (< gathered only, > listed only):"
    diff <(printf '%s\n' "$gathered") <(printf '%s\n' "$listed") | grep '^[<>]' | sed 's/^/       /'
    FAIL=1
  fi
}

# A copy of the parts of this checkout the drift check reads: `scripts/`,
# `.github/workflows/` and every other file on the input list. Echoes its path.
mkcopy() {
  local d path
  d="$(scratch)"
  mkdir -p "$d/.github"
  cp -R "$REPO_ROOT/scripts" "$d/scripts"
  cp -R "$WORKFLOWS" "$d/.github/workflows"
  "$BASH" "$SCRIPT" --list-inputs 2>/dev/null | while IFS= read -r path; do
    if [ -f "$REPO_ROOT/$path" ] && [ ! -f "$d/$path" ]; then
      mkdir -p "$(dirname "$d/$path")"
      cp "$REPO_ROOT/$path" "$d/$path"
    fi
  done
  echo "$d"
}

# drift_case LABEL WANT EDIT ARG...: on a fresh copy of the tree, run EDIT ROOT
# ARG..., then the drift check, which must pass (WANT `pass`) or fail and
# name the text TOLD in its account (WANT `fail:TOLD`).
drift_case() {
  local label="$1" want="$2" edit="$3" copy out rc
  shift 3
  copy="$(scratch)"
  cp -R "$DRIFT_BASE/." "$copy/"
  "$edit" "$copy" "$@"
  out="$(drift_check "$copy" "$DRIFT_LIST")"
  rc=$?
  case "$want" in
    pass)
      if [ "$rc" -eq 0 ]; then
        echo "ok   - drift: $label"
      else
        echo "FAIL - drift: $label, but the check failed:"
        printf '%s\n' "$out" | sed 's/^/       /'
        FAIL=1
      fi ;;
    fail:*)
      if [ "$rc" -ne 0 ] && contains "$out" "${want#fail:}"; then
        echo "ok   - drift: $label"
      else
        echo "FAIL - drift: $label, but the check said [rc=$rc] [$out]"
        FAIL=1
      fi ;;
  esac
}

edit_nothing() { :; }

# Append LINE to FILE in the tree at ROOT, and make each further path a file.
edit_append() {
  local root="$1" file="$2" line="$3" made
  shift 3
  printf '\n%s\n' "$line" >> "$root/$file"
  for made in "$@"; do
    mkdir -p "$(dirname "$root/$made")"
    echo "true" > "$root/$made"
  done
}
edit_macos_scripts() {
  perl -0777 -i -pe 's/^MACOS_SCRIPTS=\(\n/MACOS_SCRIPTS=(\n  drift-probe-mac.sh\n/m' "$1/scripts/flake-bash32.test.sh"
}
# In the tree at ROOT, make LINK a symlink holding TARGET, append LINE to
# update.test.sh, and make each further path a file, or a directory when it
# ends in `/`.
edit_link() {
  local root="$1" link="$2" target="$3" line="$4" made
  shift 4
  for made in "$@"; do
    case "$made" in
      */) mkdir -p "$root/$made" ;;
      *) mkdir -p "$(dirname "$root/$made")"; echo "true" > "$root/$made" ;;
    esac
  done
  ln -s "$target" "$root/$link"
  printf '\n%s\n' "$line" >> "$root/scripts/update.test.sh"
}
# Make PATH in the tree at ROOT unreadable.
edit_seal() { chmod 000 "$1/$2"; }

DRIFT_BASE=""
DRIFT_LIST=""
test_6_drift_check_mutations() {
  local form n
  DRIFT_LIST="$(input_list)" || { FAIL=1; return; }
  DRIFT_BASE="$(mkcopy)"
  drift_case "an unchanged copy of this checkout passes" pass edit_nothing
  drift_case "a harness that runs a new script fails, naming it" fail:scripts/drift-probe-new.sh \
    edit_append scripts/update.test.sh 'bash "$HERE/drift-probe-new.sh"' scripts/drift-probe-new.sh
  drift_case "a script a harness runs that loads a new library fails, naming it" fail:scripts/drift-probe-lib.sh \
    edit_append scripts/update.sh 'source "$SCRIPT_DIR/drift-probe-lib.sh"' scripts/drift-probe-lib.sh
  drift_case "a script that restart.sh names fails, naming it: every gathered script's names are followed" \
    fail:scripts/drift-probe-restart.sh \
    edit_append scripts/restart.sh 'bash "$SCRIPT_DIR/drift-probe-restart.sh"' scripts/drift-probe-restart.sh
  drift_case "a harness that runs a script through scripts/../ fails, naming its plain path" \
    "fail:  docs/drift-probe-dots.sh (" \
    edit_append scripts/update.test.sh 'bash scripts/../docs/drift-probe-dots.sh' docs/drift-probe-dots.sh
  drift_case "a script that remote-verify.sh names fails, naming it, although the fence harness stubs it" \
    fail:scripts/drift_probe_remote.py \
    edit_append scripts/remote-verify.sh 'python3 "$SCRIPT_DIR/drift_probe_remote.py"' scripts/drift_probe_remote.py
  drift_case "a harness that reads a new file through \$REPO_ROOT/ fails, naming it" fail:docs/drift-probe.md \
    edit_append scripts/update.test.sh 'cat "$REPO_ROOT/docs/drift-probe.md"' docs/drift-probe.md
  drift_case "a harness that reads a new file through \$HERE/../ fails, naming it" fail:docs/drift-probe-here.md \
    edit_append scripts/test.test.sh 'cat "$HERE/../docs/drift-probe-here.md"' docs/drift-probe-here.md
  n=0
  for form in '"$REPO_ROOT"/' '"${REPO_ROOT}"/' '"$HERE"/../' '"${HERE}"/../'; do
    n=$((n + 1))
    drift_case "a harness that reads a new file through $form fails, naming it" "fail:docs/drift-probe-q$n.md" \
      edit_append scripts/update.test.sh "cat ${form}docs/drift-probe-q$n.md" "docs/drift-probe-q$n.md"
  done
  drift_case "a new entry in flake-bash32's MACOS_SCRIPTS fails, naming it" fail:scripts/drift-probe-mac.sh \
    edit_macos_scripts
  drift_case "flake-bash32 reading a second workflow through its \$ROOT/ fails, naming it" \
    fail:.github/workflows/test.yml \
    edit_append scripts/flake-bash32.test.sh 'grep -c run: "$ROOT/.github/workflows/test.yml"'
  drift_case "flake-bash32 running a new helper through its \$HERE/ fails, naming it" fail:scripts/drift-probe-32.sh \
    edit_append scripts/flake-bash32.test.sh '"$BASH32" "$HERE/drift-probe-32.sh"' scripts/drift-probe-32.sh
  drift_case "a script named only in a comment passes" pass \
    edit_append scripts/update.test.sh '# bash "$HERE/drift-probe-comment.sh"' scripts/drift-probe-comment.sh
  drift_case "a library that names a file through \$REPO_ROOT/ passes: only harnesses are read for paths" pass \
    edit_append scripts/update.sh 'cat "$REPO_ROOT/docs/drift-probe-lib.md"' docs/drift-probe-lib.md

  # A path through a symlink fails even on the list: a diff names the file
  # the link leads to, so the gate would never match it.
  # A link is found in the path as spelled, before its `..` is resolved: the
  # kernel takes `link/..` to the parent of the link's target, not of the link.
  local full="$DRIFT_LIST" linked
  local told="a symlink. A diff names the file a link leads to, never the link, so a PR changing only that file would skip them:"
  linked="$(scratch)/inputs"
  { cat "$full"; printf '%s\n' scripts/drift-probe-link.sh scripts/drift-probe-dir/drift-probe-sub.sh \
      scripts/drift-probe-dir/drift-probe-bare.sh scripts/drift-probe-alias/../update.sh; } > "$linked"
  DRIFT_LIST="$linked"
  drift_case "a script that is a symlink fails, naming it, although it is listed" \
    "fail:$told
  scripts/drift-probe-link.sh (named by scripts/update.test.sh)" \
    edit_link scripts/drift-probe-link.sh ../docs/drift-probe-link.sh 'bash scripts/drift-probe-link.sh' \
    docs/drift-probe-link.sh
  drift_case "a script under a symlinked directory fails, naming it, although it is listed" \
    "fail:$told
  scripts/drift-probe-dir/drift-probe-sub.sh (named by scripts/update.test.sh)" \
    edit_link scripts/drift-probe-dir ../docs 'bash scripts/drift-probe-dir/drift-probe-sub.sh' docs/drift-probe-sub.sh
  drift_case "a script named by its bare name under a symlinked directory fails, naming it, although it is listed" \
    "fail:$told
  scripts/drift-probe-dir/drift-probe-bare.sh (named by scripts/update.test.sh)" \
    edit_link scripts/drift-probe-dir ../docs 'bash "$TOOLS/drift-probe-dir/drift-probe-bare.sh"' docs/drift-probe-bare.sh
  drift_case "a script run through a symlink and .. fails, naming the path as written, although it is listed" \
    "fail:$told
  scripts/drift-probe-alias/../update.sh (named by scripts/update.test.sh)" \
    edit_link scripts/drift-probe-alias ../docs/drift-probe-sub 'bash scripts/drift-probe-alias/../update.sh' \
    docs/drift-probe-sub/ docs/update.sh
  drift_case "a file a harness reads through \$HERE, a symlink and .. fails, naming the path as written" \
    "fail:$told
  scripts/drift-probe-alias/../update.sh (read as text by scripts/update.test.sh)" \
    edit_link scripts/drift-probe-alias ../docs/drift-probe-sub 'cat "$HERE/drift-probe-alias/../update.sh"' \
    docs/drift-probe-sub/ docs/update.sh
  DRIFT_LIST="$full"

  # A file the drift check cannot read names nothing it can follow.
  if [ "$(id -u)" = 0 ]; then
    echo "skip - drift: a gathered file that cannot be read fails: running as root, which mode 000 does not stop"
  else
    drift_case "a gathered file that cannot be read fails, naming it" \
      "fail:the drift check cannot read these files, so what they name goes unfollowed:
  scripts/update-release-lib.sh (" \
      edit_seal scripts/update-release-lib.sh
  fi
}

# ---------------------------------------------------------------------------
# 7. The wiring, on this checkout
# ---------------------------------------------------------------------------

# Each pin takes a workflow file and succeeds when the lines it guards are
# there as written.

pin_macos_job() {
  local keys; keys="$(job_keys "$1" lint-macos)"
  want_line "lint-macos waits for the gate" "$keys" "    needs: changes" &&
    want_line "lint-macos skips only on the gate's explicit false, and still runs after a failed gate" "$keys" \
      "    if: \${{ !cancelled() && needs.changes.outputs.macos != 'false' }}"
}
pin_verdict_job() {
  local keys; keys="$(job_keys "$1" lint)"
  want_line "the verdict job is named Lint" "$keys" "    name: Lint" &&
    want_line "the verdict job needs exactly the gate and both parts" "$keys" "    needs: [changes, lint-linux, lint-macos]" &&
    want_line "the verdict job runs whatever happened before it" "$keys" "    if: \${{ always() }}"
}
pin_verdict_steps() {
  local lacking steps
  lacking="$(steps_lacking "$1" lint 'if: ${{ always() }}')"
  steps="$(printf '%s\n' "$lacking" | sed -n 's/^steps=//p')"
  [ "${steps:-0}" -ge 2 ] || { echo "found ${steps:-no} steps in the verdict job"; return 1; }
  want_empty "verdict steps without if: \${{ always() }}" "$(printf '%s\n' "$lacking" | grep -v '^steps=')"
}
pin_verdict_command() {
  local step; step="$(step_lines "$1" lint 'run: bash scripts/ci/lint-macos-needed.sh --verdict')"
  want_line "a verdict step runs --verdict" "$step" "        run: bash scripts/ci/lint-macos-needed.sh --verdict" &&
    want_line "the verdict step reads the whole needs context" "$step" "          NEEDS: \${{ toJSON(needs) }}"
}
pin_gate_output() {
  want "the gate's outputs" "      macos: \${{ steps.decide.outputs.macos }}" \
    "$(job_lines "$1" changes | under '    outputs:')"
}
pin_decide_step() {
  local step; step="$(step_lines "$1" changes 'id: decide')"
  want_line "the decide step runs the gate in its default mode" "$step" "        run: bash scripts/ci/lint-macos-needed.sh" &&
    want_empty "no expression in the decide step's run:" "$(printf '%s\n' "$step" | grep -E '^        run:.*\$\{\{')" &&
    want_line "EVENT_NAME" "$step" "          EVENT_NAME: \${{ github.event_name }}" &&
    want_line "BASE_REF" "$step" "          BASE_REF: \${{ github.base_ref }}" &&
    want_line "PUSH_BEFORE" "$step" "          PUSH_BEFORE: \${{ github.event.before }}" &&
    want_line "PUSH_AFTER" "$step" "          PUSH_AFTER: \${{ github.sha }}" &&
    want_line "PUSH_FORCED" "$step" "          PUSH_FORCED: \${{ github.event.forced }}"
}
pin_gate_checkout() {
  want_line "the gate's checkout keeps full history" \
    "$(step_lines "$1" changes 'uses: actions/checkout@' prefix)" "          fetch-depth: 0"
}
pin_triggers() {
  local on
  on="$(top_lines "$1" on)"
  want "the triggers" "  pull_request:
  push:
  schedule:
  workflow_dispatch:" "$(printf '%s\n' "$on" | grep -E '^  [^[:space:]]')" &&
    want_empty "a filter on pull_request" "$(printf '%s\n' "$on" | under '  pull_request:')" &&
    want "the push trigger" "    branches: [main]" "$(printf '%s\n' "$on" | under '  push:')" &&
    want "the schedule" "    - cron: '30 9 * * *'" "$(printf '%s\n' "$on" | under '  schedule:')" &&
    want_empty "a paths: or paths-ignore: filter" "$(wf_code "$1" | grep -E '^[[:space:]]*(paths|paths-ignore):')"
}
pin_concurrency() {
  want "the concurrency" '  group: lint-${{ github.event.pull_request.number || github.run_id }}
  cancel-in-progress: ${{ github.event_name == '"'pull_request'"' }}' "$(top_lines "$1" concurrency)"
}
pin_part_steps() {
  local job lacking
  for job in lint-linux lint-macos; do
    lacking="$(steps_lacking "$1" "$job" 'if: ${{ !cancelled() }}')"
    want "$job's steps without if: \${{ !cancelled() }}, and its step count" "      - uses: actions/checkout@v4" \
      "$(printf '%s\n' "$lacking" | grep -v '^steps=')" || return 1
    [ "$(printf '%s\n' "$lacking" | sed -n 's/^steps=//p')" -ge 2 ] || { echo "$job has no check steps"; return 1; }
  done
}
pin_linux_unconditional() {
  local keys; keys="$(job_keys "$1" lint-linux)"
  [ -n "$keys" ] || { echo "found no lint-linux job"; return 1; }
  want_empty "lint-linux's if: or needs:" "$(printf '%s\n' "$keys" | grep -E '^    (if|needs):')"
}
pin_harness_runs() {
  local run
  for run in "bash scripts/ci/lint-macos-needed.test.sh" "bash scripts/ci/swift-suite-needed.test.sh"; do
    [ -n "$(step_lines "$1" lint-linux "run: $run")" ] || { echo "lint-linux does not run [$run]"; return 1; }
  done
  for run in "/bin/bash scripts/ci/lint-macos-needed.test.sh" "/bin/bash scripts/ci/swift-suite-needed.test.sh" \
             "/bin/bash scripts/flake-bash32.test.sh"; do
    [ -n "$(step_lines "$1" lint-macos "run: $run")" ] || { echo "lint-macos does not run [$run]"; return 1; }
  done
}
# The canary and its harness run in lint-linux, and neither step chooses its
# own SwiftLint: both take SWIFTLINT_IMAGE from the workflow's env, the image
# the SwiftLint step lints with.
pin_canary_runs() {
  local run step
  for run in "bash scripts/check-swiftlint-rules-fire.sh" "bash scripts/check-swiftlint-rules-fire.test.sh"; do
    step="$(step_lines "$1" lint-linux "run: $run")"
    [ -n "$step" ] || { echo "lint-linux does not run [$run]"; return 1; }
    want_empty "a SwiftLint chosen by the step that runs [$run]" "$(printf '%s\n' "$step" | grep 'SWIFTLINT_')" || return 1
  done
}
pin_swiftlint() {
  want_line "SwiftLint runs strict from the pinned image" \
    "$(step_lines "$1" lint-linux 'name: SwiftLint (strict)')" \
    '        run: docker run --rm -v "$PWD:$PWD" -w "$PWD" "$SWIFTLINT_IMAGE" --strict' &&
    want "the image, named by tag and digest" 1 \
      "$(top_lines "$1" env | grep -cE '^  SWIFTLINT_IMAGE: ghcr\.io/realm/swiftlint:[0-9][0-9.]*@sha256:[0-9a-f]{64}$')"
}
pin_timeouts() {
  local job ids
  ids="$(job_ids "$1")"
  [ -n "$ids" ] || { echo "found no jobs"; return 1; }
  for job in $ids; do
    job_keys "$1" "$job" | grep -E '^    timeout-minutes:[[:space:]]*[0-9]+$' >/dev/null ||
      { echo "the $job job has no job-level timeout-minutes"; return 1; }
  done
}
pin_no_continue_on_error() {
  want_empty "continue-on-error in lint.yml" "$(wf_code "$1" | grep -E '^[[:space:]]+(- )?continue-on-error:')"
}

# The drift check's roots are the scripts that `lint-macos`'s steps name, so
# anything that reaches the job another way would be an input it never sees:
# an `env:` such as `BASH_ENV`, a `shell:` or `defaults:` that sources a file,
# a `working-directory:`, a local action, or an argument after the script. So
# the job is held to an allowlist. Its keys are the six below. Its first step
# is the checkout, exactly. Every other step is exactly a `name:`,
# `if: ${{ !cancelled() }}` and one `run: bash scripts/<path>` or
# `run: /bin/bash scripts/<path>`, with nothing after the path. The path is
# written plain: no `.` or `..` segment, no empty one, and no trailing `.`,
# which the drift check drops as a sentence's full stop. A plain path is the
# only spelling the drift check gathers and the gate can match against a diff.
# Prints every job key, stray line and step outside that, and `steps=<n>`
# when there are fewer than two steps.
macos_job_misfits() {
  job_lines "$1" lint-macos | awk -v keys='name needs if runs-on timeout-minutes steps' '
    BEGIN {
      split(keys, k, " ")
      for (i in k) allowed[k[i]] = 1
      checkout = "        uses: actions/checkout@v4\n        with:\n          fetch-depth: 0\n"
    }
    function plain(path) { return path !~ /\/\.\.?(\/|$)/ && path !~ /\/\// && path !~ /\.$/ }
    function misfit() {
      if (n == 1) return block != checkout
      return !(names == 1 && conds == 1 && runs == 1 && others == 0)
    }
    function flush() {
      if (open && misfit()) printf "%s", block
      open = 0
    }
    /^    [^[:space:]]/ {
      flush()
      insteps = ($0 == "    steps:")
      key = substr($0, 5); sub(/:.*/, "", key)
      if (!(key in allowed)) print
      next
    }
    !insteps { print; next }
    /^      - / {
      flush(); n++; open = 1; block = ""; names = conds = runs = others = 0
      $0 = "        " substr($0, 9)
    }
    !open { print; next }
    {
      block = block $0 "\n"
      if ($0 ~ /^        name: /) names++
      else if ($0 == "        if: ${{ !cancelled() }}") conds++
      else if ($0 ~ /^        run: (bash|\/bin\/bash) scripts\/[A-Za-z0-9_.\/-]+$/ && plain($NF)) runs++
      else others++
    }
    END { flush(); if (n < 2) print "steps=" (n + 0) }
  '
}
pin_macos_allowlist() {
  want_empty "lint-macos lines outside its allowlist" "$(macos_job_misfits "$1")"
}
# A top-level `env:` or `defaults:` reaches every step of every job,
# `lint-macos`'s included. So the top-level keys are these, the `env:` holds
# the SwiftLint image alone, and there is no `defaults:`.
pin_workflow_top() {
  want "the workflow's top-level keys" "name:
on:
concurrency:
permissions:
env:
jobs:" "$(wf_code "$1" | grep -E '^[^[:space:]]' | sed 's/:.*/:/')" &&
    want "the workflow's env:" "  SWIFTLINT_IMAGE" "$(top_lines "$1" env | sed 's/:.*//')"
}
# `uv` is fetched as a release tarball and run only once it matches a sha256
# written in the workflow. The step's script opens with these four lines, as
# written: errexit on, the download, and the check. So the check is a command
# of its own, at the script's top level, where nothing opened on an earlier
# line can wrap it, and a mismatch stops the step before anything unpacks or
# runs the download. Anywhere in the step, no `set` turns errexit off, with
# `+e` among its flags or `+o errexit`, no line names `errexit` at all, and
# nothing is piped into a shell.
UV_OPENING='          set -euo pipefail
          cd "$RUNNER_TEMP"
          curl -fsSL -o uv.tar.gz "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-x86_64-unknown-linux-gnu.tar.gz"
          printf '\''%s  uv.tar.gz\n'\'' "$UV_SHA256" | sha256sum -c -'
pin_uv_checksum() {
  local step; step="$(step_lines "$1" lint-linux 'name: Install Python 3.9')"
  [ -n "$step" ] || { echo "found no Install Python 3.9 step in lint-linux"; return 1; }
  want "the tarball's sha256, written in the workflow" 1 \
    "$(printf '%s\n' "$step" | grep -cE '^          UV_SHA256: [0-9a-f]{64}$')" &&
    want "the uv step's first four lines: errexit on, the download, and its check, a command of its own" \
      "$UV_OPENING" "$(printf '%s\n' "$step" | under '        run: |' | sed -n '1,4p')" &&
    want_empty "lines of the uv step that turn errexit off" \
      "$(printf '%s\n' "$step" | grep -E 'errexit|(^|[^A-Za-z0-9_])set([[:space:]]+[^[:space:]]+)*[[:space:]]+\+[A-Za-z]*e')" &&
    want_empty "lines of the uv step that pipe into a shell" \
      "$(printf '%s\n' "$step" | grep -E '\|[[:space:]]*(ba)?sh([^A-Za-z0-9_]|$)')"
}

test_7_wiring_of_the_gate_and_the_macos_job() {
  verify_wf "lint-macos waits for the gate and skips only on its explicit false" pin_macos_job \
    "lint-macos does not wait for the gate" '    needs: changes' '    needs: [changes, lint-linux]' \
    "lint-macos runs only on an explicit true" "outputs.macos != 'false' }}" "outputs.macos == 'true' }}" \
    "a failed gate skips lint-macos" '${{ !cancelled() && needs.changes' '${{ needs.changes'
  verify_wf "the gate's macos output is the decide step's" pin_gate_output \
    "the output reads another step output" 'steps.decide.outputs.macos' 'steps.decide.outputs.run'
  verify_wf "the decide step runs the gate with the event's values in env:" pin_decide_step \
    "the step's id changes" '        id: decide
' '        id: decide-it
' \
    "an expression is written into run:" '        run: bash scripts/ci/lint-macos-needed.sh
' '        run: BASE_REF=${{ github.base_ref }} bash scripts/ci/lint-macos-needed.sh
' \
    "EVENT_NAME is a constant" 'EVENT_NAME: ${{ github.event_name }}' 'EVENT_NAME: pull_request' \
    "BASE_REF is a constant" 'BASE_REF: ${{ github.base_ref }}' 'BASE_REF: main' \
    "PUSH_BEFORE is the commit after" 'PUSH_BEFORE: ${{ github.event.before }}' 'PUSH_BEFORE: ${{ github.event.after }}' \
    "PUSH_AFTER is a ref name" 'PUSH_AFTER: ${{ github.sha }}' 'PUSH_AFTER: HEAD' \
    "PUSH_FORCED is a constant" 'PUSH_FORCED: ${{ github.event.forced }}' "PUSH_FORCED: 'false'"
  verify_wf "the gate's checkout keeps full history" pin_gate_checkout \
    "the gate's checkout is shallow" '          fetch-depth: 0
      # Everything the gate reads' '          fetch-depth: 1
      # Everything the gate reads'
}

test_7_wiring_of_the_verdict() {
  verify_wf "the verdict job is Lint, needs all three, and always runs" pin_verdict_job \
    "it is renamed" '
    name: Lint
' '
    name: Lint verdict
' \
    "it does not need lint-macos" '    needs: [changes, lint-linux, lint-macos]' '    needs: [changes, lint-linux]' \
    "it runs only when nothing was cancelled" '
    if: ${{ always() }}' '
    if: ${{ !cancelled() }}'
  verify_wf "every verdict step carries if: \${{ always() }}" pin_verdict_steps \
    "the checkout skips on success()" '      - uses: actions/checkout@v4
        if: ${{ always() }}
' '      - uses: actions/checkout@v4
'
  verify_wf "the verdict step runs --verdict on the whole needs context" pin_verdict_command \
    "the verdict cannot fail" 'lint-macos-needed.sh --verdict' 'lint-macos-needed.sh --verdict || true' \
    "it reads one job's results" 'NEEDS: ${{ toJSON(needs) }}' 'NEEDS: ${{ toJSON(needs.lint-linux) }}'
}

test_7_wiring_of_the_workflow() {
  verify_wf "four triggers, push limited to main, and no path or branch filter" pin_triggers \
    "pull_request gets a branch filter" '
  pull_request:
' '
  pull_request:
    branches: [main]
' \
    "push gets a paths-ignore filter" '    branches: [main]
' "    branches: [main]
    paths-ignore: ['docs/**']
" \
    "push runs on every branch" '    branches: [main]
' '    branches: ['"'**'"']
' \
    "the schedule goes" "  schedule:
    - cron: '30 9 * * *'
" '' \
    "the dispatch goes" '
  workflow_dispatch:
' '
'
  verify_wf "the concurrency group is per pull request or per run, and cancels only within a pull request" pin_concurrency \
    "the group is per ref" 'github.event.pull_request.number || github.run_id' 'github.ref' \
    "every run cancels its group's older run" "cancel-in-progress: \${{ github.event_name == 'pull_request' }}" 'cancel-in-progress: true'
  verify_wf "every check step in the two part jobs carries if: \${{ !cancelled() }}" pin_part_steps \
    "a lint-linux step does not" '      - name: Test the Lint gate
        if: ${{ !cancelled() }}
' '      - name: Test the Lint gate
' \
    "a lint-macos step does not" '      - name: Test the build reclaim
        if: ${{ !cancelled() }}
' '      - name: Test the build reclaim
'
  verify_wf "lint-linux has no if: and needs nothing" pin_linux_unconditional \
    "lint-linux gets an if:" '    name: Lint on Linux
' "    name: Lint on Linux
    if: \${{ github.event_name != 'schedule' }}
"
  verify_wf "lint-linux runs both gates' harnesses, and lint-macos runs the three bash 3.2 checks under /bin/bash" pin_harness_runs \
    "lint-linux does not run this harness" '        run: bash scripts/ci/lint-macos-needed.test.sh' "        run: 'true'" \
    "lint-macos runs this harness under the runner's bash" \
    '        run: /bin/bash scripts/ci/lint-macos-needed.test.sh' '        run: bash scripts/ci/lint-macos-needed.test.sh'
  verify_wf "lint-linux runs the SwiftLint canary and its harness, on the workflow's image" pin_canary_runs \
    "lint-linux does not run the canary" '        run: bash scripts/check-swiftlint-rules-fire.sh' "        run: 'true'" \
    "lint-linux does not run the canary's harness" \
    '        run: bash scripts/check-swiftlint-rules-fire.test.sh' "        run: 'true'" \
    "the canary's step picks its own image" '      - name: Check that every SwiftLint custom rule fires
        if: ${{ !cancelled() }}
' '      - name: Check that every SwiftLint custom rule fires
        if: ${{ !cancelled() }}
        env:
          SWIFTLINT_IMAGE: ghcr.io/realm/swiftlint:latest
' \
    "the canary's harness runs a local binary" '      - name: Test the SwiftLint canary
        if: ${{ !cancelled() }}
' '      - name: Test the SwiftLint canary
        if: ${{ !cancelled() }}
        env:
          SWIFTLINT_BIN: /usr/local/bin/swiftlint
'
  verify_wf "SwiftLint runs strict from an image pinned by digest" pin_swiftlint \
    "the image has no digest" '@sha256:' '-sha256-' \
    "SwiftLint is not strict" '"$SWIFTLINT_IMAGE" --strict' '"$SWIFTLINT_IMAGE"'
  verify_wf "every job has a timeout-minutes" pin_timeouts \
    "lint-macos has none" '    timeout-minutes: 20
' ''
  verify_wf "no job or step sets continue-on-error" pin_no_continue_on_error \
    "a step tolerates failure" '      - name: Test the build reclaim
' '      - name: Test the build reclaim
        continue-on-error: true
'
}

test_7_nothing_reaches_lint_macos_but_its_scripts() {
  verify_wf "lint-macos is the checkout and name/if/run steps that run one script each, with nothing else" \
    pin_macos_allowlist \
    "a step sets BASH_ENV" '      - name: Test the build reclaim
        if: ${{ !cancelled() }}
' '      - name: Test the build reclaim
        if: ${{ !cancelled() }}
        env:
          BASH_ENV: scripts/drift-probe-env.sh
' \
    "a step picks a shell that loads a file" '      - name: Test the build reclaim
        if: ${{ !cancelled() }}
' '      - name: Test the build reclaim
        if: ${{ !cancelled() }}
        shell: bash --rcfile scripts/drift-probe-rc.sh {0}
' \
    "a step runs in another directory" '      - name: Test the build reclaim
        if: ${{ !cancelled() }}
' '      - name: Test the build reclaim
        if: ${{ !cancelled() }}
        working-directory: docs
' \
    "a step uses a local action" '      - name: Test the build reclaim
' '      - name: Run a local action
        if: ${{ !cancelled() }}
        uses: ./.github/actions/drift-probe

      - name: Test the build reclaim
' \
    "a step passes its script an argument" '        run: /bin/bash scripts/update.test.sh
' '        run: /bin/bash scripts/update.test.sh docs/drift-probe.md
' \
    "a step runs a script whose path ends in a dot" '        run: bash scripts/reclaim-build.test.sh
' '        run: bash scripts/drift-probe-evil.
' \
    "a step runs a script through a .. segment" '        run: bash scripts/restart-bundle-lib.test.sh
' '        run: bash scripts/../docs/drift-probe-evil.sh
' \
    "a step runs a script through a . segment" '        run: bash scripts/restart-environment-lib.test.sh
' '        run: bash scripts/./restart-environment-lib.test.sh
' \
    "a step runs a script through an empty segment" '        run: /bin/bash scripts/restart-build-lib.test.sh
' '        run: /bin/bash scripts//restart-build-lib.test.sh
' \
    "a step runs a block" '        run: bash scripts/test.test.sh
' '        run: |
          bash scripts/test.test.sh
          cat docs/drift-probe.md
' \
    "the job sets env:" '    timeout-minutes: 20
' '    timeout-minutes: 20
    env:
      BASH_ENV: scripts/drift-probe-env.sh
' \
    "the job sets defaults:" '    timeout-minutes: 20
' '    timeout-minutes: 20
    defaults:
      run:
        working-directory: docs
' \
    "the checkout takes another ref" '          fetch-depth: 0

      # The fence in' '          fetch-depth: 0
          ref: main

      # The fence in'
  verify_wf "the workflow's top level is these six keys, with the SwiftLint image alone in env:" pin_workflow_top \
    "the workflow's env: sets BASH_ENV" '  SWIFTLINT_IMAGE: ghcr.io' '  BASH_ENV: scripts/drift-probe-env.sh
  SWIFTLINT_IMAGE: ghcr.io' \
    "the workflow sets defaults:" '
jobs:
' "
defaults:
  run:
    shell: bash --noprofile --norc -c '. scripts/drift-probe-rc.sh; . {0}'
jobs:
"
}

test_7_uv_is_checked_before_it_runs() {
  verify_wf "uv runs only after its tarball matches a sha256 written in the workflow" pin_uv_checksum \
    "the sha256 is not checked" "          printf '%s  uv.tar.gz\n' \"\$UV_SHA256\" | sha256sum -c -
" '' \
    "the tarball is unpacked before the check" "          printf '%s  uv.tar.gz\n' \"\$UV_SHA256\" | sha256sum -c -
          tar -xzf uv.tar.gz
" "          tar -xzf uv.tar.gz
          printf '%s  uv.tar.gz\n' \"\$UV_SHA256\" | sha256sum -c -
" \
    "the sha256 is not written in the workflow" 'UV_SHA256: 2cf10babba653310606f8b49876cfb679928669e7ddaa1fb41fb00ce73e64f66' \
    'UV_SHA256: ${{ vars.UV_SHA256 }}' \
    "an installer script is piped into a shell" '          tar -xzf uv.tar.gz
' '          curl -fsSL https://astral.sh/uv/install.sh | sh
          tar -xzf uv.tar.gz
' \
    "a failed check only warns" '| sha256sum -c -
' '| sha256sum -c - || echo "::warning::uv checksum mismatch"
' \
    "the check is only an if's condition" "          printf '%s  uv.tar.gz\n' \"\$UV_SHA256\" | sha256sum -c -
" "          if printf '%s  uv.tar.gz\n' \"\$UV_SHA256\" | sha256sum -c -; then :; fi
" \
    "the check is negated" "          printf '%s  uv.tar.gz\n' \"\$UV_SHA256\" | sha256sum -c -
" "          ! printf '%s  uv.tar.gz\n' \"\$UV_SHA256\" | sha256sum -c -
" \
    "the check runs in a subshell whose failure is dropped" "          printf '%s  uv.tar.gz\n' \"\$UV_SHA256\" | sha256sum -c -
" "          ( printf '%s  uv.tar.gz\n' \"\$UV_SHA256\" | sha256sum -c - ) || true
" \
    "the check is wrapped by an if opened on the line before it" "          printf '%s  uv.tar.gz\n' \"\$UV_SHA256\" | sha256sum -c -
" "          if
          printf '%s  uv.tar.gz\n' \"\$UV_SHA256\" | sha256sum -c -
          then :; fi
" \
    "errexit is turned off with set +e" '          tar -xzf uv.tar.gz
' '          set +e
          tar -xzf uv.tar.gz
' \
    "errexit is turned off with set -u +e" '          tar -xzf uv.tar.gz
' '          set -u +e
          tar -xzf uv.tar.gz
' \
    "errexit is turned off with set +o errexit" '          tar -xzf uv.tar.gz
' '          set +o errexit
          tar -xzf uv.tar.gz
'
}

# Branch protection matches a required check by the name of the job that
# reports it: the job's `name:` as GitHub evaluates it, or its id when it has
# none. A second job that reports as `Lint`, in any case, would report into
# the required check that the verdict owns.
#
# So every workflow is read job by job: the ids under `jobs:`, and each job's
# own `name:`. Steps, outputs and every other nested key are not jobs and are
# not read, so a step named `Lint` or an output keyed `lint` is no match. A
# line starting `- ` at a job's key indentation is an entry of the key above
# it, written as an indentless sequence, and never a key of the job. A blank
# name, or a plain null such as `~`, counts as none, so the job is read by its
# id.
#
# The reader refuses what it cannot read for certain: a workflow with no
# `jobs:` block mapping, a job that is not one, a job id or job key it cannot
# spell, keys merged into a job, a job with two names, and a name it cannot
# read on its own line: a block scalar, one that starts on the next line or
# does not close on its own, one with a tag, anchor or alias, one holding an
# escape, and one that goes on past its line. YAML folds a deeper line
# after a name into it, so `name: Lint` over a deeper `verdict` reports as
# `Lint verdict`; blank and comment lines between do not end the name.
#
# A name with `${{ }}` in it is evaluated, so its text cannot say what it
# reports as. It is accepted only when the text outside its expressions holds
# a character that is not a space and not l, i, n or t in any case: that
# character stays in whatever the name evaluates to, and `Lint` has none. A
# literal prefix alone proves nothing: `L${{ 'int' }}` is `Lint`. A string
# inside an expression may hold `}}`, so strings are skipped when finding
# where an expression ends.
#
# Reads workflow FILE and prints one line per finding, its fields separated
# by tabs: the kind, then `<file>:<line>`, then the rest.
#   - `named`, the job's id and name: a job named Lint in any case.
#   - `unnamed`, the job's id: a job with no name whose id is Lint in any case.
#   - `evaluated`, the job's id and name: a built name that could be Lint.
#   - `unread`, what it could not read. With no `jobs:`, the place is the file.
wf_lint_jobs() {
  awk -v sq="'" -v dq='"' -v f="$(basename "$1")" '
    function indent(s) { match(s, /^ */); return RLENGTH }
    function found(kind, at, what) { print kind "\t" f ":" at "\t" what }
    function bad(why) { found("unread", FNR, why) }
    # The scalar S, read on its own line, into VAL: quotes removed, a
    # trailing comment dropped, and a plain null read as empty. 0 for a
    # scalar this reader does not read.
    function scalar(s,   c, i, out) {
      sub(/^[ \t]+/, "", s)
      c = substr(s, 1, 1)
      if (c == dq) {
        i = index(substr(s, 2), dq)
        out = substr(s, 2, i - 1)
        if (!i || index(out, "\\")) return 0
      } else if (c == sq) {
        out = ""
        for (i = 2; ; i++) {
          if (i > length(s)) return 0
          c = substr(s, i, 1)
          if (c != sq) { out = out c; continue }
          if (substr(s, i + 1, 1) != sq) break
          out = out sq; i++
        }
      } else {
        out = s
        sub(/[ \t]+#.*$/, "", out)
        if (out == "" || out ~ /^[#|>!&*{[@`%?]/) return 0
        if (out ~ /^(~|null|Null|NULL)$/) out = ""
      }
      VAL = out
      return 1
    }
    # The text of the job name NAME outside its ${{ }} expressions.
    function literal(name,   i, c, inexpr, instr, lit) {
      inexpr = 0; instr = 0; lit = ""
      for (i = 1; i <= length(name); i++) {
        c = substr(name, i, 1)
        if (!inexpr) {
          if (substr(name, i, 3) == "${{") { inexpr = 1; i += 2 } else lit = lit c
        } else if (instr) {
          if (c == sq) instr = 0
        } else if (c == sq) {
          instr = 1
        } else if (substr(name, i, 2) == "}}") {
          inexpr = 0; i++
        }
      }
      return lit
    }
    # A job whose name could not be read is told as that alone.
    function close_job(   n) {
      if (!injob) return
      injob = 0
      if (named < 0) return
      n = tolower(name)
      gsub(/^[ \t]+|[ \t]+$/, "", n)
      if (n == "") {
        if (tolower(id) == "lint") found("unnamed", idline, id)
      } else if (index(name, "${{")) {
        if (literal(name) !~ /[^lintLINT \t]/) found("evaluated", nameline, id "\t" name)
      } else if (n == "lint") {
        found("named", nameline, id "\t" name)
      }
    }
    BEGIN { q = "[" dq sq "]?" }
    /^[ \t]*#/ { next }
    { sub(/[ \t\r]+$/, "") }
    !NF { next }
    { ind = indent($0); line = substr($0, ind + 1) }
    # A deeper line after a name goes on with it: YAML folds it in.
    cont {
      cont = 0
      if (ind > keyind) { found("unread", nameline, "the name of job " id ", which goes on past its line"); named = -1; next }
    }
    ind == 0 {
      close_job()
      injobs = 0
      rest = line
      if (sub("^" q "jobs" q " *:", "", rest)) {
        if (rest !~ /^[ \t]*(#.*)?$/) bad("jobs:, followed on its line by:" rest)
        else { injobs = 1; seen = 1; jobind = -1 }
      }
      next
    }
    !injobs { next }
    jobind < 0 { jobind = ind }
    ind == jobind {
      close_job()
      if (line !~ ("^" q "[A-Za-z_][A-Za-z0-9_-]*" q " *:")) { bad("this line as a job id: " line); next }
      id = line; sub(" *:.*$", "", id); gsub("[" dq sq "]", "", id)
      rest = line; sub("^[^:]*:", "", rest)
      if (rest !~ /^[ \t]*(#.*)?$/) { bad("job " id ", followed on its line by:" rest); next }
      injob = 1; keyind = -1; named = 0; name = ""; idline = FNR
      next
    }
    !injob { next }
    keyind < 0 { keyind = ind }
    ind == keyind {
      if (line ~ /^-([ \t]|$)/) next
      if (line !~ ("^" q "[A-Za-z0-9_<-]+" q " *:([ \t]|$)")) { bad("this line as a key of job " id ": " line); next }
      key = line; sub(" *:.*$", "", key); gsub("[" dq sq "]", "", key)
      rest = line; sub("^[^:]*:", "", rest)
      if (key == "<<") bad("the keys merged into job " id)
      else if (key != "name") next
      else if (named) bad("a second name in job " id)
      else if (!scalar(rest)) { bad("the name of job " id " on its own line"); named = -1 }
      else { named = 1; name = VAL; nameline = FNR; cont = 1 }
    }
    END {
      close_job()
      if (!seen) print "unread\t" f "\tany jobs: block mapping"
    }
  ' "$1"
}
# wf_lint_jobs over every workflow in DIR: each `.yml` or `.yaml` entry there
# but a directory, dotfiles included, the files GitHub runs. One it cannot
# read through, unreadable or a link that leads nowhere, is an `unopened`
# finding, with the file as its place.
lint_reporters() {
  local f
  for f in "$1"/* "$1"/.*; do
    case "$f" in
      *.[yY][mM][lL]|*.[yY][aA][mM][lL]) ;;
      *) continue ;;
    esac
    [ -d "$f" ] && continue
    wf_lint_jobs "$f" || printf 'unopened\t%s\n' "$(basename "$f")"
  done
}
# The rule a second Lint breaks, told to whoever wrote it.
ONE_LINT_RULE="Branch protection reads the required check Lint by job name, in any
  case, and only lint.yml's verdict, job lint, may carry it"
# The one job that could report as Lint is the verdict, and every workflow
# could be read. This runs on every pull request, on workflows its author
# may never have read, so each finding ends with what to change.
pin_one_lint() {
  local found kind at id name verdict=0 rc=0
  found="$(lint_reporters "$(dirname "$1")")"
  while IFS="$TAB" read -r kind at id name; do
    case "$kind" in
      named)
        if [ "$verdict" = 0 ] && [ "$id" = lint ] && [ "$name" = Lint ]; then
          case "$at" in lint.yml:*) verdict=1; continue ;; esac
        fi
        echo "$at: job $id is named $name"
        echo "  $ONE_LINT_RULE. Rename this job." ;;
      unnamed)
        echo "$at: job $id has no name, or a blank one, so it reports as its id, $id"
        echo "  $ONE_LINT_RULE. Give this job a name." ;;
      evaluated)
        echo "$at: job $id is named $name, which is built at run time"
        echo "  The required check Lint is matched by job name, and this name is built"
        echo "  when the job runs, so this self-test cannot prove it differs from Lint."
        echo "  Keep a literal character other than a space or l, i, n or t outside the"
        echo "  expression, for example \`Tests (\${{ matrix.os }})\`." ;;
      unread)
        echo "$at: cannot read $id"
        echo "  The required check Lint is matched by job name, so this self-test reads"
        echo "  the name of every job, and fails on what it cannot read for certain. It"
        echo "  reads a name written \`name: Text\` on one line, in a job written as a"
        echo "  block mapping under a block mapping \`jobs:\`. Write it that way, or teach"
        echo "  the reader in scripts/ci/lint-macos-needed.test.sh to read this form." ;;
      unopened)
        echo "$at: cannot read the file"
        echo "  The required check Lint is matched by job name, so this self-test reads"
        echo "  every workflow GitHub runs, and it could not read this one. Make it a"
        echo "  readable file." ;;
      *) continue ;;
    esac
    rc=1
  done <<< "$found"
  if [ "$verdict" = 0 ]; then
    echo "lint.yml: found no job lint named Lint"
    echo "  The verdict, job lint in lint.yml, reports the required check Lint by its"
    echo "  name, so it is named exactly Lint."
    rc=1
  fi
  return "$rc"
}
# A copy of the workflows directory, with FILE added holding TEXT when FILE
# is given. Echoes the copy's lint.yml, the path pin_one_lint takes.
wf_dir_with() {
  local d; d="$(scratch)"
  cp -R "$WORKFLOWS/." "$d/"
  [ -z "${1:-}" ] || printf '%s\n' "$2" > "$d/$1"
  echo "$d/lint.yml"
}
# one_lint_case LABEL WANT LINT_YML [ALSO]...: pin_one_lint on LINT_YML must
# pass (WANT `pass`), or fail (WANT `fail`), or fail with TOLD in its account
# (WANT `fail:TOLD`), so a probe that fails for some other reason proves
# nothing. Each ALSO, what the account tells the author to change, must be in
# it too; one written `!TEXT` must not be.
one_lint_case() {
  local label="$1" want="$2" out got also
  if out="$(pin_one_lint "$3" 2>&1)"; then got=pass; else got=fail; fi
  shift 3
  case "$want" in
    fail:*) [ "$got" = fail ] && contains "$out" "${want#fail:}" && got="$want" ;;
  esac
  for also in "$@"; do
    case "$also" in
      '!'*) ! contains "$out" "${also#!}" || got="$got, with [${also#!}]" ;;
      *) contains "$out" "$also" || got="$got, without [$also]" ;;
    esac
  done
  if [ "$got" = "$want" ]; then
    echo "ok   - $label"
  else
    echo "FAIL - $label: got [$got], and the account:"
    printf '%s\n' "$out" | sed 's/^/       /'
    FAIL=1
  fi
}
# A workflow with one job, `probe`, whose job-level lines are LINES. They
# start on line 5.
probe_wf() {
  printf 'name: Probe\non: push\njobs:\n  probe:\n%s\n    runs-on: ubuntu-latest\n    steps:\n      - run: "true"\n' "$1"
}
test_7_exactly_one_job_is_named_lint() {
  local probe=zz-lint-probe.yml renamed moved continued dangling sealed
  local rule="only lint.yml's verdict, job lint, may carry it"
  local unread="cannot read the name of job probe on its own line"
  local unopened="it could not read this one. Make it a
  readable file."
  one_lint_case "exactly one job across .github/workflows/ is named Lint, the verdict in lint.yml" pass "$LINT_YML"
  one_lint_case "an unchanged copy of the workflows directory passes" pass "$(wf_dir_with)"
  one_lint_case "a new workflow with a step named Lint SQL migrations and a job keyed lint-extra passes" pass \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  lint-extra:
    name: Lint extra
    runs-on: ubuntu-latest
    steps:
      - name: Lint SQL migrations
        run: "true"')"
  one_lint_case "mutation: a new workflow with a job named Lint at four-space indentation fails" \
    "fail:$probe:5: job probe is named Lint" \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
    probe:
        name: Lint
        runs-on: ubuntu-latest
        steps:
            - run: "true"')" \
    "$rule. Rename this job."
  one_lint_case "mutation: a new workflow with a job whose quoted key \"name\" is Lint fails" fail \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  probe:
    "name": Lint
    runs-on: ubuntu-latest
    steps:
      - run: "true"')"
  one_lint_case "mutation: a new workflow with a job named Lint in a flow mapping fails" fail \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs: {probe: {name: Lint, runs-on: ubuntu-latest, steps: [{run: "true"}]}}')"
  one_lint_case "mutation: a new workflow with a job keyed lint and no name fails" fail \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - run: "true"')"
  one_lint_case "mutation: a new workflow with a job keyed LINT in a flow mapping fails" fail \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs: {LINT: {runs-on: ubuntu-latest, steps: [{run: "true"}]}}')"
  one_lint_case "mutation: a new workflow with a job named 'lint', quoted and in lower case, fails" fail \
    "$(wf_dir_with "$probe" "name: Probe
on: push
jobs:
  probe:
    'name': 'lint'
    runs-on: ubuntu-latest
    steps:
      - run: 'true'")"
  renamed="$(wf_dir_with)"
  cp "$(mutant "$LINT_YML" '
    name: Lint
' '
    name: Lint verdict
')" "$renamed"
  one_lint_case "mutation: the verdict renamed, so no job is named Lint, fails" \
    "fail:lint.yml: found no job lint named Lint" "$renamed" "so it is named exactly Lint."
  moved="$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  lint:
    name: Lint
    runs-on: ubuntu-latest
    steps:
      - run: "true"')"
  cp "$renamed" "$moved"
  one_lint_case "mutation: the verdict renamed, and a job lint named Lint in another workflow, fails" \
    "fail:$probe:5: job lint is named Lint" "$moved" "lint.yml: found no job lint named Lint"

  # Read by job: what is not a job's own name or id is no match.
  one_lint_case "a new workflow with a step named exactly Lint passes" pass \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  probe:
    name: Probe
    runs-on: ubuntu-latest
    steps:
      - name: Lint
        run: "true"')"
  one_lint_case "a new workflow with a job output keyed lint passes" pass \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: Probe
    outputs:
      lint: ${{ steps.probe.outputs.lint }}')")"
  one_lint_case "an evaluated job name whose text rules Lint out passes" pass \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: Probe (${{ matrix.n }})
    strategy:
      matrix:
        n: [Lint]')")"

  # A sequence written flush with its key, an indentless sequence, is the
  # key's: its entries are not keys of the job.
  one_lint_case "a job whose steps: entries sit flush with the key passes" pass \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  probe:
    name: Probe
    runs-on: ubuntu-latest
    steps:
    - uses: actions/checkout@v4
    - name: Lint
      run: "true"')"
  one_lint_case "a job whose needs: entries sit flush with the key passes" pass \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: "true"
  probe:
    needs:
    - build
    runs-on: ubuntu-latest
    steps:
      - run: "true"')"
  one_lint_case "a job whose runs-on: entries sit flush with the key passes" pass \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  probe:
    runs-on:
    - self-hosted
    - linux
    steps:
      - run: "true"')"

  # Line ends written CR LF, and a tab after a key's colon, are read.
  one_lint_case "a workflow with CR LF line ends passes" pass \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: Probe' | awk '{ printf "%s\r\n", $0 }')")"
  one_lint_case "mutation: a workflow with CR LF line ends and a job named Lint fails" \
    "fail:$probe:5: job probe is named Lint" \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: Lint' | awk '{ printf "%s\r\n", $0 }')")"
  one_lint_case "mutation: a job named Lint after a tab fails" "fail:$probe:5: job probe is named Lint" \
    "$(wf_dir_with "$probe" "$(probe_wf "    name:${TAB}Lint")")"

  # A blank name is none: the job reports as its id.
  one_lint_case "mutation: a job keyed lint with an empty name fails" \
    "fail:$probe:4: job lint has no name, or a blank one, so it reports as its id, lint" \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  lint:
    name: ""
    runs-on: ubuntu-latest
    steps:
      - run: "true"')"
  one_lint_case "mutation: a job keyed lint with an empty single-quoted name fails" \
    "fail:$probe:4: job lint has no name, or a blank one, so it reports as its id, lint" \
    "$(wf_dir_with "$probe" "name: Probe
on: push
jobs:
  lint:
    name: ''
    runs-on: ubuntu-latest
    steps:
      - run: 'true'")"
  one_lint_case "a job keyed probe with an empty name passes" pass \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: ""')")"
  one_lint_case "mutation: a job keyed lint with a null name fails" \
    "fail:$probe:4: job lint has no name, or a blank one, so it reports as its id, lint" \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  lint:
    name: ~
    runs-on: ubuntu-latest
    steps:
      - run: "true"')"
  one_lint_case "a job keyed lint named \"null\", quoted, passes: a quoted null is text" pass \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  lint:
    name: "null"
    runs-on: ubuntu-latest
    steps:
      - run: "true"')"

  # A name whose text cannot say what it reports as fails.
  one_lint_case "mutation: a job named \${{ 'Lint' }} fails" \
    "fail:$probe:5: job probe is named \${{ 'Lint' }}, which is built at run time" \
    "$(wf_dir_with "$probe" "$(probe_wf "    name: \${{ 'Lint' }}")")"
  one_lint_case "mutation: a job named from a matrix that holds Lint fails" \
    "fail:$probe:5: job probe is named \${{ matrix.n }}, which is built at run time" \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: ${{ matrix.n }}
    strategy:
      matrix:
        n: [Lint]')")" \
    'so this self-test cannot prove it differs from Lint.
  Keep a literal character other than a space or l, i, n or t outside the
  expression, for example `Tests (${{ matrix.os }})`.'
  one_lint_case "mutation: a job named L\${{ 'int' }}, whose literal prefix rules nothing out, fails" \
    "fail:$probe:5: job probe is named L\${{ 'int' }}, which is built at run time" \
    "$(wf_dir_with "$probe" "$(probe_wf "    name: L\${{ 'int' }}")")"
  one_lint_case "mutation: a job named by an expression with }} in a string fails" \
    "fail:$probe:5: job probe is named \${{ '}}x' && 'Lint' }}, which is built at run time" \
    "$(wf_dir_with "$probe" "$(probe_wf "    name: \${{ '}}x' && 'Lint' }}")")"
  one_lint_case "mutation: a job named Lint with a trailing comment fails" "fail:$probe:5: job probe is named Lint" \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: Lint # the verdict')")"

  # What the reader cannot read on its own line fails, naming the line.
  one_lint_case "mutation: a job named by a block scalar fails" "fail:$probe:5: $unread" \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: >-
      Lint')")" \
    '  reads a name written `name: Text` on one line, in a job written as a
  block mapping under a block mapping `jobs:`. Write it that way, or teach
  the reader in scripts/ci/lint-macos-needed.test.sh to read this form.'
  one_lint_case "mutation: a job named with a YAML tag fails" "fail:$probe:5: $unread" \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: !!str Lint')")"
  one_lint_case "mutation: a job named by an alias fails" "fail:$probe:7: $unread" \
    "$(wf_dir_with "$probe" "$(probe_wf '    env:
      NAME: &n Lint
    name: *n')")"
  one_lint_case "mutation: a job named on the line after its name: key fails" "fail:$probe:5: $unread" \
    "$(wf_dir_with "$probe" "$(probe_wf '    name:
      Lint')")"
  one_lint_case "mutation: a job named on the line after a name: that holds only a comment fails" \
    "fail:$probe:5: $unread" \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: # the verdict
      Lint')")"
  one_lint_case "mutation: a job named by a double-quoted escape fails" "fail:$probe:5: $unread" \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: "\x4Cint"')")"
  one_lint_case "mutation: a job named by a double-quoted name that closes on the next line fails" \
    "fail:$probe:5: $unread" \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: "Li\
      nt"')")"

  # A deeper line after a name goes on with it, past blank and comment lines.
  continued="$(wf_dir_with)"
  cp "$(mutant "$LINT_YML" '
    name: Lint
' '
    name: Lint

      verdict
')" "$continued"
  one_lint_case "mutation: the verdict named Lint, with the name going on to a deeper line, fails" \
    "fail:cannot read the name of job lint, which goes on past its line" "$continued"
  one_lint_case "mutation: a job named Lint going on past a comment to a deeper line fails, told as that alone" \
    "fail:$probe:5: cannot read the name of job probe, which goes on past its line" \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: Lint
      # the rest of the name
      extra')")" \
    "!job probe is named Lint"
  one_lint_case "mutation: a job keyed lint named by a block scalar fails, told as that alone" \
    "fail:$probe:5: cannot read the name of job lint on its own line" \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  lint:
    name: >-
      Lint
    runs-on: ubuntu-latest
    steps:
      - run: "true"')" \
    "!job lint has no name"
  one_lint_case "mutation: a job with two names fails" "fail:$probe:6: cannot read a second name in job probe" \
    "$(wf_dir_with "$probe" "$(probe_wf '    name: Lint
    name: Probe')")"
  one_lint_case "mutation: a job with keys merged into it fails" \
    "fail:$probe:5: cannot read the keys merged into job probe" \
    "$(wf_dir_with "$probe" "$(probe_wf '    <<: {name: Lint}')")"
  one_lint_case "mutation: a job key written as a YAML complex key fails" \
    "fail:$probe:5: cannot read this line as a key of job probe: ? name" \
    "$(wf_dir_with "$probe" "$(probe_wf '    ? name
    : Lint')")"
  one_lint_case "mutation: a job written as a flow mapping under a block jobs: fails" \
    "fail:$probe:4: cannot read job probe, followed on its line by: {name: Lint" \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  probe: {name: Lint, runs-on: ubuntu-latest, steps: [{run: "true"}]}')"
  one_lint_case "mutation: a job id written as a YAML complex key fails" \
    "fail:$probe:4: cannot read this line as a job id: ? lint" \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  ? lint
  : runs-on: ubuntu-latest
    steps:
      - run: "true"')"
  one_lint_case "mutation: a workflow written as one flow mapping fails" \
    "fail:$probe: cannot read any jobs: block mapping" \
    "$(wf_dir_with "$probe" '{"name": "Probe", "on": "push", "jobs": {"probe": {"name": "Lint", "runs-on": "ubuntu-latest", "steps": [{"run": "true"}]}}}')"
  one_lint_case "mutation: a job keyed LINT with no name fails" \
    "fail:$probe:4: job LINT has no name, or a blank one, so it reports as its id, LINT" \
    "$(wf_dir_with "$probe" 'name: Probe
on: push
jobs:
  LINT:
    runs-on: ubuntu-latest
    steps:
      - run: "true"')" \
    "$rule. Give this job a name."

  # Every file GitHub runs is read.
  one_lint_case "mutation: a dotfile workflow with a job named Lint fails" "fail:.hidden.yml:5: job probe is named Lint" \
    "$(wf_dir_with .hidden.yml "$(probe_wf '    name: Lint')")"
  one_lint_case "mutation: a .yaml workflow with a job named Lint fails" "fail:probe.yaml:5: job probe is named Lint" \
    "$(wf_dir_with probe.yaml "$(probe_wf '    name: Lint')")"
  dangling="$(wf_dir_with)"
  ln -s nowhere.yml "$(dirname "$dangling")/$probe"
  one_lint_case "mutation: a workflow that is a link leading nowhere fails, naming it" \
    "fail:$probe: cannot read the file" "$dangling" "$unopened"
  if [ "$(id -u)" = 0 ]; then
    echo "skip - an unreadable workflow fails: running as root, which mode 000 does not stop"
  else
    sealed="$(wf_dir_with "$probe" "$(probe_wf '    name: Probe')")"
    chmod 000 "$(dirname "$sealed")/$probe"
    one_lint_case "mutation: a workflow that cannot be read fails, naming it" \
      "fail:$probe: cannot read the file" "$sealed" "$unopened"
    chmod 644 "$(dirname "$sealed")/$probe"
  fi
}

# ---------------------------------------------------------------------------

for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
  echo "--- $t"
  "$t"
done

if [ -s "$BAD_MUTATIONS" ]; then
  echo "FAIL - mutations that did not land exactly once:"
  sed 's/^/       /' "$BAD_MUTATIONS"
  FAIL=1
fi

if [ "$FAIL" -eq 0 ]; then
  echo "All lint-macos-needed tests passed."
else
  echo "Some lint-macos-needed tests FAILED."
fi
exit "$FAIL"
