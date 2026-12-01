#!/usr/bin/env bash
# Tests the SwiftPM cache-save policy in .github/workflows/test.yml —
# run: bash scripts/cache-save-policy.test.sh
#
# WHY THIS EXISTS. The `test` job saves its ~1.7 GB SwiftPM cache entry only
# when the run is a push to main, or a pull request that touched a first-party
# library, the package manifest or `scripts/swift-safe`. Half of that decision
# is a shell step (`Decide whether this run may save the SwiftPM cache`) and
# half is the save step's `if:` expression. Get either wrong in the "never save"
# direction and nothing goes red — every later run simply restores nothing and
# pays a ~12 minute cold build, for as long as it takes someone to notice. Get it
# wrong in the "always save" direction and the 10 GB store churns main's entry
# out again. Neither failure has a symptom this repo's suites can see, so the
# branches are exercised here instead. The same holds for WHEN it saves — right
# after the build and the marker recording, before any test pass, so that a run
# cancelled during its tests has still saved — and the step order is pinned
# here too. So is WHAT the key names: the `test` job's build flags,
# `scripts/swift-safe`, which adds flags of its own, every kind of compile input,
# and every file in each directory the #7715 wipe compares. Without the flags an
# entry compiled with other ones would be restored and, on an exact hit, never
# replaced; without a compared directory a change to a file in it would move the
# wipe's marker under an unchanged key, and every run would wipe again.
#
# AND WHICH FILES THE ENTRY HOLDS. `actions/cache` hashes a step's `path:` list
# into the version of every entry it saves and restores only entries of its own
# version, so the restore and save in test.yml and the read-only restores in
# nightly.yml and flake-fixer.yml must spell one list: a step that drifts
# restores nothing on every run, and nothing goes red. The list is also pinned
# to `.build` alone: SwiftPM's shared cache beside it stores the dependency
# clones a second time, about 0.55 GB of every entry, and added to all four
# steps at once it would leave them agreeing, so only the pin sees it. The
# four are named one by one, because test.yml holds a fifth step on this cache
# that spells another list on purpose: the temporary fallback restore, which
# reads entries saved under the previous list, `.build` and then the shared
# cache. It is held to that list in that order, to restoring only, to running
# only when the primary restore restored nothing, to the primary's key and
# prefix, to the place right after the primary, and to test.yml; and the
# save's `if:` is held off its outputs, so that a run whose fallback hit
# exactly still saves under the current list.
#
# NOTHING HERE TOUCHES A REAL REPO, REMOTE OR CACHE, with one deliberate
# exception noted below. Each case builds a throwaway git repo in a temp dir,
# plants `refs/remotes/origin/<base>` in it by hand, and runs the workflow's own
# shell against it with `$GITHUB_OUTPUT` pointed at a scratch file. The step is
# EXTRACTED from the workflow rather than copied here, so a divergence between
# what CI runs and what this proves cannot arise.
#
# THE STEP READS ITS PATHS FROM `scripts/ci/first-party-wipe-needed.sh
# --list-paths`, the script that compares the same paths for the #7715 wipe, so
# every fixture carries a copy of the real script and the step runs that copy.
# `test_the_step_diffs_the_paths_the_wipe_script_lists` proves the step
# follows that listing rather than a list of its own, by handing a fixture a
# listing that names something else; the fail-closed cases hand it one that
# fails or names nothing.
#
# THE FIXTURE REPOSITORIES MIRROR THIS PACKAGE'S REAL LAYOUT, and that is
# load-bearing rather than decorative. `Sources/TBDDaemonLib` does not exist:
# the TBDDaemonLib library target is declared with `path: "Sources/TBDDaemon"`,
# the `TBDDaemon` executable target beside it being `main.swift` alone. A
# fixture that invented the directory let a path list name it and pass every
# case here while matching nothing in the real repository — a `git diff` over a
# path absent from both sides exits 0, so every library-touching PR was scored
# as not library-touching and never saved the cache the decision exists to
# grant it. `test_the_listed_paths_exist_in_this_repository` guards that, and it
# is the exception to the paragraph above: it resolves each listed path against
# the checkout the harness is running in.
#
# shellcheck disable=SC2329 # test_* are dispatched dynamically via `declare -F` below
# shellcheck disable=SC2016 # the workflow's own text is matched literally, not expanded
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WORKFLOW="$HERE/../.github/workflows/test.yml"
STEP_NAME='Decide whether this run may save the SwiftPM cache'

WIPE_SCRIPT="$HERE/ci/first-party-wipe-needed.sh"

FAIL=0
assert_eq()       { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; else echo "FAIL - $1: expected [$2] got [$3]"; FAIL=1; fi; }
assert_ne()       { if [[ "$2" != "$3" ]]; then echo "ok   - $1"; else echo "FAIL - $1: got [$3]"; FAIL=1; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; else echo "FAIL - $1: [$2] lacks [$3]"; FAIL=1; fi; }

# Identity and signing are pinned per-command: a developer's global
# `commit.gpgsign` would otherwise make the fixture commits fail here, and only
# here, with no obvious cause.
GIT_FIXTURE=(git -c user.email=cache-policy-test@example.invalid -c user.name="Cache Policy Test" -c commit.gpgsign=false)

# --- extract the step's shell from the workflow ------------------------------

# Everything indented under this step's `run: |`, dedented, read from WORKFLOW
# or from the workflow file given as $1. Blank lines inside the block are
# preserved; the first non-blank line that is not part of the block ends it.
extract_step_script() {
  awk -v name="      - name: $STEP_NAME" '
    $0 == name { found = 1; next }
    found && $0 == "        run: |" { inrun = 1; next }
    inrun {
      if ($0 == "") { print ""; next }
      if ($0 !~ /^          /) { exit }
      print substr($0, 11)
    }
  ' "${1:-$WORKFLOW}"
}

# The file $1 with the first occurrence of the text $2 on each line replaced by
# the text $3 — on every line, or only on those starting with $4. Plain text,
# not a regular expression, so a mutation can name `${paths[@]}` or `**` as
# they are spelled.
replace_text() {
  awk -v old="$2" -v new="$3" -v prefix="${4:-}" '
    (prefix == "" || index($0, prefix) == 1) && (i = index($0, old)) {
      $0 = substr($0, 1, i - 1) new substr($0, i + length(old))
    }
    { print }
  ' "$1"
}

SAVE_STEP_NAME='Save SwiftPM build artifacts and dependencies'

# The `if:` expression the save step carries, as one line, read from WORKFLOW
# or from the workflow file given as $1 (a mutated copy, in the cases below).
extract_save_if() {
  awk -v name="      - name: $SAVE_STEP_NAME" '
    $0 == name { found = 1; next }
    found && /^      - / { exit }
    found && $0 ~ /^        if:/ { print; exit }
  ' "${1:-$WORKFLOW}"
}

# The `test` job's step names, in order, one per line.
test_job_step_names() {
  awk '
    /^  test:[ \t]*$/ { injob = 1; next }
    injob && /^  [^ #]/ { exit }
    injob && /^      - name: / { sub(/^      - name: /, ""); print }
  ' "${1:-$WORKFLOW}"
}

# Where the save sits among the steps around it: `ordered` when it comes after
# the build and the marker recording and before the first test pass, otherwise
# `misordered`, or `missing <step>` when one of the four cannot be found.
save_position_verdict() {
  local wf="${1:-$WORKFLOW}" names build record save pass
  names="$(test_job_step_names "$wf")"
  build="$(awk 'index($0, "Build (") == 1 { print NR; exit }' <<<"$names")"
  record="$(awk 'index($0, "Record the sources these build artifacts came from") == 1 { print NR; exit }' <<<"$names")"
  save="$(awk -v want="$SAVE_STEP_NAME" '$0 == want { print NR; exit }' <<<"$names")"
  pass="$(awk 'index($0, "Test (") == 1 { print NR; exit }' <<<"$names")"
  if [[ -z "$build" ]]; then echo "missing build"; return; fi
  if [[ -z "$record" ]]; then echo "missing record"; return; fi
  if [[ -z "$save" ]]; then echo "missing save"; return; fi
  if [[ -z "$pass" ]]; then echo "missing test pass"; return; fi
  if (( build < record && record < save && save < pass )); then
    echo "ordered"
  else
    echo "misordered"
  fi
}

SCRIPT="$(mktemp "${TMPDIR:-/tmp}/cache-save-policy.XXXXXX.sh")"
extract_step_script > "$SCRIPT"

# Everything this harness mints is reclaimed from one EXIT trap rather than from
# the line after each case, so an interrupted run leaves nothing behind either.
# On a runner the VM is discarded anyway; on a developer box a harness that
# leaks a fixture repo per case per run is how a temp directory fills up.
FIXTURE_ROOTS=()
cleanup() {
  rm -f "$SCRIPT"
  local root
  for root in ${FIXTURE_ROOTS+"${FIXTURE_ROOTS[@]}"}; do rm -rf "$root"; done
}
trap cleanup EXIT

# --- fixture -----------------------------------------------------------------

# mkrepo ROOT -> a repo with one commit on `main`, that commit also planted at
# refs/remotes/origin/main, and a `topic` branch checked out on top of it. That
# is the shape `actions/checkout` with `fetch-depth: 0` leaves behind, which is
# what the step reads. It carries a copy of the real wipe script, which the
# step runs from the checkout to learn which paths to diff.
mkrepo() {
  local root="$1"
  git init -q -b main "$root"
  mkdir -p "$root/Sources/TBDKernel" "$root/Sources/TBDShared" "$root/Sources/TBDDaemon/Server" \
           "$root/Sources/TBDTerminalSerialization" "$root/Sources/TBDGhosttyCore" \
           "$root/Sources/TBDGhosttyTerminal" "$root/Sources/TBDGhosttyShaderTypes/include" \
           "$root/Sources/TBDApp" "$root/Tests/DaemonTestSupport" "$root/Tests/TBDDaemonTests" \
           "$root/docs" "$root/scripts/ci"
  cp "$WIPE_SCRIPT" "$root/scripts/ci/first-party-wipe-needed.sh"
  echo base > "$root/Sources/TBDKernel/Base.swift"
  echo base > "$root/Sources/TBDShared/Base.swift"
  # TBDDaemonLib's sources, under the directory Package.swift gives that target.
  echo base > "$root/Sources/TBDDaemon/Server/Router.swift"
  echo base > "$root/Sources/TBDDaemon/main.swift"
  echo base > "$root/Sources/TBDTerminalSerialization/Frame.swift"
  echo base > "$root/Sources/TBDGhosttyCore/Terminal.swift"
  echo base > "$root/Sources/TBDGhosttyTerminal/TerminalView.swift"
  echo base > "$root/Sources/TBDGhosttyShaderTypes/include/ShaderTypes.h"
  echo base > "$root/Sources/TBDApp/Base.swift"
  echo base > "$root/Tests/DaemonTestSupport/Base.swift"
  echo base > "$root/Tests/TBDDaemonTests/Base.swift"
  echo base > "$root/docs/notes.md"
  echo base > "$root/Package.swift"
  echo base > "$root/Package.resolved"
  echo base > "$root/scripts/swift-safe"
  "${GIT_FIXTURE[@]}" -C "$root" add -A
  "${GIT_FIXTURE[@]}" -C "$root" commit -q -m base
  git -C "$root" update-ref refs/remotes/origin/main HEAD
  git -C "$root" checkout -q -b topic
}

# change_file ROOT PATH -> one commit on `topic` changing that path.
change_file() {
  local root="$1" path="$2"
  echo changed > "$root/$path"
  "${GIT_FIXTURE[@]}" -C "$root" add -A
  "${GIT_FIXTURE[@]}" -C "$root" commit -q -m "change $path"
}

# stub_listing ROOT BODY -> the fixture's wipe script replaced, in the working
# tree only, by a script whose whole body is BODY, so the step's listing says
# whatever a case needs it to.
stub_listing() {
  printf '#!/usr/bin/env bash\n%s\n' "$2" > "$1/scripts/ci/first-party-wipe-needed.sh"
}

# run_step ROOT EVENT BASE [STEP] -> the stdout of the extracted step (or of the
# step script STEP, a mutated copy), with the resolved `library_touched=` output
# appended as `output:<value>` so one capture carries both what CI would read
# and what a human would see in the log. Run under `bash -e`, as GitHub runs a
# step that names no shell.
run_step() {
  local root="$1" event="$2" base="$3" step="${4:-$SCRIPT}"
  local out; out="$(mktemp "${TMPDIR:-/tmp}/cache-save-policy-output.XXXXXX")"
  local log
  log="$(cd "$root" && EVENT_NAME="$event" BASE_REF="$base" GITHUB_OUTPUT="$out" bash -e "$step" 2>&1)"
  printf '%s\noutput:%s\n' "$log" "$(sed -n 's/^library_touched=//p' "$out")"
  rm -f "$out"
}

# decision ROOT EVENT BASE -> just the written output value.
decision() {
  sed -n 's/^output://p' <<<"$(run_step "$@")"
}

# plant_unrelated_base ROOT NAME -> refs/remotes/origin/<NAME> pointing at a
# commit that shares no history with HEAD. `git rev-parse` resolves it, so the
# step gets past its base-ref guard, and the three-dot `git diff` then exits 128
# with "no merge base" — which is the only realistic way to reach the step's
# error branch.
plant_unrelated_base() {
  local root="$1" name="$2" empty_tree sha
  empty_tree="$(git -C "$root" hash-object -t tree /dev/null)"
  sha="$("${GIT_FIXTURE[@]}" -C "$root" commit-tree "$empty_tree" -m unrelated)"
  git -C "$root" update-ref "refs/remotes/origin/$name" "$sha"
}

# fresh_repo -> REPO_ROOT names a new fixture repository. A variable rather
# than stdout, so the root is registered for cleanup in this shell and not in a
# command substitution's subshell.
fresh_repo() {
  REPO_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cache-save-policy-repo.XXXXXX")"
  FIXTURE_ROOTS+=("$REPO_ROOT")
  mkrepo "$REPO_ROOT"
}

with_repo() {
  local fn="$1"
  fresh_repo
  "$fn" "$REPO_ROOT"
}

# --- cases -------------------------------------------------------------------

# The extraction is the one thing that can make every case below pass while
# proving nothing: an awk program that matched no step would hand each case an
# empty script, which writes no output and reads as `false`. Check the extracted
# text before trusting a single verdict.
test_the_extraction_found_the_real_step() {
  local script; script="$(cat "$SCRIPT")"
  assert_contains "extracted the step's shell" "$script" 'library_touched'
  assert_contains "and the listing it gates on" "$script" 'bash scripts/ci/first-party-wipe-needed.sh --list-paths'
  assert_contains "and the three-dot diff over it" "$script" 'git diff --quiet "origin/$BASE_REF...HEAD" -- "${paths[@]}"'
}

# The wipe script's compared paths, as it prints them itself.
wipe_script_paths() {
  bash "$WIPE_SCRIPT" --list-paths
}

# `Sources/TBDDaemonLib/` is not a directory in this package, so a `git diff`
# naming it would match nothing on either side, exit 0, and score every
# library-touching PR as not library-touching. A pathspec that cannot be
# resolved against this checkout is not a gate.
test_the_listed_paths_exist_in_this_repository() {
  local path count=0
  while read -r path; do
    [[ -n "$path" ]] || continue
    count=$((count + 1))
    if git -C "$HERE/.." rev-parse --verify --quiet "HEAD:$path" >/dev/null; then
      echo "ok   - the step gates on $path, which exists here"
    else
      echo "FAIL - the step gates on $path, which does not exist in this repository"
      FAIL=1
    fi
  done <<<"$(wipe_script_paths)"
  # Without this the loop above passes vacuously when the listing breaks.
  if [[ "$count" -gt 0 ]]; then
    echo "ok   - the wipe script listed the paths the step gates on ($count paths)"
  else
    echo "FAIL - the wipe script listed no paths"
    FAIL=1
  fi
}

# Whether the step script $1 diffs the paths the fixture's wipe script lists,
# judged on a docs-only change, into LISTING_VERDICT — a variable rather than
# stdout because it mints fixtures, which must be registered for cleanup in this
# shell. `follows the listing` when a listing that names only `docs` scores the
# change true and the real listing scores it false; `ignores the listing` when
# the stub's `docs` does not count, which a list of the step's own would do;
# `gates on everything` when the real listing scores it true, which a diff with
# no pathspec would do.
listing_verdict() {
  local step="$1" stubbed real
  fresh_repo
  change_file "$REPO_ROOT" docs/notes.md
  stub_listing "$REPO_ROOT" 'echo docs'
  stubbed="$(decision "$REPO_ROOT" pull_request main "$step")"
  fresh_repo
  change_file "$REPO_ROOT" docs/notes.md
  real="$(decision "$REPO_ROOT" pull_request main "$step")"
  if [[ "$real" != false ]]; then
    LISTING_VERDICT="gates on everything"
  elif [[ "$stubbed" != true ]]; then
    LISTING_VERDICT="ignores the listing"
  else
    LISTING_VERDICT="follows the listing"
  fi
}

# The step and the #7715 wipe both ask "did a first-party library move?" — the
# step to decide whether the PR has earned a cache entry, the wipe to decide
# whether the cached artifacts can be trusted. Two answers to one question that
# disagree mean one of them is wrong, so the step diffs the paths the wipe
# script lists instead of a list of its own.
test_the_step_diffs_the_paths_the_wipe_script_lists() {
  local d hard_coded
  listing_verdict "$SCRIPT"
  assert_eq "the step follows the wipe script's listing" "follows the listing" "$LISTING_VERDICT"
  d="$(mktemp -d "${TMPDIR:-/tmp}/cache-save-policy.XXXXXX")"
  FIXTURE_ROOTS+=("$d")
  # MUTATION: the paths typed into the step, as the wipe script lists them
  # today, which would agree with it until the next row.
  hard_coded="$(wipe_script_paths | tr '\n' ' ' | sed 's/ $//')"
  replace_text "$WORKFLOW" '-- "${paths[@]}" ||' "-- $hard_coded ||" > "$d/hard-coded.yml"
  extract_step_script "$d/hard-coded.yml" > "$d/hard-coded.sh"
  assert_contains "mutation: the mutant really types the list" "$(cat "$d/hard-coded.sh")" "-- $hard_coded ||"
  listing_verdict "$d/hard-coded.sh"
  assert_eq "mutation: a hard-coded list is caught" "ignores the listing" "$LISTING_VERDICT"
  # MUTATION: no pathspec at all, so the diff reads every path in the tree.
  replace_text "$WORKFLOW" ' -- "${paths[@]}"' '' > "$d/no-paths.yml"
  extract_step_script "$d/no-paths.yml" > "$d/no-paths.sh"
  assert_contains "mutation: the mutant really drops the pathspec" "$(cat "$d/no-paths.sh")" 'git diff --quiet "origin/$BASE_REF...HEAD" || status=$?'
  listing_verdict "$d/no-paths.sh"
  assert_eq "mutation: a diff without the listed paths is caught" "gates on everything" "$LISTING_VERDICT"
}

# `fails closed` when the step script $2 (the extracted step by default), run on
# fixture $1, answers false and says the listing named no paths; otherwise what
# it answered.
fail_closed_verdict() {
  local out answer
  out="$(run_step "$1" pull_request main "${2:-$SCRIPT}")"
  answer="$(sed -n 's/^output://p' <<<"$out")"
  if [[ "$answer" == false && "$out" == *'::warning::scripts/ci/first-party-wipe-needed.sh --list-paths named no paths'* ]]; then
    echo "fails closed"
  else
    echo "answered [$answer]"
  fi
}

# A listing that fails is no list, even when it printed part of one before it
# failed: here it names the very library the PR changed, so a step that used
# what it printed would answer true.
test_a_failing_listing_answers_false_and_warns() { with_repo case_failing_listing; }
case_failing_listing() {
  change_file "$1" Sources/TBDShared/Base.swift
  stub_listing "$1" 'echo Sources/TBDShared; exit 1'
  assert_eq "a listing that fails answers false and warns" "fails closed" "$(fail_closed_verdict "$1")"
}

# An empty listing cannot be told apart from "this PR changed nothing", so it
# answers false and warns, as an absent base ref does.
test_an_empty_listing_answers_false_and_warns() { with_repo case_empty_listing; }
case_empty_listing() {
  local d
  change_file "$1" Sources/TBDShared/Base.swift
  stub_listing "$1" 'exit 0'
  assert_eq "an empty listing answers false and warns" "fails closed" "$(fail_closed_verdict "$1")"
  # MUTATION: without the emptiness check the diff gets no pathspec and reads
  # the whole tree (bash 4.4 and later), or stops on the unbound array (3.2).
  # Either way it does not fail closed.
  d="$(mktemp -d "${TMPDIR:-/tmp}/cache-save-policy.XXXXXX")"
  FIXTURE_ROOTS+=("$d")
  replace_text "$WORKFLOW" ' || [ -z "$listed" ]' '' > "$d/unchecked.yml"
  extract_step_script "$d/unchecked.yml" > "$d/unchecked.sh"
  assert_eq "mutation: the mutant really drops the emptiness check" "0" "$(grep -c -F '[ -z "$listed" ]' "$d/unchecked.sh")"
  assert_ne "mutation: an empty listing read as a list is caught" "fails closed" "$(fail_closed_verdict "$1" "$d/unchecked.sh")"
}

# A push run never consults the diff — the save step decides it on the event
# alone — so the step must answer without needing a base ref at all.
test_a_push_run_does_not_consult_the_diff() { with_repo case_push; }
case_push() {
  local out; out="$(run_step "$1" push "")"
  assert_contains "a push run answers false and says why" "$out" 'the save step decides on the event alone'
  assert_eq "a push run writes library_touched=false" "false" "$(sed -n 's/^output://p' <<<"$out")"
}

# The dispatch case is what the whole policy exists for: a preflight run must
# never be told it may save.
test_a_dispatch_run_answers_false() { with_repo case_dispatch; }
case_dispatch() {
  assert_eq "a workflow_dispatch run writes library_touched=false" "false" "$(decision "$1" workflow_dispatch "")"
}

# TBDKernel is the library TBDShared depends on, so a change confined to it
# re-emits its module, recompiles TBDShared and everything above it, and earns
# the entry too.
test_a_pr_touching_tbdkernel_answers_true() { with_repo case_kernel; }
case_kernel() {
  change_file "$1" Sources/TBDKernel/Base.swift
  assert_eq "TBDKernel -> true" "true" "$(decision "$1" pull_request main)"
}

test_a_pr_touching_tbdshared_answers_true() { with_repo case_shared; }
case_shared() {
  change_file "$1" Sources/TBDShared/Base.swift
  assert_eq "TBDShared -> true" "true" "$(decision "$1" pull_request main)"
}

# TBDDaemonLib's sources live under `Sources/TBDDaemon`, so that is the path a
# real library change appears at.
test_a_pr_touching_tbddaemonlib_answers_true() { with_repo case_daemonlib; }
case_daemonlib() {
  change_file "$1" Sources/TBDDaemon/Server/Router.swift
  assert_eq "TBDDaemonLib -> true" "true" "$(decision "$1" pull_request main)"
}

# TBDTerminalSerialization is a library the #7715 wipe removes when it changes,
# and TBDDaemonLib imports it, so a change confined to that target re-emits its
# module, recompiles TBDDaemonLib, and earns the entry too.
test_a_pr_touching_tbdterminalserialization_answers_true() { with_repo case_serialization; }
case_serialization() {
  change_file "$1" Sources/TBDTerminalSerialization/Frame.swift
  assert_eq "TBDTerminalSerialization -> true" "true" "$(decision "$1" pull_request main)"
}

# The libghostty engine's libraries are wiped when they change, so a change
# confined to one of them re-emits it and recompiles TBDApp above it.
test_a_pr_touching_tbdghosttycore_answers_true() { with_repo case_ghostty_core; }
case_ghostty_core() {
  change_file "$1" Sources/TBDGhosttyCore/Terminal.swift
  assert_eq "TBDGhosttyCore -> true" "true" "$(decision "$1" pull_request main)"
}

test_a_pr_touching_tbdghosttyterminal_answers_true() { with_repo case_ghostty_terminal; }
case_ghostty_terminal() {
  change_file "$1" Sources/TBDGhosttyTerminal/TerminalView.swift
  assert_eq "TBDGhosttyTerminal -> true" "true" "$(decision "$1" pull_request main)"
}

test_a_pr_touching_tbdghosttyshadertypes_answers_true() { with_repo case_ghostty_shader_types; }
case_ghostty_shader_types() {
  change_file "$1" Sources/TBDGhosttyShaderTypes/include/ShaderTypes.h
  assert_eq "TBDGhosttyShaderTypes -> true" "true" "$(decision "$1" pull_request main)"
}

# DaemonTestSupport is the test-helper library above TBDDaemonLib, so the wipe
# removes it when its own sources change, and a change confined to it re-emits
# it and recompiles the daemon's test targets above it.
test_a_pr_touching_daemontestsupport_answers_true() { with_repo case_daemon_test_support; }
case_daemon_test_support() {
  change_file "$1" Tests/DaemonTestSupport/Base.swift
  assert_eq "DaemonTestSupport -> true" "true" "$(decision "$1" pull_request main)"
}

test_a_pr_touching_the_manifest_answers_true() { with_repo case_manifest; }
case_manifest() {
  change_file "$1" Package.resolved
  assert_eq "Package.resolved -> true" "true" "$(decision "$1" pull_request main)"
}

# Both manifest files are gated, for different reasons — Package.resolved moves
# the restore-keys scope, Package.swift re-plans the build graph — so both get
# their own case rather than one standing in for the other.
test_a_pr_touching_the_package_manifest_answers_true() { with_repo case_package_swift; }
case_package_swift() {
  change_file "$1" Package.swift
  assert_eq "Package.swift -> true" "true" "$(decision "$1" pull_request main)"
}

# `scripts/swift-safe` adds flags to every compile command, so a change to it
# recompiles every module the way a manifest change does, and earns the entry.
test_a_pr_touching_swift_safe_answers_true() { with_repo case_swift_safe; }
case_swift_safe() {
  change_file "$1" scripts/swift-safe
  assert_eq "scripts/swift-safe -> true" "true" "$(decision "$1" pull_request main)"
}

# The discriminating half. A first-party source change that is NOT one of the
# gated directories must still answer false, or the gate is just "any change".
test_a_pr_touching_another_first_party_target_answers_false() { with_repo case_app; }
case_app() {
  change_file "$1" Sources/TBDApp/Base.swift
  assert_eq "TBDApp alone -> false" "false" "$(decision "$1" pull_request main)"
}

# A test target is no library: no other module depends on it, so a change
# confined to one recompiles that target alone.
test_a_pr_touching_a_test_target_answers_false() { with_repo case_test_target; }
case_test_target() {
  change_file "$1" Tests/TBDDaemonTests/Base.swift
  assert_eq "a test target alone -> false" "false" "$(decision "$1" pull_request main)"
}

test_a_docs_only_pr_answers_false() { with_repo case_docs; }
case_docs() {
  change_file "$1" docs/notes.md
  assert_eq "docs only -> false" "false" "$(decision "$1" pull_request main)"
}

# An unresolvable base ref is indistinguishable from "this PR changed nothing",
# so it must answer false AND say so where a human will see it — silence there
# would read as a deliberate verdict.
test_a_missing_base_ref_answers_false_and_warns() { with_repo case_missing_base; }
case_missing_base() {
  change_file "$1" Sources/TBDShared/Base.swift
  local out; out="$(run_step "$1" pull_request nonexistent-base)"
  assert_eq "missing base ref -> false" "false" "$(sed -n 's/^output://p' <<<"$out")"
  assert_contains "and warns" "$out" '::warning::origin/nonexistent-base is absent'
}

# The third arm of the step's `case`: a base ref that RESOLVES but that the
# three-dot diff cannot reach, which git reports as "no merge base" with exit
# 128. It must land on false with a warning rather than being read as either
# verdict — a 128 silently taken for "nothing changed" is the same answer as a
# real "nothing changed", and only the warning tells them apart.
test_a_diff_that_errors_answers_false_and_warns() { with_repo case_diff_error; }
case_diff_error() {
  change_file "$1" Sources/TBDShared/Base.swift
  plant_unrelated_base "$1" unrelated
  local out; out="$(run_step "$1" pull_request unrelated)"
  assert_eq "an erroring diff -> false" "false" "$(sed -n 's/^output://p' <<<"$out")"
  assert_contains "and warns with the status" "$out" '::warning::git diff against origin/unrelated failed (128)'
}

# The status functions in an `if:` expression that would let a step run after
# an earlier step failed, space-separated, or nothing.
widening_status_functions_in() {
  grep -oE '(always|cancelled|failure)\(\)' <<<"$1" | sort -u | paste -sd' ' -
}

# WORKFLOW with the step named $2 cut out and appended at the end of the file,
# which is the end of the `test` job, the last job in it. The comment above the
# step stays where it was; only the step moves.
move_step_to_end() {
  awk -v name="      - name: $2" '
    $0 == name { moving = 1 }
    moving && $0 == "" { moving = 0; next }
    moving { held = held $0 "\n"; next }
    { print }
    END { printf "\n%s", held }
  ' "$1"
}

# The step is only half the decision; the save step's `if:` is the other half,
# and no fixture can execute a GitHub expression. Assert its clauses are all
# present, so dropping one — which would silently stop every save, or start
# saving from preflight refs again — cannot pass unnoticed.
#
# The save runs right after the build, and its `if:` carries no status function,
# so GitHub's implicit `success()` keeps it from running after any earlier step
# failed, the marker recording included. An `always()` or `!cancelled()` there
# would store an entry whose recording broke — no marker in it, so every run that
# restored it would wipe the libraries for nothing.
test_the_save_step_gates_on_the_build_and_the_policy() {
  local expr d fallback_id; expr="$(extract_save_if)"
  fallback_id="$(step_value "$WORKFLOW" "$FALLBACK_STEP_NAME" id)"
  assert_contains "the save step has an if: expression" "$expr" 'if:'
  assert_contains "gated on the build having succeeded" "$expr" "steps.build.outcome == 'success'"
  assert_contains "gated on the restore having missed" "$expr" "steps.spm-cache.outputs.cache-hit != 'true'"
  assert_contains "saves on a push" "$expr" "github.event_name == 'push'"
  assert_contains "and on a library-touching pull request" "$expr" "github.event_name == 'pull_request' && steps.cache_policy.outputs.library_touched == 'true'"
  assert_eq "no status function widens it past the implicit success()" "" "$(widening_status_functions_in "$expr")"
  # MUTATION: an `always()` in the save's `if:` is seen by the check above.
  d="$(mktemp -d "${TMPDIR:-/tmp}/cache-save-policy.XXXXXX")"
  FIXTURE_ROOTS+=("$d")
  sed "s/if: \${{ steps\.build\.outcome == 'success' && steps\.spm-cache/if: \${{ always() \&\& steps.build.outcome == 'success' \&\& steps.spm-cache/" \
    "$WORKFLOW" > "$d/always.yml"
  assert_eq "mutation: an always() in the save's if: is caught" "always()" \
    "$(widening_status_functions_in "$(extract_save_if "$d/always.yml")")"
  # The fallback restore's outputs stay out of the save's `if:`. Its exact hit
  # restored the primary key under the previous `path:` list, another version
  # and so another entry, and saving that key under the current list is how
  # main comes to hold an entry the primary restore can read. A save that
  # skipped on the fallback's `cache-hit` would leave a push to main whose
  # sources match main's last entry saving nothing.
  assert_eq "the fallback restore has the id the save must not read" "spm-cache-legacy" "$fallback_id"
  assert_eq "the save does not read the fallback restore's outputs" "" "$(fallback_reads_in "$expr" "$fallback_id")"
  # MUTATION: the save skipping on the fallback's exact hit as well.
  replace_text "$WORKFLOW" "steps.spm-cache.outputs.cache-hit != 'true'" \
    "steps.spm-cache.outputs.cache-hit != 'true' && steps.$fallback_id.outputs.cache-hit != 'true'" \
    "        if: \${{ steps.build.outcome" > "$d/fallback-hit.yml"
  assert_eq "mutation: a save that skips on the fallback's hit is caught" "steps.$fallback_id.outputs" \
    "$(fallback_reads_in "$(extract_save_if "$d/fallback-hit.yml")" "$fallback_id")"
}

# `steps.<id>.outputs` for each read of the outputs of the step whose id is $2
# in the expression $1, one per line, or nothing.
fallback_reads_in() {
  grep -oF "steps.$2.outputs" <<<"$1"
}

# WHEN the save happens is the other half of the design. It comes right after
# the build, so a run that `concurrency` cancels during its tests — most of a
# run's life — has already saved; and after the marker recording, so the entry
# carries the marker the next run's wipe decision reads. A save moved behind the
# tests goes back to saving nothing for every cancelled run, and nothing here
# would go red for it.
test_the_save_follows_the_build_and_the_marker_and_precedes_the_tests() {
  local d
  assert_eq "the save comes after the build and the marker recording, before the first test pass" \
    "ordered" "$(save_position_verdict)"
  d="$(mktemp -d "${TMPDIR:-/tmp}/cache-save-policy.XXXXXX")"
  FIXTURE_ROOTS+=("$d")
  # MUTATION: the save moved to the end of the job, behind every test pass.
  move_step_to_end "$WORKFLOW" "$SAVE_STEP_NAME" > "$d/save-last.yml"
  assert_eq "mutation: a save behind the tests is caught" "misordered" \
    "$(save_position_verdict "$d/save-last.yml")"
  # MUTATION: the marker recorded after the save, so the entry lacks it.
  move_step_to_end "$WORKFLOW" "Record the sources these build artifacts came from" > "$d/record-last.yml"
  assert_eq "mutation: a marker recorded after the save is caught" "misordered" \
    "$(save_position_verdict "$d/record-last.yml")"
}

RESTORE_STEP_NAME='Restore SwiftPM build artifacts and dependencies'
# What the restore step's key and fallback prefix both carry: the `test` job's
# build flags.
FLAGS_SEGMENT='-flags-${{ env.CI_SWIFTPM_FLAGS }}-'

# `key <value>` and `prefix <value>` for the restore step's primary key and its
# restore-keys lines, read from WORKFLOW or from the workflow file given as $1,
# and from the step named $2 when one is given.
restore_keys() {
  awk -v name="      - name: ${2:-$RESTORE_STEP_NAME}" '
    $0 == name { found = 1; next }
    found && /^      - / { exit }
    found && /^          key: / { sub(/^          key: /, ""); print "key " $0; next }
    found && $0 == "          restore-keys: |" { inkeys = 1; next }
    found && inkeys && /^            [^ ]/ { sub(/^            /, ""); print "prefix " $0; next }
    found { inkeys = 0 }
  ' "${1:-$WORKFLOW}"
}

# `keyed` when the key and its one fallback prefix both carry the build flags,
# the prefix ending with them and being the key's own prefix, and the key's
# `-src-` hash covering `scripts/swift-safe`; otherwise what is wrong.
key_verdict() {
  local keys key prefix
  keys="$(restore_keys "${1:-$WORKFLOW}")"
  key="$(sed -n 's/^key //p' <<<"$keys")"
  prefix="$(sed -n 's/^prefix //p' <<<"$keys")"
  if [[ -z "$key" || -z "$prefix" ]]; then echo "missing"; return; fi
  if [[ "$prefix" == *$'\n'* ]]; then echo "more than one prefix"; return; fi
  if [[ "$key" != *"$FLAGS_SEGMENT"* ]]; then echo "key lacks the flags"; return; fi
  if [[ "$prefix" != *"$FLAGS_SEGMENT" ]]; then echo "prefix lacks the flags"; return; fi
  if [[ "$key" != "$prefix"* ]]; then echo "prefix is not the key's"; return; fi
  if [[ "${key#*-src-}" != *"'scripts/swift-safe'"* ]]; then echo "key lacks swift-safe"; return; fi
  echo "keyed"
}

# WHAT the key names. Every compile command carries the `test` job's
# CI_SWIFTPM_FLAGS and the flags `scripts/swift-safe` adds, so an entry built
# with other flags is compiled again in full, and an exact-key hit on one would
# also skip the save (`cache-hit`): every later run with the same sources would
# restore it and compile everything again. Nothing goes red for that either, so
# the key and its fallback prefix must both carry CI_SWIFTPM_FLAGS, and the
# key's source hash must cover the wrapper. The wrapper stays out of the
# prefix, which only has to scope the dependency checkouts.
test_the_cache_key_carries_the_build_flags() {
  local d
  assert_eq "the key and its fallback prefix both carry the build flags, and the key the wrapper" "keyed" "$(key_verdict)"
  d="$(mktemp -d "${TMPDIR:-/tmp}/cache-save-policy.XXXXXX")"
  FIXTURE_ROOTS+=("$d")
  # MUTATION: the fallback prefix without them, which restores an entry
  # compiled with other flags.
  sed 's/flags-\${{ env\.CI_SWIFTPM_FLAGS }}-$//' "$WORKFLOW" > "$d/prefix.yml"
  assert_eq "mutation: a fallback prefix without the flags is caught" "prefix lacks the flags" \
    "$(key_verdict "$d/prefix.yml")"
  # MUTATION: the primary key without them, whose exact hit would skip the save.
  sed 's/-flags-\${{ env\.CI_SWIFTPM_FLAGS }}-src-/-src-/' "$WORKFLOW" > "$d/key.yml"
  assert_eq "mutation: a key without the flags is caught" "key lacks the flags" \
    "$(key_verdict "$d/key.yml")"
  # MUTATION: the key's source hash without the wrapper, so a change to the
  # flags it adds keeps the old key and its exact hit.
  sed "s/, 'scripts\/swift-safe') }}\$/) }}/" "$WORKFLOW" > "$d/wrapper.yml"
  assert_eq "mutation: a key whose source hash leaves out scripts/swift-safe is caught" "key lacks swift-safe" \
    "$(key_verdict "$d/wrapper.yml")"
}

# The patterns for the kinds of file a target compiles, which the key's `-src-`
# hash must keep, one per line.
COMPILE_INPUT_PATTERNS="Package.swift
Sources/**/*.swift
Tests/**/*.swift
Sources/**/*.c
Sources/**/*.h
Sources/**/*.modulemap
Tests/**/*.c
Tests/**/*.h
Tests/**/*.m
scripts/swift-safe"

# One `lacks '<pattern>'` line for each pattern the key's `-src-` hash is
# missing, or nothing: every compile-input pattern above, and `'<dir>/**'` for
# each source directory in the wipe script's table. Reads WORKFLOW, or the
# workflow file given as $1, and the real wipe script, or the copy given as $2.
key_coverage_gaps() {
  local wf="${1:-$WORKFLOW}" script="${2:-$WIPE_SCRIPT}" key src pattern module dir rest
  key="$(restore_keys "$wf" | sed -n 's/^key //p')"
  if [[ "$key" != *-src-* ]]; then echo "no -src- hash"; return; fi
  src="${key#*-src-}"
  while IFS= read -r pattern; do
    [[ "$src" == *"'$pattern'"* ]] || echo "lacks '$pattern'"
  done <<<"$COMPILE_INPUT_PATTERNS"
  # shellcheck disable=SC2034 # module and rest are read only to skip them
  while read -r module dir rest; do
    [[ -n "$dir" ]] || continue
    [[ "$src" == *"'$dir/**'"* ]] || echo "lacks '$dir/**'"
  done <<<"$(bash "$script" --list-modules)"
}

# The wipe's marker compares git tree ids, so every file in a compared
# directory counts, whatever its kind: a migration, the phone bundle, a
# `CLAUDE.md`. A file there that the key does not hash changes the marker under
# an unchanged key — the run restores the old entry by an exact hit, wipes, and
# skips the save, and so does every run after it. The compile-input patterns
# matter the same way for every other directory. Neither failure goes red.
test_the_cache_key_hashes_every_compared_directory_and_compile_input() {
  local d pattern module dir rest
  assert_contains "the wipe script lists its table, DaemonTestSupport's directory among it" \
    "$(bash "$WIPE_SCRIPT" --list-modules)" "Tests/DaemonTestSupport"
  assert_eq "the key hashes every compile input and every compared directory" "" "$(key_coverage_gaps)"
  d="$(mktemp -d "${TMPDIR:-/tmp}/cache-save-policy.XXXXXX")"
  FIXTURE_ROOTS+=("$d")
  # MUTATION: each compile-input pattern dropped from the key in turn.
  while IFS= read -r pattern; do
    replace_text "$WORKFLOW" "'$pattern'" "" "          key: " > "$d/pattern.yml"
    assert_eq "mutation: a key without '$pattern' is caught" "lacks '$pattern'" "$(key_coverage_gaps "$d/pattern.yml")"
  done <<<"$COMPILE_INPUT_PATTERNS"
  # MUTATION: each compared directory dropped from the key in turn.
  # shellcheck disable=SC2034 # module and rest are read only to skip them
  while read -r module dir rest; do
    [[ -n "$dir" ]] || continue
    replace_text "$WORKFLOW" "'$dir/**', " "" "          key: " > "$d/dir.yml"
    assert_eq "mutation: a key without '$dir/**' is caught" "lacks '$dir/**'" "$(key_coverage_gaps "$d/dir.yml")"
  done <<<"$(bash "$WIPE_SCRIPT" --list-modules)"
  # MUTATION: a row added to the wipe script's table and not to the key, which
  # only a check that reads the table, not a list of its own, can see.
  awk '{ print } /^WIPE_MODULES=\($/ { print "  \"TBDAppIcon               Sources/TBDAppIcon\"" }' \
    "$WIPE_SCRIPT" > "$d/script.sh"
  assert_contains "mutation: the mutated table really has the row" \
    "$(bash "$d/script.sh" --list-modules)" "TBDAppIcon Sources/TBDAppIcon"
  assert_eq "mutation: a table row the key does not hash is caught" "lacks 'Sources/TBDAppIcon/**'" \
    "$(key_coverage_gaps "$WORKFLOW" "$d/script.sh")"
}

NIGHTLY_WORKFLOW="$HERE/../.github/workflows/nightly.yml"
FLAKE_FIXER_WORKFLOW="$HERE/../.github/workflows/flake-fixer.yml"
READ_ONLY_RESTORE_STEP_NAME='Restore SwiftPM build cache (read-only)'
# The one `path:` list the four primary steps on this cache spell.
CACHE_PATH_LIST='.build'
# SwiftPM's shared cache, as a workflow spells it, and the previous list, which
# also named it and which only the fallback restore spells.
# shellcheck disable=SC2088 # the literal text a workflow spells, never expanded here
SHARED_CACHE_PATH='~/Library/Caches/org.swift.swiftpm'
PREVIOUS_PATH_LIST=".build
$SHARED_CACHE_PATH"
FALLBACK_STEP_NAME='Restore SwiftPM build artifacts saved under the previous path list'

# The `path:` list of the step named $2 in the workflow file $1, one entry per
# line, trimmed, in the order written: what `actions/cache` hashes into an
# entry's version. Reads a block (`path: |`) or a single-line value.
cache_path_list() {
  awk -v name="      - name: $2" '
    $0 == name { found = 1; next }
    !found { next }
    /^      - / { exit }
    inpath && /^            [^ ]/ { sub(/^ +/, ""); sub(/ +$/, ""); print; next }
    inpath { exit }
    $0 == "          path: |" { inpath = 1; next }
    /^          path: / { sub(/^          path: /, ""); sub(/ +$/, ""); print; exit }
  ' "$1"
}

# `one list` when the four primary steps that restore or save the `test` job's
# entries — test.yml's restore and save, and the read-only restores in
# nightly.yml and flake-fixer.yml, each found by its name — spell the same
# `path:` list, otherwise the first that is missing or differs from the `test`
# job's restore. The fallback restore is not one of them. Reads the real
# workflows, or the copies given as $1 (test.yml), $2 (nightly.yml) and $3
# (flake-fixer.yml).
path_list_verdict() {
  local test_wf="${1:-$WORKFLOW}" nightly_wf="${2:-$NIGHTLY_WORKFLOW}" fixer_wf="${3:-$FLAKE_FIXER_WORKFLOW}"
  local reference list site file step label
  reference="$(cache_path_list "$test_wf" "$RESTORE_STEP_NAME")"
  if [[ -z "$reference" ]]; then echo "missing the test.yml restore"; return; fi
  for site in "$test_wf|$SAVE_STEP_NAME|the test.yml save" \
              "$nightly_wf|$READ_ONLY_RESTORE_STEP_NAME|the nightly.yml restore" \
              "$fixer_wf|$READ_ONLY_RESTORE_STEP_NAME|the flake-fixer.yml restore"; do
    IFS='|' read -r file step label <<<"$site"
    list="$(cache_path_list "$file" "$step")"
    if [[ -z "$list" ]]; then echo "missing $label"; return; fi
    if [[ "$list" != "$reference" ]]; then echo "$label differs"; return; fi
  done
  echo "one list"
}

# The workflow file $1 with the entry $3 put into the `path:` block of the step
# named $2: at its head (the default), at its tail with $4 `tail`, or with $4
# `second` right after its first entry, which is the middle of a list of two or
# more and the tail of a list of one.
add_cache_path() {
  awk -v name="      - name: $2" -v extra="            $3" -v at="${4:-head}" '
    $0 == name { found = 1 }
    found && /^      - / && $0 != name { found = 0 }
    inpath && /^            [^ ]/ && at == "second" && ++n == 2 { print extra; inpath = 0 }
    inpath && !/^            [^ ]/ { print extra; inpath = 0 }
    { print }
    found && $0 == "          path: |" { found = 0; if (at == "head") print extra; else { inpath = 1; n = 0 } }
    END { if (inpath) print extra }
  ' "$1"
}

# Each of the four primary steps given the entry $2 at position $1 of its
# `path:` list (head, tail or second, as add_cache_path takes them), in turn,
# over the workflows $3 (test.yml), $4 (nightly.yml) and $5 (flake-fixer.yml).
# Each mutated step must list exactly $6, and the check must name it.
check_each_step_drift() {
  local at="$1" extra="$2" test_wf="$3" nightly_wf="$4" fixer_wf="$5" want="$6" d
  d="$(mktemp -d "${TMPDIR:-/tmp}/cache-save-policy.XXXXXX")"
  FIXTURE_ROOTS+=("$d")
  add_cache_path "$test_wf" "$RESTORE_STEP_NAME" "$extra" "$at" > "$d/restore.yml"
  add_cache_path "$test_wf" "$SAVE_STEP_NAME" "$extra" "$at" > "$d/save.yml"
  add_cache_path "$nightly_wf" "$READ_ONLY_RESTORE_STEP_NAME" "$extra" "$at" > "$d/nightly.yml"
  add_cache_path "$fixer_wf" "$READ_ONLY_RESTORE_STEP_NAME" "$extra" "$at" > "$d/flake-fixer.yml"
  assert_eq "mutation ($at): the mutated restore lists it there" "$want" \
    "$(cache_path_list "$d/restore.yml" "$RESTORE_STEP_NAME")"
  assert_eq "mutation ($at): the mutated save lists it there" "$want" \
    "$(cache_path_list "$d/save.yml" "$SAVE_STEP_NAME")"
  assert_eq "mutation ($at): the mutated nightly restore lists it there" "$want" \
    "$(cache_path_list "$d/nightly.yml" "$READ_ONLY_RESTORE_STEP_NAME")"
  assert_eq "mutation ($at): the mutated flake-fixer restore lists it there" "$want" \
    "$(cache_path_list "$d/flake-fixer.yml" "$READ_ONLY_RESTORE_STEP_NAME")"
  assert_eq "mutation ($at): a restore with another list is caught" "the test.yml save differs" \
    "$(path_list_verdict "$d/restore.yml" "$nightly_wf" "$fixer_wf")"
  assert_eq "mutation ($at): a save with another list is caught" "the test.yml save differs" \
    "$(path_list_verdict "$d/save.yml" "$nightly_wf" "$fixer_wf")"
  assert_eq "mutation ($at): a nightly restore with another list is caught" "the nightly.yml restore differs" \
    "$(path_list_verdict "$test_wf" "$d/nightly.yml" "$fixer_wf")"
  assert_eq "mutation ($at): a flake-fixer restore with another list is caught" "the flake-fixer.yml restore differs" \
    "$(path_list_verdict "$test_wf" "$nightly_wf" "$d/flake-fixer.yml")"
}

# WHICH FILES the entry holds. An entry saved under one `path:` list is
# invisible to a restore that spells another, so a drift in any of the four
# steps costs every run that step serves its cache, silently. The nightly and
# the flake fixer read this job's entries for their dependency checkouts. And
# the list is `.build` alone: the shared cache added to all four steps would
# keep them agreeing while it stored the dependency clones twice, which only
# the pin sees.
test_every_step_on_this_cache_spells_one_path_list() {
  local d at shared="$SHARED_CACHE_PATH" third='.swiftpm'
  assert_eq "the four primary steps on this cache spell one path list" "one list" "$(path_list_verdict)"
  assert_eq "and that list is $CACHE_PATH_LIST alone" "$CACHE_PATH_LIST" \
    "$(cache_path_list "$WORKFLOW" "$RESTORE_STEP_NAME")"
  d="$(mktemp -d "${TMPDIR:-/tmp}/cache-save-policy.XXXXXX")"
  FIXTURE_ROOTS+=("$d")
  # MUTATION: each of the four steps given the shared cache as well, in turn,
  # at the head of its list and then at its tail, which an extractor that reads
  # only the first entry cannot see.
  check_each_step_drift head "$shared" "$WORKFLOW" "$NIGHTLY_WORKFLOW" "$FLAKE_FIXER_WORKFLOW" \
    "$shared"$'\n'"$CACHE_PATH_LIST"
  check_each_step_drift tail "$shared" "$WORKFLOW" "$NIGHTLY_WORKFLOW" "$FLAKE_FIXER_WORKFLOW" \
    "$CACHE_PATH_LIST"$'\n'"$shared"
  # MUTATION: a step renamed out from under the check, which must not read as
  # agreement.
  replace_text "$NIGHTLY_WORKFLOW" "- name: $READ_ONLY_RESTORE_STEP_NAME" "- name: Restore the build cache" \
    > "$d/renamed.yml"
  assert_eq "mutation: a restore the check cannot find is caught" "missing the nightly.yml restore" \
    "$(path_list_verdict "$WORKFLOW" "$d/renamed.yml")"
  # MUTATION: the shared cache added to all four, at the head and then at the
  # tail, which they agree on and only the pin catches.
  for at in head tail; do
    add_cache_path "$WORKFLOW" "$RESTORE_STEP_NAME" "$shared" "$at" > "$d/$at-restore.yml"
    add_cache_path "$d/$at-restore.yml" "$SAVE_STEP_NAME" "$shared" "$at" > "$d/$at-test.yml"
    add_cache_path "$NIGHTLY_WORKFLOW" "$READ_ONLY_RESTORE_STEP_NAME" "$shared" "$at" > "$d/$at-nightly.yml"
    add_cache_path "$FLAKE_FIXER_WORKFLOW" "$READ_ONLY_RESTORE_STEP_NAME" "$shared" "$at" > "$d/$at-flake-fixer.yml"
    assert_eq "mutation ($at): the shared cache in all four steps still agrees" "one list" \
      "$(path_list_verdict "$d/$at-test.yml" "$d/$at-nightly.yml" "$d/$at-flake-fixer.yml")"
    assert_ne "mutation ($at): the shared cache in all four steps is caught by the pin" "$CACHE_PATH_LIST" \
      "$(cache_path_list "$d/$at-test.yml" "$RESTORE_STEP_NAME")"
  done
  # MUTATION: over four steps that agree on two entries, the tail mutants
  # above, each given a third between the two in turn, which an extractor that
  # reads only the first and last entries cannot see.
  check_each_step_drift second "$third" "$d/tail-test.yml" "$d/tail-nightly.yml" "$d/tail-flake-fixer.yml" \
    "$CACHE_PATH_LIST"$'\n'"$third"$'\n'"$shared"
}

# The value written on the line of the key $3 in the step named $2 of the
# workflow file $1: a step-level key (`uses`, `if`, `id`).
step_value() {
  awk -v name="      - name: $2" -v head="        $3: " '
    $0 == name { found = 1; next }
    !found { next }
    /^      - / || /^  [^ ]/ { exit }
    index($0, head) == 1 { print substr($0, length(head) + 1); exit }
  ' "$1"
}

# The names of the steps in the workflow file $1 whose `path:` list names the
# entry $2, one per line.
steps_listing_path() {
  awk -v entry="$2" '
    /^      - / { name = "(unnamed)" }
    /^      - name: / { name = substr($0, 15) }
    /^        name: / { name = substr($0, 15) }
    inpath && /^            [^ ]/ {
      line = $0; sub(/^ +/, "", line); sub(/ +$/, "", line)
      if (line == entry) print name
      next
    }
    { inpath = 0 }
    $0 == "          path: |" { inpath = 1; next }
    /^          path: / {
      line = $0; sub(/^          path: /, "", line); sub(/ +$/, "", line)
      if (line == entry) print name
    }
  ' "$1"
}

# The workflow file $1 with the text $3 replaced by $4 on each line of the step
# named $2, and nowhere else.
replace_in_step() {
  awk -v name="      - name: $2" -v old="$3" -v new="$4" '
    $0 == name { inside = 1; print; next }
    inside && (/^      - / || /^  [^ ]/) { inside = 0 }
    inside && (i = index($0, old)) { $0 = substr($0, 1, i - 1) new substr($0, i + length(old)) }
    { print }
  ' "$1"
}

# The step named $2 of the workflow file $1, from its `- name:` line to the
# blank line that ends it.
step_block() {
  awk -v name="      - name: $2" '
    $0 == name { inside = 1 }
    inside && $0 == "" { exit }
    inside { print }
  ' "$1"
}

FALLBACK_IF="\${{ steps.spm-cache.outputs.cache-matched-key == '' }}"
FALLBACK_KEY='${{ steps.spm-cache.outputs.cache-primary-key }}'

# `fallback ok` when test.yml's fallback restore is as it must be, otherwise
# the first thing wrong with it. Reads the real workflows, or the copies given
# as $1 (test.yml), $2 (nightly.yml) and $3 (flake-fixer.yml).
#
#  - It restores only: a step that also saved would store the shared cache
#    again, the 0.55 GB the current list leaves out.
#  - It runs only when the primary restore restored nothing, which
#    `cache-matched-key` alone tells: a prefix hit leaves `cache-hit` false,
#    and a fallback that ran then would unpack another entry over the one the
#    primary restored.
#  - It spells the previous list exactly, in its order, because `actions/cache`
#    hashes the list as written: any other spelling restores nothing.
#  - It looks up the primary's resolved key and the primary's prefix, so it
#    restores nothing the primary would not have restored under its own list.
#  - It comes right after the primary, whose outputs it reads, and so before
#    the repair and the #7715 wipe, which read what it restores.
#  - No other step in the three workflows spells the shared cache: the nightly
#    and the flake fixer run on schedules, normally after main's push has saved
#    under the current list, and a second step on the previous list in test.yml
#    would be one nobody removes with this one.
fallback_verdict() {
  local test_wf="${1:-$WORKFLOW}" nightly_wf="${2:-$NIGHTLY_WORKFLOW}" fixer_wf="${3:-$FLAKE_FIXER_WORKFLOW}"
  local uses keys primary_prefix next_step site file label
  uses="$(step_value "$test_wf" "$FALLBACK_STEP_NAME" uses)"
  if [[ -z "$uses" ]]; then echo "missing from test.yml"; return; fi
  if [[ "$uses" != actions/cache/restore@* ]]; then echo "not restore-only"; return; fi
  if [[ "$(step_value "$test_wf" "$FALLBACK_STEP_NAME" if)" != "$FALLBACK_IF" ]]; then
    echo "runs without a primary miss"; return
  fi
  if [[ "$(cache_path_list "$test_wf" "$FALLBACK_STEP_NAME")" != "$PREVIOUS_PATH_LIST" ]]; then
    echo "spells another path list"; return
  fi
  keys="$(restore_keys "$test_wf" "$FALLBACK_STEP_NAME")"
  primary_prefix="$(restore_keys "$test_wf" | sed -n 's/^prefix //p')"
  if [[ "$(sed -n 's/^key //p' <<<"$keys")" != "$FALLBACK_KEY" ||
        -z "$primary_prefix" ||
        "$(sed -n 's/^prefix //p' <<<"$keys")" != "$primary_prefix" ]]; then
    echo "keyed unlike the primary"; return
  fi
  next_step="$(test_job_step_names "$test_wf" | awk -v want="$RESTORE_STEP_NAME" 'found { print; exit } $0 == want { found = 1 }')"
  if [[ "$next_step" != "$FALLBACK_STEP_NAME" ]]; then echo "not right after the primary"; return; fi
  if [[ "$(steps_listing_path "$test_wf" "$SHARED_CACHE_PATH")" != "$FALLBACK_STEP_NAME" ]]; then
    echo "another test.yml step spells the shared cache"; return
  fi
  for site in "$nightly_wf|nightly.yml" "$fixer_wf|flake-fixer.yml"; do
    IFS='|' read -r file label <<<"$site"
    if [[ -n "$(steps_listing_path "$file" "$SHARED_CACHE_PATH")" ]]; then echo "also in $label"; return; fi
  done
  echo "fallback ok"
}

# THE FALLBACK. Entries saved under the previous list are invisible to the
# primary restore, so test.yml carries one more restore that reads them while
# main has no entry saved under the current list. Each property it needs fails
# silently when lost — a fallback that restores nothing, or one that saves the
# shared cache again, or one that unpacks over a primary hit, turns no run red
# — so each is checked here, with a mutant that loses it.
test_the_fallback_restore_reads_the_previous_list_and_only_on_a_miss() {
  local d
  assert_eq "test.yml's fallback restore is as it must be" "fallback ok" "$(fallback_verdict)"
  d="$(mktemp -d "${TMPDIR:-/tmp}/cache-save-policy.XXXXXX")"
  FIXTURE_ROOTS+=("$d")
  # MUTATION: the fallback renamed out from under the check, or gone.
  replace_text "$WORKFLOW" "- name: $FALLBACK_STEP_NAME" "- name: Restore the legacy cache" > "$d/renamed.yml"
  assert_eq "mutation: a fallback the check cannot find is caught" "missing from test.yml" \
    "$(fallback_verdict "$d/renamed.yml")"
  # MUTATION: the combined action, whose post step saves what it restored.
  replace_in_step "$WORKFLOW" "$FALLBACK_STEP_NAME" "actions/cache/restore@" "actions/cache@" > "$d/saves.yml"
  assert_eq "mutation: the mutant really uses the combined action" "actions/cache@v4" \
    "$(step_value "$d/saves.yml" "$FALLBACK_STEP_NAME" uses)"
  assert_eq "mutation: a fallback that also saves is caught" "not restore-only" \
    "$(fallback_verdict "$d/saves.yml")"
  # MUTATION: a gate on `cache-hit`, which a prefix hit also passes.
  replace_in_step "$WORKFLOW" "$FALLBACK_STEP_NAME" "outputs.cache-matched-key == ''" "outputs.cache-hit != 'true'" \
    > "$d/hit-gate.yml"
  assert_eq "mutation: a fallback gated on cache-hit is caught" "runs without a primary miss" \
    "$(fallback_verdict "$d/hit-gate.yml")"
  # MUTATION: no gate at all.
  replace_in_step "$WORKFLOW" "$FALLBACK_STEP_NAME" "if: $FALLBACK_IF" "" > "$d/no-gate.yml"
  assert_eq "mutation: the mutant really drops the gate" "" "$(step_value "$d/no-gate.yml" "$FALLBACK_STEP_NAME" if)"
  assert_eq "mutation: an ungated fallback is caught" "runs without a primary miss" \
    "$(fallback_verdict "$d/no-gate.yml")"
  # MUTATION: the previous list in the other order, which hashes to another
  # version and restores nothing.
  replace_in_step "$WORKFLOW" "$FALLBACK_STEP_NAME" "            .build" "            @SWAP@" > "$d/swap1.yml"
  replace_in_step "$d/swap1.yml" "$FALLBACK_STEP_NAME" "            $SHARED_CACHE_PATH" "            .build" > "$d/swap2.yml"
  replace_in_step "$d/swap2.yml" "$FALLBACK_STEP_NAME" "            @SWAP@" "            $SHARED_CACHE_PATH" > "$d/reordered.yml"
  assert_eq "mutation: the mutant really reorders the list" "$SHARED_CACHE_PATH
.build" "$(cache_path_list "$d/reordered.yml" "$FALLBACK_STEP_NAME")"
  assert_eq "mutation: the previous list reordered is caught" "spells another path list" \
    "$(fallback_verdict "$d/reordered.yml")"
  # MUTATION: the current list, which makes the step a second primary restore.
  replace_in_step "$WORKFLOW" "$FALLBACK_STEP_NAME" "            $SHARED_CACHE_PATH" "" > "$d/current.yml"
  assert_eq "mutation: the fallback on the current list is caught" "spells another path list" \
    "$(fallback_verdict "$d/current.yml")"
  # MUTATION: a fallback prefix without the build flags, which restores an
  # entry the primary's prefix would not.
  replace_in_step "$WORKFLOW" "$FALLBACK_STEP_NAME" '-flags-${{ env.CI_SWIFTPM_FLAGS }}-' '-' > "$d/prefix.yml"
  assert_eq "mutation: a fallback keyed unlike the primary is caught" "keyed unlike the primary" \
    "$(fallback_verdict "$d/prefix.yml")"
  # MUTATION: the fallback moved behind the build, past the steps that read
  # what it restores.
  move_step_to_end "$WORKFLOW" "$FALLBACK_STEP_NAME" > "$d/moved.yml"
  assert_eq "mutation: a fallback out of place is caught" "not right after the primary" \
    "$(fallback_verdict "$d/moved.yml")"
  # MUTATION: the save on the previous list too, so the shared cache is stored
  # again.
  add_cache_path "$WORKFLOW" "$SAVE_STEP_NAME" "$SHARED_CACHE_PATH" > "$d/save-shared.yml"
  assert_eq "mutation: a save spelling the shared cache is caught" "another test.yml step spells the shared cache" \
    "$(fallback_verdict "$d/save-shared.yml")"
  # MUTATION: a copy of the fallback in nightly.yml, and in flake-fixer.yml.
  { cat "$NIGHTLY_WORKFLOW"; echo; step_block "$WORKFLOW" "$FALLBACK_STEP_NAME"; } > "$d/nightly.yml"
  assert_contains "mutation: the nightly mutant really holds the copy" "$(cat "$d/nightly.yml")" "- name: $FALLBACK_STEP_NAME"
  assert_eq "mutation: a fallback in nightly.yml is caught" "also in nightly.yml" \
    "$(fallback_verdict "$WORKFLOW" "$d/nightly.yml")"
  { cat "$FLAKE_FIXER_WORKFLOW"; echo; step_block "$WORKFLOW" "$FALLBACK_STEP_NAME"; } > "$d/flake-fixer.yml"
  assert_eq "mutation: a fallback in flake-fixer.yml is caught" "also in flake-fixer.yml" \
    "$(fallback_verdict "$WORKFLOW" "$NIGHTLY_WORKFLOW" "$d/flake-fixer.yml")"
}

# --- run ---------------------------------------------------------------------

for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
  echo "--- $t"
  "$t"
done

if [[ "$FAIL" -ne 0 ]]; then
  echo "FAILED"
  exit 1
fi
echo "All cache-save-policy cases passed."
