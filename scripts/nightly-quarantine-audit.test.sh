#!/usr/bin/env bash
# Tests for scripts/nightly-quarantine-audit.sh
# Run: bash scripts/nightly-quarantine-audit.test.sh
#
# WHY THIS FILE EXISTS, in one sentence: a quarantine audit that silently never
# fires is indistinguishable from a clean codebase. Three of the test-hardening
# program's broken instruments were in the verification layer rather than the
# measurement layer — a poller that matched its own posts, a tally that grepped
# for a glyph the toolchain never prints, a spinner-survival check that cleared
# its PID array before checking. So every finding below is proven to FIRE on a
# known-positive input, and then MUTATION-CHECKED: the guard is broken on a copy
# of the script and the same input must stop reporting. A check that cannot fail
# is not a check.
#
# No network. `analyze` is a pure function of its input files, which is the whole
# reason fetch/states/inventory are separate subcommands.
# shellcheck disable=SC2329 # test_* are dispatched dynamically via `declare -F` below
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/nightly-quarantine-audit.sh"

FAIL=0
assert_eq()       { if [[ "$2" == "$3" ]]; then echo "ok   - $1"; else echo "FAIL - $1: expected [$2] got [$3]"; FAIL=1; fi; }
assert_contains() { if [[ "$2" == *"$3"* ]]; then echo "ok   - $1"; else echo "FAIL - $1: output lacks [$3]"; FAIL=1; fi; }
assert_lacks()    { if [[ "$2" != *"$3"* ]]; then echo "ok   - $1"; else echo "FAIL - $1: output unexpectedly contains [$3]"; FAIL=1; fi; }
# Every temp dir lives under one root, removed when the harness exits. Cases
# that make a file or directory unreadable restore it themselves; the `chmod`
# here covers a run that stops before they do.
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/audit-test.XXXXXX")"
trap 'chmod -R u+rwx "$SCRATCH" 2>/dev/null; rm -rf "$SCRATCH"' EXIT
mktmpd()          { mktemp -d "$SCRATCH/d.XXXXXX"; }

# Build a work dir: $1 = ledger JSONL on stdin, plus default runs/states files.
mk_work() {
  local d; d="$(mktmpd)"
  mkdir -p "$d/ledger"
  cat > "$d/ledger/run1.jsonl"
  printf '1\t2026-07-20T00:00:00Z\tyes\n' > "$d/runs.tsv"
  : > "$d/issue-states.tsv"
  printf '%s' "$d"
}

# Run `analyze` against a work dir. Sets ANALYZE_OUT and ANALYZE_RC as globals
# rather than echoing the report: `out="$(analyze_in ...)"` would run the whole
# function in a command-substitution SUBSHELL, so the exit code it recorded would
# be discarded and every rc assertion would read a stale value. That is the same
# family of defect as a check that cannot fail. AUDIT_UNDER_TEST, when set,
# names a script to run in place of the real one (a mutant).
ANALYZE_OUT=""
ANALYZE_RC=0
analyze_in() {
  local d="$1"; shift
  ANALYZE_OUT="$(AUDIT_TODAY=2026-07-27 bash "${AUDIT_UNDER_TEST:-$SCRIPT}" analyze \
          --ledger-dir "$d/ledger" --runs-file "$d/runs.tsv" \
          --issue-states "$d/issue-states.tsv" "$@" 2>&1)"
  ANALYZE_RC=$?
}

# Run a MUTATED copy of the script — `sed -E "$1"` applied to the source.
analyze_mutated() {
  local sed_expr="$1" d="$2"; shift 2
  local mutant; mutant="$(mktmpd)/mutant.sh"
  sed -E "$sed_expr" "$SCRIPT" > "$mutant"
  AUDIT_TODAY=2026-07-27 bash "$mutant" analyze \
    --ledger-dir "$d/ledger" --runs-file "$d/runs.tsv" \
    --issue-states "$d/issue-states.tsv" "$@" >/dev/null 2>&1
  echo $?
}

# Like analyze_in, against a MUTATED copy of the script (`sed -E "$1"`).
analyze_in_mutant() {
  local sed_expr="$1"; shift
  AUDIT_UNDER_TEST="$(mk_mutant "$sed_expr")" analyze_in "$@"
}

# ---------------------------------------------------------------------------
# TRUE NEGATIVE — the real artifact, byte for byte
# ---------------------------------------------------------------------------

# This is the actual content of the `retry-metrics` artifact from CI run
# 30145614672 (slice E's end-to-end verification, PR #500). Kept verbatim rather
# than fetched, so this test is offline and stable: it is the shape a HEALTHY
# repo produces today, and the audit must report nothing on it.
readonly REAL_ARTIFACT='{"attempts":2,"file":"Tests/TBDDaemonTests/FlakyQuarantineSelfTests.swift","issue":499,"line":29,"outcome":"passedOnRetry","schema":1,"testID":"TBDDaemonTests.FlakyQuarantineSelfTests/retriesUntilPass()"}'

test_real_artifact_is_clean() {
  local d; d="$(printf '%s\n' "$REAL_ARTIFACT" | mk_work)"
  printf '499\tOPEN\n' > "$d/issue-states.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "real artifact from run 30145614672 -> exit 0" "0" "$ANALYZE_RC"
  assert_contains "real artifact -> no findings" "$out" "### No findings"
  assert_contains "real artifact -> fixture listed as excluded" "$out" "Excluded by contract (1)"
  assert_contains "real artifact -> record counted" "$out" "total records: **1**"
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# F1 — quarantine referencing a CLOSED issue
# ---------------------------------------------------------------------------

test_f1_fires_on_closed_issue() {
  local d; d="$(mk_work <<'JSON'
{"attempts":1,"file":"Tests/TBDDaemonTests/AcmeTests.swift","issue":458,"line":10,"outcome":"passedFirstTry","schema":1,"testID":"TBDDaemonTests.AcmeTests/racesOnAttach()"}
JSON
)"
  # #458 is a genuinely closed issue in this repo.
  printf '458\tCLOSED\n' > "$d/issue-states.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "closed-issue quarantine -> exit 1" "1" "$ANALYZE_RC"
  assert_contains "F1 named" "$out" "F1 — quarantine references a CLOSED issue"
  assert_contains "F1 names the test" "$out" "AcmeTests/racesOnAttach()"
  assert_contains "F1 names the issue" "$out" "#458 is CLOSED"
  # MUTATION: break the F1 guard; the same input must stop reporting.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  assert_eq "F1 mutation: guard removed -> no longer fires" "0" \
    "$(analyze_mutated 's/if \[\[ "\$state" == "CLOSED" \]\]/if [[ "$state" == "NEVER_MATCHES" ]]/' "$d")"
  rm -rf "$d"
}

test_f1_unknown_state_is_informational_not_a_finding() {
  local d; d="$(mk_work <<'JSON'
{"attempts":1,"file":"Tests/TBDDaemonTests/AcmeTests.swift","issue":777,"line":10,"outcome":"passedFirstTry","schema":1,"testID":"TBDDaemonTests.AcmeTests/racesOnAttach()"}
JSON
)"
  : > "$d/issue-states.tsv"   # lookup failed for #777
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "unresolvable issue state -> exit 0 (not a finding)" "0" "$ANALYZE_RC"
  assert_contains "unresolvable issue state -> informational" "$out" "Could not resolve the state of #777"
  assert_lacks "unresolvable issue state is not reported as CLOSED" "$out" "F1 —"
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# F2 — passed first-try all week
# ---------------------------------------------------------------------------

_six_first_try_records() {
  local i
  for i in 1 2 3 4 5 6; do
    printf '{"attempts":1,"file":"Tests/TBDDaemonTests/AcmeTests.swift","issue":494,"line":%d,"outcome":"passedFirstTry","schema":1,"testID":"TBDDaemonTests.AcmeTests/quietlyFixed()"}\n' "$i"
  done
}

test_f2_fires_when_all_first_try_over_threshold() {
  local d; d="$(_six_first_try_records | mk_work)"
  printf '494\tOPEN\n' > "$d/issue-states.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "6/6 passedFirstTry -> exit 1" "1" "$ANALYZE_RC"
  assert_contains "F2 named" "$out" "F2 — passed first-try every run"
  assert_contains "F2 shows the ratio" "$out" "6/6"
  assert_eq "F2 mutation: threshold made unreachable -> no longer fires" "0" \
    "$(analyze_mutated 's/readonly DEFAULT_MIN_RUNS=5/readonly DEFAULT_MIN_RUNS=9999/' "$d")"
  rm -rf "$d"
}

test_f2_does_not_fire_below_threshold() {
  local d; d="$(mk_work <<'JSON'
{"attempts":1,"file":"Tests/TBDDaemonTests/AcmeTests.swift","issue":494,"line":1,"outcome":"passedFirstTry","schema":1,"testID":"TBDDaemonTests.AcmeTests/quietlyFixed()"}
{"attempts":1,"file":"Tests/TBDDaemonTests/AcmeTests.swift","issue":494,"line":1,"outcome":"passedFirstTry","schema":1,"testID":"TBDDaemonTests.AcmeTests/quietlyFixed()"}
JSON
)"
  printf '494\tOPEN\n' > "$d/issue-states.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "2 clean runs is not evidence of a fix -> exit 0" "0" "$ANALYZE_RC"
  assert_lacks "no F2 below threshold" "$out" "F2 —"
  rm -rf "$d"
}

test_f2_does_not_fire_when_a_retry_happened() {
  local d; d="$({ _six_first_try_records; printf '{"attempts":2,"file":"Tests/TBDDaemonTests/AcmeTests.swift","issue":494,"line":1,"outcome":"passedOnRetry","schema":1,"testID":"TBDDaemonTests.AcmeTests/quietlyFixed()"}\n'; } | mk_work)"
  printf '494\tOPEN\n' > "$d/issue-states.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "one retry in the window -> still quarantined, exit 0" "0" "$ANALYZE_RC"
  assert_lacks "no F2 when a retry occurred" "$out" "F2 —"
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# F3 — the CI gate leaked. REPORTED, never filtered.
# ---------------------------------------------------------------------------

test_f3_fires_on_alwaysfails_records() {
  local d; d="$(mk_work <<'JSON'
{"attempts":3,"file":"Tests/TBDDaemonTests/FlakyQuarantineSelfTests.swift","issue":499,"line":54,"outcome":"failed","schema":1,"testID":"TBDDaemonTests.FlakyQuarantineSelfTests/alwaysFails()"}
JSON
)"
  printf '499\tOPEN\n' > "$d/issue-states.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "alwaysFails record -> exit 1" "1" "$ANALYZE_RC"
  assert_contains "F3 named" "$out" "F3 — THE CI GATE LEAKED"
  assert_contains "F3 explains why it is not excluded" "$out" "turns the gate into silence"
  # THE MUTATION THAT MATTERS: slice E's reviewer proposed exactly this — adding
  # alwaysFails() to the exclusion list. Here it does NOT silence F3, and that is
  # a deliberate ordering property, not luck: the gate-leak check runs BEFORE the
  # exclusion check, so no future edit to the exclusion list can hide a leaked
  # gate. (I wrote this assertion the other way round first, expecting the
  # exclusion to win; the run said otherwise and the implementation was the
  # stronger of the two. Kept as a regression guard on the ordering.)
  assert_eq "F3 ordering: even excluding alwaysFails cannot silence the gate leak" "1" \
    "$(analyze_mutated 's|readonly EXCLUDED_TEST_ID=.*|readonly EXCLUDED_TEST_ID="TBDDaemonTests.FlakyQuarantineSelfTests/alwaysFails()"|' "$d")"
  # And the real kill, so this test is provably coupled to the F3 code path:
  # break the suffix it matches on and the same input must stop reporting.
  assert_eq "F3 mutation: suffix match broken -> no longer fires" "0" \
    "$(analyze_mutated 's|readonly GATE_LEAK_SUFFIX=.*|readonly GATE_LEAK_SUFFIX="/neverMatches()"|' "$d")"
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# F4 — ledger schema drift
# ---------------------------------------------------------------------------

test_f4_fires_on_schema_bump() {
  local d; d="$(mk_work <<'JSON'
{"attempts":1,"file":"Tests/TBDDaemonTests/AcmeTests.swift","issue":494,"line":1,"outcome":"passedFirstTry","schema":2,"testID":"TBDDaemonTests.AcmeTests/racesOnAttach()"}
JSON
)"
  printf '494\tOPEN\n' > "$d/issue-states.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "schema 2 -> exit 1" "1" "$ANALYZE_RC"
  assert_contains "F4 named" "$out" "F4 — ledger schema drift"
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# F5 — a run that produced no ledger artifact at all
# ---------------------------------------------------------------------------

test_f5_fires_on_missing_artifact_after_the_ledger_worked() {
  local d; d="$(printf '%s\n' "$REAL_ARTIFACT" | mk_work)"
  printf '499\tOPEN\n' > "$d/issue-states.tsv"
  {
    printf '1\t2026-07-20T00:00:00Z\tyes\n'
    printf '2\t2026-07-21T00:00:00Z\tno\n'
    printf '3\t2026-07-22T00:00:00Z\tno\n'
  } > "$d/runs.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "artifact stopped appearing after it had worked -> exit 1" "1" "$ANALYZE_RC"
  assert_contains "F5 named" "$out" "F5 — run(s) after the ledger was already working"
  assert_contains "F5 lists the run IDs" "$out" "2 3"
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  assert_eq "F5 mutation: late-missing detection broken -> no longer fires" "0" \
    "$(analyze_mutated 's/\$3 == "no" && \$2 > since/$3 == "never" \&\& $2 > since/' "$d")"
  rm -rf "$d"
}

test_f5_ignores_runs_that_predate_the_first_ledger() {
  # These runs are older than the ledger feature itself. Reporting them says
  # "the wiring is broken" about commits where the wiring did not yet exist.
  local d; d="$(printf '%s\n' "$REAL_ARTIFACT" | mk_work)"
  printf '499\tOPEN\n' > "$d/issue-states.tsv"
  {
    printf '1\t2026-07-20T00:00:00Z\tno\n'
    printf '2\t2026-07-21T00:00:00Z\tno\n'
    printf '3\t2026-07-22T00:00:00Z\tyes\n'
  } > "$d/runs.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "pre-feature runs are not a wiring break -> exit 0" "0" "$ANALYZE_RC"
  assert_lacks "no F5 for runs older than the first ledger" "$out" "F5 —"
  rm -rf "$d"
}

test_f5_does_not_count_cancelled_runs() {
  # MEASURED, not theorised: the first live run of this audit reported 30 missing
  # artifacts, and the three that post-dated the feature were all
  # `cancel-in-progress` cancellations — runs that never reach the upload step.
  # Counting those reports a concurrency cancellation as a broken ledger.
  local d; d="$(printf '%s\n' "$REAL_ARTIFACT" | mk_work)"
  printf '499\tOPEN\n' > "$d/issue-states.tsv"
  {
    printf '1\t2026-07-20T00:00:00Z\tyes\n'
    printf '2\t2026-07-21T00:00:00Z\tskipped:cancelled\n'
    printf '3\t2026-07-22T00:00:00Z\tskipped:cancelled\n'
  } > "$d/runs.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "cancelled runs are not a wiring break -> exit 0" "0" "$ANALYZE_RC"
  assert_lacks "no F5 for cancelled runs" "$out" "F5 —"
  assert_contains "cancelled runs are still visible in the counts" "$out" "2 ineligible"
  rm -rf "$d"
}

test_f5_reports_a_total_absence_of_ledgers_as_its_own_finding() {
  # The scoping above must not swallow the case that matters most: if NOTHING in
  # the window produced a ledger, an empty ledger reads exactly like a healthy one.
  local d; d="$(printf '' | mk_work)"
  {
    printf '1\t2026-07-20T00:00:00Z\tno\n'
    printf '2\t2026-07-21T00:00:00Z\tno\n'
  } > "$d/runs.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "no ledger anywhere in the window -> exit 1" "1" "$ANALYZE_RC"
  assert_contains "total absence named" "$out" "NO run in the window produced a"
  assert_contains "and says why it matters" "$out" "reads exactly like a healthy one"
  rm -rf "$d"
}

# GNU grep reads `\t` in a pattern as a plain `t`; BSD grep reads it as a tab.
# The audit runs on ubuntu and this harness often runs on macOS, where a
# pattern that works only under BSD grep passes and then fails in the nightly.
# A case run with this shim first on PATH gets GNU grep's reading anywhere.
mk_gnu_grep_shim() {
  local dir real; dir="$(mktmpd)"; real="$(command -v grep)"
  cat > "$dir/grep" <<SHIM
#!/usr/bin/env bash
args=()
for a in "\$@"; do args+=("\${a//\\\\t/t}"); done
exec "$real" "\${args[@]}"
SHIM
  chmod +x "$dir/grep"
  printf '%s' "$dir"
}

test_f5_scopes_to_the_first_ledger_under_gnu_grep() {
  local shim; shim="$(mk_gnu_grep_shim)"
  # Premise: the shim reads `\t` as GNU grep does, or this case proves nothing.
  assert_eq "the shim reads \\t as a plain t" "0" \
    "$(printf 'a\tyes\n' | "$shim/grep" -c '\tyes$')"
  local d; d="$(printf '%s\n' "$REAL_ARTIFACT" | mk_work)"
  printf '499\tOPEN\n' > "$d/issue-states.tsv"
  {
    printf '1\t2026-07-19T00:00:00Z\tno\n'
    printf '2\t2026-07-20T00:00:00Z\tyes\n'
    printf '3\t2026-07-21T00:00:00Z\tno\n'
  } > "$d/runs.tsv"
  PATH="$shim:$PATH" analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "a run after the first ledger is still missing one -> exit 1" "1" "$ANALYZE_RC"
  assert_contains "F5 names the first ledger's date under GNU grep" "$out" \
    "Run IDs: 3 (first ledger in window: 2026-07-20T00:00:00Z)"
  rm -rf "$d" "$shim"
}

test_f5_unreadable_artifact_is_informational_not_a_finding() {
  local d; d="$(printf '%s\n' "$REAL_ARTIFACT" | mk_work)"
  printf '499\tOPEN\n' > "$d/issue-states.tsv"
  printf '9\t2026-07-22T00:00:00Z\tunreadable\n' >> "$d/runs.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "unreadable artifact is a download failure, not a wiring break" "0" "$ANALYZE_RC"
  assert_contains "unreadable artifact -> informational" "$out" "could not download or unzip"
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# fetch: which runs owe an artifact
# ---------------------------------------------------------------------------

# `fetch` runs against a stub `gh` (AUDIT_GH_CMD) that answers from fixture
# files and applies `--jq` with jq, as gh does. The jobs fixtures keep the
# fields the audit reads from real `GET /actions/runs/<id>/jobs` responses:
#   ran          a run whose five passes all ran (run 48610417968)
#   not-started  `test` cancelled with zero steps, no runner (run 48655253652)
#   gate-skipped `test` skipped by the Swift suite gate (run 48634368625)
#   no-pass      the build failed, so every pass step was skipped (run 46755090911)
#   failed-pass  pass 1a ran and failed, so the later passes were skipped
#   no-steps     a `test` job whose `steps` field is missing
#   no-test-job  a jobs list that has no `test` job at all
#
# The stub sends a call the way gh does: `-f` fields without `-X GET` make it
# a POST, which these read-only endpoints refuse. `issue view N` answers with
# N's state from the fixture's issue-states.tsv.

mk_gh_stub() {
  local dir; dir="$(mktmpd)"
  cat > "$dir/gh" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
fix="$STUB_FIX"
printf '%s\n' "$*" >> "$fix/calls.log"
jq_expr="." path="" method="" default_method=GET num="" sub="$1"; shift
while [[ $# -gt 0 ]]; do
  case "$1" in
    view) num="$2"; shift 2 ;;
    --jq) jq_expr="$2"; shift 2 ;;
    -X) method="$2"; shift 2 ;;
    -f) default_method=POST; shift 2 ;;
    --repo|--workflow|--branch|--status|--limit|--json) shift 2 ;;
    repos/*) path="$1"; shift ;;
    *) shift ;;
  esac
done
if [[ "$sub" == api && "${method:-$default_method}" != GET ]]; then
  echo "gh: Not Found (HTTP 404)" >&2; exit 1
fi
case "$sub:$path" in
  run:) exec jq -r "$jq_expr" "$fix/runs.json" ;;
  api:*/actions/runs/*/artifacts)
    id="${path%/artifacts}"; id="${id##*/}"
    f="$fix/artifacts-$id.json"; [[ -f "$f" ]] || f="$fix/no-artifacts.json"
    exec jq -r "$jq_expr" "$f" ;;
  api:*/actions/runs/*/jobs)
    id="${path%/jobs}"; id="${id##*/}"
    [[ -f "$fix/jobs-$id.json" ]] || { echo "HTTP 502" >&2; exit 1; }
    exec jq -r "$jq_expr" "$fix/jobs-$id.json" ;;
  api:*/actions/artifacts/*/zip)
    id="${path%/zip}"; id="${id##*/}"
    exec cat "$fix/artifact-$id.zip" ;;
  issue:)
    [[ -f "$fix/issue-states.tsv" ]] || { echo "HTTP 502" >&2; exit 1; }
    exec awk -F'\t' -v n="$num" '$1 == n { print $2 }' "$fix/issue-states.tsv" ;;
esac
echo "gh stub: unhandled call: $sub $path" >&2
exit 1
STUB
  chmod +x "$dir/gh"
  printf '%s' "$dir/gh"
}

_jobs_fixture() {
  local test_job
  case "$1" in
    ran) test_job='{"name":"test","status":"completed","conclusion":"success","steps":[
        {"number":1,"name":"Set up job","status":"completed","conclusion":"success"},
        {"number":12,"name":"Build (every target, including the test targets, once for all five passes)","status":"completed","conclusion":"success"},
        {"number":15,"name":"Test (fast parallel pass 1a — TBDDaemonTests A–O)","status":"completed","conclusion":"success"},
        {"number":16,"name":"Test (fast parallel pass 1b — the rest of TBDDaemonTests)","status":"completed","conclusion":"success"},
        {"number":17,"name":"Test (fast parallel pass 2a — TBDAppTests A–P)","status":"completed","conclusion":"success"},
        {"number":18,"name":"Test (fast parallel pass 2b — everything else outside the daemon targets)","status":"completed","conclusion":"success"},
        {"number":19,"name":"Test (quiet pass — tier-3 live suites, serial, idle machine)","status":"completed","conclusion":"success"},
        {"number":21,"name":"Upload retry metrics","status":"completed","conclusion":"success"}]}' ;;
    not-started) test_job='{"name":"test","status":"completed","conclusion":"cancelled","runner_name":"","steps":[]}' ;;
    gate-skipped) test_job='{"name":"test","status":"completed","conclusion":"skipped","runner_name":null,"steps":[]}' ;;
    no-pass) test_job='{"name":"test","status":"completed","conclusion":"failure","steps":[
        {"number":1,"name":"Set up job","status":"completed","conclusion":"success"},
        {"number":12,"name":"Build (every target, including the test targets, once for all five passes)","status":"completed","conclusion":"failure"},
        {"number":15,"name":"Test (fast parallel pass 1a — TBDDaemonTests A–O)","status":"completed","conclusion":"skipped"},
        {"number":16,"name":"Test (fast parallel pass 1b — the rest of TBDDaemonTests)","status":"completed","conclusion":"skipped"},
        {"number":19,"name":"Test (quiet pass — tier-3 live suites, serial, idle machine)","status":"completed","conclusion":"skipped"},
        {"number":21,"name":"Upload retry metrics","status":"completed","conclusion":"success"}]}' ;;
    failed-pass) test_job='{"name":"test","status":"completed","conclusion":"failure","steps":[
        {"number":1,"name":"Set up job","status":"completed","conclusion":"success"},
        {"number":12,"name":"Build (every target, including the test targets, once for all five passes)","status":"completed","conclusion":"success"},
        {"number":15,"name":"Test (fast parallel pass 1a — TBDDaemonTests A–O)","status":"completed","conclusion":"failure"},
        {"number":16,"name":"Test (fast parallel pass 1b — the rest of TBDDaemonTests)","status":"completed","conclusion":"skipped"},
        {"number":19,"name":"Test (quiet pass — tier-3 live suites, serial, idle machine)","status":"completed","conclusion":"skipped"},
        {"number":21,"name":"Upload retry metrics","status":"completed","conclusion":"success"}]}' ;;
    no-steps) test_job='{"name":"test","status":"completed","conclusion":"cancelled"}' ;;
    no-test-job) test_job='' ;;
  esac
  printf '{"total_count":2,"jobs":[{"name":"Swift suite gate","status":"completed","conclusion":"success","steps":[{"number":1,"name":"Set up job","status":"completed","conclusion":"success"}]}%s]}\n' \
    "${test_job:+,$test_job}"
}

# A fixture world of one run per branch. Run 100 carries the artifact; every
# other run has none and differs only in its jobs. Dates sit far in the future
# so every run falls inside any window.
mk_fetch_fixtures() {
  local fix; fix="$(mktmpd)"
  cat > "$fix/runs.json" <<'JSON'
[
  {"databaseId":100,"createdAt":"2099-01-01T00:00:00Z","conclusion":"success"},
  {"databaseId":101,"createdAt":"2099-01-02T00:00:00Z","conclusion":"failure"},
  {"databaseId":102,"createdAt":"2099-01-03T00:00:00Z","conclusion":"failure"},
  {"databaseId":103,"createdAt":"2099-01-04T00:00:00Z","conclusion":"success"},
  {"databaseId":104,"createdAt":"2099-01-05T00:00:00Z","conclusion":"failure"},
  {"databaseId":105,"createdAt":"2099-01-06T00:00:00Z","conclusion":"success"},
  {"databaseId":106,"createdAt":"2099-01-07T00:00:00Z","conclusion":"success"},
  {"databaseId":107,"createdAt":"2099-01-08T00:00:00Z","conclusion":"failure"},
  {"databaseId":108,"createdAt":"2099-01-09T00:00:00Z","conclusion":"failure"}
]
JSON
  printf '{"total_count":0,"artifacts":[]}\n' > "$fix/no-artifacts.json"
  printf '{"total_count":1,"artifacts":[{"id":9100,"name":"retry-metrics","expired":false}]}\n' > "$fix/artifacts-100.json"
  printf '%s\n' "$REAL_ARTIFACT" > "$fix/retry-metrics.jsonl"
  # python3's zipfile rather than `zip`, which a Linux runner need not carry.
  python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "w").write(sys.argv[2], "retry-metrics.jsonl")' \
    "$fix/artifact-9100.zip" "$fix/retry-metrics.jsonl"
  _jobs_fixture ran          > "$fix/jobs-100.json"
  _jobs_fixture ran          > "$fix/jobs-101.json"
  _jobs_fixture not-started  > "$fix/jobs-102.json"
  _jobs_fixture gate-skipped > "$fix/jobs-103.json"
  _jobs_fixture no-pass      > "$fix/jobs-104.json"
  _jobs_fixture no-test-job  > "$fix/jobs-105.json"
  # 106 has no jobs fixture: the stub fails that lookup.
  _jobs_fixture failed-pass  > "$fix/jobs-107.json"
  _jobs_fixture no-steps     > "$fix/jobs-108.json"
  printf '%s' "$fix"
}

# Runs `fetch` from $1 (the script, or a mutant of it) against fresh fixtures.
# Sets FETCH_DIR (its --out-dir) and FETCH_RC.
FETCH_DIR=""
FETCH_RC=0
fetch_with() {
  local script="$1" fix stub
  fix="$(mk_fetch_fixtures)"; stub="$(mk_gh_stub)"
  FETCH_DIR="$fix/out"
  AUDIT_GH_CMD="$stub" STUB_FIX="$fix" bash "$script" fetch --out-dir "$FETCH_DIR" --days 7 >/dev/null 2>&1
  FETCH_RC=$?
}

# The runs.tsv status fetch recorded for run $1.
run_status() { awk -F'\t' -v id="$1" '$1 == id { print $3 }' "$FETCH_DIR/runs.tsv"; }

mk_mutant() {
  local mutant; mutant="$(mktmpd)/mutant.sh"
  sed -E "$1" "$SCRIPT" > "$mutant"
  printf '%s' "$mutant"
}

test_fetch_run_that_ran_and_uploaded_counts_as_a_ledger() {
  fetch_with "$SCRIPT"
  assert_eq "fetch against the stub -> exit 0" "0" "$FETCH_RC"
  assert_eq "ran and uploaded -> yes" "yes" "$(run_status 100)"
  assert_eq "ran and uploaded -> its ledger is the artifact's content" "$REAL_ARTIFACT" \
    "$(cat "$FETCH_DIR/ledger/100.jsonl" 2>/dev/null)"
}

test_fetch_run_that_ran_and_did_not_upload_is_still_missing_one() {
  fetch_with "$SCRIPT"
  assert_eq "ran its passes, no artifact -> no" "no" "$(run_status 101)"
  # MUTATION: a classifier that excuses every job would silence F5 for good.
  fetch_with "$(mk_mutant 's/else empty end/else "excused" end/')"
  assert_eq "excuse-everything mutation -> run 101 is excused, so this case can fail" \
    "skipped:excused" "$(run_status 101)"
}

test_fetch_test_job_skipped_by_the_gate_owes_no_artifact() {
  fetch_with "$SCRIPT"
  assert_eq "test skipped by the Swift suite gate -> excused" "skipped:test-skipped" "$(run_status 103)"
}

test_fetch_test_job_no_runner_started_owes_no_artifact() {
  fetch_with "$SCRIPT"
  assert_eq "test cancelled with zero steps -> excused" "skipped:test-not-started" "$(run_status 102)"
  # MUTATION: without `-X GET`, gh sends the `-f` fields as a POST, the jobs
  # lookup fails, and every run no runner picked up reads as a lost ledger.
  fetch_with "$(mk_mutant 's/api -X GET "repos/api "repos/')"
  assert_eq "jobs lookup sent as a POST -> the excuse is lost" "no" "$(run_status 102)"
}

test_fetch_run_whose_first_pass_failed_still_owes_one() {
  # A failing pass ran to an end. If only a passing one counted, every red run
  # that lost its ledger would be excused: the wrong way for this audit to err.
  fetch_with "$SCRIPT"
  assert_eq "pass 1a failed, later passes skipped -> still no" "no" "$(run_status 107)"
  fetch_with "$(mk_mutant 's/def ran_to_an_end: \.conclusion == "success" or \.conclusion == "failure";/def ran_to_an_end: .conclusion == "success";/')"
  assert_eq "only-success mutation -> the failed pass is excused, so this case can fail" \
    "skipped:test-no-pass" "$(run_status 107)"
  # One pass ran to an end and the others did not: any, not all, of them counts.
  fetch_with "$(mk_mutant 's/any\(\.steps\[\]; is_test_pass and ran_to_an_end\)/all(.steps[] | select(is_test_pass); ran_to_an_end)/')"
  assert_eq "all-passes mutation -> the failed pass is excused, so this case can fail" \
    "skipped:test-no-pass" "$(run_status 107)"
}

test_fetch_test_job_without_a_steps_list_excuses_nothing() {
  fetch_with "$SCRIPT"
  assert_eq "a test job with no steps field -> still no" "no" "$(run_status 108)"
}

test_fetch_test_job_that_stopped_before_the_passes_owes_no_artifact() {
  fetch_with "$SCRIPT"
  assert_eq "build failed, every pass skipped -> excused" "skipped:test-no-pass" "$(run_status 104)"
}

test_fetch_excuses_nothing_without_evidence() {
  fetch_with "$SCRIPT"
  assert_eq "a jobs list with no test job -> still no" "no" "$(run_status 105)"
  assert_eq "a jobs lookup that fails -> still no" "no" "$(run_status 106)"
  local jobs_call; jobs_call="$(grep 'runs/101/jobs' "${FETCH_DIR%/out}/calls.log")"
  assert_contains "the jobs lookup is a GET" "$jobs_call" "api -X GET repos/"
  assert_contains "the jobs lookup asks for the newest attempt" "$jobs_call" "/jobs -f filter=latest"
}

test_f5_end_to_end_excuses_only_runs_whose_passes_never_ran() {
  # The fixture world through fetch and analyze: after the first ledger (100),
  # two runs ran a pass and uploaded nothing (101, 107), three never ran a pass
  # (102-104), and three give no evidence either way (105, 106, 108). F5 must
  # name the five that owe an artifact and set the other three aside with
  # their reasons.
  fetch_with "$SCRIPT"
  printf '499\tOPEN\n' > "$FETCH_DIR/issue-states.tsv"
  analyze_in "$FETCH_DIR"; local out="$ANALYZE_OUT"
  assert_eq "a run that ran its passes without a ledger -> exit 1" "1" "$ANALYZE_RC"
  assert_contains "F5 names the runs that owed an artifact, and only them" "$out" \
    "Run IDs: 101 105 106 107 108 (first ledger in window: 2099-01-01T00:00:00Z)"
  assert_contains "the excused runs stay visible, with their reasons" "$out" \
    "3 ineligible (test-no-pass: 1, test-not-started: 1, test-skipped: 1)"
}

# Prints each step of workflow $1 that runs a watched test pass and whose name
# lacks prefix $2, or a line saying there is no such step at all. Each list
# item starts a step with no name, so a step that is not named first is never
# credited with the name of the step above it; quotes around a name are not
# part of it.
_passes_lacking_prefix() {
  awk -v prefix="$2" '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*- / { name = "" }
    /^[[:space:]]*(- )?name:/ {
      name = $0
      sub(/^[[:space:]]*(- )?name:[[:space:]]*/, "", name)
      gsub(/^["\047]|["\047]$/, "", name)
    }
    /scripts\/ci\/watched-test-pass\.sh/ {
      passes++
      if (index(name, prefix) != 1) print "lacks prefix: " (name == "" ? "(unnamed step)" : name)
    }
    END { if (passes == 0) print "no watched test pass found" }
  ' "$1"
}

test_test_pass_prefix_names_every_pass_in_test_yml() {
  # The prefix is how the audit tells a job that ran its passes from one that
  # did not. If a pass is renamed away from it, every run that ran that pass
  # and lost its ledger would read as never having reached it — silence, not
  # a finding. So: every step in test.yml that runs a watched test pass must
  # carry the prefix, and there must be at least one.
  local wf="$HERE/../.github/workflows/test.yml" prefix
  prefix="$(sed -n 's/^readonly TEST_PASS_STEP_PREFIX="\(.*\)"$/\1/p' "$SCRIPT")"
  assert_eq "the audit declares a test-pass prefix" "Test (" "$prefix"
  # Premise: a prefix that names no step makes a job that DID run its passes
  # read as one that never reached them.
  fetch_with "$(mk_mutant 's/^readonly TEST_PASS_STEP_PREFIX=.*/readonly TEST_PASS_STEP_PREFIX="Nope ("/')"
  assert_eq "prefix mutation -> a run that ran its passes is excused" "skipped:test-no-pass" "$(run_status 101)"
  assert_eq "every watched test pass in test.yml carries the prefix" "" \
    "$(_passes_lacking_prefix "$wf" "$prefix")"
  # MUTATION: rename one pass in a copy of test.yml; the check must say so.
  local renamed; renamed="$(mktmpd)/test.yml"
  sed 's/- name: Test (quiet pass/- name: Quiet pass (/' "$wf" > "$renamed"
  assert_contains "a renamed pass is caught" "$(_passes_lacking_prefix "$renamed" "$prefix")" \
    "lacks prefix: Quiet pass ("
  # A quoted name is the same name, and a step whose first key is not its name
  # is judged by its own name, or as unnamed, never by the step above it.
  local shapes; shapes="$(mktmpd)/shapes.yml"
  cat > "$shapes" <<'YAML'
jobs:
  test:
    steps:
      - name: Test (one)
        run: scripts/ci/watched-test-pass.sh --name one
      - name: "Test (two)"
        run: scripts/ci/watched-test-pass.sh --name two
      - name: 'Test (three)'
        run: scripts/ci/watched-test-pass.sh --name three
      - if: always()
        name: Renamed pass
        run: |
          scripts/ci/watched-test-pass.sh \
            --name four
      - name: Test (five)
        run: echo five
      - if: always()
        run: scripts/ci/watched-test-pass.sh --name six
YAML
  assert_eq "quoted names pass; a step is judged by its own name, or as unnamed" \
    "lacks prefix: Renamed pass
lacks prefix: (unnamed step)" "$(_passes_lacking_prefix "$shapes" "$prefix")"
}

# ---------------------------------------------------------------------------
# F6 — informational only (a finding here would contradict F3)
# ---------------------------------------------------------------------------

test_f6_absent_quarantine_is_informational_only() {
  local d; d="$(printf '%s\n' "$REAL_ARTIFACT" | mk_work)"
  printf '499\tOPEN\n' > "$d/issue-states.tsv"
  printf 'Tests/TBDDaemonTests/FlakyQuarantineSelfTests.swift\talwaysFails\t499\n' > "$d/inv.tsv"
  analyze_in "$d" --inventory "$d/inv.tsv"; local out="$ANALYZE_OUT"
  assert_eq "a quarantine with no records does not fail the audit" "0" "$ANALYZE_RC"
  assert_contains "F6 reported as informational" "$out" "has NO records in the window"
  assert_contains "F6 names alwaysFails as expected there" "$out" "is expected here"
  rm -rf "$d"
}

test_f6_matches_a_present_quarantine_and_stays_quiet() {
  local d; d="$(printf '%s\n' "$REAL_ARTIFACT" | mk_work)"
  printf '499\tOPEN\n' > "$d/issue-states.tsv"
  printf 'Tests/TBDDaemonTests/FlakyQuarantineSelfTests.swift\tretriesUntilPass\t499\n' > "$d/inv.tsv"
  analyze_in "$d" --inventory "$d/inv.tsv"; local out="$ANALYZE_OUT"
  assert_eq "a quarantine WITH records -> exit 0" "0" "$ANALYZE_RC"
  assert_lacks "no spurious F6 for a test that did run" "$out" "has NO records in the window"
  rm -rf "$d"
}

test_f6_names_a_trait_the_inventory_could_not_attach() {
  local d; d="$(printf '%s\n' "$REAL_ARTIFACT" | mk_work)"
  printf '499\tOPEN\n' > "$d/issue-states.tsv"
  printf 'Tests/AcmeTests/Stored.swift\t?\t1201\n' > "$d/inv.tsv"
  analyze_in "$d" --inventory "$d/inv.tsv"; local out="$ANALYZE_OUT"
  assert_eq "an unattached trait does not fail the audit" "0" "$ANALYZE_RC"
  assert_contains "F6 says the trait belongs to no test it can name" "$out" \
    "A \`.flaky(issue: 1201)\` in \`Tests/AcmeTests/Stored.swift\` belongs to no test function the inventory can name"
  assert_lacks "F6 names no function ?" "$out" "\`?()\`"
  # MUTATION: read the row as any other; F6 names a function `?`.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  analyze_in_mutant 's/^( *)if \[\[ "\$inv_func" == "\?" \]\]; then$/\1if false; then/' "$d" --inventory "$d/inv.tsv"
  assert_contains "plain-row mutation -> F6 names a function ?, so this case can fail" "$ANALYZE_OUT" "\`?()\`"
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# A lifted quarantine: records in the window, no `.flaky` in the tree
# ---------------------------------------------------------------------------

# Modelled on the nightly of 2026-12-13 (run 49056519584): `.flaky(issue: 1201)`
# had been removed from ThemeStoreTests and #1201 closed, but the window still
# held first-try passes from runs made under the trait, and the audit raised F1
# and F2 telling the reader to remove it. The run IDs and times are invented:
# ten runs hold the lifted test's record, and one later run, made after the
# lift, holds only the self-test's. Each run's ledger file is named after the
# run, as `fetch` writes it, and runs are listed newest first, as `gh run list`
# returns them.
readonly LIFTED_ID="TBDAppTests.ThemeStoreTests/watcherReloadsOnExternalAdd()"
readonly LIFTED_RUN_TIMES="2026-12-12T16:00:00Z 2026-12-12T07:00:00Z 2026-12-11T07:00:00Z
  2026-12-10T19:00:00Z 2026-12-10T07:00:00Z 2026-12-09T07:00:00Z 2026-12-08T15:00:00Z
  2026-12-08T07:00:00Z 2026-12-07T07:00:00Z 2026-12-06T07:00:00Z"

# One ledger record: a first-try pass of test $1 under issue $2 (a number, or
# null), in the file its ID names.
first_try_record() {
  local class="${1%%/*}"
  printf '{"attempts":1,"file":"Tests/%s/%s.swift","issue":%s,"line":96,"outcome":"passedFirstTry","schema":1,"testID":"%s"}\n' \
    "${class%%.*}" "${class#*.}" "$2" "$1"
}

# The work dir of such a night. $d/traits.txt is the tree's trait list as
# `trait-issues` prints it on the real tree: the self-tests' #499 and the #512
# in the trait's own doc comment.
mk_lifted_work() {
  local d run=49000 at; d="$(mktmpd)"
  mkdir -p "$d/ledger"
  printf '49100\t2026-12-13T07:00:00Z\tyes\n' > "$d/runs.tsv"
  printf '%s\n' "$REAL_ARTIFACT" > "$d/ledger/49100.jsonl"
  for at in $LIFTED_RUN_TIMES; do
    run=$((run + 1))
    { printf '%s\n' "$REAL_ARTIFACT"; first_try_record "$LIFTED_ID" 1201; } > "$d/ledger/$run.jsonl"
    printf '%s\t%s\tyes\n' "$run" "$at" >> "$d/runs.tsv"
  done
  printf '499\tOPEN\n1201\tCLOSED\n' > "$d/issue-states.tsv"
  printf '499\n512\n' > "$d/traits.txt"
  printf '%s' "$d"
}

readonly LIFTED_LINE="\`$LIFTED_ID\` (#1201) has records in the window but no \`.flaky(issue: 1201)\` in the tree: its quarantine is lifted."
readonly LIFTED_F1="F1 — quarantine references a CLOSED issue.** \`$LIFTED_ID\`"
readonly LIFTED_F2="F2 — passed first-try every run in the window.** \`$LIFTED_ID\` (#1201): 10/10"
readonly UNTRUSTED_LIST="no quarantine was called lifted"

test_lifted_quarantine_is_informational_not_a_finding() {
  local d; d="$(mk_lifted_work)"
  analyze_in "$d" --trait-issues "$d/traits.txt"; local out="$ANALYZE_OUT"
  assert_eq "lifted quarantine of a CLOSED issue -> exit 0" "0" "$ANALYZE_RC"
  assert_contains "lifted quarantine -> no findings" "$out" "### No findings"
  assert_lacks "lifted quarantine -> no F1" "$out" "F1 —"
  assert_lacks "lifted quarantine -> no F2" "$out" "F2 —"
  assert_contains "lifted quarantine -> an informational section" "$out" "### Informational"
  assert_contains "lifted quarantine -> named, with its issue, as informational" \
    "${out#*### Informational}" "$LIFTED_LINE"
  assert_contains "its records leave the window after its newest run plus the window" "$out" \
    "$LIFTED_LINE Its records leave the window after 2026-12-19T16:00Z."
  # MUTATION: remove the guard; the same input must raise F1 and F2 again.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  assert_eq "lifted mutation: guard removed -> F1 and F2 fire again" "1" \
    "$(analyze_mutated 's/if \[\[ -z "\$live" && "\$unreadable" -eq 0 \]\]/if false/' "$d" --trait-issues "$d/traits.txt")"
  # The time comes from the newest run holding one of THIS test's records: not
  # the oldest such run, and not run 49100, made after the lift.
  analyze_in_mutant 's/LC_ALL=C sort \| tail -n 1\)/LC_ALL=C sort | head -n 1)/' "$d" --trait-issues "$d/traits.txt"
  assert_contains "oldest-run mutation -> the time moves, so this case can fail" "$ANALYZE_OUT" \
    "leave the window after 2026-12-13T07:00Z."
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  analyze_in_mutant 's/index\(ids, " " \$1 " "\)/1/' "$d" --trait-issues "$d/traits.txt"
  assert_contains "every-run mutation -> the time moves, so this case can fail" "$ANALYZE_OUT" \
    "leave the window after 2026-12-20T07:00Z."
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  analyze_in_mutant 's/select\(\.testID == \$t\) \| //' "$d" --trait-issues "$d/traits.txt"
  assert_contains "every-test mutation -> the time moves, so this case can fail" "$ANALYZE_OUT" \
    "leave the window after 2026-12-20T07:00Z."
  rm -rf "$d"
}

test_lifted_control_quarantine_still_in_the_tree_keeps_f1_and_f2() {
  local d; d="$(mk_lifted_work)"
  printf '1201\n' >> "$d/traits.txt"
  analyze_in "$d" --trait-issues "$d/traits.txt"; local out="$ANALYZE_OUT"
  assert_eq "quarantine still in the tree, issue CLOSED -> exit 1" "1" "$ANALYZE_RC"
  assert_contains "quarantine still in the tree -> F1" "$out" "$LIFTED_F1"
  assert_contains "quarantine still in the tree -> F2" "$out" "$LIFTED_F2"
  assert_lacks "quarantine still in the tree -> not called lifted" "$out" "its quarantine is lifted"
  # MUTATION: invert the tree lookup; every quarantine then reads as lifted.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  assert_eq "inverted-lookup mutation -> a live quarantine goes quiet, so this case can fail" "0" \
    "$(analyze_mutated 's/elif grep -qxF -- "\$i"/elif ! grep -qxF -- "$i"/' "$d" --trait-issues "$d/traits.txt")"
  rm -rf "$d"
}

test_lifted_needs_a_trait_list_it_can_trust() {
  # An audit that cannot see the tree must not go quiet: with no trait list, an
  # empty one, a directory in its place, one holding a `?`, or one with a row
  # that is not just a number, every quarantine is reported as if it were
  # still in the tree.
  local d list out; d="$(mk_lifted_work)"
  : > "$d/empty.txt"
  printf '499\n512\n?\n' > "$d/qmark.txt"
  printf '499\n 1201\n' > "$d/leading-space.txt"
  printf '499\n1201\r\n' > "$d/trailing-cr.txt"
  mkdir "$d/directory.txt"
  for list in missing empty qmark leading-space trailing-cr directory; do
    analyze_in "$d" --trait-issues "$d/$list.txt"; out="$ANALYZE_OUT"
    assert_eq "trait list $list -> exit 1" "1" "$ANALYZE_RC"
    assert_contains "trait list $list -> F1" "$out" "$LIFTED_F1"
    assert_contains "trait list $list -> F2" "$out" "$LIFTED_F2"
    assert_contains "trait list $list -> the report says why nothing was lifted" "$out" "$UNTRUSTED_LIST"
    assert_contains "trait list $list -> and points at the scan's stderr" "$out" \
      "the scan's \`trait-issues:\` lines on stderr, ahead of this report in the nightly's, name what it could not read"
  done
  # MUTATION: drop the check that the list has rows; a tree the audit cannot
  # see then reads as one with no quarantines, and everything is lifted.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  for list in missing empty; do
    assert_eq "no-rows mutation: trait list $list -> silenced, so this case can fail" "0" \
      "$(analyze_mutated 's/if \[\[ -n "\$tree_issues" \]\]; then/if true; then/' "$d" --trait-issues "$d/$list.txt")"
  done
  # MUTATION: drop the check that every row is a number; the `?` row is then
  # read as an issue no record carries, and everything is lifted.
  assert_eq "literal-number mutation: a ? row -> silenced, so this case can fail" "0" \
    "$(analyze_mutated 's/! grep -qvE /true || grep -qvE /' "$d" --trait-issues "$d/qmark.txt")"
  # MUTATIONS: drop either anchor of that check; a padded row then passes it,
  # names no issue exactly, and everything is lifted.
  assert_eq "start-anchor mutation: a row ' 1201' -> silenced, so this case can fail" "0" \
    "$(analyze_mutated "s/grep -qvE '\\^\\[0-9\\]\\+\\\$'/grep -qvE '[0-9]+\$'/" "$d" --trait-issues "$d/leading-space.txt")"
  assert_eq "end-anchor mutation: a row '1201\\r' -> silenced, so this case can fail" "0" \
    "$(analyze_mutated "s/grep -qvE '\\^\\[0-9\\]\\+\\\$'/grep -qvE '^[0-9]+'/" "$d" --trait-issues "$d/trailing-cr.txt")"
  # A list the audit cannot read is reported in the note alone, with no error
  # from the tools that would have read it ahead of the report.
  local header="## Quarantine audit — 2026-07-27"
  analyze_in "$d" --trait-issues "$d/directory.txt"
  assert_eq "a directory for a list -> the report is all there is" "$header" "${ANALYZE_OUT%%$'\n'*}"
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  analyze_in_mutant 's/ && -f "\$trait_issues_file"//' "$d" --trait-issues "$d/directory.txt"
  assert_lacks "not-a-file mutation -> an error ahead of the report, so this case can fail" \
    "${ANALYZE_OUT%%$'\n'*}" "## Quarantine audit"
  if [[ "$(id -u)" -eq 0 ]]; then
    echo "skip - unreadable trait list: root reads it anyway"
  else
    printf '499\n512\n' > "$d/unreadable.txt"; chmod 000 "$d/unreadable.txt"
    analyze_in "$d" --trait-issues "$d/unreadable.txt"
    assert_eq "an unreadable list -> exit 1" "1" "$ANALYZE_RC"
    assert_contains "an unreadable list -> the report says why nothing was lifted" "$ANALYZE_OUT" "$UNTRUSTED_LIST"
    assert_eq "an unreadable list -> the report is all there is" "$header" "${ANALYZE_OUT%%$'\n'*}"
    # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
    analyze_in_mutant 's/ && -r "\$trait_issues_file"//' "$d" --trait-issues "$d/unreadable.txt"
    assert_lacks "not-readable mutation -> an error ahead of the report, so this case can fail" \
      "${ANALYZE_OUT%%$'\n'*}" "## Quarantine audit"
    chmod 644 "$d/unreadable.txt"
  fi
  # A list that was never supplied changes nothing and says nothing.
  analyze_in "$d"
  assert_lacks "no trait list supplied -> no note about it" "$ANALYZE_OUT" "$UNTRUSTED_LIST"
  rm -rf "$d"
}

test_lifted_matches_whole_rows_of_the_trait_list() {
  # #1201 sits inside 12010 and holds 120, but neither row names it.
  local d; d="$(mk_lifted_work)"
  printf '120\n499\n12010\n' > "$d/traits.txt"
  analyze_in "$d" --trait-issues "$d/traits.txt"
  assert_eq "rows 120 and 12010 -> #1201 is still lifted, exit 0" "0" "$ANALYZE_RC"
  assert_contains "rows 120 and 12010 -> the lifted line" "$ANALYZE_OUT" "$LIFTED_LINE"
  # MUTATION: match a row that merely contains the issue.
  assert_eq "whole-row mutation -> 12010 reads as #1201, so this case can fail" "1" \
    "$(analyze_mutated 's/grep -qxF -- /grep -qF -- /' "$d" --trait-issues "$d/traits.txt")"
  rm -rf "$d"
}

test_lifted_record_without_an_issue_number_is_never_lifted() {
  # A record whose issue is not a number cannot be matched to any trait, so
  # its test is reported as if still quarantined.
  local id="TBDDaemonTests.AcmeTests/noIssue()" d
  d="$(for i in 1 2 3 4 5 6; do first_try_record "$id" null; done | mk_work)"
  printf '499\n512\n' > "$d/traits.txt"
  analyze_in "$d" --trait-issues "$d/traits.txt"; local out="$ANALYZE_OUT"
  assert_eq "records with no issue number -> exit 1" "1" "$ANALYZE_RC"
  assert_contains "records with no issue number -> F2" "$out" "F2 — passed first-try every run in the window.** \`$id\`"
  assert_lacks "records with no issue number -> not called lifted" "$out" "its quarantine is lifted"
  # MUTATION: treat a non-numeric issue like any other number.
  assert_eq "non-numeric mutation -> the test reads as lifted, so this case can fail" "0" \
    "$(analyze_mutated 's/^( *)unreadable=1$/\1:/' "$d" --trait-issues "$d/traits.txt")"
  rm -rf "$d"
}

# A test whose quarantine moved from one issue to another: runs 300 to 302
# recorded it under issue $1 in AcmeTests.swift, the newer runs 303 to 305
# under issue $2 in AcmeMovedTests.swift. Unless a case says otherwise, #1201
# is CLOSED, #1300 OPEN, and the tree names #1300 and not #1201.
readonly MOVED_ID="TBDDaemonTests.AcmeTests/movedOn()"
mk_moved_work() {
  local d n; d="$(mktmpd)"; mkdir -p "$d/ledger"
  for n in 300 301 302; do first_try_record "$MOVED_ID" "$1" > "$d/ledger/$n.jsonl"; done
  for n in 303 304 305; do
    first_try_record "$MOVED_ID" "$2" | sed 's/AcmeTests\.swift/AcmeMovedTests.swift/' > "$d/ledger/$n.jsonl"
  done
  printf '300\t2026-12-06T07:00:00Z\tyes\n' > "$d/runs.tsv"
  printf '1201\tCLOSED\n1300\tOPEN\n' > "$d/issue-states.tsv"
  printf '499\n512\n1300\n' > "$d/traits.txt"
  printf '%s' "$d"
}
readonly MOVED_F1_1201="F1 — quarantine references a CLOSED issue.** \`$MOVED_ID\` is \`.flaky(issue: 1201)\`"
readonly MOVED_F1_1300="F1 — quarantine references a CLOSED issue.** \`$MOVED_ID\` is \`.flaky(issue: 1300)\`"
readonly MOVED_F2_1300="\`$MOVED_ID\` (#1300): 6/6"
readonly MOVED_FILE="Tests/TBDDaemonTests/AcmeMovedTests.swift)"
# MUTATIONS shared by the cases below: list a test's issues oldest record
# first, and label it with its oldest record's issue or file.
readonly OLDEST_FIRST='s/reverse\[\] \| \.issue/.[] | .issue/'
readonly OLDEST_LABEL='s/issue: +\.\[-1\]\.issue/issue: .[0].issue/'
readonly OLDEST_FILE='s/file: +\.\[-1\]\.file/file: .[0].file/'

test_lifted_a_moved_quarantine_keeps_its_findings_under_the_issue_in_the_tree() {
  local d order
  for order in "1201 1300" "1300 1201"; do
    # shellcheck disable=SC2086 # $order is the two issues, split on purpose
    d="$(mk_moved_work $order)"
    analyze_in "$d" --trait-issues "$d/traits.txt"
    assert_eq "moved quarantine, runs under [$order] -> exit 1" "1" "$ANALYZE_RC"
    assert_contains "moved quarantine [$order] -> F2, about the issue in the tree" "$ANALYZE_OUT" "$MOVED_F2_1300"
    assert_lacks "moved quarantine [$order] -> no F1 for the issue it left" "$ANALYZE_OUT" "F1 —"
    assert_lacks "moved quarantine [$order] -> not called lifted" "$ANALYZE_OUT" "its quarantine is lifted"
  done
  # The two mutations need the issue the tree no longer names in the newest
  # record.
  d="$(mk_moved_work 1300 1201)"
  # MUTATION: decide from the newest record's issue alone.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  assert_eq "newest-issue-only mutation -> the moved test reads as lifted, so this case can fail" "0" \
    "$(analyze_mutated 's/for i in \$issues; do/for i in $issue; do/' "$d" --trait-issues "$d/traits.txt")"
  # MUTATION: label F1 and F2 with the newest record's issue, not the one the
  # tree names.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  analyze_in_mutant 's/then issue="\$live"; fi/then :; fi/' "$d" --trait-issues "$d/traits.txt"
  assert_contains "newest-label mutation -> F1 for the issue it left, so this case can fail" "$ANALYZE_OUT" \
    "$MOVED_F1_1201"
  rm -rf "$d"
}

test_lifted_a_test_under_two_named_issues_is_judged_by_its_newest() {
  # The tree names both issues, as when another test still carries the older
  # one. This test carries the issue its newest records hold.
  local d; d="$(mk_moved_work 1201 1300)"
  printf '499\n1201\n1300\n' > "$d/traits.txt"
  printf '1201\tOPEN\n1300\tCLOSED\n' > "$d/issue-states.tsv"
  analyze_in "$d" --trait-issues "$d/traits.txt"
  assert_eq "both named, the newer CLOSED -> exit 1" "1" "$ANALYZE_RC"
  assert_contains "both named, the newer CLOSED -> F1 for it" "$ANALYZE_OUT" "$MOVED_F1_1300"
  assert_contains "both named -> the newest record's file labels F1" "$ANALYZE_OUT" "$MOVED_FILE"
  assert_contains "both named -> F2 for the newer" "$ANALYZE_OUT" "$MOVED_F2_1300"
  # MUTATIONS: judge by the oldest record's issue the tree names, by listing
  # the issues oldest first or by taking the last one named.
  local last_named='s/^( *)break$/\1:/'
  analyze_in_mutant "$OLDEST_FIRST" "$d" --trait-issues "$d/traits.txt"
  assert_lacks "oldest-first mutation -> F1 lost, so this case can fail" "$ANALYZE_OUT" "F1 —"
  analyze_in_mutant "$last_named" "$d" --trait-issues "$d/traits.txt"
  assert_lacks "last-named mutation -> F1 lost, so this case can fail" "$ANALYZE_OUT" "F1 —"
  printf '1201\tCLOSED\n1300\tOPEN\n' > "$d/issue-states.tsv"
  analyze_in "$d" --trait-issues "$d/traits.txt"
  assert_eq "both named, the older CLOSED -> exit 1, for F2" "1" "$ANALYZE_RC"
  assert_lacks "both named, the older CLOSED -> no F1" "$ANALYZE_OUT" "F1 —"
  assert_contains "both named, the older CLOSED -> F2 for the newer" "$ANALYZE_OUT" "$MOVED_F2_1300"
  analyze_in_mutant "$OLDEST_FIRST" "$d" --trait-issues "$d/traits.txt"
  assert_contains "oldest-first mutation -> F1 for the older, so this case can fail" "$ANALYZE_OUT" "$MOVED_F1_1201"
  analyze_in_mutant "$last_named" "$d" --trait-issues "$d/traits.txt"
  assert_contains "last-named mutation -> F1 for the older, so this case can fail" "$ANALYZE_OUT" "$MOVED_F1_1201"
  rm -rf "$d"
}

test_lifted_without_a_trait_list_the_newest_record_labels_the_test() {
  local d; d="$(mk_moved_work 1201 1300)"
  printf '1201\tOPEN\n1300\tCLOSED\n' > "$d/issue-states.tsv"
  analyze_in "$d"
  assert_contains "no list, the newer CLOSED -> F1 for it" "$ANALYZE_OUT" "$MOVED_F1_1300"
  assert_contains "no list -> the newest record's file labels F1" "$ANALYZE_OUT" "$MOVED_FILE"
  assert_contains "no list -> F2 for the newer" "$ANALYZE_OUT" "$MOVED_F2_1300"
  analyze_in_mutant "$OLDEST_LABEL" "$d"
  assert_lacks "oldest-label mutation -> F1 lost, so this case can fail" "$ANALYZE_OUT" "F1 —"
  analyze_in_mutant "$OLDEST_FILE" "$d"
  assert_lacks "oldest-file mutation -> the older file, so this case can fail" "$ANALYZE_OUT" "$MOVED_FILE"
  printf '1201\tCLOSED\n1300\tOPEN\n' > "$d/issue-states.tsv"
  analyze_in "$d"
  assert_lacks "no list, the older CLOSED -> no F1" "$ANALYZE_OUT" "F1 —"
  assert_contains "no list, the older CLOSED -> F2 for the newer" "$ANALYZE_OUT" "$MOVED_F2_1300"
  analyze_in_mutant "$OLDEST_LABEL" "$d"
  assert_contains "oldest-label mutation -> F1 for the older, so this case can fail" "$ANALYZE_OUT" "$MOVED_F1_1201"
  rm -rf "$d"
}

test_lifted_newest_record_needs_the_ledger_read_in_run_order() {
  # The cases above take a test's newest record to be its last, which holds
  # only if `ledger_cat` reads the files in name order, run order. Twenty runs
  # are written out of that order, each file holding its own run ID. A
  # directory listed in creation order, or the reverse, does not give name
  # order; one listed in hash order, as APFS and ext4 list one, gives it by
  # chance once in 20! (about 2.4e18).
  local d k want got
  d="$(mktmpd)"
  for k in 07 19 03 14 01 20 11 05 16 09 02 18 13 06 15 10 04 17 12 08; do
    printf '490000001%s\n' "$k" > "$d/490000001$k.jsonl"
  done
  want="$(cat "$d"/*.jsonl)"  # the shell sorts a glob by name
  got="$(bash -c 'source "$1"; ledger_cat "$2"' _ "$SCRIPT" "$d")"
  assert_eq "ledger_cat reads twenty runs in run order" "$want" "$got"
  # MUTATION: read the files in the order `find` lists them.
  got="$(bash -c 'source "$1"; ledger_cat "$2"' _ "$(mk_mutant 's/ \| LC_ALL=C sort \| while/ | while/')" "$d")"
  assert_eq "find-order mutation -> every run still read" "$want" "$(printf '%s\n' "$got" | LC_ALL=C sort)"
  assert_eq "find-order mutation -> another order, so this case can fail" "different" \
    "$([[ "$got" == "$want" ]] && echo same || echo different)"
  rm -rf "$d"
}

test_lifted_quarantine_beside_a_real_finding_still_fails_the_audit() {
  # racesOnAttach() is still quarantined under #458, which is CLOSED, and
  # retried once in the window: F1 only. Its ID sorts after the lifted one's.
  local d; d="$(mk_lifted_work)"
  printf '{"attempts":2,"file":"Tests/TBDDaemonTests/AcmeTests.swift","issue":458,"line":10,"outcome":"passedOnRetry","schema":1,"testID":"TBDDaemonTests.AcmeTests/racesOnAttach()"}\n' \
    >> "$d/ledger/49001.jsonl"
  printf '458\tCLOSED\n' >> "$d/issue-states.tsv"
  printf '458\n' >> "$d/traits.txt"
  analyze_in "$d" --trait-issues "$d/traits.txt"; local out="$ANALYZE_OUT"
  assert_eq "a real finding beside a lifted quarantine -> exit 1" "1" "$ANALYZE_RC"
  assert_contains "only the real finding is raised" "$out" "### Findings (1)"
  assert_contains "the real finding is F1 for the live quarantine" "$out" \
    "F1 — quarantine references a CLOSED issue.** \`TBDDaemonTests.AcmeTests/racesOnAttach()\`"
  assert_contains "the lifted quarantine is still informational" "${out#*### Informational}" "$LIFTED_LINE"
  # MUTATION: the lifted branch ends the loop rather than moving on, so the
  # test after it is never audited.
  assert_eq "break mutation -> the real finding is lost, so this case can fail" "0" \
    "$(analyze_mutated '/its quarantine is lifted/,/continue/s/continue/break/' "$d" --trait-issues "$d/traits.txt")"
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# trait-issues: every issue a `.flaky(` in the tree names
# ---------------------------------------------------------------------------

# Runs `trait-issues` from $1 (the script, or a mutant of it) over tree $2.
# Sets SCAN_OUT (the list it wrote), SCAN_ERR (its stderr) and SCAN_RC.
SCAN_OUT=""
SCAN_ERR=""
SCAN_RC=0
scan_tree() {
  local d; d="$(mktmpd)"
  bash "$1" trait-issues --out "$d/traits.txt" --root "$2" </dev/null >/dev/null 2>"$d/err"
  SCAN_RC=$?
  SCAN_OUT="$(cat "$d/traits.txt" 2>/dev/null)"
  SCAN_ERR="$(cat "$d/err")"
}

# MUTATION shared by cases below: skip a trait the scan cannot read, rather
# than listing it as `?`.
readonly NO_QMARK='s/print "\?"; next/next/'

# A tree holding each layout and spelling of the trait, under issues 1001 to
# 1019, plus mentions that name no issue. None of these Swift files is ever
# compiled.
# shellcheck disable=SC2016 # the backticks are Swift source, not substitutions
mk_every_form_tree() {
  local tree t; tree="$(mktmpd)"; t="$tree/Tests/AcmeTests"
  mkdir -p "$t/Nested"
  printf '@Test(.flaky(issue: 1001)) func sameLine() async throws {\n}\n' > "$t/SameLine.swift"
  printf 'struct A {\n    @Test(.flaky(issue: 1002))\n    @MainActor func mainActor() async throws {}\n}\n' > "$t/MainActor.swift"
  printf 'struct B {\n    @Test(.flaky(issue: 1003))\n    nonisolated func detached() {}\n}\n' > "$t/Nonisolated.swift"
  printf '    @Test(.flaky(issue: 1004))\n    func `a raw name`() {}\n' > "$t/Raw.swift"
  printf '    @Test(.flaky( issue: 1005 ))\n    func padded() {}\n' > "$t/Padded.swift"
  printf '    @Test(.flaky(issue : 1006))\n    func spacedColon() {}\n' > "$t/SpacedColon.swift"
  printf '    @Test(.flaky(issue:\t1007))\n    func tab() {}\n' > "$t/Tab.swift"
  printf '    @Test(.flaky(issue: 1_008))\n    func underscore() {}\n' > "$t/Underscore.swift"
  printf '    @Test(\n        .flaky(\n            issue: 1009\n        )\n    )\n    func split() {}\n' > "$t/Split.swift"
  printf '    @Test(.flaky(issue: 1010\r\n    ))\r\n    func crlf() {}\r\n' > "$t/Crlf.swift"
  printf '    @Test(.flaky(issue: 01011))\n    func leadingZero() {}\n' > "$t/LeadingZero.swift"
  printf '    // @Test(.flaky(issue: 1012)), commented out\n    @Test func commented() {}\n' > "$t/Commented.swift"
  printf '    @Test(.flaky(issue: 1013))\n    func nested() {}\n' > "$t/Nested/Deep.swift"
  printf '    @Test(.flaky(\vissue: 1014))\n    func verticalTab() {}\n' > "$t/VerticalTab.swift"
  printf '    @Test(.flaky(issue:\f1015))\n    func formFeed() {}\n' > "$t/FormFeed.swift"
  printf '    @Test(.`flaky`(issue: 1016))\n    func backtickedName() {}\n' > "$t/BacktickedName.swift"
  printf '    @Test(.flaky(`issue`: 1017))\n    func backtickedLabel() {}\n' > "$t/BacktickedLabel.swift"
  printf '    @Test(.flaky (issue: 1018))\n    func spaceBeforeParen() {}\n' > "$t/SpaceBeforeParen.swift"
  printf '    @Test(.flaky(issue: 1019,))\n    func trailingComma() {}\n' > "$t/TrailingComma.swift"
  printf '    /// failure means `.flaky(issue:)` did not re-run the body\n' > "$t/Prose.swift"
  printf '.flaky(issue: 9999) in a file that is not Swift\n' > "$tree/Tests/README.md"
  printf '%s' "$tree"
}

test_trait_issues_reads_every_way_to_write_the_trait() {
  local tree; tree="$(mk_every_form_tree)"
  scan_tree "$SCRIPT" "$tree"
  assert_eq "trait-issues -> exit 0" "0" "$SCAN_RC"
  assert_eq "trait-issues finds every form, comments included, and nothing else" "$(seq 1001 1019)" "$SCAN_OUT"
  assert_eq "every form read, and the prose skipped -> nothing on stderr" "" "$SCAN_ERR"
  # MUTATIONS, one per thing the scan does; each must lose a form.
  local mutation lost
  while IFS='|' read -r lost mutation; do
    scan_tree "$(mk_mutant "$mutation")" "$tree"
    assert_contains "mutation [$mutation] -> the scan still runs" "$SCAN_OUT" "1001"
    assert_lacks "mutation [$mutation] -> loses issue $lost, so this case can fail" "$SCAN_OUT" "$lost"
  done <<'MUTATIONS'
1009|s/\\n\\t\\r\\v\\f/\\t\\r\\v\\f/
1007|s/\\n\\t\\r\\v\\f/\\n\\r\\v\\f/
1010|s/\\n\\t\\r\\v\\f/\\n\\t\\v\\f/
1014|s/\\n\\t\\r\\v\\f/\\n\\t\\r\\f/
1015|s/\\n\\t\\r\\v\\f/\\n\\t\\r\\v/
1005|s/\\\( \*\/, ""\)/\\(\/, "")/
1005|s/sub\(\/ \+\$\/, ""\); //
1006|s/issue`\? \*: \*\//issue`?: *\//
1008|s/gsub\(\/_\/, ""\); //
1016|s/\\\.`\?flaky`\?/\\.flaky/
1017|s/\^`\?issue`\? \*: \*/^issue *: */
1018|s/flaky`\? \*\\\(/flaky`?\\(/
1019|s/\[\^\),\]\*'/[^)]*'/
MUTATIONS
  # A leading zero is not part of the number.
  scan_tree "$(mk_mutant 's/while \(\/\^0\[0-9\]\/\) sub\(\/\^0\/, ""\); //')" "$tree"
  assert_contains "leading-zero mutation -> 01011 is kept as written, so this case can fail" \
    "$SCAN_OUT" "01011"
  # `.flaky(issue:)`, the function's name in prose, names no issue.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  scan_tree "$(mk_mutant '/\$0 == ""/d')" "$tree"
  assert_contains "name mutation -> the prose reads as an unreadable trait, so this case can fail" \
    "$SCAN_OUT" "?"
}

test_trait_issues_marks_a_trait_it_cannot_read() {
  # Each form may quarantine an issue the scan cannot read for certain, and
  # must give `?` beside the plain trait's 1001.
  local form body tree
  while IFS='|' read -r form body; do
    tree="$(mktmpd)"; mkdir -p "$tree/Tests/AcmeTests"
    printf '    @Test(.flaky(issue: 1001))\n    func plain() {}\n' > "$tree/Tests/AcmeTests/Plain.swift"
    printf '%b\n' "$body" > "$tree/Tests/AcmeTests/Form.swift"
    scan_tree "$SCRIPT" "$tree"
    assert_eq "an issue given by $form -> listed as ?" "1001
?" "$SCAN_OUT"
    assert_contains "an issue given by $form -> stderr names the text" "$SCAN_ERR" \
      "trait-issues: cannot read the issue in: .flaky("
    scan_tree "$(mk_mutant "$NO_QMARK")" "$tree"
    assert_lacks "no-? mutation: $form -> no ?, so this case can fail" "$SCAN_OUT" "?"
  done <<'FORMS'
a constant|    static let issue = 1201\n    @Test(.flaky(issue: Self.issue))\n    func constant() {}
a hex literal|    @Test(.flaky(issue: 0x4B1))\n    func hex() {}
an expression|    @Test(.flaky(issue: Int(1201)))\n    func expression() {}
a signed literal|    @Test(.flaky(issue: +1201))\n    func signed() {}
a helper's parameter|    static func quarantine(_ n: Int) -> FlakyTrait { .flaky(issue: n) }
a block comment before the label|    @Test(.flaky(/* tracked */ issue: 1201))\n    func commentBeforeLabel() {}
a block comment after the label|    @Test(.flaky(issue: /* tracked */ 1201))\n    func commentAfterLabel() {}
a line comment before the label|    @Test(.flaky( // tracked\n        issue: 1201))\n    func lineComment() {}
FORMS
  # The last form's tree: the line names the text the scan matched, joined
  # into one line, and stays out of the list.
  scan_tree "$SCRIPT" "$tree"
  assert_eq "stderr names the matched text, and only that" \
    "trait-issues: cannot read the issue in: .flaky( // tracked         issue: 1201" "$SCAN_ERR"
  # MUTATION: list the `?` without saying why.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  scan_tree "$(mk_mutant 's/print "trait-issues: cannot read the issue in: " text > "\/dev\/stderr"//')" "$tree"
  assert_eq "silent-? mutation -> nothing on stderr, so this case can fail" "" "$SCAN_ERR"
  assert_eq "silent-? mutation -> the list is unchanged" "1001
?" "$SCAN_OUT"
}

test_trait_issues_on_a_tree_with_no_trait_gives_an_empty_list() {
  local tree; tree="$(mktmpd)"; mkdir -p "$tree/Tests/AcmeTests"
  printf '    @Test func plain() {}\n' > "$tree/Tests/AcmeTests/Plain.swift"
  scan_tree "$SCRIPT" "$tree"
  assert_eq "no trait in the tree -> exit 0" "0" "$SCAN_RC"
  assert_eq "no trait in the tree -> an empty list" "" "$SCAN_OUT"
  # MUTATION: count grep's no-match as a failure.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  scan_tree "$(mk_mutant 's/^( *)\[\[ "\$\{status\[2\]\}" -eq 1 \]\] && status\[2\]=0 .*$/\1:/')" "$tree"
  assert_eq "no-match mutation -> ?, so this case can fail" "?" "$SCAN_OUT"
}

# A tree whose Tests/A holds the self-test (#499) and, in Case.swift, a trait
# under #1201.
mk_scan_tree() {
  local tree; tree="$(mktmpd)"; mkdir -p "$tree/Tests/A"
  printf '@Test(.flaky(issue: 499)) func retriesUntilPass() {}\n' > "$tree/Tests/A/Self.swift"
  printf 'struct X { @Test(.flaky(issue: 1201)) func t() {} }\n' > "$tree/Tests/A/Case.swift"
  printf '%s' "$tree"
}

# MUTATIONS shared by cases below: ignore `find`'s exit status, or every
# stage's; or trust the search for symbolic links only when it succeeds and
# prints a link.
# shellcheck disable=SC2016 # the sed expressions must reach sed unexpanded
readonly IGNORE_FIND='s/^( *)status=\("\$\{PIPESTATUS\[@\]\}"\)$/\1status=("${PIPESTATUS[@]}"); status[0]=0/'
# shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
readonly IGNORE_STATUS='s/^( *)status=\("\$\{PIPESTATUS\[@\]\}"\)$/\1status=(0 0 0 0 0)/'
# shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
readonly SEARCH_OK='s/; links_rc=\$\?; \[\[ "\$links_rc" -ne 0 \|\| -n "\$links" \]\]/ \&\& [[ -n "$links" ]]/'
# A tree `find` cannot walk fails the search for links too, so only a mutant
# that drops both checks loses the `?`.
readonly IGNORE_BOTH="$IGNORE_FIND
$SEARCH_OK"

test_trait_issues_marks_what_it_could_not_read() {
  local tree
  if [[ "$(id -u)" -eq 0 ]]; then
    echo "skip - unreadable file and directory: root reads them anyway"
  else
    tree="$(mk_scan_tree)"; chmod 000 "$tree/Tests/A/Case.swift"
    scan_tree "$SCRIPT" "$tree"
    assert_eq "an unreadable file -> exit 0" "0" "$SCAN_RC"
    assert_eq "an unreadable file -> ? beside what was read" "499
?" "$SCAN_OUT"
    assert_contains "an unreadable file -> its error on stderr" "$SCAN_ERR" "Case.swift"
    assert_contains "an unreadable file -> and the scan's own line, after it" "${SCAN_ERR#*Case.swift}" \
      "trait-issues: the scan of $tree/Tests failed (exit statuses of find, tr, grep, awk, sort: 1 0 0 0 0)"
    scan_tree "$(mk_mutant "$IGNORE_FIND")" "$tree"
    assert_eq "ignore-find mutation: an unreadable file -> no ?, so this case can fail" "499" "$SCAN_OUT"
    scan_tree "$(mk_mutant 's/-exec cat \{\} \+ \\$/-exec cat {} + 2>\/dev\/null \\/')" "$tree"
    assert_lacks "silenced mutation: an unreadable file -> its error lost, so this case can fail" "$SCAN_ERR" "Case.swift"
    chmod 644 "$tree/Tests/A/Case.swift"

    tree="$(mk_scan_tree)"; mkdir "$tree/Tests/A/Sub"; mv "$tree/Tests/A/Case.swift" "$tree/Tests/A/Sub/"
    chmod 000 "$tree/Tests/A/Sub"
    scan_tree "$SCRIPT" "$tree"
    assert_eq "an unreadable directory -> ? beside what was read" "499
?" "$SCAN_OUT"
    assert_contains "an unreadable directory -> its error on stderr" "$SCAN_ERR" "Sub"
    scan_tree "$(mk_mutant "$IGNORE_FIND")" "$tree"
    assert_eq "ignore-find mutation: an unreadable directory -> the failed search for links still gives ?" "499
?" "$SCAN_OUT"
    scan_tree "$(mk_mutant "$IGNORE_BOTH")" "$tree"
    assert_eq "ignore-both mutation: an unreadable directory -> no ?, so this case can fail" "499" "$SCAN_OUT"
    chmod 755 "$tree/Tests/A/Sub"
  fi
  tree="$(mktmpd)"
  scan_tree "$SCRIPT" "$tree"
  assert_eq "no Tests/ -> exit 0" "0" "$SCAN_RC"
  assert_eq "no Tests/ -> ?" "?" "$SCAN_OUT"
  assert_contains "no Tests/ -> its error on stderr" "$SCAN_ERR" "Tests"
  scan_tree "$(mk_mutant "$IGNORE_FIND")" "$tree"
  assert_eq "ignore-find mutation: no Tests/ -> the failed search for links still gives ?" "?" "$SCAN_OUT"
  scan_tree "$(mk_mutant "$IGNORE_BOTH")" "$tree"
  assert_eq "ignore-both mutation: no Tests/ -> an empty list, so this case can fail" "" "$SCAN_OUT"
}

# A directory holding a stand-in for tool $1 that reads its input and exits $2.
mk_failing_tool() {
  local stub; stub="$(mktmpd)"
  printf '#!/bin/sh\ncat >/dev/null\nexit %s\n' "$2" > "$stub/$1"; chmod +x "$stub/$1"
  printf '%s' "$stub"
}

test_trait_issues_marks_a_stage_that_fails() {
  # Each stage after `find` in turn fails. `grep` exiting 1 means no match,
  # which needs no `?` (the empty-tree case); exiting 2 is a failure.
  local tree stub tool name; tree="$(mk_scan_tree)"
  for tool in tr:3 grep:2 awk:3 sort:3; do
    name="${tool%:*}"
    stub="$(mk_failing_tool "$name" "${tool#*:}")"
    PATH="$stub:$PATH" scan_tree "$SCRIPT" "$tree"
    assert_eq "a failing $name -> exit 0" "0" "$SCAN_RC"
    assert_contains "a failing $name -> ?" "$SCAN_OUT" "?"
    assert_contains "a failing $name -> stderr says the scan failed, with each stage's status" "$SCAN_ERR" \
      "trait-issues: the scan of $tree/Tests failed (exit statuses of find, tr, grep, awk, sort: "
    PATH="$stub:$PATH" scan_tree "$(mk_mutant "$IGNORE_STATUS")" "$tree"
    assert_lacks "ignore-status mutation: a failing $name -> no ?, so this case can fail" "$SCAN_OUT" "?"
  done
  # Statuses in stage order: the stand-in tr's 3, and grep's 1 for no match
  # read as 0.
  stub="$(mk_failing_tool tr 3)"
  PATH="$stub:$PATH" scan_tree "$SCRIPT" "$tree"
  assert_contains "a failing tr -> its status second" "$SCAN_ERR" "awk, sort: 0 3 0 0 0)"
  # MUTATION: list the `?` without saying why.
  PATH="$stub:$PATH" scan_tree "$(mk_mutant '/printf .trait-issues: the scan of/,/>&2$/d')" "$tree"
  assert_eq "silent-failure mutation -> nothing on stderr, so this case can fail" "" "$SCAN_ERR"
  assert_contains "silent-failure mutation -> still a ?" "$SCAN_OUT" "?"
  # MUTATION: excuse every failure of grep, not only its no-match.
  stub="$(mk_failing_tool grep 2)"
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  PATH="$stub:$PATH" scan_tree "$(mk_mutant 's/"\$\{status\[2\]\}" -eq 1 \]\]/"${status[2]}" -ge 1 ]]/')" "$tree"
  assert_eq "excuse-grep mutation: grep exiting 2 -> no ?, so this case can fail" "" "$SCAN_OUT"
}

test_trait_issues_reads_bytes_whatever_the_locale() {
  # A Latin-1 `é` in a comment is not UTF-8. The scan must read past it under
  # a UTF-8 locale and give every trait.
  local tree; tree="$(mk_scan_tree)"
  printf '// caf\351\n@Test(.flaky(issue: 1300)) func u() {}\n' > "$tree/Tests/A/Latin1.swift"
  LC_ALL=C.UTF-8 scan_tree "$SCRIPT" "$tree"
  assert_eq "a Latin-1 byte under a UTF-8 locale -> every trait, no ?" "1201
1300
499" "$SCAN_OUT"
  # MUTATION: read in the caller's locale. BSD `tr` stops at the byte; GNU
  # `tr` reads bytes in any locale, so there the mutant reads the same.
  if printf 'caf\351\n' | LC_ALL=C.UTF-8 tr a b >/dev/null 2>&1; then
    echo "skip - locale mutation: this tr reads the byte under C.UTF-8, so the mutant cannot differ"
  else
    LC_ALL=C.UTF-8 scan_tree "$(mk_mutant '/local -x LC_ALL=C$/d')" "$tree"
    assert_contains "locale mutation -> ?, so this case can fail" "$SCAN_OUT" "?"
  fi
}

test_trait_issues_reads_past_a_nul_byte() {
  # Swift reads a NUL as whitespace, with a warning; the scan reads it as a
  # space, in a comment or inside a trait.
  # MUTATION: leave NUL out of the bytes read as spaces. `grep` then takes the
  # input for binary and prints no match: GNU grep prints nothing, BSD grep a
  # line that is not a trait.
  local no_nul="s/\\\\f\\\\000' '      '/\\\\f' '     '/"
  local tree body; tree="$(mk_scan_tree)"
  printf '// \000\n@Test(.flaky(issue: 1300)) func u() {}\n' > "$tree/Tests/A/Nul.swift"
  scan_tree "$SCRIPT" "$tree"
  assert_eq "a NUL byte -> every trait, no ?" "1201
1300
499" "$SCAN_OUT"
  scan_tree "$(mk_mutant "$no_nul")" "$tree"
  assert_lacks "no-NUL mutation -> the traits are lost, so this case can fail" "$SCAN_OUT" "1300"
  for body in '.flaky\000(issue: 1201)' '.flaky(\000issue: 1201)' '.flaky(issue:\000 1201)'; do
    tree="$(mk_scan_tree)"
    printf 'struct X { @Test(%b) func t() {} }\n' "$body" > "$tree/Tests/A/Case.swift"
    scan_tree "$SCRIPT" "$tree"
    assert_eq "a NUL as whitespace in $body -> its issue, no ?" "1201
499" "$SCAN_OUT"
    assert_eq "a NUL as whitespace in $body -> nothing on stderr" "" "$SCAN_ERR"
    scan_tree "$(mk_mutant "$no_nul")" "$tree"
    assert_lacks "no-NUL mutation: $body -> its issue lost, so this case can fail" "$SCAN_OUT" "1201"
  done
}

test_trait_issues_marks_a_symbolic_link() {
  # `find` does not follow a link, and the compiler reads what it points to.
  local tree no_links='s/elif links=.*; then$/elif false; then/'
  local follow="trait-issues: the scan does not follow the symbolic link"
  tree="$(mk_scan_tree)"; mkdir "$tree/Shared"; mv "$tree/Tests/A/Case.swift" "$tree/Shared/"
  ln -s ../../Shared/Case.swift "$tree/Tests/A/Case.swift"
  scan_tree "$SCRIPT" "$tree"
  assert_eq "a linked Swift file -> ?" "499
?" "$SCAN_OUT"
  assert_eq "a linked Swift file -> stderr names the link" "$follow $tree/Tests/A/Case.swift" "$SCAN_ERR"
  scan_tree "$(mk_mutant "$no_links")" "$tree"
  assert_eq "no-link mutation: a linked Swift file -> its trait lost, so this case can fail" "499" "$SCAN_OUT"
  # MUTATION: list the `?` without saying why.
  scan_tree "$(mk_mutant '/the scan does not follow the symbolic link/d')" "$tree"
  assert_eq "silent-link mutation -> nothing on stderr, so this case can fail" "" "$SCAN_ERR"
  tree="$(mk_scan_tree)"; mv "$tree/Tests" "$tree/Real"; ln -s Real "$tree/Tests"
  scan_tree "$SCRIPT" "$tree"
  assert_eq "a linked Tests/ -> ?" "?" "$SCAN_OUT"
  assert_eq "a linked Tests/ -> stderr names it" "$follow $tree/Tests" "$SCAN_ERR"
  scan_tree "$(mk_mutant "$no_links")" "$tree"
  assert_eq "no-link mutation: a linked Tests/ -> an empty list, so this case can fail" "" "$SCAN_OUT"
}

# A directory holding a stand-in `find` that runs the real one, except that a
# search for symbolic links exits 1: after printing what the real one finds
# when $1 is `list`, after printing nothing when $1 is `silent`.
# shellcheck disable=SC2016 # the stand-in's `$*` and `$@` are its own
mk_failing_link_search() {
  local stub real action; stub="$(mktmpd)"; real="$(command -v find)"
  if [[ "$1" == list ]]; then action="\"$real\" \"\$@\""; else action=":"; fi
  printf '#!/bin/sh\ncase " $* " in\n  *" -type l "*) %s; exit 1 ;;\nesac\nexec "%s" "$@"\n' \
    "$action" "$real" > "$stub/find"
  chmod +x "$stub/find"
  printf '%s' "$stub"
}

test_trait_issues_marks_a_failed_search_for_links() {
  # A search for links that fails may have missed one, whatever it printed.
  local failed tree stub
  tree="$(mk_scan_tree)"; mkdir "$tree/Shared"; mv "$tree/Tests/A/Case.swift" "$tree/Shared/"
  ln -s ../../Shared/Case.swift "$tree/Tests/A/Case.swift"
  failed="trait-issues: the search of $tree/Tests for symbolic links failed"
  stub="$(mk_failing_link_search list)"
  PATH="$stub:$PATH" scan_tree "$SCRIPT" "$tree"
  assert_eq "the link search fails after printing a link -> ?" "499
?" "$SCAN_OUT"
  assert_eq "the link search fails after printing a link -> both on stderr" "$failed
trait-issues: the scan does not follow the symbolic link $tree/Tests/A/Case.swift" "$SCAN_ERR"
  PATH="$stub:$PATH" scan_tree "$(mk_mutant "$SEARCH_OK")" "$tree"
  assert_eq "search-ok mutation: a link printed by a failed search -> no ?, so this case can fail" "499" "$SCAN_OUT"

  tree="$(mk_scan_tree)"
  failed="trait-issues: the search of $tree/Tests for symbolic links failed"
  stub="$(mk_failing_link_search silent)"
  PATH="$stub:$PATH" scan_tree "$SCRIPT" "$tree"
  assert_eq "the link search fails printing nothing -> ?" "1201
499
?" "$SCAN_OUT"
  assert_eq "the link search fails printing nothing -> stderr says the search failed" "$failed" "$SCAN_ERR"
  PATH="$stub:$PATH" scan_tree "$(mk_mutant "$SEARCH_OK")" "$tree"
  assert_eq "search-ok mutation: a failed search that printed nothing -> no ?, so this case can fail" "1201
499" "$SCAN_OUT"
  # MUTATION: list the `?` without saying why.
  PATH="$stub:$PATH" scan_tree "$(mk_mutant '/symbolic links failed/d')" "$tree"
  assert_eq "silent-search mutation -> nothing on stderr, so this case can fail" "" "$SCAN_ERR"
  assert_contains "silent-search mutation -> still a ?" "$SCAN_OUT" "?"
}

# ---------------------------------------------------------------------------
# run: the nightly's entry point, in a fixture tree
# ---------------------------------------------------------------------------

# A source tree for `run`: Tests/ holds the quarantine self-test (#499) and,
# when $1 is given, a Fixture.swift whose body is $1. These Swift files are
# fixtures for the scan and are never compiled.
mk_fixture_tree() {
  local tree; tree="$(mktmpd)"
  mkdir -p "$tree/scripts" "$tree/Tests/TBDDaemonTests" "$tree/Tests/TBDAppTests"
  printf 'struct FlakyQuarantineSelfTests {\n    @Test(.flaky(issue: 499))\n    func retriesUntilPass() async throws {}\n}\n' \
    > "$tree/Tests/TBDDaemonTests/FlakyQuarantineSelfTests.swift"
  [[ -z "${1:-}" ]] || printf '%s\n' "$1" > "$tree/Tests/TBDAppTests/Fixture.swift"
  printf '%s' "$tree"
}

# Runs `run` from a copy of $1 (the script, or a mutant of it) placed in tree
# $2, against a fixture world of six runs. Each run's artifact holds a
# first-try pass of $LIFTED_ID under #1201, which is CLOSED, and record $3
# when given. Sets ANALYZE_OUT and ANALYZE_RC.
run_in_tree() {
  local script="$1" tree="$2" extra="${3:-}" fix stub id
  fix="$(mktmpd)"; stub="$(mk_gh_stub)"
  cp "$script" "$tree/scripts/nightly-quarantine-audit.sh"
  cat > "$fix/runs.json" <<'JSON'
[
  {"databaseId":201,"createdAt":"2099-01-01T00:00:00Z","conclusion":"success"},
  {"databaseId":202,"createdAt":"2099-01-02T00:00:00Z","conclusion":"success"},
  {"databaseId":203,"createdAt":"2099-01-03T00:00:00Z","conclusion":"success"},
  {"databaseId":204,"createdAt":"2099-01-04T00:00:00Z","conclusion":"success"},
  {"databaseId":205,"createdAt":"2099-01-05T00:00:00Z","conclusion":"success"},
  {"databaseId":206,"createdAt":"2099-01-06T00:00:00Z","conclusion":"success"}
]
JSON
  for id in 201 202 203 204 205 206; do
    printf '{"total_count":1,"artifacts":[{"id":9200,"name":"retry-metrics","expired":false}]}\n' \
      > "$fix/artifacts-$id.json"
  done
  printf '499\tOPEN\n1201\tCLOSED\n1300\tOPEN\n' > "$fix/issue-states.tsv"
  { first_try_record "$LIFTED_ID" 1201; [[ -z "$extra" ]] || printf '%s\n' "$extra"; } \
    > "$fix/retry-metrics.jsonl"
  python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1], "w").write(sys.argv[2], "retry-metrics.jsonl")' \
    "$fix/artifact-9200.zip" "$fix/retry-metrics.jsonl"
  ANALYZE_OUT="$(AUDIT_GH_CMD="$stub" STUB_FIX="$fix" AUDIT_TODAY=2026-07-27 \
    bash "$tree/scripts/nightly-quarantine-audit.sh" run --work-dir "$fix/work" --days 7 </dev/null 2>&1)"
  ANALYZE_RC=$?
}

test_run_calls_a_quarantine_lifted_when_no_trait_names_its_issue() {
  # The nightly runs `run` in the checked-out tree; the lifted rule works there
  # only if `run` scans that tree and hands the list to `analyze`.
  local tree; tree="$(mk_fixture_tree)"
  run_in_tree "$SCRIPT" "$tree"
  assert_eq "run: a quarantine lifted from the tree -> exit 0" "0" "$ANALYZE_RC"
  assert_contains "run: the lifted quarantine is named, with when its records leave" "$ANALYZE_OUT" \
    "$LIFTED_LINE Its records leave the window after 2099-01-13T00:00Z."
  # MUTATION: `run` stops passing the list; F1 and F2 must return.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  run_in_tree "$(mk_mutant '/--trait-issues "\$work_dir\/trait-issues.txt"/d')" "$tree"
  assert_eq "list-dropped mutation -> F1 and F2 fire again, so this case can fail" "1" "$ANALYZE_RC"
  assert_contains "list-dropped mutation -> it is F2 that fires" "$ANALYZE_OUT" "\`$LIFTED_ID\` (#1201): 6/6"
}

test_run_keeps_findings_for_every_trait_the_scan_reads() {
  # Each tree still names #1201 in a `.flaky(`, so the scan keeps the
  # quarantine in force. The inventory attaches a trait in code however it is
  # laid out, but skips one in a comment, which the scan reads too.
  # MUTATION: `run` takes the list from the inventory's rows, not the scan:
  # a trait in code keeps its findings even so, and one in a comment is lifted.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  local from_inventory='s|^  trait_issues --out "\$work_dir/trait-issues.txt".*|  cut -f3 "$work_dir/inventory.tsv" > "$work_dir/trait-issues.txt"|'
  local form rc body tree
  while IFS='|' read -r form rc body; do
    tree="$(mk_fixture_tree "$(printf '%b' "$body")")"
    run_in_tree "$SCRIPT" "$tree"
    assert_eq "run: trait with $form -> exit 1" "1" "$ANALYZE_RC"
    assert_contains "run: trait with $form -> F1" "$ANALYZE_OUT" "$LIFTED_F1"
    assert_contains "run: trait with $form -> F2" "$ANALYZE_OUT" "F2 — passed first-try every run in the window.** \`$LIFTED_ID\` (#1201): 6/6"
    run_in_tree "$(mk_mutant "$from_inventory")" "$tree"
    assert_eq "from-inventory mutation: trait with $form -> exit $rc" "$rc" "$ANALYZE_RC"
  done <<'FORMS'
func on its line|1|struct ThemeStoreTests {\n    @Test(.flaky(issue: 1201)) func watcherReloadsOnExternalAdd() async throws {\n    }\n}
@MainActor func last in its file|1|struct ThemeStoreTests {\n    @Test(.flaky(issue: 1201))\n    @MainActor func watcherReloadsOnExternalAdd() async throws {}\n}
// before it|0|struct ThemeStoreTests {\n    // @Test(.flaky(issue: 1201))\n    @Test func watcherReloadsOnExternalAdd() async throws {}\n}
the trait split over lines|1|struct ThemeStoreTests {\n    @Test(\n        .flaky(\n            issue: 1201\n        )\n    )\n    func watcherReloadsOnExternalAdd() async throws {}\n}
FORMS
  # The split form also needs the scan to join lines.
  run_in_tree "$(mk_mutant 's/\\n\\t\\r\\v\\f/\\t\\r\\v\\f/')" "$tree"
  assert_eq "no-join mutation: trait split over lines -> lifted, so this case can fail" "0" "$ANALYZE_RC"
}

test_run_lifts_nothing_when_a_trait_names_its_issue_by_a_constant() {
  # The constant might be 1201, so neither test can be called lifted.
  local id="TBDDaemonTests.AcmeTests/underAConstant()" tree record
  tree="$(mk_fixture_tree "$(printf 'struct AcmeTests {\n    static let issue = 1300\n    @Test(.flaky(issue: Self.issue))\n    func underAConstant() {}\n}')")"
  record="$(first_try_record "$id" 1300)"
  run_in_tree "$SCRIPT" "$tree" "$record"
  assert_eq "run: a trait under a constant -> exit 1" "1" "$ANALYZE_RC"
  assert_contains "run: a trait under a constant -> F1 kept for the #1201 test" "$ANALYZE_OUT" "$LIFTED_F1"
  assert_contains "run: a trait under a constant -> F2 kept for the constant's test" "$ANALYZE_OUT" \
    "\`$id\` (#1300): 6/6"
  assert_lacks "run: a trait under a constant -> nothing called lifted" "$ANALYZE_OUT" "its quarantine is lifted"
  # `run` leaves the scan's stderr alone, and the nightly sends stderr into
  # the report it posts, as `run_in_tree` does: the text behind the `?`
  # comes ahead of the report.
  local behind="trait-issues: cannot read the issue in: .flaky(issue: Self.issue"
  assert_contains "run: a trait under a constant -> its text ahead of the report" \
    "${ANALYZE_OUT%%## Quarantine audit*}" "$behind"
  # MUTATION: `run` discards the scan's stderr.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  run_in_tree "$(mk_mutant 's|^(  trait_issues --out "\$work_dir/trait-issues.txt" --root "\$repo_root")|\1 2>/dev/null|')" \
    "$tree" "$record"
  assert_lacks "silenced-scan mutation -> the text is lost, so this case can fail" "$ANALYZE_OUT" "$behind"
  run_in_tree "$(mk_mutant "$NO_QMARK")" "$tree" "$record"
  assert_eq "no-? mutation: the constant is ignored -> both lifted, so this case can fail" "0" "$ANALYZE_RC"
}

# ---------------------------------------------------------------------------
# The exclusion list: exactly one entry
# ---------------------------------------------------------------------------

test_excluded_fixture_never_produces_f1_or_f2() {
  # Six first-try passes AND a closed issue — both F1 and F2 would fire on any
  # other test. The fixture is exempt from both, and only the fixture is.
  local d; d="$(for i in 1 2 3 4 5 6; do
      printf '{"attempts":1,"file":"Tests/TBDDaemonTests/FlakyQuarantineSelfTests.swift","issue":499,"line":29,"outcome":"passedFirstTry","schema":1,"testID":"TBDDaemonTests.FlakyQuarantineSelfTests/retriesUntilPass()"}\n'
    done | mk_work)"
  printf '499\tCLOSED\n' > "$d/issue-states.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "the one excluded fixture is exempt from F1 and F2" "0" "$ANALYZE_RC"
  assert_contains "and is still reported as excluded" "$out" "Excluded by contract (1)"
  # MUTATION: shrink the exclusion to nothing — the fixture must then trip both.
  assert_eq "exclusion mutation: emptied -> the fixture now trips findings" "1" \
    "$(analyze_mutated 's|readonly EXCLUDED_TEST_ID=.*|readonly EXCLUDED_TEST_ID="none"|' "$d")"
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# Degenerate inputs must not read as "healthy"
# ---------------------------------------------------------------------------

test_empty_ledger_reports_zero_rather_than_pretending() {
  local d; d="$(printf '' | mk_work)"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_eq "empty ledger -> exit 0" "0" "$ANALYZE_RC"
  assert_contains "empty ledger states the count plainly" "$out" "Quarantined tests seen: **0**"
  rm -rf "$d"
}

test_malformed_record_does_not_crash_the_audit() {
  local d; d="$(mk_work <<'JSON'
not json at all
{"attempts":1,"file":"f.swift","issue":494,"line":1,"outcome":"passedFirstTry","schema":1,"testID":"TBDDaemonTests.AcmeTests/x()"}
JSON
)"
  printf '494\tOPEN\n' > "$d/issue-states.tsv"
  analyze_in "$d"; local out="$ANALYZE_OUT"
  assert_contains "a malformed line does not take the report down" "$out" "Quarantine audit"
  rm -rf "$d"
}

# ---------------------------------------------------------------------------
# inventory: parses the real source tree
# ---------------------------------------------------------------------------

# Runs `inventory` from $1 (the script, or a mutant of it) over tree $2. Sets
# INV_OUT (the rows it wrote), INV_ERR (its stderr) and INV_RC.
INV_OUT=""
INV_ERR=""
INV_RC=0
inventory_of() {
  local d; d="$(mktmpd)"
  bash "$1" inventory --out "$d/inv.tsv" --root "$2" </dev/null >/dev/null 2>"$d/err"
  INV_RC=$?
  INV_OUT="$(cat "$d/inv.tsv" 2>/dev/null)"
  INV_ERR="$(cat "$d/err")"
}

# Writes stdin to Tests/AcmeTests/$2 in tree $1. These Swift files are
# fixtures for the scan and are never compiled.
swift_fixture() { mkdir -p "$1/Tests/AcmeTests" && cat > "$1/Tests/AcmeTests/$2"; }

# Rows as `inventory` prints them: each argument is `func|issue`, in file $1.
rows_in() {
  local file="$1" row; shift
  for row in "$@"; do printf '%s\t%s\t%s\n' "$file" "${row%|*}" "${row#*|}"; done
}

# The rows of $2 that name issue $1.
rows_for() { awk -F'\t' -v n="$1" '$3 == n' <<< "$2"; }

# Runs `inventory` over tree $1, then a mutant for each `issue|sed expression`
# line on stdin, and asserts that each mutant runs and changes that issue's
# rows. A mutant that crashes writes no rows, so its exit status is what keeps
# it from counting as a proof.
assert_each_mutation_changes_its_row() {
  local tree="$1" issue mutation real changed
  inventory_of "$SCRIPT" "$tree"; real="$INV_OUT"
  while IFS='|' read -r issue mutation; do
    inventory_of "$(mk_mutant "$mutation")" "$tree"
    assert_eq "mutation [$mutation] -> the mutant runs" "0" "$INV_RC"
    changed=same
    [[ "$(rows_for "$issue" "$INV_OUT")" == "$(rows_for "$issue" "$real")" ]] || changed=changed
    assert_eq "mutation [$mutation] -> changes #$issue's row, so this case can fail" "changed" "$changed"
  done
}

# MUTATIONS shared by cases below: read as a line-by-line reader does, taking
# the first later line that starts with `func`, whatever stands between; and
# read line comments as code.
# shellcheck disable=SC2016 # the sed expressions must reach sed unexpanded
readonly LINE_READER='s/^FUNC = re\.compile\(r.\\bfunc\\b.\)$/FUNC = re.compile(r"(?m)^[ \\t]*func\\b")/;s/elif ch in "\{\};" and depth <= 0:/elif False:/'
readonly NO_LINE_COMMENTS='s/^(TOP|INNER)( = re\.compile\(r.)\/\/\|/\1\2/'

test_inventory_finds_the_real_selftests() {
  # The tree's two quarantines, byte for byte: one with `func` on the line
  # after its attribute, one after an attribute split over lines.
  local selftests="Tests/TBDDaemonTests/FlakyQuarantineSelfTests.swift"
  inventory_of "$SCRIPT" "$HERE/.."
  assert_eq "inventory on the real tree -> exit 0" "0" "$INV_RC"
  assert_eq "inventory finds both self-tests under #499, and nothing else in their file" \
    "$(rows_in "$selftests" 'retriesUntilPass|499' 'alwaysFails|499')" \
    "$(grep -F "$selftests" <<< "$INV_OUT")"
  assert_lacks "inventory skips the example in the trait's doc comment" "$INV_OUT" "FlakyTestSupport.swift"
  # MUTATION: read line comments as code; the doc comment's example is a row.
  inventory_of "$(mk_mutant "$NO_LINE_COMMENTS")" "$HERE/.."
  assert_contains "comment mutation -> the doc comment's example is a row, so this case can fail" \
    "$INV_OUT" "$(rows_in Tests/TestSupport/FlakyTestSupport.swift 'attachRacesSupersession|512')"
}

test_inventory_attaches_a_trait_that_shares_a_line_with_its_func() {
  # The test is the first `func` after the attribute, on the attribute's own
  # line too. A reader that looks only at later lines that start with `func`
  # drops the first tree's row, and in the second gives #1201 to the test
  # after it.
  local file=Tests/AcmeTests/ThemeStoreTests.swift tree
  tree="$(mktmpd)"
  swift_fixture "$tree" ThemeStoreTests.swift <<'SWIFT'
struct ThemeStoreTests {
    @Test(.flaky(issue: 1201)) func watcherReloadsOnExternalAdd() async throws {
        #expect(true)
    }
}
SWIFT
  inventory_of "$SCRIPT" "$tree"
  assert_eq "trait and func on one line, no func after -> its row" \
    "$(rows_in "$file" 'watcherReloadsOnExternalAdd|1201')" "$INV_OUT"
  assert_eq "trait and func on one line -> nothing on stderr" "" "$INV_ERR"
  inventory_of "$(mk_mutant "$LINE_READER")" "$tree"
  assert_eq "line-reader mutation: no func after -> the test is lost, so this case can fail" \
    "$(rows_in "$file" '?|1201')" "$INV_OUT"

  tree="$(mktmpd)"
  swift_fixture "$tree" ThemeStoreTests.swift <<'SWIFT'
struct ThemeStoreTests {
    @Test(.flaky(issue: 1201)) func watcherReloadsOnExternalAdd() async throws {
        #expect(true)
    }

    @Test
    func loadsBuiltInThemes() {}
}
SWIFT
  inventory_of "$SCRIPT" "$tree"
  assert_eq "trait and func on one line, another test after -> its own row" \
    "$(rows_in "$file" 'watcherReloadsOnExternalAdd|1201')" "$INV_OUT"
  inventory_of "$(mk_mutant "$LINE_READER")" "$tree"
  assert_eq "line-reader mutation: the trait goes to the next test, so this case can fail" \
    "$(rows_in "$file" 'loadsBuiltInThemes|1201')" "$INV_OUT"
}

test_inventory_attaches_every_layout_of_a_test() {
  local file=Tests/AcmeTests/Layouts.swift tree
  tree="$(mktmpd)"
  swift_fixture "$tree" Layouts.swift <<'SWIFT'
struct Layouts {
    @Test(.flaky(issue: 2001))
    @MainActor func mainActor() async throws {}

    @Test(.flaky(issue: 2002)) nonisolated func nonisolatedOne() {}

    @Test(.flaky(issue: 2003))
    static
    private func modifiersOnTheirOwnLines() {}

    @Test(.flaky(issue: 2004)) @available(macOS 26, *) mutating func anotherAttribute() {}

    @Test(.flaky(issue: 2005)) func `default`() {}

    @Test(.flaky(issue: 2006)) func `reloads after a crash`() {}

    @Test("Reloads :) after func helper()", .serialized, .flaky(issue: 2007), .timeLimit(.minutes(1)))
    func displayName() {}

    @Test(
        "Split \(label("a)")) name",
        .flaky( issue : 2_008 ),
        arguments: [1, 2]
    )
    func split(n: Int) {}

    @Test(.flaky(issue:	02009)) func tabAndLeadingZero() {}

    @Test(.`flaky`(
        `issue`:
            2010
    ))
    func traitOverLines() {}
}
SWIFT
  inventory_of "$SCRIPT" "$tree"
  assert_eq "every layout -> exit 0" "0" "$INV_RC"
  # shellcheck disable=SC2016 # the backticks are Swift's, not substitutions
  assert_eq "every layout -> each trait on its own test" \
    "$(rows_in "$file" 'mainActor|2001' 'nonisolatedOne|2002' 'modifiersOnTheirOwnLines|2003' \
         'anotherAttribute|2004' 'default|2005' '`reloads after a crash`|2006' 'displayName|2007' \
         'split|2008' 'tabAndLeadingZero|2009' 'traitOverLines|2010')" "$INV_OUT"
  assert_eq "every layout -> nothing on stderr" "" "$INV_ERR"
  # MUTATIONS, one per thing the attaching does: the line reader, no
  # backticked name, backticks kept, strings read as code, no space before
  # the colon.
  assert_each_mutation_changes_its_row "$tree" <<< "2001|$LINE_READER"
  # shellcheck disable=SC2016 # the sed expressions must reach sed unexpanded
  assert_each_mutation_changes_its_row "$tree" <<'MUTATIONS'
2006|s/(NAME = re\.compile\(r.\\s\+\()`\[\^`\\r\\n\]\+`\|/\1/
2005|s/if name\.startswith\("`"\) and PLAIN/if False and PLAIN/
2007|s/^(TOP = re\.compile\(r.\/\/\|\/\\\*\|)#\*"\|/\1/
2008|s/`\?issue`\?\\s\*:\\s\*/`?issue`?:\\s*/
MUTATIONS
}

test_inventory_attaches_two_quarantines_in_one_file_each_to_its_own_test() {
  local file=Tests/AcmeTests/ThemeStoreTests.swift tree
  tree="$(mktmpd)"
  swift_fixture "$tree" ThemeStoreTests.swift <<'SWIFT'
struct ThemeStoreTests {
    @Test(.flaky(issue: 1201)) func watcherReloadsOnExternalAdd() async throws {
    }

    @Test
    func loadsBuiltInThemes() {}

    @Test(
        .flaky(issue: 1300)
    )
    @MainActor
    func watcherReloadsOnExternalRemove() async throws {}
}
SWIFT
  local expected
  expected="$(rows_in "$file" 'watcherReloadsOnExternalAdd|1201' 'watcherReloadsOnExternalRemove|1300')"
  inventory_of "$SCRIPT" "$tree"
  assert_eq "two quarantines in one file -> each on its own test" "$expected" "$INV_OUT"
  # MUTATION: attach each trait to the first attribute's test.
  inventory_of "$(mk_mutant 's/if open_ < m\.start\(\) and \(close < 0 or m\.start\(\) < close\):/if True:/')" "$tree"
  assert_eq "first-attribute mutation -> #1300 on the first test, so this case can fail" \
    "$(rows_in "$file" 'watcherReloadsOnExternalAdd|1201' 'watcherReloadsOnExternalAdd|1300')" "$INV_OUT"
  inventory_of "$(mk_mutant "$LINE_READER")" "$tree"
  assert_eq "line-reader mutation -> #1201 on the next test, so this case can fail" \
    "$(rows_in "$file" 'loadsBuiltInThemes|1201' 'watcherReloadsOnExternalRemove|1300')" "$INV_OUT"
}

test_inventory_reads_no_comment_or_string() {
  # Each of 2101 to 2106 is a trait in a comment or a string, and makes no
  # row; 2107 to 2109 are real traits that a misread literal before them on
  # their line would swallow.
  local file=Tests/AcmeTests/NotCode.swift tree
  tree="$(mktmpd)"
  swift_fixture "$tree" NotCode.swift <<'SWIFT'
struct NotCode {
    /// ```swift
    /// @Test(.flaky(issue: 2101))
    /// func docExample() async { … }
    /// ```
    // @Test(.flaky(issue: 2102)) func commentedOut() {}
    /* outer /* inner */ @Test(.flaky(issue: 2103)) func inANestedComment() {} */
    let quoted = "@Test(.flaky(issue: 2104)) func inAString()"
    let multi = """
        @Test(.flaky(issue: 2105)) func inAMultiLineString()
        """
    let raw = #"say "@Test(.flaky(issue: 2106)) func inARawString()" now"#
    let message = "failure means .flaky(issue:) did not re-run the body"
    let interpolated = "\(value /* " */)"; @Test(.flaky(issue: 2107)) func afterAnInterpolation() {}
    let pattern = #/"(\w+)/#; @Test(.flaky(issue: 2108)) func afterARegex() {}
    let path = #/a\/#"b/#; @Test(.flaky(issue: 2109)) func afterAnEscapeInARegex() {}
}
SWIFT
  inventory_of "$SCRIPT" "$tree"
  assert_eq "comments and strings -> no row; the real traits after them -> theirs" \
    "$(rows_in "$file" 'afterAnInterpolation|2107' 'afterARegex|2108' 'afterAnEscapeInARegex|2109')" "$INV_OUT"
  assert_eq "comments and strings -> nothing on stderr" "" "$INV_ERR"
  # MUTATIONS, one per kind of literal: line comments, nesting, strings,
  # multi-line strings, raw strings, interpolations, `#/` regexes and their
  # escapes.
  assert_each_mutation_changes_its_row "$tree" <<< "2101|$NO_LINE_COMMENTS
2102|$NO_LINE_COMMENTS"
  # shellcheck disable=SC2016 # the sed expressions must reach sed unexpanded
  assert_each_mutation_changes_its_row "$tree" <<'MUTATIONS'
2103|s/depth \+= 1 if m\.group\(\) == "\/\*" else -1/depth = 1 if m.group() == "\/*" else 0/
2104|s/^(TOP = re\.compile\(r.\/\/\|\/\\\*\|)#\*"\|/\1/
2105|s/multi = text\.startswith\(.{5}, q\)/multi = False/
2106|s/^( *close = .*) \+ hashes$/\1/
2107|s/code_end\(i \+ 1, INNER\) if text\.startswith\("\(", i\) else i \+ 1/i + 1/
2108|s/^(TOP = re\.compile\(r.\/\/\|\/\\\*\|#\*")\|#\+\//\1/
2109|s/i \+= 2 if text\[i\] == "\\\\" else 1/i += 1/
MUTATIONS
}

test_inventory_reads_a_backticked_name_as_a_name() {
  # A raw identifier may hold a quote, a comment opener or a parenthesis.
  # Between its backticks it is a name, and opens no literal; a backtick in
  # a comment or a string is part of that comment or string.
  local file=Tests/AcmeTests/RawNames.swift tree
  tree="$(mktmpd)"
  swift_fixture "$tree" RawNames.swift <<'SWIFT'
struct RawNames {
    @Test(.flaky(issue: 2901)) func `says "hi"`() {}
    @Test(.flaky(issue: 2902)) func `opens "quote`() {}
    let label = "\(Self.`a "b`)"; @Test(.flaky(issue: 2903)) func afterAnInterpolation() {}
    // a `backtick "in a comment
    let s = "a `tick` in a string"
    @Test(.flaky(issue: 2904)) func last() {}
}
SWIFT
  inventory_of "$SCRIPT" "$tree"
  assert_eq "backticked names -> exit 0" "0" "$INV_RC"
  # shellcheck disable=SC2016 # the backticks are Swift's, not substitutions
  assert_eq "backticked names -> each trait on its own test, the name as its test ID spells it" \
    "$(rows_in "$file" '`says "hi"`|2901' '`opens "quote`|2902' 'afterAnInterpolation|2903' 'last|2904')" \
    "$INV_OUT"
  assert_eq "backticked names -> nothing on stderr" "" "$INV_ERR"
  # MUTATIONS: read a backticked name as code, at the top and in an
  # interpolation.
  # shellcheck disable=SC2016 # the sed expressions must reach sed unexpanded
  local no_top='s/^(TOP = .*)\|`\[\^`\\r\\n\]\*`/\1/' no_inner='s/^(INNER = .*)\|`\[\^`\\r\\n\]\*`/\1/'
  assert_each_mutation_changes_its_row "$tree" <<< "2901|$no_top
2902|$no_top"
  # The mutant reads the name's quote as opening a string, so it fails on
  # purpose; its exit status and stderr show that it ran.
  inventory_of "$(mk_mutant "$no_inner")" "$tree"
  assert_eq "interpolation mutation -> exit 2, so this case can fail" "2" "$INV_RC"
  assert_contains "interpolation mutation -> stderr names the interpolation's line" "$INV_ERR" "$file:4:"
  assert_lacks "interpolation mutation -> #2903 lost" "$INV_OUT" \
    "$(rows_in "$file" 'afterAnInterpolation|2903')"

  tree="$(mktmpd)"
  swift_fixture "$tree" RawNames.swift <<'SWIFT'
@Test(.flaky(issue: 2905)) func `matches a/*b`() {}
@Test(.flaky(issue: 2906)) func next() {}
SWIFT
  inventory_of "$SCRIPT" "$tree"
  # shellcheck disable=SC2016 # the backticks are Swift's, not substitutions
  assert_eq "a comment opener in a backticked name -> both rows" \
    "$(rows_in "$file" '`matches a/*b`|2905' 'next|2906')" "$INV_OUT"
  inventory_of "$(mk_mutant "$no_top")" "$tree"
  assert_eq "name-as-code mutation -> exit 2, so this case can fail" "2" "$INV_RC"

  # A parenthesis in a backticked name opens none: it neither keeps an
  # attribute open nor hides the brace of a lost declaration.
  tree="$(mktmpd)"
  swift_fixture "$tree" RawNames.swift <<'SWIFT'
struct RawArguments {
    @Test(.flaky(issue: 2907)) @Tagged(`(`) var notATest: Int { 0 }
    func later() {}
    @Test(.flaky(issue: 2908), arguments: Self.`cases (`)
    func overRawArguments(_ n: Int) {}
}
SWIFT
  inventory_of "$SCRIPT" "$tree"
  assert_eq "parentheses in backticked names -> the lost declaration's ?, and the test's row" \
    "$(rows_in "$file" '?|2907' 'overRawArguments|2908')" "$INV_OUT"
  assert_eq "parentheses in backticked names -> only the lost declaration on stderr" \
    "nightly-quarantine-audit: inventory: $file:2: cannot read the test function of this .flaky(, so its row says ?" \
    "$INV_ERR"
  # MUTATIONS: count the parentheses in a name, past the attribute and in it.
  assert_each_mutation_changes_its_row "$tree" <<'MUTATIONS'
2907|s/DELIMITER\.findall\(between\)/re.findall("[(){};]", between)/
2908|s/DELIMITER\.finditer\(code,/re.compile("[()]").finditer(code,/
MUTATIONS

  # The flake tools start a test's name after its test ID's last `/` and end
  # it at its first `(`, so a row whose name holds either matches no test of
  # theirs, and stderr says so.
  tree="$(mktmpd)"
  swift_fixture "$tree" RawNames.swift <<'SWIFT'
@Test(.flaky(issue: 2909)) func `runs (fast)`() {}
@Test(.flaky(issue: 2910)) func `reads a/b`() {}
SWIFT
  local unmatched="the flake tools start a test's name after its test ID's last / and end it at its first (, so no test ID they read matches"
  inventory_of "$SCRIPT" "$tree"
  assert_eq "a parenthesis or a slash in a test's name -> exit 0" "0" "$INV_RC"
  # shellcheck disable=SC2016 # the backticks are Swift's, not substitutions
  assert_eq "a parenthesis or a slash in a test's name -> their rows" \
    "$(rows_in "$file" '`runs (fast)`|2909' '`reads a/b`|2910')" "$INV_OUT"
  assert_eq "a parenthesis or a slash in a test's name -> a line on stderr each" \
    "nightly-quarantine-audit: inventory: $file:1: $unmatched \`runs (fast)\`
nightly-quarantine-audit: inventory: $file:2: $unmatched \`reads a/b\`" \
    "$INV_ERR"
  # MUTATIONS: say nothing; say nothing for a slash.
  inventory_of "$(mk_mutant 's/^( *)if "\(" in func or .*:$/\1if False:/')" "$tree"
  assert_eq "quiet mutation -> nothing on stderr, so this case can fail" "" "$INV_ERR"
  inventory_of "$(mk_mutant 's/if "\(" in func or "\/" in func:/if "(" in func:/')" "$tree"
  assert_eq "no-slash mutation -> the slash's line lost, so this case can fail" \
    "nightly-quarantine-audit: inventory: $file:1: $unmatched \`runs (fast)\`" "$INV_ERR"
}

test_inventory_ends_a_line_at_a_carriage_return() {
  # Swift ends a line at a CR, an LF or a CRLF. A line comment ends at a
  # lone CR, a string that a line end cuts off ends there too, and the lines
  # stderr names are counted the same way.
  local dir=Tests/AcmeTests tree
  tree="$(mktmpd)"; mkdir -p "$tree/$dir"
  printf '// a note\r@Test(.flaky(issue: 3001))\nfunc afterAComment() {}\n' > "$tree/$dir/Comment.swift"
  printf 'let r = /"/\r@Test(.flaky(issue: 3002)) func afterABareRegex() {}\r' > "$tree/$dir/Bare.swift"
  inventory_of "$SCRIPT" "$tree"
  assert_eq "a CR ends a comment and a cut-off string -> the traits after them" \
    "$(rows_in "$dir/Bare.swift" 'afterABareRegex|3002'; rows_in "$dir/Comment.swift" 'afterAComment|3001')" \
    "$INV_OUT"
  assert_eq "a CR ends a comment and a cut-off string -> nothing on stderr" "" "$INV_ERR"
  # MUTATIONS: end a line comment at an LF only; end a string the same way.
  assert_each_mutation_changes_its_row "$tree" <<< '3001|s/^EOL = re\.compile\(.*$/EOL = re.compile(r"\\n|\\Z")/'
  inventory_of "$(mk_mutant 's/elif text\[i\] in "\\r\\n" and not multi:/elif text[i] == "\\n" and not multi:/')" "$tree"
  assert_eq "LF-only string mutation -> exit 2, so this case can fail" "2" "$INV_RC"
  assert_contains "LF-only string mutation -> stderr names the string" "$INV_ERR" "$dir/Bare.swift:1:"

  tree="$(mktmpd)"; mkdir -p "$tree/$dir"
  printf 'struct A {\r    static let issue = 1\r    @Test(.flaky(issue: Self.issue)) func underCR() {}\r}\r' \
    > "$tree/$dir/CR.swift"
  printf 'struct B {\r\n    static let issue = 1\r\n    @Test(.flaky(issue: Self.issue)) func underCRLF() {}\r\n}\r\n' \
    > "$tree/$dir/CRLF.swift"
  inventory_of "$SCRIPT" "$tree"
  assert_contains "a CR -> stderr counts it as a line break" "$INV_ERR" "$dir/CR.swift:3: cannot read"
  assert_contains "a CRLF -> stderr counts it as one" "$INV_ERR" "$dir/CRLF.swift:3: cannot read"
  # MUTATIONS: count LFs only; count a CRLF as two breaks.
  inventory_of "$(mk_mutant 's/^LINE_BREAK = re\.compile\(.*$/LINE_BREAK = re.compile(r"\\n")/')" "$tree"
  assert_contains "LF-only count mutation -> CR.swift's line is 1, so this case can fail" \
    "$INV_ERR" "$dir/CR.swift:1: cannot read"
  inventory_of "$(mk_mutant 's/^LINE_BREAK = re\.compile\(.*$/LINE_BREAK = re.compile(r"[\\r\\n]")/')" "$tree"
  assert_contains "CR-or-LF count mutation -> CRLF.swift's line is 5, so this case can fail" \
    "$INV_ERR" "$dir/CRLF.swift:5: cannot read"
}

# MUTATION shared by the cases below: read every `"""` as a multi-line opener.
readonly NO_ONE_LINE_RAW='s/^( *multi = text\.startswith\(.{5}, q\)) and not .*$/\1/'

test_inventory_reads_a_raw_string_of_quotes_as_one_line() {
  # `#"""` opens a one-line string when a `"` and its `#` follow later on its
  # line, as Swift reads it. Read as a multi-line opener, each of these runs
  # to the end of its file and hides the quarantine after it.
  local tree name
  tree="$(mktmpd)"
  swift_fixture "$tree" FourQuotes.swift <<'SWIFT'
@Test func a() { #expect(x == #""""#) }
@Test(.flaky(issue: 2501)) func b() {}
SWIFT
  swift_fixture "$tree" ThreeQuotes.swift <<'SWIFT'
@Test func a() { #expect(x == #"""#) }
@Test(.flaky(issue: 2502)) func b() {}
SWIFT
  swift_fixture "$tree" InAnInterpolation.swift <<'SWIFT'
@Test func a() { #expect(x == "\(f(#"""#))") }
@Test(.flaky(issue: 2503)) func b() {}
SWIFT
  inventory_of "$SCRIPT" "$tree"
  assert_eq "one-line raw strings of quotes -> exit 0" "0" "$INV_RC"
  assert_eq "one-line raw strings of quotes -> each trait on the test after it" \
    "$(rows_in Tests/AcmeTests/FourQuotes.swift 'b|2501'
       rows_in Tests/AcmeTests/InAnInterpolation.swift 'b|2503'
       rows_in Tests/AcmeTests/ThreeQuotes.swift 'b|2502')" "$INV_OUT"
  assert_eq "one-line raw strings of quotes -> nothing on stderr" "" "$INV_ERR"
  inventory_of "$(mk_mutant "$NO_ONE_LINE_RAW")" "$tree"
  assert_eq "multi-line mutation -> exit 2, so this case can fail" "2" "$INV_RC"
  for name in FourQuotes InAnInterpolation ThreeQuotes; do
    assert_contains "multi-line mutation -> stderr names $name.swift:1" "$INV_ERR" \
      "Tests/AcmeTests/$name.swift:1: the inventory reads this string as open"
  done

  # A misread that a later delimiter closes is silent, and moves the trait:
  # the raw block's `"""#` closes the string `#""""#` opened, and #2504 goes
  # to the `func` after both. A `"""` after `#`s and nothing more on its line
  # stays a multi-line opener, so the block's own trait makes no row.
  tree="$(mktmpd)"
  swift_fixture "$tree" Deprecated.swift <<'SWIFT'
@Test(.flaky(issue: 2504)) @available(*, deprecated, message: #""""#) func quoted() {}
let fixture = #"""
    @Test(.flaky(issue: 2505)) func inARawMultiLineString() {}
    """#
func later() {}
SWIFT
  inventory_of "$SCRIPT" "$tree"
  assert_eq "a one-line raw string in the attribute -> the trait on its own test" \
    "$(rows_in Tests/AcmeTests/Deprecated.swift 'quoted|2504')" "$INV_OUT"
  inventory_of "$(mk_mutant "$NO_ONE_LINE_RAW")" "$tree"
  assert_eq "multi-line mutation -> #2504 on the func after the raw block, so this case can fail" \
    "$(rows_in Tests/AcmeTests/Deprecated.swift 'later|2504')" "$INV_OUT"
  # MUTATION: read every `#"""` as a one-line opener.
  assert_each_mutation_changes_its_row "$tree" <<< '2505|s/and not \(hashes and/and not (hashes or/'
}

test_inventory_reports_a_literal_it_reads_to_the_end_of_a_file() {
  # A bare regex holding `"""` or `/*` opens, as the scan reads it, a string
  # or a block comment that nothing closes. Each gets a line on stderr naming
  # where it opens. A `.flaky(` after it may be a quarantine the rows leave
  # out, so the command fails; with none after it, the command succeeds.
  local tree
  tree="$(mktmpd)"
  swift_fixture "$tree" Hidden.swift <<'SWIFT'
struct Hidden {
    let delimiter = /"""/
    @Test(.flaky(issue: 2701)) func afterTheRegex() {}
}
SWIFT
  inventory_of "$SCRIPT" "$tree"
  assert_eq "a .flaky( after an open literal -> exit 2" "2" "$INV_RC"
  assert_eq "a .flaky( after an open literal -> one line, naming where it opens" \
    "nightly-quarantine-audit: inventory: Tests/AcmeTests/Hidden.swift:2: the inventory reads this string as open to the end of the file, so a .flaky( after it may be a quarantine it cannot see; if the file compiles, the fix is in the inventory's reader in scripts/nightly-quarantine-audit.sh" \
    "$INV_ERR"
  # MUTATIONS: succeed anyway; say nothing.
  inventory_of "$(mk_mutant 's/^    if hidden:$/    if False:/')" "$tree"
  assert_eq "succeed mutation -> exit 0, so this case can fail" "0" "$INV_RC"
  inventory_of "$(mk_mutant 's/^( *)if unclosed is not None:$/\1if False:/')" "$tree"
  assert_eq "quiet mutation -> nothing on stderr, so this case can fail" "" "$INV_ERR"

  tree="$(mktmpd)"
  swift_fixture "$tree" Benign.swift <<'SWIFT'
struct Benign {
    @Test(.flaky(issue: 2702)) func beforeTheRegex() {}
    let slashes = /\/*/
}
SWIFT
  inventory_of "$SCRIPT" "$tree"
  assert_eq "no .flaky( after an open literal -> exit 0" "0" "$INV_RC"
  assert_eq "no .flaky( after an open literal -> the rows before it" \
    "$(rows_in Tests/AcmeTests/Benign.swift 'beforeTheRegex|2702')" "$INV_OUT"
  assert_eq "no .flaky( after an open literal -> one line, naming where it opens" \
    "nightly-quarantine-audit: inventory: Tests/AcmeTests/Benign.swift:3: the inventory reads this block comment as open to the end of the file, and no .flaky( follows it" \
    "$INV_ERR"
  # MUTATIONS: look for a .flaky( anywhere in the file; say nothing.
  inventory_of "$(mk_mutant 's/FLAKY\.search\(text, start\)/FLAKY.search(text)/')" "$tree"
  assert_eq "whole-file mutation -> exit 2, so this case can fail" "2" "$INV_RC"
  inventory_of "$(mk_mutant 's/^( *)if unclosed is not None:$/\1if False:/')" "$tree"
  assert_eq "quiet mutation -> nothing on stderr, so this case can fail" "" "$INV_ERR"
}

test_inventory_marks_what_a_backtick_in_a_bare_regex_hides() {
  # A backtick in a bare regex pairs with the next backtick on its line, as
  # the scan reads it, so the name it opens swallows the attribute's `)`.
  # Every `.flaky(` from there to the end of the file gets a `?` row and a
  # line on stderr, and the command succeeds. This pins that behaviour, so a
  # change to it is a decision.
  local file=Tests/AcmeTests/BareTick.swift tree
  tree="$(mktmpd)"
  swift_fixture "$tree" BareTick.swift <<'SWIFT'
@Test(.flaky(issue: 2704), arguments: [/`/]) func `bare tick then name`(_ r: Regex<Substring>) {}
@Test(.flaky(issue: 2705)) func after() {}
SWIFT
  inventory_of "$SCRIPT" "$tree"
  assert_eq "a backtick in a bare regex -> exit 0" "0" "$INV_RC"
  assert_eq "a backtick in a bare regex -> ? for this test and every one after it" \
    "$(rows_in "$file" '?|2704' '?|2705')" "$INV_OUT"
  assert_eq "a backtick in a bare regex -> a line on stderr each" \
    "nightly-quarantine-audit: inventory: $file:1: cannot read the test function of this .flaky(, so its row says ?
nightly-quarantine-audit: inventory: $file:2: cannot read the test function of this .flaky(, so its row says ?" \
    "$INV_ERR"
  # MUTATION: count the parentheses in a backticked name; both rows read.
  # shellcheck disable=SC2016 # the backticks are Swift's, not substitutions
  inventory_of "$(mk_mutant 's/^(DELIMITER = re\.compile\(r.)`\[\^`\\r\\n\]\*`\|/\1/')" "$tree"
  # shellcheck disable=SC2016 # the backticks are Swift's, not substitutions
  assert_eq "name-as-delimiters mutation -> both rows read, so this case can fail" \
    "$(rows_in "$file" '`bare tick then name`|2704' 'after|2705')" "$INV_OUT"
}

test_inventory_reports_nothing_for_a_file_whose_literals_all_close() {
  local file=Tests/AcmeTests/Closed.swift tree
  tree="$(mktmpd)"
  swift_fixture "$tree" Closed.swift <<'SWIFT'
struct Closed {
    /* a /* nested */ block comment */
    let quote = #"""#
    let quotes = #""""#
    let doubled = ##"a "# inside"##
    let block = #"""
        raw "text" with \#(value) and "#
        """#
    let multi = """
        "\(label("x"))" and \"""
        """
    let interpolated = "\(f("a)")) // not a comment"
    let pattern = #/"[/*]"/#
    @Test(.flaky(issue: 2703)) func afterEveryLiteral() {}
}
SWIFT
  printf '// a line comment that ends the file with no line break' >> "$tree/$file"
  inventory_of "$SCRIPT" "$tree"
  assert_eq "every literal closed -> exit 0" "0" "$INV_RC"
  assert_eq "every literal closed -> the trait after them" \
    "$(rows_in "$file" 'afterEveryLiteral|2703')" "$INV_OUT"
  assert_eq "every literal closed -> nothing on stderr" "" "$INV_ERR"
  # MUTATION: read a line comment that the end of the file ends as open.
  inventory_of "$(mk_mutant 's/^( *i = )EOL\.search\(text, start\)\.start\(\)$/\1text.find("\\n", start)/')" "$tree"
  assert_contains "open-comment mutation -> a line on stderr, so this case can fail" "$INV_ERR" "$file:16:"
}

test_inventory_mutation_helper_fails_a_mutant_that_crashes() {
  # A mutant that crashes writes no rows, so it changes every row. The
  # helper must fail it on its exit status, not count it as a proof. It runs
  # in a subshell here, so the failure it reports stays out of this run's.
  local crash='s/^main\(sys\.argv\[1\]\)$/main(sys.argv[9])/' tree verdict
  tree="$(mktmpd)"
  swift_fixture "$tree" Case.swift <<< '@Test(.flaky(issue: 2801)) func t() {}'
  verdict="$(assert_each_mutation_changes_its_row "$tree" <<< "2801|$crash")"
  assert_contains "a crashing mutant changes the row" "$verdict" "ok   - mutation [$crash] -> changes #2801's row"
  assert_contains "a crashing mutant -> the helper fails it on its exit status" "$verdict" \
    "FAIL - mutation [$crash] -> the mutant runs"
}

test_inventory_marks_what_it_cannot_attach() {
  # Each `.flaky(` gets a row with `?` where the scan cannot say, and a line
  # on stderr naming its place: an issue given by a constant or a hex
  # literal, a trait stored or made outside a `@Test(` attribute, an attribute
  # whose declaration is lost before a `func`, and one with no `func` after.
  local file=Tests/AcmeTests/Unattached.swift tree
  tree="$(mktmpd)"
  swift_fixture "$tree" Unattached.swift <<'SWIFT'
struct Unattached {
    static let issue = 1201
    @Test(.flaky(issue: Self.issue)) func underAConstant() {}
    @Test(.flaky(issue: 0x4B1)) func underAHexLiteral() {}
    static let stored = Trait.flaky(issue: 2201)
    static func quarantine(_ n: Int) -> FlakyTrait { .flaky(issue: n) }
    @Test(.flaky(issue: 2202))
    var notATest: Int { 0 }
}

struct Later {
    func later() {}
    @Test(.flaky(issue: 2203))
}
SWIFT
  inventory_of "$SCRIPT" "$tree"
  assert_eq "what cannot be attached -> exit 0" "0" "$INV_RC"
  assert_eq "what cannot be attached -> a row each, ? where it cannot say" \
    "$(rows_in "$file" 'underAConstant|?' 'underAHexLiteral|?' '?|2201' '?|?' '?|2202' '?|2203')" "$INV_OUT"
  local line
  for line in 3 4 5 6 7 13; do
    assert_contains "what cannot be attached -> stderr names line $line" "$INV_ERR" "$file:$line: cannot read the"
  done
  # MUTATIONS: drop such a row silently, as a reader that requires both does;
  # attach a trait to a `func` past its lost declaration; say nothing.
  inventory_of "$(mk_mutant 's/^( *)rows\.append\(/\1if func != "?": rows.append(/')" "$tree"
  assert_eq "drop-unknown-function mutation -> rows lost, so this case can fail" \
    "$(rows_in "$file" 'underAConstant|?' 'underAHexLiteral|?')" "$INV_OUT"
  inventory_of "$(mk_mutant 's/^( *)rows\.append\(/\1if number != "?": rows.append(/')" "$tree"
  assert_eq "drop-unknown-issue mutation -> the mutant runs" "0" "$INV_RC"
  assert_lacks "drop-unknown-issue mutation -> the constant's row lost, so this case can fail" "$INV_OUT" \
    "$(rows_in "$file" 'underAConstant|?')"
  inventory_of "$(mk_mutant 's/elif ch in "\{\};" and depth <= 0:/elif False:/')" "$tree"
  assert_contains "no-guard mutation -> #2202 on the next struct's func, so this case can fail" "$INV_OUT" \
    "$(rows_in "$file" 'later|2202')"
  inventory_of "$(mk_mutant 's/^( *)if unread:$/\1if False:/')" "$tree"
  assert_eq "quiet mutation -> nothing on stderr, so this case can fail" "" "$INV_ERR"
}

test_inventory_fails_when_it_cannot_read_the_tree() {
  # Every caller stops on a failed inventory; a partial one would answer
  # "not quarantined" for a test it never read.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  local swallow='s/^( *)sys\.exit\(f"nightly-quarantine-audit: inventory: \{error\}"\)$/\1pass/' tree
  tree="$(mktmpd)"
  inventory_of "$SCRIPT" "$tree"
  assert_eq "no Tests/ -> exit 2" "2" "$INV_RC"
  assert_contains "no Tests/ -> its error on stderr" "$INV_ERR" "Tests"
  inventory_of "$(mk_mutant 's/os\.walk\(tests, onerror=fail\)/os.walk(tests)/')" "$tree"
  assert_eq "no-onerror mutation: no Tests/ -> exit 0, so this case can fail" "0" "$INV_RC"
  inventory_of "$(mk_mutant "$swallow")" "$tree"
  assert_eq "swallow mutation: no Tests/ -> exit 0, so this case can fail" "0" "$INV_RC"
  # A symbolic link is skipped, not followed, whether or not it resolves.
  local isfile='s/not stat\.S_ISREG\(os\.lstat\(full\)\.st_mode\)/not os.path.isfile(full)/'
  tree="$(mktmpd)"
  swift_fixture "$tree" Case.swift <<'SWIFT'
@Test(.flaky(issue: 1201)) func t() {}
SWIFT
  mv "$tree/Tests/AcmeTests/Case.swift" "$tree/Case.swift"
  ln -s ../../Case.swift "$tree/Tests/AcmeTests/Link.swift"
  ln -s ../../Missing.swift "$tree/Tests/AcmeTests/Dangling.swift"
  inventory_of "$SCRIPT" "$tree"
  assert_eq "symbolic links -> exit 0" "0" "$INV_RC"
  assert_eq "symbolic links -> no row" "" "$INV_OUT"
  inventory_of "$(mk_mutant "$isfile")" "$tree"
  assert_eq "isfile mutation: a link -> followed, so this case can fail" \
    "$(rows_in Tests/AcmeTests/Link.swift 't|1201')" "$INV_OUT"
  if [[ "$(id -u)" -eq 0 ]]; then
    echo "skip - unreadable file and directory: root reads them anyway"
    return
  fi
  tree="$(mktmpd)"
  swift_fixture "$tree" Case.swift <<'SWIFT'
@Test(.flaky(issue: 1201)) func t() {}
SWIFT
  chmod 000 "$tree/Tests/AcmeTests/Case.swift"
  inventory_of "$SCRIPT" "$tree"
  assert_eq "an unreadable file -> exit 2" "2" "$INV_RC"
  assert_contains "an unreadable file -> its error on stderr" "$INV_ERR" "Case.swift"
  inventory_of "$(mk_mutant "$swallow")" "$tree"
  assert_eq "swallow mutation: an unreadable file -> exit 0, so this case can fail" "0" "$INV_RC"
  chmod 644 "$tree/Tests/AcmeTests/Case.swift"
  # A directory it can list but not search: the walk names the file, and
  # looking the file up fails.
  chmod 400 "$tree/Tests/AcmeTests"
  inventory_of "$SCRIPT" "$tree"
  assert_eq "a file it cannot look up -> exit 2" "2" "$INV_RC"
  assert_contains "a file it cannot look up -> its error on stderr" "$INV_ERR" "Case.swift"
  inventory_of "$(mk_mutant "$isfile")" "$tree"
  assert_eq "isfile mutation: a file it cannot look up -> exit 0, so this case can fail" "0" "$INV_RC"
  chmod 755 "$tree/Tests/AcmeTests"
}

# Copies each Swift file under $1/Tests into $2/tree, planting
# `.flaky(issue: N)`, N unique, in the last `@Test` whose function a line rule
# names: a line that opens with `@Test` and holds `func NAME(`, or one that
# opens with `@Test` above a line that opens with `func NAME(`. The rule skips
# a candidate with a `"` or `//` before its `func`, and one inside a `/* */` or
# `"""` region. It finds those by counting `/*` and `*/` on each line, and by
# taking a line that ends with `"""` after any number of `#`s to open a string
# that only a line starting with `"""` and the same `#`s closes. A file gets no
# trait when its regions do not pair up, or when the rule cannot be sure of
# them: a line with `//` that opens a string, a string opened in an
# interpolation, a closer that opens another string, a multi-line `#/` regex.
# Its job is to be right whenever it plants, not to plant everywhere. Writes
# one row per planted trait to $2/planted.tsv: file, function, issue, line.
# It shares nothing with the inventory's reader. $3, if given, is a sed
# program run over the planter's source first, for a mutation proof.
plant_every_test_file() {
  sed -E "${3-}" <<'PY' | python3 -I - "$1" "$2"
import os, re, sys

source, work = sys.argv[1], sys.argv[2]
ATTRIBUTE = re.compile(r'\s*@Test\b')
FUNC = re.compile(r'\bfunc\s+(`[^`]+`|[A-Za-z_]\w*)\s*[(<]')
QUOTES = '"""'
OPENER = re.compile(r'(#*)"""$')
REGEX_OPENER = re.compile(r'#+/$')


def last_test(lines):
    last, depth, closer = None, 0, None
    for k, line in enumerate(lines):
        end = line.rstrip()
        if closer:
            rest = line.lstrip()
            if rest.startswith(closer) and not rest[len(closer):].startswith("#"):
                if OPENER.search(end) and line.strip() != closer:
                    return None  # a closer that opens another string
                closer = None
            elif end.endswith(QUOTES) and "\\" + closer[3:] + "(" in line:
                return None  # a string opened in an interpolation
            continue
        if REGEX_OPENER.search(end):
            return None  # a multi-line regex
        if depth == 0 and ATTRIBUTE.match(line) and not any(s in line for s in ("/*", "*/", QUOTES)):
            func = FUNC.search(line)
            before = line[:func.start()] if func else ""
            if func is None and k + 1 < len(lines):
                func = FUNC.match(lines[k + 1].lstrip())
            if func and '"' not in before and "//" not in before:
                last = k, func.group(1)
        depth += line.count("/*") - line.count("*/")
        if depth < 0:
            return None
        opener = OPENER.search(end)
        if opener and depth:
            return None  # comment text, or a string after a `/*` in text
        if opener and "//" in line:
            return None  # the quotes may be in a comment
        if opener:
            closer = QUOTES + opener.group(1)
    return None if depth or closer else last


issue, rows = 900000, []
for directory, subdirectories, files in os.walk(os.path.join(source, "Tests")):
    subdirectories.sort()
    for name in sorted(files):
        path = os.path.join(directory, name)
        if not name.endswith(".swift") or os.path.islink(path) or not os.path.isfile(path):
            continue
        relative = os.path.relpath(path, source)
        with open(path, "rb") as f:
            lines = f.read().decode("utf-8", "surrogateescape").split("\n")
        last = last_test(lines)
        if last:
            k, func = last
            issue += 1
            at = lines[k].index("@Test") + len("@Test")
            trait = ".flaky(issue: %d)" % issue
            if lines[k].startswith("(", at):
                lines[k] = lines[k][:at + 1] + trait + ", " + lines[k][at + 1:]
            else:
                lines[k] = lines[k][:at] + "(" + trait + ")" + lines[k][at:]
            if func.startswith("`") and re.match(r'[A-Za-z_]\w*\Z', func[1:-1]):
                func = func[1:-1]
            rows.append("%s\t%s\t%d\t%d\n" % (relative, func, issue, k + 1))
        os.makedirs(os.path.join(work, "tree", os.path.dirname(relative)), exist_ok=True)
        with open(os.path.join(work, "tree", relative), "wb") as f:
            f.write("\n".join(lines).encode("utf-8", "surrogateescape"))
with open(os.path.join(work, "planted.tsv"), "wb") as f:
    f.write("".join(rows).encode("utf-8", "surrogateescape"))
PY
}

# Runs `inventory` from $1 over the planted tree in $2 and prints what it gets
# wrong. When the inventory fails, that is its stderr and what the failure
# means. Otherwise its rows must be the unplanted tree's ($2/own.tsv) and one
# for each planted trait, each as many times as those give it: it is each
# planted trait it does not find on its own test, each of the unplanted
# tree's rows it loses, each row neither accounts for, and each stderr line
# the unplanted tree ($2/own.err) does not give. Sets INV_OUT, INV_ERR and
# INV_RC as `inventory_of` does.
misreads_of() {
  inventory_of "$1" "$2/tree"
  if [[ "$INV_RC" -ne 0 ]]; then
    printf '%s\n' "$INV_ERR" "The inventory exits $INV_RC: its reader cannot read a test file to its end, and says where above. Nothing is lost silently, but a quarantine added after that line stops the flake tools, which treat a failed inventory as fatal, until the inventory's reader in scripts/nightly-quarantine-audit.sh is taught the form."
    return
  fi
  local why="the inventory's reader in scripts/nightly-quarantine-audit.sh misreads this file, or this check's line rule (plant_every_test_file in scripts/nightly-quarantine-audit.test.sh) took a line that is not a test. If the line is a test, teach the reader the form that hides it; if it is not, teach the line rule to skip it."
  printf '%s\n' "$INV_OUT" > "$2/rows.tsv"
  printf '%s\n' "$INV_ERR" > "$2/err.txt"
  {
    awk -F'\t' -v why="$why" '
      FILENAME == ARGV[1] { k = $1 FS $2 FS $3; want[k]++; at[k] = $1 ":" $4 ": #" $3 ", planted on " $2 ", is not on it in the rows: "; next }
      $0 == "" { next }
      FILENAME == ARGV[2] { want[$0]++; next }
      { got[$0]++ }
      END {
        for (k in want) if (got[k] < want[k]) {
          split(k, f, FS)
          if (k in at) print at[k] why
          else print f[1] ": the unplanted tree gives the row " f[2] " #" f[3] ", and the planted tree loses it: " why
        }
        for (k in got) if (got[k] > want[k]) { split(k, f, FS); print f[1] ": a row the planting does not account for, " f[2] " #" f[3] ": " why }
      }
    ' "$2/planted.tsv" "$2/own.tsv" "$2/rows.tsv"
    awk -v why="$why" '
      FILENAME == ARGV[1] { own[$0]; next }
      $0 != "" && !($0 in own) { print "a line on stderr the unplanted tree does not give: " $0 ": " why }
    ' "$2/own.err" "$2/err.txt"
  } | sort
}

# Plants a trait in every test file under $1 (the repository, or a fixture
# tree) and prints what the inventory from $2 gets wrong, as `misreads_of`
# does, in work dir $3. Sets PLANTED to the number of traits planted.
PLANTED=0
planted_misreads() {
  plant_every_test_file "$1" "$3" || return
  PLANTED="$(wc -l < "$3/planted.tsv" | tr -d ' ')"
  inventory_of "$SCRIPT" "$1"
  printf '%s\n' "$INV_OUT" > "$3/own.tsv"
  printf '%s\n' "$INV_ERR" > "$3/own.err"
  misreads_of "$2" "$3"
}

test_inventory_finds_a_quarantine_planted_in_every_test_file() {
  # A misread hides every quarantine after it in its file, so each test file
  # gets one on the last test a line rule can name, and each must come back
  # on its own test, with no other row and no stderr line that the unplanted
  # tree does not give.
  local d; d="$(mktmpd)"
  planted_misreads "$HERE/.." "$SCRIPT" "$d" > "$d/report"
  assert_eq "planting -> exit 0" "0" "$?"
  assert_eq "planted tree -> all $PLANTED planted traits on their own tests, and nothing else" \
    "" "$(cat "$d/report")"
  # MUTATION: read every `"""` as a multi-line opener. The `#""""#` in
  # SQLMigrationLoaderTests.swift then reads as open to the end of that file.
  misreads_of "$(mk_mutant "$NO_ONE_LINE_RAW")" "$d" > "$d/report"
  assert_eq "multi-line mutation -> exit 2, so this case can fail" "2" "$INV_RC"
  assert_contains "multi-line mutation -> the report names the file the reader cannot read" \
    "$(cat "$d/report")" "Tests/TBDDaemonTests/SQLMigrationLoaderTests.swift:"
  assert_contains "multi-line mutation -> the report says what the failure means" \
    "$(cat "$d/report")" "Nothing is lost silently"
  assert_lacks "multi-line mutation -> the report lists no planted trait" \
    "$(cat "$d/report")" "planted on"
}

test_inventory_planting_skips_lines_that_are_not_tests() {
  # A file the inventory reads right must not fail the planted-tree case:
  # the line rule skips a `func` in a display name or a trailing comment, a
  # test in a block comment or in a `"""` string, and the unplanted tree's
  # own stderr line is not a misread.
  local root d
  root="$(mktmpd)"; d="$(mktmpd)"
  swift_fixture "$root" BlockCommentedLast.swift <<'SWIFT'
struct BlockCommentedLast {
    @Test func stillRuns() {}
    /*
    @Test func disabledUntilFix() {}
    */
}
SWIFT
  swift_fixture "$root" DisplayNameWithFunc.swift <<'SWIFT'
struct DisplayNameWithFunc {
    @Test("func parse(_:) rejects empty input")
    func rejectsEmpty() {}
}
SWIFT
  swift_fixture "$root" TrailingCommentFunc.swift <<'SWIFT'
struct TrailingCommentFunc {
    @Test(.serialized) // renamed from func oldName()
    func newName() {}
}
SWIFT
  swift_fixture "$root" SourceFixture.swift <<'SWIFT'
struct SourceFixture {
    @Test func scansSource() { #expect(Self.source.contains("@Test")) }
    static let source = """
        @Test func fixture() {}
        """
}
SWIFT
  swift_fixture "$root" ConstantIssue.swift <<'SWIFT'
struct ConstantIssue {
    static let issue = 1234
    @Test(.flaky(issue: Self.issue)) func quarantinedUnderAConstant() {}
    @Test func other() {}
}
SWIFT
  # A raw string's own `"""` lines do not close it; only `"""#` does.
  swift_fixture "$root" RawFixtureNestedString.swift <<'SWIFT'
struct RawFixtureNestedString {
    @Test func scansSource() { #expect(Self.source.contains("inner")) }
    static let source = #"""
        let message = """
            hello
            """
        @Test func inner() {}
        """#
}
SWIFT
  # Regions the rule cannot be sure of, so the file gets no trait: quotes
  # that may be in a comment, a string opened in an interpolation or after a
  # `/*` in text, a multi-line regex.
  swift_fixture "$root" CommentThenRawFixture.swift <<'SWIFT'
struct CommentThenRawFixture {
    @Test func outer() {}
    // a multi-line string opens with """
    static let source = #"""
        let message = """
            hello
            """
        @Test func afterTheComment() {}
        """#
}
SWIFT
  swift_fixture "$root" StringInAnInterpolation.swift <<'SWIFT'
struct StringInAnInterpolation {
    @Test func outer() {}
    static let text = """
        \(Self.items.map { """
            - \($0)
            """ }.joined())
        @Test func inTheText() {}
        """
    static let other = """
        x
        """
}
SWIFT
  swift_fixture "$root" GlobThenFixture.swift <<'SWIFT'
struct GlobThenFixture {
    @Test func outer() {}
    static let glob = "Sources/*.swift"
    static let source = """
        */
        @Test func afterTheGlob() {}
        """
    static let other = """
        x
        """
}
SWIFT
  swift_fixture "$root" MultiLineRegex.swift <<'SWIFT'
struct MultiLineRegex {
    @Test func matches() {}
    static let pattern = #/
        @Test func notATest(.*)
        /#
}
SWIFT
  # A one-line regex is one the rule can classify: its file gets a trait.
  swift_fixture "$root" OneLineRegex.swift <<'SWIFT'
struct OneLineRegex {
    static let pattern = #/@Test func notATest\(\)/#
    @Test func matches() {}
}
SWIFT
  planted_misreads "$root" "$SCRIPT" "$d" > "$d/report"
  assert_eq "fixtures -> the inventory reads each, so nothing to report" "" "$(cat "$d/report")"
  assert_eq "fixtures -> a trait on each test the line rule can name for certain" \
    "$(printf 'Tests/AcmeTests/BlockCommentedLast.swift\tstillRuns\t900001\t2
Tests/AcmeTests/ConstantIssue.swift\tother\t900002\t4
Tests/AcmeTests/OneLineRegex.swift\tmatches\t900003\t3
Tests/AcmeTests/RawFixtureNestedString.swift\tscansSource\t900004\t2
Tests/AcmeTests/SourceFixture.swift\tscansSource\t900005\t2')" "$(cat "$d/planted.tsv")"
  # MUTATIONS of the line rule, one per region it reads: each plants a trait
  # in text, which the inventory rightly does not find. The first closes a
  # raw string at any `"""`.
  local w file func mutation
  while IFS='|' read -r file func mutation; do
    w="$(mktmpd)"
    plant_every_test_file "$root" "$w" "$mutation"
    assert_contains "line-rule mutation [$mutation] -> a trait on $func, so this case can fail" \
      "$(cat "$w/planted.tsv")" "$(printf 'Tests/AcmeTests/%s\t%s\t' "$file" "$func")"
  done <<'MUTATIONS'
RawFixtureNestedString.swift|inner|s/closer = QUOTES \+ opener\.group\(1\)/closer = QUOTES/
CommentThenRawFixture.swift|afterTheComment|s/if opener and "\/\/" in line:/if False:/
StringInAnInterpolation.swift|inTheText|s/elif end\.endswith\(QUOTES\) and .*:$/elif False:/
GlobThenFixture.swift|afterTheGlob|s/return None  # comment text/opener = None  # comment text/
MultiLineRegex.swift|notATest|s/if REGEX_OPENER\.search\(end\):/if False:/
MUTATIONS
  # The unplanted tree's stderr is what the planted tree's is held to: held
  # to empty, the constant's line reads as a misread.
  : > "$d/own.err"
  misreads_of "$SCRIPT" "$d" > "$d/report"
  assert_contains "empty-baseline variant -> the constant's stderr line reported, so this case can fail" \
    "$(cat "$d/report")" "a line on stderr the unplanted tree does not give"
}

test_inventory_planting_keeps_the_tree_s_own_rows() {
  # Planted on a test that already carries a quarantine, the trait goes
  # first in its attribute; the tree's own row must still be read.
  local root d file=Tests/AcmeTests/AlreadyQuarantined.swift
  root="$(mktmpd)"; d="$(mktmpd)"
  swift_fixture "$root" AlreadyQuarantined.swift <<'SWIFT'
struct AlreadyQuarantined {
    @Test(.flaky(issue: 1234)) func retried() {}
}
SWIFT
  planted_misreads "$root" "$SCRIPT" "$d" > "$d/report"
  assert_eq "a quarantined last test -> a trait planted on it" \
    "$(printf '%s\tretried\t900001\t2' "$file")" "$(cat "$d/planted.tsv")"
  assert_eq "a quarantined last test -> both traits read, so nothing to report" "" "$(cat "$d/report")"
  # MUTATION: keep only each test's first row in a file, as a reader that
  # reads only the first trait of an attribute does.
  # shellcheck disable=SC2016 # the sed expression must reach sed unexpanded
  local first='s/^( *)rows \+= file_rows$/\1rows += [r for k, r in enumerate(file_rows) if r.split(chr(9))[1] not in [s.split(chr(9))[1] for s in file_rows[:k]]]/'
  misreads_of "$(mk_mutant "$first")" "$d" > "$d/report"
  assert_eq "first-trait mutation -> the mutant runs" "0" "$INV_RC"
  assert_contains "first-trait mutation -> the tree's own row reported lost, so this case can fail" \
    "$(cat "$d/report")" "$file: the unplanted tree gives the row retried #1234, and the planted tree loses it: "
  assert_eq "first-trait mutation -> and nothing else" "1" "$(wc -l < "$d/report" | tr -d ' ')"
}

# ---------------------------------------------------------------------------

test_workflow_grants_actions_read_because_this_script_reads_the_actions_api() {
  # Declaring a `permissions:` block sets every scope NOT listed to `none`, so
  # omitting `actions: read` does not fall back to a default — it revokes it.
  # `fetch()` reads the Actions API four ways: the run list, a run's artifact
  # list, the artifact zip and a run's jobs. Without the scope every one of
  # them 403s, and the first, the run list, makes the audit die without ever
  # auditing anything.
  #
  # DERIVED rather than hardcoded: the requirement is asserted only if this
  # script actually still calls the Actions API, so the check tracks the code
  # instead of restating a fact about it. It also fires the other way — add an
  # Actions-API call to a workflow that lacks the scope and this goes red.
  #
  # This is here because my own end-to-end verification could not have caught it:
  # I ran `fetch` under my personal `gh` auth, which has scopes the constrained
  # workflow token does not.
  local wf="$HERE/../.github/workflows/nightly.yml"
  local uses_actions_api=0
  grep -qE "gh run list|actions/runs/|actions/artifacts/|run list --repo" "$SCRIPT" && uses_actions_api=1
  assert_eq "the audit still reads the Actions API (premise of this check)" "1" "$uses_actions_api"
  if [[ "$uses_actions_api" -eq 1 ]]; then
    assert_eq "so nightly.yml must grant actions: read" "1" \
      "$(grep -cE '^[[:space:]]*actions:[[:space:]]*read' "$wf")"
  fi
}

for t in $(declare -F | awk '{print $3}' | grep '^test_' | sort); do
  echo "== $t"
  "$t"
done
if [[ $FAIL -eq 0 ]]; then echo "ALL PASS"; else echo "FAILURES"; fi
exit $FAIL
