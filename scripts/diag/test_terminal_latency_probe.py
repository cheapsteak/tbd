"""Tests for `terminal-latency-probe.py`, the latency run's driver.

They cover the arguments, the daemon-row refusals, the A/B/B/A request order,
the `log show` call, and whole runs with every outside call replaced. Nothing
here reaches `tbd` or `log` or a running app. Request files go to a temp
directory.

    python3 -I -m unittest discover -s scripts/diag -p 'test_terminal_latency_probe.py'

The report's own fixtures are its `--self-test`.
"""

from __future__ import annotations

import contextlib
import datetime
import importlib.util
import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent


def _load_probe():
    # Registered before `exec_module`, for the reason `load_report_module`
    # gives: a dataclass resolves its module out of `sys.modules`.
    spec = importlib.util.spec_from_file_location(
        "terminal_latency_probe", HERE / "terminal-latency-probe.py"
    )
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules["terminal_latency_probe"] = module
    spec.loader.exec_module(module)
    return module


probe = _load_probe()
report = probe.load_report_module()

HOLDER_ID = "6B6B6B6B-0000-4000-8000-000000000002"
TMUX_ID = "7C7C7C7C-0000-4000-8000-000000000003"
AGENT_ID = "8D8D8D8D-0000-4000-8000-000000000004"
TERMINALS = {"tmux": TMUX_ID, "holder": HOLDER_ID}


class ArgumentTests(unittest.TestCase):
    def parse_error(self, argv: list[str]) -> str:
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr), self.assertRaises(SystemExit) as raised:
            probe.parse_args(argv)
        self.assertEqual(raised.exception.code, 2)
        return stderr.getvalue()

    def test_the_arms_are_the_two_transports(self):
        args = probe.parse_args(["--worktree", "w", "--tmux-terminal", TMUX_ID, "--holder-terminal", HOLDER_ID])
        self.assertEqual(args.arms, ("tmux", "holder"))
        self.assertEqual(args.terminals, TERMINALS)
        self.assertEqual(args.transports, {"tmux": "tmux", "holder": "holder"})

    def test_both_terminal_flags_are_required(self):
        message = self.parse_error(["--worktree", "w"])
        usage = message.split("error:", 1)[0]
        self.assertIn("--tmux-terminal TMUX_TERMINAL", usage)
        self.assertIn("--holder-terminal HOLDER_TERMINAL", usage)
        self.assertNotIn("[--tmux-terminal", usage)
        self.assertIn(
            "error: the following arguments are required: --tmux-terminal, --holder-terminal", message
        )
        self.assertIn(
            "error: the following arguments are required: --holder-terminal",
            self.parse_error(["--worktree", "w", "--tmux-terminal", TMUX_ID]),
        )


class VerifyTests(unittest.TestCase):
    ROWS = [
        {"id": HOLDER_ID, "kind": "shell", "transport": "holder"},
        {"id": TMUX_ID, "kind": "shell", "transport": "tmux"},
        {"id": AGENT_ID, "kind": "claude", "transport": "holder"},
    ]

    def test_a_shell_on_its_transport_passes(self):
        row = probe.verify(self.ROWS, HOLDER_ID.lower(), "holder")
        self.assertEqual(row["id"], HOLDER_ID)

    def test_an_agent_is_refused(self):
        with self.assertRaises(SystemExit) as raised:
            probe.verify(self.ROWS, AGENT_ID, "holder")
        self.assertIn("not a plain shell", str(raised.exception.code))

    def test_the_wrong_transport_is_refused(self):
        with self.assertRaises(SystemExit) as raised:
            probe.verify(self.ROWS, TMUX_ID, "holder")
        self.assertEqual(
            raised.exception.code,
            f"terminal {TMUX_ID} is on transport='tmux', but was given as the holder arm."
            " Every new session opens on the pty holder; a tmux session predates that.",
        )

    def test_an_unknown_terminal_is_refused(self):
        with self.assertRaises(SystemExit) as raised:
            probe.verify(self.ROWS, "no-such-terminal", "holder")
        self.assertIn("not in this worktree's terminal list", str(raised.exception.code))


class LogShowTests(unittest.TestCase):
    """The report's capture goes through `log_show`: one command shape and one
    way to fail."""

    SINCE = datetime.datetime(2026, 11, 8, 10, 0, 0)
    CAPTURE_COMMAND = (
        "/usr/bin/log show --start '2026-11-08 10:00:00' --info --predicate"
        " 'subsystem == \"com.tbd.app\" AND category == \"terminallatency\"'"
    )

    def test_the_capture_reads_info_lines_from_the_run_start(self):
        completed = subprocess.CompletedProcess(args=[], returncode=0, stdout="lines\n", stderr="")
        with mock.patch.object(probe.subprocess, "run", return_value=completed) as run:
            self.assertEqual(probe.capture_log(self.SINCE), "lines\n")
        self.assertEqual(
            run.call_args.args[0],
            [
                "/usr/bin/log", "show", "--start", "2026-11-08 10:00:00", "--info", "--predicate",
                'subsystem == "com.tbd.app" AND category == "terminallatency"',
            ],
        )
        self.assertEqual(run.call_args.kwargs["timeout"], probe.LOG_SHOW_TIMEOUT_SECONDS)

    def failure(self, error: Exception) -> str:
        with mock.patch.object(probe.subprocess, "run", side_effect=error), self.assertRaises(SystemExit) as raised:
            probe.capture_log(self.SINCE)
        return str(raised.exception.code)

    def test_a_capture_that_times_out_names_the_command_to_rerun(self):
        message = self.failure(subprocess.TimeoutExpired(cmd="log", timeout=120))
        self.assertTrue(message.startswith(
            f"`{self.CAPTURE_COMMAND}` did not return within {probe.LOG_SHOW_TIMEOUT_SECONDS}s,"
            " so this run has no capture to report."
        ), message)
        self.assertIn("re-run that command by hand and pipe it to terminal-latency-report.py.", message)

    def test_a_failed_capture_names_the_exit_and_the_command(self):
        message = self.failure(subprocess.CalledProcessError(64, "log", output="", stderr="log: bad predicate\n"))
        self.assertTrue(message.startswith("`/usr/bin/log show --start "), message)
        self.assertIn("` failed (exit 64: log: bad predicate), so this run has no capture to report.", message)


class RunTests(unittest.TestCase):
    def test_arms_interleave_a_b_b_a(self):
        with tempfile.TemporaryDirectory() as scratch:
            directory = Path(scratch)
            load_map = {arm: {} for arm in probe.ARMS}
            requested = {arm: 0 for arm in probe.ARMS}
            probe.run_samples(directory, TERMINALS, 2, 0.0, load_map, requested, probe.ARMS)
            written = [
                json.loads(path.read_text(encoding="utf-8"))
                for path in sorted(directory.glob("terminal-latency-probe.*.json"))
            ]
        self.assertEqual([request["seq"] for request in written], [1, 2, 3, 4])
        self.assertEqual(
            [request["terminalID"] for request in written],
            [TMUX_ID, HOLDER_ID, HOLDER_ID, TMUX_ID],
        )
        self.assertEqual({arm: sorted(readings) for arm, readings in load_map.items()},
                         {"tmux": ["1", "4"], "holder": ["2", "3"]})
        self.assertEqual(requested, {"tmux": 2, "holder": 2})

    def test_echoes_count_by_transport_and_id(self):
        capture = report.parse([
            f"x echo transport=tmux terminal={TMUX_ID} seq=1 ms=1.000",
            f"x echo transport=holder terminal={HOLDER_ID.lower()} seq=2 ms=1.000",
            f"x echo transport=holder terminal={AGENT_ID} seq=3 ms=1.000",
            f"x echo transport=tmux terminal={HOLDER_ID} seq=4 ms=1.000",
        ])
        self.assertEqual(
            probe.count_answered(capture, TERMINALS, {"tmux": "tmux", "holder": "holder"}),
            {"tmux": 1, "holder": 1},
        )


class WholeRun:
    """Runs `main` with every outside call replaced."""

    def __init__(self, rows: list[dict], capture: str, loads: list[float]) -> None:
        self.rows = rows
        self.capture = capture
        self.loads = loads

    def run(self, argv):
        """`main`'s exit status, stdout and stderr, and the request files
        written."""
        stdout, stderr = io.StringIO(), io.StringIO()
        written: list[str] = []
        real_run_samples = probe.run_samples
        loads = iter(self.loads)

        def run_samples(directory, *args, **kwargs):
            real_run_samples(directory, *args, **kwargs)
            written.extend(sorted(path.name for path in directory.glob("terminal-latency-probe.*")))

        with tempfile.TemporaryDirectory() as scratch, contextlib.ExitStack() as stack:
            # The machine's real load would decide the bands.
            stack.enter_context(mock.patch.object(probe.os, "getloadavg", lambda: (next(loads), 0.0, 0.0)))
            stack.enter_context(mock.patch.object(probe, "runtime_dir", lambda: Path(scratch)))
            stack.enter_context(mock.patch.object(probe, "terminal_rows", lambda tbd, worktree: self.rows))
            stack.enter_context(mock.patch.object(probe, "capture_log", lambda since: self.capture))
            stack.enter_context(mock.patch.object(probe, "run_samples", run_samples))
            stack.enter_context(mock.patch.object(probe.time, "sleep", lambda seconds: None))
            stack.enter_context(contextlib.redirect_stdout(stdout))
            stack.enter_context(contextlib.redirect_stderr(stderr))
            try:
                status = probe.main(argv)
            except SystemExit as exit_:
                status = exit_.code
        return status, stdout.getvalue(), stderr.getvalue(), written


class TransportRunTests(unittest.TestCase):
    """Whole runs of `main`: the report, and a refusal."""

    ROWS = [
        {"id": TMUX_ID, "kind": "shell", "transport": "tmux"},
        {"id": HOLDER_ID, "kind": "shell", "transport": "holder"},
    ]
    ARGV = ["--worktree", "w", "--tmux-terminal", TMUX_ID, "--holder-terminal", HOLDER_ID,
            "--samples", "2", "--gap-ms", "0"]

    def run_main(self, capture: str):
        # Requests 1 and 2 at idle, 3 and 4 under load: each arm gets one
        # sample in each band.
        return WholeRun(self.ROWS, capture, [1.0, 1.0, 30.0, 30.0]).run(self.ARGV)

    def test_a_complete_run_reports_by_transport(self):
        capture = "\n".join([
            f"x echo transport=tmux terminal={TMUX_ID} seq=1 ms=3.000",
            f"x echo transport=holder terminal={HOLDER_ID} seq=2 ms=1.000",
            f"x echo transport=holder terminal={HOLDER_ID} seq=3 ms=1.000",
            f"x echo transport=tmux terminal={TMUX_ID} seq=4 ms=3.000",
        ])
        status, out, err, written = self.run_main(capture)
        self.assertEqual(status, 0, err)
        self.assertEqual(len(written), 4)
        self.assertTrue(out.startswith("terminal transport latency, milliseconds\n"), out)
        self.assertIn("(compares transports)", out)
        self.assertIn("tmux all               n=2", out)
        self.assertIn("holder flatness        p90 load / p90 idle = 1.00x (WITHIN the 2x bound)", out)

    def test_a_missing_echo_refuses_the_report(self):
        capture = "\n".join([
            f"x echo transport=tmux terminal={TMUX_ID} seq=1 ms=3.000",
            f"x echo transport=holder terminal={HOLDER_ID} seq=2 ms=1.000",
            f"x echo transport=tmux terminal={TMUX_ID} seq=4 ms=3.000",
        ])
        status, out, err, _ = self.run_main(capture)
        self.assertEqual(status, 1)
        self.assertIn("REFUSING TO REPORT — an arm's echoes do not match its requests:", err)
        self.assertIn("holder: 1 echoes for 2 requests", err)
        self.assertEqual(out, "")


if __name__ == "__main__":
    unittest.main()
