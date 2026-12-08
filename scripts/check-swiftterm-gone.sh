#!/usr/bin/env bash
# The done test for retiring SwiftTerm: TBD's sources, tests and package
# manifest no longer name it, except where they must. The design is
# docs/specs/2026-11-13-swiftterm-retirement-design.md, "D – SwiftTerm goes".
#
# It runs `git grep -n -i swiftterm -- Sources Tests Package.swift`, drops the
# hits the allowlist permits, and fails listing the rest. The allowlist has
# four entries, each as narrow as its reason:
#
#   - Sources/TBDGhosttyCore/TerminalDeviceIdentity.swift, the whole file. The
#     DA1, DA2 and XTVERSION answers TBD's terminals give are frozen bytes, and
#     the XTVERSION reply names SwiftTerm. The file and its comments explain
#     why they never change.
#   - Sources/TBDDaemon/Database/Migrations/20261113231818_config_ghostty_daemon_emulator.sql,
#     the whole file, because a migration that has landed is never edited.
#   - An attribution line for code adapted from SwiftTerm, in exactly this form:
#       // Adapted from SwiftTerm (MIT, Copyright (c) 2019-2026 Miguel de Icaza)
#     with `//` or `///`, optionally followed by ` b4db5b0, ` and the source
#     file it came from, which must not name SwiftTerm again. The licence text
#     is LICENSES/SwiftTerm.txt.
#   - A line citing the retirement spec by its path, on which nothing but the
#     path names SwiftTerm.
#
# Paths match exactly, the attribution matches case and all, and each pattern
# has a near miss in scripts/check-swiftterm-gone.test.sh that must fail.
#
# A hit git cannot show as `path:line:text`, such as a binary file's
# "Binary file … matches", is listed as a hit rather than skipped.
#
# Usage: scripts/check-swiftterm-gone.sh [--repo-root DIR]
# Exit 0 when only allowlisted hits remain, 1 when any other hit does, 2 when
# the arguments are wrong or git grep cannot run.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$HERE/.."

while [ $# -gt 0 ]; do
  case "$1" in
    --repo-root)
      if [ $# -lt 2 ]; then
        echo "check-swiftterm-gone: --repo-root needs a directory" >&2
        exit 2
      fi
      ROOT="$2"
      shift 2
      ;;
    *)
      echo "check-swiftterm-gone: unknown argument: $1" >&2
      echo "usage: scripts/check-swiftterm-gone.sh [--repo-root DIR]" >&2
      exit 2
      ;;
  esac
done

# `--no-column` keeps a `grep.column` setting from adding a column to each hit.
hits="$(git -C "$ROOT" grep -n --no-column -i -F swiftterm -- Sources Tests Package.swift)"
rc=$?
case "$rc" in
  0) ;;
  1)
    echo "check-swiftterm-gone: nothing under Sources, Tests or Package.swift names SwiftTerm"
    exit 0
    ;;
  *)
    echo "check-swiftterm-gone: git grep failed with exit $rc in $ROOT" >&2
    exit 2
    ;;
esac

left="$(printf '%s\n' "$hits" | awk '
  # Each entry of the allowlist. Paths and the attribution compare exactly.
  BEGIN {
    identity = "Sources/TBDGhosttyCore/TerminalDeviceIdentity.swift"
    migration = "Sources/TBDDaemon/Database/Migrations/20261113231818_config_ghostty_daemon_emulator.sql"
    spec = "docs/specs/2026-11-13-swiftterm-retirement-design.md"
    revision = " b4db5b0, "
  }

  function names_swiftterm(text) { return index(tolower(text), "swiftterm") > 0 }

  # The fixed attribution as the whole of a `//` or `///` comment line, with
  # an optional revision and source file that do not name SwiftTerm again.
  function is_attribution(text,   rest) {
    if (!match(text, /^[ \t]*\/\/\/? Adapted from SwiftTerm \(MIT, Copyright \(c\) 2019-2026 Miguel de Icaza\)/)) return 0
    rest = substr(text, RLENGTH + 1)
    if (rest == "") return 1
    if (substr(rest, 1, length(revision)) != revision) return 0
    rest = substr(rest, length(revision) + 1)
    return rest != "" && !names_swiftterm(rest)
  }

  # A line holding the spec path, with no other mention once the path is cut.
  function cites_spec(text,   at, rest) {
    if (index(text, spec) == 0) return 0
    rest = ""
    while ((at = index(text, spec)) > 0) {
      rest = rest substr(text, 1, at - 1)
      text = substr(text, at + length(spec))
    }
    return !names_swiftterm(rest text)
  }

  {
    if (!match($0, /^[^:]+:[0-9]+:/)) { print; next }
    path = substr($0, 1, index($0, ":") - 1)
    text = substr($0, RLENGTH + 1)
    if (path == identity || path == migration) next
    if (is_attribution(text) || cites_spec(text)) next
    print
  }
')"

if [ -z "$left" ]; then
  echo "check-swiftterm-gone: only allowlisted lines under Sources, Tests or Package.swift name SwiftTerm"
  exit 0
fi

count="$(printf '%s\n' "$left" | wc -l | tr -d ' ')"
echo "check-swiftterm-gone: $count line(s) under Sources, Tests or Package.swift name SwiftTerm:"
printf '%s\n' "$left" | sed 's/^/  /'
cat <<'EOF'

TBD no longer uses SwiftTerm. Fix each line rather than allowlist it:
  - A comment that compares TBD with SwiftTerm: state what TBD does, and why.
  - An identifier: rename it after what it is, such as `cellGrid` or `referenceCell`.
  - Code adapted from SwiftTerm: credit it on one line of exactly this form,
      // Adapted from SwiftTerm (MIT, Copyright (c) 2019-2026 Miguel de Icaza)
    optionally followed by " b4db5b0, " and the source file's name. The licence
    text is LICENSES/SwiftTerm.txt.
  - A pointer to the design: cite docs/specs/2026-11-13-swiftterm-retirement-design.md
    by its path, with nothing else on the line naming SwiftTerm.
A line that must name SwiftTerm for another reason goes on the allowlist in
scripts/check-swiftterm-gone.sh, with a case in scripts/check-swiftterm-gone.test.sh.
EOF
exit 1
