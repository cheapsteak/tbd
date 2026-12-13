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
#     fixed inputs — must be on the gate's input list, and on this checkout
#     the gathering finds exactly that list. Mutations on a copy of the tree
#     prove each leg.
#   - THE WIRING, read from this checkout's `.github/workflows/`: no fixture
#     can evaluate a GitHub expression, and the lines that make the gate fail
#     closed and the verdict see every result are what make the skip safe, so
#     they are pinned as written.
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
# Unrelated histories have no merge base, so the three-dot diff fails.
case_pr_failing_diff() {
  local d; d="$(mkrepo)"
  (
    cd "$d/repo" || exit 1
    git checkout -q --orphan unrelated
    git rm -q -r --cached .
    rm -rf docs Sources scripts README.md
    mkdir docs
    echo "# b" > docs/b.md
    git add -A
    git commit -q -m "unrelated history"
  )
  run_gate "$1" "$d" EVENT_NAME=pull_request BASE_REF=main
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
# A `git` first on PATH that fails `diff` and passes everything else to the
# real one, so both ends resolve and only the diff fails.
case_push_failing_diff() {
  local d real; d="$(mkpush)"
  push_commits "$d" docs/a.md
  real="$(command -v git)"
  mkdir -p "$d/bin"
  printf '#!/bin/sh\n[ "$1" = diff ] && exit 128\nexec "%s" "$@"\n' "$real" > "$d/bin/git"
  chmod +x "$d/bin/git"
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
OUTPUT_WRITE="    printf 'macos=%s\\n' \"\$macos\" >> \"\$GITHUB_OUTPUT\" || exit 1"
test_4_output_contract() {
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
# that `names_in` matches bare file names against.
script_index() { ( cd "$1" && find scripts -type f ) 2>/dev/null; }

# A line that loads a file into the running shell: `source` or `.` at the
# start of a command.
LOAD_LINE='(^|;|&&|\|\||[[:space:]]then|[[:space:]]do|[[:space:]]else)[[:space:]]*(source|\.)[[:space:]]+[^[:space:]]'

# The three `lint-macos` steps that exist to check bash 3.2 compatibility.
# Their inputs are fixed, recorded by `gather_inputs` below, and the scripts
# they run are not roots.
BASH32_CHECKS='scripts/flake-bash32.test.sh scripts/ci/swift-suite-needed.test.sh scripts/ci/lint-macos-needed.test.sh'
is_bash32_check() {
  case " $BASH32_CHECKS " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

# The stops: gathered scripts whose names are NOT followed, because no
# self-test runs them. What they load is still followed, and a file reached
# only through a stop's loads is part of that stop — its loads are followed,
# its names are not. Each entry is here for a reason that holds only while no
# `lint-macos` step runs it, and `stop_breaches` fails the check when one
# does:
#
#   - scripts/restart.sh: the reclaim and installer harnesses read it as text
#     and never run it; `reclaim-build.test.sh` asserts on its body. Its
#     loads, `restart-guard-lib.sh` among them, are inputs.
#   - scripts/remote-verify.sh: the fence harness writes a stub in its place
#     in its fixture repository. Following its names would add
#     `remote_verify.py`, and through that the pre-push hook's checks.
is_name_stop() {
  case "$1" in
    scripts/restart.sh|scripts/remote-verify.sh) return 0 ;;
  esac
  return 1
}

# The scripts named on the lines read from stdin: a full `scripts/…` path that
# exists under ROOT, or the bare file name — ending in `.sh` or `.py`, or
# `swift-safe` — of a file under ROOT/scripts (INDEX lists them, one
# repo-relative path per line).
names_in() {
  local root="$1" index="$2" text tok
  text="$(cat)"
  {
    printf '%s\n' "$text" | grep -oE 'scripts/[A-Za-z0-9_./-]+' | sort -u | while IFS= read -r tok; do
      while [ "${tok%.}" != "$tok" ]; do tok="${tok%.}"; done
      if [ -f "$root/$tok" ]; then printf '%s\n' "$tok"; fi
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

# Record PATH, found by ORIGIN, in WORK and queue it if it is new: for names
# and loads (WORK/run.next) unless MODE is `read` or PATH is a stop, in which
# case for loads only (WORK/read.next).
gather_one() {
  local work="$1" path="$2" origin="$3" mode="$4"
  record_found "$work/found" "$path" "$origin" || return 0
  if [ "$mode" = read ] || is_name_stop "$path"; then
    echo "$path" >> "$work/read.next"
  else
    echo "$path" >> "$work/run.next"
  fi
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
# to ROOT, name through `$REPO_ROOT/…` or through its own directory,
# `$HERE/…` (`$HERE/../…` included), one repo-relative path per line. Only a
# harness is read this way: a library's `$repo_root/…` names a file under
# whatever root its caller passes, and in a harness that root is a fixture.
path_literals_in() {
  local root="$1" harness="$2" real tok rest file dir rel
  real="$(cd "$root" && pwd -P)"
  code_lines "$root/$harness" | grep -oE '\$(REPO_ROOT|\{REPO_ROOT\}|HERE|\{HERE\})/[A-Za-z0-9_./-]+' | sort -u |
    while IFS= read -r tok; do
      while [ "${tok%.}" != "$tok" ]; do tok="${tok%.}"; done
      rest="${tok#*/}"
      case "$tok" in
        *REPO_ROOT*) file="$root/$rest" ;;
        *) file="$root/$(dirname "$harness")/$rest" ;;
      esac
      [ -f "$file" ] || continue
      dir="$(cd "$(dirname "$file")" 2>/dev/null && pwd -P)" || continue
      case "$dir" in
        "$real"|"$real"/*) ;;
        *) continue ;;
      esac
      rel="${dir#"$real"}"
      rel="${rel#/}"
      printf '%s\n' "${rel:+$rel/}$(basename "$file")"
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
# The roots, then their names and loads to a fixpoint, the Swift suite gate's
# rule. Two phases, in this order: the first follows names and loads from
# every gathered script but the stops; only then does the second follow
# loads alone, from the stops and from what they load. The order is what lets
# a script that a stop loads and a followed script names be followed as the
# second, rather than recorded first as part of the stop. Then the files the
# roots name through `$REPO_ROOT/…` or `$HERE/…`, which are recorded and not
# followed; then the bash 3.2 checks' fixed inputs and the workflow.
gather_inputs() {
  local root="$1" work index path file
  work="$(scratch)"
  index="$work/index"
  script_index "$root" > "$index"
  : > "$work/found"
  : > "$work/run.next"
  : > "$work/read.next"

  macos_roots "$root" "$index" > "$work/roots"
  while IFS= read -r path; do
    gather_one "$work" "$path" "run by a lint-macos step" run
  done < "$work/roots"

  # Loads before names within each file, so a loaded file's origin says so.
  while [ -s "$work/run.next" ]; do
    mv "$work/run.next" "$work/run.now"
    : > "$work/run.next"
    while IFS= read -r file; do
      code_lines "$root/$file" | grep -E "$LOAD_LINE" | names_in "$root" "$index" |
        while IFS= read -r path; do
          gather_one "$work" "$path" "loaded by $file" run
        done
      code_lines "$root/$file" | names_in "$root" "$index" |
        while IFS= read -r path; do
          gather_one "$work" "$path" "named by $file" run
        done
    done < "$work/run.now"
  done

  while [ -s "$work/read.next" ]; do
    mv "$work/read.next" "$work/read.now"
    : > "$work/read.next"
    while IFS= read -r file; do
      code_lines "$root/$file" | grep -E "$LOAD_LINE" | names_in "$root" "$index" |
        while IFS= read -r path; do
          gather_one "$work" "$path" "loaded by $file" read
        done
    done < "$work/read.now"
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
  for path in scripts/ci/swift-suite-needed.sh scripts/ci/swift-suite-needed.test.sh; do
    record_found "$work/found" "$path" "checked by the Swift suite gate's bash 3.2 step"
  done
  for path in scripts/ci/lint-macos-needed.sh scripts/ci/lint-macos-needed.test.sh; do
    record_found "$work/found" "$path" "checked by the Lint gate's bash 3.2 step"
  done
  record_found "$work/found" .github/workflows/lint.yml "the workflow that defines lint-macos"
  cat "$work/found"
}

# Code lines of the `lint-macos` job in the tree at ROOT that name a stop: the
# job would then run it, and that stop's reason above would be false.
stop_breaches() {
  macos_job_code "$1" | grep -E '(^|[^A-Za-z0-9_.-])(restart|remote-verify)\.sh([^A-Za-z0-9_.-]|$)'
}

# THE DRIFT CHECK on the tree at ROOT, against the input list in LIST, one
# path per line. Prints what it finds wrong, and fails when anything is.
drift_check() {
  local root="$1" list="$2" bad=0 index gathered missing breaches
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
  breaches="$(stop_breaches "$root")"
  if [ -n "$breaches" ]; then
    echo "the lint-macos job runs what a stop hides, so that stop's reason in this harness is false:"
    printf '%s\n' "$breaches" | sed 's/^/  /'
    echo "Drop the stop in is_name_stop, or keep the job from running it."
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
  return "$bad"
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
edit_macos_step_runs_a_stop() {
  perl -0777 -i -pe 's/^(      - name: Test the stall watchdog\n)/      - name: Run a stop\n        if: \$\{\{ !cancelled() \}\}\n        run: bash scripts\/restart.sh --help\n\n$1/m' \
    "$1/.github/workflows/lint.yml"
}

DRIFT_BASE=""
DRIFT_LIST=""
test_6_drift_check_mutations() {
  DRIFT_LIST="$(input_list)" || { FAIL=1; return; }
  DRIFT_BASE="$(mkcopy)"
  drift_case "an unchanged copy of this checkout passes" pass edit_nothing
  drift_case "a harness that runs a new script fails, naming it" fail:scripts/drift-probe-new.sh \
    edit_append scripts/update.test.sh 'bash "$HERE/drift-probe-new.sh"' scripts/drift-probe-new.sh
  drift_case "a script a harness runs that loads a new library fails, naming it" fail:scripts/drift-probe-lib.sh \
    edit_append scripts/update.sh 'source "$SCRIPT_DIR/drift-probe-lib.sh"' scripts/drift-probe-lib.sh
  drift_case "a harness that reads a new file through \$REPO_ROOT/ fails, naming it" fail:docs/drift-probe.md \
    edit_append scripts/update.test.sh 'cat "$REPO_ROOT/docs/drift-probe.md"' docs/drift-probe.md
  drift_case "a harness that reads a new file through \$HERE/../ fails, naming it" fail:docs/drift-probe-here.md \
    edit_append scripts/test.test.sh 'cat "$HERE/../docs/drift-probe-here.md"' docs/drift-probe-here.md
  drift_case "a new entry in flake-bash32's MACOS_SCRIPTS fails, naming it" fail:scripts/drift-probe-mac.sh \
    edit_macos_scripts
  drift_case "a lint-macos step that runs a stop fails" "fail:runs what a stop hides" \
    edit_macos_step_runs_a_stop
  drift_case "a stop that loads a new library fails: a stop's loads are followed" fail:scripts/drift-probe-stop-lib.sh \
    edit_append scripts/restart.sh 'source "$SCRIPT_DIR/drift-probe-stop-lib.sh"' scripts/drift-probe-stop-lib.sh
  drift_case "a stop that names a new script passes: a stop's names are not followed" pass \
    edit_append scripts/restart.sh 'bash "$SCRIPT_DIR/drift-probe-stop-named.sh"' scripts/drift-probe-stop-named.sh
  drift_case "a script named only in a comment passes" pass \
    edit_append scripts/update.test.sh '# bash "$HERE/drift-probe-comment.sh"' scripts/drift-probe-comment.sh
  drift_case "a library that names a file through \$REPO_ROOT/ passes: only harnesses are read for paths" pass \
    edit_append scripts/update.sh 'cat "$REPO_ROOT/docs/drift-probe-lib.md"' docs/drift-probe-lib.md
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

# Branch protection matches a required check by job name: a job keyed `lint`
# with no name reports as `lint`. A second job that reports as `Lint`, or one
# keyed or named `lint` in any case, would report into the required check
# that the verdict owns. Prints one `<file> <job id> <name>` line per such
# job in the workflows directory DIR.
lint_named_jobs() {
  local dir="$1" f id name lower
  for f in "$dir"/*.yml "$dir"/*.yaml; do
    [ -f "$f" ] || continue
    for id in $(job_ids "$f"); do
      name="$(job_keys "$f" "$id" | awk '/^    name:/ { sub(/^    name:[[:space:]]*/, ""); gsub(/^["'\'']|["'\'']$/, ""); print; exit }')"
      lower="$(printf '%s|%s' "$id" "$name" | tr '[:upper:]' '[:lower:]')"
      case "$lower" in
        lint\|*|*\|lint) printf '%s %s %s\n' "$(basename "$f")" "$id" "${name:-<no name>}" ;;
      esac
    done
  done
}
pin_one_lint() {
  want "the jobs keyed or named lint, in any case" "lint.yml lint Lint" "$(lint_named_jobs "$(dirname "$1")")"
}
# A mutant of one workflow file, with the rest of the directory beside it.
wf_dir_mutant() {
  local d m; d="$(scratch)"
  cp -R "$WORKFLOWS/." "$d/"
  m="$(mutant "$WORKFLOWS/$1" "$2" "$3")"
  cp "$m" "$d/$1"
  echo "$d/lint.yml"
}
test_7_exactly_one_job_is_named_lint() {
  local m out
  if out="$(pin_one_lint "$LINT_YML" 2>&1)"; then
    echo "ok   - exactly one job across .github/workflows/ is named Lint, the verdict in lint.yml"
  else
    echo "FAIL - $out"
    FAIL=1
  fi
  m="$(wf_dir_mutant test.yml '
jobs:
' '
jobs:
  lint:
    name: Lint
    runs-on: ubuntu-latest
    steps:
      - run: true
')"
  if pin_one_lint "$m" >/dev/null 2>&1; then
    echo "FAIL - mutation: a second job named Lint in test.yml passes"
    FAIL=1
  else
    echo "ok   - mutation: a second job named Lint in test.yml fails"
  fi
  m="$(wf_dir_mutant phone.yml '    name: Phone CI harnesses' '    name: lint')"
  if pin_one_lint "$m" >/dev/null 2>&1; then
    echo "FAIL - mutation: a job named lint in phone.yml passes"
    FAIL=1
  else
    echo "ok   - mutation: a job named lint, in lower case, in phone.yml fails"
  fi
  m="$(wf_dir_mutant lint.yml '
    name: Lint
' '
    name: Lint verdict
')"
  if pin_one_lint "$m" >/dev/null 2>&1; then
    echo "FAIL - mutation: no job named Lint passes"
    FAIL=1
  else
    echo "ok   - mutation: the verdict renamed, so no job is named Lint, fails"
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
