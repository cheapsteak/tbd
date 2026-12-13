"""Remote verification valve: verify this commit on GitHub instead of holding
the machine-global build slot.

THE TICKET POOL IS LOCAL ON PURPOSE. Every contender runs on this one laptop,
so a local lock file can bound how many remote runs exist at once with no
distributed consensus anywhere. GitHub caps five concurrent macOS jobs per
account, shared with all of the account's other CI, and a `test.yml` run spends
one; without this bound every queued lane would dispatch at once into a queue
TBD cannot observe, prioritise, or abandon.

That bound is only as strong as the slot count every lane reads, and it is worth
stating honestly rather than claiming the pool arbitrates capacity outright: a
lane probes tickets 1..N for its own N, so a lane configured higher than its
siblings takes tickets they never look at and the effective pool is the largest
N any lane configures. `configured_slots` is where that constraint is bounded,
and why the setting has a ceiling.

The ticket is an flock rather than a hand-rolled occupancy file: the kernel
releases it when this process exits by any means, so a ticket cannot outlive its
run and needs no sweep. It is held in python rather than the shell because macOS
ships no `flock(1)` and `/bin/bash` here is 3.2, which cannot allocate the file
descriptor such a lock would need.

That last constraint decides the whole split with `scripts/remote-verify.sh`.
The shell front-end answers "should we, and against which ref" — preconditions
and ref choice — and then `exec`s this module, which holds one ticket for the
entire remote round trip: push, dispatch, correlate, wait, render. A subshell
that returned early would drop the ticket while its run was still holding one
of the account's five macOS slots.

PUSHING HAPPENS HERE, AFTER THE TICKET, and not in the front-end. A ref pushed
before a ticket was granted is a durable resource created for a run that never
happened; taking the ticket first means the only refs that exist are ones a
dispatch was authorised for. The only ref this module will move is an inert
`preflight/*` one — `push_ref` refuses anything else, and says why there.

THE VERDICT IS READ FROM STRUCTURED RESULTS, NEVER FROM THE JOB LOG. One failed
run of `test.yml` produces 5.3 MB across 32,228 lines in which parallel passes
interleave and compiler diagnostics print source context that reads exactly like
test output; two extraction attempts over a real failed log both named the wrong
failure. So the workflow uploads xUnit XML and this module parses it. The same
files carry the run's population, which is why a green run downloads them too:
the verdict a caller reads is `Test run with N tests`, and N has to come from
somewhere that cannot make it up.

A FAILED RUN IS NOT THE SAME CLAIM AS A FAILED SUITE. `test.yml` holds jobs the
test job does not wait on — the committed-plans guard, the script harnesses,
the review-script tests among them; it waits only on the Swift suite gate,
which on a dispatched run always lets it run — plus cache bookkeeping steps
that can fail without stopping the tests, and the setup and build steps ahead
of the first `scripts/test.sh`, checkout and the build among them, any of
which can stop the run before a test starts; and `scripts/test.sh` runs none
of that locally.
So a red run only becomes a red suite if its results say so:
`verdict_from_results` decides that, on the red path, for both subcommands.
"""

from __future__ import annotations

import argparse
from collections.abc import Callable, Iterator, Mapping, Sequence
import contextlib
from dataclasses import dataclass
import fcntl
from html.parser import HTMLParser
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


SLOTS_SETTING = "TBD_REMOTE_VERIFY_SLOTS"
DEFAULT_SLOTS = 2
# The ceiling on that setting: GitHub's own per-account macOS job concurrency.
# See `configured_slots` for why a per-lane setting needs one at all.
MAX_SLOTS = 5

WORKFLOW_FILE = "test.yml"
RESULTS_ARTIFACT = "xunit-results"
DEFAULT_REMOTE = "origin"
# The one namespace this driver may move. `scripts/remote-verify.sh` builds the
# ref and `push_ref` enforces the namespace; see its docstring for why nothing
# else is pushable.
INERT_NAMESPACE = "preflight/"

# Exit codes, and the contract every caller reads.  78 is the one that matters:
# it means "no verdict, go back to the local queue", which is what keeps the
# valve an optimisation rather than a gate.
EXIT_PASSED = 0
EXIT_FAILED = 1
EXIT_REFUSED = 78

# Poll cadence and bounds.  Every one is overridable so the harness can drive
# the same code paths without waiting on a wall clock.
POLL_SETTING = "TBD_REMOTE_VERIFY_POLL_SECONDS"
DEFAULT_POLL_SECONDS = 10.0
CORRELATE_SETTING = "TBD_REMOTE_VERIFY_CORRELATE_SECONDS"
DEFAULT_CORRELATE_SECONDS = 180.0
RUN_SETTING = "TBD_REMOTE_VERIFY_RUN_SECONDS"
# The observed worst-case remote run is 32 minutes; 45 leaves room without
# letting a wedged run hold a dispatch ticket indefinitely.
DEFAULT_RUN_SECONDS = 2700.0
# EVERY SUBPROCESS IS BOUNDED, because the bounded waits above only check their
# deadline *between* calls: a `gh` that never returns would hold a dispatch
# ticket past every timeout here, and with two tickets, two of them wedge the
# valve for the whole fleet.  The bound is per call and generous — a push of a
# cold repository and an artifact download both live under it.
COMMAND_SETTING = "TBD_REMOTE_VERIFY_COMMAND_SECONDS"
DEFAULT_COMMAND_SECONDS = 300.0

# A command that timed out or could not be started reports a status rather than
# an exception, so the ordinary "this call failed" refusals name it.  124 is the
# shell's convention for a timeout and 127 for a missing program.
STATUS_TIMED_OUT = 124
STATUS_NOT_RUNNABLE = 127

# THE REQUESTER IS WATCHED FOR THE WHOLE ROUND TRIP, on the same reasoning as
# `scripts/swift-safe`: the chain here is test.sh -> remote-verify.sh -> exec
# python3, so a killed agent session leaves this driver holding a ticket for up
# to `DEFAULT_RUN_SECONDS` with nobody left to read the verdict.  Set to "1" for
# a deliberately detached run.
ALLOW_ORPHAN_SETTING = "TBD_REMOTE_VERIFY_ALLOW_ORPHAN"

# A red run naming three thousand tests is the 5.3 MB problem again in a
# smaller font, so the render is bounded and says how much it withheld.
MAX_RENDERED_FAILURES = 50


class NoTicket(Exception):
    """Every dispatch slot is taken, so this lane must keep waiting locally."""


def configured_slots(environ: Mapping[str, str] | None = None) -> int:
    """How many remote runs may be in flight at once.

    Unset or empty means the shipped default, so an untouched environment gets
    the two tickets the spec sizes T against. An unreadable value is refused by
    name rather than quietly falling back: silently sizing the pool differently
    from what somebody asked for is how a stampede gets shipped.

    THE POOL IS ONLY AS AUTHORITATIVE AS THE VALUE EVERY LANE READS, and this
    setting is per-lane. A lane probes tickets 1..N for its own N, so a lane set
    to 4 takes tickets 3 and 4 that default lanes never look at: the effective
    pool across the fleet is the *largest* N anybody configures, not the
    smallest and not an average. Nothing here can fix that — a lane cannot know
    what its siblings chose — so the exposure is bounded instead. `MAX_SLOTS`
    caps how far one lane's private pool can reach, and a value above it is
    refused by name rather than clamped, because a clamp is exactly the "sizing
    the pool differently from what somebody asked for" this function refuses to
    do elsewhere. 5 is GitHub's own per-account macOS concurrency, so past it a
    ticket bounds nothing anyway: the run it authorises simply queues on
    GitHub's side, where TBD can neither see it nor abandon it.
    """
    environ = os.environ if environ is None else environ
    raw = environ.get(SLOTS_SETTING, "")
    if not raw:
        return DEFAULT_SLOTS
    try:
        slots = int(raw)
    except ValueError:
        raise ValueError(f"{SLOTS_SETTING} must be a whole number, not {raw!r}") from None
    if slots < 0:
        raise ValueError(f"{SLOTS_SETTING} must not be negative, but is {slots}")
    if slots > MAX_SLOTS:
        raise ValueError(
            f"{SLOTS_SETTING}={slots} exceeds {MAX_SLOTS}, GitHub's per-account "
            "macOS job concurrency; a larger pool would dispatch runs that only "
            "queue where TBD cannot see them"
        )
    return slots


@contextlib.contextmanager
def take_dispatch_ticket(runtime_dir: Path, slots: int) -> Iterator[int]:
    """Hold one dispatch ticket for the duration of the block.

    Yields the index of the ticket taken, and raises `NoTicket` at once when
    every slot is held — this never queues, because a lane that cannot go
    remote has a local queue to return to.
    """
    runtime_dir.mkdir(parents=True, exist_ok=True)
    for index in range(1, int(slots) + 1):
        handle = (runtime_dir / f"remote-verify-{index}.lock").open("a+", encoding="utf-8")
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            handle.close()
            continue
        try:
            yield index
        finally:
            handle.close()  # closing releases the flock
        return
    raise NoTicket


class Refused(Exception):
    """No verdict could be had, so this lane must go back to the local queue.

    Every refusal carries the condition that caused it, because a silent
    fallback reintroduces the long stall at the moment it is least visible.
    """


def _positive_seconds(environ: Mapping[str, str], name: str, default: float) -> float:
    """A duration setting, refused by name rather than quietly defaulted.

    Strictly positive, and `not seconds > 0` rather than `seconds <= 0` so a
    NaN is refused too.  Zero is not a smaller bound, it is a different
    behaviour: a zero poll turns every wait into a tight loop hammering `gh`
    until the API rate-limits the whole account, and a zero timeout refuses
    before the first answer could arrive.  Neither is what anybody setting a
    duration to 0 is asking for, so it is named rather than obeyed.
    """
    raw = environ.get(name, "")
    if not raw:
        return default
    try:
        seconds = float(raw)
    except ValueError:
        raise ValueError(f"{name} must be a number of seconds, not {raw!r}") from None
    if not seconds > 0:
        raise ValueError(f"{name} must be greater than zero, but is {raw!r}")
    return seconds


# --- running commands --------------------------------------------------------


@dataclass(frozen=True)
class Completed:
    """What a `git` or `gh` invocation returned."""

    status: int
    stdout: str
    stderr: str


RunCommand = Callable[[Sequence[str]], Completed]


def system_runner(directory: Path, *, timeout: float = DEFAULT_COMMAND_SECONDS) -> RunCommand:
    """Run commands inside the repository, capturing both streams, bounded.

    `gh` resolves which repository it is talking to from the working directory,
    so binding that here rather than at each call site keeps every subprocess on
    the same repo the preconditions were checked against.

    EVERY CALL IS BOUNDED AND NONE OF THEM RAISE. A hung `gh` is the failure
    that matters — it holds a dispatch ticket that the waits above cannot
    reclaim, because they only test their deadline between calls — so the
    timeout is mandatory rather than a parameter a call site may omit. A
    timeout and a program that will not start are both reported as an ordinary
    non-zero status, so the refusal that already exists for "this call failed"
    names them instead of a traceback escaping the driver.
    """

    def run(argv: Sequence[str]) -> Completed:
        try:
            finished = subprocess.run(  # noqa: S603 - argv is built here, never a shell string
                list(argv),
                cwd=str(directory),
                capture_output=True,
                text=True,
                check=False,
                timeout=timeout,
            )
        except subprocess.TimeoutExpired as expired:
            said = _as_text(expired.stderr).strip()
            return Completed(
                STATUS_TIMED_OUT,
                _as_text(expired.stdout),
                f"{argv[0]} did not answer within {timeout:g}s"
                + (f": {said}" if said else ""),
            )
        except OSError as error:
            return Completed(STATUS_NOT_RUNNABLE, "", f"could not run {argv[0]}: {error}")
        return Completed(finished.returncode, finished.stdout, finished.stderr)

    return run


def _as_text(captured: object) -> str:
    """Whatever a killed subprocess had written so far, as text."""
    if captured is None:
        return ""
    if isinstance(captured, bytes):
        return captured.decode("utf-8", errors="replace")
    return str(captured)


# --- is anybody still waiting for this verdict? ------------------------------


def _process_is_alive(pid: int) -> bool:
    """Liveness of a single positive pid; callers screen out 0 and negatives."""
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    # A number too large for the platform's pid_t raises OverflowError, which is
    # not an OSError; left uncaught it would end a healthy run.
    except (OSError, OverflowError):
        return False
    return True


def _process_table() -> dict[int, int]:
    """child pid -> parent pid for every visible process, from one `ps`.

    macOS has no `/proc`, so an ancestor walk needs the process table, and one
    `ps` answers every step of it. Best effort: a table we could not read leaves
    the caller watching the direct parent alone.
    """
    try:
        completed = subprocess.run(
            ["ps", "-Ao", "pid=,ppid="],
            capture_output=True,
            text=True,
            timeout=10,
            check=True,
        )
    except (OSError, subprocess.SubprocessError):
        return {}
    table: dict[int, int] = {}
    for line in completed.stdout.splitlines():
        fields = line.split()
        if len(fields) != 2:
            continue
        try:
            child, parent = int(fields[0]), int(fields[1])
        except ValueError:
            continue
        table[child] = parent
    return table


def _ancestor_pids(*, getppid=os.getppid, process_table=_process_table) -> tuple[int, ...]:
    """This process's ancestors, nearest first, ending at pid 1 if reachable.

    Walked once, at startup: afterwards liveness is `kill(pid, 0)` per poll,
    with no further subprocesses. The chain matters because `remote-verify.sh`
    `exec`s this module — killing the agent's session kills a shell several
    steps up, which never moves this process's own ppid.
    """
    parent = getppid()
    if parent <= 0:
        return ()
    chain = [parent]
    seen = {parent}
    table = process_table()
    current = parent
    while current > 1:
        nextpid = table.get(current)
        if nextpid is None or nextpid <= 0 or nextpid in seen:
            break
        chain.append(nextpid)
        seen.add(nextpid)
        current = nextpid
    return tuple(chain)


def requester_watch(
    environ: Mapping[str, str], *, getppid=os.getppid, ancestors=None
) -> Callable[[], bool]:
    """Is anybody still waiting for this verdict?

    Recorded once, here, and asked on every poll. Two readings of the same fact,
    because neither covers the other: a reparent is visible even while the old
    parent lingers as an unreaped zombie, and an ancestor further up dying never
    moves this process's own ppid at all. A dead pid that has been reused reads
    as alive and the run continues — the pre-valve behaviour, so the failure is
    the safe one.
    """
    if environ.get(ALLOW_ORPHAN_SETTING) == "1":
        return lambda: True
    requester = getppid()
    if requester <= 0:
        return lambda: True
    chain = _ancestor_pids(getppid=getppid) if ancestors is None else tuple(ancestors)

    def alive() -> bool:
        return getppid() == requester and all(_process_is_alive(pid) for pid in chain)

    return alive


def _report(message: str) -> None:
    """Progress is diagnostics: stderr, so stdout carries only the verdict."""
    print(message, file=sys.stderr, flush=True)


# --- correlating a dispatch to its run ---------------------------------------


def select_run(
    runs: Sequence[Mapping[str, object]],
    sha: str,
    *,
    exclude: Sequence[int] | frozenset[int] = (),
) -> dict[str, object] | None:
    """The newest dispatched run for `sha` that this lane has not already seen.

    `gh workflow run` returns no run id, so the run has to be found by what it
    is running.  Three guards earn their place:

    - **`event == "workflow_dispatch"`.** The same commit may also have a
      `pull_request` run; watching that one would report a verdict the valve
      never asked for and would race its own dispatch.
    - **`databaseId` must be a real integer, and `bool` is not one.** A JSON
      `true` satisfies `isinstance(x, int)` in python and would coerce to run
      id 1 — a real, unrelated run whose verdict would be reported as this
      lane's.
    - **`exclude` holds every run that already existed when this lane
      dispatched.** Without it a lane verifying a commit that was dispatched
      before — an earlier lane on the same sha, or this lane's own previous
      attempt — adopts that older run on the very first poll, because it is
      already registered and the new one is not. It would then report a stale
      verdict while the run it paid for burned a macOS slot with nobody
      watching. The baseline is taken before the dispatch, so anything left is
      necessarily newer.
    """
    seen = frozenset(exclude)
    for run in runs:
        if run.get("headSha") != sha:
            continue
        if run.get("event") != "workflow_dispatch":
            continue
        identifier = run.get("databaseId")
        if isinstance(identifier, bool) or not isinstance(identifier, int):
            continue
        if identifier in seen:
            continue
        return dict(run)
    return None


def _decode_json(result: Completed, what: str) -> object:
    if result.status != 0:
        raise Refused(f"{what} failed ({result.status}): {result.stderr.strip() or 'no output'}")
    try:
        return json.loads(result.stdout or "null")
    except ValueError:
        raise Refused(f"{what} returned output that is not JSON") from None


def list_runs(run_command: RunCommand, *, limit: int = 40) -> list[Mapping[str, object]]:
    """Recent runs of the verification workflow, newest first."""
    result = run_command(
        [
            "gh", "run", "list",
            "--workflow", WORKFLOW_FILE,
            "--limit", str(limit),
            "--json", "databaseId,headSha,status,conclusion,event,url",
        ]
    )
    parsed = _decode_json(result, "gh run list")
    if not isinstance(parsed, list):
        raise Refused("gh run list did not return a list of runs")
    return [entry for entry in parsed if isinstance(entry, Mapping)]


def baseline_run_ids(run_command: RunCommand, sha: str) -> frozenset[int]:
    """Every dispatched run for `sha` that exists *before* this lane dispatches.

    Taken as a set of ids rather than a `createdAt` floor on purpose: the clock
    that stamps a run is GitHub's and the clock that would compare it is this
    laptop's, and a laptop minutes ahead would exclude the very run it just
    asked for.  Identity needs no clocks.
    """
    ids = set()
    for run in list_runs(run_command):
        if run.get("headSha") != sha or run.get("event") != "workflow_dispatch":
            continue
        identifier = run.get("databaseId")
        if isinstance(identifier, bool) or not isinstance(identifier, int):
            continue
        ids.add(identifier)
    return frozenset(ids)


class Abandoned(Refused):
    """Nobody is waiting for this verdict any more, so stop holding a ticket."""


def _still_wanted(requester_alive: Callable[[], bool]) -> None:
    if not requester_alive():
        raise Abandoned(
            "the process that asked for this verification has exited; "
            "releasing the dispatch ticket rather than waiting out the run"
        )


def await_dispatched_run(
    run_command: RunCommand,
    sha: str,
    *,
    timeout: float,
    poll: float,
    requester_alive: Callable[[], bool],
    exclude: frozenset[int] = frozenset(),
    sleep: Callable[[float], None] = time.sleep,
    monotonic: Callable[[], float] = time.monotonic,
    report: Callable[[str], None] = _report,
) -> dict[str, object]:
    """Wait for the dispatched run to register, bounded.

    GitHub creates the run asynchronously, so it is normal for the first look
    to find nothing.  The bound exists so a dispatch that never registers ends
    as a named refusal rather than a process that waits forever holding a
    ticket, and `requester_alive` ends the wait early when the lane that asked
    for the verdict is gone — up to 45 minutes of ticket, otherwise, held for
    nobody.  Both are keyword-only and `requester_alive` is required, so a
    future call site cannot drop the check silently.
    """
    deadline = monotonic() + timeout
    while True:
        _still_wanted(requester_alive)
        run = select_run(list_runs(run_command), sha, exclude=exclude)
        if run is not None:
            return run
        if monotonic() >= deadline:
            raise Refused(
                f"no dispatched run appeared for {sha} within {timeout:g}s"
            )
        report(f"remote-verify: waiting for the dispatched run for {sha} to register")
        sleep(poll)


def await_completion(
    run_command: RunCommand,
    run_id: str,
    *,
    timeout: float,
    poll: float,
    requester_alive: Callable[[], bool],
    sleep: Callable[[float], None] = time.sleep,
    monotonic: Callable[[], float] = time.monotonic,
    report: Callable[[str], None] = _report,
) -> dict[str, object]:
    """Wait for a run to reach `completed`, bounded, and only while wanted."""
    deadline = monotonic() + timeout
    while True:
        _still_wanted(requester_alive)
        result = run_command(
            ["gh", "run", "view", run_id, "--json", "status,conclusion,url,jobs"]
        )
        parsed = _decode_json(result, f"gh run view {run_id}")
        if not isinstance(parsed, Mapping):
            raise Refused(f"gh run view {run_id} did not return a run")
        if parsed.get("status") == "completed":
            return dict(parsed)
        if monotonic() >= deadline:
            raise Refused(
                f"run {run_id} was still {parsed.get('status')} after {timeout:g}s"
            )
        report(f"remote-verify: run {run_id} is {parsed.get('status')}")
        sleep(poll)


def verdict_for(conclusion: object) -> int | None:
    """`EXIT_PASSED`, `EXIT_FAILED`, or None when the run said neither.

    Only an unambiguous conclusion is a verdict.  A cancelled, skipped or
    timed-out run says nothing about the code, and reporting it as a failure
    would make the valve worse than no valve — it would invent red.  None sends
    the lane back to the local queue, where it gets a real answer.
    """
    if conclusion == "success":
        return EXIT_PASSED
    if conclusion == "failure":
        return EXIT_FAILED
    return None


def failed_job_names(run: Mapping[str, object]) -> list[str]:
    """Which jobs of a red run were red, for the one-line attribution."""
    jobs = run.get("jobs")
    if not isinstance(jobs, list):
        return []
    names = []
    for job in jobs:
        if not isinstance(job, Mapping):
            continue
        if job.get("conclusion") in ("failure", "timed_out", "cancelled"):
            name = job.get("name")
            if isinstance(name, str):
                names.append(name)
    return names


# --- rendering xUnit results -------------------------------------------------


@dataclass(frozen=True)
class Failure:
    """One failing test, in the shape a local run would have printed it."""

    classname: str
    name: str
    message: str

    def line(self) -> str:
        return f"{self.classname}.{self.name}: {self.message}"


def result_files(directory: Path) -> list[Path]:
    """Every xUnit file in a downloaded artifact, in a stable order.

    Globbed rather than named. `test.yml` writes one file per pass, and
    SwiftPM may split a pass again between its XCTest and Swift Testing
    writers, so the count is a property of the run, not a constant.  A
    run that died early simply publishes fewer, which is not an error here.
    """
    return sorted(path for path in directory.rglob("*.xml") if path.is_file())


class MalformedResults(Exception):
    """A result file that cannot be believed, rather than one with no failures.

    The two are worlds apart here: "no failures in this file" is a claim about
    the code, and a truncated or empty file must never be allowed to make it.
    """


class _ResultParser(HTMLParser):
    """The xUnit reader, deliberately not `xml.etree`.

    ElementTree needs `pyexpat`, a C extension that some perfectly ordinary
    python installations cannot load: a package-manager build whose `pyexpat`
    is linked against an older system `libexpat` raises ImportError on every
    parse, which is exactly what the `python3` first on PATH did while this was
    written. A renderer that works in CI and dies on the laptop it exists to
    unblock is no renderer, and `html.parser` is pure python and always there.
    The dialect these files use needs nothing more: flat elements, attribute
    values, no namespaces, no DTD.
    """

    def __init__(self, fallback_classname: str):
        super().__init__(convert_charrefs=True)
        self.fallback_classname = fallback_classname
        self.failures: list[Failure] = []
        self.root_opened = False
        # How many result elements are currently open: a `<testsuites>` wrapper
        # and each `<testsuite>` inside it. See `root_closed`.
        self._depth = 0
        # None until a `<testsuite tests=…>` says otherwise: a file that
        # declared no population must not be read as one declaring zero.
        self.tests: int | None = None
        self._seen: set[Failure] = set()
        self._case: dict[str, str] = {}
        self._message: str | None = None
        self._text: list[str] = []

    @property
    def root_closed(self) -> bool:
        """True only when every result element that opened has closed again.

        A DEPTH COUNTER, NOT A LATCH ON THE FIRST CLOSING TAG. A file holding
        several `<testsuite>`s and truncated after the first one closes would
        otherwise read as complete — and worse than merely complete, because the
        second suite's `tests=` attribute is already summed into the population
        by then, so the number reported would describe cases that never arrived.
        Today's SwiftPM writes one `<testsuite>` per file, so no live artifact
        reaches that shape and this is not a bug anybody has been bitten by; it
        is fixed because `results_in` promises to detect truncation
        unconditionally, and a promise that holds only for the current writer's
        output holds by luck.
        """
        return self.root_opened and self._depth == 0

    def handle_starttag(self, tag, attrs):
        values = {name: value or "" for name, value in attrs}
        if tag in ("testsuites", "testsuite"):
            self.root_opened = True
            self._depth += 1
            # Counted from `<testsuite>` alone. Both writers put the population
            # there, and a `<testsuites>` wrapper that repeats it would double
            # every number if it were added in too.
            if tag == "testsuite":
                with contextlib.suppress(ValueError):
                    self.tests = (self.tests or 0) + int(values.get("tests", ""))
        elif tag == "testcase":
            self._case = values
        elif tag in ("failure", "error"):
            self._message = values.get("message", "")
            self._text = []

    def handle_data(self, data):
        if self._message is not None:
            self._text.append(data)

    def handle_endtag(self, tag):
        if tag in ("failure", "error"):
            if self._message is None:
                return
            self._record(self._message or "".join(self._text).strip())
            self._message = None
            self._text = []
        elif tag == "testcase":
            self._case = {}
        elif tag in ("testsuites", "testsuite"):
            # Floored at zero so a stray closing tag cannot cancel out a later
            # element that never closed, which would read as complete again.
            self._depth = max(0, self._depth - 1)

    def _record(self, message: str) -> None:
        failure = Failure(
            classname=self._case.get("classname") or self.fallback_classname,
            name=self._case.get("name") or "(unnamed test)",
            message=message or "(no message)",
        )
        if failure in self._seen:
            return
        self._seen.add(failure)
        self.failures.append(failure)


@dataclass(frozen=True)
class Results:
    """One xUnit file, read: how many tests it ran and which of them failed."""

    tests: int | None
    failures: tuple[Failure, ...]


def results_in(path: Path) -> Results:
    """One xUnit file's population and failures.

    Both writers this repo meets are handled: SwiftPM's XCTest generator emits
    `<testcase classname=… name=…><failure message=…>` unindented, and Swift
    Testing's own generator emits the same elements indented with `<skipped />`
    for a disabled test. A passing case carries no failure child and is ignored.

    Raises `MalformedResults` for a file that opened no result element or left
    one open — an empty or half-written file, which a run that was killed
    mid-pass leaves behind. "Left one open" is counted rather than latched; see
    `_ResultParser.root_closed`.
    """
    parser = _ResultParser(fallback_classname=path.stem)
    parser.feed(path.read_text(encoding="utf-8", errors="replace"))
    parser.close()
    if not parser.root_opened:
        raise MalformedResults("no test results in the file")
    if not parser.root_closed:
        raise MalformedResults("truncated: the result element never closed")
    return Results(tests=parser.tests, failures=tuple(parser.failures))


def failures_in(path: Path) -> list[Failure]:
    """Failing tests in one xUnit file, in document order, without duplicates."""
    return list(results_in(path).failures)


@dataclass(frozen=True)
class Report:
    """What the result files said, and how to print it.

    `files` is how many result files this report describes, readable ones and
    unreadable ones alike. Zero is a report about nothing — an artifact that
    arrived holding no xUnit file at all — and is a different claim from a
    report over files that recorded no failures. It is carried rather than
    inferred because every other field of an empty report is indistinguishable
    from a clean one: no total, no unreadable names, no population.

    `tests` is the population the run actually executed, summed across the
    files, and is None when no file said — an artifact that never arrived, one
    that held no result file, or one whose every file was unreadable.  None is
    not zero: a caller that needs to state how many tests ran must refuse
    rather than publish a number no file supports.
    """

    total: int
    unreadable: tuple[str, ...]
    lines: tuple[str, ...]
    files: int
    tests: int | None = None


def render_results(paths: Sequence[Path], *, limit: int = MAX_RENDERED_FAILURES) -> Report:
    """The failing tests across every result file, counted and printable.

    Renders what it has.  A file that is missing, empty or half-written is
    reported by name and the rest are still rendered — a run that died early
    publishes exactly that, and losing the failures it did record would put us
    back to reading the log.
    """
    sections: list[tuple[Path, list[Failure]]] = []
    unreadable: list[tuple[Path, str]] = []
    total = 0
    tests: int | None = None
    for path in paths:
        try:
            results = results_in(path)
        except (MalformedResults, OSError) as error:
            unreadable.append((path, str(error)))
            continue
        failures = list(results.failures)
        if results.tests is not None:
            tests = (tests or 0) + results.tests
        total += len(failures)
        if failures:
            sections.append((path, failures))

    lines: list[str] = []
    if not paths:
        # SAID SEPARATELY FROM "no failing tests", because it is not a statement
        # about the tests at all: no file arrived to make one. The line below
        # would otherwise read as "the passes ran and came back clean".
        lines.append(
            "remote-verify: no result files were published, so nothing here says "
            "whether a single test ran"
        )
    elif total:
        plural = "" if total == 1 else "s"
        lines.append(
            f"remote-verify: {total} failing test{plural} "
            f"in {len(paths)} result file(s)"
        )
    elif not unreadable:
        lines.append(
            "remote-verify: the remote run failed but published no failing tests — "
            "the failure is outside the test passes (build, another job, or a run "
            "that died before writing results)"
        )
    else:
        lines.append("remote-verify: the remote run failed and its results are unreadable")

    shown = 0
    for path, failures in sections:
        lines.append(f"  {path.name}")
        for failure in failures:
            if shown >= limit:
                break
            lines.append(f"    {failure.line()}")
            shown += 1
        if shown >= limit:
            break
    if total > shown:
        lines.append(f"  … and {total - shown} more failing tests, withheld to stay readable")
    for path, error in unreadable:
        lines.append(f"  {path.name} — unreadable: {error}")
    return Report(
        total=total,
        unreadable=tuple(path.name for path, _ in unreadable),
        lines=tuple(lines),
        files=len(paths),
        tests=tests,
    )


def verdict_from_results(results: Report | None) -> int:
    """Whether a run GitHub called red may be reported as a failing suite.

    WHAT THIS ACTUALLY GOVERNS IS THE RED PATH, and both subcommands consult it
    there so the two cannot disagree about one artifact: `drive` reaches it only
    after `verdict_for` said the run failed, and `render` — which has no run
    conclusion of its own — reads every artifact through it. It deliberately
    governs nothing on the green path. A run whose every test step exited 0 is
    green even when a file records a `<failure>`, because a recorded failure
    under a step that passed is a known-issue record rather than a real one; so
    `_write_pass_report` reads `results.tests` straight off the report and asks
    nothing here.

    - **Failures recorded, or a file that cannot be believed** — `EXIT_FAILED`.
      A truncated pass is unreadable rather than empty and must never be read as
      a claim that nothing failed.
    - **A stated population and nothing failing** — `EXIT_REFUSED`: no verdict.
      Every pass that reported ran tests and none of them failed, so whatever
      made the run red is not a test. `test.yml` holds jobs the test job does
      not wait on, and cache bookkeeping steps that can fail without stopping
      the tests, and `scripts/test.sh` runs none of that locally — so reporting
      red here would fail a lane for a red script harness or a committed plan
      file it cannot even see, and reporting green would adopt a pass the run
      never gave. 78 sends the lane back to the local queue, where it gets an
      answer to its own question. Inventing red is precisely what `verdict_for` refuses
      to do for a cancelled run, on the same reasoning.
    - **Readable results that state no population** — `EXIT_FAILED`. Files
      arrived, they record nothing failing, and they will not say how many tests
      ran; that is too little to set against the run's own conclusion, so the
      conclusion stands. The distinction from the case below is the file: a pass
      wrote something here, and a writer that emitted a result element without a
      `tests=` attribute is a shape neither of SwiftPM's writers produces, so
      what arrived is not the artifact of a run that never started.
    - **No results at all** — `EXIT_REFUSED`, and this is the case that must not
      be a failure. It covers both an artifact that never arrived and one that
      arrived holding no result file (`files == 0`): a report describing no file
      is a report about nothing, and it must not fall through to the branch above
      on the strength of a population no file was ever asked for. That the two
      are one case here is the point — the green path's `_write_pass_report`
      already refuses both on `tests is None`, and the same downloaded artifact
      must not be "no verdict" for a run that passed and "your suite is red" for
      one that failed. Only `actions/upload-artifact`'s `if-no-files-found: warn`
      keeps the second shape off the wire today, by publishing no artifact when
      nothing matches; that is a third party's behavior, not a guard of ours.
      `test.yml`'s test job runs its setup and build steps before it reaches
      the first `scripts/test.sh`, checkout and the build among them, and when
      one of them stops the run, zero tests ran, no xUnit file was written and
      no artifact was uploaded. A setup step failing on a hosted runner is
      ordinary weather, and reporting that as a red suite tells a caller its
      tests failed when they never started, with no local fallback to correct
      it. Every case that lands here is answered correctly by 78: setup failed
      (nothing ran); the compile failed (the local re-run reproduces the error
      properly); the tests really did fail but the upload broke (the local
      re-run finds the real failures); cancelled (already 78, via
      `verdict_for`). The cost is one local re-run when a genuinely red run
      loses its artifact, which is the trade every other refusal here makes,
      and `unreadable` above still covers "a file exists and cannot be
      believed".

      It also defuses a hazard that arrives from the other end of the valve: a
      `preflight/*` ref swept out from under a run still queued on GitHub makes
      that run fail at `actions/checkout`, before any test step and before any
      artifact. That is now a benign fallback to the local queue rather than a
      fabricated red suite.

    DELIBERATELY NOT KEYED ON WHICH JOBS WERE RED. Deciding this from job names
    would hardcode `test.yml`'s job list here, and a renamed or added job is the
    exact drift that made this function necessary; result files describe
    themselves instead. Failing job names are still reported to the operator —
    they just do not get to decide what the tests did.
    """
    if results is None or not results.files:
        return EXIT_REFUSED
    if results.total or results.unreadable:
        return EXIT_FAILED
    if results.tests is None:
        return EXIT_FAILED
    return EXIT_REFUSED


def download_results(
    run_command: RunCommand, run_id: str, destination: Path
) -> tuple[list[Path], str | None]:
    """Unpack the run's xUnit artifact, or say why it could not be had.

    A missing artifact is not a refusal: the run failed, and that verdict
    stands whether or not it managed to publish results.
    """
    result = run_command(
        ["gh", "run", "download", run_id, "--name", RESULTS_ARTIFACT, "--dir", str(destination)]
    )
    if result.status != 0:
        detail = (result.stderr.strip() or result.stdout.strip() or "no output")
        return [], f"could not download the {RESULTS_ARTIFACT} artifact: {detail}"
    return result_files(destination), None


# --- the driver --------------------------------------------------------------


def push_ref(
    run_command: RunCommand, *, sha: str, ref: str, remote: str = DEFAULT_REMOTE
) -> None:
    """Put `sha` on `<remote>/<ref>`, or refuse by name.

    ONLY THE INERT NAMESPACE IS PUSHABLE, and this is the guard that makes that
    true — it sits at the one place that actually moves a ref, so no ref choice
    upstream of it can publish a branch by accident. Three things follow from
    pushing `preflight/<branch>` and never `<branch>`:

    - A pre-push hook gates the commits on the branch; publishing them to the
      branch first is a bypass of the very check that was running.
    - The default branch never has an open PR, so a ref choice keyed on "is
      there a PR?" fast-forwards it — firing main's CI and the Pages deploy on
      unreviewed commits.
    - `scripts/sweep-preflight-refs.sh` reclaims `refs/heads/preflight/` and
      nothing else, so a branch pushed from here would be a durable resource
      with no named reconciler.

    The push is forced because a `preflight/*` ref is a throwaway that any lane
    may move to any commit: without that, a lane could never verify again after
    an amend or a rebase.
    """
    if not ref.startswith(INERT_NAMESPACE) or ref == INERT_NAMESPACE:
        raise Refused(
            f"refusing to push {ref!r}: this driver only ever moves "
            f"{INERT_NAMESPACE}* refs"
        )
    argv = ["git", "push", "--force", remote, f"{sha}:refs/heads/{ref}"]
    result = run_command(argv)
    if result.status != 0:
        raise Refused(
            f"could not push {sha} to {remote}/{ref}: "
            f"{result.stderr.strip() or result.stdout.strip() or 'no output'}"
        )


def dispatch_run(run_command: RunCommand, *, ref: str) -> None:
    """Ask GitHub for a run of the verification workflow on `ref`."""
    result = run_command(
        ["gh", "workflow", "run", WORKFLOW_FILE, "--ref", ref, "-f", "scope=full"]
    )
    if result.status != 0:
        raise Refused(
            f"could not dispatch {WORKFLOW_FILE} on {ref}: "
            f"{result.stderr.strip() or result.stdout.strip() or 'no output'}"
        )


def drive(
    *,
    ref: str,
    sha: str,
    narrowed: bool,
    runtime_dir: Path,
    slots: int,
    run_command: RunCommand,
    poll: float,
    correlate_timeout: float,
    run_timeout: float,
    requester_alive: Callable[[], bool],
    sleep: Callable[[float], None] = time.sleep,
    monotonic: Callable[[], float] = time.monotonic,
    report: Callable[[str], None] = _report,
    write: Callable[[str], None] = print,
) -> int:
    """Hold a ticket for one whole remote verification, and return its verdict.

    Order is the point: ticket, then baseline, then push, then dispatch.
    Nothing durable and nothing metered happens until this lane is one of the
    two the pool allows.

    `narrowed` says the caller selected a subset of the suite, so it will not
    adopt a failing whole-suite verdict. It is required and keyword-only rather
    than defaulted: a call site that forgot it would silently publish a test
    count the caller's floor checks then misread — see `_write_failure_report`.

    NO ESCAPING EXCEPTION MAY BECOME EXIT 1. `scripts/test.sh` adopts this
    status as the run's own, so a `1` from an unhandled OSError, a killed
    subprocess or a full disk would tell the operator that the suite is red
    when zero tests ran. Everything unforeseen lands on 78 — no verdict, back
    to the local queue — which is the only honest answer this function can give
    about code it never managed to test.
    """
    try:
        with take_dispatch_ticket(runtime_dir, slots) as ticket:
            report(f"remote-verify: took dispatch ticket {ticket} of {slots}")
            # Asked before anything durable happens: a lane whose requester has
            # already gone wants no ref pushed and no dispatch spent.
            _still_wanted(requester_alive)
            # Taken before the dispatch, so every run it names is one this lane
            # did not ask for; see `select_run`.
            already_ran = baseline_run_ids(run_command, sha)
            push_ref(run_command, sha=sha, ref=ref)
            dispatch_run(run_command, ref=ref)
            report(f"remote-verify: dispatched {WORKFLOW_FILE} on {ref} at {sha}")
            found = await_dispatched_run(
                run_command, sha,
                timeout=correlate_timeout, poll=poll,
                requester_alive=requester_alive, exclude=already_ran,
                sleep=sleep, monotonic=monotonic, report=report,
            )
            run_id = str(found["databaseId"])
            url = found.get("url")
            report(f"remote-verify: watching run {run_id} {url or ''}".rstrip())
            completed = await_completion(
                run_command, run_id,
                timeout=run_timeout, poll=poll,
                requester_alive=requester_alive,
                sleep=sleep, monotonic=monotonic, report=report,
            )
            url = completed.get("url") or url or ""
            verdict = verdict_for(completed.get("conclusion"))
            if verdict is None:
                raise Refused(
                    f"run {run_id} finished {completed.get('conclusion')}, "
                    f"which is no verdict {url}".rstrip()
                )
            results, problem = read_run_results(run_command, run_id)
            if verdict == EXIT_PASSED:
                _write_pass_report(
                    results, problem=problem, run_id=run_id, url=str(url), write=write
                )
                return EXIT_PASSED
            # A RED RUN IS NOT THE SAME CLAIM AS A RED SUITE. The files, not the
            # conclusion, decide that; `verdict_from_results` says why for each
            # shape, and answering 78 rather than 1 is the difference between
            # sending this lane back to the local queue and telling the operator
            # a suite is red that `scripts/test.sh` never even runs the failing
            # part of — or never ran at all.
            if verdict_from_results(results) == EXIT_REFUSED:
                jobs = failed_job_names(completed)
                attribution = f" (failing jobs: {', '.join(jobs)})" if jobs else ""
                # An artifact holding no result file says exactly what a missing
                # artifact says, so it is refused in the same words. Reaching the
                # message below with it would print "every one of the None tests
                # it ran passed".
                if results is None or not results.files:
                    cause = problem or (
                        f"the {RESULTS_ARTIFACT} artifact held no result files"
                    )
                    raise Refused(
                        f"run {run_id} finished failure and published no results "
                        f"({cause}){attribution}, so nothing says its tests ran "
                        "at all, let alone failed; re-running locally is the only "
                        f"honest answer {url}".rstrip()
                    )
                raise Refused(
                    f"run {run_id} finished failure, but every one of the "
                    f"{results.tests} tests it ran passed{attribution}, so the "
                    "failure is outside the test passes and says nothing about "
                    f"this suite {url}".rstrip()
                )
            _write_failure_report(
                results, url=str(url), completed=completed,
                narrowed=narrowed, write=write,
            )
            return EXIT_FAILED
    except NoTicket:
        report(
            f"remote-verify: all {slots} dispatch slots are in flight; "
            "staying in the local queue"
        )
        return EXIT_REFUSED
    except Refused as refusal:
        report(f"remote-verify: {refusal}")
        return EXIT_REFUSED
    except Exception as error:  # noqa: BLE001 - see the docstring: 78, never 1
        report(f"remote-verify: {type(error).__name__}: {error}")
        report("remote-verify: no verdict could be had; staying in the local queue")
        return EXIT_REFUSED


def read_run_results(
    run_command: RunCommand, run_id: str
) -> tuple[Report | None, str | None]:
    """Download and read a run's xUnit artifact, or say why it could not be had.

    The download lives no longer than this call: `Report` holds counts, file
    names and rendered lines, so nothing it carries points into the scratch
    directory that is deleted on the way out.
    """
    with tempfile.TemporaryDirectory(prefix="remote-verify-results.") as scratch:
        paths, problem = download_results(run_command, run_id, Path(scratch))
        if problem:
            return None, problem
        return render_results(paths), None


def _test_run_summary(count: int, outcome: str) -> str:
    """The line every floor check greps for, in the wording it greps for.

    `scripts/git-hooks/pre-push`, `scripts/nightly-flake-stress.sh` and
    `scripts/ci/watched-test-pass.sh`, which runs every pass of
    `.github/workflows/test.yml`, all read a run's population out of
    `Test run with N tests` and treat its absence as a collapsed or truncated
    suite. A remote verdict that omitted it would be read as a broken run and
    block the push naming the wrong cause, so the remote path states the same
    fact in the same words — derived from the xUnit files, never invented.
    """
    plural = "" if count == 1 else "s"
    return f"remote-verify: Test run with {count} test{plural} {outcome} remotely."


def _write_pass_report(
    results: Report | None,
    *,
    problem: str | None,
    run_id: str,
    url: str,
    write: Callable[[str], None],
) -> None:
    """Announce a green run, with the population it actually executed.

    A pass whose count cannot be supported is refused rather than announced.
    Emitting a number no result file backs would be the exact failure this line
    exists to prevent, and claiming green with no line at all reaches the
    caller as a truncated run. Both cost a local re-run; inventing a count
    costs a wrong answer.

    AN UNREADABLE FILE ALONGSIDE READABLE ONES SHORT-COUNTS THE LINE, AND IS
    SAID OUT LOUD RATHER THAN REFUSED. `render_results` sums only the files it
    could parse, so a green run that published one half-written file states a
    population smaller than the one it ran. The direction is the safe one — a
    number too small can only fail a floor, never falsely clear one — so
    refusing here would spend a local re-run to correct an error that cannot
    mislead anybody. It is still named, because a caller whose floor fails on a
    green remote run would otherwise have no way to see why the number was
    low.
    """
    if results is None or results.tests is None:
        # `problem` names a download that failed; the two branches under it are
        # an artifact that arrived and still said nothing — grouped exactly as
        # `verdict_from_results` groups them, so a caller reading a green refusal
        # and a red one about the same artifact reads the same cause.
        if problem:
            detail = problem
        elif results is None or not results.files:
            detail = f"the {RESULTS_ARTIFACT} artifact held no result files"
        else:
            detail = f"the {RESULTS_ARTIFACT} artifact named no test population"
        raise Refused(
            f"run {run_id} passed but its results could not be counted "
            f"({detail}), so the test population cannot be stated {url}".rstrip()
        )
    write(_test_run_summary(results.tests, "passed"))
    if results.unreadable:
        write(
            f"remote-verify: {len(results.unreadable)} result file(s) could not "
            f"be read ({', '.join(results.unreadable)}), so the population above "
            "counts only the passes that reported and is a floor, not the whole run"
        )
    write(f"remote-verify: the remote run passed {url}".rstrip())


def _write_failure_report(
    results: Report,
    *,
    url: str,
    completed: Mapping[str, object],
    narrowed: bool,
    write: Callable[[str], None],
) -> None:
    """Print a red run's failures, and its population only if anybody may read it.

    `results` is a real report rather than an optional one: a run that published
    nothing is no evidence about the tests, so `drive` refuses it before reaching
    here instead of announcing a failure it cannot describe.

    THE COUNT LINE IS SUPPRESSED FOR A NARROWED CALLER, and that is a guard
    rather than tidiness. The floor checks grep `Test run with [0-9]+ tests?` and
    take `head -1`, and `scripts/git-hooks/pre-push` captures both streams — so
    this line would arrive *before*, and win over, the count printed by the local
    re-run that a narrowed caller does next. A `--filter` naming a renamed type
    selects zero tests, prints `Test run with 0 tests` locally, and would still
    clear its floor on the remote whole-suite number: the exact vacuous-filter
    failure the floor exists to catch. A narrowed caller is not adopting this
    verdict, so the population here describes a run nobody is reporting.

    The green path keeps the line on purpose. There the count is adopted, and a
    whole-suite number legitimately clears a narrowed caller's floor — a floor is
    a minimum and the whole suite is a superset of any subset of it.
    """
    write(f"remote-verify: the remote run FAILED {url}".rstrip())
    jobs = failed_job_names(completed)
    if jobs:
        write(f"remote-verify: failing jobs: {', '.join(jobs)}")
    # Stated when it is known, this run is the one being reported, and it is not
    # a narrowed caller's; omitted otherwise. See the docstring.
    if results.tests is not None and not narrowed:
        write(_test_run_summary(results.tests, "failed"))
    for line in results.lines:
        write(line)


def _resolve_runtime_dir(environ: Mapping[str, str]) -> Path:
    """Where the ticket files live, following `TBD_HOME` like everything else."""
    home = environ.get("TBD_HOME") or str(Path.home() / "tbd")
    return Path(home).expanduser() / "runtime"


def main(argv: Sequence[str] | None = None, environ: Mapping[str, str] | None = None) -> int:
    environ = os.environ if environ is None else environ
    parser = argparse.ArgumentParser(description=__doc__)
    subcommands = parser.add_subparsers(dest="command", required=True)

    driver = subcommands.add_parser("drive", help="run one remote verification")
    driver.add_argument("--repo-dir", required=True)
    driver.add_argument(
        "--ref",
        required=True,
        help=f"the inert {INERT_NAMESPACE}* ref to push and dispatch",
    )
    driver.add_argument("--sha", required=True)
    driver.add_argument(
        "--narrowed",
        action="store_true",
        help=(
            "the caller selected a subset of the suite (--filter/--skip), so it "
            "will not adopt a failing whole-suite verdict; suppresses the test "
            "count on a failure, which would otherwise be read as that subset's"
        ),
    )

    renderer = subcommands.add_parser(
        "render",
        help="render already-downloaded xUnit results",
        description=(
            "Exits 1 when the results record failures or cannot be believed, and "
            f"{EXIT_REFUSED} when they record a complete, empty set of failures "
            "over a stated population, or when there is no result file to read "
            "at all — no test verdict either way. Same mapping the driver uses; "
            "see verdict_from_results."
        ),
    )
    renderer.add_argument("paths", nargs="+")

    options = parser.parse_args(list(argv) if argv is not None else None)

    if options.command == "render":
        paths: list[Path] = []
        for raw in options.paths:
            path = Path(raw)
            paths.extend(result_files(path) if path.is_dir() else [path])
        report = render_results(paths)
        for line in report.lines:
            print(line)
        # THE SAME MAPPING THE DRIVER READS ON THE RED PATH, so the two cannot
        # disagree about one artifact. `render` has no conclusion to weigh, so it
        # applies that mapping to every artifact it is given. This used to answer
        # 0 for "no failures", which read as
        # "the tests passed" for the state the driver calls no verdict at all —
        # a red run whose passes all reported clean. `render` never answers 0
        # now: it has no run conclusion to weigh, so the strongest thing a set of
        # files can say on its own is "no failing test here".
        return verdict_from_results(report)

    repo_dir = Path(options.repo_dir)
    try:
        slots = configured_slots(environ)
        poll = _positive_seconds(environ, POLL_SETTING, DEFAULT_POLL_SECONDS)
        correlate = _positive_seconds(environ, CORRELATE_SETTING, DEFAULT_CORRELATE_SECONDS)
        run_timeout = _positive_seconds(environ, RUN_SETTING, DEFAULT_RUN_SECONDS)
        command_timeout = _positive_seconds(
            environ, COMMAND_SETTING, DEFAULT_COMMAND_SECONDS
        )
        runtime_dir = _resolve_runtime_dir(environ)
        # Recorded before the ticket, so a requester that dies during startup is
        # already visible on the first poll rather than after the run.
        alive = requester_watch(environ)
    except ValueError as error:
        _report(f"remote-verify: {error}")
        return EXIT_REFUSED
    return drive(
        ref=options.ref,
        sha=options.sha,
        narrowed=options.narrowed,
        runtime_dir=runtime_dir,
        slots=slots,
        run_command=system_runner(repo_dir, timeout=command_timeout),
        poll=poll,
        correlate_timeout=correlate,
        run_timeout=run_timeout,
        requester_alive=alive,
    )


if __name__ == "__main__":
    raise SystemExit(main())
