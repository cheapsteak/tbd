import CryptoKit
import Darwin
import Foundation
import os
import Testing
@testable import TBDApp
import TestSupport

/// Tier 2: `PTYProcess` against real children on real ptys. No daemon, no
/// `~/tbd`, no main actor.
///
/// Each test receives its exit reports on a serial queue of its own, where
/// production uses `.main`. Nothing under test depends on which serial
/// queue that is, and a private one is what lets a test hold the reports back
/// (`holdingExitReports`). `TerminalTeardownReapTests` covers the main-queue
/// configuration through the coordinator that owns it.
///
/// **No child outlives its test.** Every test registers `dispose()` in a
/// `defer` straight after the start succeeds, before anything can throw. It
/// stops the process, waits for any exit report in flight, and kills and reaps
/// the child when nothing reported its exit and the test did not reap it
/// itself. Children that a test's child leaves behind (`adoptStray`) are
/// killed there too.
///
/// **No test blocks a concurrency worker.** These tests run on Swift
/// concurrency's cooperative pool, which has a thread per core, three on a CI
/// runner, and every suite in the process shares it. So whatever waits —
/// `terminate()` joining the reader, a `deinit` doing the same, `waitpid`, a
/// sync on the exit queue — runs on a thread of its own (`runOnThread`, and
/// `dispose()` hands its teardown to one), and the tests wait by polling.
@Suite("PTYProcess", .fastPassBounded)
struct PTYProcessTests {

    /// How long `terminate()` may take: a quarter of a `sleep 120` child's
    /// lifetime, so a join that waited for the child to exit cannot pass. A
    /// healthy one takes milliseconds.
    private static let terminateHangGuard: Duration = .seconds(30)

    /// 200 KB, far more than a pty's input queue holds, so a write of it
    /// meets partial writes and `EAGAIN`.
    private static let largePayload = (0..<204_800).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ ($0 >> 8)) }

    /// Prints `R` once its pty is in raw mode, then the MD5 of the next
    /// `largePayload.count` bytes of its input. Raw mode passes every byte
    /// value through unchanged, and `md5` proves they all arrived, in order.
    private static let hashLargePayload =
        "/bin/stty raw -echo; printf R; /usr/bin/head -c \(largePayload.count) | /sbin/md5 -q"

    /// What `hashLargePayload` prints when its input is `largePayload`.
    private static let largePayloadAnswer =
        "R" + Insecure.MD5.hash(data: Data(largePayload)).map { String(format: "%02x", $0) }.joined() + "\n"

    // MARK: - Spawn

    /// 50,000 numbered lines are 288,894 bytes, so the output spans many
    /// reads, including full 64 KB buffers, and a chunk lost, repeated or
    /// reordered shows as a wrong number.
    ///
    /// Output processing is off (`stty -opost`), so the bytes arrive as the
    /// child wrote them. With `onlcr` on, the macOS tty now and then turns a
    /// newline into `\r\r\n` when its output queue fills partway through the
    /// conversion: 1 to 5 extra bytes in 250,000 on a local run, 16 on a CI
    /// run, and the same from a C program reading the pty directly. That is
    /// the tty's doing, not the reader's, so this test leaves it out.
    @Test("delivers the child's output in order and in full, then its exit")
    func deliversOutputAndExit() async throws {
        let child = try PTYChild.start("/bin/sh", ["-c", "/bin/stty -opost; /usr/bin/seq 1 50000"])
        defer { child.dispose() }
        try await child.waitUntilFinished()

        // Compared outside the macro, which would print both arrays whole.
        let expected = Array((1...50_000).map { "\($0)\n" }.joined().utf8)
        let output = child.recorder.output
        let complete = output == expected
        #expect(child.recorder.exits == [0], "\(child.summary)")
        #expect(complete, "\(PTYProbe.firstDifference(output, expected)). \(child.summary)")
    }

    /// libdispatch's and Swift concurrency's threads block nearly every
    /// signal, and a signal mask survives `fork` and `execve`. This starts the
    /// child from a thread that blocks SIGTERM and SIGHUP, so a child that kept
    /// that mask would outlive both, and the reap below would time out.
    @Test("a child started from a thread that blocks SIGTERM and SIGHUP still ends on terminate()")
    func startsWithAnEmptySignalMask() async throws {
        let child = try await PTYChild.startOnThread(blocking: [SIGTERM, SIGHUP], "/bin/sleep", ["120"])
        defer { child.dispose() }

        _ = try await child.terminateOffThread()
        let status = try await child.reapItself(within: Self.terminateHangGuard)

        let endedBy = WaitStatus.termSignal(status)
        #expect(endedBy == SIGTERM || endedBy == SIGHUP, "the child \(WaitStatus.describe(status))")
    }

    /// A pipe held open without `FD_CLOEXEC`, as the app holds another
    /// subprocess's pipe while it spawns that subprocess. A child that
    /// inherited the write end would keep that pipe's reader from seeing end
    /// of file for as long as the child lived.
    @Test("the child inherits no descriptor but its terminal")
    func inheritsOnlyItsTerminal() async throws {
        var pipeEnds: [Int32] = [-1, -1]
        let piped = pipe(&pipeEnds) == 0
        try #require(piped, "pipe failed: errno \(errno)")
        let ends = pipeEnds
        defer {
            for end in ends { close(end) }
        }
        let inheritable = !ends.contains(where: PTYProbe.isCloseOnExec)
        try #require(inheritable, "the premise: both ends are inheritable")
        // `[` is a builtin, so `/dev/fd` lists the shell's own descriptors.
        let script = ends.map { "[ -e /dev/fd/\($0) ] && echo \($0)=open || echo \($0)=closed" }
            .joined(separator: "; ")
        let child = try PTYChild.start("/bin/sh", ["-c", script])
        defer { child.dispose() }
        try await child.waitUntilFinished()

        let expected = ends.map { "\($0)=closed\r\n" }.joined()
        #expect(child.recorder.exits == [0], "\(child.summary)")
        #expect(child.recorder.text == expected, "\(child.summary)")
    }

    /// The output needs `argv` to be exactly the executable followed by
    /// `args`: without the executable in front, `sh` takes `-c` as its own
    /// name and the script for a file to run.
    @Test("passes argv verbatim, with the executable as argv[0]")
    func passesArgvVerbatim() async throws {
        let script = #"printf '[%s]' "$0" "$@""#
        let child = try PTYChild.start("/bin/sh", ["-c", script, "zero", "one", "two words", ""])
        defer { child.dispose() }
        try await child.waitUntilFinished()

        #expect(child.recorder.exits == [0], "\(child.summary)")
        #expect(child.recorder.text == "[zero][one][two words][]", "\(child.summary)")
    }

    /// The pty may turn the line's newline into a carriage return and a
    /// newline of its own, so the test reads the text up to the line break.
    @Test("a missing executable writes its name and errno to the terminal, then exits 127")
    func reportsAFailedExec() async throws {
        let missing = "/nonexistent/tbd-pty-process-message"
        let child = try PTYChild.start(missing)
        defer { child.dispose() }
        try await child.waitUntilFinished()

        let expected = "tbd: cannot execute \(missing): errno \(ENOENT)"
        #expect(child.recorder.text.hasPrefix(expected), "\(child.summary)")
        #expect(child.recorder.exits == [127 << 8], "\(child.summary)")
    }

    @Test("the failure line renders any errno")
    func rendersTheErrno() {
        let message = ExecFailureMessage(executable: "x")
        defer { message.deallocate() }
        let cases: [(Int32, String)] = [
            (0, "0"), (2, "2"), (13, "13"), (100, "100"),
            (Int32.max, "2147483647"), (-1, "-1"), (Int32.min, "-2147483648"),
        ]
        for (code, digits) in cases {
            #expect(message.line(errno: code) == "tbd: cannot execute x: errno \(digits)\r\n")
        }
    }

    @Test("passes the environment verbatim and adds nothing, not even TERM")
    func passesTheEnvironmentVerbatim() async throws {
        let environment = ["PATH=/usr/bin:/bin", "TBD_PTY_PROBE=a b=c", "EMPTY="]
        let child = try PTYChild.start("/usr/bin/env", environment: environment)
        defer { child.dispose() }
        try await child.waitUntilFinished()

        let lines = child.recorder.text.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        #expect(child.recorder.exits == [0], "\(child.summary)")
        #expect(lines == environment, "\(child.summary)")
    }

    @Test("starts at the delegate's window size, and setWindowSize changes it while the master is open")
    func appliesWindowSizes() async throws {
        let recorder = PTYRecorder(windowSize: winsize(ws_row: 37, ws_col: 101, ws_xpixel: 0, ws_ypixel: 0))
        let script = "/bin/stty size; read line; /bin/stty size"
        let child = try PTYChild.start("/bin/sh", ["-c", script], recorder: recorder)
        defer { child.dispose() }
        try await child.wait(for: "the first stty size") { recorder.text.contains("37 101") }

        let resized = child.process.setWindowSize(winsize(ws_row: 50, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0))
        child.process.send(data: Array("go\n".utf8)[...])
        try await child.waitUntilFinished()
        let resizedAfterEnd = child.process.setWindowSize(
            winsize(ws_row: 10, ws_col: 10, ws_xpixel: 0, ws_ypixel: 0))

        #expect(resized, "setWindowSize failed on a live master. \(child.summary)")
        #expect(recorder.text.contains("50 120"), "\(child.summary)")
        #expect(recorder.exits == [0], "\(child.summary)")
        #expect(!resizedAfterEnd, "setWindowSize reported success after the reader closed the master")
    }

    // MARK: - Exit

    struct StatusCase: Sendable, CustomTestStringConvertible {
        let label: String
        let executable: String
        let args: [String]
        /// The raw `waitpid` status, not its `WEXITSTATUS`.
        let status: Int32
        var testDescription: String { label }

        static let all: [StatusCase] = [
            StatusCase(label: "exit 3", executable: "/bin/sh", args: ["-c", "exit 3"], status: 3 << 8),
            StatusCase(label: "SIGKILL", executable: "/bin/sh", args: ["-c", "kill -9 $$"], status: SIGKILL),
            // `execve` fails in the child, which then runs `_exit(127)`.
            StatusCase(
                label: "a missing executable", executable: "/nonexistent/tbd-pty-process-test",
                args: [], status: 127 << 8),
        ]
    }

    @Test("reports the raw waitpid status", arguments: StatusCase.all)
    func reportsTheRawWaitStatus(_ statusCase: StatusCase) async throws {
        let child = try PTYChild.start(statusCase.executable, statusCase.args)
        defer { child.dispose() }
        try await child.waitUntilFinished()

        #expect(child.recorder.exits == [statusCase.status], "\(child.summary)")
    }

    /// A child that exits at once can be gone before `startProcess` returns,
    /// so this pins the start's order: handler installed and state published
    /// before `activate()`. Either one out of order loses the report and the
    /// wait times out.
    ///
    /// It also pins the blocking fallback in the reap, though only
    /// statistically. The exit event can arrive before the child is waitable,
    /// and a reap that tried `WNOHANG` alone would report status 0 for that
    /// child instead of `false`'s 256. A kqueue probe saw that for 7 and for
    /// 54 of 3,000 children in two runs, so 300 children here catch a
    /// `WNOHANG`-only reap on between about half and nearly all runs.
    @Test("reports every child that exits at once, exactly once and with its status")
    func reportsImmediateExits() async throws {
        for round in 1...30 {
            var children: [PTYChild] = []
            defer { children.forEach { $0.dispose() } }
            for _ in 1...10 {
                let child = try PTYChild.start("/usr/bin/false")
                children.append(child)
            }
            for child in children {
                try await child.waitUntilFinished()
            }
            let wrong = children.filter { $0.recorder.exits != [1 << 8] }
            let details = wrong.map { $0.summary }.joined(separator: " | ")
            #expect(wrong.isEmpty, """
                round \(round): \(wrong.count) of \(children.count) children reported other than \
                one exit with status 256: \(details)
                """)
            if !wrong.isEmpty { return }
        }
    }

    /// The reader sees the end of output and closes the master while the exit
    /// reports are held back, so end of file demonstrably comes first. The
    /// monitor must stay armed through it.
    @Test("an exit is still reported when the end of output came first")
    func reportsAnExitAfterEndOfOutput() async throws {
        let child = try PTYChild.start("/bin/sh", ["-c", "printf done; exit 4"], holdingExitReports: true)
        defer { child.dispose() }
        try await child.wait(for: "the end of output, with exit reports held") { child.process.childfd == -1 }
        let reportsBeforeRelease = child.recorder.exits
        let pidBeforeRelease = child.process.shellPid

        child.releaseExitReports()
        try await child.wait(for: "the exit report once released") { !child.recorder.exits.isEmpty }
        try await child.flushExitReports()

        #expect(reportsBeforeRelease.isEmpty, "\(child.summary)")
        #expect(pidBeforeRelease == child.pid, "end of output released the pid before the exit was seen")
        #expect(child.recorder.text == "done", "\(child.summary)")
        #expect(child.recorder.exits == [4 << 8], "\(child.summary)")
    }

    /// The reader takes `A` and then sleeps in `dataReceived` for 2 s, while
    /// the shell prints `B` and exits 0.3 s later, so the child exits with `B`
    /// unread. Unless the session holds its own reference to the terminal
    /// (see **Exit** in `PTYProcess`), the exit discards `B` 600 ms later,
    /// inside the reader's sleep, and the reader then finds end of file.
    /// Probed in C, that lost `B` in 5 runs of 5 without the reference and in
    /// none with it.
    ///
    /// dash, because `/bin/sh` is bash, and bash opens `/dev/tty` itself,
    /// which would keep `B` whatever `PTYProcess` did. A reader that reads
    /// `AB` at once, because it ran late, passes as well: the test can only
    /// fail when output is lost. Each call sleeps, so it takes about 4 s.
    @Test("keeps the output a child wrote just before it exited, however late the reader reads it")
    func keepsOutputTheReaderReadsLate() async throws {
        let recorder = PTYRecorder(dataDelay: 2_000_000)
        let child = try PTYChild.start(
            "/bin/dash", ["-c", "printf A; /bin/sleep 0.3; printf B"], recorder: recorder)
        defer { child.dispose() }
        try await child.waitUntilFinished()

        #expect(child.recorder.exits == [0], "\(child.summary)")
        #expect(child.recorder.text == "AB", "\(child.summary)")
    }

    // MARK: - Write

    /// Sent in two parts, so the second queues behind the first.
    @Test("send delivers a write far larger than the pty's input queue, byte for byte")
    func sendsALargeWriteCompletely() async throws {
        let child = try PTYChild.start("/bin/sh", ["-c", Self.hashLargePayload])
        defer { child.dispose() }
        try await child.wait(for: "the child to enter raw mode") { child.recorder.text.hasPrefix("R") }

        let payload = Self.largePayload
        child.process.send(data: payload[..<100_000])
        child.process.send(data: payload[100_000...])
        try await child.waitUntilFinished()

        #expect(child.recorder.exits == [0], "\(child.summary)")
        #expect(child.recorder.text == Self.largePayloadAnswer, "\(child.summary)")
    }

    /// libdispatch's constrained worker pool is full whenever enough of the
    /// process's global-queue work is blocked, and in a test run it often is:
    /// a CI runner has 15 slots. A `DispatchIO` write needs that pool to
    /// start, so a `send` that wrote through one delivered nothing here
    /// until the pool drained. The pool is held only until the answer
    /// arrives; the 10 s bound is for that failure.
    @Test("send delivers its bytes while libdispatch's constrained worker pool is full")
    func sendsWhileTheConstrainedPoolIsFull() async throws {
        let child = try PTYChild.start("/bin/sh", ["-c", Self.hashLargePayload])
        defer { child.dispose() }
        try await child.wait(for: "the child to enter raw mode") { child.recorder.text.hasPrefix("R") }

        let exhaustion = ConstrainedPoolExhaustion()
        defer { exhaustion.release() }
        // Not reaching `cap` means the pool was already partly full; see the
        // fixture. The wait is short because it starves sibling suites.
        _ = await pollUntilTrue(timeout: .seconds(2), pollInterval: .milliseconds(10)) {
            exhaustion.parked >= exhaustion.cap
        }
        let parked = exhaustion.parked
        let sent = ContinuousClock.now
        child.process.send(data: Self.largePayload[...])
        let answered = await pollUntilTrue(timeout: .seconds(10), pollInterval: .milliseconds(10)) {
            child.recorder.output.count >= Self.largePayloadAnswer.utf8.count
        }
        let took = ContinuousClock.now - sent
        exhaustion.release()
        try await child.waitUntilFinished()

        #expect(answered == .satisfied, """
            no answer within \(took) with \(parked) of \(exhaustion.cap) worker slots parked. \
            \(child.summary)
            """)
        #expect(child.recorder.text == Self.largePayloadAnswer, "\(child.summary)")
    }

    // MARK: - Teardown

    /// `terminate()` cancels the monitor, so nothing reaps the child: the
    /// test's own `waitpid` gets it, which it could not if `terminate()` or
    /// the exit handler had. Closing the master hangs up the child, so it dies
    /// of SIGHUP or SIGTERM, whichever lands first.
    @Test("terminate() returns promptly, ends the child, reports nothing and leaves the reap to its caller")
    func terminateEndsTheChildAndLeavesItUnreaped() async throws {
        let child = try PTYChild.start("/bin/sleep", ["120"])
        defer { child.dispose() }

        let took = try await child.terminateOffThread()
        let status = try await child.reapItself()
        try await child.flushExitReports()

        #expect(took < Self.terminateHangGuard, "terminate() took \(took). \(child.summary)")
        let endedBy = WaitStatus.termSignal(status)
        #expect(endedBy == SIGTERM || endedBy == SIGHUP, "the child \(WaitStatus.describe(status))")
        #expect(child.recorder.exits.isEmpty, "\(child.summary)")
        #expect(child.process.shellPid == 0)
        #expect(child.process.childfd == -1)
    }

    /// The shell and its background `sleep` ignore SIGHUP, so closing the
    /// master ends neither, and SIGTERM is the only thing that can end the
    /// shell. Both share the shell's process group, so a signal to the group
    /// would end the `sleep` too.
    @Test("terminate() sends SIGTERM to the child alone, never to its process group")
    func terminateSignalsTheChildAlone() async throws {
        let script = #"trap '' HUP; /bin/sleep 120 & echo "stray=$!"; wait"#
        let child = try PTYChild.start("/bin/sh", ["-c", script])
        defer { child.dispose() }
        try await child.wait(for: "the background sleep's pid") {
            PTYProbe.strayPID(in: child.recorder.text) != nil
        }
        let stray = PTYProbe.strayPID(in: child.recorder.text) ?? 0
        child.adoptStray(stray)

        _ = try await child.terminateOffThread()
        let status = try await child.reapItself()
        let strayAlive = stray > 0 && kill(stray, 0) == 0

        #expect(WaitStatus.termSignal(status) == SIGTERM, "the child \(WaitStatus.describe(status))")
        #expect(strayAlive, "the child's background sleep (pid \(stray)) did not survive terminate()")
    }

    /// Every `dataReceived` call sleeps 50 ms while `yes` floods the pty, so
    /// the reader is almost always inside one when `terminate()` starts. A
    /// `terminate()` that only woke the reader would return with that call
    /// still running.
    @Test("terminate() waits for a dataReceived call in progress, and none follows it")
    func terminateWaitsForTheReader() async throws {
        let recorder = PTYRecorder(dataDelay: 50_000)
        let child = try PTYChild.start("/usr/bin/yes", ["pty"], recorder: recorder)
        defer { child.dispose() }
        try await child.wait(for: "the flood to reach the delegate") { recorder.progress.calls >= 2 }

        let observed = try await child.runOffThread("terminate() during a slow dataReceived") { () -> JoinObservation in
            let before = recorder.progress
            let started = ContinuousClock.now
            child.process.terminate()
            let took = ContinuousClock.now - started
            let atReturn = recorder.progress
            usleep(200_000)
            return JoinObservation(
                before: before, atReturn: atReturn, callsLater: recorder.progress.calls, took: took)
        }
        _ = try await child.reapItself()

        #expect(observed.atReturn.inProgress == 0, "terminate() returned mid-call. \(observed)")
        #expect(observed.callsLater == observed.atReturn.calls, "data arrived after terminate(). \(observed)")
        #expect(observed.took < Self.terminateHangGuard, "\(observed)")
    }

    /// The exit reports are held while the child exits, so its exit is
    /// pending on the monitor's queue when `terminate()` runs. Releasing them
    /// afterwards must neither reap the child nor report it: the child is
    /// still an unreaped zombie for the test's own `waitpid`.
    ///
    /// Two things stop the handler, and this goes red only when neither
    /// does: `terminate()` cancels the monitor, which can discard the pending
    /// invocation, and it zeroes `shellPid` first, which makes an invocation
    /// that runs anyway return before its `waitpid`. A handler already running
    /// when the cancel lands is a window too narrow for a test to hold open,
    /// so the zeroed `shellPid` alone rests on reading `childExited`.
    @Test("an exit pending when terminate() runs is neither reaped nor reported")
    func aQueuedExitHandlerAfterTerminateNeitherReapsNorReports() async throws {
        let child = try PTYChild.start("/usr/bin/true", holdingExitReports: true)
        defer { child.dispose() }
        try await child.wait(for: "the child to exit, unreaped") { PTYProbe.isUnreapedZombie(child.pid) }

        _ = try await child.terminateOffThread()
        child.releaseExitReports()
        try await child.flushExitReports()
        let stillUnreaped = PTYProbe.isUnreapedZombie(child.pid)
        let status = try await child.reapItself()

        #expect(stillUnreaped, "the exit handler reaped the child after terminate(). \(child.summary)")
        #expect(child.recorder.exits.isEmpty, "\(child.summary)")
        #expect(status == 0, "the child \(WaitStatus.describe(status))")
    }

    /// On a thread of its own, because the `deinit` joins the reader and the
    /// reap waits for the child.
    @Test("dropping the last reference deinitializes the process while its child still runs")
    func deinitializesWhileTheChildRuns() async throws {
        let outcome = try await runOnThread("a start, a drop and a reap") { () throws -> DropOutcome in
            let recorder = PTYRecorder()
            weak var weakProcess: PTYProcess?
            var pid: pid_t = 0
            do {
                let process = PTYProcess(
                    delegate: recorder, dispatchQueue: DispatchQueue(label: PTYChild.queueLabel))
                try process.startProcess(executable: "/bin/sleep", args: ["120"], environment: [PTYChild.path])
                pid = process.shellPid
                weakProcess = process
            }
            let leaked = weakProcess
            // Only when the test fails: stops the leaked process's monitor, so
            // the reap below is the only wait on the child.
            leaked?.terminate()
            if pid > 0 {
                kill(pid, SIGKILL)
                ChildReaper.reapBlocking(pid: pid)
            }
            return DropOutcome(pid: pid, leaked: leaked != nil)
        }

        #expect(outcome.pid > 0)
        #expect(!outcome.leaked, "something still holds the PTYProcess, so its pty stays open after its owner let go")
    }

    @Test("a second start throws and starts nothing")
    func aSecondStartThrows() async throws {
        let child = try PTYChild.start("/bin/sleep", ["120"])
        defer { child.dispose() }

        let error = #expect(throws: PTYProcess.SpawnError.self) {
            try child.process.startProcess(executable: "/usr/bin/true", args: [], environment: [])
        }
        #expect(error?.step == .alreadyStarted)
        #expect(child.process.shellPid == child.pid)
    }

    // MARK: - Descriptors

    /// The premise of the next test, asserted rather than assumed: a new pty
    /// master is inheritable, so a close-on-exec flag on `PTYProcess`'s can
    /// only be its own doing.
    @Test("a fresh pty master is inheritable")
    func aFreshPseudoTerminalIsInheritable() throws {
        let primaryFD = posix_openpt(O_RDWR | O_NOCTTY)
        try #require(primaryFD >= 0, "posix_openpt failed: errno \(errno)")
        defer { close(primaryFD) }
        #expect(!PTYProbe.isCloseOnExec(primaryFD), """
            posix_openpt now returns a close-on-exec master, so the close-on-exec test below is \
            vacuous and must be rewritten
            """)
    }

    /// Finds every descriptor in this process open on the child's master
    /// device, which is the master alone. A child that another thread starts
    /// later must not inherit it.
    @Test("marks the master close-on-exec")
    func marksItsDescriptorsCloseOnExec() async throws {
        let child = try PTYChild.start("/bin/sleep", ["120"])
        defer { child.dispose() }
        let primaryFD = child.process.childfd
        try #require(primaryFD >= 0, "\(child.summary)")
        var primaryStat = stat()
        let statResult = fstat(primaryFD, &primaryStat)
        try #require(statResult == 0 && primaryStat.st_rdev != 0, "fstat failed: errno \(errno)")

        let sharing = PTYProbe.descriptors(onDevice: primaryStat.st_rdev)
        let inheritable = sharing.filter { !PTYProbe.isCloseOnExec($0) }

        #expect(!sharing.isEmpty, "descriptors on the master's device: \(sharing)")
        #expect(inheritable.isEmpty, "inheritable: \(inheritable) of \(sharing)")
    }
}

// MARK: - Fixture

/// Polls `condition` every 10 ms until it holds, sleeping between polls, so
/// the wait never holds a concurrency worker. `context` ends a failure's
/// message.
private func pollFor(
    _ what: String, within timeout: Duration = TestDeadlines.saturatedPass,
    context: () -> String = { "" }, _ condition: () -> Bool
) async throws {
    let started = ContinuousClock.now
    let outcome = await pollUntilTrue(timeout: timeout, pollInterval: .milliseconds(10)) {
        condition()
    }
    switch outcome {
    case .satisfied:
        return
    case .cancelled:
        throw PTYTestFailure(
            "the wait for \(what) was cancelled after \(ContinuousClock.now - started): the time "
                + "limit fired or the run is ending, which says nothing about PTYProcess. \(context())")
    case .timedOut:
        throw PTYTestFailure(
            "waited \(ContinuousClock.now - started) for \(what), and it never came. \(context())")
    }
}

/// Runs `body` on a thread of its own and polls for its result, so a call
/// that blocks, or hangs, never holds a concurrency worker.
private func runOnThread<T: Sendable>(
    _ what: String, context: () -> String = { "" }, _ body: @escaping @Sendable () throws -> T
) async throws -> T {
    let result = OSAllocatedUnfairLock<Result<T, any Error>?>(initialState: nil)
    Thread {
        let outcome = Result<T, any Error> { try body() }
        result.withLock { $0 = outcome }
    }.start()
    try await pollFor(what, context: context) { result.withLock { $0 != nil } }
    guard let outcome = result.withLock({ $0 }) else {
        throw PTYTestFailure("\(what) finished without a result. \(context())")
    }
    return try outcome.get()
}

/// What `deinitializesWhileTheChildRuns` saw on its thread.
private struct DropOutcome: Sendable {
    let pid: pid_t
    let leaked: Bool
}

/// What `terminateWaitsForTheReader` saw from its terminating thread.
private struct JoinObservation: Sendable, CustomStringConvertible {
    let before: PTYRecorder.Progress
    let atReturn: PTYRecorder.Progress
    let callsLater: Int
    let took: Duration

    var description: String {
        "calls in progress when terminate() began: \(before.inProgress), when it returned: "
            + "\(atReturn.inProgress); calls by its return: \(atReturn.calls), 200 ms later: "
            + "\(callsLater); terminate() took \(took)"
    }
}

/// A `PTYProcessDelegate` that records everything, from any thread.
private final class PTYRecorder: PTYProcessDelegate, @unchecked Sendable {
    struct Progress: Sendable {
        let calls: Int
        let inProgress: Int
    }

    private struct State: Sendable {
        var output: [UInt8] = []
        /// Raw statuses; -1 stands for a nil `exitCode`, which never comes.
        var exits: [Int32] = []
        var calls = 0
        var inProgress = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let windowSize: winsize
    private let dataDelay: useconds_t

    init(
        windowSize: winsize = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0),
        dataDelay: useconds_t = 0
    ) {
        self.windowSize = windowSize
        self.dataDelay = dataDelay
    }

    var output: [UInt8] { state.withLock { $0.output } }
    /// The output as text, or a note when it is not UTF-8.
    var text: String {
        let bytes = output
        return String(bytes: bytes, encoding: .utf8) ?? "<\(bytes.count) bytes, not UTF-8>"
    }
    var exits: [Int32] { state.withLock { $0.exits } }
    var progress: Progress { state.withLock { Progress(calls: $0.calls, inProgress: $0.inProgress) } }

    func processTerminated(_ source: PTYProcess, exitCode: Int32?) {
        state.withLock { $0.exits.append(exitCode ?? -1) }
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        state.withLock { state in
            state.calls += 1
            state.inProgress += 1
            state.output.append(contentsOf: slice)
        }
        if dataDelay > 0 { usleep(dataDelay) }
        state.withLock { $0.inProgress -= 1 }
    }

    func getWindowSize() -> winsize { windowSize }
}

/// What a start that failed with ENXIO ("Device not configured") needs to be
/// diagnosed on a repeat: the machine's pty limit, and how many pty devices
/// exist. `startProcess` has already retried the ENXIO (`PTYAllocation`), so
/// one that reaches here outlasted every attempt. The test throws it, never
/// retrying or skipping; this only records the numbers beside it.
private struct PTYDeviceDiagnostic: CustomStringConvertible {
    let step: String
    let ptmxMax: Int32?
    let ttyDeviceCount: Int

    static func current(for error: PTYProcess.SpawnError) -> PTYDeviceDiagnostic {
        var limit: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let read = sysctlbyname("kern.tty.ptmx_max", &limit, &size, nil, 0)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []
        return PTYDeviceDiagnostic(
            step: error.step.rawValue,
            ptmxMax: read == 0 ? limit : nil,
            ttyDeviceCount: entries.filter { $0.hasPrefix("ttys") }.count)
    }

    var description: String {
        let limit = ptmxMax.map(String.init) ?? "unreadable"
        return "pty start failed with ENXIO at \(step) on every attempt: kern.tty.ptmx_max is "
            + "\(limit), \(ttyDeviceCount) /dev/ttys* devices exist. A count near the limit means "
            + "the machine ran out of ptys; one far below it means a pty number stayed in its "
            + "revoke through every retry."
    }
}

/// One `PTYProcess` with a running child, its recorder and its exit queue.
private final class PTYChild: @unchecked Sendable {
    static let path = "PATH=/usr/bin:/bin:/usr/sbin:/sbin"
    static let queueLabel = "com.tbd.tests.pty-process"

    let process: PTYProcess
    let recorder: PTYRecorder
    let queue: DispatchQueue
    /// The child's pid as `startProcess` left it; 0 when the exit handler had
    /// already claimed a child that exited at once, which it then reaps and
    /// reports.
    let pid: pid_t

    private struct Flags: Sendable {
        var held: Bool
        var reaped = false
        var strays: [pid_t] = []
    }

    private let flags: OSAllocatedUnfairLock<Flags>

    private init(process: PTYProcess, recorder: PTYRecorder, queue: DispatchQueue, held: Bool) {
        self.process = process
        self.recorder = recorder
        self.queue = queue
        self.pid = process.shellPid
        self.flags = OSAllocatedUnfairLock(initialState: Flags(held: held))
    }

    /// Starts `executable`. With `holdingExitReports`, the exit queue is
    /// suspended before the start, so no exit is reaped or reported until
    /// `releaseExitReports()`.
    static func start(
        _ executable: String, _ args: [String] = [], environment: [String] = [PTYChild.path],
        recorder: PTYRecorder = PTYRecorder(), holdingExitReports: Bool = false
    ) throws -> PTYChild {
        let queue = DispatchQueue(label: queueLabel)
        if holdingExitReports { queue.suspend() }
        let process = PTYProcess(delegate: recorder, dispatchQueue: queue)
        do {
            try process.startProcess(executable: executable, args: args, environment: environment)
        } catch {
            if holdingExitReports { queue.resume() }
            if let spawn = error as? PTYProcess.SpawnError, spawn.errnoValue == ENXIO {
                Issue.record("\(PTYDeviceDiagnostic.current(for: spawn))")
            }
            throw error
        }
        return PTYChild(process: process, recorder: recorder, queue: queue, held: holdingExitReports)
    }

    /// Starts `executable` from a thread of its own that blocks `signals`, as
    /// libdispatch's and Swift concurrency's threads block them.
    static func startOnThread(
        blocking signals: [Int32], _ executable: String, _ args: [String] = []
    ) async throws -> PTYChild {
        try await runOnThread("a start from a thread that blocks \(signals)") { () throws -> PTYChild in
            var blocked = sigset_t()
            sigemptyset(&blocked)
            for number in signals {
                sigaddset(&blocked, number)
            }
            let code = pthread_sigmask(SIG_BLOCK, &blocked, nil)
            guard code == 0 else {
                throw PTYTestFailure("pthread_sigmask failed: \(code)")
            }
            return try PTYChild.start(executable, args)
        }
    }

    func releaseExitReports() {
        let wasHeld = flags.withLock { state in
            defer { state.held = false }
            return state.held
        }
        if wasHeld { queue.resume() }
    }

    /// Waits for any exit report already queued or running. Polls rather
    /// than `queue.sync`, which would hold a concurrency worker meanwhile.
    func flushExitReports() async throws {
        let flushed = OSAllocatedUnfairLock(initialState: false)
        queue.async { flushed.withLock { $0 = true } }
        try await wait(for: "the exit queue to run what was queued before") { flushed.withLock { $0 } }
    }

    /// A process the child left behind, killed by `dispose()`.
    func adoptStray(_ pid: pid_t) {
        guard pid > 0 else { return }
        flags.withLock { $0.strays.append(pid) }
    }

    /// Leaves no child behind. Safe after any test outcome.
    ///
    /// Called from a `defer`, which cannot await, so the teardown runs on a
    /// thread of its own: `terminate()` joins the reader, and the rest waits
    /// on the exit queue and on `waitpid`. The test returns at once, and the
    /// thread finishes within milliseconds.
    func dispose() {
        releaseExitReports()
        Thread { [self] in
            process.terminate()
            // After this, an exit handler has either reaped and reported the
            // child or never will, so a child with no report is still ours.
            queue.sync {}
            let snapshot = flags.withLock { $0 }
            for stray in snapshot.strays {
                kill(stray, SIGKILL)
            }
            // `pid > 0` is load-bearing: `kill(0, SIGKILL)` signals this whole
            // process group, the test process included.
            guard !snapshot.reaped, pid > 0, recorder.exits.isEmpty else { return }
            kill(pid, SIGKILL)
            ChildReaper.reapBlocking(pid: pid)
        }.start()
    }

    func waitUntilFinished() async throws {
        try await wait(for: "the exit report and the end of output") {
            !recorder.exits.isEmpty && process.childfd == -1
        }
        try await flushExitReports()
    }

    func wait(
        for what: String, within timeout: Duration = TestDeadlines.saturatedPass, _ condition: () -> Bool
    ) async throws {
        try await pollFor(what, within: timeout, context: { summary }, condition)
    }

    /// `runOnThread`, with this child's summary on a failure.
    func runOffThread<T: Sendable>(_ what: String, _ body: @escaping @Sendable () -> T) async throws -> T {
        try await runOnThread(what, context: { summary }, body)
    }

    /// Calls `terminate()` off the test's thread and returns how long it took.
    func terminateOffThread() async throws -> Duration {
        let process = self.process
        return try await runOffThread("terminate() to return") {
            let started = ContinuousClock.now
            process.terminate()
            return ContinuousClock.now - started
        }
    }

    /// Reaps the child after the test terminated it, and returns its raw
    /// status. Throws when something else reaped it first, or when it is
    /// still running after `timeout`.
    func reapItself(within timeout: Duration = TestDeadlines.saturatedPass) async throws -> Int32 {
        let pid = self.pid
        var status: Int32 = 0
        var result: pid_t = 0
        var failure: Int32 = 0
        try await wait(for: "the terminated child to become reapable", within: timeout) {
            result = waitpid(pid, &status, WNOHANG)
            failure = result == -1 ? errno : 0
            return result == pid || (result == -1 && failure != EINTR)
        }
        flags.withLock { $0.reaped = true }
        guard result == pid else {
            throw PTYTestFailure(
                "waitpid(\(pid)) failed with errno \(failure): something reaped the child before the "
                    + "test could. \(summary)")
        }
        return status
    }

    var summary: String {
        let output = recorder.output
        let tail = String(bytes: output.suffix(200), encoding: .utf8) ?? "\(Array(output.suffix(200)))"
        return "Child pid \(pid) (shellPid now \(process.shellPid), childfd \(process.childfd)): "
            + "exit reports \(recorder.exits.map(WaitStatus.describe)), \(output.count) bytes of "
            + "output in \(recorder.progress.calls) calls, ending \(tail.debugDescription)."
    }
}

private struct PTYTestFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

private enum WaitStatus {
    /// The signal that ended the child, or nil when it exited or stopped.
    static func termSignal(_ status: Int32) -> Int32? {
        let signal = status & 0x7f
        return signal == 0 || signal == 0x7f ? nil : signal
    }

    static func describe(_ status: Int32) -> String {
        if let signal = termSignal(status) {
            return "was killed by signal \(signal) (raw status \(status))"
        }
        return "exited \((status >> 8) & 0xff) (raw status \(status))"
    }
}

private enum PTYProbe {
    /// Where `actual` first differs from `expected`, with the next few bytes
    /// of each.
    static func firstDifference(_ actual: [UInt8], _ expected: [UInt8]) -> String {
        let shared = min(actual.count, expected.count)
        let index = (0..<shared).first { actual[$0] != expected[$0] } ?? shared
        func excerpt(_ bytes: [UInt8]) -> String {
            let slice = Array(bytes[index..<min(index + 24, bytes.count)])
            return (String(bytes: slice, encoding: .utf8) ?? "\(slice)").debugDescription
        }
        return "\(actual.count) bytes where \(expected.count) were expected; the first difference is at "
            + "byte \(index): \(excerpt(actual)) where \(excerpt(expected)) was expected"
    }

    static func isCloseOnExec(_ fd: Int32) -> Bool {
        let flags = fcntl(fd, F_GETFD)
        return flags >= 0 && (flags & FD_CLOEXEC) != 0
    }

    /// True once `pid` has exited and is still waitable. `WNOWAIT` keeps this
    /// a probe: it leaves the child as it found it.
    static func isUnreapedZombie(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        var info = siginfo_t()
        return waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG) == 0 && info.si_pid == pid
    }

    /// Every descriptor in this process open on the character device `rdev`.
    static func descriptors(onDevice rdev: dev_t) -> [Int32] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd")) ?? []
        return names.compactMap { Int32($0) }.sorted().filter { fd in
            var info = stat()
            return fstat(fd, &info) == 0 && info.st_rdev == rdev
        }
    }

    /// The pid from a complete `stray=<pid>` line.
    static func strayPID(in text: String) -> pid_t? {
        let lines = text.components(separatedBy: "\r\n").dropLast()
        guard let line = lines.first(where: { $0.hasPrefix("stray=") }) else { return nil }
        return pid_t(line.dropFirst("stray=".count))
    }
}
