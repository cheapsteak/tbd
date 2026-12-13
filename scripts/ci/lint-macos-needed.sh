#!/usr/bin/env bash
#
# Decide whether Lint's macOS self-tests — the `lint-macos` job in
# `.github/workflows/lint.yml` — can say anything about this run's changes,
# and judge whether the `Lint` check may pass.
#
#   scripts/ci/lint-macos-needed.sh
#       Reads EVENT_NAME from the environment, then BASE_REF on a pull request
#       or PUSH_BEFORE, PUSH_AFTER and PUSH_FORCED on a push, and appends
#       `macos=true` or `macos=false` to $GITHUB_OUTPUT (stdout when it is
#       unset), plus a per-file account to $GITHUB_STEP_SUMMARY (stderr when
#       unset). Exits 0 with an answer, or non-zero with none.
#
#   scripts/ci/lint-macos-needed.sh --classify
#       Judges the paths on stdin — NUL-separated if the input holds a NUL,
#       newline-separated otherwise — and answers the same way, without git.
#       This is the seam the harness drives, and how the rule is replayed
#       against merged PRs' file lists.
#
#   scripts/ci/lint-macos-needed.sh --list-inputs
#       Prints the input list, one repository path per line: the list the
#       drift check in `lint-macos-needed.test.sh` holds the self-tests' real
#       inputs against.
#
#   scripts/ci/lint-macos-needed.sh --verdict
#       Reads NEEDS, the `Lint` job's `needs` context as JSON
#       (`toJSON(needs)`), writes one line per job to $GITHUB_STEP_SUMMARY
#       (stderr when unset), and exits 0 only when `Lint` may pass.
#
# Any other invocation exits 64 and writes nothing. Bash 3.2 compatible, so a
# developer can replay the rule over merged PRs on a Mac; `Lint macOS
# self-tests` runs this script's harness under Apple's bash to prove it.
#
# Design: docs/specs/2026-12-12-lint-off-macos-design.md. The models are the
# Swift suite gate, scripts/ci/swift-suite-needed.sh, and the phone parts gate,
# scripts/ci/phone-parts-needed.sh.
#
# ---------------------------------------------------------------------------
# WHAT IT IS FOR
#
# Lint's macOS self-tests — the harnesses of the test fence, the build
# reclaim, the installers and the stall watchdog, and the bash 3.2 checks —
# take about ten minutes of a `macos-26` runner, and GitHub allows five
# concurrent macOS jobs account-wide. They test the build, install and test
# tooling, and a change that touches none of their inputs cannot change their
# result. The workflow's `changes` job runs this script on Linux, and
# `lint-macos` is skipped by its own `if:` when it answers `macos=false`.
#
# Branch protection requires one check, `Lint`, from the `lint` job, which
# runs whatever happened before it and calls `--verdict`. A skipped job
# reports success to branch protection whatever skipped it, so the verdict
# accepts a skipped `lint-macos` only when the gate succeeded and answered
# exactly `false`.
#
# ---------------------------------------------------------------------------
# FAIL CLOSED
#
# Only an explicit `false` skips the macOS job, and `macos=` is written exactly
# once, as the last thing the script does. A run that dies anywhere before
# that line leaves the output empty, which the workflow reads as "run". Every
# question this script cannot answer honestly is answered `macos=true` out
# loud:
#
#   - a `schedule` or `workflow_dispatch` run, which runs the self-tests
#     whatever changed, and any event this script does not know; no diff is
#     read;
#   - on a pull request, a base ref that does not resolve;
#   - on a push, a PUSH_BEFORE that is all zeros or does not resolve, a
#     PUSH_AFTER that does not resolve, and a forced push: `main` takes no
#     forced push in normal work, so the gate runs the self-tests rather than
#     reason about rewritten history. A PUSH_FORCED that is not exactly `true`
#     or `false` cannot say which, and is answered the same way;
#   - a `git diff` that fails;
#   - an empty diff, which cannot be told apart from one the script failed to
#     read;
#   - a step summary that cannot be written, so a skip never happens without
#     the record of why.
#
# ---------------------------------------------------------------------------
# THE RULE
#
# The macOS job runs when any changed path is on INPUTS below, and is skipped
# when the list of changed paths is non-empty and none of them is. The rule
# names inputs, the opposite of the Swift suite gate's skip rules: the
# self-tests read a small, closed set of files that a drift check can gather,
# while a skip list would have to name every other path in the repository.
#
# On a pull request the changed paths are `git diff --name-only --no-renames
# origin/<base>...HEAD`, where <base> is the pull request's base branch, which
# for a stacked PR is another PR's branch. Three-dot, so the list is what the
# PR changed since it forked rather than everything that has landed on the
# base since.
#
# On a push they are `git diff --name-only --no-renames <before>..<after>`:
# the branch's tree before the push against its tree after, however many
# commits the push carried. Branch protection does not require a pull request
# to be up to date before it merges, so a merged tree can differ from the one
# its pull request tested, and a push that changes an input runs the
# self-tests again on the merged tree. A push that changes no input leaves
# every input as it was at the commit before, so their result there stands.
# What no diff shows — an input the drift check cannot see, a change to the
# runner image — the daily `schedule` run covers.
#
# `--no-renames`, so a rename lists its old path as well as its new one and
# each is judged on its own: with rename detection on, `--name-only` prints
# only the new path, and a harness moved out of `scripts/` into `docs/` would
# read as a change to no input.
set -uo pipefail

# Every file Lint's macOS self-tests run, load or read, by its repository
# path. The drift check in `scripts/ci/lint-macos-needed.test.sh`, which
# `Lint on Linux` runs on every pull request, gathers them from the
# `lint-macos` job's steps and fails when one is missing here, so a PR that
# gives a self-test a new input cannot land without adding it. A path listed
# here that nothing reads costs a macOS run, never a missed one.
INPUTS=(
  # The self-test harnesses, then every script they name or load, and what
  # those name or load in turn.
  scripts/test.test.sh
  scripts/reclaim-build.test.sh
  scripts/ci/watched-test-pass.test.sh
  scripts/restart-environment-lib.test.sh
  scripts/restart-bundle-lib.test.sh
  scripts/update.test.sh
  scripts/restart-build-lib.test.sh
  scripts/test.sh
  scripts/swift-safe
  scripts/tbd-home-fingerprint.sh
  scripts/dsym-prune-lib.sh
  scripts/remote-verify.sh
  scripts/reclaim-build.sh
  scripts/install-reclaim-agent.sh
  scripts/sweep-scratchpads.sh
  scripts/restart.sh
  scripts/restart-environment-lib.sh
  scripts/restart-bundle-lib.sh
  scripts/restart-build-lib.sh
  scripts/restart-guard-lib.sh
  scripts/update.sh
  scripts/update-release-lib.sh
  scripts/ci/watched-test-pass.sh
  # What `remote-verify.sh` names, and what those name in turn. The fence
  # harness stubs it, but whether `test.sh` reaches the stub or the real
  # script depends on the repository it runs in, which the text cannot show,
  # so its names count like any other script's.
  scripts/remote_verify.py
  scripts/sweep-preflight-refs.sh
  scripts/lint-daemon-layers.py
  scripts/lint-migrations.py
  scripts/lint-test-leftover-tmux-probe.py
  scripts/daemon-layers.txt
  # Files the harnesses read as text, through `$REPO_ROOT/…` or `$HERE/…`.
  Package.swift
  Resources/TBDApp.Info.plist
  Sources/TBDServer/Info.plist
  Sources/TBDShared/SchemaEpoch.swift
  docs/updating.md
  Tests/TestSupport/UserDefaultsTestSupport.swift
  scripts/git-hooks/pre-push
  # The bash 3.2 checks and what they check: the flake fixer's macOS steps
  # and the scripts in `flake-bash32.test.sh`'s MACOS_SCRIPTS (the three not
  # repeated here are above), and the Swift suite gate.
  scripts/flake-bash32.test.sh
  .github/workflows/flake-fixer.yml
  scripts/flake-verify.sh
  scripts/nightly-flake-stress.sh
  scripts/nightly-quarantine-audit.sh
  scripts/repair-spm-workspace.sh
  scripts/ci/swift-suite-needed.sh
  scripts/ci/swift-suite-needed.test.sh
  # The workflow that defines the job, and this gate.
  .github/workflows/lint.yml
  scripts/ci/lint-macos-needed.sh
  scripts/ci/lint-macos-needed.test.sh
)

usage() {
  echo "usage: $(basename "$0") [--classify | --list-inputs | --verdict]" >&2
  exit 64
}

WORK=""
# shellcheck disable=SC2329 # invoked by the EXIT trap below
cleanup() {
  if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
}
trap cleanup EXIT

# Succeeds when PATH is on INPUTS. Whole paths only: an input names one file,
# never the directory around it.
is_input() {
  local input
  for input in "${INPUTS[@]}"; do
    [ "$1" = "$input" ] && return 0
  done
  return 1
}

# Writes the answer and exits: the step summary first, then `macos=`, once and
# last. Arguments: the answer, a one-line reason, and the per-file account.
answer() {
  local macos="$1" reason="$2" files="${3:-}" summary
  if [ "$macos" = false ]; then
    summary="### Lint gate: the macOS self-tests are skipped"
  else
    summary="### Lint gate: the macOS self-tests run"
  fi
  summary="$summary

$reason"
  if [ -n "$files" ]; then
    summary="$summary

$files"
  fi

  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    if ! printf '%s\n' "$summary" >> "$GITHUB_STEP_SUMMARY"; then
      echo "::warning::Could not write the step summary, so the macOS self-tests run rather than skipping with no record of why." >&2
      macos=true
      reason="$reason (overridden: the step summary could not be written)"
    fi
  else
    printf '%s\n' "$summary" >&2
  fi

  echo "macos=$macos: $reason" >&2
  # An answer that could not be written must not pass for one: exit 0 with
  # nothing written would read as an answer of nothing.
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf 'macos=%s\n' "$macos" >> "$GITHUB_OUTPUT" || exit 1
  else
    printf 'macos=%s\n' "$macos" || exit 1
  fi
  exit 0
}

# Judges every path in FILE and answers. FILE is NUL-separated if it holds a
# NUL, newline-separated otherwise.
classify_file() {
  local file="$1" nuls delim path kind total=0 inputs=0 files=""
  nuls="$(tr -cd '\000' < "$file" | wc -c | tr -d ' ')" || nuls=""
  case "$nuls" in
    ''|*[!0-9]*) answer true "The list of changed files could not be read, so the macOS self-tests run." ;;
  esac
  if [ "$nuls" -gt 0 ]; then
    delim=''
  else
    delim=$'\n'
  fi

  # `|| [ -n "$path" ]` keeps a last entry that has no terminator. Dropping it
  # could drop the one path that is an input.
  while IFS= read -r -d "$delim" path || [ -n "$path" ]; do
    [ -n "$path" ] || continue
    total=$((total + 1))
    if is_input "$path"; then
      inputs=$((inputs + 1))
      kind="input"
    else
      kind="not an input"
    fi
    files="$files- $kind – \`$path\`
"
  done < "$file"

  if [ "$total" -eq 0 ]; then
    answer true "The diff is empty, which cannot be told apart from a diff that failed to read, so the macOS self-tests run."
  fi
  if [ "$inputs" -gt 0 ]; then
    answer true "$inputs of $total changed files are inputs of the macOS self-tests." "$files"
  fi
  answer false "None of the $total changed files is an input of the macOS self-tests, so \`lint-macos\` is skipped." "$files"
}

new_work_dir() {
  WORK="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/lint-macos-needed.XXXXXX")" || WORK=""
  [ -n "$WORK" ] && [ -d "$WORK" ]
}

# Succeeds when SHA is a full object name, 40 or 64 hex digits, that names a
# commit in this clone. Anything else, a ref name or an option among them, is
# never handed to git.
is_commit() {
  case "$1" in
    ''|*[!0-9a-f]*) return 1 ;;
  esac
  [ "${#1}" -eq 40 ] || [ "${#1}" -eq 64 ] || return 1
  git rev-parse --verify --quiet "$1^{commit}" >/dev/null 2>&1
}

# Writes the paths a pull request changed to WORK/paths, or answers.
pull_request_paths() {
  local base="${BASE_REF:-}"
  # BASE_REF is whatever branch the pull request targets: `main`, or another
  # PR's branch in a stack. The checkout's full history holds every branch.
  if [ -z "$base" ] || ! git rev-parse --verify --quiet "origin/$base" >/dev/null 2>&1; then
    echo "::warning::origin/${base:-<empty BASE_REF>} does not resolve, so this run cannot tell what it changed; the macOS self-tests run." >&2
    answer true "\`origin/${base:-<empty BASE_REF>}\` does not resolve, so the macOS self-tests run."
  fi
  new_work_dir || answer true "Could not make a scratch directory for the diff, so the macOS self-tests run."
  if ! git diff -z --name-only --no-renames "origin/$base...HEAD" > "$WORK/paths"; then
    echo "::warning::git diff against origin/$base failed; the macOS self-tests run." >&2
    answer true "\`git diff\` against \`origin/$base\` failed, so the macOS self-tests run."
  fi
}

# Writes the paths a push changed to WORK/paths, or answers.
push_paths() {
  local before="${PUSH_BEFORE:-}" after="${PUSH_AFTER:-}" forced="${PUSH_FORCED:-}"
  case "$forced" in
    false) ;;
    true)
      answer true "The push was forced. \`main\` takes no forced push in normal work, so the macOS self-tests run rather than reason about rewritten history." ;;
    *)
      answer true "PUSH_FORCED is [$forced], neither \`true\` nor \`false\`, so whether the push rewrote history is unknown and the macOS self-tests run." ;;
  esac
  case "$before" in
    *[!0]*) ;;
    ?*)
      answer true "PUSH_BEFORE is all zeros, so the push has no tree before it to compare with and the macOS self-tests run." ;;
  esac
  if ! is_commit "$before"; then
    echo "::warning::PUSH_BEFORE [$before] does not resolve to a commit, so this run cannot tell what the push changed; the macOS self-tests run." >&2
    answer true "PUSH_BEFORE \`${before:-<empty>}\` does not resolve to a commit, so the macOS self-tests run."
  fi
  if ! is_commit "$after"; then
    echo "::warning::PUSH_AFTER [$after] does not resolve to a commit, so this run cannot tell what the push changed; the macOS self-tests run." >&2
    answer true "PUSH_AFTER \`${after:-<empty>}\` does not resolve to a commit, so the macOS self-tests run."
  fi
  new_work_dir || answer true "Could not make a scratch directory for the diff, so the macOS self-tests run."
  if ! git diff -z --name-only --no-renames "$before..$after" > "$WORK/paths"; then
    echo "::warning::git diff $before..$after failed; the macOS self-tests run." >&2
    answer true "\`git diff\` from \`$before\` to \`$after\` failed, so the macOS self-tests run."
  fi
}

# ---------------------------------------------------------------------------
# THE VERDICT
#
# `Lint` runs after the other three jobs in `lint.yml`, whatever their
# results, and passes only when:
#
#   - it needs exactly `changes`, `lint-linux` and `lint-macos`, so a job
#     added to the workflow's `needs:` or dropped from it fails instead of
#     going unjudged;
#   - `lint-linux` succeeded;
#   - `lint-macos` succeeded, or was skipped while `changes` succeeded and its
#     `macos` output is exactly the string `false`. A skip for any other
#     reason — a cancelled run, a gate that failed, an answer of `true` or
#     none — fails.
#
# A failed gate with every job run passes: a gate that fails writes no answer,
# `lint-macos` then runs, and its result is what counts.

# The step summary, or stderr when it is unset or cannot be written.
report() {
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    if printf '%s\n' "$1" >> "$GITHUB_STEP_SUMMARY"; then return; fi
    echo "::warning::Could not write the step summary; the account follows here." >&2
  fi
  printf '%s\n' "$1" >&2
}

fail() {
  echo "::error::$1" >&2
  report "### Lint: fail

$1"
  exit 1
}

needs_jq() { printf '%s' "$NEEDS" | jq "$@"; }

# Field FIELD of job JOB in NEEDS, or empty. `$j` and `$f` are jq variables
# bound by `--arg`, single-quoted so the shell leaves them alone.
# shellcheck disable=SC2016
job_field() { needs_jq -r --arg j "$1" --arg f "$2" '.[$j][$f] // ""' 2>/dev/null; }

# The gate's answer, for the account: the string itself, or empty when there
# is none.
gate_answer() {
  needs_jq -r '.changes.outputs.macos | if . == null then "" elif type == "string" then . else tojson end' 2>/dev/null
}

# Succeeds only when the gate succeeded and answered exactly the string
# "false".
gate_skipped_it() {
  needs_jq -e '.changes.result == "success" and .changes.outputs.macos == "false"' >/dev/null 2>&1
}

verdict() {
  local want="changes lint-linux lint-macos" have result gate linux macos shown ok=1 notes
  NEEDS="${NEEDS:-}"
  command -v jq >/dev/null 2>&1 || fail "jq is not installed, so the jobs' results cannot be read."
  needs_jq -e -s 'length == 1 and (.[0] | type) == "object"' >/dev/null 2>&1 ||
    fail "NEEDS is not one JSON object, so the jobs' results cannot be read."
  # shellcheck disable=SC2016 # a jq variable, see job_field
  if ! needs_jq -e --arg want "$want" 'keys == ($want | split(" ") | sort)' >/dev/null 2>&1; then
    have="$(needs_jq -r 'keys | join(" ")' 2>/dev/null)"
    fail "Lint must need exactly: $want. It needs: ${have:-nothing}."
  fi

  result="$(job_field changes result)"
  gate="$(gate_answer)"
  if [ -n "$gate" ]; then shown="\`$gate\`"; else shown="nothing"; fi
  notes="- changes (the gate): ${result:-no result} – it answered $shown"

  linux="$(job_field lint-linux result)"
  notes="$notes
- lint-linux: ${linux:-no result}"
  [ "$linux" = success ] || ok=0

  macos="$(job_field lint-macos result)"
  case "$macos" in
    success)
      notes="$notes
- lint-macos: success" ;;
    skipped)
      if gate_skipped_it; then
        notes="$notes
- lint-macos: skipped – the gate succeeded and answered \`false\`, so the gate skipped it"
      else
        notes="$notes
- lint-macos: skipped – only the gate's \`false\`, from a gate that succeeded, may skip it"
        ok=0
      fi ;;
    *)
      notes="$notes
- lint-macos: ${macos:-no result}"
      ok=0 ;;
  esac

  if [ "$ok" -eq 1 ]; then
    report "### Lint: pass

$notes"
    echo "Lint passes." >&2
    exit 0
  fi
  report "### Lint: fail

$notes"
  echo "::error::Lint fails: a part did not pass, or lint-macos was skipped without the gate's \`false\`. See the step summary." >&2
  exit 1
}

case "${1:-}" in
  --list-inputs)
    [ "$#" -eq 1 ] || usage
    printf '%s\n' "${INPUTS[@]}"
    exit 0 ;;
  --verdict)
    [ "$#" -eq 1 ] || usage
    verdict ;;
  --classify)
    [ "$#" -eq 1 ] || usage
    new_work_dir || answer true "Could not make a scratch directory to read the paths into, so the macOS self-tests run."
    cat > "$WORK/paths" || answer true "Could not read the paths on stdin, so the macOS self-tests run."
    classify_file "$WORK/paths" ;;
  '')
    [ "$#" -eq 0 ] || usage ;;
  *)
    usage ;;
esac

event="${EVENT_NAME:-}"
case "$event" in
  pull_request)
    pull_request_paths ;;
  push)
    push_paths ;;
  schedule|workflow_dispatch)
    answer true "A \`$event\` run runs the macOS self-tests whatever changed; no diff was read." ;;
  *)
    answer true "A \`${event:-unnamed}\` run is not one this gate judges, so the macOS self-tests run; no diff was read." ;;
esac
classify_file "$WORK/paths"
