# Lint off the macOS runner

The required `Lint` check comes from one workflow, `.github/workflows/lint.yml`. That workflow has three parts and a judge:
- A Linux job runs every Lint step that behaves the same on Linux.
- A macOS job runs the self-tests that need macOS: when a pull request or a merge changes what they test, and once a day.
- A gate decides whether the macOS job runs.
- One always-running job named `Lint` reads all three results.

Most pull requests then need one macOS runner instead of two, and most merges to `main` need none for Lint.

## User story

As a contributor waiting on CI while GitHub's macOS capacity is short, I want a pull request to need a macOS runner for Lint only when it changes what Lint's macOS-only self-tests cover, so that most pull requests wait for one macOS runner instead of two.

## Problem

- **macOS runners are scarce.** Since 2026-11-30, 89 of 430 `macos-26` jobs in this repository got no runner. GitHub cancelled each one after about 15 minutes, with zero steps run. In the nine days before, 1 of 370 did. GitHub allows five concurrent macOS jobs per account. A job that gets no runner fails its check, so the author re-runs it and waits again.
- **A pull request run needs two macOS jobs.** `test.yml` runs `Lint` on `macos-26` in every run: every pull request, every push to `main` and every dispatch. Its `test` job runs the Swift suite on `macos-26` whenever the Swift suite gate ([`2026-10-25-skip-swift-suite-for-non-code-prs-design.md`](2026-10-25-skip-swift-suite-for-non-code-prs-design.md)) says so. Replaying that gate over the 140 most recent merged pull requests (#1444–#1634) shows 132 of them needed both jobs.
- **Three macOS self-tests take most of Lint's time.** Over the 45 successful Lint jobs between 2026-12-08 and 2026-12-11, the job's median was 679 s. SwiftLint took 23 s of that. These three harnesses took most of the rest:
  - the installer harnesses, 416 s;
  - the stall watchdog's harness, 89 s;
  - the test fence's harness, 72 s.

  They test the build, install and test tooling. A change that touches none of that tooling cannot change their result.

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
- **Concurrency** – `group: lint-${{ github.event.pull_request.number || github.run_id }}` with `cancel-in-progress: ${{ github.event_name == 'pull_request' }}`.
  - A pull request's newer push cancels its older run, as in `phone.yml`.
  - Every other run gets a group of its own, so no push, scheduled or dispatched run is cancelled, or replaced while it waits. GitHub replaces a waiting run when a newer one joins its group, even without `cancel-in-progress`. A push run judges only what its own push brought, so a replaced one would leave that push judged by nobody.
- **Name** – the workflow is named `Lint`. That is neither `Test` nor `Nightly`, the two names the flake fixer's `workflow_run` trigger listens for.
- **Timeouts** – every job carries a job-level `timeout-minutes`, as in `test.yml`.

### `changes` – the Lint gate

It runs on `ubuntu-latest` with `timeout-minutes: 5`:
- It checks out with `fetch-depth: 0`, so `origin/<base>`, a merge base and a push's previous commit exist.
- A step with `id: decide` runs `bash scripts/ci/lint-macos-needed.sh`. Everything the script reads from the event reaches it through the step's `env:`, never through the `run:` text:
  - `EVENT_NAME: ${{ github.event_name }}` and `BASE_REF: ${{ github.base_ref }}`, as the two existing gates take them;
  - `PUSH_BEFORE: ${{ github.event.before }}`, `PUSH_AFTER: ${{ github.sha }}` and `PUSH_FORCED: ${{ github.event.forced }}`, for a push.
- The job's output `macos` is taken from that step.

An expression written into `run:` becomes shell source. Through `env:` it stays data.

### `lint-linux` – Lint on Linux

It runs on `ubuntu-latest` with no `if:`, for every event, with `timeout-minutes: 10`. Every step after the checkout carries `if: ${{ !cancelled() }}`, so one red check never costs another its verdict. The steps:
- **Checkout with `fetch-depth: 0`** – the migration lint's history check needs `git merge-base origin/main HEAD`.
- **Python 3.9** – installed with `uv` at a pinned version, from a release tarball that must match a sha256 written in the workflow (see "Python 3.9").
- **SwiftLint** – `docker run --rm -v "$PWD:$PWD" -w "$PWD" "$SWIFTLINT_IMAGE" --strict`. The workflow-level `SWIFTLINT_IMAGE` names the image by tag and digest (see "SwiftLint on Linux"), and the canary and its harness read the same variable.
- **The SwiftLint canary** – `bash scripts/check-swiftlint-rules-fire.sh`, which fails unless every rule the SwiftLint configs name fires on a fixture tree.
- **The canary's harness** – `bash scripts/check-swiftlint-rules-fire.test.sh`. This job is the one place the canary's guards are checked against the image CI lints with.
- **The Rust archive stamp check** – unchanged.
- **`python3 scripts/lint-migrations.py`** – under the runner's `python3`, as on macOS.
- **`bash scripts/lint-migrations.test.sh`** and **`bash scripts/sweep-scratchpads.test.sh`** – with their fixes (see "The two harness fixes").
- **The daemon layer check and the leftover-tmux-probe check** – under the pinned 3.9.
- **`bash scripts/check-swiftterm-gone.sh`** – unchanged.
- **`bash scripts/ci/swift-suite-needed.test.sh`** – under the runner's bash. This harness holds the Swift suite gate's drift check, and a drift check must judge every pull request.
- **`bash scripts/ci/lint-macos-needed.test.sh`** – under the runner's bash, for the same reason: it holds the Lint gate's drift check.

The trial ran these steps in one job, without the canary, the canary's harness and the Lint gate's harness. They took about a minute (run 49024471010).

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

Expect about ten minutes of macOS time, spent only on the runs that need it.

Nothing reaches the job but the scripts its steps name, because those scripts are where the drift check starts (see "Keeping the list true"). The job's keys are the five above and `steps`. Its first step is the checkout. Every other step is a `name:`, `if: ${{ !cancelled() }}` and one `run:` of `bash` or `/bin/bash` followed by a script path and no argument. The path is written plain, with no `.`, `..` or empty segment and no trailing `.`: the drift check reads a trailing `.` as a full stop, and the gate matches a path only in the spelling a diff gives it. No step or job sets `env:`, `shell:`, `working-directory:` or `defaults:`, and no step but the checkout has `uses:`. At the top of the workflow there is no `defaults:`, and `env:` holds `SWIFTLINT_IMAGE` alone. Any of these could hand a self-test a file the drift check never reads: a `BASH_ENV`, a `shell:` that loads a file, a local action, a path passed as an argument.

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
  - A stacked pull request is judged against its base branch, the pull request below it. What the stack brings to `main` is judged again, merge by merge, by the push rule.
- **On a push to `main`** – by the same rule, applied to what the push brought (see "The gate's rule").
- **Every night** – the `schedule` run at 09:30 UTC runs the self-tests whatever changed. It covers what no diff shows:
  - an input the drift check cannot see;
  - a change to the `macos-26` image;
  - a push whose own run did not run the self-tests, because the macOS job got no runner or the push started no run.
- **On `workflow_dispatch`** – always.

Why 09:30 UTC:
- **After the day's merges** – from 2026-11-20 to 2026-12-10, all 109 pushes to `main` came between 14:00 and 06:00 UTC, so the scheduled run tests the tree the merges left.
- **Ahead of `Nightly`** – the `Nightly` workflow's macOS job starts at 11:00 UTC. A run of about ten minutes, or a starved one that GitHub cancels after about fifteen, is over by then unless GitHub delays its start by more than an hour, so the two do not hold two of the account's five macOS slots at once.
- **Off the hour** – GitHub documents that scheduled runs are delayed at high load, that the start of every hour is such a time, and that some queued runs may be dropped.

A scheduled run reports `Lint` on `main`'s latest commit. When its macOS job gets no runner:
- **What shows** – the verdict fails and `main`'s latest commit carries a red `Lint`. The run is listed as failed in the Actions tab under the `Lint` workflow, where the `schedule` event filters it. GitHub sends the failure notification for a scheduled run to whoever last changed the workflow's cron line, if that account's notification settings include Actions.
- **What it blocks** – nothing. Branch protection judges pull requests, and a pull request's own `Lint` does not read `main`'s.
- **Whether to re-run** – no re-run is required. The next scheduled run tries again a day later, and a merge that changes an input runs the self-tests sooner. Meanwhile a miss that only the scheduled run can see stays unseen for up to two days instead of one. "Re-run failed jobs", or a dispatch of `lint.yml`, gets the answer sooner for anyone who wants it.

### The gate's rule

`scripts/ci/lint-macos-needed.sh` follows `scripts/ci/swift-suite-needed.sh` and `scripts/ci/phone-parts-needed.sh` in shape.

- **The answer** – `macos=true` when any changed path is on the input list. `macos=false` when the list of changed paths is non-empty and none of them is an input. Pull requests and pushes differ only in which diff they read.
- **On `pull_request`** – `git diff --name-only --no-renames origin/<base>...HEAD`. Three-dot, so the list holds what the pull request changed since it forked, not what has landed on the base since.
- **On `push`** – `git diff --name-only --no-renames "$PUSH_BEFORE".."$PUSH_AFTER"`. That compares `main`'s tree before the push with its tree after, however many commits the push carried.
- **On `schedule` and `workflow_dispatch`** – `true`, without reading a diff. Any other event gets `true` too.
- **`--no-renames`** – a rename lists both its paths and each is judged on its own. A harness moved out of `scripts/` therefore still runs the macOS job.
- **What it cannot answer** – `true`, said in the step summary, when:
  - on a pull request, `BASE_REF` is empty or `origin/<base>` does not resolve;
  - on a push, `PUSH_BEFORE` is all zeros, or either end is not a full commit name, 40 or 64 hex digits, of a commit in the clone. Nothing else reaches git, so no value from the event can be read as a ref name or an option;
  - the push is forced: `main` takes no forced push in normal work, so the gate runs the self-tests rather than reason about rewritten history. A `PUSH_FORCED` that is neither `true` nor `false` cannot say which, and is answered the same way;
  - `git diff` fails, or the script cannot make the scratch directory it reads the diff into;
  - the diff is empty, which cannot be told apart from a diff the script failed to read;
  - the step summary cannot be written, so no skip ever happens without a record of why.
- **Written last** – the answer is written once, as the script's last act. A run that dies before then leaves the output empty, and `!= 'false'` reads an empty output as "run". A write of the answer that fails, to `$GITHUB_OUTPUT` or, when that is unset, to stdout, exits 1, so a run that wrote no answer never exits 0.
- **Step summary** – every changed file, and whether it is an input.
- **Other modes** – `--classify` judges paths on stdin without git, so the rule can be replayed over merged pull requests' file lists. `--list-inputs` prints the input list. `--verdict` is described above. Any other invocation exits 64.
- **Bash 3.2 compatible** – so a developer can replay it on a Mac. The `lint-macos` job proves this on Apple's bash.

On a push this gate differs from the two existing gates, which answer `true` for every push without reading a diff. It judges a push by its diff, for these reasons:
- **A merged tree can differ from the tested one** – branch protection on `main` does not require a pull request to be up to date before it merges. Its "require branches to be up to date" setting is off.
- **A push that changes an input** runs the self-tests again, on the merged tree.
- **A push that changes no input** leaves every input as it was at the commit before. Given a complete input list, the self-tests' result cannot change.
- **What lies outside the input list** – an input the drift check cannot see, and a change to the runner image. The scheduled run covers both within a day.

The Swift suite's run on a push does more than test: it saves the build cache that every branch can restore. The macOS self-tests build nothing and save nothing a later run reads, so a push run that changes none of their inputs would repeat a result its inputs already fix.

The rule names inputs rather than paths that are safe to skip, which is the opposite of the Swift suite gate. The macOS self-tests read a small, closed set of files that a drift check can gather. A skip list would have to name every other path in the repository, and it would run the macOS job for every new top-level file. The drift check, which runs on Linux on every pull request, keeps the input list complete.

### The input list

Forty-six paths, in four groups:
- **The self-test harnesses and what they reach** (29):
  - The seven harnesses: `scripts/test.test.sh`, `scripts/reclaim-build.test.sh`, `scripts/ci/watched-test-pass.test.sh`, `scripts/restart-environment-lib.test.sh`, `scripts/restart-bundle-lib.test.sh`, `scripts/update.test.sh` and `scripts/restart-build-lib.test.sh`.
  - The sixteen scripts they name or load: `scripts/test.sh`, `scripts/swift-safe`, `scripts/tbd-home-fingerprint.sh`, `scripts/dsym-prune-lib.sh`, `scripts/remote-verify.sh`, `scripts/reclaim-build.sh`, `scripts/install-reclaim-agent.sh`, `scripts/sweep-scratchpads.sh`, `scripts/restart.sh`, `scripts/restart-environment-lib.sh`, `scripts/restart-bundle-lib.sh`, `scripts/restart-build-lib.sh`, `scripts/restart-guard-lib.sh`, `scripts/update.sh`, `scripts/update-release-lib.sh` and `scripts/ci/watched-test-pass.sh`. `scripts/restart-guard-lib.sh` is one of `restart.sh`'s loads.
  - The six files that `remote-verify.sh` reaches. It names `scripts/remote_verify.py`, which names `scripts/sweep-preflight-refs.sh`, the pre-push hook and `scripts/nightly-flake-stress.sh`. The hook names the three checks it runs, `scripts/lint-daemon-layers.py`, `scripts/lint-migrations.py` and `scripts/lint-test-leftover-tmux-probe.py`, and the layer check names its layer list, `scripts/daemon-layers.txt`. The hook is counted with the files the harnesses read as text, and `nightly-flake-stress.sh` with the bash 3.2 checks. No self-test runs the real `remote-verify.sh`, but no reading of the text can show that (see "Scripts that no self-test runs" under "Keeping the list true").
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
  - The scripts named in the harness's `MACOS_SCRIPTS` array: `scripts/flake-verify.sh`, `scripts/nightly-flake-stress.sh`, `scripts/nightly-quarantine-audit.sh` and `scripts/repair-spm-workspace.sh`. The other three entries, `test.sh`, `remote-verify.sh` and `tbd-home-fingerprint.sh`, are already in the first group. `remote_verify.py` names `nightly-flake-stress.sh` as well, so it would be an input without this check.
  - `scripts/ci/swift-suite-needed.sh` and `scripts/ci/swift-suite-needed.test.sh`.
- **The workflow and the gate** (3) – `.github/workflows/lint.yml`, `scripts/ci/lint-macos-needed.sh` and `scripts/ci/lint-macos-needed.test.sh`.

`.github/workflows/test.yml` is not an input, because no macOS self-test reads it. The two gates' harnesses read workflow files, `test.yml` among them, but as data for their wiring checks, and `lint-linux` runs both harnesses on every pull request. Their bash 3.2 runs prove that their own code parses and runs under 3.2, so the inputs of each run are its gate's two files.

### Keeping the list true

`scripts/ci/lint-macos-needed.test.sh` holds a drift check, run by `lint-linux` on every pull request. It fails when it gathers a path that is missing from the input list. It gathers this way:
- **Roots** – each script named on a non-comment line of a `lint-macos` step, except the three steps that exist to check bash 3.2 compatibility: flake-bash32 and the two gates' harnesses. Those three have fixed inputs, listed below.
- **Names, to a fixpoint** – the Swift suite gate's rule. A script counts as named when a non-comment line holds its full `scripts/…` path, or its bare file name if that name ends in `.sh` or `.py` or is `swift-safe`. A file loaded with `source` or `.` is named on the line that loads it, so it counts the same way. A full path written through `.`, `..` or empty segments counts as the path they resolve to, the spelling a diff gives it, unless it passes through a symlink: then it is kept as written, so the check below names it. The kernel takes `link/..` to the parent of the link's target, so resolving such a path by its text could land on a listed file that is not the one read. A bare name is matched against every file under `scripts/`, those reached through a symlink included. Each script gathered this way has its names followed in turn.
- **Scripts that no self-test runs** – their names are followed like any other script's. The reclaim and installer harnesses read `scripts/restart.sh` as text and never run it, and the fence harness runs `scripts/test.sh` in a fixture repository whose `scripts/remote-verify.sh` is a stub. Leaving either script's names unfollowed would be sound only while nothing runs it, and text cannot show that for `remote-verify.sh`: `test.sh` runs it as `scripts/remote-verify.sh` from the top of whatever repository `test.sh` is run in, so whether a run reaches the stub or the real script depends on the run. Following `restart.sh`'s names adds nothing that is not on the list already. Following `remote-verify.sh`'s adds the six files listed with it in "The input list".
- **Repository paths written into the harnesses** – a non-comment line of a root harness that names an existing repository file through `$REPO_ROOT/…`, or through the harness's own directory (`$HERE/…`, including `$HERE/../…`). Either variable may be braced, and may be quoted on its own, as in `"$REPO_ROOT"/…` or `"${HERE}"/…`. With this change applied, this finds exactly the six text-read files. Only harnesses are read this way: a library's `$repo_root/…` names a file under whatever root its caller passes, and in a harness that root is a fixture.
- **The bash 3.2 checks' fixed inputs** –
  - `scripts/flake-bash32.test.sh`, `.github/workflows/flake-fixer.yml`, and every entry of the harness's `MACOS_SCRIPTS` array. The drift check reads the array from the harness itself, so the two lists cannot drift apart. It also reads flake-bash32 for repository paths, by the rule above with its own root variable, `$ROOT/…`, so a second workflow it reads or a helper it runs through `$HERE/…` is gathered. With this change applied, that finds only `flake-fixer.yml`.
  - The Swift suite gate's two files.
  - The Lint gate's two files.
- **The workflow** – `.github/workflows/lint.yml`. The harness pins the `lint-macos` job's shape, so nothing reaches the job but the scripts its steps name (see "`lint-macos` – Lint macOS self-tests").

The check cannot see these kinds of input:
- a path a harness builds from pieces at run time;
- a file read through a variable set somewhere the gatherer does not look;
- a relative path read after `cd "$REPO_ROOT"`;
- a file read from git, as in `git show HEAD:<path>`;
- a file a glob matches;
- a Python import;
- a file either gate's harness reads or runs in its bash 3.2 run. Neither is read for names or paths, because each names scripts and reads workflows as data for its own drift and wiring checks: `test.yml` among them, which is no input. Each run's inputs are its gate's two files only while its harness loads nothing and runs nothing but its own gate.

With this change applied, there is no input of these kinds:
- A hand trace of the seven harnesses found no path built from pieces, no file read through a variable set elsewhere, and no Python import.
- A search of the seven harnesses and flake-bash32 finds no `cd` into the repository root, no `git show`, and no glob over a repository path.
- A read of the two gates' harnesses finds that each runs only copies of its own gate, always under `$BASH`, and loads nothing. Their other `bash`, `source` and `.` lines are fixture text.

The backstop for a miss of this kind is the scheduled run, which runs the macOS job whatever changed, within a day. A merge that changes a listed input also runs the self-tests on `main`, and may catch it sooner.

The drift check fails on three things: a gathered path missing from the input list; a gathered path that is, or passes through, a symlink; and a gathered file it cannot read, whose names it could not follow. A diff names the file a link leads to, never the link, so the gate could not match a change to that file even with the link listed. The check tests each leading part of the path as written for a link, before any `..` in it is resolved, and names the path. No path under `scripts/` is a symlink. A listed path that nothing reads is no failure: it costs a macOS run, never a missed one. The harness also checks that on the real tree the gathering finds exactly the input list, so a path that no self-test reads fails `lint-linux` until it leaves the list, and the list stays the self-tests' inputs and nothing else.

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
  - **The check** – `scripts/check-swiftlint-rules-fire.sh` builds a scratch tree from every `.swiftlint.yml` in the repository, each copied unchanged to its own path, and the fixtures under `scripts/swiftlint-rule-fixtures/`. SwiftLint applies a config in any folder to the files under it, so the canary copies them all: in a checkout, the configs git tracks; under any other root, the ones a search finds, with `.build`, `.git` and `.claude` skipped. Each fixture is a `*.swift.fixture` file at the path it mirrors (`Sources/TBDApp/Canary.swift.fixture`, `Tests/TBDAppTests/CanaryTests.swift.fixture`), and the canary places it at that path with `.fixture` dropped, because the rules' `included:` patterns and the nested configs choose files by path. It lints the tree with `--strict --no-cache --reporter json --benchmark`. The benchmark file SwiftLint writes, `benchmark_files_<time>.txt`, names every file it linted by absolute path, one a line; its log names a file only by its base name, which every nested fixture shares, and its report names only files with violations. A file is governed by the config in its nearest folder, and the canary fails, naming each miss, unless:
    - every rule a config names – the keys of its `custom_rules` and the entries of its `only_rules` – fires at least once on a fixture that config governs;
    - every fixture line marked `// canary: fires <rule>` fires that rule;
    - every fixture line marked `// canary: quiet`, a negative case, fires nothing. The negative cases are an `as!` cast in the folder of every nested config, which the root config's `force_cast` flags and each nested `only_rules` leaves out, so the cast fires if its folder's config stops applying; a `print` in `TBDDaemonTests`; a time limit in `TBDDaemonLiveTests`; and near-miss comments and strings;
    - every config governs at least one `fires` line;
    - SwiftLint linted every fixture. It lints only the files the root config's `included:` takes in, so a fixture for a new target whose folder is missing there is named first, as not linted, with that question, ahead of the misses it causes;
    - every config is in a form the canary reads: every line at column 0 a plain `key:`, a `-` entry of the key above it, or a document marker, `---` or `...`; `custom_rules` and `only_rules` as block YAML, each key unquoted at column 0; and no `child_config` or `parent_config`, which name files the canary neither copies nor reads. Any other line at column 0, such as a complex key `? only_rules`, could open a section SwiftLint reads and the canary would pass over. Another key's value may be a flow collection over several lines while those lines are indented. A line of it at column 0, its closing `]` or a continuation, is refused, though SwiftLint reads it: the canary reads a line at column 0 only as a key, and the refusal says to write that key in block style. A value is a flow collection when it starts with `[` or `{`; a bracket further in, as in `cache_path: .cache[local`, in a quoted string or in a comment is text. A collection behind a tag or an anchor, `!!seq [` or `&a [`, is not followed: its indented lines are passed over with its key, and a line of it at column 0 is held to the rule for column 0, which refuses a closing `]` there. `only_rules` and `custom_rules` meet the section checks wherever they stand, so no rule named in them is missed. `custom_rules` and `only_rules` in flow style are refused on any number of lines, because a rule named inside them would be missed. A leading UTF-8 byte order mark is read past, as SwiftLint reads past it. Each refusal names the file and line, the form the canary reads, and what to write instead;
    - SwiftLint exits 0 or 2 with a JSON report and a benchmark file, and its log carries no "Skipping enabled rule", no "was not found. Ignoring", which SwiftLint prints for a config it could not load, and no "is not a valid rule identifier".
  - **Which SwiftLint** – exactly one of `SWIFTLINT_IMAGE` and `SWIFTLINT_BIN` must be set. In CI the workflow sets the image, and the canary runs it as the lint step does: the tree mounted at its own path as the working directory, the image's entrypoint `swiftlint`. The tree is readable by any user and its top folder writable, so the image reads the tree and writes its benchmark file whichever user it runs as. `SWIFTLINT_BIN` names a local binary, for a developer's Mac. `SWIFTLINT_DISABLE_SOURCEKIT`, when set, reaches SwiftLint either way.
  - **Why it stays honest** – the configs are copied at run time, so the canary tests each rule as written. A rule added to a config with no fixture fails it, and so does a config with no planted line in its folder. So does a rule named in a nested config whose own `included:` keeps it out of that config's folder: such an entry can never fire. At `f5ac31b1a`, `Tests/TerminalCorpus/.swiftlint.yml` names two such rules, `no_raw_userdefaults_suite` and `no_sigpipe_disposition_in_tests`, whose `included:` patterns list every Swift folder under `Tests/` but that one. The change adds `TerminalCorpus` to both patterns, so every entry reaches its folder, and SwiftLint finds nothing new on the real tree.
  - **Its harness** – `scripts/check-swiftlint-rules-fire.test.sh` changes a copy of the configs and fixtures, or the SwiftLint the canary runs, and fails unless the canary fails each time and names the miss (see "Testing"). `lint-linux` runs it with the same image.
  - **Fixture placement** – the fixtures end in `.fixture`, so no Swift tool reads them where they live. The pre-push hook passes every changed `*.swift` file to SwiftLint by name, and naming a file skips the root config's `included:` and `excluded:` lists, so a `.swift` fixture anywhere in the tree would be linted and would block the push. The planted strings use placeholder names.
- **Developers** – the pre-push hook keeps running the developer's Homebrew `swiftlint`. The digest in `lint.yml` states CI's version.

### Python 3.9

The daemon layer check and the leftover-tmux-probe check hold their code to Python 3.9, the `python3` a Mac without Homebrew provides (Apple's 3.9.6), which the pre-push hook runs.
- **Source** – on Linux both checks run under a 3.9 installed by `uv` at a pinned `uv` version. In the trial, `uv` 0.9.5 installed CPython 3.9.24 in 2 s, and both checks printed the same output as on macOS.
- **The `uv` download** – the step fetches the release's `uv-x86_64-unknown-linux-gnu.tar.gz` from GitHub and runs nothing from it until `sha256sum -c` matches it against `UV_SHA256`, written in the workflow beside `UV_VERSION`. That value is the sha256 the release publishes beside the tarball, and hashing the downloaded tarball gives the same. A version bump replaces both.
- **Fallback** – `actions/setup-python` has no 3.9 for Ubuntu 26.04. It has 3.9.25 for `ubuntu-24.04`, which gave the same output in the trial, so that pairing is the fallback if `uv` stops offering 3.9.
- **The migration lint** – it runs under the runner's `python3`, as it does on the macOS runner.

### The two harness fixes

- **`scripts/lint-migrations.test.sh`** – the BSD `sed -i ''` at line 357 becomes `sed -i.bak`, plus a removal of the `.bak` file. BSD and GNU sed both read `-i.bak` as an in-place edit.
  - Linux: 109 of 109 pass.
  - macOS `/bin/bash` with BSD sed: the case it touches passes 5 of 5.
- **`scripts/sweep-scratchpads.test.sh`** – the BSD `date -r <epoch> +%Y%m%d%H%M.%S` at line 85 becomes a `perl` POSIX `strftime` of the same instant. Both systems ship `perl`. It passes 26 of 26 on Linux and on macOS.

Both harnesses run in `lint-linux`, whose failure fails the required `Lint`. In `script-harnesses` a red one would not block a merge, because `Script harnesses` is not a required check.

### Failing closed

Branch protection treats a skipped job as passed, and it matches the required check by name. Case by case:
- **The gate fails** – a step error leaves `macos` empty, because the answer is written last. `!= 'false'` holds, and `!cancelled()` lets `lint-macos` run after a failed dependency, so the macOS job runs. Its own result then decides the verdict, and the gate's red job shows in the run.
- **The gate writes nothing** – the same: an empty output runs the macOS job.
- **The macOS job gets no runner** – GitHub cancels it with zero steps, its result is `cancelled`, and the verdict fails. Only a run that needs the macOS job can meet this.
  - On a pull request, `Lint` blocks the merge until "Re-run failed jobs" re-runs `lint-macos` and the verdict.
  - On a push, the red `Lint` stays on that commit of `main`, and nothing requires a re-run. A later push that changes no input shows a green `Lint`, although no run on `main` has tested those inputs. The scheduled run tests them within a day.
  - On a scheduled run, see "When the macOS job runs".
- **The run is cancelled** – only a pull request's runs share a concurrency group. A newer push to the pull request cancels the older run. The verdict still runs, because of `always()`, and fails, and the newer run reports `Lint` for the new head. A waiting pull request run that a newer one replaces has started no job, so it reports no `Lint`. No other run is cancelled or replaced, because each has a group of its own.
- **A push starts no run** – GitHub starts no push run for a commit whose message asks to skip CI. The next push's diff starts from that commit, so no push run sees what it brought. The scheduled run covers it within a day.
- **A dependency fails** – a failed `lint-linux` or `lint-macos` fails the verdict. A skipped `lint-linux` fails it too, although `lint-linux` has no `if:` that could skip it.
- **A step is skipped by the default `success()`** – the verdict job's checkout and verdict steps both carry `if: ${{ always() }}`. Without that, a failed checkout would skip the verdict step, and a job whose steps were all skipped reports success. In `lint-linux` and `lint-macos` the steps carry `!cancelled()` so every check reports. A step skipped there still cannot pass Lint, because its job concludes `failure` once any step failed.
- **The workflow file does not parse** – no job runs, `Lint` never reports, and the pull request stays pending. Nothing merges past a broken `lint.yml`.

### What `Lint` means, and branch protection

A green `Lint` on a pull request's commit means three things:
- SwiftLint, with every custom rule shown live by the canary, found nothing.
- Every check and harness in `lint-linux` passed.
- The macOS self-tests either passed on that commit, or were skipped because the gate found none of their inputs among the pull request's changes.

On a commit of `main`, the third point reads against the push that made the commit. The self-tests passed on the merged tree, or the push brought none of their inputs. A skip means the commit's inputs are those of the commit before, so the self-tests' result is whatever it was there. That result shows on the commit where the self-tests last ran, not on the skipped one. A red or starved run is therefore followed by green `Lint` checks on later merges that change no input, until the next scheduled run, which runs the self-tests whatever changed, shows the red again or clears it.

A `Lint` on `main` blocks nothing, because branch protection judges pull requests. A red one is a signal about `main`, read in the Actions tab.

Branch protection needs no edit, for two reasons:
- It requires a check named `Lint`, and the verdict job carries that name. `test.yml`'s `lint` job is deleted in the same change, so no other job reports it.
- A `pull_request` run takes its workflow files from the pull request's merge commit. The change's own pull request therefore runs `lint.yml` and produces `Lint` from the verdict job, and it needs no admin merge.

## Effect

### Per pull request

Measured by replaying the rule over the 140 most recent merged pull requests (#1444–#1634), together with the Swift suite gate's `--classify` for the `test` job:
- **The macOS self-test job** – runs for 30 of 140 pull requests (21.4%).
  - Keeping the bash 3.2 checks on Apple's bash accounts for 2 of the 30: the two pull requests that changed `flake-fixer.yml`, one of which also changed `repair-spm-workspace.sh`. Two more changed `nightly-flake-stress.sh`, which is an input without those checks too, because `remote_verify.py` names it.
  - Without those checks the job would run for 28.
- **macOS jobs per pull request:**
  - With Lint on macOS for every pull request: 8 pull requests need one and 132 need two, 272 jobs in all.
  - With this design: 5 need none, 108 need one and 27 need two, 162 jobs in all, 40% fewer.

### Over all runs

From 2026-11-20 to 2026-12-10, 21 days, the `Test` workflow ran 368 times: 196 runs for pull requests, 109 for pushes to `main` and 63 dispatches. With Lint in `test.yml`, every one of them included Lint's macOS job: 368.

Under this design, estimated by applying the replayed share, 30 in 140, to pull request and push runs:
- **Pull request runs** – 196 × 30 / 140 = 42.
- **Pushes to `main`** – 109 × 30 / 140 ≈ 23.4.
- **Dispatches of `test.yml`** – none, because `test.yml` holds no Lint job.
- **Scheduled runs** – one a day, 21.
- **In all** – about 86 Lint macOS jobs instead of 368: about 282 fewer, 77%.

Two limits on the estimate:
- **The share is per merged pull request, applied to runs** – a pull request that changes an input may push more or less often than one that does not.
- **`lint.yml` also runs for pull requests based on another branch** – `test.yml` does not, so such runs are not among the 196. The stacked-PR guidance dispatches `test.yml` for them, and 62 of the 63 dispatches were on ordinary branches rather than the valve's `preflight/` refs. If each of the 62 stood for one such run, add 62 × 30 / 140 ≈ 13.3, about 100 in all, 73% fewer.

### Elsewhere

- **Linux time** – `lint-linux` took 117 s in one measured run, run 49063433270: the SwiftLint step 26 s with the image pull, the canary 1 s, the canary's harness 22 s with its 32 image starts, the Lint gate's harness 36 s, and every other step, with the gaps between steps, about 32 s together. The job's `timeout-minutes: 10` is about five times that run: a slow image pull or a slow runner does not reach it, and a wedged job still ends within ten minutes. In the same run the gate took 9 s and the verdict 6 s.
- **The remote verification valve** – it dispatches `test.yml`, so a dispatch spends one macOS job instead of two.

## Work the change carries

### Text that names or assumes the old job

Line numbers are those at `f5ac31b1a`. One rule decides which text changes:
- **Living text is rewritten wherever it names the old job.** Workflow and code comments, script headers, the `CLAUDE.md` files, the stacked-PRs skill and how-to docs describe the current layout, and readers act on them. Text that names only the `Lint` check stays, because the check keeps its name.
- **A spec is edited only where a sentence becomes false.** That is a sentence that says:
  - a step moving to Linux runs on macOS, or with Homebrew's SwiftLint or macOS's Python;
  - a self-test moving to the gated job runs on every pull request;
  - what the old job costs, or why Lint is not gated.

  A sentence that only names the job, as where a check runs or as a check that must pass or fail, stays. It holds for the `Lint` check, which still runs that work and still blocks the merge. A spec records its own decision, and a renamed job does not make it wrong.
- **Dated research notes are never edited.**

The edits:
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
  - **`scripts/lint-migrations.py:4`** – "Runs in the build-free `lint` CI job and the pre-push hook" names `Lint on Linux`.
  - **`scripts/remote_verify.py`** – lines 6–7 say `test.yml` "spends two per run, so roughly two runs fit". That becomes one macOS job per run. Lines 46–47 list lint among the jobs the `test` job does not wait on; lint leaves that list. Line 29's "two-run allowance" becomes one of the account's five macOS slots. Line 139 says the default "gets the sizing the spec measured"; it gets the two tickets the valve's spec sizes T against. Line 877 gives a SwiftLint violation as the example of a red run whose tests all passed, and the message at 827 names lint among such failures; they name a red script harness and "another job".
  - **`scripts/test.sh:212–215`** and **`scripts/test.test.sh:1884–1887`** – T=300 is "sized against remote capacity", against "a remote that sustains ~12 runs an hour". It is the valve's two dispatch tickets that sustain about 12 runs an hour, so each comment says T is sized against what those two tickets sustain.
  - **`scripts/remote-verify.sh:34`** and **`scripts/sweep-preflight-refs.sh:68`** – comments that count GitHub's allowance as two macOS jobs per `test.yml` run. Each names the account's five macOS slots, of which a `test.yml` run holds one.
  - **`scripts/test-remote-verify.py:697, 1091`** – comments that give a SwiftLint violation as the example of a red `test.yml` run whose tests all passed. `test.yml` runs no SwiftLint, so the example is a red script harness.
- **Configuration:**
  - **`.swiftlint.yml:380`** – "This rule also holds it in the lint job and the pre-push hook" names `Lint on Linux`.
  - **`.coderabbit.yaml:69–74`** – "CodeRabbit skips SwiftLint when a GitHub workflow already runs it, and `.github/workflows/test.yml` runs `swiftlint --strict` in the `lint` job". Whether CodeRabbit detects a SwiftLint that a workflow runs through `docker run` is not known, so the comment claims only what is: CI owns SwiftLint, which `Lint on Linux` runs from a pinned image, and a `tools.swiftlint` block would make the review bot appear to enforce a second, differently configured lint.
- **The stacked-PRs skill, `.claude/skills/stacked-prs/SKILL.md:68`** – "Dispatch tests for upper PRs … The resulting check runs … do satisfy main's required checks (`claude-review`, `test`, `Lint`)". A session following that text would wait for a `Lint` the dispatch never produces. It must say:
  - of main's required checks, a dispatch of `test.yml` produces only `test`;
  - `Lint` comes from `lint.yml`, which runs on every pull request whatever its base, as `phone.yml` does, so an upper pull request gets `Lint` without a dispatch;
  - dispatch `lint.yml` (`gh workflow run lint.yml --ref <branch>`) only to re-run it, and such a dispatch always runs the macOS self-tests.

  The root `CLAUDE.md` (line 28) only points to the skill and repeats none of this.
- **Living docs:**
  - **`CLAUDE.md:53`** – the valve's "300 is sized against GitHub's macOS concurrency". T is sized against what the valve's two dispatch tickets sustain, so the sentence names the valve's dispatch capacity.
  - **`CLAUDE.md:142`** – the fence harness, "wired into the `lint` CI job — edit a guard, edit its case". It runs in `Lint macOS self-tests` when a pull request or a merge changes the fence's inputs, and nightly. "Edit a guard, edit its case" stays.
  - **`CLAUDE.md:207`** – "the dedicated `lint` CI job and the pre-push git hook, both invoking a Homebrew-installed `swiftlint --strict`". CI runs the pinned image, in `Lint on Linux`, and the hook runs Homebrew's.
  - **`CLAUDE.md:219, 225`** – the `lint` job they name becomes `Lint on Linux`.
  - **`Sources/TBDDaemon/CLAUDE.md:139`** – "The Lint job runs the check under macOS's own `/usr/bin/python3`, Python 3.9". The check runs under a pinned Python 3.9 in `Lint on Linux`. The reason, the pre-push hook's `python3` on a Mac, stays.
  - **`Sources/TBDDaemon/Database/CLAUDE.md:205, 243`** – the migration lint and the raw-DDL SwiftLint rule hold "in the `lint` CI job and the pre-push hook". Both name `Lint on Linux`.
  - **`Tests/CLAUDE.md:211–212`** – the fence harness "runs in the `lint` CI job". It runs in `lint-macos` when a pull request or a merge changes the fence's inputs, and nightly.
  - **`docs/reclaim-build.md:117`** – "Both run in the `lint` job". Reclaim runs in `lint-macos`, sweep in `lint-linux`.
- **Specs:**
  - **`docs/specs/2026-08-16-remote-verification-valve-design.md`** – the capacity model counts two macOS jobs per `test.yml` run, so "roughly two concurrent runs" fit (62–64) and the valve is "sized at about two lanes" (66–67). It becomes: the account's five macOS slots are shared by all of its CI, a `test.yml` run holds one, citing this spec, and the valve's two dispatch tickets take at most two of the five, leaving three to pull-request, push and scheduled CI. The passage on consolidating the two jobs (83–85) goes, because the one-job case is the design. The sentences that derive from two runs follow:
    - **57** – "across both of its macOS jobs" drops the count.
    - **121** – "a queue two runs wide" names GitHub's queue, five macOS jobs wide and shared.
    - **124–132** – the heading and body say T is sized against what two tickets sustain, about twelve runs an hour, as measured.
    - **338** – the `TBD_REMOTE_VERIFY_SLOTS` knob says that at 2 the valve's runs hold at most two of the five slots, and that T is sized against two tickets.
    - **466** – "the two-run ceiling" names the remote ceiling.

    N=2, the 300 s default and every other knob stay as they are.
  - **`docs/specs/2026-10-25-skip-swift-suite-for-non-code-prs-design.md:121`** – the rejected alternative "Gating Lint the same way – Lint takes about 3 minutes … A docs-only Lint skip would need a second, narrower rule for little gain". It must state that Lint has its own gate rather than this rule, citing this spec. Lint's macOS part reads a different set of files: the build, install and test tooling scripts its self-tests run. This rule's skip list would run those self-tests for every Swift change and skip them for script changes they cover.
  - **`docs/specs/2026-08-19-migration-identifier-scheme-design.md:126–129`** – "That job builds nothing — it runs on `macos-26`, installs swiftlint from Homebrew, and already carries … the Rust archive staleness check". The job still builds nothing and still carries that check, but on Linux, with SwiftLint from a pinned image, citing this spec.
  - **`docs/specs/2026-09-23-release-pipeline-design.md:388`** – the account's macOS slots are "shared with `test.yml`'s two per run". They are shared with `test.yml`'s one per run and with Lint's macOS self-tests on the runs that need them, citing this spec.
  - **`docs/specs/2026-10-07-flake-autofix-design.md:1776`** – a flake-fix pull request's own CI "draws the same two macOS jobs as any PR's `test.yml` run". It draws the `test` job, plus Lint's macOS self-tests when the change touches what they test, citing this spec.
- **No edit, specs** – each only names the job, and stays true of the `Lint` check:
  - **`2026-10-25-skip-swift-suite-for-non-code-prs-design.md`, lines 13, 63 and 102** – "Lint and the Linux jobs run on every PR as before", "runs in the Lint job. Lint is never skipped", "its Lint job fails". The `Lint` check runs on every pull request, and the harness line 63 names runs in `Lint on Linux`, which nothing skips.
  - **`2026-09-04-quiet-pass-stall-watchdog-design.md:228`** – "the last step of the `lint` job, on macOS because …". It stays the last step of Lint's macOS job, on macOS for the same reason.
  - **`2026-10-07-flake-autofix-design.md:2183`** – "in the macOS `lint` job". It stays in Lint's macOS job, for the same reason.
  - **Where a check runs** – `2026-10-11-holder-transport-migration-design.md:812`, `2026-08-19-migration-identifier-scheme-design.md:222`, `2026-10-14-retire-polling-test-clock-design.md:92`, `2026-10-26-daemon-test-support-design.md:50`, `2026-10-30-daemon-layer-order-design.md:27` and `docs/superpowers/specs/2026-07-09-no-tui-scraping-guard-design.md:65`. Each check runs in `Lint on Linux`.
  - **Acceptance lines, a `lint` job that must pass or fail** – `2026-10-26-daemon-test-support-design.md:75, 79`, `2026-10-30-daemon-layer-order-design.md:133, 136` and `2026-10-30-helper-kernel-design.md:109`.
  - **`2026-10-25-pr-stack-link-design.md:82`** – "`python3 dispatch.py --self-test` must pass. The `lint` CI job runs it." The sentence is false on `main` whatever this change does. At `f5ac31b1a` the `Script harnesses` job runs the self-test (`test.yml:344`), and when the spec landed the `No committed implementation plans` job ran it. Neither is a required check. That defect is outside this change's scope.
- **No edit, living text that names only the check** – `docs/pr-merge-automation.md:17`, `docs/pr-review-gate.md:4`, `scripts/ci/phone-parts-needed.test.sh:976` and `.github/workflows/claude-review-v2/tests/test_workflow_structure.py:320` list the required checks by name, and `Lint` keeps its name.
- **No edit, "lint" as a word** – `.swiftlint.yml:1`, `scripts/lint-migrations.py:2`, `2026-07-24-test-hardening-design.md:163`, `2026-08-19-migration-identifier-scheme-design.md:167`, `2026-10-14-retire-polling-test-clock-design.md:84, 128` and `docs/superpowers/specs/2026-05-13-swiftlint-adoption-research.md:151, 426`. The step name "Lint SQL migrations" (`test.yml:125`) moves with its step.
- **No edit, dated research notes** – every mention in `docs/research/2026-11-07-phone-control/ci-layout.md`, among them line 312 ("Gating it is a follow-up"), and `phone-app-stack.md:270`.

### What reads `test.yml`'s job list

- **`scripts/remote_verify.py` and `scripts/test-remote-verify.py`** – no logic change.
  - The valve dispatches `test.yml` and judges the result from the `test` job's xUnit artifacts.
  - `failed_job_names` names whatever jobs failed.
  - The tests use "Lint" only as fixture data for that function.
  - Only text changes, as listed above: docstrings and one message in `remote_verify.py`, and two comments in `test-remote-verify.py`. The message keeps the words the tests assert on, "outside the test passes".
- **`scripts/nightly-flake-stress.sh` and `scripts/nightly-flake-stress.test.sh`** – no change. They parse the `scripts/ci/watched-test-pass.sh` invocations of the `test` job. No line of the `lint` job starts with that path; its watchdog step runs `watched-test-pass.test.sh`.
- **`scripts/ci/swift-suite-needed.test.sh`** – no logic change. Its drift and wiring checks read the `test` and `changes` jobs and `test.yml`'s top-level settings. The `lint:` jobs it mentions are inside its fixtures. Only its header comment changes, as listed above.
- **The flake fixer** – no change.
  - **The trigger** – `workflow_run` listens to the `Nightly` and `Test` workflows, and the new workflow is named `Lint`.
  - **`promote`** – it marks a `flakefix/issue-<N>` draft ready for review when the pull request's own `Test` run succeeds. The `Test` run does not include Lint, so a flakefix pull request can be marked ready while its `Lint` is red. Merging still needs `Lint`, and the reviewer who picks up a ready pull request sees the red check, so `promote` stays as it is. Waiting for the `Lint` workflow as well is a follow-up, should a ready-but-red flakefix pull request ever cost someone time.
- **`scripts/ci/phone-parts-needed.test.sh`** – no change. Its `test_required_names_are_not_reused` checks only the phone workflows. The Lint gate's harness carries the same check for `Lint`.
- **`.github/workflows/claude-review-v2/tests/`** – no change. The structure tests check the `claude-review` name only.

## Testing

Two harnesses, both run by `lint-linux` on every pull request, and the change's own pull request.

`scripts/ci/lint-macos-needed.test.sh` holds the gate's cases, in the style of `swift-suite-needed.test.sh` and `phone-parts-needed.test.sh`. It uses scratch git repositories, one case per branch, and every guard is mutation-checked: each case runs against the code and against a copy with the guard removed, and a mutation whose text does not occur exactly once in its file fails the run. `lint-linux` runs it under bash 5, and `lint-macos` under Apple's bash 3.2.

- **The rule, through `--classify`:**
  - docs only, false;
  - a Swift file under `Sources/TBDApp/`, false;
  - `.github/workflows/test.yml`, false;
  - a self-test harness (`scripts/update.test.sh`), true;
  - a script a harness runs (`scripts/dsym-prune-lib.sh`), true;
  - a text-read file (`docs/updating.md`, `Package.swift`), true;
  - a bash 3.2 input (`.github/workflows/flake-fixer.yml`, `scripts/ci/swift-suite-needed.sh`), true;
  - `lint.yml` and the gate's own files, true;
  - one input among paths that are none, true;
  - an empty input or one of blank lines, true; an unterminated last entry, judged; NUL-separated input, read as NUL-separated.
- **The rule on a pull request, in scratch repositories with rename detection on:**
  - docs only, false; a harness change, true;
  - a rename of an input into `docs/`, true;
  - an empty diff, true;
  - a `BASE_REF` that is empty or does not resolve, true;
  - a `git diff` that prints a path that is no input and then fails, true;
  - a change that lands on the base after the pull request forked, not counted;
  - a stacked pull request, judged against its own base;
  - the merge commit a `pull_request` run checks out, false for a docs-only pull request.
- **The rule on a push, in scratch repositories with `PUSH_BEFORE`, `PUSH_AFTER` and `PUSH_FORCED` set:**
  - a push that changes an input, true;
  - a push that changes none, false;
  - a push of several commits, where only an earlier commit changes an input, true;
  - a push that moves an input into `docs/`, true;
  - an all-zeros `PUSH_BEFORE`, true;
  - a `PUSH_BEFORE` that is empty or does not resolve, true;
  - a `PUSH_BEFORE` that is a branch name or an abbreviated commit name, true;
  - a `PUSH_AFTER` that does not resolve, true;
  - a forced push, true, even when no input changed;
  - a `PUSH_FORCED` that is neither `true` nor `false`, true;
  - an empty range, true;
  - a `git diff` that prints a path that is no input and then fails, true.
- **Every other case:**
  - a `schedule` event, true;
  - a `workflow_dispatch` event, true;
  - an unknown, empty or unset event, true;
  - an unwritable step summary, true;
  - no scratch directory for the paths, true;
  - the answer written once and last;
  - with `GITHUB_OUTPUT` unset, the answer on stdout, and an exit of 1 when stdout is closed;
  - an unknown argument, or an extra argument to any mode, 64 with nothing written;
  - `--list-inputs` prints the list.
- **The verdict, through `NEEDS` fixtures:**
  - Passes:
    - Linux and macOS success.
    - Linux success, macOS skipped, gate success with `false`.
    - Linux and macOS success after a failed gate.
  - Fails:
    - macOS skipped with an empty answer;
    - macOS skipped with `true`;
    - macOS skipped after a failed gate that answered `false`;
    - macOS skipped on a gate answer that is not exactly the string `false`;
    - macOS cancelled;
    - macOS failed;
    - Linux failed;
    - Linux skipped;
    - a fourth job in `NEEDS`, or one of the three missing;
    - `NEEDS` not one JSON object;
    - no `jq`.
  - The step summary names the decision and each job.
- **The drift check:**
  - On the real tree it finds nothing missing, and gathers exactly the input list.
  - Mutations on a copy of the tree fail it, naming the path:
    - a harness that runs a new script;
    - a script a harness runs that loads a new library;
    - `restart.sh` naming a new script, and `remote-verify.sh` naming a new Python file;
    - a harness that runs a script through `scripts/../`, named by the path it resolves to;
    - a harness that reads a new repository file through `$REPO_ROOT/`, `$HERE/../`, `"$REPO_ROOT"/`, `"${REPO_ROOT}"/`, `"$HERE"/../` or `"${HERE}"/../`;
    - a new entry in flake-bash32's `MACOS_SCRIPTS`;
    - flake-bash32 reading a second workflow through `$ROOT/`, or running a new helper through `$HERE/`;
    - a harness that runs a script that is a symlink, one under a symlinked directory by its full path or its bare name, or one through a symlink and `..`, run or read through `$HERE/`, each fails even with its path on the list, naming the path as written;
    - a gathered script that cannot be read.
  - Controls pass: a script named only in a comment, and a library that names a file through `$REPO_ROOT/`.
  - The canary and its harness run in `lint-linux`, so neither is a root and neither is a macOS input.
- **The wiring, pinned as written** – no fixture can evaluate a GitHub expression, so the harness checks the lines themselves:
  - `lint-macos`'s `needs: changes` and its exact `if:`;
  - the verdict job's `needs:` list, its `if: ${{ always() }}`, `if: ${{ always() }}` on each of its steps, and its `--verdict` command;
  - the `macos` output taken from the step with `id: decide`, which runs the gate;
  - that step's `env:`, with `EVENT_NAME`, `BASE_REF`, `PUSH_BEFORE` from `github.event.before`, `PUSH_AFTER` from `github.sha` and `PUSH_FORCED` from `github.event.forced`, and a `run:` that is exactly `bash scripts/ci/lint-macos-needed.sh`, with no `${{` in it;
  - the gate's checkout with `fetch-depth: 0`;
  - no `paths:` filter, and the four triggers, with `push` limited to `main`;
  - the concurrency group keyed by pull request number or else by `github.run_id`, and `cancel-in-progress` only for pull requests;
  - `!cancelled()` on every check step in the two part jobs;
  - `lint-linux` with no `if:` and no `needs:`, running both gates' harnesses, the canary and the canary's harness, with neither canary step choosing its own SwiftLint;
  - `lint-macos` running flake-bash32 and both gates' harnesses under `/bin/bash`;
  - `lint-macos`'s shape, by allowlist: its keys, the checkout first, and every other step a `name:`, `if: ${{ !cancelled() }}` and one `run:` of `bash` or `/bin/bash` and a plain script path. Mutations fail it: a step's `env:` setting `BASH_ENV`, a step's `shell:`, a `working-directory:`, a step using a local action, an argument after the script, a script path that ends in `.` or has a `..`, `.` or empty segment, a multi-line `run:`, a job-level `env:` or `defaults:`, and a checkout of another ref;
  - the workflow's top-level keys, exactly `name`, `on`, `concurrency`, `permissions`, `env` and `jobs`, with `SWIFTLINT_IMAGE` alone in `env:`. Mutations fail it: a top-level `BASH_ENV`, and a top-level `defaults:`;
  - the `uv` step's `UV_SHA256`, 64 hex digits written in the workflow, and the first four lines of its script, as written: `set -euo pipefail`, the `cd`, the download, and the check. The check is then a command of its own at the script's top level, where nothing opened on an earlier line can wrap it, so a mismatch stops the step before anything unpacks or runs the download. Anywhere in the step, no `set` turns errexit off, with `+e` among its flags or `+o errexit`, no line names `errexit`, and nothing is piped into a shell.
    - **Mutations fail it** – the check removed; the tarball unpacked before the check; the sha256 read from a variable outside the workflow; an install script piped into `sh`; the check followed by `|| echo`, made an `if`'s condition, negated with `!`, run in a subshell followed by `|| true`, or wrapped by an `if` opened on the line before it; and `set +e`, `set -u +e` or `set +o errexit` after the check.
    - **What it costs** – another sound form of the check, such as `if ! …; then exit 1; fi`, fails it too. The step's comment says the four lines are pinned;
  - SwiftLint run with `--strict` from an image pinned by tag and digest;
  - a `timeout-minutes` on every job, and no `continue-on-error` anywhere;
  - exactly one job across `.github/workflows/` that could report as `Lint`, in any case: the verdict in `lint.yml`. Branch protection matches the name a job reports with, its `name:` as GitHub evaluates it or else its id. So the harness reads every `.yml` and `.yaml` file there, dotfiles included, job by job: the ids under `jobs:` and each job's own `name:`, at any indentation, with keys and names quoted or not. Step names and the keys nested inside a job are not read. A line that starts `- ` at a job's key indentation is an entry of the key above it, a sequence written flush with its key the way GitHub's starter workflows write `steps:`, and is skipped. A blank name, or a plain null such as `~`, counts as none, so the job is read by its id. Comment lines are skipped, and CR LF line ends and a tab after a key's colon are read.
    - **What it cannot read for certain fails it** – a workflow with no `jobs:` block mapping, a job that is not one, a job id or key it cannot spell, keys merged into a job, a job with two names, and a name that is a block scalar, starts on the next line after nothing or after only a comment, does not close on its own line, goes on past its line, carries a tag, anchor or alias, or holds an escape. YAML folds a deeper line after a name into it, past blank and comment lines, so `name: Lint` over a deeper `verdict` reports as `Lint verdict`, and `name: Li` over `nt` as `Li nt`. A job whose name cannot be read is told as that alone. A workflow file it cannot read, or a link that leads nowhere, fails naming the file.
    - **Evaluated names** – a name with `${{ }}` in it passes only when its text outside the expressions holds a character other than a space and l, i, n or t in any case. The evaluated name keeps that character, and `Lint` has none. A literal prefix alone rules nothing out, since `L${{ 'int' }}` is `Lint`, and a string inside an expression may hold `}}`, so strings are skipped when finding where an expression ends. On the real tree the one evaluated job name is `test.yml`'s `Flake bot harness (${{ matrix.harness }})`, which passes.
    - **What a failure says** – the check runs on every pull request, often for an author who has never read the harness, so each finding names its file and line and ends with what to change:
      - a second job that reports as `Lint`, by its name or, with no name, by its id: branch protection reads the required check by job name, and only `lint.yml`'s verdict may carry it, so the job takes another name;
      - an evaluated name that could be `Lint`: the name is built at run time, so the self-test cannot prove it differs, and the fix is to keep a literal character other than a space or l, i, n or t outside the expression, as in `Tests (${{ matrix.os }})`;
      - a form the reader cannot read: it reads a name written `name: Text` on one line, in a job written as a block mapping under a block mapping `jobs:`, so the job is written that way, or the reader in `scripts/ci/lint-macos-needed.test.sh` is taught the form;
      - a workflow file it cannot read: every workflow GitHub runs is read, so the file is made readable;
      - no verdict: it reports the required check by its name, so it is named exactly `Lint`.
    - **Valid forms it refuses** – each fails with the guidance for a form it cannot read, apart from the last:
      - a double-quoted name with escaped quotes, such as `"Build \"fast\""`;
      - a flow sequence over several lines whose closing `]` sits at the key's indentation;
      - an anchor on a job id, as in `build: &b`;
      - a plain name folded onto a second line;
      - a name that is only an expression, such as `${{ matrix.name }}` or `${{ format('Build {0}', matrix.os) }}`, which fails with the guidance for an evaluated name.
    - **Ordinary workflows it reads** – realistic workflows run through the reader found no false failure, and the one valid form among them it refuses is a name folded onto a second line. They held `on:` as a list, a mapping, and a sequence written flush with its key; `permissions:`, `env:` and `defaults:` at the top and in a job; `strategy.matrix.include` at either indentation; `services:` and `container:`, as a mapping and as a scalar; `if:` with `${{ }}`, folded or continued onto a second line; `concurrency:` in a job; `run: |` blocks holding `name:`, `jobs:` and `lint:` lines; job `outputs:` and `environment:` with a `name:`; `with:` maps holding `name`; comments at every indentation; reusable-workflow jobs; quoted keys and ids; anchors and aliases inside a job; four-space indentation; flow collections closed deeper than their key; trailing blanks; and CR LF line ends.
    - **Passes** – an unchanged copy of the directory; a new workflow with a step named `Lint SQL migrations` and a job keyed `lint-extra`; a step named exactly `Lint`; a job output keyed `lint`; an evaluated name whose text rules `Lint` out; `steps:`, `needs:` and `runs-on:` entries written flush with their key; CR LF line ends; a job keyed `probe` with an empty name; and a job keyed `lint` named `"null"`, quoted, which is text.
    - **Fails** – a new workflow with a job named `Lint` at four-space indentation, under a quoted `"name"` key, with a trailing comment, after a tab, with CR LF line ends, in a flow mapping, in a dotfile or in a `.yaml` file; a job keyed `lint` or `LINT` with no name, and one keyed `lint` whose name is `""`, `''` or `~`; a job named `'lint'`, quoted; a job named `${{ 'Lint' }}`, from a matrix that holds `Lint`, `L${{ 'int' }}`, or by an expression with `}}` inside a string; a `name:` that holds only a comment, with `Lint` on the next line; the verdict's name going on past a blank line to a deeper line, and another job's past a comment, each told as that alone, as is a job keyed `lint` named by a block scalar; a workflow file that cannot be read, and one that is a link leading nowhere; each form it cannot read, naming its file and line; the verdict renamed; and the verdict renamed beside a job keyed `lint` and named `Lint` in another workflow. One case of each kind of finding checks the guidance it ends with.

`scripts/check-swiftlint-rules-fire.test.sh` holds the canary's cases. It runs the canary under the bash that runs the harness, so `/bin/bash` tests it under bash 3.2, and with whichever SwiftLint it is given: `lint-linux` gives it the workflow's image, and with neither variable set it takes the `swiftlint` on `PATH`. A case that changes the canary's inputs changes a copy of the configs and fixtures and passes it with `--repo-root`. The canary searches a copy for configs, except in the one case that makes the copy a git repository.
- **Passes** – the checkout's configs and fixtures, listed as the configs git tracks; an unchanged copy, listed by a search; and that copy with configs under `.build` and `.claude`, which the search skips. With its rules read, a nested config between a `---` and a `...` marker, and one with another key's flow list over indented lines ahead of its `only_rules`, and two with brackets ahead of their `only_rules` that open no collection: inside a plain value, inside a quoted string, in a flow list and on its own, and in a comment.
- **Fails, naming the miss:**
  - a fixture removed, naming its rule;
  - a nested target's fixture removed, naming its config;
  - a config in `Sources/TBDDaemon` that disables the custom rules, naming the planted line it silences;
  - in a git repository, a tracked config in a folder below a test target with no fixture, naming it, while an untracked config there is left out;
  - a root `child_config` and a nested `parent_config`, naming the key, and for the first quoting SwiftLint's "was not found. Ignoring";
  - a custom rule added to the root config with no fixture;
  - an unknown rule added to a nested config's `only_rules`, quoting SwiftLint's "is not a valid rule identifier";
  - a rule added to a nested config's `only_rules` whose own `included:` keeps it out of that folder;
  - a rule a nested config names and its fixture does not plant, in a config that starts with a byte order mark right in front of `only_rules:`, and in one whose `only_rules` entries sit at column 0, naming the rule, so each form is read;
  - a fixture for a new target, with its own nested config, whose folder the root config's `included:` lacks, named first as not linted; with the folder added to `included:`, the copy passes;
  - a planted line that stops firing while its rule fires elsewhere;
  - a nested config removed, naming the cast in its folder, and every nested config removed, naming the cast in each folder;
  - a near-miss comment turned into code;
  - SwiftLint run with `SWIFTLINT_DISABLE_SOURCEKIT=1`, quoting the skip;
  - a SwiftLint that exits 1 with no report;
  - a SwiftLint that exits 0 with an empty report and writes no benchmark file;
  - config forms the canary does not read, each naming the line and what to write instead: a flow-style `only_rules`, a quoted `only_rules` key, a config indented as a whole, an `only_rules` and a `custom_rules` entry it cannot read, `only_rules` written as the complex key `? only_rules`, `only_rules` as a flow list and `custom_rules` as a flow mapping over several lines, each refused once, another key's flow list closed at column 0 or continued there, and a flow list behind a `!!seq` tag closed at column 0.- **Exits 2** – neither variable set, both set, a `SWIFTLINT_BIN` that does not exist, an unknown argument, and a `--repo-root` with no `.swiftlint.yml`.

The change's own pull request:
- Its run must show `lint.yml`'s four jobs, the gate answering `true` (the pull request changes `lint.yml`), `lint-macos` running, and `Lint` passing.
- It must show `test.yml` with no `lint` job.
- Before it merges, the gate's `--classify` replays the 140 merged pull requests above and must pick the same 30.

## Rollout

There is no feature flag. This is CI wiring with no product behaviour, and reverting the one pull request restores `test.yml`'s `lint` job and removes `lint.yml`, with branch protection untouched.

What to watch after the merge:
- **The first pull request the gate answers `false` for** – `lint-macos` skipped, the verdict passing, `Lint` green. The gate's step summary names each file.
- **The first pull request the gate answers `true` for** – `lint-macos` runs and the verdict reads its result.
- **The first failing self-test** – `Lint` red, and the verdict's summary names `lint-macos`.
- **The first pull request whose `lint-macos` gets no runner** – `Lint` red. "Re-run failed jobs" re-runs `lint-macos` and the verdict, and `Lint` turns green.
- **A merge the gate answers `true` for** – the change's own merge is one, because it changes `lint.yml`. The gate's step summary lists the push's files with the inputs marked, and `lint-macos` runs on the merged tree.
- **A merge the gate answers `false` for** – the summary lists the push's files and marks none as an input, `lint-macos` is skipped, and `Lint` on that commit of `main` is green.
- **The first scheduled run** – `Lint` appears on `main`'s latest commit, with `lint-macos` run whatever changed, and the run is listed under the `schedule` event in the Actions tab.

## Risks

- **A SwiftLint without SourceKit passes a clean tree** – the canary fails unless every rule fires under every config that names it, and the digest pin keeps the image from changing under the check.
- **SourceKit on Linux classifies some future construct differently from Xcode's** – the custom rules' `match_kinds` would then differ. Parity rests on 26 planted cases and 2425 clean files. The canary catches a change in its planted cases. A difference in real code shows as a disagreement between CI and a developer's pre-push run.
- **A rule's path patterns stop matching the real tree** – the canary checks each rule only at its fixtures' paths, at least one under each config that names it. It proves that SwiftLint's rule engine runs the custom rules and that each config's rules are wired to its folder, not that each rule's `included:` and `excluded:` patterns still match the real tree. An `included:` narrowed so that it misses a real target, or an `excluded:` that matches only the CI checkout's absolute path, passes the canary and silences the rule. Only review of the config change catches it.
- **The image goes away or fails to pull** – `Lint` goes red, never green, and a re-run retries.
- **`uv` stops offering 3.9, which is past end of life** – the install step fails red. Fall back to `ubuntu-24.04` with `actions/setup-python` 3.9.
- **`ubuntu-latest` moves** – Ubuntu 26.04 brought uutils coreutils and sudo-rs. Every portable step passed on it. A later image that breaks a step turns `Lint` red on the next pull request, or on the scheduled run.
- **The input list misses an input** – the drift check reddens `Lint on Linux` on the pull request that adds the dependency. An input the gatherer cannot see is caught by the next scheduled run, or sooner by a merge that changes a listed input.
- **A `macos-26` image change breaks a self-test** – for example `plutil`, `cp -c`, BSD `stat`, `ps` or `script`, `sample`, or Apple's bash. The scheduled run catches it within a day, unless a pull request or a merge that runs the self-tests catches it first.
- **Content alone sends a gate's harness down a path bash 3.2 cannot run** – for example a `test.yml` change, which is not an input of the harness's macOS run. The harness's Linux run passes under bash 5, the gate does not start the 3.2 run for that change, and the next scheduled run shows the failure.
- **A merge's self-test run goes red or gets no runner, and later merges change no input** – those merges show a green `Lint` on `main` while the self-tests' standing result there is red or missing. The red run stays visible on its own commit and in the Actions tab, and the scheduled run shows the result again within a day.
- **The scheduled run gets no runner, or GitHub drops it** – what only that run can see goes unseen for another day. It shows as a failed or missing run under the `schedule` event, and the run after it tries again.
- **A pull request that needs `lint-macos` still depends on a macOS runner** – this design cuts how often Lint needs one, not what happens when none comes.
- **Changing a pull request's base does not re-run `Lint`** – with no `types:` given, a `pull_request` workflow runs on `opened`, `synchronize` and `reopened`. A change of base is an `edited` event, so a retargeted pull request keeps a verdict judged against its old base until its next push. The push rule on `main` judges every merge again, by what it brought. `phone.yml` has the same property.
- **A branch cut before `lint.yml` existed** – a run uses the workflow files at its event's commit, and for `pull_request` that is the merge commit of the head into the base. A pull request based on `main` therefore runs `lint.yml` from its next push or reopening, even when its head predates the file. A stacked pull request whose base branch also predates it has no `lint.yml` in that merge commit, so it gets no `Lint` until it is restacked onto a base that has one. Retargeting it to `main` is an `edited` event and starts nothing, so until its next push it shows `Lint` as expected and never reported.

## Not verified in the trial

- **No macOS runner ran anything.** The macOS figures come from CI history: 45 successful Lint jobs between 2026-12-08 and 2026-12-11, and job 150208850471 of run 48848877833.
- **The planted-tree comparison was local.** It used SwiftLint 0.65.1 on a Mac, not on the `macos-26` runner image.
- **`SWIFTLINT_DISABLE_SOURCEKIT` was tested locally only.** It ran with the macOS binary on one planted file, not in the image.
- **The migration-harness fix was checked on macOS only on fixture cases** (106 of 106). Three cases read the real tree and need a git checkout with `origin/main`; they pass on Linux.
- **The trial ran none of the new pieces.** It ran the steps they wrap, not the gate, the verdict, the drift check with its path-literal rule, the canary, the two new harnesses or `lint.yml` itself. The harnesses run the new pieces against fixtures. On a runner, the evidence is two measured runs of `lint.yml`, both green:
  - run 49055190920, on a tree holding the gate, the verdict, the drift check, the canary, both harnesses and `lint.yml`;
  - run 49063433270, on a tree that also holds the harness's job-by-job reader of every workflow and its symlink refusal; "Elsewhere" takes `lint-linux`'s time from this run.
- **The 30-of-140 share is a replay.** It replays merged pull requests' file lists, not runs. The run-mix figure of about 86 applies that share to runs, and it leaves out pull requests based on another branch.
- **GitHub behaviour is as documented, not observed.** This covers:
  - a waiting run replaced by a newer one in its concurrency group;
  - the failure notification for a scheduled run going to whoever last changed the cron line;
  - delayed and dropped scheduled runs;
  - skip-CI instructions in a commit message starting no push run.
- **Runner supply at 09:30 UTC is unknown.** From 2026-11-20 to 2026-12-10 every `Test` job that got no runner queued between 14:00 and 05:00 UTC. The repository queued almost no macOS jobs between 06:00 and 14:00 UTC, so the data cannot say whether a runner is easier to get at 09:30.
- **Whether CodeRabbit runs SwiftLint itself.** `.coderabbit.yaml` has no `tools.swiftlint` block, and its comment claims only that CI owns SwiftLint. Whether CodeRabbit runs its own SwiftLint when a workflow runs SwiftLint through `docker run` is not known. Any SwiftLint findings it posts come from its own run, and `Lint` stays the check that blocks a merge.

## Rejected alternatives

- **The four jobs inside `test.yml`** – the macOS job would run for 33 of the 140 pull requests instead of 30, because every edit to `test.yml` changes the file that defines the job. A remote verification dispatch of `test.yml` would spend two macOS jobs. And `test.yml` cancels in-progress runs on `main` too, so an `always()` verdict would turn every superseded `main` run's `Lint` red, and the push that run was judging would be judged by nobody.
- **Bash 3.2 built on Linux** – a trial built GNU bash 3.2.57 on the runner and bound it over `/bin/bash`. It passed 34 of 34 flake-bash32 checks and 139 of 139 suite-gate cases, and it is still the weaker proof:
  - **It needs root** – binding over `/bin/bash` needs a private mount namespace (`sudo unshare --mount`). The flake fixer's steps re-exec `/bin/bash` by absolute path, so pointing `FLAKE_BASH32` at the built binary leaves one mutation case running under bash 5 (33 of 34).
  - **sudo-rs ignores `-E`** – Ubuntu 26.04's `sudo` is sudo-rs, which drops the environment, so every input has to be passed as an argument.
  - **It is not Apple's build** – GNU 3.2.57, compiled by GCC 15 under `-std=gnu89 -fpermissive`, is not Apple's patched 3.2.57. A pass proves compatibility with a different binary.
  - **It costs about 100 s** – the build takes 102–108 s uncached. A cache removes that and adds a moving part.
  - **The no-root fallback checks a different workflow** – pointing the fixer's re-execs at the built bash, in a copy of `flake-fixer.yml`, passes 34 of 34, but the copy is not the workflow that runs.
- **SwiftLint's standalone Linux binaries** – the release's `swiftlint-static` skips the custom rules and `statement_position`: 1 violation of 26 on the planted tree, and a pass on a clean one. In SwiftSyntax mode it crashes ("SourceKit is disabled by configuration"). The release's dynamic binary needs `libxml2.so.2`, which Ubuntu 26.04 does not ship.
- **The macOS self-tests on every push to `main`** – the gate would answer `true` for a push without reading its diff, as the two existing gates do.
  - **What it would add** – an input the drift check cannot see, or a runner-image change, would show red at the merge that meets it, instead of at the scheduled run within a day.
  - **What it would cost** – a macOS job on every merge. Over the 368 runs above, every one of the 109 pushes would run the self-tests instead of about 23, so Lint would spend about 172 macOS jobs (42 + 109 + 21) instead of about 86. A push whose job gets no runner leaves a red `Lint` on `main` that nothing requires anyone to re-run.
  - **Why not** – a merge that changes no input cannot change the self-tests' result. Most of those runs would repeat a known answer, to catch sooner what the scheduled run catches within a day.
- **The macOS self-tests only nightly** – a pull request that breaks an installer or the test fence would merge green, and `main` would learn a day later, after the author had moved on. The self-tests exist to stop that at review.
- **A skip list for the gate** – it would have to name every path the self-tests do not read, which is nearly the whole repository, and it would run the macOS job for every new top-level file. The self-tests' inputs are a small, gatherable set, and the drift check keeps an input list complete.
- **One gated macOS job per harness group** – a pull request touching two groups would take two macOS runners. The installer harnesses dominate both the time (416 of about 600 s) and the share: 26 of the 28 pull requests that change a self-test input change an installer input. Splitting saves little.
- **One gate for Lint and the Swift suite** – the two read different files. A single rule would either run Lint's macOS self-tests for every Swift change or skip them for the script changes they cover.
- **Moving the Swift suite to Linux** – out of scope. The suite exercises AppKit and Darwin APIs, and where it runs is a separate decision.
