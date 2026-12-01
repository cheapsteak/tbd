#!/usr/bin/env bash
# Tests for scripts/ci/first-party-wipe-needed.sh — run:
#   /bin/bash scripts/ci/first-party-wipe-needed.test.sh
#
# VERIFIED WITH `/bin/bash`, WHICH ON MACOS IS 3.2. A developer with Homebrew's
# bash first on `PATH` is running 5.x, where constructs 3.2 cannot parse work
# fine and then fail at RUN time from inside a command substitution, where
# `bash -n` on 5.x never sees them. Nothing here is macOS-only, though: the
# script under test drives nothing but `git`, `grep`, `awk` and shell builtins,
# so this harness joins the Linux collection in the `script-harnesses` job.
#
# THE FIXTURE REPOSITORIES MIRROR THIS PACKAGE'S REAL LAYOUT, and that is
# load-bearing rather than decorative. `Sources/TBDDaemonLib` does not exist:
# the TBDDaemonLib library target is declared with `path: "Sources/TBDDaemon"`.
# A fixture that invented the directory would let a table naming it pass every
# case here while matching nothing in the real repository — a `git diff` or
# `git rev-parse` over a path that is absent from both sides of a comparison
# reports no difference, so the wipe would silently never fire for the library
# it exists to protect. `test_compared_paths_resolve_in_this_repository` pins
# the list to the checkout the harness is running in for the same reason.
#
# ZERO BUILDS. THE ONLY REAL THINGS READ ARE THIS CHECKOUT'S GIT TREE, THE TEXT
# OF `Package.swift` AND `.github/workflows/test.yml`, AND THE SWIFT SOURCES OF
# THE LIBRARIES THE SCRIPT LISTS. `test_compared_paths_resolve_in_this_repository`
# reads the tree; the section-6 cases read the manifest, the workflow and the
# sources, writing their mutated copies to a temp directory; and the section-7
# cases run the workflow's wipe step against a stub decider and a fake
# `.build/` in a temp directory. Every other case mints a throwaway repository
# under `mktemp -d`, shaped like this one only in the paths the decision reads.
# No case reads the network, `~/tbd`, or a real `.build/`, and nothing is ever
# written outside a temp directory.
#
# THE FIXTURE REPOS ARE FENCED OFF FROM THE DEVELOPER'S GIT CONFIG. Each one
# sets its own identity and turns signing off in LOCAL config: a global
# `commit.gpgsign = true` would otherwise make every fixture commit prompt or
# fail, which has bitten this repo's suites before.
# shellcheck disable=SC2329 # test_* are dispatched dynamically via `declare -F` below
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/first-party-wipe-needed.sh"
REPO="$(cd "$HERE/../.." && pwd)"
WORKFLOW="$REPO/.github/workflows/test.yml"
PACKAGE="$REPO/Package.swift"

# Every library the script can name, in its table's order — the answer to
# every case that cannot place a change on one library.
ALL="TBDKernel TBDShared TBDDaemonLib TBDTerminalSerialization TBDGhosttyCore TBDGhosttyTerminal TBDGhosttyShaderTypes DaemonTestSupport"

FAIL=0
assert_eq()       { if [ "$2" = "$3" ]; then echo "ok   - $1"; else echo "FAIL - $1: expected [$2] got [$3]"; FAIL=1; fi; }
assert_contains() { case "$2" in *"$3"*) echo "ok   - $1" ;; *) echo "FAIL - $1: [$2] lacks [$3]" ; FAIL=1 ;; esac; }
assert_lacks()    { case "$2" in *"$3"*) echo "FAIL - $1: [$2] has [$3]"; FAIL=1 ;; *) echo "ok   - $1" ;; esac; }
mktmpd()          { mktemp -d "${TMPDIR:-/tmp}/first-party-wipe-test.XXXXXX"; }

# The fixture register is a FILE, not a variable: every fixture is minted inside
# a command substitution, so a subshell's assignment would be lost and the trap
# would reclaim nothing.
FIXTURE_LIST="$(mktmpd)/fixtures"
: > "$FIXTURE_LIST"
cleanup() {
  local dir
  while read -r dir; do
    [ -n "$dir" ] && rm -rf "$dir"
  done < "$FIXTURE_LIST"
  rm -rf "$(dirname "$FIXTURE_LIST")"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

# A throwaway repository with one commit, holding a file in each path the
# decision looks at plus two it must ignore. Echoes the directory — so every
# diagnostic in here goes to stderr, or it would be captured as part of the
# path and vanish from the log.
mkrepo() {
  local d; d="$(mktmpd)"
  echo "$d" >> "$FIXTURE_LIST"
  mkdir -p "$d/Sources/TBDKernel" "$d/Sources/TBDShared" \
           "$d/Sources/TBDDaemon/Server" \
           "$d/Sources/TBDTerminalSerialization" "$d/Sources/TBDGhosttyCore" \
           "$d/Sources/TBDGhosttyTerminal" "$d/Sources/TBDGhosttyShaderTypes/include" \
           "$d/Sources/TBDApp" "$d/Tests/DaemonTestSupport" "$d/Tests/TBDDaemonTests" \
           "$d/scripts"
  echo "public enum Kernel {}"        > "$d/Sources/TBDKernel/Kernel.swift"
  echo "public struct Shared {}"      > "$d/Sources/TBDShared/Shared.swift"
  echo "struct Router {}"             > "$d/Sources/TBDDaemon/Server/Router.swift"
  echo "struct Frame {}"              > "$d/Sources/TBDTerminalSerialization/Frame.swift"
  echo "final class Terminal {}"      > "$d/Sources/TBDGhosttyCore/Terminal.swift"
  echo "final class TerminalView {}"  > "$d/Sources/TBDGhosttyTerminal/TerminalView.swift"
  echo "struct Uniforms { int x; };"  > "$d/Sources/TBDGhosttyShaderTypes/include/ShaderTypes.h"
  echo "// entry point"               > "$d/Sources/TBDDaemon/main.swift"
  echo "struct App {}"                > "$d/Sources/TBDApp/App.swift"
  echo "enum Fixtures {}"             > "$d/Tests/DaemonTestSupport/Fixtures.swift"
  echo "import Testing"               > "$d/Tests/TBDDaemonTests/DaemonTests.swift"
  echo "// swift-tools-version:6.0"   > "$d/Package.swift"
  echo '{"pins":[]}'                  > "$d/Package.resolved"
  echo "#!/usr/bin/env python3"       > "$d/scripts/swift-safe"
  (
    cd "$d" || exit 1
    git -c init.defaultBranch=main init -q .
    git config user.email "harness@example.invalid"
    git config user.name "Wipe Harness"
    git config commit.gpgsign false
    git add -A
    git commit -q -m "base"
  ) || echo "fixture repo $d could not be created" >&2
  echo "$d"
}

# Commit a one-line change to a path inside the repo.
commit_change() {
  local repo="$1" path="$2"
  echo "// touched $RANDOM" >> "$repo/$path"
  (
    cd "$repo" || exit 1
    git add -A
    git commit -q -m "touch $path"
  )
}

# Record the marker the way the `test` job does after its build.
record_marker() {
  ( cd "$1" && /bin/bash "$SCRIPT" --record "$1/marker" ) >/dev/null 2>&1
}

# Run the decision from inside the fixture repo. Sets RUN_OUT (stdout), RUN_ERR
# (the reason line) and RUN_RC.
run_decider() {
  local repo="$1"
  RUN_OUT="$(cd "$repo" && /bin/bash "$SCRIPT" "$repo/marker" 2>"$repo/stderr.txt")"
  RUN_RC=$?
  RUN_ERR="$(cat "$repo/stderr.txt" 2>/dev/null)"
}

# A fixture with a recorded marker and then one commit per path given, decided.
decide_after_changes() {
  local repo path; repo="$(mkrepo)"
  record_marker "$repo"
  for path in "$@"; do
    commit_change "$repo" "$path"
  done
  run_decider "$repo"
}

# ---------------------------------------------------------------------------
# 1. No usable provenance — every library, whatever changed
# ---------------------------------------------------------------------------

test_absent_marker_wipes_every_library() {
  local repo; repo="$(mkrepo)"
  run_decider "$repo"
  assert_eq "an absent marker exits 0" "0" "$RUN_RC"
  assert_eq "an absent marker wipes every library" "wipe $ALL" "$RUN_OUT"
  assert_contains "the reason names the missing marker" "$RUN_ERR" "no marker at"
}

test_empty_marker_wipes_every_library() {
  local repo; repo="$(mkrepo)"
  : > "$repo/marker"
  run_decider "$repo"
  assert_eq "an empty marker wipes every library" "wipe $ALL" "$RUN_OUT"
  assert_contains "the reason says the marker is empty" "$RUN_ERR" "empty or unreadable"
}

# The other half of "empty or unreadable": a marker that is there but cannot be
# opened. Root can read a mode-000 file, so where the harness runs as root the
# case says so rather than asserting something it did not arrange.
test_unreadable_marker_wipes_every_library() {
  local repo; repo="$(mkrepo)"
  record_marker "$repo"
  chmod 000 "$repo/marker"
  if [ -r "$repo/marker" ]; then
    echo "ok   - (skipped: this user can read a mode-000 file, so unreadability cannot be staged)"
    chmod 644 "$repo/marker"
    return
  fi
  run_decider "$repo"
  chmod 644 "$repo/marker"
  assert_eq "a marker that cannot be read wipes every library" "wipe $ALL" "$RUN_OUT"
  assert_contains "the reason says the marker is unreadable" "$RUN_ERR" "empty or unreadable"
}

# A marker holding only its human-readable header decides nothing.
test_header_only_marker_wipes_every_library() {
  local repo; repo="$(mkrepo)"
  echo "# recorded at deadbeef" > "$repo/marker"
  run_decider "$repo"
  assert_eq "a marker with no fingerprint lines wipes every library" "wipe $ALL" "$RUN_OUT"
}

# A marker recorded under a different compared set — what an upgrade across a
# change to the table or the shared paths looks like from the next run's side.
# Nothing in it can be compared path by path, even where its other lines match.
test_marker_from_a_different_path_set_wipes_every_library() {
  local repo; repo="$(mkrepo)"
  record_marker "$repo"
  grep -v "^Package.resolved" "$repo/marker" > "$repo/marker.tmp"
  mv "$repo/marker.tmp" "$repo/marker"
  run_decider "$repo"
  assert_eq "a marker recorded under a different path set wipes every library" "wipe $ALL" "$RUN_OUT"
  assert_contains "the reason says the lists differ" "$RUN_ERR" "different list of compared paths"
}

# The same paths in another order is a different list too: the marker's order
# is the table's, and a reordered table is a changed table.
test_marker_with_reordered_paths_wipes_every_library() {
  local repo; repo="$(mkrepo)"
  record_marker "$repo"
  { grep '^#' "$repo/marker"; grep -v '^#' "$repo/marker" | sort -r; } > "$repo/marker.tmp"
  mv "$repo/marker.tmp" "$repo/marker"
  run_decider "$repo"
  assert_eq "a marker with its paths reordered wipes every library" "wipe $ALL" "$RUN_OUT"
}

# A compared path that no longer resolves is the shape a silent pathspec would
# swallow: the answer must be every library, said out loud.
test_removed_compared_path_wipes_every_library() {
  local repo; repo="$(mkrepo)"
  record_marker "$repo"
  (
    cd "$repo" || exit 1
    git rm -q -r Sources/TBDGhosttyShaderTypes
    git commit -q -m "remove the library"
  )
  run_decider "$repo"
  assert_eq "a compared path that vanished wipes every library" "wipe $ALL" "$RUN_OUT"
  assert_contains "the reason names the path that no longer resolves" "$RUN_ERR" \
    "Sources/TBDGhosttyShaderTypes does not resolve at HEAD"
}

# ---------------------------------------------------------------------------
# 2. A library changed since the cache was built — it and what depends on it
# ---------------------------------------------------------------------------
#
# The expected answers follow the table's dependencies, which section 6 holds
# against `Package.swift`: TBDKernel under TBDShared; TBDShared under
# TBDDaemonLib, TBDTerminalSerialization and TBDGhosttyCore;
# TBDTerminalSerialization and TBDGhosttyCore under TBDDaemonLib;
# TBDGhosttyCore and TBDGhosttyShaderTypes under TBDGhosttyTerminal;
# TBDDaemonLib under DaemonTestSupport.

# The case the per-library rule exists for: a change confined to the daemon's
# library answers it and DaemonTestSupport, the test-helper library above it,
# and leaves the libghostty libraries, which sit under TBDApp, alone.
# TBDDaemonLib's sources live under `Sources/TBDDaemon`, so this is also the
# case that goes red if the table ever names a directory the package has not
# got.
test_tbddaemonlib_change_wipes_it_and_daemontestsupport() {
  decide_after_changes "Sources/TBDDaemon/Server/Router.swift"
  assert_eq "a TBDDaemonLib change exits 0" "0" "$RUN_RC"
  assert_eq "a TBDDaemonLib change wipes TBDDaemonLib and DaemonTestSupport" \
    "wipe TBDDaemonLib DaemonTestSupport" "$RUN_OUT"
  assert_contains "the reason names the changed path" "$RUN_ERR" "Sources/TBDDaemon"
}

# `main.swift` belongs to the `TBDDaemon` executable, but it sits in
# TBDDaemonLib's directory, so its change answers TBDDaemonLib and what sits
# above it: a rebuild the library did not need, never a stale archive kept.
test_daemon_main_change_wipes_tbddaemonlib() {
  decide_after_changes "Sources/TBDDaemon/main.swift"
  assert_eq "a change to the executable's main.swift wipes TBDDaemonLib and DaemonTestSupport" \
    "wipe TBDDaemonLib DaemonTestSupport" "$RUN_OUT"
}

# DaemonTestSupport's sources live under `Tests/`, and nothing in the table
# sits above it.
test_daemontestsupport_change_wipes_only_daemontestsupport() {
  decide_after_changes "Tests/DaemonTestSupport/Fixtures.swift"
  assert_eq "a DaemonTestSupport change wipes it alone" "wipe DaemonTestSupport" "$RUN_OUT"
  assert_contains "the reason names the changed path" "$RUN_ERR" "Tests/DaemonTestSupport"
}

test_tbdshared_change_wipes_it_and_its_dependents() {
  decide_after_changes "Sources/TBDShared/Shared.swift"
  assert_eq "a TBDShared change wipes TBDShared and every library above it, not TBDKernel or TBDGhosttyShaderTypes" \
    "wipe TBDShared TBDDaemonLib TBDTerminalSerialization TBDGhosttyCore TBDGhosttyTerminal DaemonTestSupport" "$RUN_OUT"
  assert_contains "the reason names the changed path" "$RUN_ERR" "Sources/TBDShared"
}

# TBDKernel sits under TBDShared, so through it under everything but the C
# target.
test_tbdkernel_change_wipes_it_and_its_dependents() {
  decide_after_changes "Sources/TBDKernel/Kernel.swift"
  assert_eq "a TBDKernel change wipes every library but TBDGhosttyShaderTypes" \
    "wipe TBDKernel TBDShared TBDDaemonLib TBDTerminalSerialization TBDGhosttyCore TBDGhosttyTerminal DaemonTestSupport" "$RUN_OUT"
  assert_contains "the reason names the changed path" "$RUN_ERR" "Sources/TBDKernel"
}

test_tbdterminalserialization_change_wipes_it_and_its_dependents() {
  decide_after_changes "Sources/TBDTerminalSerialization/Frame.swift"
  assert_eq "a TBDTerminalSerialization change wipes it, TBDDaemonLib and DaemonTestSupport" \
    "wipe TBDDaemonLib TBDTerminalSerialization DaemonTestSupport" "$RUN_OUT"
  assert_contains "the reason names the changed path" "$RUN_ERR" "Sources/TBDTerminalSerialization"
}

test_tbdghosttycore_change_wipes_it_and_its_dependents() {
  decide_after_changes "Sources/TBDGhosttyCore/Terminal.swift"
  assert_eq "a TBDGhosttyCore change wipes it, TBDDaemonLib, TBDGhosttyTerminal and DaemonTestSupport" \
    "wipe TBDDaemonLib TBDGhosttyCore TBDGhosttyTerminal DaemonTestSupport" "$RUN_OUT"
  assert_contains "the reason names the changed path" "$RUN_ERR" "Sources/TBDGhosttyCore"
}

test_tbdghosttyterminal_change_wipes_only_tbdghosttyterminal() {
  decide_after_changes "Sources/TBDGhosttyTerminal/TerminalView.swift"
  assert_eq "a TBDGhosttyTerminal change wipes it alone" "wipe TBDGhosttyTerminal" "$RUN_OUT"
  assert_contains "the reason names the changed path" "$RUN_ERR" "Sources/TBDGhosttyTerminal"
}

test_tbdghosttyshadertypes_change_wipes_it_and_tbdghosttyterminal() {
  decide_after_changes "Sources/TBDGhosttyShaderTypes/include/ShaderTypes.h"
  assert_eq "a TBDGhosttyShaderTypes change wipes it and TBDGhosttyTerminal" \
    "wipe TBDGhosttyTerminal TBDGhosttyShaderTypes" "$RUN_OUT"
  assert_contains "the reason names the changed path" "$RUN_ERR" "Sources/TBDGhosttyShaderTypes"
}

# Two unrelated libraries changed: the union of their answers, in table order.
test_two_library_changes_wipe_the_union() {
  decide_after_changes "Sources/TBDDaemon/Server/Router.swift" "Sources/TBDGhosttyShaderTypes/include/ShaderTypes.h"
  assert_eq "TBDDaemonLib and TBDGhosttyShaderTypes changes wipe both answers" \
    "wipe TBDDaemonLib TBDGhosttyTerminal TBDGhosttyShaderTypes DaemonTestSupport" "$RUN_OUT"
}

# One corrupted id inside an otherwise intact fingerprint reads as that one
# library having changed — every other line still matching, so only the single
# differing id can decide it.
test_one_corrupted_id_wipes_that_library_and_its_dependents() {
  local repo; repo="$(mkrepo)"
  record_marker "$repo"
  sed 's|^Sources/TBDGhosttyCore .*|Sources/TBDGhosttyCore 0000000000000000000000000000000000000000|' \
    "$repo/marker" > "$repo/marker.tmp"
  mv "$repo/marker.tmp" "$repo/marker"
  run_decider "$repo"
  assert_eq "a single differing id wipes that library and its dependents" \
    "wipe TBDDaemonLib TBDGhosttyCore TBDGhosttyTerminal DaemonTestSupport" "$RUN_OUT"
  assert_contains "the reason names the one path that differs" "$RUN_ERR" "Sources/TBDGhosttyCore"
}

# A manifest change can move a library's module boundary without touching a
# single file under `Sources/`, and `scripts/swift-safe` adds flags to every
# compile command, so these three answer every library — and do so even beside
# a change that alone would answer less.
test_package_swift_change_wipes_every_library() {
  decide_after_changes "Package.swift"
  assert_eq "a Package.swift change wipes every library" "wipe $ALL" "$RUN_OUT"
  assert_contains "the reason names the manifest" "$RUN_ERR" "Package.swift"
}

test_package_resolved_change_wipes_every_library() {
  decide_after_changes "Package.resolved"
  assert_eq "a Package.resolved change wipes every library" "wipe $ALL" "$RUN_OUT"
  assert_contains "the reason names the resolved file" "$RUN_ERR" "Package.resolved"
}

test_swift_safe_change_wipes_every_library() {
  decide_after_changes "scripts/swift-safe"
  assert_eq "a scripts/swift-safe change wipes every library" "wipe $ALL" "$RUN_OUT"
  assert_contains "the reason names the wrapper" "$RUN_ERR" "scripts/swift-safe"
}

test_shared_path_beside_a_library_change_wipes_every_library() {
  decide_after_changes "Sources/TBDDaemon/Server/Router.swift" "Package.resolved"
  assert_eq "a library change beside a Package.resolved change wipes every library" "wipe $ALL" "$RUN_OUT"
}

# ---------------------------------------------------------------------------
# 3. The common case this exists for: commits that touch no library
# ---------------------------------------------------------------------------

test_app_and_tests_only_skips() {
  local repo; repo="$(mkrepo)"
  record_marker "$repo"
  commit_change "$repo" "Sources/TBDApp/App.swift"
  commit_change "$repo" "Tests/TBDDaemonTests/DaemonTests.swift"
  run_decider "$repo"
  assert_eq "a run that touched no library exits 0" "0" "$RUN_RC"
  assert_eq "a run that touched no library skips" "skip" "$RUN_OUT"
  assert_contains "the reason says what was unchanged" "$RUN_ERR" "byte-identical"
}

test_identical_tree_skips() {
  local repo; repo="$(mkrepo)"
  record_marker "$repo"
  run_decider "$repo"
  assert_eq "an untouched tree skips" "skip" "$RUN_OUT"
}

# A library restored to its recorded contents is byte-identical to it, even
# though intervening commits changed it — the decision is on content, not on
# whether a commit ever named the path.
test_reverted_library_change_skips() {
  local repo base; repo="$(mkrepo)"
  base="$(git -C "$repo" rev-parse HEAD)"
  record_marker "$repo"
  commit_change "$repo" "Sources/TBDShared/Shared.swift"
  (
    cd "$repo" || exit 1
    git checkout -q "$base" -- Sources/TBDShared/Shared.swift
    git commit -q -m "revert"
  )
  run_decider "$repo"
  assert_eq "a reverted library change skips" "skip" "$RUN_OUT"
}

# The decision must survive the commit that recorded the marker being thrown
# away, because on a `pull_request` run that is the normal course of events:
# `actions/checkout` builds an ephemeral merge commit which GitHub discards when
# the next push recomputes the merge ref. Content ids do not care.
test_skip_survives_the_recording_commit_being_discarded() {
  local repo; repo="$(mkrepo)"
  record_marker "$repo"
  commit_change "$repo" "Sources/TBDApp/App.swift"
  (
    cd "$repo" || exit 1
    # Rewrite history so the commit the marker was recorded at is unreachable,
    # exactly as a recomputed merge ref makes the previous one unreachable.
    git checkout -q --orphan rebuilt
    git add -A
    git commit -q -m "rebuilt history"
  )
  run_decider "$repo"
  assert_eq "a skip survives its recording commit being unreachable" "skip" "$RUN_OUT"
}

# ---------------------------------------------------------------------------
# 4. Recording refuses rather than lying
# ---------------------------------------------------------------------------

test_record_writes_every_compared_path() {
  local repo; repo="$(mkrepo)"
  record_marker "$repo"
  assert_eq "the marker carries one line per compared path, in --list-paths order" \
    "$(/bin/bash "$SCRIPT" --list-paths)" "$(grep -v '^#' "$repo/marker" | awk '{ print $1 }')"
  assert_contains "the marker names TBDDaemonLib's source directory" \
    "$(cat "$repo/marker")" "Sources/TBDDaemon "
}

test_record_writes_nothing_when_a_path_does_not_resolve() {
  local repo; repo="$(mkrepo)"
  (
    cd "$repo" || exit 1
    git rm -q -r Sources/TBDShared
    git commit -q -m "remove the library"
  )
  record_marker "$repo"
  if [ -f "$repo/marker" ]; then
    echo "FAIL - a tree that cannot be described was recorded anyway"
    FAIL=1
  else
    echo "ok   - a tree that cannot be described records nothing, so the next run wipes"
  fi
}

# A marker the decision step never consumed belongs to the artifacts the cache
# restored, not to this run — overwriting it would claim a consistency this run
# never established. The workflow never reaches its recording step in that
# shape, since that step carries no condition and so runs only after every step
# before it succeeded; the guard is what makes the script safe to call from
# anywhere, including by hand on a machine whose `.build/` it did not build.
test_record_leaves_an_unread_marker_alone() {
  local repo before after; repo="$(mkrepo)"
  record_marker "$repo"
  before="$(cat "$repo/marker")"
  commit_change "$repo" "Sources/TBDShared/Shared.swift"
  record_marker "$repo"
  after="$(cat "$repo/marker")"
  assert_eq "an unconsumed marker is left exactly as it was" "$before" "$after"
  # And it still decides for the artifacts it describes, which have now diverged.
  run_decider "$repo"
  assert_contains "the untouched marker still reports the divergence" "$RUN_OUT" "wipe TBDShared"
}

# The list is only meaningful if it names paths this package actually has: a
# path absent from both sides of a comparison reports no difference forever.
test_compared_paths_resolve_in_this_repository() {
  local out rc
  out="$(/bin/bash "$SCRIPT" --record "$(dirname "$FIXTURE_LIST")/repo-marker" 2>&1)"
  rc=$?
  assert_eq "recording against this checkout exits 0" "0" "$rc"
  assert_contains "every compared path resolves in this repository" "$out" \
    "Recorded the first-party source fingerprint"
  assert_contains "TBDKernel resolves here" "$out" "Sources/TBDKernel "
  assert_contains "TBDShared resolves here" "$out" "Sources/TBDShared "
  assert_contains "TBDDaemonLib's source directory resolves here" "$out" "Sources/TBDDaemon "
  assert_contains "TBDGhosttyCore resolves here" "$out" "Sources/TBDGhosttyCore "
  assert_contains "TBDGhosttyTerminal resolves here" "$out" "Sources/TBDGhosttyTerminal "
  assert_contains "TBDGhosttyShaderTypes resolves here" "$out" "Sources/TBDGhosttyShaderTypes "
  assert_contains "DaemonTestSupport resolves here" "$out" "Tests/DaemonTestSupport "
  assert_contains "scripts/swift-safe resolves here" "$out" "scripts/swift-safe "
}

# ---------------------------------------------------------------------------
# 5. The invocation surface
# ---------------------------------------------------------------------------

test_missing_argument_is_refused() {
  local repo; repo="$(mkrepo)"
  RUN_OUT="$(cd "$repo" && /bin/bash "$SCRIPT" 2>"$repo/stderr.txt")"
  RUN_RC=$?
  RUN_ERR="$(cat "$repo/stderr.txt")"
  assert_eq "a missing marker path exits 64" "64" "$RUN_RC"
  assert_eq "a refusal decides nothing" "" "$RUN_OUT"
  assert_contains "the refusal states its usage" "$RUN_ERR" "usage:"
}

test_unknown_option_is_refused() {
  local repo; repo="$(mkrepo)"
  RUN_OUT="$(cd "$repo" && /bin/bash "$SCRIPT" --wat "$repo/marker" 2>"$repo/stderr.txt")"
  RUN_RC=$?
  assert_eq "an unknown option exits 64" "64" "$RUN_RC"
  assert_eq "an unknown option decides nothing" "" "$RUN_OUT"
}

# The two listings the harnesses read: the table, one row per library, and the
# compared paths, which are the table's directories in table order followed by
# the paths every library is built from.
test_the_listings_describe_the_table() {
  local modules paths rows
  modules="$(/bin/bash "$SCRIPT" --list-modules)"
  paths="$(/bin/bash "$SCRIPT" --list-paths)"
  rows="$(printf '%s\n' "$modules" | awk 'END { print NR }')"
  assert_eq "--list-modules names every library, in table order" \
    "$ALL" "$(printf '%s\n' "$modules" | awk '{ printf "%s%s", sep, $1; sep = " " }')"
  assert_contains "--list-modules gives TBDDaemonLib its real directory" "$modules" \
    "TBDDaemonLib Sources/TBDDaemon "
  assert_contains "--list-modules gives DaemonTestSupport its directory under Tests/" "$modules" \
    "DaemonTestSupport Tests/DaemonTestSupport "
  assert_eq "--list-paths begins with the table's directories" \
    "$(printf '%s\n' "$modules" | awk '{ print $2 }')" "$(printf '%s\n' "$paths" | head -n "$rows")"
  assert_eq "--list-paths ends with what every library is built from" \
    "Package.swift Package.resolved scripts/swift-safe" \
    "$(printf '%s\n' "$paths" | tail -n +"$((rows + 1))" | tr '\n' ' ' | sed 's/ $//')"
}

# ---------------------------------------------------------------------------
# 6. The table against the wipe step, the manifest and the sources
# ---------------------------------------------------------------------------
#
# The per-library rule is only as sound as the table's rows and dependencies,
# and they live apart from what they describe: the module list in the
# workflow's wipe step, the targets `Package.swift` declares, and the imports
# in each library's sources. A row the step does not list gets a `wipe` answer
# naming it on exactly the run that changes it and keeps its stale objects
# anyway, which is the #7715 condition left in place. A dependency the table
# leaves out is a library that keeps its archive while a module it imports is
# re-emitted underneath it — the same condition, reached one level up — and so
# is a library target above a row that is no row itself, since the answer only
# ever names rows. So the table is read through `--list-modules` and checked
# against all three, and every library target the manifest declares is checked
# against the table.
#
# The manifest is read by a line parser, not by SwiftPM, so that this harness
# can run where there is no Swift toolchain; a declaration or a dependency it
# does not recognise turns this red rather than dropping out of the comparison.
# A target declared outside the package's `targets: [` list, or added to it
# after the package is declared, can escape both it and the separate reader of
# target names, so every such declaration turns this red too.

WIPE_STEP_NAME='Force-rebuild first-party libraries (workaround SPM #7715)'

# The wipe step's `run:` block, dedented, read from WORKFLOW or from the
# workflow file given as $1 (a mutated copy, in the cases below).
wipe_step_script() {
  awk -v name="      - name: $WIPE_STEP_NAME" '
    $0 == name { found = 1; next }
    found && /^      - / { exit }
    found && $0 == "        run: |" { inrun = 1; next }
    inrun {
      if ($0 == "") { print ""; next }
      if ($0 !~ /^          /) { exit }
      print substr($0, 11)
    }
  ' "${1:-$WORKFLOW}"
}

# The libraries the wipe step knows, one per line, read from its
# `all_modules=` line.
wiped_modules() {
  wipe_step_script "${1:-$WORKFLOW}" | awk '
    /^all_modules="/ {
      sub(/^all_modules="/, ""); sub(/".*$/, "")
      n = split($0, m, " ")
      for (i = 1; i <= n; i++) print m[i]
      exit
    }
  '
}

# Every target PACKAGE (or the manifest given as $1) declares, one line each:
# `<kind> <name> <path> [<dependency> ...]`. The kind is the declaration's
# (`target`, `executableTarget`, `testTarget`, `binaryTarget`, …); the path is
# its `path:` argument or SwiftPM's default; the dependencies are the targets it
# names, a `.product(...)` on one line being an external one and left out. A
# dependency entry in any other form — `.target(name:)`, `.byName(name:)`, a
# condition, a `.product(` split over lines — is printed as `?`, and so is a
# `dependencies:` value that is no list literal opened on its own line — a
# variable, a concatenation, a list that opens on the next line — so the check
# below cannot read it as agreement, or as no dependencies at all.
#
# It reads a declaration that opens on a line of its own and closes with a `)`
# at the opener's indentation, which is how this manifest writes every one, and
# takes `name:` and `path:` only from lines those labels start. Lines outside a
# declaration it recognised are ignored, so a missed declaration cannot lend its
# `path:` or its dependencies to the one before it. A declaration written any
# other way is missed, which the `unmatched` check below turns red.
manifest_targets() {
  awk '
    function flush(  p) {
      if (kind != "" && name != "") {
        p = path
        if (p == "") p = (kind == "testTarget" ? "Tests/" : "Sources/") name
        print kind, name, p deps
      }
      kind = ""; name = ""; path = ""; deps = ""; indeps = 0
    }
    function adddep(item) {
      sub(/[ \t]*\/\/.*$/, "", item)
      sub(/^[ \t]+/, "", item)
      sub(/[ \t]*,?[ \t]*$/, "", item)
      if (item == "") return
      if (item ~ /^"[A-Za-z0-9_]+"$/) { gsub(/"/, "", item); deps = deps " " item; return }
      if (item ~ /^\.product\(.*\)$/) return
      deps = deps " ?"
    }
    indeps {
      if ($0 ~ /^[ \t]*\],?[ \t]*$/) { indeps = 0; next }
      adddep($0)
      next
    }
    /^[ \t]*\.[A-Za-z]+\([ \t]*$/ {
      flush()
      kind = $1; sub(/^\./, "", kind); sub(/\($/, "", kind)
      match($0, /^[ \t]*/)
      closer = "^" substr($0, 1, RLENGTH) "\\),?[ \t]*$"
      next
    }
    kind != "" && $0 ~ closer { flush(); next }
    kind != "" && /^[ \t]*dependencies: \[/ {
      line = $0
      sub(/^[ \t]*dependencies: \[/, "", line)
      if (line ~ /^[ \t]*$/) { indeps = 1; next }
      if (line !~ /\],?[ \t]*$/) { deps = deps " ?"; next }
      sub(/\],?[ \t]*$/, "", line)
      n = split(line, items, ",")
      for (i = 1; i <= n; i++) adddep(items[i])
      next
    }
    kind != "" && /^[ \t]*dependencies:/ { deps = deps " ?"; next }
    kind != "" && name == "" && /^[ \t]*name: "/ {
      name = $0; sub(/^[ \t]*name: "/, "", name); sub(/".*/, "", name); next
    }
    kind != "" && /^[ \t]*path: "/ {
      path = $0; sub(/^[ \t]*path: "/, "", path); sub(/".*/, "", path); next
    }
    END { flush() }
  ' "${1:-$PACKAGE}"
}

# Every target name PACKAGE (or the manifest given as $1) declares, one per
# line, read apart from `manifest_targets` so that a declaration that parser
# misses still shows here: the `name:` argument that starts a line, or that
# follows a declaration's opening parenthesis on the same line, anywhere inside
# the package's `targets:` list. A `.product(name:)` dependency is left out, and
# a `.target(name:)` or `.byName(name:)` dependency names a target declared
# anyway.
declared_targets() {
  awk '
    /^[ \t]*targets: \[/ { intargets = 1; next }
    intargets && /^[ \t]*(\.[A-Za-z]+\([ \t]*)?name:[ \t]*"/ && !/^[ \t]*\.product\(/ {
      line = $0; sub(/^[^"]*"/, "", line); sub(/".*$/, "", line); print line
    }
  ' "${1:-$PACKAGE}"
}

# Every line of PACKAGE (or the manifest given as $1) outside the package's
# `targets: [` list that calls a target declaration — `.target(`,
# `.testTarget(`, `.executableTarget(`, `.systemLibrary(` or `.binaryTarget(` —
# or adds to that list after the fact (`targets.append`, `targets.insert`,
# `targets +=`, `targets =`), one `outside: <line>` each, `//` comments
# stripped. The readers above can miss such a target — the parser reads only a
# declaration that opens a line of its own, the name reader only lines from
# `targets: [` on that start with a declaration or a `name:` — so a target
# bound to a `let` above the package and named in the list, or one added by
# `package.targets.append(...)`, is one neither of them reads, and `unread`
# would pass without it. The list runs from the first line that is
# `targets: [` alone to the next `]` at that line's indentation; a manifest
# with no such line has every line outside it.
declarations_outside_targets() {
  awk '
    !seen && /^[ \t]*targets: \[[ \t]*$/ {
      seen = 1; inlist = 1
      match($0, /^[ \t]*/)
      closer = "^" substr($0, 1, RLENGTH) "],?[ \t]*$"
      next
    }
    inlist { if ($0 ~ closer) inlist = 0; next }
    {
      code = $0
      sub(/\/\/.*$/, "", code)
      if (code ~ /\.(target|testTarget|executableTarget|systemLibrary|binaryTarget)\(/ ||
          code ~ /targets[ \t]*[+]?=|targets\.(append|insert)\(/) {
        sub(/^[ \t]+/, "", code); sub(/[ \t]+$/, "", code)
        print "outside: " code
      }
    }
  ' "${1:-$PACKAGE}"
}

# Whether $1 is one of the newline-separated lines of $2.
is_listed() {
  case "
$2
" in
    *"
$1
"*) return 0 ;;
  esac
  return 1
}

# The words of $1, sorted, space-separated.
sorted_words() {
  # shellcheck disable=SC2086 # split into words on purpose
  printf '%s\n' $1 | LC_ALL=C sort -u | awk 'NF { printf "%s%s", sep, $0; sep = " " }'
}

# Every target the manifest rows in $1 reach from target $2 through declared
# dependencies, directly or transitively, one per line.
manifest_closure() {
  local rows="$1" todo="$2" seen=" " cur dep
  while [ -n "$todo" ]; do
    # shellcheck disable=SC2086 # split the queue into words on purpose
    set -- $todo
    cur="$1"; shift; todo="$*"
    for dep in $(printf '%s\n' "$rows" | awk -v n="$cur" '$2 == n { for (i = 4; i <= NF; i++) if ($i != "?") print $i; exit }'); do
      case "$seen" in
        *" $dep "*) ;;
        *) seen="$seen$dep "; todo="$todo $dep" ;;
      esac
    done
  done
  # shellcheck disable=SC2086 # one name per line
  printf '%s\n' $seen
}

# The modules the Swift files under directory $1 import, one per line, sorted
# and unique — `import X`, `@testable import X`, `internal import X`,
# `@preconcurrency public import X`, `import struct X.Y` and the like all give
# `X`.
imports_under() {
  [ -d "$1" ] || return 0
  grep -rhE --include='*.swift' \
    '^[[:space:]]*(@[A-Za-z_]+(\([^)]*\))?[[:space:]]+)*((public|package|internal|fileprivate|private)[[:space:]]+)?import[[:space:]]+' "$1" 2>/dev/null \
    | sed -E 's/^[[:space:]]*(@[A-Za-z_]+(\([^)]*\))?[[:space:]]+)*((public|package|internal|fileprivate|private)[[:space:]]+)?import[[:space:]]+((typealias|struct|class|enum|protocol|let|var|func)[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*).*/\7/' \
    | LC_ALL=C sort -u
}

# One `undeclared <library> imports <module>` line for each module the Swift
# files under directory $2 import that is a target the manifest declares (one
# per line in $4) but neither library $1 nor a target its declared dependencies
# reach (one per line in $3).
undeclared_imports() {
  local allowed imp
  allowed=" $1 $(printf '%s\n' "$3" | tr '\n' ' ')"
  for imp in $(imports_under "$2"); do
    is_listed "$imp" "$4" || continue
    case "$allowed" in
      *" $imp "*) ;;
      *) echo "undeclared $1 imports $imp" ;;
    esac
  done
}

# Where the script's table, the wipe step's module list, the manifest and the
# libraries' own imports disagree, one line per disagreement, or nothing. Reads
# WORKFLOW, PACKAGE, this checkout's sources and SCRIPT's table, or the
# workflow file given as $1, the manifest given as $2, the source root given as
# $3 and the table of the script given as $4.
#   `unwiped <module>` – a row the wipe step does not list;
#   `uncompared <module>` – a library the wipe step lists that is no row;
#   `unread <target>` – a target the manifest declares that the parser did
#     not read, so no check below can see it;
#   `outside: <line>` – a manifest line that declares a target outside the
#     `targets: [` list, or adds to that list after the fact, where both
#     readers can miss the target and `unread` cannot vouch for it;
#   `unmatched <module>` – a row the manifest declares no library target for,
#     at the row's directory;
#   `shared <path>` – a row's directory more than one library target claims;
#   `unparsed <module>` – a row whose manifest dependencies the parser could
#     not read;
#   `uncovered <module> <dependency>` – a first-party dependency that is no
#     row, so a change to it would never be compared;
#   `deps <module>: …` – a row whose dependencies differ from the manifest's
#     first-party ones (a binary target is pinned by `Package.swift` and
#     leaves the comparison);
#   `undeclared <module> imports <module>` – a source file importing a
#     first-party module its declared dependencies do not reach;
#   `unlisted <library>` – a library target that is no row but depends on one,
#     directly or transitively, so the answer never names it when a row below
#     it is re-emitted.
# `unparsed` and `undeclared` are reported for every library target the
# manifest declares, rows and the rest alike: for a library that is no row, a
# dependency the parser cannot read or an import the manifest leaves out may
# be the edge that puts it above a row.
table_drift() {
  local workflow="${1:-$WORKFLOW}" manifest="${2:-$PACKAGE}" root="${3:-$REPO}" script="${4:-$SCRIPT}"
  local table modules rows targets names name path deps mdeps claims dep kind fp closure
  table="$(/bin/bash "$script" --list-modules)"
  modules="$(wiped_modules "$workflow")"
  rows="$(manifest_targets "$manifest")"
  targets="$(printf '%s\n' "$rows" | awk '{ print $2 }')"
  names="$(printf '%s\n' "$table" | awk '{ print $1 }')"
  for name in $names; do
    is_listed "$name" "$modules" || echo "unwiped $name"
  done
  for name in $modules; do
    is_listed "$name" "$names" || echo "uncompared $name"
  done
  for name in $(declared_targets "$manifest"); do
    is_listed "$name" "$targets" || echo "unread $name"
  done
  declarations_outside_targets "$manifest"
  while read -r name path deps; do
    [ -n "$name" ] || continue
    if [ -z "$(printf '%s\n' "$rows" | awk -v n="$name" -v p="$path" '$1 == "target" && $2 == n && $3 == p')" ]; then
      echo "unmatched $name"
      continue
    fi
    claims="$(printf '%s\n' "$rows" | awk -v p="$path" '$1 == "target" && $3 == p { n++ } END { print n + 0 }')"
    [ "$claims" -eq 1 ] || echo "shared $path"
    mdeps="$(printf '%s\n' "$rows" | awk -v n="$name" '$1 == "target" && $2 == n { for (i = 4; i <= NF; i++) print $i; exit }')"
    if is_listed "?" "$mdeps"; then
      echo "unparsed $name"
      continue
    fi
    fp=""
    for dep in $mdeps; do
      kind="$(printf '%s\n' "$rows" | awk -v n="$dep" '$2 == n { print $1; exit }')"
      [ "$kind" = "binaryTarget" ] && continue
      fp="$fp $dep"
      is_listed "$dep" "$names" || echo "uncovered $name $dep"
    done
    if [ "$(sorted_words "$fp")" != "$(sorted_words "$deps")" ]; then
      echo "deps $name: Package.swift [$(sorted_words "$fp")], table [$(sorted_words "$deps")]"
    fi
    undeclared_imports "$name" "$root/$path" "$(manifest_closure "$rows" "$name")" "$targets"
  done <<EOF
$table
EOF
  while read -r kind name path mdeps; do
    [ "$kind" = target ] || continue
    is_listed "$name" "$names" && continue
    case " $mdeps " in
      *" ? "*) echo "unparsed $name"; continue ;;
    esac
    closure="$(manifest_closure "$rows" "$name")"
    for dep in $closure; do
      if is_listed "$dep" "$names"; then
        echo "unlisted $name"
        break
      fi
    done
    undeclared_imports "$name" "$root/$path" "$closure" "$targets"
  done <<EOF
$rows
EOF
}

# A copy of the manifest given as $1 with the line $3 added as the first
# dependency of target $2, written to stdout.
add_dependency() {
  awk -v t="$2" -v add="$3" '
    { print }
    $0 ~ "^[ \t]*name: \"" t "\",[ \t]*$" { want = 1; next }
    want && /^[ \t]*dependencies: \[[ \t]*$/ { print add; want = 0 }
  ' "$1"
}

test_the_table_matches_the_wipe_step_and_the_manifest() {
  local d
  # Each reader has to have found what it looks for, or the comparisons below
  # could pass on empty lists agreeing with each other.
  assert_contains "Package.swift reads as TBDDaemonLib at its real directory, with its dependencies" \
    "$(manifest_targets)" "target TBDDaemonLib Sources/TBDDaemon TBDShared TBDKernel TBDTerminalSerialization TBDGhosttyCore"
  assert_contains "Package.swift reads DaemonTestSupport as a library under Tests/, with its dependencies" \
    "$(manifest_targets)" "target DaemonTestSupport Tests/DaemonTestSupport TBDDaemonLib TBDShared TBDKernel"
  assert_contains "Package.swift reads TestSupport as a library that is no row" \
    "$(manifest_targets)" "target TestSupport Tests/TestSupport"
  assert_contains "Package.swift reads GhosttyVt as a binary target" "$(manifest_targets)" "binaryTarget GhosttyVt"
  assert_eq "Package.swift's target names are read apart from the parser, every one of them" \
    "$(declared_targets | LC_ALL=C sort)" "$(manifest_targets | awk '{ print $2 }' | LC_ALL=C sort)"
  assert_contains "the separate reader found a library under Tests/" "$(declared_targets)" "DaemonTestSupport"
  assert_eq "the wipe step's module list was read" "$ALL" "$(wiped_modules | tr '\n' ' ' | sed 's/ $//')"
  assert_contains "TBDDaemonLib's imports were read" "$(imports_under "$REPO/Sources/TBDDaemon")" "TBDShared"
  assert_eq "the table, the wipe step, the manifest and the imports agree" "" "$(table_drift)"
  d="$(mktmpd)"
  echo "$d" >> "$FIXTURE_LIST"
  # MUTATION: a row dropped from the wipe step.
  sed '/^ *all_modules="/s/ TBDTerminalSerialization / /' "$WORKFLOW" > "$d/unwiped.yml"
  assert_eq "mutation: a row the wipe step does not list is caught" \
    "unwiped TBDTerminalSerialization" "$(table_drift "$d/unwiped.yml")"
  # MUTATION: a library added to the wipe step that is no row.
  sed '/^ *all_modules="/s/TBDDaemonLib /TBDDaemonLib TBDAppIcon /' "$WORKFLOW" > "$d/uncompared.yml"
  assert_eq "mutation: a wipe step entry that is no row is caught" \
    "uncompared TBDAppIcon" "$(table_drift "$d/uncompared.yml")"
  # MUTATION: a dependency between two rows that the table lacks.
  add_dependency "$PACKAGE" TBDGhosttyTerminal '                "TBDTerminalSerialization",' > "$d/edge.swift"
  assert_eq "mutation: a manifest edge the table lacks is caught" \
    "deps TBDGhosttyTerminal: Package.swift [TBDGhosttyCore TBDGhosttyShaderTypes TBDTerminalSerialization], table [TBDGhosttyCore TBDGhosttyShaderTypes]" \
    "$(table_drift "$WORKFLOW" "$d/edge.swift")"
  # MUTATION: a dependency on a library that is no row, whose changes would
  # never be compared.
  add_dependency "$PACKAGE" TBDGhosttyCore '                "TBDAppIcon",' > "$d/uncovered.swift"
  assert_contains "mutation: a dependency on a library outside the table is caught" \
    "$(table_drift "$WORKFLOW" "$d/uncovered.swift")" "uncovered TBDGhosttyCore TBDAppIcon"
  # MUTATION: a dependency written in a form the parser does not read.
  awk '
    /^[ \t]*name: "TBDGhosttyCore",/ { want = 1 }
    want && /^[ \t]*"TBDShared",/ { sub(/"TBDShared",/, ".target(name: \"TBDShared\"),"); want = 0 }
    { print }
  ' "$PACKAGE" > "$d/unparsed.swift"
  assert_eq "mutation: a dependency the parser cannot read is caught" \
    "unparsed TBDGhosttyCore" "$(table_drift "$WORKFLOW" "$d/unparsed.swift")"
  # MUTATION: a declaration the parser misses — its opener carries a trailing
  # comment — so the manifest seems to declare no such library.
  awk '
    NR > 1 {
      if ($0 ~ /^[ \t]*name: "TBDTerminalSerialization"/) sub(/\($/, "( // a comment the parser does not expect", held)
      print held
    }
    { held = $0 }
    END { print held }
  ' "$PACKAGE" > "$d/missed.swift"
  assert_eq "mutation: a row the manifest parser misses is caught" \
    "$(printf 'unread TBDTerminalSerialization\nunmatched TBDTerminalSerialization')" \
    "$(table_drift "$WORKFLOW" "$d/missed.swift")"
  # MUTATION: the same miss on a library that is no row and sits above one —
  # TestSupport, which declares no dependencies, given a list of its own on
  # TBDShared, behind an opener the parser does not read — which only the
  # separate reader of target names can see.
  awk '
    { print }
    /^[ \t]*name: "TestSupport",[ \t]*$/ { print "            dependencies: [\"TBDShared\"]," }
  ' "$PACKAGE" | awk '
    NR > 1 {
      if ($0 ~ /^[ \t]*name: "TestSupport"/) sub(/\($/, "( // a comment the parser does not expect", held)
      print held
    }
    { held = $0 }
    END { print held }
  ' > "$d/hidden.swift"
  assert_eq "mutation: a library above a row that the parser misses is caught" \
    "unread TestSupport" "$(table_drift "$WORKFLOW" "$d/hidden.swift")"
  # MUTATION: a target bound to a `let` above the package and named in its
  # `targets: [` list, which neither reader reads, so `unread` is silent.
  awk '
    /^let package = Package\(/ {
      print "let extraTarget: Target = .target("
      print "    name: \"TBDExtra\","
      print "    dependencies: [\"TBDShared\"]"
      print ")"
    }
    { print }
    /^    targets: \[[ \t]*$/ { print "        extraTarget," }
  ' "$PACKAGE" > "$d/bound.swift"
  assert_eq "mutation: a target declared outside the targets list is caught" \
    "outside: let extraTarget: Target = .target(" "$(table_drift "$WORKFLOW" "$d/bound.swift")"
  # MUTATION: targets added to the list after the package is declared.
  { cat "$PACKAGE"; printf '%s\n' 'package.targets.append(extraTarget)' 'package.targets += [otherTarget]'; } > "$d/appended.swift"
  assert_eq "mutation: targets added to the list after the fact are caught" \
    "$(printf 'outside: package.targets.append(extraTarget)\noutside: package.targets += [otherTarget]')" \
    "$(table_drift "$WORKFLOW" "$d/appended.swift")"
  # MUTATION: a `dependencies:` value that is no list literal, on a row the
  # table gives no dependencies, which a parser reading it as empty would pass.
  awk '
    { print }
    /^[ \t]*name: "TBDKernel",[ \t]*$/ { print "            dependencies: kernelDependencies," }
  ' "$PACKAGE" > "$d/variable.swift"
  assert_eq "mutation: a dependencies: value that is no list is caught" \
    "unparsed TBDKernel" "$(table_drift "$WORKFLOW" "$d/variable.swift")"
  # MUTATION: a source file importing a first-party module its declared
  # dependencies do not reach — an edge the manifest itself leaves out.
  mkdir -p "$d/root/Sources/TBDGhosttyCore"
  printf 'import Foundation\n@preconcurrency import TBDTerminalSerialization\n' > "$d/root/Sources/TBDGhosttyCore/Bad.swift"
  assert_eq "mutation: an import the manifest does not declare is caught" \
    "undeclared TBDGhosttyCore imports TBDTerminalSerialization" "$(table_drift "$WORKFLOW" "$PACKAGE" "$d/root")"
  # MUTATION: the same, through imports carrying an access-level modifier.
  mkdir -p "$d/access/Sources/TBDShared" "$d/access/Sources/TBDGhosttyCore"
  printf '@preconcurrency internal import TBDDaemonLib\n' > "$d/access/Sources/TBDShared/Bad.swift"
  printf 'public import TBDTerminalSerialization\n' > "$d/access/Sources/TBDGhosttyCore/Bad.swift"
  assert_eq "mutation: an undeclared import with an access-level modifier is caught" \
    "$(printf 'undeclared TBDShared imports TBDDaemonLib\nundeclared TBDGhosttyCore imports TBDTerminalSerialization')" \
    "$(table_drift "$WORKFLOW" "$PACKAGE" "$d/access")"
  # MUTATION: DaemonTestSupport dropped from the table and the wipe step alike,
  # which no comparison of the rows against each other can see: it is the
  # library above TBDDaemonLib that would keep its archive.
  grep -v '^  "DaemonTestSupport ' "$SCRIPT" > "$d/script.sh"
  sed '/^ *all_modules="/s/ DaemonTestSupport"/"/' "$WORKFLOW" > "$d/unlisted.yml"
  assert_eq "mutation: the mutated table and wipe step leave DaemonTestSupport out" \
    "$(printf '%s\n' "$ALL" | tr ' ' '\n' | grep -v '^DaemonTestSupport$')" \
    "$(/bin/bash "$d/script.sh" --list-modules | awk '{ print $1 }')"
  assert_eq "mutation: a library above a row that is no row is caught" \
    "unlisted DaemonTestSupport" "$(table_drift "$d/unlisted.yml" "$PACKAGE" "$REPO" "$d/script.sh")"
  # MUTATION: libraries above a row in the manifest — TestSupport directly on
  # TBDShared, and TerminalCorpus through TestSupport. Neither declares
  # dependencies, so each is given a list of its own.
  awk '
    { print }
    /^[ \t]*name: "TestSupport",[ \t]*$/ { print "            dependencies: [\"TBDShared\"]," }
    /^[ \t]*name: "TerminalCorpus",[ \t]*$/ { print "            dependencies: [\"TestSupport\"]," }
  ' "$PACKAGE" > "$d/above.swift"
  assert_eq "mutation: libraries above a row, directly and transitively, are caught" \
    "$(printf 'unlisted TestSupport\nunlisted TerminalCorpus')" "$(table_drift "$WORKFLOW" "$d/above.swift")"
}

# ---------------------------------------------------------------------------
# 7. The wipe step removes what the answer names, and everything otherwise
# ---------------------------------------------------------------------------
#
# The step's parse is the last guard: whatever the decider prints, the step
# removes either exactly the libraries a well-formed answer names or all of
# them. So the step's own shell, read out of the workflow, is run here against
# a stub decider in a temp directory holding a fake `.build/`, under `bash -e`,
# as GitHub runs a step with no `shell:`.

# Runs the wipe step with a decider that prints $1 (nothing, when it is empty)
# and exits $2 (default 0), over a `.build/` holding artifacts for every
# library the step lists and for TBDApp. Sets STEP_RC, STEP_LOG, STEP_REMOVED
# (the libraries whose artifacts are gone, in list order), STEP_APP (`kept` or
# `gone`) and STEP_MARKER (`present` or `gone`).
run_wipe_step() {
  local answer="$1" status="${2:-0}" d m debug
  d="$(mktmpd)"
  echo "$d" >> "$FIXTURE_LIST"
  debug="$d/.build/arm64-apple-macosx/debug"
  mkdir -p "$d/scripts/ci" "$debug/Modules"
  if [ -n "$answer" ]; then printf '%s\n' "$answer"; fi > "$d/answer"
  printf "cat '%s'\nexit %s\n" "$d/answer" "$status" > "$d/scripts/ci/first-party-wipe-needed.sh"
  for m in $(wiped_modules) TBDApp; do
    mkdir -p "$debug/$m.build" "$debug/Modules/$m.swiftmodule"
    : > "$debug/$m.build/$m.o"
  done
  echo "# recorded" > "$d/.build/tbd-first-party-fingerprint"
  wipe_step_script > "$d/step.sh"
  STEP_LOG="$(cd "$d" && bash -e "$d/step.sh" 2>&1)"
  STEP_RC=$?
  STEP_REMOVED=""
  for m in $(wiped_modules); do
    if [ ! -e "$debug/$m.build" ] && [ ! -e "$debug/Modules/$m.swiftmodule" ]; then
      STEP_REMOVED="$STEP_REMOVED $m"
    fi
  done
  STEP_REMOVED="${STEP_REMOVED# }"
  if [ -e "$debug/TBDApp.build" ]; then STEP_APP=kept; else STEP_APP=gone; fi
  if [ -e "$d/.build/tbd-first-party-fingerprint" ]; then STEP_MARKER=present; else STEP_MARKER=gone; fi
}

# What every case below shares: the step succeeded, consumed the marker, and
# left a module no answer can name alone.
assert_step_ran() {
  assert_eq "$1: the step exits 0" "0" "$STEP_RC"
  assert_eq "$1: the marker is consumed" "gone" "$STEP_MARKER"
  assert_eq "$1: TBDApp is never touched" "kept" "$STEP_APP"
}

test_the_wipe_step_keeps_everything_on_skip() {
  run_wipe_step "skip"
  assert_step_ran "skip"
  assert_eq "skip removes nothing" "" "$STEP_REMOVED"
}

test_the_wipe_step_removes_only_the_named_libraries() {
  run_wipe_step "wipe TBDDaemonLib"
  assert_step_ran "wipe TBDDaemonLib"
  assert_eq "wipe TBDDaemonLib removes TBDDaemonLib alone" "TBDDaemonLib" "$STEP_REMOVED"
  assert_lacks "a well-formed answer raises no warning" "$STEP_LOG" "::warning::"
  run_wipe_step "wipe TBDGhosttyTerminal TBDGhosttyShaderTypes"
  assert_step_ran "wipe two libraries"
  assert_eq "an answer naming two libraries removes those two" \
    "TBDGhosttyTerminal TBDGhosttyShaderTypes" "$STEP_REMOVED"
  run_wipe_step "wipe $ALL"
  assert_step_ran "wipe every library"
  assert_eq "an answer naming every library removes every library" "$ALL" "$STEP_REMOVED"
  assert_lacks "naming every library raises no warning" "$STEP_LOG" "::warning::"
}

test_the_wipe_step_removes_everything_on_an_answer_it_does_not_recognise() {
  local answer
  for answer in "wipe" "wipe " "" "wipe TBDDaemonLib TBDAppIcon" "WIPE TBDDaemonLib" "skip TBDDaemonLib" "keep"; do
    run_wipe_step "$answer"
    assert_step_ran "answer [$answer]"
    assert_eq "answer [$answer] removes every library" "$ALL" "$STEP_REMOVED"
    assert_contains "answer [$answer] warns" "$STEP_LOG" "::warning::"
  done
}

# A decider that fails: its partial answer and then the `wipe` the step's
# `|| echo wipe` appends, which no parse may read as the partial answer alone.
test_the_wipe_step_removes_everything_when_the_decider_fails() {
  run_wipe_step "wipe TBDDaemonLib" 1
  assert_step_ran "a decider that printed an answer and failed"
  assert_eq "a decider that printed an answer and failed removes every library" "$ALL" "$STEP_REMOVED"
  run_wipe_step "" 1
  assert_step_ran "a decider that failed silently"
  assert_eq "a decider that failed silently removes every library" "$ALL" "$STEP_REMOVED"
}

# ---------------------------------------------------------------------------

for t in $(declare -F | awk '{print $3}' | grep '^test_'); do
  echo "--- $t"
  "$t"
done

if [ "$FAIL" -eq 0 ]; then
  echo "All first-party-wipe-needed tests passed."
else
  echo "Some first-party-wipe-needed tests FAILED."
fi
exit "$FAIL"
