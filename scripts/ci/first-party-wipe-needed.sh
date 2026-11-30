#!/usr/bin/env bash
#
# Decide which first-party libraries the SPM #7715 wipe must remove on this
# run, and record the provenance the next run will decide from.
#
#   scripts/ci/first-party-wipe-needed.sh <marker-path>
#       Prints one line on stdout — `skip`, or `wipe` followed by the names of
#       the libraries to remove, space-separated, in table order — and a
#       one-line reason on stderr, and exits 0 whatever the answer: the answer
#       is the output, never the status, so a caller reads it with a plain
#       command substitution.
#
#   scripts/ci/first-party-wipe-needed.sh --record <marker-path>
#       Writes the marker describing the tree the artifacts in `.build/` were
#       just built from. Writes nothing it cannot back: not when a compared path
#       does not resolve, and not over a marker that is still there, which is
#       one the decision step never consumed.
#
#   scripts/ci/first-party-wipe-needed.sh --list-modules
#   scripts/ci/first-party-wipe-needed.sh --list-paths
#       Print the library table below, one `<module> <source path>
#       [<dependency> ...]` line per library, or the compared paths, one per
#       line in marker order. The cache-save decision step in
#       `.github/workflows/test.yml` diffs the paths `--list-paths` prints, and
#       the harnesses read both listings to hold this script against
#       `Package.swift` and that workflow.
#
# ---------------------------------------------------------------------------
# WHAT IT IS FOR
#
# swiftlang/swift-package-manager#7715: a cache-restored `.build/` can hold a
# stale object archive for a library target next to a fresh `.swiftmodule`.
# Downstream files compile happily against the new module interface and then the
# linker cannot resolve the new symbol — an "Undefined symbols" flake that
# disappears on retry. `.github/workflows/test.yml` defends against it by
# removing a library's build artifacts before any compile, forcing SPM to
# re-emit it.
#
# That defence is not free, and what it costs is set by which libraries it
# removes. Measured over 531 `test` job logs in November 2026, the build step's
# median was 12.5 minutes, 52% of builds removed libraries, and those builds'
# median was 16 minutes. Builds whose commit changed only `Sources/TBDDaemon`
# took a median 7.3 minutes (34 runs) when the wipe removed TBDKernel,
# TBDShared, TBDDaemonLib and TBDTerminalSerialization, and 13.6 minutes (27
# runs) when it also removed the three libghostty libraries — libraries that
# change could not have made stale, whose removal recompiles TBDApp and
# TBDAppTests, about 960 Swift files between them.
#
# The bug's precondition is that a library's inputs differ from the inputs its
# cached artifacts were built from. When they are identical, the archive and the
# module are both current and removing them buys nothing — so the job records
# what those inputs were inside `.build/` itself, and this script compares that
# record against the tree being built now, path by path, and names only the
# libraries whose inputs moved.
#
# ---------------------------------------------------------------------------
# THE PER-LIBRARY RULE
#
# A library's artifacts are built from three things: its own source directory,
# the modules of the first-party libraries it depends on, and what every library
# is built from — the manifest, the resolved dependency set, and the compile
# flags `scripts/swift-safe` adds to every compile command. (The toolchain and
# the job's CI_SWIFTPM_FLAGS are in the cache key, so a restored entry always
# matches them.) So the answer is:
#
#   - every library, when a path every library is built from changed
#     (`SHARED_PATHS` below);
#   - otherwise, every library whose own source directory changed, plus every
#     library in the table that depends on one of those, directly or
#     transitively.
#
# A library left out has byte-identical sources, and so does every library it
# depends on, all the way down, and the shared paths are unchanged too. Its
# restored artifacts were therefore built from exactly the inputs this build
# would use: the archive and the module are both current, which is the same
# `skip` a comparison of that library's inputs alone would answer. A library
# named is one whose sources moved or one whose imported modules are about to be
# re-emitted, and either way its cached archive is the one that can go stale
# underneath a fresh `.swiftmodule`.
#
# The rule is only as good as the table's rows and dependencies, so
# `scripts/ci/first-party-wipe-needed.test.sh` reads them out of `Package.swift`
# and fails on any difference. It also fails when a library's sources import a
# first-party module outside the dependencies the manifest declares for it — an
# edge the manifest leaves out would otherwise be one the rule cannot follow —
# and when a library target that depends on a row, directly or transitively, is
# no row itself: the rule only ever names rows, so that library would keep its
# archive while a module it imports is re-emitted underneath it.
#
# ---------------------------------------------------------------------------
# THE INVARIANT
#
# Every saved cache holds first-party artifacts consistent with its marker. A
# run may therefore keep a library's restored artifacts exactly when that
# library's recorded inputs and its current ones are byte-identical, and either
# decision preserves the invariant, library by library, for the cache this run
# goes on to save:
#
#   - a library removed is re-emitted from the current sources, and the marker
#     the job records after its build describes those same sources;
#   - a library kept already matches the current sources — that is precisely
#     what was just proved — and the marker recorded after the build describes
#     them too.
#
# The workflow keeps its half of that bargain by REMOVING the marker as soon as
# it has read it, and recording a new one from a step with no condition placed
# right after the build step, the job's only compile — so reaching the
# recording is itself the evidence that the build finished. A source
# fingerprint cannot supply that evidence on its own: it says what the
# artifacts were built FROM, not that they were finished, and a marker written
# over a compile that was killed part way through would let a rerun of the same
# commit skip the wipe that used to heal it. The cache save comes right after
# the recording, so every saved entry carries the marker; the test passes after
# it run with `--skip-build` and compile nothing that could outdate it.
#
# A run that dies anywhere in between therefore records no marker and saves
# nothing. A run that died before ever reading the marker leaves the restored
# one in place, and `--record` refuses to overwrite a marker that is still
# there for exactly that reason: it was never consumed, so this run took no
# responsibility for `.build/` and the marker still describes the artifacts
# sitting in it.
#
# ---------------------------------------------------------------------------
# WHY OBJECT IDS, NOT A COMMIT
#
# The marker records one git object id per compared path — the tree id of each
# library's source directory, the blob id of each file. Comparing ids compares
# CONTENT, which is what the invariant is about, and it needs nothing from the
# old commit: on a `pull_request` run `actions/checkout` checks out an ephemeral
# merge commit that GitHub discards when the next push recomputes the merge ref,
# so a marker naming that commit would be unresolvable on every subsequent run
# of the same branch — the mechanism would be inert on the dominant event. An
# object id stays meaningful because the object is either present, byte for
# byte, or it is not.
#
# Recording the ids also makes a missing path loud. A `git diff` pathspec that
# matches nothing in either tree exits 0, so a renamed target directory would
# quietly answer `skip` forever; `git rev-parse HEAD:<path>` fails instead, and
# every failure here answers `wipe` for every library.
#
# ---------------------------------------------------------------------------
# WHY KEEP-BIASED
#
# Keeping a library wrongly costs a link flake that a reader has no reason to
# connect to this script; removing one wrongly costs minutes of compile. So
# every uncertainty answers `wipe` for every library: no marker (a cache saved
# before this mechanism existed, or no cache at all), a marker that is empty or
# unreadable, a marker recorded under a different list of compared paths, a
# compared path that no longer resolves, and a difference that no single
# compared path accounts for. The wipe step in the workflow removes every
# library, too, when this script fails or answers anything but `skip` or `wipe`
# followed by names it knows.
set -uo pipefail

# The libraries the wipe can remove: the name, the source directory it is built
# from, and the libraries in this table it depends on directly, as
# `Package.swift` declares them. Table order is the order the answer names them
# in.
#
# Keep it in step with the module list in the wipe step of
# `.github/workflows/test.yml`, in both directions, and with `Package.swift`.
# `scripts/ci/first-party-wipe-needed.test.sh` reads all three and holds them
# together: the workflow lists exactly these libraries; each one is a library
# target the manifest declares at this directory, and no other library target
# claims the directory; its dependencies here are exactly its first-party
# dependencies there, and each of those is in this table; none of its source
# files imports a first-party module its declared dependencies do not reach;
# and every library target the manifest declares that depends on a row,
# directly or transitively, is a row too. A dependency that is no row here must
# be pinned by a shared path instead: GhosttyVt, the binary target
# TBDGhosttyCore and TBDGhosttyTerminal link, is pinned by URL and checksum in
# `Package.swift`, and every external product is pinned in `Package.resolved`.
# The harness fails on any other kind.
#
# Each source directory also needs a `'<dir>/**'` pattern in the `-src-` hash of
# the cache key in `.github/workflows/test.yml`: the marker compares every file
# in the directory, so a file the key does not hash would change the marker
# under an unchanged key. `scripts/cache-save-policy.test.sh` fails on a
# directory the key leaves out. The key hashes file contents, not names or
# modes, so a pure rename or a mode change there can still move the marker
# under an unchanged key; the comment on the key says what that costs.
#
# `Sources/TBDDaemon` does not name the `TBDDaemon` target: it is where the
# TBDDaemonLib *library* lives (`path: "Sources/TBDDaemon"` in `Package.swift`),
# the `TBDDaemon` executable target beside it being `main.swift` alone, so a
# change to `main.swift` alone also answers TBDDaemonLib — a rebuild it does not
# need, never a stale archive kept. A row naming a `Sources/TBDDaemonLib`
# directory would match nothing.
#
# Why each is a row: every one is a library that downstream modules link, so a
# symbol added to it is the change #7715 breaks on. TBDKernel is the library
# TBDShared, the holder and the peer helper depend on. TBDTerminalSerialization
# is imported by TBDDaemonLib and TBDApp. TBDGhosttyCore and TBDGhosttyTerminal
# are the libghostty engine's two Swift libraries, which TBDApp imports, and
# TBDGhosttyShaderTypes is the C target TBDGhosttyTerminal depends on, so a
# change to its header recompiles TBDGhosttyTerminal. DaemonTestSupport is the
# test-helper library TBDDaemonTests and TBDDaemonLiveTests link, built from
# `Tests/DaemonTestSupport` on top of TBDDaemonLib, TBDShared and TBDKernel. A
# library target above a row is a row itself, wherever its sources live: when a
# library below it is re-emitted, its own cached archive is the one that can
# still reference a symbol the new module no longer has, and the link of
# whatever sits above it fails on that symbol.
#
# No executable target is a row, and that is a limit of this rule, not something
# SwiftPM guarantees. SwiftPM compiles an executable's sources with the same
# incremental driver as a library's, and on macOS links its object files, with
# `main` renamed, into the test bundle whenever a test target depends on it, as
# TBDAppTests, TBDCLITests, TBDHolderTests and TBDPeerHelperTests do. So TBDApp,
# TBDCLI, TBDHolder, TBDPeerHelper and the TBDDaemon executable sit above rows
# with the exposure a library there has, and so does every test target. They
# stay out because a row is also removed on every change to its own sources —
# TBDApp as a row would recompile it and TBDAppTests, about 960 Swift files
# between them, on every change to the app — and because the cache-save
# decision diffs these directories, so every pull request touching one would
# save an entry of its own. The wipe has never removed them.
WIPE_MODULES=(
  "TBDKernel                Sources/TBDKernel"
  "TBDShared                Sources/TBDShared                TBDKernel"
  "TBDDaemonLib             Sources/TBDDaemon                TBDShared TBDKernel TBDTerminalSerialization TBDGhosttyCore"
  "TBDTerminalSerialization Sources/TBDTerminalSerialization TBDShared"
  "TBDGhosttyCore           Sources/TBDGhosttyCore           TBDShared"
  "TBDGhosttyTerminal       Sources/TBDGhosttyTerminal       TBDGhosttyCore TBDGhosttyShaderTypes"
  "TBDGhosttyShaderTypes    Sources/TBDGhosttyShaderTypes"
  "DaemonTestSupport        Tests/DaemonTestSupport          TBDDaemonLib TBDShared TBDKernel"
)

# What every library above is built from, so a change to any of them answers
# every library. `Package.swift` and `Package.resolved` can move a library's
# module boundary or its dependencies without touching a single file under
# `Sources/`. `scripts/swift-safe` adds flags to every compile command — the
# link SDK, for one — so a change to it recompiles every module.
#
# The compared paths are the table's source directories followed by these, in
# that order, one marker line each. The cache-save decision step in
# `.github/workflows/test.yml` ("Decide whether this run may save the SwiftPM
# cache") reads them through `--list-paths` and diffs them to decide whether a
# pull request has earned its own cache entry, so a row added here gates that
# decision too. `scripts/cache-save-policy.test.sh` fails when the step diffs a
# list typed into it in place of this one, or diffs with no pathspec at all. A
# path added beside the listed ones is caught only when one of its cases
# changes a file under that path.
SHARED_PATHS=(
  Package.swift
  Package.resolved
  scripts/swift-safe
)

MARKER_HEADER_PREFIX='#'

usage() {
  echo "usage: $(basename "$0") [--record] <marker-path> | --list-modules | --list-paths" >&2
  exit 64
}

# The table, one row per line with its whitespace collapsed.
table() {
  local entry words
  for entry in "${WIPE_MODULES[@]}"; do
    read -r -a words <<<"$entry"
    printf '%s\n' "${words[*]}"
  done
}

# Every compared path, one per line, in marker order.
compared_paths() {
  table | awk '{ print $2 }'
  printf '%s\n' "${SHARED_PATHS[@]}"
}

# The library built from source directory $1, or nothing.
module_of_path() {
  table | awk -v p="$1" '$2 == p { print $1; exit }'
}

# Every library in the table, space-separated, in table order.
all_modules() {
  table | awk '{ printf "%s%s", sep, $1; sep = " " } END { print "" }'
}

# The libraries named in $1 (space-separated) plus every library in the table
# that depends on one of them, directly or transitively, space-separated, in
# table order.
with_dependents() {
  local chosen=" $1 " grew=1 name path deps dep out=""
  while [ "$grew" = 1 ]; do
    grew=0
    while read -r name path deps; do
      case "$chosen" in *" $name "*) continue ;; esac
      for dep in $deps; do
        case "$chosen" in
          *" $dep "*) chosen="$chosen$name "; grew=1; break ;;
        esac
      done
    done <<EOF
$(table)
EOF
  done
  while read -r name path deps; do
    case "$chosen" in *" $name "*) out="$out $name" ;; esac
  done <<EOF
$(table)
EOF
  printf '%s\n' "${out# }"
}

# One `<path> <object-id>` line per compared path, in marker order. Fails,
# having said which path, if any of them does not resolve at HEAD.
fingerprint_of_head() {
  local path oid
  while read -r path; do
    oid="$(git rev-parse --verify --quiet "HEAD:$path" 2>/dev/null)"
    if [ -z "$oid" ]; then
      echo "$path does not resolve at HEAD — renamed, removed, or not a checkout of this repository." >&2
      return 1
    fi
    printf '%s %s\n' "$path" "$oid"
  done <<EOF
$(compared_paths)
EOF
}

# The comparable part of a marker: its header line is provenance for a human
# reading the job log and takes no part in the decision.
recorded_fingerprint() {
  grep -v "^$MARKER_HEADER_PREFIX" "$1" 2>/dev/null
}

decide() {
  printf '%s\n' "$1"
  printf '%s\n' "$2" >&2
  exit 0
}

decide_all() {
  decide "wipe $(all_modules)" "wipe every library: $1"
}

record() {
  local marker="$1" current
  # A marker still sitting there means the decision step never ran to consume
  # it, so this run never took responsibility for what is in `.build/`: the
  # artifacts are whatever the cache restored, and the marker already describes
  # them. Overwriting it with the current tree would be a claim this run cannot
  # back.
  if [ -f "$marker" ]; then
    echo "Leaving the marker at $marker alone: it was never read, so it still describes the artifacts in place." >&2
    exit 0
  fi
  if ! current="$(fingerprint_of_head)"; then
    echo "Recording no marker, so the next run wipes." >&2
    exit 0
  fi
  {
    printf '%s recorded at %s\n' "$MARKER_HEADER_PREFIX" "$(git rev-parse HEAD 2>/dev/null)"
    printf '%s\n' "$current"
  } > "$marker" || {
    echo "Could not write the marker at $marker, so the next run wipes." >&2
    rm -f "$marker"
    exit 0
  }
  echo "Recorded the first-party source fingerprint at $marker:" >&2
  cat "$marker" >&2
  exit 0
}

mode=decide
case "${1:-}" in
  --record)       mode=record; shift ;;
  --list-modules) table; exit 0 ;;
  --list-paths)   compared_paths; exit 0 ;;
  --*)            usage ;;
esac
marker="${1:-}"
[ -n "$marker" ] || usage

if [ "$mode" = "record" ]; then
  record "$marker"
fi

if [ ! -f "$marker" ]; then
  decide_all "no marker at $marker, so the restored artifacts' provenance is unknown."
fi

recorded="$(recorded_fingerprint "$marker")"
if [ -z "$recorded" ]; then
  decide_all "the marker at $marker is empty or unreadable."
fi

if ! current="$(fingerprint_of_head)"; then
  decide_all "the comparison could not be made against HEAD (see above)."
fi

if [ "$recorded" = "$current" ]; then
  decide skip "skip: $(compared_paths | tr '\n' ' ')are byte-identical to what these cached artifacts were built from."
fi

# Path by path needs the same paths on both sides. A marker recorded under
# another list — what an upgrade across a change to the table or to
# `SHARED_PATHS` looks like from the next run's side — says nothing about the
# paths it lacks.
if [ "$(printf '%s\n' "$recorded" | awk '{ print $1 }')" != "$(compared_paths)" ]; then
  decide_all "the marker at $marker was recorded under a different list of compared paths."
fi

changed=""
while read -r path oid; do
  [ -n "$path" ] || continue
  case "
$recorded
" in
    *"
$path $oid
"*) ;;
    *) changed="$changed $path" ;;
  esac
done <<EOF
$current
EOF
if [ -z "$changed" ]; then
  decide_all "the marker at $marker differs from this tree in a way no single compared path accounts for."
fi

seeds=""
shared=""
for path in $changed; do
  module="$(module_of_path "$path")"
  if [ -n "$module" ]; then
    seeds="$seeds $module"
  else
    shared="$shared $path"
  fi
done
if [ -n "$shared" ]; then
  decide_all "changed since these artifacts were built:$changed — and every library is built from$shared."
fi

wiped="$(with_dependents "$seeds")"
decide "wipe $wiped" "wipe $wiped: changed since these artifacts were built:$changed — the libraries built from those, and every library that depends on one of them."
