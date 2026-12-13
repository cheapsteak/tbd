#!/usr/bin/env bash
# The SwiftLint canary: it fails unless every custom SwiftLint rule fires.
# Design: docs/specs/2026-12-12-lint-off-macos-design.md, "SwiftLint on Linux".
#
# WHY IT EXISTS. SwiftLint runs this repository's custom regex rules through
# SourceKit. A SwiftLint that cannot load SourceKit skips all of them with a
# warning and lints on, so a clean tree passes. The canary lints a tree in
# which every custom rule has something to find, and fails unless each finds it.
#
# WHAT IT LINTS. A scratch tree, built at run time from:
#   - every .swiftlint.yml in the repository, copied unchanged to its own path,
#     because SwiftLint applies a config in any folder to the files under it.
#     A checkout lists its tracked configs; any other root is searched, with
#     .build, .git and .claude skipped. Each rule is tested as written, and a
#     rule or a config added with no fixture fails here;
#   - every *.swift.fixture under scripts/swiftlint-rule-fixtures/, placed at
#     the path it mirrors with `.fixture` dropped (Sources/TBDApp/Canary.swift,
#     Tests/TBDDaemonTests/CanaryTests.swift, …), because the rules' `included:`
#     patterns and the nested configs choose files by path.
# The fixtures end in `.fixture` so that no Swift tool reads them where they
# live: not SwiftPM, not the root lint, and not the pre-push hook, which lints
# every changed `.swift` file by name and so ignores the root config's scope.
#
# WHAT MUST HOLD. A file is governed by the config in its nearest folder. It
# exits 1, naming each miss, unless:
#   - every rule a config names fires on a fixture that config governs. A
#     config names the keys of its `custom_rules` and the entries of its
#     `only_rules`;
#   - every fixture line marked `canary: fires <rule>` fires that rule;
#   - every fixture line marked `canary: quiet`, a negative case, fires nothing.
#     Every nested fixture holds an `as!` cast marked quiet: the root config
#     runs force_cast and each nested `only_rules` leaves it out, so the cast
#     fires if its folder's config stops applying;
#   - every config governs at least one `fires` line;
#   - SwiftLint linted every fixture. It lints only what the root config's
#     `included:` takes in, so a fixture for a new target whose folder is not
#     listed there is named as not linted, ahead of the misses that follow;
#   - every config is one this reader understands: every line at column 0 a
#     plain `key:`, a `-` entry of the key above it, or a document marker
#     (`---`, `...`); `custom_rules` and `only_rules` written as block YAML,
#     unquoted at column 0; and no `child_config` or `parent_config`, which
#     name files the canary neither copies nor reads. Another key's value may
#     be a flow collection over several lines while those lines are indented;
#     one at column 0 is refused, with the advice to write that key in block
#     style. A value is a flow collection when it starts with `[` or `{`; a
#     bracket further in, in a quoted string or in a comment is text. A
#     leading UTF-8 byte order mark is read past. Each refusal names
#     the file and line, the form that is read, and what to write instead;
#   - SwiftLint exits 0 or 2 (2 is "serious violations found") with a JSON
#     report, and its log carries no "Skipping enabled rule", no "was not
#     found. Ignoring" (a config it could not load) and no "is not a valid rule
#     identifier".
#
# WHAT IT DOES NOT PROVE. It checks each rule at one path per config. It shows
# that SwiftLint's rule engine runs the custom rules and that every config's
# rules are wired to its folder, not that each rule's `included:` and
# `excluded:` patterns still match the real tree: a narrowed `included:` that
# misses a real target, or an `excluded:` that matches only the CI checkout's
# absolute path, passes here.
#
# WHICH SWIFTLINT. Exactly one of these must be set:
#   - SWIFTLINT_IMAGE – an image reference with tag and digest. CI sets it, and
#     the canary runs the image as the lint step does: the tree mounted at its
#     own path and used as the working directory, the image's entrypoint
#     `swiftlint`.
#   - SWIFTLINT_BIN – a local swiftlint, for a developer's Mac:
#       SWIFTLINT_BIN="$(command -v swiftlint)" bash scripts/check-swiftlint-rules-fire.sh
# Both get the same arguments: --strict, --no-cache so that SwiftLint writes
# nothing outside the scratch tree, --reporter json, and --benchmark, whose
# benchmark_files_<time>.txt is the one output that names every file SwiftLint
# linted: one line each, with its absolute path. Its log names only a file's
# base name, which every nested fixture shares. SWIFTLINT_DISABLE_SOURCEKIT,
# when set, reaches SwiftLint either way; the harness sets it to show the
# canary failing.
#
# Usage: scripts/check-swiftlint-rules-fire.sh [--repo-root DIR]
# --repo-root reads the configs and fixtures under DIR instead of this
# checkout. Exit 0 when everything holds, 1 when anything does not, 2 when the
# arguments or the environment are wrong. Needs bash 3.2 or later, python3 3.9
# or later, and docker or a local swiftlint. Harness:
# scripts/check-swiftlint-rules-fire.test.sh.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$HERE/.."

die() {
  echo "check-swiftlint-rules-fire: $*" >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --repo-root)
      [ $# -ge 2 ] || die "--repo-root needs a directory"
      REPO="$2"
      shift 2
      ;;
    *)
      die "unknown argument: $1 (usage: scripts/check-swiftlint-rules-fire.sh [--repo-root DIR])"
      ;;
  esac
done

FIXTURES="$REPO/scripts/swiftlint-rule-fixtures"
[ -f "$REPO/.swiftlint.yml" ] || die "no .swiftlint.yml in $REPO"
[ -d "$FIXTURES" ] || die "no fixture tree at $FIXTURES"
command -v python3 >/dev/null 2>&1 || die "python3 is not on PATH"

bin="${SWIFTLINT_BIN:-}"
image="${SWIFTLINT_IMAGE:-}"
if [ -n "$bin" ] && [ -n "$image" ]; then
  die "SWIFTLINT_BIN and SWIFTLINT_IMAGE are both set; set one"
elif [ -n "$bin" ]; then
  # Absolute, because SwiftLint runs from inside the scratch tree.
  case "$bin" in
    /*) ;;
    */*) bin="$PWD/$bin" ;;
    *) bin="$(command -v "$bin")" || die "SWIFTLINT_BIN=$SWIFTLINT_BIN is not on PATH" ;;
  esac
  [ -x "$bin" ] || die "SWIFTLINT_BIN=$SWIFTLINT_BIN is not an executable"
  echo "SwiftLint: $bin"
elif [ -n "$image" ]; then
  command -v docker >/dev/null 2>&1 || die "SWIFTLINT_IMAGE is set but docker is not on PATH"
  echo "SwiftLint: docker image $image"
else
  die "set SWIFTLINT_IMAGE to run the pinned image (CI), or SWIFTLINT_BIN to a local swiftlint, e.g. SWIFTLINT_BIN=\"\$(command -v swiftlint)\""
fi

tmp="${TMPDIR:-/tmp}"
WORK="$(mktemp -d "${tmp%/}/swiftlint-canary.XXXXXX")" || die "cannot make a scratch directory under $tmp"
trap 'rm -rf "$WORK"' EXIT
# The lint root. SwiftLint's report and log are written beside it, not in it.
TREE="$WORK/tree"
mkdir "$TREE" || die "cannot make $TREE"

# Every SwiftLint config under $REPO, one relative path per line. A checkout
# lists its tracked configs, so a dependency checkout or an agent's worktree
# inside it is never read; any other root is searched, skipping the same.
if top="$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)" &&
  [ "$(cd "$top" && pwd -P)" = "$(cd "$REPO" && pwd -P)" ]; then
  configs="$(git -C "$REPO" ls-files -- ':(glob)**/.swiftlint.yml')" || die "git cannot list the configs in $REPO"
  listed="tracked in the checkout"
else
  configs="$(cd "$REPO" && find . \( -name .build -o -name .git -o -name .claude \) -prune -o -type f -name .swiftlint.yml -print)" ||
    die "cannot search $REPO for configs"
  listed="found by searching $REPO"
fi
count=0
while IFS= read -r rel; do
  [ -n "$rel" ] || continue
  rel="${rel#./}"
  mkdir -p "$TREE/$(dirname "$rel")" || die "cannot copy $rel"
  cp "$REPO/$rel" "$TREE/$rel" || die "cannot copy $rel"
  count=$((count + 1))
done <<< "$configs"
echo "SwiftLint configs: $count, $listed"
while IFS= read -r fixture; do
  rel="${fixture#"$FIXTURES"/}"
  rel="${rel%.fixture}"
  mkdir -p "$TREE/$(dirname "$rel")" || die "cannot place $rel"
  cp "$fixture" "$TREE/$rel" || die "cannot place $rel"
done < <(find "$FIXTURES" -type f -name '*.swift.fixture')
# Readable by whichever user the image runs SwiftLint as, and the tree's top
# folder writable by it, for the benchmark files SwiftLint writes there.
chmod -R a+rX "$WORK" || die "cannot open $WORK to the container"
chmod a+w "$TREE" || die "cannot open $TREE to the container"

args=(--strict --no-cache --reporter json --benchmark)
rc=0
if [ -n "$bin" ]; then
  (cd "$TREE" && "$bin" "${args[@]}") > "$WORK/report.json" 2> "$WORK/swiftlint.log" || rc=$?
else
  # `-e NAME` with no value passes NAME only when it is set here.
  docker run --rm -v "$TREE:$TREE" -w "$TREE" -e SWIFTLINT_DISABLE_SOURCEKIT \
    "$image" "${args[@]}" > "$WORK/report.json" 2> "$WORK/swiftlint.log" || rc=$?
fi

python3 - "$TREE" "$WORK/report.json" "$WORK/swiftlint.log" "$rc" <<'PY'
import glob
import json
import os
import re
import sys

tree, report_path, log_path, rc = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
real_tree = os.path.realpath(tree)
failures = []


def relative(path):
    if not os.path.isabs(path):
        path = os.path.join(tree, path)
    return os.path.relpath(os.path.realpath(path), real_tree)


def fixture_name(path):
    return "scripts/swiftlint-rule-fixtures/" + path + ".fixture"


def config_name(directory):
    return os.path.join(directory, ".swiftlint.yml")


# The two keys a config names rules under, read line by line: SwiftLint's
# configs here are plain block YAML. A form this reader does not know fails
# the run rather than reading as "no rules", and so does a key that names
# another config file, which the canary neither copies nor reads.
SECTIONS = ("custom_rules", "only_rules")
UNFOLLOWED = ("child_config", "parent_config")
TOP = re.compile(r"([A-Za-z_][\w-]*)\s*:(.*)$")
KEY = re.compile(r"""(['"]?)([A-Za-z_]\w*)\1\s*:\s*(#.*)?$""")
ITEM = re.compile(r"""-\s+(['"]?)([A-Za-z_]\w*)\1\s*(#.*)?$""")
# Any use of those names as a key: quoted or not, indented or not, or inside a
# flow mapping.
KEY_USE = re.compile(r"""(?:^|[{,])\s*(['"]?)(%s)\1\s*:""" % "|".join(SECTIONS + UNFOLLOWED))
# How each section is written in block style, for the refusals that say so.
BLOCK_FORM = {
    "only_rules": "one indented `- rule_name` line per rule",
    "custom_rules": "one indented `rule_name:` line per rule, its settings indented below it",
}
# A flow collection's entries in block style, by its opening character.
FLOW_ENTRY = {"[": "`- item`", "{": "`name: value`"}
# YAML's document markers, which stand alone at column 0.
MARKERS = ("---", "...")
# A quoted YAML string, and a comment: a `#` at the start of the line or after
# a space, and the rest of the line.
QUOTED = re.compile(r"""'[^']*'|"(?:\\.|[^"\\])*\"""")
COMMENT = re.compile(r"(?:^|\s)#.*")


def bare(text):
    """The line less its quoted strings and its comment. The strings go first,
    so that a `#` inside one does not start a comment."""
    return COMMENT.sub("", QUOTED.sub("", text))


def flow_depth(text):
    """Flow collections the line opens less those it closes."""
    code = bare(text)
    return sum(code.count(c) for c in "[{") - sum(code.count(c) for c in "]}")


def named_rules(path):
    names, section, entry_indent = [], None, None
    # Whether the last key at column 0 opened a block, so that a `-` line at
    # column 0 below it is one of its entries.
    opened = False
    # A flow collection a key at column 0 opens and leaves open on its own
    # line: the key, its line, how its entries are written in block style, its
    # depth, and whether it has been refused, so that it is refused once: a
    # section's on its key's own line, another key's at its first line at
    # column 0.
    flow = None
    rel_path = relative(path)
    # utf-8-sig reads past a leading byte order mark, as SwiftLint does.
    with open(path, encoding="utf-8-sig") as config:
        for number, raw in enumerate(config, 1):
            text = raw.rstrip("\n")
            body = text.strip()
            if not body or body.startswith("#") or body in MARKERS:
                continue
            where = "%s:%d" % (rel_path, number)
            indent = len(text) - len(text.lstrip(" "))
            use = KEY_USE.search(text)
            if use and use.group(2) in UNFOLLOWED:
                failures.append("%s: %s names a config file this canary neither copies nor reads; write what "
                                "that file holds into this one, or teach the canary to follow %s first"
                                % (where, use.group(2), use.group(2)))
            # The lines of a multi-line flow collection belong to its key. An
            # indented one is passed over with that key; one at column 0 is
            # refused, because a line at column 0 is read only as a key.
            if flow:
                flow["depth"] += flow_depth(text)
                if indent == 0 and not flow["refused"]:
                    failures.append("%s: cannot read %r at column 0, inside the flow collection that `%s:` "
                                    "opens on line %d; a line at column 0 is read only as a plain `key:`, "
                                    "so write `%s:` in block style, followed by one indented %s line per entry"
                                    % (where, body, flow["key"], flow["line"], flow["key"], flow["entry"]))
                    flow["refused"] = True
                if flow["depth"] <= 0:
                    flow = None
                continue
            # The one form read: the key unquoted at column 0, opening a block,
            # which it does when nothing but a comment follows its colon.
            top = TOP.match(text)
            key = top.group(1) if top else None
            value = top.group(2).strip() if top else ""
            opens_block = bool(top) and (not value or value.startswith("#"))
            # A value is a flow collection only when it starts with its opener:
            # a bracket further in, as in `.cache[local`, is text of a plain
            # value. A collection behind a tag or an anchor, `!!seq [` or
            # `&a [`, is not followed: its indented lines are passed over with
            # its key, and a line of it at column 0 is held to the rule for
            # column 0 below, which refuses a closing `]` there. A section key
            # anywhere meets the section checks above, so no rule is missed.
            opener = value[:1]
            depth = flow_depth(value) if opener in FLOW_ENTRY else 0
            if depth > 0:
                flow = {"key": key, "line": number, "entry": FLOW_ENTRY[opener],
                        "depth": depth, "refused": key in SECTIONS}
            if key in SECTIONS:
                section, entry_indent, opened = None, None, opens_block
                if opens_block:
                    section = key
                else:
                    failures.append("%s: %s is read in block style only, and its value here is %r; "
                                    "write `%s:` followed by %s"
                                    % (where, key, value, key, BLOCK_FORM[key]))
                continue
            if use and use.group(2) in SECTIONS:
                failures.append("%s: %s is read only as a plain `%s:` at column 0, and is written here as %r; "
                                "write it that way" % (where, use.group(2), use.group(2), text))
                continue
            # YAML lets a block sequence sit at its key's own indent, so a `-`
            # line at column 0 below a key that opened a block is one of its
            # entries: read under only_rules, passed over under a key this
            # reader skips. Any other line at column 0 closes the section, and
            # must be a plain `key:`. Anything else, a complex `? key` or a
            # character ahead of the key, could open a section that SwiftLint
            # reads and this reader would pass over.
            if indent == 0 and not (opened and body.startswith("-")):
                section, entry_indent, opened = None, None, opens_block
                if not top:
                    failures.append("%s: cannot read %r at column 0; a line at column 0 is read only as a plain "
                                    "`key:`, a `-` entry of the key above it, or a document marker, `---` or "
                                    "`...`; write the key as a plain `key:`, unquoted, with its value in block "
                                    "style below it" % (where, body))
                continue
            if section is None:
                continue
            # An entry sits at the indent of the section's first line; deeper
            # lines are a custom rule's own settings.
            if entry_indent is None:
                entry_indent = indent
            if indent != entry_indent:
                continue
            entry = (KEY if section == "custom_rules" else ITEM).match(body)
            if entry:
                names.append(entry.group(2))
            else:
                failures.append("%s: cannot read %r as an entry of %s; write `%s:` followed by %s"
                                % (where, body, section, section, BLOCK_FORM[section]))
    return names


configs = {}
fixtures = []
for directory, subdirectories, files in os.walk(tree):
    subdirectories.sort()
    where = os.path.relpath(directory, tree)
    where = "" if where == "." else where
    if ".swiftlint.yml" in files:
        configs[where] = named_rules(os.path.join(directory, ".swiftlint.yml"))
    fixtures += sorted(os.path.join(where, f) for f in files if f.endswith(".swift"))
if not configs.get(""):
    failures.append(".swiftlint.yml names no custom rule, so there is nothing to check")


def governing(path):
    """The config SwiftLint applies to a file: the one in its nearest folder."""
    return max((d for d in configs if d == "" or path.startswith(d + "/")), key=len)


# How SwiftLint ran: its log, shown less its line per linted file and the
# list of every rule identifier it prints after an unknown one, its exit
# status and its report.
with open(log_path, encoding="utf-8", errors="replace") as log:
    log_lines = log.read().splitlines()
with open(report_path, encoding="utf-8", errors="replace") as report:
    report_text = report.read()
listing = False
for line in log_lines:
    if line.startswith("Linting '") or (listing and re.match(r"\w+$", line)):
        continue
    listing = line.startswith("Valid rule identifiers:")
    print("  swiftlint: " + line)
if rc not in (0, 2):
    failures.append("SwiftLint exited %d; 0 is a clean lint and 2 a lint with violations" % rc)
try:
    violations = json.loads(report_text)
    if not isinstance(violations, list):
        raise ValueError("not a list")
except ValueError as error:
    failures.append("SwiftLint's JSON report cannot be read (%s): %r" % (error, report_text[:200]))
    violations = []
# A skipped rule, a config SwiftLint could not load, and a rule name it does
# not know each leave a lint that runs less than the configs say.
WARNINGS = ("Skipping enabled rule", "was not found. Ignoring", "is not a valid rule identifier")
for line in log_lines + report_text.splitlines():
    if any(warning in line for warning in WARNINGS):
        failures.append("SwiftLint warned: " + line.strip())

# The files SwiftLint linted, from its benchmark file, one "<seconds>:
# <absolute path>" line per file. A fixture outside the root config's
# `included:` is never linted, and fails every check below for that reason
# alone, so it is named first, with the likely cause.
unlinted = []
benchmarks = glob.glob(os.path.join(tree, "benchmark_files*.txt"))
if benchmarks:
    linted = set()
    for benchmark in benchmarks:
        with open(benchmark, encoding="utf-8", errors="replace") as lines:
            for line in lines:
                _, separator, path = line.rstrip("\n").partition(": ")
                if separator:
                    linted.add(relative(path))
    unlinted = ["%s was not linted; is its folder, %s, in the root config's `included:`?"
                % (fixture_name(path), os.path.dirname(path)) for path in fixtures if path not in linted]
elif rc in (0, 2):
    failures.append("SwiftLint wrote no benchmark_files_*.txt, so the canary cannot tell which fixtures it linted")

# What SwiftLint found: the rules fired on each (fixture, line), and the
# fixture of every firing of each rule.
hits, fired = {}, {}
for violation in violations:
    if violation.get("file"):
        path, rule = relative(violation["file"]), violation.get("rule_id")
        hits.setdefault((path, violation.get("line")), []).append(rule)
        fired.setdefault(rule, []).append(path)

# The marked lines.
MARK = re.compile(r"canary:\s*(?:fires\s+(\w+)|(quiet)\b)")
planted, quiet = [], []
for path in fixtures:
    with open(os.path.join(tree, path), encoding="utf-8") as source:
        for number, text in enumerate(source, 1):
            mark = MARK.search(text)
            if mark and mark.group(1):
                planted.append((path, number, mark.group(1)))
            elif mark:
                quiet.append((path, number))

# Each config's rules, with how often each fired under that config and in all.
# A rule must fire under every config that names it.
for directory in sorted(configs):
    print(config_name(directory))
    for rule in configs[directory]:
        paths = fired.get(rule, [])
        here = sum(1 for p in paths if governing(p) == directory)
        print("  %-36s %2d here, %2d in all" % (rule, here, len(paths)))
        if not here:
            failures.append("%s fired on no fixture that %s governs" % (rule, config_name(directory)))
for path, number, rule in planted:
    if rule not in hits.get((path, number), []):
        failures.append("%s:%d plants %s, which did not fire there" % (fixture_name(path), number, rule))
for path, number in quiet:
    rules = hits.get((path, number))
    if rules:
        failures.append("%s:%d is a negative case, and fired %s"
                        % (fixture_name(path), number, ", ".join(sorted(rules))))
for directory in sorted(configs):
    if not any(governing(path) == directory for path, _, _ in planted):
        failures.append("%s governs no `canary: fires` line; add a fixture under scripts/swiftlint-rule-fixtures/%s"
                        % (config_name(directory), directory + "/" if directory else ""))

failures = unlinted + failures
if failures:
    print("SwiftLint canary FAILED:")
    for failure in failures:
        print("  - " + failure)
    sys.exit(1)
rule_count = len({rule for names in configs.values() for rule in names})
print("SwiftLint canary passed: %d configs naming %d rules, each rule fired under every config naming it, "
      "%d planted lines fired, %d negative cases stayed quiet."
      % (len(configs), rule_count, len(planted), len(quiet)))
PY
