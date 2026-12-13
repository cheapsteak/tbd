#!/usr/bin/env bash
# scripts/nightly-quarantine-audit.sh — audit the `.flaky(issue:)` quarantine list
# against the retry-metrics ledger. Step 3 of the nightly workflow
# (docs/specs/2026-07-24-test-hardening-design.md §7 and §9).
#
# Quarantine is a deadline, not a resting place. Two things make it rot silently:
# a `.flaky` whose issue was closed months ago, and a `.flaky` whose test has
# passed first-try every run since someone quietly fixed it. Neither is visible
# from a green CI badge. This reads the ledger and says so.
#
# Those two findings, F1 and F2, are about quarantines still in the tree. The
# ledger keeps the records of every run in the window, so a test whose
# `.flaky(issue: N)` has been removed still has records from the runs made
# while it carried the trait, until they age out of the window.
# `trait-issues` lists every issue number that a `.flaky(` in a Swift file
# under Tests/ names, and `analyze` calls a test's quarantine LIFTED when none
# of the issues its records carry is on that list. A lifted quarantine is
# reported as informational, with when its records leave the window, never as
# F1 or F2. A list that is missing, unreadable or empty, or that holds a `?`
# for something the scan could not read for certain, lifts nothing: an audit
# that cannot see the tree reports rather than going quiet.
#
# THE INPUT IS THE LEDGER, NEVER A LOG. Every `.flaky` execution — including
# clean first-try passes, which are what prove a flake is fixed — appends one
# JSONL record to `$TBD_RETRY_METRICS_PATH`, uploaded as the `retry-metrics`
# artifact by the `test` job. Keys: schema/testID/issue/attempts/outcome/file/line.
# That schema is a consumed API; this script is the consumer. Parsing `swift test`
# output instead would re-introduce exactly the fragility the ledger removed.
#
# Usage:
#   scripts/nightly-quarantine-audit.sh run                      # CI: fetch + analyze
#   scripts/nightly-quarantine-audit.sh fetch     --out-dir DIR [--days N]
#   scripts/nightly-quarantine-audit.sh states    --ledger-dir DIR --out FILE
#   scripts/nightly-quarantine-audit.sh inventory    --out FILE [--root DIR]
#   scripts/nightly-quarantine-audit.sh trait-issues --out FILE [--root DIR]
#   scripts/nightly-quarantine-audit.sh analyze   --ledger-dir DIR --runs-file F \
#                                                 --issue-states F [--inventory F] \
#                                                 [--trait-issues F]
#
# The split exists so `analyze` is a PURE FUNCTION of its input files and can be
# proven against known-positive fixtures with no network — see
# scripts/nightly-quarantine-audit.test.sh. An audit that has only ever been run
# against a healthy codebase is indistinguishable from one that never fires.
#
# Exit: 0 = no findings, 1 = findings (report on stdout either way), 2 = usage/input error.
#
# Test seams (env):
#   AUDIT_GH_CMD    command standing in for `gh`   (default: gh)
#   AUDIT_REPO      owner/repo for gh queries      (default: cheapsteak/tbd)
#   AUDIT_TODAY     ISO date used in the header    (default: today, UTC)

set -uo pipefail

# --- Contract constants -------------------------------------------------------

# THE EXCLUSION LIST IS EXACTLY ONE ENTRY, and growing it is a contract change.
# `retriesUntilPass()` fails once and passes on retry BY DESIGN on every run, so
# that a quarantine mechanism which silently stopped retrying cannot look
# identical to a working one. Its issue (#499) is a permanently-open fixture
# anchor, so F1/F2 would nag about a test that is doing its job.
readonly EXCLUDED_TEST_ID="TBDDaemonTests.FlakyQuarantineSelfTests/retriesUntilPass()"

# `alwaysFails()` shares issue #499 and is DELIBERATELY NOT EXCLUDED. It is gated
# off by TBD_FLAKY_SELFTEST_FAILURE, which nothing in CI sets, so it must
# contribute zero records. If records appear, the gate leaked into CI and F3
# reports it. An exclusion list grown to cover a broken gate turns the gate into
# silence — slice E was asked to add this entry in review and refused. Honoured.
readonly GATE_LEAK_SUFFIX="/alwaysFails()"

readonly EXPECTED_SCHEMA=1
readonly DEFAULT_WINDOW_DAYS=7
# F2 needs enough observations that "all green" means something. One clean run is
# not evidence a flake is gone; five is a week of nightlies-plus-merges.
readonly DEFAULT_MIN_RUNS=5

# The job in test.yml that writes and uploads the ledger, and the prefix its
# test-pass steps share. A run owes a `retry-metrics` artifact only once one of
# those steps has run to an end: the ledger is appended by the test process, so
# a job that never reached a pass has nothing to upload. The harness holds the
# prefix against test.yml, so a renamed pass cannot quietly excuse every run.
readonly TEST_JOB_NAME="test"
readonly TEST_PASS_STEP_PREFIX="Test ("

GH_CMD="${AUDIT_GH_CMD:-gh}"
REPO="${AUDIT_REPO:-cheapsteak/tbd}"

die() { echo "nightly-quarantine-audit: $*" >&2; exit 2; }

# --- fetch: CI runs -> ledger dir + runs.tsv ----------------------------------

# Downloads every `retry-metrics` artifact from `main` runs of the Test workflow
# inside the window. Writes:
#   $out/ledger/<runId>.jsonl   one file per run that produced an artifact
#   $out/runs.tsv               runId \t createdAt \t yes|no|unreadable|skipped:<reason>
# The runs.tsv "no" rows are the whole point of F5: `test.yml` uploads with
# `if-no-files-found: warn`, which is invisible unless something looks for it.
#
# ONLY success/failure runs are eligible. A CANCELLED run never reaches the
# upload step, so counting it as "no artifact" reports a concurrency cancellation
# as a broken ledger — measured, not theorised: the first live run of this audit
# reported 30 missing artifacts, of which the three post-feature ones were all
# `cancel-in-progress` cancellations. Ineligible runs are recorded as
# `skipped:<conclusion>` so they stay visible without being counted.
#
# An eligible run without an artifact owes one only if its `test` job ran a
# test pass; `test_job_excuse` reads the run's jobs to decide. A run's
# conclusion does not say: when no macOS runner picks up `test`, GitHub cancels
# that job with zero steps after about 15 minutes ("The job was not acquired by
# Runner of type hosted even after multiple attempts") and concludes the RUN
# `failure`. Measured on `main` in one week: six runs ended that way, each
# with a zero-step `test` job and no artifacts at all. Excused runs are
# recorded as `skipped:<reason>`, like the ineligible ones. A jobs lookup that
# fails, or a jobs list with no `test` job, excuses nothing: the run stays
# `no`, because only evidence that the passes never ran clears it.
fetch() {
  local out_dir="" days="$DEFAULT_WINDOW_DAYS"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --out-dir) out_dir="${2:-}"; shift 2 ;;
      --days)    days="${2:-}"; shift 2 ;;
      *) die "fetch: unknown argument $1" ;;
    esac
  done
  [[ -n "$out_dir" ]] || die "fetch: --out-dir is required"
  mkdir -p "$out_dir/ledger" || die "fetch: cannot create $out_dir/ledger"
  : > "$out_dir/runs.tsv"

  local since
  since="$(iso_days_ago "$days")"

  local runs
  runs="$("$GH_CMD" run list --repo "$REPO" --workflow test.yml --branch main \
            --status completed --limit 100 \
            --json databaseId,createdAt,conclusion --jq \
            ".[] | select(.createdAt >= \"$since\") | [.databaseId, .createdAt, .conclusion] | @tsv")" \
    || die "fetch: gh run list failed"

  if [[ -z "$runs" ]]; then
    echo "fetch: no completed main runs of test.yml since $since" >&2
    return 0
  fi

  local run_id created conclusion artifact_id excuse
  while IFS=$'\t' read -r run_id created conclusion; do
    [[ -n "$run_id" ]] || continue
    case "$conclusion" in
      success|failure) ;;
      *) printf '%s\t%s\tskipped:%s\n' "$run_id" "$created" "${conclusion:-unknown}" >> "$out_dir/runs.tsv"
         continue ;;
    esac
    artifact_id="$("$GH_CMD" api "repos/$REPO/actions/runs/$run_id/artifacts" \
                     --jq '.artifacts[] | select(.name == "retry-metrics" and .expired == false) | .id' \
                     2>/dev/null | head -1)"
    if [[ -z "$artifact_id" ]]; then
      # `filter=latest`: for a re-run, the attempt whose `test` job counts is
      # the newest one, and its artifact is the one this run would carry.
      excuse="$("$GH_CMD" api -X GET "repos/$REPO/actions/runs/$run_id/jobs" \
                  -f filter=latest -f per_page=100 2>/dev/null | test_job_excuse)"
      if [[ -n "$excuse" ]]; then
        printf '%s\t%s\tskipped:%s\n' "$run_id" "$created" "$excuse" >> "$out_dir/runs.tsv"
      else
        printf '%s\t%s\tno\n' "$run_id" "$created" >> "$out_dir/runs.tsv"
      fi
      continue
    fi
    local tmp_zip="$out_dir/ledger/$run_id.zip"
    if "$GH_CMD" api "repos/$REPO/actions/artifacts/$artifact_id/zip" > "$tmp_zip" 2>/dev/null \
       && unzip -p "$tmp_zip" > "$out_dir/ledger/$run_id.jsonl" 2>/dev/null; then
      printf '%s\t%s\tyes\n' "$run_id" "$created" >> "$out_dir/runs.tsv"
    else
      # The artifact exists but could not be read. That is not "no artifact" —
      # reporting it as such would blame the test job for a download failure.
      printf '%s\t%s\tunreadable\n' "$run_id" "$created" >> "$out_dir/runs.tsv"
    fi
    rm -f "$tmp_zip"
  done <<< "$runs"
}

# Reads one run's jobs (`GET /actions/runs/<id>/jobs`) on stdin and prints why
# its `test` job owes no ledger, or nothing when it does:
#   test-skipped      the job was skipped: the Swift suite gate answered `false`
#   test-not-started  the job's steps are an empty list: no runner picked it up
#   test-no-pass      no test-pass step ran to an end: the job stopped before
#                     its first pass, or was cut off partway through it
# A job with a pass that ran to an end, passing or failing, owes the artifact.
# The passes after 1a wait for it to end, and 1a holds `retriesUntilPass()`,
# which writes a record whenever it runs. A 1a that ends before reaching it (a
# guard, a crash, a watchdog kill) leaves no ledger, and its run is reported as
# missing one: the error lands on the side of reporting. Input that is not a
# jobs list, one with no `test` job, or a `test` job whose `steps` is missing
# or not a list prints nothing and excuses nothing.
test_job_excuse() {
  jq -r --arg job "$TEST_JOB_NAME" --arg prefix "$TEST_PASS_STEP_PREFIX" '
    def is_test_pass: (.name // "") | startswith($prefix);
    def ran_to_an_end: .conclusion == "success" or .conclusion == "failure";
    [.jobs[]? | select(.name == $job)] | first // empty
    | if .conclusion == "skipped" then "test-skipped"
      elif (.steps | type) != "array" then empty
      elif (.steps | length) == 0 then "test-not-started"
      elif (any(.steps[]; is_test_pass and ran_to_an_end) | not) then "test-no-pass"
      else empty end
  ' 2>/dev/null
}

iso_days_ago() {
  local days="$1"
  # BSD date (macOS) and GNU date (ubuntu) disagree on relative-date syntax, and
  # this script runs on both: locally for its tests, on ubuntu in CI.
  date -u -v-"${days}"d +%Y-%m-%dT%H:%M:%SZ 2>/dev/null \
    || date -u -d "${days} days ago" +%Y-%m-%dT%H:%M:%SZ
}

# --- states: distinct issues in the ledger -> issue \t OPEN|CLOSED ------------

states() {
  local ledger_dir="" out=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --ledger-dir) ledger_dir="${2:-}"; shift 2 ;;
      --out)        out="${2:-}"; shift 2 ;;
      *) die "states: unknown argument $1" ;;
    esac
  done
  [[ -n "$ledger_dir" && -n "$out" ]] || die "states: --ledger-dir and --out are required"
  : > "$out"

  local issue state
  for issue in $(distinct_issues "$ledger_dir"); do
    state="$("$GH_CMD" issue view "$issue" --repo "$REPO" --json state --jq .state 2>/dev/null)"
    # An unreadable issue is recorded as UNKNOWN rather than assumed OPEN: a
    # lookup failure must not silently read as "quarantine is still justified".
    printf '%s\t%s\n' "$issue" "${state:-UNKNOWN}" >> "$out"
  done
}

distinct_issues() {
  ledger_cat "$1" | jq -r 'select(.issue != null) | .issue' 2>/dev/null | sort -un
}

# `cat` over the ledger dir that tolerates an empty/absent dir (jq -s [] is the
# correct answer for "no records", and must not be an error). Files are read in
# name order, which is run order: `fetch` names each file after its run, run
# IDs grow with time, and the IDs in one window have the same number of digits.
# So a test's last record is its newest, whatever order `find` lists files in.
ledger_cat() {
  local dir="$1" f
  [[ -d "$dir" ]] || return 0
  find "$dir" -name '*.jsonl' -type f 2>/dev/null | LC_ALL=C sort | while IFS= read -r f; do
    cat -- "$f"
  done
}

# --- inventory: source-tree `.flaky(issue:)` sites ----------------------------

# Emits: file \t funcName \t issue — one row per `.flaky(` in the code of a
# Swift file under Tests/. Feeds F6 (informational): a quarantine the ledger
# has never seen. scripts/flake-verify.sh reads it to decide whether a target
# is quarantined, and scripts/flake-ledger.py to find the issue a test's trait
# names; both match a row to a test by its file and function name.
#
# The scan blanks the comments and string literals of each Swift file that
# names `flaky`, delimiting them as Swift's lexer does, so a doc-comment
# example, a trait commented out and a trait quoted in a message make no row:
#   - A line comment ends at a CR or an LF. Block comments nest. A `#/`
#     regex runs to `/` and its `#`s, and a `\` in it makes the character
#     after it part of the pattern.
#   - A backticked name is a name, whatever it holds: in `` `says "hi"` ``
#     the quotes open no string, and in `` `cases (` `` the parenthesis
#     opens none.
#   - A string's opener, `"` or `"""` after any number of `#`s, sets its
#     closer; an escape is `\` and those `#`s, and `\(…)` holds code read the
#     same way. `"""` opens a multi-line string, except that after `#`s it
#     opens a one-line string when a `"` and those `#`s follow later on its
#     line: `#""""#` is the string `""`.
# It reads what is left as Swift:
#   - An attribute precedes its declaration, so a `.flaky(` inside the
#     parentheses of a `@Test(` attribute belongs to the first `func` after
#     the attribute's `)`, however the lines break and whatever attributes and
#     modifiers stand between. A `{`, `}` or `;` outside parentheses before
#     that `func` means the declaration was lost, not found.
#   - The function is spelled as its test ID spells it: backticks around a
#     plain identifier are dropped, and kept around a raw identifier.
#   - The issue is `issue:` and a decimal literal, whitespace anywhere between
#     the parts; `1_201` and `01201` read as 1201. `.flaky(issue:)` with
#     nothing after the colon is the function's name, not a trait: no row.
# A `.flaky(` the scan cannot attach for certain still gets a row, with `?` in
# each column it cannot fill and a line on stderr saying where: the function
# when the `.flaky(` is in code outside a `@Test(` attribute (a stored trait,
# a helper) or the attribute's `func` is lost, the issue when it is given
# another way (a constant, an expression, a hex literal). No function and no
# issue is spelled `?`, so the consumers pass over that column: the ledger
# adopts no issue through the row, and flake-verify, finding no row for a
# target quarantined only through it, reads the target's retry records as
# unexpected and fails every iteration rather than pass a fix. F6 names the
# row. A row whose backticked name holds a `(` or a `/` gets a line on stderr
# too: the flake tools start a test's name after its test ID's last `/` and
# end it at its first `(`, so they match no test to it.
#
# The scan does not see a trait made through a stored reference to
# `.flaky(issue:)`, or a Swift file reached through a symbolic link, and a
# bare `/…/` regex literal holding a quote, a backtick or a comment opener can
# make it misread what follows. A comment, string or regex it reads as open at
# the end of a file, which in a file that compiles is such a misread, gets a
# line on stderr naming where it opens, and fails the command when a `.flaky(`
# follows it, since that may be a quarantine the rows leave out. A misread that
# a later delimiter closes again is silent. A file or directory under Tests/ it
# cannot look up or read, or a missing Tests/, fails the command, which every
# caller treats as fatal.
inventory() {
  local out="" root="."
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --out)  out="${2:-}"; shift 2 ;;
      --root) root="${2:-}"; shift 2 ;;
      *) die "inventory: unknown argument $1" ;;
    esac
  done
  [[ -n "$out" ]] || die "inventory: --out is required"
  : > "$out" || die "inventory: cannot write $out"

  python3 -I -S -B - "$root" > "$out" <<'PY' || exit 2
import os, re, stat, sys

# What opens a comment, a string or a #/ regex, and a backticked name, read
# whole; INNER adds the parentheses of an interpolation.
TOP = re.compile(r'//|/\*|#*"|#+/|`[^`\r\n]*`')
INNER = re.compile(r'//|/\*|#*"|#+/|[()]|`[^`\r\n]*`')
BLOCK = re.compile(r'/\*|\*/')
# A line ends at a CR, an LF or a CRLF, as a Swift line does.
EOL = re.compile(r'[\r\n]|\Z')
LINE_BREAK = re.compile(r'\r\n?|\n')
# A parenthesis, a brace or a semicolon, and a backticked name, read whole so
# that what it holds counts as none of them.
DELIMITER = re.compile(r'`[^`\r\n]*`|[(){};]')
TEST = re.compile(r'@(?:Testing\.)?Test[ \t]*\(')
FLAKY = re.compile(r'\.`?flaky`?\s*\(')
ISSUE = re.compile(r'\s*`?issue`?\s*:\s*(?:([0-9][0-9_]*)\s*[,)]|\))')
FUNC = re.compile(r'\bfunc\b')
NAME = re.compile(r'\s+(`[^`\r\n]+`|[^\W\d]\w*)\s*[(<]')
PLAIN = re.compile(r'[^\W\d]\w*\Z')


def code_of(text):
    """`text` with every comment and string literal blanked, newlines kept,
    and the offset and token of the literal that the end of the text leaves
    open, or None."""
    n, out = len(text), list(text)
    unclosed = None

    def blank(a, b):
        for k in range(a, b):
            if out[k] != "\n":
                out[k] = " "

    # Each *_end returns the offset just past what it reads, or -1 when the
    # end of the text comes first.
    def block_end(i):
        depth = 0
        for m in BLOCK.finditer(text, i):
            depth += 1 if m.group() == "/*" else -1
            if depth == 0:
                return m.end()
        return -1

    def string_end(i, hashes):
        q = i + len(hashes)
        # `#"""` opens a one-line string when a `"` and its `#`s follow later
        # on the line, as `#""""#` does; otherwise `"""` opens a multi-line one.
        line_end = EOL.search(text, q).start()
        multi = text.startswith('"""', q) and not (hashes and '"' + hashes in text[q + 2:line_end])
        close = ('"""' if multi else '"') + hashes
        escape = "\\" + hashes
        i = q + (3 if multi else 1)
        while i < n:
            if text.startswith(close, i):
                return i + len(close)
            if text.startswith(escape, i):
                i += len(escape)
                i = code_end(i + 1, INNER) if text.startswith("(", i) else i + 1
                if i < 0:
                    return -1
            elif text[i] in "\r\n" and not multi:
                return i
            else:
                i += 1
        return -1

    def regex_end(i, hashes):
        close = "/" + hashes
        while i < n:
            if text.startswith(close, i):
                return i + len(close)
            i += 2 if text[i] == "\\" else 1  # `\` makes the next character part of the pattern
        return -1

    def code_end(i, tokens):
        """Reads code from `i` to the end of the text or, in an interpolation,
        to just past the `)` that closes it."""
        nonlocal unclosed
        depth = 0
        while True:
            m = tokens.search(text, i)
            if m is None:
                return n if tokens is TOP else -1
            start, token, i = m.start(), m.group(), m.end()
            if token == "(":
                depth += 1
            elif token == ")":
                if depth == 0:
                    return i
                depth -= 1
            elif token.startswith("`"):
                pass  # a backticked name is a name, whatever it holds
            else:
                if token == "//":
                    i = EOL.search(text, start).start()
                elif token == "/*":
                    i = block_end(start)
                elif token.endswith("/"):
                    i = regex_end(i, token[:-1])
                else:
                    i = string_end(start, token[:-1])
                if i < 0:
                    blank(start, n)
                    unclosed = (start, token)  # the outermost is set last
                    return -1
                blank(start, i)

    code_end(0, TOP)
    return "".join(out), unclosed


def line_of(text, offset):
    """The number of the line that `offset` is on, counted from 1."""
    return len(LINE_BREAK.findall(text, 0, offset)) + 1


def lost(between):
    """Whether a `{`, `}` or `;` stands outside parentheses between an
    attribute and the `func` after it, where only attributes and modifiers
    may stand."""
    depth = 0
    for ch in DELIMITER.findall(between):
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        elif ch in "{};" and depth <= 0:
            return True
    return False


def test_function(code, close):
    """The function that the attribute whose `)` is at `close` belongs to."""
    m = FUNC.search(code, close + 1)
    if m is None or lost(code[close + 1:m.start()]):
        return "?"
    m = NAME.match(code, m.end())
    if m is None:
        return "?"
    name = m.group(1)
    if name.startswith("`") and PLAIN.match(name[1:-1]):
        name = name[1:-1]
    return name


def rows_of(path, text):
    """The file's rows, and whether a quarantine in it may be hidden."""
    code, unclosed = code_of(text)
    hidden = False
    if unclosed is not None:
        start, token = unclosed
        line = line_of(text, start)
        if token == "/*":
            kind = "block comment"
        elif token.endswith("/"):
            kind = "regex"
        else:
            kind = "string"
        hidden = FLAKY.search(text, start) is not None
        if hidden:
            consequence = ("so a .flaky( after it may be a quarantine it cannot see; if the file compiles, "
                           "the fix is in the inventory's reader in scripts/nightly-quarantine-audit.sh")
        else:
            consequence = "and no .flaky( follows it"
        sys.stderr.write(f"nightly-quarantine-audit: inventory: {path}:{line}: "
                         f"the inventory reads this {kind} as open to the end of the file, {consequence}\n")
    # The `(` of each `@Test(` attribute and its matching `)`, or -1 if none.
    spans = []
    for m in TEST.finditer(code):
        depth, close = 0, -1
        for p in DELIMITER.finditer(code, m.end() - 1):
            if p.group() == "(":
                depth += 1
            elif p.group() == ")":
                depth -= 1
                if depth == 0:
                    close = p.start()
                    break
        spans.append((m.end() - 1, close))
    rows = []
    for m in FLAKY.finditer(code):
        issue = ISSUE.match(code, m.end())
        if issue is None:
            number = "?"
        elif issue.group(1) is None:
            continue
        else:
            number = str(int(issue.group(1).replace("_", "")))
        func = "?"
        for open_, close in spans:
            if open_ < m.start() and (close < 0 or m.start() < close):
                func = test_function(code, close) if close >= 0 else "?"
                break
        line = line_of(text, m.start())
        unread = [what for what, value in (("test function", func), ("issue", number)) if value == "?"]
        if unread:
            sys.stderr.write(f"nightly-quarantine-audit: inventory: {path}:{line}: cannot read the "
                             f"{' and '.join(unread)} of this .flaky(, so its row says ?\n")
        if "(" in func or "/" in func:
            sys.stderr.write(f"nightly-quarantine-audit: inventory: {path}:{line}: the flake tools start a "
                             f"test's name after its test ID's last / and end it at its first (, so no test ID "
                             f"they read matches {func}\n")
        rows.append(f"{path}\t{func}\t{number}\n")
    return rows, hidden


def main(root):
    tests = os.path.join(root, "Tests")
    rows, hidden = [], False

    def fail(error):
        raise error

    try:
        for directory, subdirectories, files in os.walk(tests, onerror=fail):
            subdirectories.sort()
            for name in sorted(files):
                full = os.path.join(directory, name)
                # A file it cannot look up fails the command, as one it cannot read does.
                if not name.endswith(".swift") or not stat.S_ISREG(os.lstat(full).st_mode):
                    continue  # a symbolic link is not followed
                with open(full, "rb") as f:
                    text = f.read().decode("utf-8", "surrogateescape")
                if "flaky" in text:
                    file_rows, file_hidden = rows_of("Tests" + full[len(tests):], text)
                    rows += file_rows
                    hidden = hidden or file_hidden
    except OSError as error:
        sys.exit(f"nightly-quarantine-audit: inventory: {error}")
    if hidden:
        sys.exit(2)
    sys.stdout.buffer.write("".join(rows).encode("utf-8", "surrogateescape"))


main(sys.argv[1])
PY
}

# --- trait-issues: every issue a `.flaky(` in the tree names ------------------

# Emits one line per distinct issue number that a `.flaky(` in a Swift file
# under Tests/ names, and a `?` line when the tree may quarantine an issue the
# scan cannot read. `analyze` decides a lifted quarantine from this list, so a
# trait it misses silences F1 and F2 for a quarantine still in force. It is
# therefore looser than `inventory`, which reads code alone, never a comment
# or a string.
#
# The scan turns each byte Swift reads as whitespace (line break, tab, vertical
# tab, form feed, NUL) into a space, so it reads the tree as one line of bytes
# and a trait split over lines matches. It takes the text from each `.flaky(`
# to the next `)` or `,` (`flaky` may be backticked, and whitespace may sit
# before the `(`):
#   - `issue:` and a decimal literal give that number. Whitespace may sit
#     between the parts, `issue` may be backticked, and `1_201` and `01201`
#     read as 1201.
#   - `issue:` and nothing more is the function's name, `.flaky(issue:)`, as
#     prose and messages write it. It is skipped, so a trait made through a
#     stored reference to the function is the one form the scan cannot see.
#   - Anything else gives `?`: a constant, an expression, a hex literal, a
#     comment between the parts. That trait could be quarantining any issue.
# FlakyTrait's initializer is internal, so outside TestSupport, short of a
# `@testable import`, `.flaky(` is how the trait is made. Comments and strings
# are read like code: one naming a trait holds its issue as quarantined, which
# errs toward reporting.
#
# The list also gets a `?` when a stage of the scan fails, as on a file or
# directory it cannot read or a missing Tests/, and when Tests/ holds a
# symbolic link, which `find` does not follow, or the search for one fails.
# Every `?` comes with a `trait-issues:` line on stderr naming the text, the
# stage, the link or the failed search behind it, beside any error of the
# failing stage; the nightly report carries stderr.
# awk writes its line to "/dev/stderr", a name gawk, mawk and BSD awk each take
# as their own stderr rather than a file to open.
trait_issues() {
  local out="" root="."
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --out)  out="${2:-}"; shift 2 ;;
      --root) root="${2:-}"; shift 2 ;;
      *) die "trait-issues: unknown argument $1" ;;
    esac
  done
  [[ -n "$out" ]] || die "trait-issues: --out is required"
  : > "$out" || die "trait-issues: cannot write $out"

  # Bytes, not characters: in a UTF-8 locale BSD `tr` stops at the first byte
  # that is not UTF-8, such as a Latin-1 `é` in a comment.
  local -x LC_ALL=C
  local -a status
  # shellcheck disable=SC2016 # the backticks are Swift's, not substitutions
  find "$root/Tests" -name '*.swift' -type f -exec cat {} + \
    | tr '\n\t\r\v\f\000' '      ' \
    | grep -oE '\.`?flaky`? *\([^),]*' \
    | awk '
        { sub(/ +$/, ""); text = $0 }
        { sub(/^[^(]*\( */, ""); sub(/^`?issue`? *: */, "") }
        $0 == ""             { next }
        !/^[0-9][0-9_]*$/    { print "trait-issues: cannot read the issue in: " text > "/dev/stderr"
                               print "?"; next }
        { gsub(/_/, ""); while (/^0[0-9]/) sub(/^0/, ""); print }' \
    | sort -u > "$out"
  status=("${PIPESTATUS[@]}")
  [[ "${status[2]}" -eq 1 ]] && status[2]=0  # `grep` found no `.flaky(` at all
  local statuses="${status[*]}" links links_rc  # non-empty: a status per stage
  if [[ "$statuses" != "0 0 0 0 0" ]]; then
    printf 'trait-issues: the scan of %s failed (exit statuses of find, tr, grep, awk, sort: %s)\n' \
      "$root/Tests" "$statuses" >&2
    printf '?\n' >> "$out"
  elif links="$(find "$root/Tests" -type l)"; links_rc=$?; [[ "$links_rc" -ne 0 || -n "$links" ]]; then
    # A search that failed may have missed a link, whatever it printed.
    [[ "$links_rc" -eq 0 ]] || printf 'trait-issues: the search of %s for symbolic links failed\n' "$root/Tests" >&2
    # shellcheck disable=SC2001 # one line per link, each with the prefix
    [[ -z "$links" ]] || sed 's/^/trait-issues: the scan does not follow the symbolic link /' <<< "$links" >&2
    printf '?\n' >> "$out"
  fi
}

# --- analyze: pure function of its input files --------------------------------

# One aggregate object per testID, in exactly slice E's verified shape:
#   jq -s 'group_by(.testID)[] | {testID, issue, records, outcomes}'
# `group_by` keeps a test's records in ledger order, oldest first, so the last
# is its newest: its issue and file label the test, and `issues` lists every
# issue its records carry, newest first.
aggregate() {
  ledger_cat "$1" | jq -s -c '
    map(select(.testID != null))
    | group_by(.testID)[]
    | {
        testID:   .[0].testID,
        issue:    .[-1].issue,
        issues:   (reduce (reverse[] | .issue) as $i ([]; if any(.[]; . == $i) then . else . + [$i] end)),
        file:     .[-1].file,
        line:     .[-1].line,
        records:  length,
        outcomes: (group_by(.outcome) | map({key: (.[0].outcome // "null"), value: length}) | from_entries),
        schemas:  (map(.schema) | unique)
      }
  ' 2>/dev/null
}

# `grep -c` prints 0 AND exits 1 when nothing matches, so the obvious
# `x=$(grep -c ... || echo 0)` yields the string "0\n0" and every later arithmetic
# test on it is a syntax error. Measured on the first live run.
count_matching() {
  local n; n="$(grep -c -- "$(printf '%b' "$1")" "$2" 2>/dev/null)"
  [[ "$n" =~ ^[0-9]+$ ]] && printf '%s' "$n" || printf '0'
}

issue_state() {
  local issue="$1" states_file="$2" row
  row="$(grep -E "^${issue}	" "$states_file" 2>/dev/null | head -1)"
  [[ -n "$row" ]] && printf '%s' "${row#*	}" || printf 'UNKNOWN'
}

# Prints the minute after which test $3's records have all left a window of $4
# days: the createdAt of the newest run whose ledger holds one of them, plus
# the window. `fetch` names each ledger file after its run, and runs file $2
# maps a run to its createdAt. Prints nothing when no run time is known.
window_exit_time() {
  local ledger_dir="$1" runs_file="$2" test_id="$3" days="$4" run_ids newest
  [[ -n "$runs_file" && -f "$runs_file" ]] || return 0
  run_ids="$(find "$ledger_dir" -name '*.jsonl' -type f -exec jq -R -r --arg t "$test_id" \
               'fromjson? | select(.testID == $t) | input_filename | sub(".*/"; "") | sub("[.]jsonl$"; "")' \
               {} + 2>/dev/null | tr '\n' ' ')"
  [[ -n "$run_ids" ]] || return 0
  newest="$(awk -F'\t' -v ids=" $run_ids" 'index(ids, " " $1 " ") { print $2 }' "$runs_file" \
              | LC_ALL=C sort | tail -n 1)"
  [[ -n "$newest" ]] || return 0
  jq -rn --arg at "$newest" --argjson days "$days" \
    '$at | fromdateiso8601 + $days * 86400 | strftime("%Y-%m-%dT%H:%MZ")' 2>/dev/null
}

analyze() {
  local ledger_dir="" runs_file="" issue_states="" inventory_file="" trait_issues_file=""
  local window_days="$DEFAULT_WINDOW_DAYS" min_runs="$DEFAULT_MIN_RUNS"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --ledger-dir)   ledger_dir="${2:-}"; shift 2 ;;
      --runs-file)    runs_file="${2:-}"; shift 2 ;;
      --issue-states) issue_states="${2:-}"; shift 2 ;;
      --inventory)    inventory_file="${2:-}"; shift 2 ;;
      --trait-issues) trait_issues_file="${2:-}"; shift 2 ;;
      --window-days)  window_days="${2:-}"; shift 2 ;;
      --min-runs)     min_runs="${2:-}"; shift 2 ;;
      *) die "analyze: unknown argument $1" ;;
    esac
  done
  [[ -n "$ledger_dir" ]]   || die "analyze: --ledger-dir is required"
  [[ -n "$issue_states" ]] || die "analyze: --issue-states is required"

  # The issue numbers that some `.flaky(` in the tree names (`trait-issues`).
  # Left empty, so that no quarantine reads as lifted, unless the list is
  # readable, has rows, and every row is a literal number: a `?` row stands for
  # a trait or a file the scan could not read, which could name any issue.
  local tree_issues=""
  if [[ -n "$trait_issues_file" && -f "$trait_issues_file" && -r "$trait_issues_file" ]] \
     && ! grep -qvE '^[0-9]+$' "$trait_issues_file"; then
    tree_issues="$(cat "$trait_issues_file")"
  fi

  local findings=() informational=() excluded_note=""
  if [[ -n "$trait_issues_file" && -z "$tree_issues" ]]; then
    informational+=("The tree's trait list (\`trait-issues\`) is missing or empty, or holds a row that is not a literal number, such as the \`?\` for something the scan could not read, so no quarantine was called lifted. For a \`?\`, the scan's \`trait-issues:\` lines on stderr, ahead of this report in the nightly's, name what it could not read.")
  fi
  local agg total_records=0 test_count=0
  agg="$(aggregate "$ledger_dir")"

  local line test_id issue issues records outcomes schemas first_try file
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    test_id="$(printf '%s' "$line"  | jq -r '.testID')"
    issue="$(printf '%s' "$line"    | jq -r '.issue // "null"')"
    issues="$(printf '%s' "$line"   | jq -r '.issues | map(tostring) | join(" ")')"
    records="$(printf '%s' "$line"  | jq -r '.records')"
    outcomes="$(printf '%s' "$line" | jq -r '.outcomes | to_entries | map("\(.key)=\(.value)") | join(", ")')"
    schemas="$(printf '%s' "$line"  | jq -r '.schemas | join(",")')"
    first_try="$(printf '%s' "$line" | jq -r '.outcomes | keys == ["passedFirstTry"]')"
    file="$(printf '%s' "$line"     | jq -r '.file // "?"')"
    test_count=$((test_count + 1))
    total_records=$((total_records + records))

    # F4 — schema drift. Deliberately NOT subject to the exclusion list: this is a
    # property of the artifact format, not of any test's quarantine status, and
    # the fixture's records are as good a witness to a bumped schema as any.
    if [[ "$schemas" != "$EXPECTED_SCHEMA" ]]; then
      findings+=("**F4 — ledger schema drift.** \`$test_id\` has records with schema \`$schemas\`, expected \`$EXPECTED_SCHEMA\`. The retry-metrics schema is a consumed API (Tests/CLAUDE.md); this audit's parsing may be reading the wrong shape. Re-check the consumer before trusting anything else in this report.")
    fi

    # F3 — the CI gate leaked. Reported, never filtered.
    case "$test_id" in
      *"$GATE_LEAK_SUFFIX")
        findings+=("**F3 — THE CI GATE LEAKED.** \`$test_id\` produced $records record(s) ($outcomes). This fixture is gated off by \`TBD_FLAKY_SELFTEST_FAILURE\` and nothing in CI sets it, so it must contribute ZERO records. Something is setting that variable in CI. This is reported rather than excluded on purpose — an exclusion list grown to cover a broken gate turns the gate into silence.")
        continue
        ;;
    esac

    if [[ "$test_id" == "$EXCLUDED_TEST_ID" ]]; then
      excluded_note="\`$test_id\` — permanent fixture for the quarantine mechanism itself (#499, kept open by design). $records record(s): $outcomes. Excluded from F1/F2 by contract; this is the only excluded entry."
      continue
    fi

    # Which of the issues this test's records carry the tree still names. When
    # it names none, and every one is a literal number, the quarantine is
    # lifted: the records come from runs made before its trait was removed,
    # and F1 and F2 would tell the reader to remove a trait already gone.
    # Otherwise the test is quarantined under the newest record's issue that
    # the tree names, since a test's trait is the one its latest run recorded;
    # F1 and F2 are about that issue, whatever older records carry. The list
    # says which issues the tree names, not which test names them, so an issue
    # that another test still carries keeps this one's findings too.
    if [[ -n "$tree_issues" ]]; then
      local i live="" unreadable=0 refs="" traits=""
      for i in $issues; do
        refs="${refs:+$refs, }#$i"
        traits="${traits:+$traits or }\`.flaky(issue: $i)\`"
        if [[ ! "$i" =~ ^[0-9]+$ ]]; then
          unreadable=1
        elif grep -qxF -- "$i" <<< "$tree_issues"; then
          live="$i"
          break
        fi
      done
      if [[ -z "$live" && "$unreadable" -eq 0 ]]; then
        local leaves_after
        leaves_after="$(window_exit_time "$ledger_dir" "$runs_file" "$test_id" "$window_days")"
        informational+=("\`$test_id\` ($refs) has records in the window but no $traits in the tree: its quarantine is lifted.${leaves_after:+ Its records leave the window after $leaves_after.}")
        continue
      fi
      if [[ -n "$live" ]]; then issue="$live"; fi
    fi

    # F1 — quarantine outliving its issue.
    local state
    state="$(issue_state "$issue" "$issue_states")"
    if [[ "$state" == "CLOSED" ]]; then
      findings+=("**F1 — quarantine references a CLOSED issue.** \`$test_id\` is \`.flaky(issue: $issue)\` but #$issue is CLOSED. Either the flake is fixed and the trait should be removed, or the issue was closed prematurely. ($records record(s) in window: $outcomes; $file)")
    elif [[ "$state" == "UNKNOWN" ]]; then
      informational+=("Could not resolve the state of #$issue for \`$test_id\` — the \`gh issue view\` lookup failed. Not treated as OPEN: a failed lookup is not evidence that quarantine is still justified.")
    fi

    # F2 — quietly fixed. Needs enough observations to mean anything.
    if [[ "$first_try" == "true" && "$records" -ge "$min_runs" ]]; then
      findings+=("**F2 — passed first-try every run in the window.** \`$test_id\` (#$issue): $records/$records \`passedFirstTry\` over the last $window_days days. Candidate for removing \`.flaky(issue: $issue)\` — quarantine is a deadline, not a resting place. ($file)")
    fi
  done <<< "$agg"

  # F5 — a run that produced no ledger at all. test.yml uploads with
  # `if-no-files-found: warn`, so a broken wiring is otherwise invisible.
  #
  # Scoped to runs NEWER than the oldest run in the window that DID produce a
  # ledger. A run older than that predates the feature (or predates a fix) and
  # reporting it says "the wiring is broken" about a commit where it did not yet
  # exist. Using the observed first-ledger run rather than a hardcoded date keeps
  # this self-maintaining: nothing to update when the window rolls forward.
  # The all-missing case is NOT swallowed by that scoping — it is its own finding.
  local runs_total=0 runs_with=0 runs_without=0 runs_unreadable=0 runs_skipped=0 skip_reasons=""
  if [[ -n "$runs_file" && -f "$runs_file" ]]; then
    runs_total=$(count_matching '.' "$runs_file")
    runs_with=$(count_matching '\tyes$' "$runs_file")
    runs_unreadable=$(count_matching '\tunreadable$' "$runs_file")
    runs_skipped=$(count_matching '\tskipped:' "$runs_file")
    runs_without=$(count_matching '\tno$' "$runs_file")
    # One "reason: count" per kind of ineligible run, so the report says which
    # runs it set aside and why, e.g. "cancelled: 13, test-not-started: 6".
    skip_reasons="$(awk -F'\t' '$3 ~ /^skipped:/ { print substr($3, 9) }' "$runs_file" \
                      | LC_ALL=C sort | uniq -c | awk '{ printf "%s%s: %s", sep, $2, $1; sep = ", " }')"

    local first_ledger_at="" late_missing=""
    if [[ "$runs_with" -gt 0 ]]; then
      # awk, not `grep '\t…'`: `\t` in a grep pattern is a tab to BSD grep and
      # a plain `t` to GNU grep, so on the ubuntu runner that pattern matches
      # no row, the date is empty, and every `no` row counts as late.
      first_ledger_at="$(awk -F'\t' '$3 == "yes" { print $2 }' "$runs_file" | sort | head -1)"
      late_missing="$(awk -F'\t' -v since="$first_ledger_at" \
        '$3 == "no" && $2 > since { print $1 }' "$runs_file" | tr '\n' ' ')"
    fi

    local eligible=$((runs_with + runs_without + runs_unreadable))
    if [[ "$runs_with" -eq 0 && "$eligible" -gt 0 ]]; then
      findings+=("**F5 — NO run in the window produced a \`retry-metrics\` artifact at all** ($eligible eligible run(s)). Either the ledger wiring is entirely broken or the artifacts have expired. Nothing in this report about quarantine health can be trusted until that is resolved — an empty ledger reads exactly like a healthy one.")
    elif [[ -n "$late_missing" ]]; then
      findings+=("**F5 — run(s) after the ledger was already working produced NO \`retry-metrics\` artifact.** \`if-no-files-found: warn\` does not fail the job, so this is invisible unless something looks for it. Run IDs: $late_missing(first ledger in window: $first_ledger_at)")
    fi
    if [[ "$runs_unreadable" -gt 0 ]]; then
      informational+=("$runs_unreadable run(s) had a \`retry-metrics\` artifact this audit could not download or unzip. Not counted as F5 — a download failure is not the test job's fault.")
    fi
  fi

  # F6 — informational only. `alwaysFails()` is legitimately absent from the
  # ledger (it is gated off), so a FINDING here would directly contradict F3.
  if [[ -n "$inventory_file" && -f "$inventory_file" ]]; then
    local inv_file inv_func inv_issue
    while IFS=$'\t' read -r inv_file inv_func inv_issue; do
      [[ -n "$inv_func" ]] || continue
      if [[ "$inv_func" == "?" ]]; then
        informational+=("A \`.flaky(issue: $inv_issue)\` in \`$inv_file\` belongs to no test function the inventory can name: it is outside a \`@Test(...)\` attribute, or no \`func\` could be read after it. No test is known to be quarantined by it.")
        continue
      fi
      if ! printf '%s' "$agg" | jq -e --arg f "/$inv_func()" 'select(.testID | endswith($f))' >/dev/null 2>&1; then
        informational+=("\`$inv_func()\` in \`$inv_file\` is \`.flaky(issue: $inv_issue)\` but has NO records in the window — it never ran, or it is gated off. (\`alwaysFails()\` is expected here.)")
      fi
    done < "$inventory_file"
  fi

  # --- report ---
  local today="${AUDIT_TODAY:-$(date -u +%Y-%m-%d)}"
  echo "## Quarantine audit — $today"
  echo
  echo "Window: last $window_days days of \`main\` runs of \`test.yml\`. Source: the \`retry-metrics\` JSONL ledger (no log parsing)."
  echo
  echo "- Runs examined: **$runs_total** — $runs_with with a ledger artifact, $runs_without without, $runs_unreadable unreadable, $runs_skipped ineligible${skip_reasons:+ ($skip_reasons)}"
  echo "- Quarantined tests seen: **$test_count**, total records: **$total_records**"
  echo

  if [[ ${#findings[@]} -eq 0 ]]; then
    echo "### No findings"
    echo
    # Say what was actually checked, not "everything is fine". $runs_without is
    # deliberately reported here even in the clean case: those runs predate the
    # first ledger in the window, and a reader deserves the number rather than a
    # blanket reassurance the data does not support.
    echo "No quarantine references a closed issue, none passed first-try across the whole window (threshold: $min_runs runs), and the self-test gate has not leaked."
    echo
    echo "Ledger coverage: $runs_with of $((runs_with + runs_without + runs_unreadable)) eligible run(s) carried a \`retry-metrics\` artifact. The $runs_without without one all predate the oldest ledger in this window, so they are treated as pre-feature rather than as a wiring break — see F5."
  else
    echo "### Findings (${#findings[@]})"
    echo
    local f
    for f in "${findings[@]}"; do echo "- $f"; echo; done  # non-empty: the else of the length check
  fi
  echo

  if [[ -n "$excluded_note" ]]; then
    echo "### Excluded by contract (1)"
    echo
    echo "- $excluded_note"
    echo
  fi

  if [[ ${#informational[@]} -gt 0 ]]; then
    echo "### Informational (${#informational[@]}) — not findings"
    echo
    local i
    for i in "${informational[@]}"; do echo "- $i"; echo; done  # non-empty: inside the length check
  fi

  [[ ${#findings[@]} -eq 0 ]]
}

# --- run: the CI entry point --------------------------------------------------

run() {
  local work_dir="" days="$DEFAULT_WINDOW_DAYS"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --work-dir) work_dir="${2:-}"; shift 2 ;;
      --days)     days="${2:-}"; shift 2 ;;
      *) die "run: unknown argument $1" ;;
    esac
  done
  [[ -n "$work_dir" ]] || work_dir="$(mktemp -d "${TMPDIR:-/tmp}/quarantine-audit.XXXXXX")"
  mkdir -p "$work_dir"
  # Inventory and trait-issues read the source tree, so anchor them to the repo
  # rather than to whatever cwd the caller happens to have.
  local repo_root; repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

  fetch --out-dir "$work_dir" --days "$days" || return 2
  states --ledger-dir "$work_dir/ledger" --out "$work_dir/issue-states.tsv" || return 2
  inventory --out "$work_dir/inventory.tsv" --root "$repo_root" || return 2
  trait_issues --out "$work_dir/trait-issues.txt" --root "$repo_root" || return 2
  analyze --ledger-dir "$work_dir/ledger" \
          --runs-file "$work_dir/runs.tsv" \
          --issue-states "$work_dir/issue-states.tsv" \
          --inventory "$work_dir/inventory.tsv" \
          --trait-issues "$work_dir/trait-issues.txt" \
          --window-days "$days"
}

main() {
  local cmd="${1:-}"
  [[ $# -gt 0 ]] && shift
  case "$cmd" in
    run)       run "$@" ;;
    fetch)     fetch "$@" ;;
    states)    states "$@" ;;
    inventory) inventory "$@" ;;
    trait-issues) trait_issues "$@" ;;
    analyze)   analyze "$@" ;;
    *) die "usage: $0 {run|fetch|states|inventory|trait-issues|analyze} [...]" ;;
  esac
}

# Source-guard: the test file sources this for its functions without running main.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
