# Lint off the macOS runner

The required `Lint` check comes from one workflow, `.github/workflows/lint.yml`. That workflow has three parts and a judge:
- A Linux job runs every Lint step that behaves the same on Linux.
- A macOS job runs the self-tests that need macOS, only when a pull request changes what they test.
- A gate decides whether the macOS job runs.
- One always-running job named `Lint` reads all three results.

Most pull requests then need one macOS runner instead of two.

## User story

As a contributor waiting on CI while GitHub's macOS capacity is short, I want a pull request to need a macOS runner for Lint only when it changes what Lint's macOS-only self-tests cover, so that most pull requests wait for one macOS runner instead of two.

## Problem

- **macOS runners are scarce.** Since 2026-11-30, 89 of 430 `macos-26` jobs in this repository got no runner. GitHub cancelled each one after about 15 minutes, with zero steps run. In the nine days before, 1 of 370 did. GitHub allows five concurrent macOS jobs per account. A job that gets no runner fails its check, so the author re-runs it and waits again.
- **A pull request run needs two macOS jobs.** `test.yml` runs `Lint` on `macos-26` for every pull request. Its `test` job runs the Swift suite on `macos-26` whenever the Swift suite gate ([`2026-10-25-skip-swift-suite-for-non-code-prs-design.md`](2026-10-25-skip-swift-suite-for-non-code-prs-design.md)) says so. Replaying that gate over the 140 most recent merged pull requests (#1444–#1634) shows 132 of them needed both jobs.
- **Three macOS self-tests take most of Lint's time.** Over the 45 successful Lint jobs between 2026-12-08 and 2026-12-11, the job's median was 679 s. SwiftLint took 23 s of that. These three harnesses took most of the rest:
  - the installer harnesses, 416 s;
  - the stall watchdog's harness, 89 s;
  - the test fence's harness, 72 s.

  They test the build, install and test tooling. A pull request that touches none of that tooling cannot change their result.

### What runs on Linux

A trial on a throwaway branch ran every Lint step on `ubuntu-latest` (Ubuntu 26.04.1), against `main` at `f5ac31b1a`:
- Each step ran with `continue-on-error`, with its own log and timing.
- Runs 49022116590, 49022975968, 49024057455 and 49024471010.
- The macOS column is the 45-job median above.
- The four installer harnesses share one step. Their individual macOS times come from job 150208850471 of run 48848877833.

| Step | macOS s | Linux result | Linux s | Placement |
|---|---|---|---|---|
| checkout, full history | 8 | pass | 5–9 | both jobs |
| install SwiftLint | 7 | image pull instead | 6–8 | Linux |
| SwiftLint `--strict` | 23 | pass, 0 in 2425 files | 13–19 | Linux |
| Rust archive stamp | 0 | pass | 0–1 | Linux |
| `lint-migrations.py` | 1 | pass | 0 | Linux |
| migration-lint harness | 14 | 105 pass, 4 fail | 4 | Linux, fixed |
| test fence harness | 72 | 294 pass, 238–249 fail | 142–151 | macOS |
| reclaim-build harness | 7, with sweep | 124 pass, 41 fail | 2–3 | macOS |
| sweep-scratchpads harness | with reclaim | 25 pass, 1 fail | 1 | Linux, fixed |
| restart-environment-lib harness | 0.2 | 3 pass, 3 fail | 1 | macOS |
| restart-bundle-lib harness | 48 | 443 pass, 97 fail | 94 | macOS |
| update harness | 243 | 671 pass, 370 fail | 93–106 | macOS |
| restart-build-lib harness | 33 | 156 pass, 4 fail | 67 | macOS |
| flake-bash32 harness | 5 | refuses bash 5 | 0 | macOS |
| daemon layer check | 4 | pass under 3.9 | 1–2 | Linux, 3.9 |
| SwiftTerm check | 1 | pass | 0 | Linux |
| leftover-tmux-probe check | 12 | pass under 3.9 | 5–8 | Linux, 3.9 |
| Swift suite gate harness | 9 | 139 pass | 3–4 | both jobs |
| stall watchdog harness | 89 | 17 pass, 33–43 fail | 50 | macOS |

The first cause of each failure, and why each step lands where it does:
- **Test fence** – `scripts/test.sh` reads BSD `stat -f '%u'` (line 350), `stat -f '%Lp'` (line 1333) and `ps -o lstart=` (line 477). The harness tests that macOS-only wrapper, so it is macOS by nature.
- **reclaim-build** – `scripts/reclaim-build.sh` reads BSD `stat -f '%m'` (lines 121, 129, 173). The harness is macOS by nature.
- **Installers** – the scripts under test call `plutil`, which Linux lacks, and `cp -c`, the APFS clone flag. Four restart-build-lib cases walk the process tree with `ps -Ao pid=,ppid=,comm=`, whose `comm` differs on Linux. All four harnesses are macOS by nature.
- **Stall watchdog** – `scripts/ci/watched-test-pass.sh` passes BSD `script(1)` arguments, and Linux has no `sample`. It is macOS by nature.
- **flake-bash32** – it needs a bash 3.2 and refuses any other bash under `$CI`. It stays on Apple's `/bin/bash`; see "Rejected alternatives".
- **Migration-lint harness** – it uses BSD `sed -i ''`, and GNU sed reads `''` as its script. A one-line fix passes 109 of 109.
- **Sweep-scratchpads harness** – it uses BSD `date -r <epoch>` at line 85. A one-line fix passes 26 of 26.
- **The two 3.9 checks** – `/usr/bin/python3` on the Linux runner is 3.14. The checks pass under it, but they exist partly to hold the code to Python 3.9, so they need a pinned 3.9.

## Decision

Lint leaves `test.yml` and becomes its own workflow, `.github/workflows/lint.yml`, with four jobs:
- **`changes`, named `Lint gate`** – on Linux. It decides whether the macOS job can say anything about this run's changes.
- **`lint-linux`, named `Lint on Linux`** – on Linux, never skipped. It runs SwiftLint and every portable check and harness.
- **`lint-macos`, named `Lint macOS self-tests`** – on `macos-26`. It runs the self-tests that need macOS, and is skipped only on the gate's explicit `false`.
- **`lint`, named `Lint`** – on Linux, always run. It judges the other three, and it is the only job in `.github/workflows/` that carries the name branch protection requires.

The `lint` job in `test.yml` is deleted in the same change, so at every commit exactly one job produces the `Lint` check.

## Design

### The workflow

- **Triggers** – `pull_request` with no branch filter, `push` to `main`, a daily `schedule` at 09:30 UTC, and `workflow_dispatch`.
  - No branch filter means a stacked pull request, whose base is another pull request's branch, gets its own Lint run, as the `Phone` workflow already does.
  - There is no `paths:` or `paths-ignore:` filter. A workflow that a path filter keeps from starting never reports, and a required `Lint` that never reports stays pending. The `changes` job is the path filter, and it fails closed.
- **Concurrency** – `group: lint-${{ github.event.pull_request.number || github.ref }}` with `cancel-in-progress: ${{ github.event_name == 'pull_request' }}`, copied from `phone.yml`. Only a pull request's newer push cancels its older run, so a cancelled run never puts a red `Lint` on a commit of `main`.
- **Name** – the workflow is named `Lint`. That is neither `Test` nor `Nightly`, the two names the flake fixer's `workflow_run` trigger listens for.
- **Timeouts** – every job carries a job-level `timeout-minutes`, as in `test.yml`.

### `changes` – the Lint gate

It runs on `ubuntu-latest` with `timeout-minutes: 5`:
- It checks out with `fetch-depth: 0`, so `origin/<base>` and a merge base exist.
- A step with `id: decide` runs `bash scripts/ci/lint-macos-needed.sh`.
- The job's output `macos` is taken from that step.

### `lint-linux` – Lint on Linux

It runs on `ubuntu-latest` with no `if:`, for every event. Every step after the checkout carries `if: ${{ !cancelled() }}`, so one red check never costs another its verdict. The steps:
- **Checkout with `fetch-depth: 0`** – the migration lint's history check needs `git merge-base origin/main HEAD`.
- **Python 3.9** – installed with `uv` at a pinned version (see "Python 3.9").
- **SwiftLint** – `docker run --rm -v "$PWD:$PWD" -w "$PWD" "$SWIFTLINT_IMAGE" --strict`. The workflow-level `SWIFTLINT_IMAGE` names the image by tag and digest (see "SwiftLint on Linux"), and the canary reads the same variable.
- **The SwiftLint canary** – `bash scripts/check-swiftlint-rules-fire.sh`, which fails unless every custom rule fires on a fixture tree.
- **The Rust archive stamp check** – unchanged.
- **`python3 scripts/lint-migrations.py`** – under the runner's `python3`, as on macOS.
- **`bash scripts/lint-migrations.test.sh`** and **`bash scripts/sweep-scratchpads.test.sh`** – with their fixes (see "The two harness fixes").
- **The daemon layer check and the leftover-tmux-probe check** – under the pinned 3.9.
- **`bash scripts/check-swiftterm-gone.sh`** – unchanged.
- **`bash scripts/ci/swift-suite-needed.test.sh`** – under the runner's bash. This harness holds the Swift suite gate's drift check, and a drift check must judge every pull request.
- **`bash scripts/ci/lint-macos-needed.test.sh`** – under the runner's bash, for the same reason: it holds the Lint gate's drift check.

The trial ran these steps in one job, without the canary and the Lint gate's harness, which it did not have. They took about a minute (run 49024471010).

### `lint-macos` – Lint macOS self-tests

The job's settings:

```yaml
lint-macos:
  name: Lint macOS self-tests
  needs: changes
  if: ${{ !cancelled() && needs.changes.outputs.macos != 'false' }}
  runs-on: macos-26
  timeout-minutes: 20
```

It checks out with `fetch-depth: 0`, the full clone these harnesses are written against. It has no SwiftLint install.

It has one step per harness, so a red check names the harness that failed. Each step carries `if: ${{ !cancelled() }}`. Each harness keeps its shell, and the three bash 3.2 checks run under `/bin/bash`, which on macOS is Apple's bash 3.2:
- `bash scripts/test.test.sh` – the test fence.
- `bash scripts/reclaim-build.test.sh`.
- `bash scripts/restart-environment-lib.test.sh` and `bash scripts/restart-bundle-lib.test.sh`.
- `/bin/bash scripts/update.test.sh` and `/bin/bash scripts/restart-build-lib.test.sh`.
- `/bin/bash scripts/flake-bash32.test.sh`.
- `/bin/bash scripts/ci/swift-suite-needed.test.sh` – the bash 3.2 run of the Swift suite gate's harness. That gate must stay runnable by hand on a Mac, where it is replayed over merged pull requests' file lists.
- `/bin/bash scripts/ci/lint-macos-needed.test.sh` – the same proof for the Lint gate.
- `/bin/bash scripts/ci/watched-test-pass.test.sh` – the stall watchdog, last. Its 90 s are mostly deliberate waiting, so every cheaper verdict reports before it starts.

Expect about ten minutes of macOS time, spent only on the pull requests that need it.

### `lint` – the verdict, named `Lint`

```yaml
lint:
  name: Lint
  needs: [changes, lint-linux, lint-macos]
  if: ${{ always() }}
  runs-on: ubuntu-latest
  timeout-minutes: 5
```

It has two steps, a checkout and the verdict. Each carries `if: ${{ always() }}`. The verdict step sets `NEEDS: ${{ toJSON(needs) }}` and runs `bash scripts/ci/lint-macos-needed.sh --verdict`, which writes one line per job to the step summary.

The verdict passes only when all three of these hold:
- **The needs are exactly right** – `NEEDS` names exactly `changes`, `lint-linux` and `lint-macos`.
- **The Linux job passed** – `lint-linux` concluded `success`.
- **The macOS job passed or was properly skipped** – `lint-macos` concluded `success`, or it was skipped while `changes` concluded `success` and its `macos` output is exactly `false`.

Every other combination fails:
- a failure;
- a cancellation;
- a skip with any other gate answer;
- a missing result;
- a `NEEDS` that is not a JSON object;
- a runner without `jq`.

### When the macOS job runs

- **On a pull request** – when the gate finds a changed path on the input list, or cannot answer.
- **On every push to `main`** – the gate answers `true` for every event but `pull_request`, without reading a diff, as both existing gates (`swift-suite-needed.sh`, `phone-parts-needed.sh`) do. A path the input list misses therefore shows red on `main` at the merge that broke it, not at some later pull request.
- **Every night** – the `schedule` run at 09:30 UTC covers a runner-image change on a day when nothing merges.
  - It runs ahead of the `Nightly` workflow's 11:00 UTC macOS job, so the two do not compete for a slot.
  - A scheduled run reports `Lint` on `main`'s head commit, so a red one shows where the merges land.
- **On `workflow_dispatch`** – always.

### The gate's rule

`scripts/ci/lint-macos-needed.sh` follows `scripts/ci/swift-suite-needed.sh` and `scripts/ci/phone-parts-needed.sh` in shape.

- **Changed files** – `git diff --name-only --no-renames origin/<base>...HEAD`.
  - Three-dot, so the list holds what the pull request changed since it forked, not what has landed on the base since.
  - `--no-renames`, so a rename lists both its paths and each is judged on its own. A harness moved out of `scripts/` therefore still runs the macOS job.
- **The answer** – `macos=true` when any changed path is on the input list. `macos=false` when the list of changed paths is non-empty and none of them is an input.
- **Every event but `pull_request`** – `true`, without reading a diff.
- **What it cannot answer** – `true`, said in the step summary, when:
  - the base ref does not resolve;
  - `git diff` fails;
  - the diff is empty, which cannot be told apart from a diff the script failed to read;
  - the step summary cannot be written, so no skip ever happens without a record of why.
- **Written last** – the answer is written once, as the script's last act. A run that dies before then leaves the output empty, and `!= 'false'` reads an empty output as "run".
- **Step summary** – every changed file, and whether it is an input.
- **Other modes** – `--classify` judges paths on stdin without git, so the rule can be replayed over merged pull requests' file lists. `--list-inputs` prints the input list. `--verdict` is described above. Any other invocation exits 64.
- **Bash 3.2 compatible** – so a developer can replay it on a Mac. The `lint-macos` job proves this on Apple's bash.

The rule names inputs rather than paths that are safe to skip, which is the opposite of the Swift suite gate. The macOS self-tests read a small, closed set of files that a drift check can gather. A skip list would have to name every other path in the repository, and it would run the macOS job for every new top-level file. The drift check, which runs on Linux on every pull request, keeps the input list complete.

### The input list

Thirty-nine paths, in four groups:
- **The self-test harnesses and the scripts they run** (22):
  - The seven harnesses: `scripts/test.test.sh`, `scripts/reclaim-build.test.sh`, `scripts/ci/watched-test-pass.test.sh`, `scripts/restart-environment-lib.test.sh`, `scripts/restart-bundle-lib.test.sh`, `scripts/update.test.sh` and `scripts/restart-build-lib.test.sh`.
  - The fifteen scripts they reach: `scripts/test.sh`, `scripts/swift-safe`, `scripts/tbd-home-fingerprint.sh`, `scripts/dsym-prune-lib.sh`, `scripts/remote-verify.sh`, `scripts/reclaim-build.sh`, `scripts/install-reclaim-agent.sh`, `scripts/sweep-scratchpads.sh`, `scripts/restart.sh`, `scripts/restart-environment-lib.sh`, `scripts/restart-bundle-lib.sh`, `scripts/restart-build-lib.sh`, `scripts/update.sh`, `scripts/update-release-lib.sh` and `scripts/ci/watched-test-pass.sh`.
- **Files the harnesses read as text** (6):
  - `Package.swift` – `restart-bundle-lib.test.sh` checks `RUNTIME_PRODUCTS` against its executable targets.
  - `Resources/TBDApp.Info.plist`.
  - `Sources/TBDShared/SchemaEpoch.swift`.
  - `docs/updating.md` – `update.test.sh` runs the command it documents.
  - `Tests/TestSupport/UserDefaultsTestSupport.swift`.
  - `scripts/git-hooks/pre-push`.
- **The bash 3.2 checks and what they check** (8 more):
  - `scripts/flake-bash32.test.sh`.
  - `.github/workflows/flake-fixer.yml`, whose macOS steps that harness extracts and runs.
  - The scripts named in the harness's `MACOS_SCRIPTS` array: `scripts/flake-verify.sh`, `scripts/nightly-flake-stress.sh`, `scripts/nightly-quarantine-audit.sh` and `scripts/repair-spm-workspace.sh`. The other three entries, `test.sh`, `remote-verify.sh` and `tbd-home-fingerprint.sh`, are already in the first group.
  - `scripts/ci/swift-suite-needed.sh` and `scripts/ci/swift-suite-needed.test.sh`.
- **The workflow and the gate** (3) – `.github/workflows/lint.yml`, `scripts/ci/lint-macos-needed.sh` and `scripts/ci/lint-macos-needed.test.sh`.

`.github/workflows/test.yml` is not an input, because no macOS self-test reads it. The two gates' harnesses read workflow files, `test.yml` among them, but as data for their wiring checks, and `lint-linux` runs both harnesses on every pull request. Their bash 3.2 runs prove that their own code parses and runs under 3.2, so the inputs of each run are its gate's two files.

### Keeping the list true

`scripts/ci/lint-macos-needed.test.sh` holds a drift check, run by `lint-linux` on every pull request. It fails when it gathers a path that is missing from the input list. It gathers this way:
- **Roots** – each script named on a non-comment line of a `lint-macos` step, except the three steps that exist to check bash 3.2 compatibility: flake-bash32 and the two gates' harnesses. Those three have fixed inputs, listed below.
- **Names and loads, to a fixpoint** – the Swift suite gate's rule. A script counts as named when a non-comment line holds its full `scripts/…` path, or its bare file name if that name ends in `.sh` or `.py` or is `swift-safe`. Files loaded with `source` or `.` are followed too.
- **Two stops** – the gatherer follows what a stop loads but not what it names. Each stop's reason holds only while no `lint-macos` step runs it, so the check fails if one does.
  - **`scripts/restart.sh`** – the reclaim and installer harnesses read it as text and never run it. For example, `reclaim-build.test.sh` asserts on its body. Following its names would add `restart-guard-lib.sh`.
  - **`scripts/remote-verify.sh`** – the fence harness writes a stub in its place in its fixture repository. Following its names would add `remote_verify.py`, and through that the pre-push hook, the `lint-*.py` checks, `nightly-flake-stress.sh` and `sweep-preflight-refs.sh`.
- **Repository paths written into the harnesses** – a non-comment line of a root harness that names an existing repository file through `$REPO_ROOT/…`, or through the harness's own directory (`$HERE/…`, including `$HERE/../…`). At `f5ac31b1a` this finds exactly the six text-read files. Only harnesses are read this way: a library's `$repo_root/…` names a file under whatever root its caller passes, and in a harness that root is a fixture.
- **The bash 3.2 checks' fixed inputs** –
  - `scripts/flake-bash32.test.sh`, `.github/workflows/flake-fixer.yml`, and every entry of the harness's `MACOS_SCRIPTS` array. The drift check reads the array from the harness itself, so the two lists cannot drift apart.
  - The Swift suite gate's two files.
  - The Lint gate's two files.
- **The workflow** – `.github/workflows/lint.yml`.

The check cannot see three kinds of input:
- a path a harness builds from pieces at run time;
- a file read through a variable set somewhere the gatherer does not look;
- a Python import.

A hand trace of the seven harnesses at `f5ac31b1a` found no input of these kinds. A miss of this kind is caught by the next push to `main`, or the next scheduled run, both of which run the macOS job whatever changed.

The drift check fails only on missing paths. A listed path that nothing reads costs a macOS run, never a missed one.

### SwiftLint on Linux

- **The image** – `ghcr.io/realm/swiftlint:0.65.1`, pinned by digest `sha256:f47e083201e47a136cda5ae847595bfe00226c444ca226fa74fa5dc648a9b057`.
  - It is SwiftLint's official image, built on Ubuntu with SourceKit.
  - 0.65.1 is the version `brew install swiftlint` resolved to on the `macos-26-arm64` image `20261130.0538.1`.
  - Pulling takes 6–8 s. The image's entrypoint is `swiftlint`, so the arguments after the image are SwiftLint's.
  - Bumping the digest is a pull request, and the canary runs on it.
- **Parity, measured in the trial:**
  - **Clean tree** – `main` gave "0 violations, 0 serious in 2425 files" in three runs, the same as the macOS job.
  - **Planted tree** – the trial planted at least one violation of each of the 17 custom rules, across the root config and the nested `Tests/*/.swiftlint.yml` configs, plus `force_cast` and `statement_position`. The image found 26 violations in 2432 files. They were identical, in path, line, column, severity, rule and message, to SwiftLint 0.65.1 on macOS.
  - **Exclusions** – the nested `only_rules` exclusions held, and near-miss comments and strings stayed quiet on both systems.
- **The canary** – SwiftLint runs custom regex rules through SourceKit. A SwiftLint that cannot load SourceKit skips them with only a warning:
  - **Evidence** – on the planted tree, the release's `swiftlint-static` binary printed "Skipping enabled rule 'custom_rules' … because it requires SourceKit" and reported 1 violation of 26. On a clean tree that is a silent pass. Locally, `SWIFTLINT_DISABLE_SOURCEKIT=1` reproduces it: 1 violation instead of 11 on one planted file.
  - **The check** – `scripts/check-swiftlint-rules-fire.sh` builds a scratch root that copies the repository's root and nested SwiftLint configs, then the fixture files under `scripts/swiftlint-rule-fixtures/` at the paths they mirror (`Sources/TBDApp/…`, `Tests/TBDAppTests/…`). It lints that root with the same image and fails unless:
    - every custom rule ID in `.swiftlint.yml` and in each `Tests/*/.swiftlint.yml` fires at least once;
    - each planted negative case stays quiet: `force_cast` and `print` in a target whose `only_rules` leaves them out, a time limit in `TBDDaemonLiveTests`, and near-miss comments and strings;
    - SwiftLint's output carries no "Skipping enabled rule".
  - **Why it stays honest** – the configs are copied at run time, so the canary tests each rule as written. A new custom rule without a fixture fails it.
  - **Fixture placement** – the tree sits outside the root config's `included:` paths, so the real lint run never sees it. Its planted strings use placeholder names.
- **Developers** – the pre-push hook keeps running the developer's Homebrew `swiftlint`. The digest in `lint.yml` states CI's version.

### Python 3.9

The daemon layer check and the leftover-tmux-probe check hold their code to Python 3.9, the `python3` a Mac without Homebrew provides (Apple's 3.9.6), which the pre-push hook runs.
- **Source** – on Linux both checks run under a 3.9 installed by `uv` at a pinned `uv` version. In the trial, `uv` 0.9.5 installed CPython 3.9.24 in 2 s, and both checks printed the same output as on macOS.
- **Fallback** – `actions/setup-python` has no 3.9 for Ubuntu 26.04. It has 3.9.25 for `ubuntu-24.04`, which gave the same output in the trial, so that pairing is the fallback if `uv` stops offering 3.9.
- **The migration lint** – it runs under the runner's `python3`, as it does on the macOS runner.

### The two harness fixes

- **`scripts/lint-migrations.test.sh`** – the BSD `sed -i ''` at line 357 becomes `sed -i.bak`, plus a removal of the `.bak` file. BSD and GNU sed both read `-i.bak` as an in-place edit.
  - Linux: 109 of 109 pass.
  - macOS `/bin/bash` with BSD sed: the case it touches passes 5 of 5.
- **`scripts/sweep-scratchpads.test.sh`** – the BSD `date -r <epoch> +%Y%m%d%H%M.%S` at line 85 becomes a `perl` POSIX `strftime` of the same instant. Both systems ship `perl`. It passes 26 of 26 on Linux and on macOS.

Both harnesses run in `lint-linux`, a required job. In `script-harnesses` a red one would not block a merge, because `Script harnesses` is not a required check.

### Failing closed

Branch protection treats a skipped job as passed, and it matches the required check by name. Case by case:
- **The gate fails** – a step error leaves `macos` empty, because the answer is written last. `!= 'false'` holds, and `!cancelled()` lets `lint-macos` run after a failed dependency, so the macOS job runs. Its own result then decides the verdict, and the gate's red job shows in the run.
- **The gate writes nothing** – the same: an empty output runs the macOS job.
- **The macOS job gets no runner** – GitHub cancels it with zero steps, its result is `cancelled`, and the verdict fails. "Re-run failed jobs" re-runs `lint-macos` and the verdict. Only a pull request that needs the macOS job can meet this failure.
- **The run is cancelled** – a newer push to the pull request cancels the older run. The verdict still runs, because of `always()`, and fails. The newer run reports `Lint` for the new head. Concurrency never cancels a run in progress on `main`, or a scheduled run. A waiting run that a newer one replaces has started no job, so it reports no `Lint`.
- **A dependency fails** – a failed `lint-linux` or `lint-macos` fails the verdict. A skipped `lint-linux` fails it too, although nothing in its `if:` can skip it.
- **A step is skipped by the default `success()`** – the verdict job's checkout and verdict steps both carry `if: ${{ always() }}`. Without that, a failed checkout would skip the verdict step, and a job whose steps were all skipped reports success. In `lint-linux` and `lint-macos` the steps carry `!cancelled()` so every check reports. A step skipped there still cannot pass Lint, because its job concludes `failure` once any step failed.
- **The workflow file does not parse** – no job runs, `Lint` never reports, and the pull request stays pending. Nothing merges past a broken `lint.yml`.

### What `Lint` means, and branch protection

A green `Lint` on a commit means three things:
- SwiftLint, with every custom rule shown live by the canary, found nothing.
- Every check and harness in `lint-linux` passed.
- The macOS self-tests either passed on that commit, or were skipped because the gate found none of their inputs among the changes.

Branch protection needs no edit, for two reasons:
- It requires a check named `Lint`, and the verdict job carries that name. The old job leaves `test.yml` in the same change.
- A `pull_request` run takes its workflow files from the pull request's merge commit. The change's own pull request therefore runs `lint.yml` and produces `Lint` from the verdict job, and it needs no admin merge.

## Effect

Measured by replaying the rule over the 140 most recent merged pull requests (#1444–#1634), together with the Swift suite gate's `--classify` for the `test` job:
- **The macOS self-test job** – runs for 29 of 140 pull requests (20.7%).
  - Keeping the bash 3.2 checks on Apple's bash accounts for 4 of the 29: two pull requests changed `flake-fixer.yml` (one of them also changed `repair-spm-workspace.sh`), and two changed `nightly-flake-stress.sh`.
  - Without those checks the job would run for 25.
- **macOS jobs per pull request:**
  - With Lint on macOS for every pull request: 8 pull requests need one and 132 need two, 272 jobs in all.
  - With this design: 5 need none, 109 need one and 26 need two, 161 jobs in all, 41% fewer.
- **Linux time** – `lint-linux` takes about a minute, and the gate and the verdict well under one each.
- **The remote verification valve** – it dispatches `test.yml`, so a dispatch spends one macOS job instead of two.

## Work the change carries

### Text that names or assumes the old job

Line numbers are those at `f5ac31b1a`.

- **`.github/workflows/test.yml`:**
  - **42–47** – "two `macos-26` jobs … a normal run of this workflow spends two of them". Rewrite to say one: the `test` job.
  - **59–281** – the `lint` job leaves, with its comments. Each comment that carries a reason moves with its step:
    - "Here because Lint is never skipped" (222) and "lives in this job because Lint is never skipped" (247–249) become reasons in `lint-linux`, which is never skipped.
    - "`/usr/bin/python3` is macOS's 3.9" (211–212, 231–232) becomes the pinned 3.9.
    - The watchdog's "runs LAST" and BSD rationale (259–281) moves to `lint-macos`.
  - **298–310** – the script-harnesses comment lists the harnesses that "stay in the macOS `lint` job". It names `lint.yml`'s two jobs instead. The fence, reclaim, installer, watchdog and bash 3.2 harnesses are in `lint-macos`, and the migration-lint and sweep harnesses are in `lint-linux`.
  - **317** – "the `lint` job's last two steps" names the steps' reason directly.
  - **441–444, 449, 456** – "the check that the `lint` job runs", and "holds the check itself to macOS's Python 3.9". These name `Lint on Linux` and its pinned 3.9.
  - **466–467** – "flake-bash32 … is in the macOS `lint` job because Linux has no bash 3.2". It names `lint-macos` and says the harness runs on Apple's bash.
  - **574–575** – the `changes` comment, "which the `lint` job runs". It names `Lint on Linux`.
  - **1251, 1459** – "in the lint job", "run by the `lint` job". These name the new jobs.
- **Scripts:**
  - **`scripts/ci/swift-suite-needed.sh:82`** – "run by the Lint job" becomes "run by `Lint on Linux`, and under bash 3.2 by `Lint macOS self-tests`".
  - **`scripts/ci/swift-suite-needed.test.sh:30`** – "RUN WITH `/bin/bash`, WHICH ON MACOS IS 3.2 — the Lint job does". The same change.
  - **`scripts/ci/watched-test-pass.test.sh:7`**, **`scripts/test.test.sh:7`** and **`scripts/flake-bash32.test.sh:26–27`** – "the macOS `lint` job" becomes `lint-macos`. Line 1684 of `test.test.sh` ("in the `lint` job that runs this harness no suite runs at all") stays true of `lint-macos`, and its job name changes.
  - **`scripts/lint-daemon-layers.test.sh:20`** – "CI's `lint` job holds the check to that" names the pinned 3.9 in `Lint on Linux`.
  - **`scripts/check-swiftterm-gone.test.sh:7`** – "The `lint` job runs the check" names `Lint on Linux`.
  - **`scripts/remote_verify.py`** – lines 6–7 say `test.yml` "spends two per run, so roughly two runs fit". That becomes one macOS job per run. Lines 46–47 list lint among the jobs the `test` job does not wait on; lint leaves that list.
- **Docs:**
  - **`CLAUDE.md:207`** – "the dedicated `lint` CI job and the pre-push git hook, both invoking a Homebrew-installed `swiftlint --strict`". CI runs the pinned image, in `Lint on Linux`, and the hook runs Homebrew's.
  - **`CLAUDE.md:219, 225`** – they name the `lint` job. They name `Lint on Linux`.
  - **`Sources/TBDDaemon/CLAUDE.md:139`** – "The Lint job runs the check under macOS's own `/usr/bin/python3`, Python 3.9". The check runs under a pinned Python 3.9 in `Lint on Linux`. The reason, the pre-push hook's `python3` on a Mac, stays.
  - **`Tests/CLAUDE.md:211–212`** – the fence harness "runs in the `lint` CI job". It runs in `lint-macos` when a pull request changes the fence's inputs, on every push to `main`, and nightly.
  - **`docs/reclaim-build.md:117`** – "Both run in the `lint` job". Reclaim runs in `lint-macos`, sweep in `lint-linux`.
  - **`docs/specs/2026-08-16-remote-verification-valve-design.md:62–64, 83–85`** – the capacity model counts two macOS jobs per `test.yml` run, "roughly two concurrent runs". It becomes one job per run, and the passage on consolidating the two jobs ("if the two macOS jobs per run are ever consolidated") states the one-job case as the design, citing this spec. The valve's 300 s default is a separate decision and stays.
  - **`docs/specs/2026-10-25-skip-swift-suite-for-non-code-prs-design.md`** – four passages:
    - **Line 13**, "Lint and the Linux jobs run on every PR as before". It states that Lint's Linux job runs on every pull request and its macOS self-tests follow Lint's own gate, citing this spec.
    - **Line 63**, "runs in the Lint job. Lint is never skipped". It states that the harness runs in `Lint on Linux`, which no rule skips, on every pull request, and under bash 3.2 in the gated macOS job.
    - **Line 102**, "its Lint job fails". It becomes "its `Lint` check fails".
    - **Line 121**, the rejected alternative "Gating Lint the same way – Lint takes about 3 minutes …". It must state that Lint has its own gate rather than this rule. Lint's macOS part reads a different set of files: the build, install and test tooling scripts its self-tests run. This rule's skip list would run those self-tests for every Swift change and skip them for script changes they cover.
  - **`docs/specs/2026-09-04-quiet-pass-stall-watchdog-design.md:228`** – "the last step of the `lint` job, on macOS because …". The last step of `lint-macos`; the reason stays.
  - **`docs/specs/2026-10-07-flake-autofix-design.md:2183`** – "in the macOS `lint` job" becomes `lint-macos`.
  - **`docs/specs/2026-10-11-holder-transport-migration-design.md:812`** – the tmux-probe check "in the `lint` job" becomes `Lint on Linux`.
  - **`docs/specs/2026-08-19-migration-identifier-scheme-design.md:222`** – "the `lint` job and the pre-push hook" becomes `Lint on Linux`.
- **No edit:**
  - **`.swiftlint.yml:380`** – it names the lint job only in passing.
  - **Acceptance lines that say "the `lint` job passes"** – `2026-10-26-daemon-test-support-design.md:50, 79`, `2026-10-30-daemon-layer-order-design.md:133, 136` and `2026-10-30-helper-kernel-design.md:109`. They stay true of the verdict.
  - **The dated research notes** – `docs/research/2026-11-07-phone-control/ci-layout.md:312` ("Gating it is a follow-up") and `phone-app-stack.md:270`.

### What reads `test.yml`'s job list

- **`scripts/remote_verify.py` and `scripts/test-remote-verify.py`** – no logic change.
  - The valve dispatches `test.yml` and judges the result from the `test` job's xUnit artifacts.
  - `failed_job_names` names whatever jobs failed.
  - The tests use "Lint" only as fixture data for that function.
  - Only the docstring changes, as listed above.
- **`scripts/nightly-flake-stress.sh` and `scripts/nightly-flake-stress.test.sh`** – no change. They parse the `scripts/ci/watched-test-pass.sh` invocations of the `test` job. No line of the `lint` job starts with that path; its watchdog step runs `watched-test-pass.test.sh`.
- **`scripts/ci/swift-suite-needed.test.sh`** – no logic change. Its drift and wiring checks read the `test` and `changes` jobs and `test.yml`'s top-level settings. The `lint:` jobs it mentions are inside its fixtures. Only its header comment changes, as listed above.
- **The flake fixer** – no change.
  - **The trigger** – `workflow_run` listens to the `Nightly` and `Test` workflows, and the new workflow is named `Lint`.
  - **`promote`** – it marks a `flakefix/issue-<N>` draft ready for review when the pull request's own `Test` run succeeds. The `Test` run does not include Lint, so a flakefix pull request can be marked ready while its `Lint` is red. Merging still needs `Lint`, and the reviewer who picks up a ready pull request sees the red check, so `promote` stays as it is. Waiting for the `Lint` workflow as well is a follow-up, should a ready-but-red flakefix pull request ever cost someone time.
- **`scripts/ci/phone-parts-needed.test.sh`** – no change. Its `test_required_names_are_not_reused` checks only the phone workflows. The Lint gate's harness carries the same check for `Lint`.
- **`.github/workflows/claude-review-v2/tests/`** – no change. The structure tests check the `claude-review` name only.

## Testing

All in `scripts/ci/lint-macos-needed.test.sh`, in the style of `swift-suite-needed.test.sh` and `phone-parts-needed.test.sh`. It uses scratch git repositories, one case per branch, and every guard is mutation-checked: each case runs against the code and against a copy with the guard removed.

- **The rule, through `--classify` and scratch repositories:**
  - docs only, false;
  - a Swift file under `Sources/TBDApp/`, false;
  - `.github/workflows/test.yml`, false;
  - a self-test harness (`scripts/update.test.sh`), true;
  - a script a harness runs (`scripts/dsym-prune-lib.sh`), true;
  - a text-read file (`docs/updating.md`, `Package.swift`), true;
  - a bash 3.2 input (`.github/workflows/flake-fixer.yml`, `scripts/ci/swift-suite-needed.sh`), true;
  - `lint.yml` and the gate's own files, true;
  - a rename of an input into `docs/`, true;
  - an empty diff, true;
  - an unresolvable base, true;
  - `push`, `schedule` and `workflow_dispatch` events, true;
  - an unwritable step summary, true;
  - the answer written once and last;
  - an unknown argument, 64.
- **The verdict, through `NEEDS` fixtures:**
  - Passes:
    - Linux and macOS success.
    - Linux success, macOS skipped, gate success with `false`.
    - Linux and macOS success after a failed gate.
  - Fails:
    - macOS skipped with an empty answer;
    - macOS skipped with `true`;
    - macOS skipped after a failed gate that answered `false`;
    - macOS cancelled;
    - macOS failed;
    - Linux failed;
    - Linux skipped;
    - a fourth job in `NEEDS`, or one of the three missing;
    - `NEEDS` not a JSON object;
    - no `jq`.
- **The drift check:**
  - On the real tree it gathers exactly the input list.
  - Mutations fail it:
    - a harness that runs a new script;
    - a harness that reads a new repository file through `$REPO_ROOT/`;
    - a new entry in flake-bash32's `MACOS_SCRIPTS`;
    - a `lint-macos` step that runs a stop.
- **The wiring, pinned as written** – no fixture can evaluate a GitHub expression, so the harness checks the lines themselves:
  - `lint-macos`'s `needs: changes` and its exact `if:`;
  - the verdict job's `needs:` list, its `if: ${{ always() }}`, `if: ${{ always() }}` on each of its steps, and its `--verdict` command;
  - the `macos` output taken from the step with `id: decide`, which runs the gate;
  - the gate's checkout with `fetch-depth: 0`;
  - no `paths:` filter, and the four triggers;
  - concurrency that cancels only pull request runs;
  - `!cancelled()` on every check step in the two part jobs;
  - exactly one job across `.github/workflows/` named `Lint`, in `lint.yml`, and no other job keyed or named `lint` in any case.
- **The SwiftLint canary:**
  - On the fixture tree, every custom rule fires and every negative case stays quiet.
  - Mutations fail it:
    - a fixture removed, naming the rule;
    - a custom rule added to a config without a fixture;
    - the image run with `SWIFTLINT_DISABLE_SOURCEKIT=1`.
- **The change's own pull request:**
  - Its run must show `lint.yml`'s four jobs, the gate answering `true` (the pull request changes `lint.yml`), `lint-macos` running, and `Lint` passing.
  - It must show `test.yml` with no `lint` job.
  - Before it merges, the gate's `--classify` replays the 140 merged pull requests above and must pick the same 29.

## Rollout

There is no feature flag. This is CI wiring with no product behaviour, and reverting the one pull request restores `test.yml`'s `lint` job and removes `lint.yml`, with branch protection untouched.

What to watch after the merge:
- **The first pull request the gate answers `false` for** – `lint-macos` skipped, the verdict passing, `Lint` green. The gate's step summary names each file.
- **The first pull request the gate answers `true` for** – `lint-macos` runs and the verdict reads its result.
- **The first failing self-test** – `Lint` red, and the verdict's summary names `lint-macos`.
- **The first `lint-macos` that gets no runner** – `Lint` red. "Re-run failed jobs" re-runs `lint-macos` and the verdict, and `Lint` turns green.
- **The first push to `main`** – the gate answers `true` without a diff, and `lint-macos` runs.
- **The first scheduled run** – `Lint` appears on `main`'s head commit, with `lint-macos` run.

## Risks

- **A SwiftLint without SourceKit passes a clean tree** – the canary fails unless every custom rule fires, and the digest pin keeps the image from changing under the check.
- **SourceKit on Linux classifies some future construct differently from Xcode's** – the custom rules' `match_kinds` would then differ. Parity rests on 26 planted cases and 2425 clean files. The canary catches a change in its planted cases. A difference in real code shows as a disagreement between CI and a developer's pre-push run.
- **The image goes away or fails to pull** – `Lint` goes red, never green, and a re-run retries.
- **`uv` stops offering 3.9, which is past end of life** – the install step fails red. Fall back to `ubuntu-24.04` with `actions/setup-python` 3.9.
- **`ubuntu-latest` moves** – Ubuntu 26.04 brought uutils coreutils and sudo-rs. Every portable step passed on it. A later image that breaks a step turns `Lint` red on the next pull request, or on the scheduled run.
- **The input list misses an input** – the drift check reddens `Lint on Linux` on the pull request that adds the dependency. An input the gatherer cannot see is caught by the next push to `main` or the next scheduled run.
- **A `macos-26` image change breaks a self-test on a quiet day** – for example `plutil`, `cp -c`, BSD `stat`, `ps` or `script`, `sample`, or Apple's bash. The scheduled run catches it within a day, and the first push to `main` catches it sooner.
- **Content alone sends a gate's harness down a path bash 3.2 cannot run** – for example a `test.yml` change, which is not an input of the harness's macOS run. The harness's Linux run passes under bash 5, the gate does not start the 3.2 run for that change, and the next push to `main` or scheduled run shows the failure.
- **A pull request that needs `lint-macos` still depends on a macOS runner** – this design cuts how often Lint needs one, not what happens when none comes.

## Not verified in the trial

- **No macOS runner ran anything.** The macOS figures come from CI history: 45 successful Lint jobs between 2026-12-08 and 2026-12-11, and job 150208850471 of run 48848877833.
- **The planted-tree comparison was local.** It used SwiftLint 0.65.1 on a Mac, not on the `macos-26` runner image.
- **`SWIFTLINT_DISABLE_SOURCEKIT` was tested locally only.** It ran with the macOS binary on one planted file, not in the image.
- **The migration-harness fix was checked on macOS only on fixture cases** (106 of 106). Three cases read the real tree and need a git checkout with `origin/main`; they pass on Linux.
- **New pieces were not run.** The gate, the verdict, the drift check with its path-literal rule, the canary and `lint.yml` itself are designs. The trial ran the steps they wrap.
- **The 29-of-140 share is a replay.** It replays merged pull requests' file lists, not runs.

## Rejected alternatives

- **The four jobs inside `test.yml`** – the macOS job would run for 32 of the 140 pull requests instead of 29, because every edit to `test.yml` changes the file that defines the job. A remote verification dispatch of `test.yml` would spend two macOS jobs. And `test.yml` cancels in-progress runs on `main` too, so an `always()` verdict would turn every superseded `main` run's `Lint` red.
- **Bash 3.2 built on Linux** – a trial built GNU bash 3.2.57 on the runner and bound it over `/bin/bash`. It passed 34 of 34 flake-bash32 checks and 139 of 139 suite-gate cases, and it is still the weaker proof:
  - **It needs root** – binding over `/bin/bash` needs a private mount namespace (`sudo unshare --mount`). The flake fixer's steps re-exec `/bin/bash` by absolute path, so pointing `FLAKE_BASH32` at the built binary leaves one mutation case running under bash 5 (33 of 34).
  - **sudo-rs ignores `-E`** – Ubuntu 26.04's `sudo` is sudo-rs, which drops the environment, so every input has to be passed as an argument.
  - **It is not Apple's build** – GNU 3.2.57, compiled by GCC 15 under `-std=gnu89 -fpermissive`, is not Apple's patched 3.2.57. A pass proves compatibility with a different binary.
  - **It costs about 100 s** – the build takes 102–108 s uncached. A cache removes that and adds a moving part.
  - **The no-root fallback checks a different workflow** – pointing the fixer's re-execs at the built bash, in a copy of `flake-fixer.yml`, passes 34 of 34, but the copy is not the workflow that runs.
- **SwiftLint's standalone Linux binaries** – the release's `swiftlint-static` skips the custom rules and `statement_position`: 1 violation of 26 on the planted tree, and a pass on a clean one. In SwiftSyntax mode it crashes ("SourceKit is disabled by configuration"). The release's dynamic binary needs `libxml2.so.2`, which Ubuntu 26.04 does not ship.
- **The macOS self-tests only nightly** – a pull request that breaks an installer or the test fence would merge green, and `main` would learn a day later, after the author had moved on. The self-tests exist to stop that at review.
- **A skip list for the gate** – it would have to name every path the self-tests do not read, which is nearly the whole repository, and it would run the macOS job for every new top-level file. The self-tests' inputs are a small, gatherable set, and the drift check keeps an input list complete.
- **One gated macOS job per harness group** – a pull request touching two groups would take two macOS runners. The installer harnesses dominate both the time (416 of about 600 s) and the share: 22 of the 25 pull requests that change a self-test input change an installer input. Splitting saves little.
- **One gate for Lint and the Swift suite** – the two read different files. A single rule would either run Lint's macOS self-tests for every Swift change or skip them for the script changes they cover.
- **Moving the Swift suite to Linux** – out of scope. The suite exercises AppKit and Darwin APIs, and where it runs is a separate decision.
