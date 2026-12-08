// Adapted from SwiftTerm (MIT, Copyright (c) 2019-2026 Miguel de Icaza) b4db5b0, LocalProcess.swift and Pty.swift.
import Darwin
import Foundation
import os
import TBDKernel

private let ptyProcessLogger = Logger(subsystem: "com.tbd.app", category: "ptyProcess")

/// What a ``PTYProcess`` reports to its owner.
///
/// Not actor-isolated, because the three calls arrive on three different
/// threads: `dataReceived` on the reader thread, `processTerminated` on the
/// process's `dispatchQueue`, and `getWindowSize` on the thread that calls
/// `startProcess`. A main-actor conformer implements them `nonisolated`.
protocol PTYProcessDelegate: AnyObject {
    /// The child exited. Called at most once, on `dispatchQueue`, after the
    /// exit monitor has reaped the child. `exitCode` is the raw `waitpid`
    /// status, not `WEXITSTATUS` of it: `768` for `exit 3`, `9` for a
    /// `SIGKILL`. It is never nil; the optional matches the callers' `onExit`.
    func processTerminated(_ source: PTYProcess, exitCode: Int32?)

    /// Output from the child, inline on the reader thread. The slice is the
    /// delegate's to keep. `terminate()` waits for a call in progress to
    /// return, so this must never wait on the thread that tears the process
    /// down.
    func dataReceived(slice: ArraySlice<UInt8>)

    /// The size the pty starts with. Called once by `startProcess`, on its
    /// thread, before the fork.
    func getWindowSize() -> winsize
}

/// Starts one child on a fresh pty, reads its output, writes its input and
/// reports its exit. The remote-attach and sign-in terminals run their child
/// on one (`LocalPTYTerminalRepresentable`).
///
/// **Spawn.** `startProcess` builds `argv`, `envp` and an empty signal set
/// and asks the delegate for the window size, then calls `forkpty`, which
/// gives the child a new session with the pty as its controlling terminal.
/// When `forkpty` answers `ENXIO` because the pty number it picked is still
/// being revoked, `PTYAllocation` retries it, up to three attempts in all.
/// The child empties its signal mask, closes every descriptor above stdio,
/// opens and closes `/dev/tty` (see **Exit**), runs `execve` and, if that
/// fails, `_exit(127)`, and nothing else: between `fork` and `exec` only
/// async-signal-safe calls are allowed, so no allocation and no locks. The
/// environment is passed verbatim, with nothing added, not even `TERM`.
///
/// The mask reset is needed because a signal mask survives `fork` and
/// `execve`, and the threads of libdispatch and Swift concurrency block
/// nearly every signal, SIGHUP, SIGINT and SIGTERM included. A child started
/// from one of them could not be interrupted, terminated or hung up on:
/// probed, a `sleep` forked from a libdispatch worker outlived a SIGTERM.
/// Dispositions are not reset, so the child inherits any `SIG_IGN` of the
/// app's, which is why the app suppresses SIGPIPE per socket rather than
/// process-wide (`SocketSIGPIPE`).
///
/// **Descriptors.** The child gets its terminal on 0, 1 and 2 and nothing
/// else: it closes 3 up to the soft `RLIMIT_NOFILE`, capped at 65,536 and read
/// before the fork, as the holder does for its job. Without that it would
/// inherit whatever the app held open without `FD_CLOEXEC` at that moment,
/// such as the write end of another subprocess's pipe, whose reader then
/// waits for an end of file for as long as this child lives.
///
/// The parent marks the master close-on-exec right after `forkpty`, so a
/// child that another thread starts later does not hold this pty open. A
/// child started in the few instructions between the two calls can still
/// inherit it; Darwin has no atomic alternative.
///
/// **Exit.** A `DispatchSourceProcess` on `dispatchQueue` watches the pid. Its
/// handler is installed before `activate()`, and `shellPid` and `childfd` are
/// published before that, so a child that exits at once is still reported.
/// The handler claims `shellPid` (setting it to 0), reaps the child, cancels
/// the source and reports the raw status. That handler is the only `waitpid`
/// here.
///
/// By the time the handler reaps the child, the reader has read all of the
/// child's output. The child leads its session, and XNU's `proc_exit`
/// (`bsd/kern/kern_exit.c`) waits in `ttywait` for its controlling terminal
/// to drain before it revokes the terminal. That wait uses the terminal's own
/// drain timeout, which is unlimited by default, but it is reached only while
/// something besides the child's descriptors holds the terminal open. When
/// they are the last, the exit closes them before it gets there, and the last
/// close runs `ptsclose` (`bsd/kern/tty_dev.c`), which drains with a deadline
/// of its own, 60 ticks or 600 ms, and then discards what is left. Probed on
/// macOS 27, a child that wrote 10 bytes and exited at once became reapable
/// 600 ms later with nobody reading, and a read after that found end of file.
/// `/usr/bin/env` and `/usr/bin/printf` fared the same. A reader that a busy
/// machine does not schedule within 600 ms of an exit would then miss the
/// child's last output, such as the line a failed `execve` writes.
///
/// So the child opens and closes `/dev/tty` before `execve`. The session then
/// holds a reference to its controlling terminal until the revoke that ends
/// the exit (`cttyopen` in `bsd/kern/tty_tty.c`), so the exit always takes
/// the unlimited wait. A child that is bash takes it already, because bash
/// opens `/dev/tty` itself. Probed with the open, the same child's 10 bytes
/// were all read after 300 ms, 1 s and 3 s, the child became reapable as soon
/// as they were, and the next read found end of file. The open is
/// non-blocking because a terminal whose master has closed holds a blocking
/// open until a master returns: probed, a child that opened `/dev/tty` after
/// its master closed had not exited 3 s later, and with `O_NONBLOCK` it
/// exited within 4 ms.
///
/// The wait has no deadline, but it lasts no longer than the master. Closing
/// the master ends it: probed, a child whose output nobody read had not
/// finished exiting 5 s later, and was reapable within 3 ms of the master's
/// close. The reader reads the master for as long as it is open, and
/// `terminate()` and `deinit` close it, so a child waits only for the reader
/// to catch up. No bound can be set instead: `TIOCSDRAINWAIT`, the call that
/// sets the drain timeout, needs root (`EPERM` in the probe).
///
/// The reader hands on everything it reads, stop or not, so the
/// `terminate()` that an exit report prompts loses no output.
///
/// **Read and write.** One thread does all of the master's I/O. It polls the
/// master and a wake pipe, hands output to `dataReceived` on that thread, and
/// writes the input `send` queued whenever the master can take more, through
/// partial writes and `EAGAIN`. It is a `Thread` of its own rather than a
/// libdispatch worker because it parks in `poll` for the child's whole life
/// (the reason `ChildReaper` gives for its threads). End of file, or `EIO`,
/// means the slave side closed: `childfd` becomes -1, queued input is
/// dropped and the master is closed, while the exit monitor stays armed, so
/// the exit is still reported when it comes.
///
/// The writes stay off libdispatch too. A `DispatchIO` channel's writes run
/// on libdispatch's constrained worker pool, which the kernel caps at five
/// threads per core (`kern.wq_max_constrained_threads`), and while that pool
/// is full no queued write starts. Probed with every slot of the pool parked,
/// a 200 KB `DispatchIO` write to a pty finished only once the pool drained,
/// 4 s later, while a write driven by `poll` on a thread of its own delivered
/// the same bytes in 30 ms. Test runs fill that pool routinely: a 3-core CI
/// runner has 15 slots.
///
/// **Teardown.** `terminate()` claims the state, cancels the exit monitor
/// without reaping, wakes the reader and waits for it, which drops any input
/// still queued, then sends SIGTERM to the pid, never to its process group.
/// It never reaps: a torn-down child is `ChildReaper`'s to collect. `deinit`
/// does the same without the signal.
///
/// The state lives behind one lock; the reader and the exit handler reach it
/// without holding the process itself, so dropping the last reference runs
/// `deinit` even while the child lives.
final class PTYProcess: @unchecked Sendable {
    /// Why `startProcess` produced no child.
    struct SpawnError: LocalizedError, CustomStringConvertible {
        enum Step: String, Sendable {
            case alreadyStarted = "a second start"
            case wakePipe = "the reader's wake pipe"
            case arguments = "copying argv and envp"
            case forkpty = "forkpty"
        }

        let step: Step
        /// `errno` from the failing call, or 0 when the step sets none.
        let errnoValue: Int32

        var description: String {
            let reason = errnoValue == 0
                ? "no errno"
                : "\(String(cString: strerror(errnoValue))) (errno \(errnoValue))"
            return "pty spawn failed at \(step.rawValue): \(reason)"
        }

        var errorDescription: String? { description }
    }

    /// Where the exit is reported.
    let dispatchQueue: DispatchQueue
    private let state: OSAllocatedUnfairLock<PTYProcessState>

    init(delegate: any PTYProcessDelegate, dispatchQueue: DispatchQueue = .main) {
        self.dispatchQueue = dispatchQueue
        state = OSAllocatedUnfairLock(uncheckedState: PTYProcessState(delegate: delegate))
    }

    /// The child's pid: 0 before the start, and again once its exit has been
    /// seen or `terminate()` has run.
    var shellPid: pid_t { state.withLockUnchecked { $0.shellPid } }

    /// The pty master: -1 before the start, after end of file and after
    /// `terminate()`.
    var childfd: Int32 { state.withLockUnchecked { $0.childfd } }

    /// Starts `executable` with `args` on a new pty. `argv[0]` is
    /// `executable`, and `environment` (`KEY=value` entries) is the child's
    /// whole environment. Throws when no child was started; one start per
    /// instance.
    func startProcess(executable: String, args: [String], environment: [String]) throws(SpawnError) {
        let claim = state.withLockUnchecked { state -> (alreadyStarted: Bool, delegate: (any PTYProcessDelegate)?) in
            defer { state.started = true }
            return (state.started, state.delegate)
        }
        guard !claim.alreadyStarted else {
            throw SpawnError(step: .alreadyStarted, errnoValue: 0)
        }
        var size = claim.delegate?.getWindowSize() ?? winsize()

        // Non-blocking at both ends: the reader drains it until it would
        // block, and neither `send` nor `stop()` can block on a full pipe,
        // which already has the reader due to wake.
        let wake: Pipe
        do {
            wake = try Pipe.closeOnExec()
        } catch {
            throw SpawnError(step: .wakePipe, errnoValue: (error as? CloseOnExecPipeError)?.errno ?? 0)
        }
        for fd in [wake.fileHandleForReading.fileDescriptor, wake.fileHandleForWriting.fileDescriptor] {
            if let code = Self.setNonBlocking(fd) {
                throw SpawnError(step: .wakePipe, errnoValue: code)
            }
        }

        guard let argv = CStringArray([executable] + args) else {
            throw SpawnError(step: .arguments, errnoValue: ENOMEM)
        }
        defer { argv.deallocate() }
        guard let envp = CStringArray(environment) else {
            throw SpawnError(step: .arguments, errnoValue: ENOMEM)
        }
        defer { envp.deallocate() }
        // `argv` holds `executable` at index 0, so this is never nil.
        let path = UnsafePointer<CChar>(argv.pointers[0]!)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        let descriptorCeiling = Self.descriptorCeiling()
        // What the child writes to its terminal when `execve` fails, built
        // here because the child may call only async-signal-safe functions.
        let failure = ExecFailureMessage(executable: executable)
        defer { failure.deallocate() }
        // The path the child opens to keep its terminal open through its exit
        // (see **Exit** above): a C string in the binary's constant data, so
        // the child allocates nothing to pass it.
        let controllingTerminal = UnsafeRawPointer(("/dev/tty" as StaticString).utf8Start)
            .assumingMemoryBound(to: CChar.self)

        var primaryFD: Int32 = -1
        // `PTYAllocation` asks again when the pty number `forkpty` picked is
        // still being revoked. A failed attempt has not forked, so the retry
        // and its log line run in the parent only.
        let spawned = PTYAllocation.retryingENXIO({
            let forked = forkpty(&primaryFD, nil, nil, &size)
            return (forked, forked < 0 ? errno : 0)
        }, onRetry: { attempt in
            ptyProcessLogger.debug(
                """
                forkpty answered ENXIO on attempt \(attempt, privacy: .public) of \
                \(PTYAllocation.attempts, privacy: .public); its pty is still being revoked, retrying
                """)
        })
        let pid = spawned.result
        if pid == 0 {
            // The child. Only async-signal-safe calls from here: everything
            // it needs was built before the fork. See **Spawn** and
            // **Descriptors** above for why neither the mask nor the
            // descriptors can be inherited. `forkpty` has already closed the
            // master here.
            _ = sigprocmask(SIG_SETMASK, &noSignals, nil)
            var descriptor: Int32 = 3
            while descriptor < descriptorCeiling {
                close(descriptor)
                descriptor += 1
            }
            // Gives the session its reference to the terminal, so the exit
            // waits for the reader instead of discarding unread output after
            // 600 ms. Non-blocking, or a master that `terminate()` has already
            // closed would hold the open forever. See **Exit** above.
            let terminal = open(controllingTerminal, O_RDWR | O_NOCTTY | O_NONBLOCK)
            if terminal >= 0 {
                close(terminal)
            }
            _ = execve(path, argv.pointers, envp.pointers)
            // `execve` failed, so `errno` says why. Without this the user
            // sees a blank terminal and the status 32512.
            failure.writeToStdout(errno: errno)
            _exit(127)
        }
        guard pid > 0 else {
            throw SpawnError(step: .forkpty, errnoValue: spawned.errno)
        }

        Self.setCloseOnExec(primaryFD)
        if let code = Self.setNonBlocking(primaryFD) {
            // The reader then blocks in its reads and writes, and a blocked
            // write holds the state lock.
            ptyProcessLogger.error(
                "pty child \(pid, privacy: .public) has a blocking master: errno \(code, privacy: .public)")
        }

        let reader = PTYReader(primaryFD: primaryFD, wakePipe: wake, state: state)
        let monitor = DispatchSource.makeProcessSource(
            identifier: pid, eventMask: .exit, queue: dispatchQueue)
        // Installed before `activate()`: an exit is delivered once, and one
        // that fires before a handler exists is lost.
        monitor.setEventHandler { [weak self] in self?.childExited() }
        // Published before `activate()`, so a handler that runs at once finds
        // the pid it must reap.
        state.withLockUnchecked { state in
            state.shellPid = pid
            state.childfd = primaryFD
            state.monitor = monitor
            state.reader = reader
        }
        reader.start()
        monitor.activate()
    }

    /// Queues `data` for the child, after anything queued before it. The
    /// reader thread writes it as the master takes it. Dropped when there is
    /// no master.
    func send(data: ArraySlice<UInt8>) {
        guard !data.isEmpty else { return }
        let reader = state.withLockUnchecked { state -> PTYReader? in
            // While `childfd` is set the reader has not dropped the queue,
            // which it does under this lock as it exits.
            guard state.childfd >= 0, let reader = state.reader else { return nil }
            state.input.append(data)
            return reader
        }
        reader?.wake()
    }

    /// Sets the pty's size while the master is open, under the lock the
    /// reader takes before it closes the master, so the call never reaches a
    /// closed or reused descriptor. Returns false when there is no master or
    /// the `ioctl` fails.
    @discardableResult
    func setWindowSize(_ size: winsize) -> Bool {
        state.withLockUnchecked { state in
            guard state.childfd >= 0 else { return false }
            var size = size
            return ioctl(state.childfd, TIOCSWINSZ, &size) == 0
        }
    }

    /// Stops watching, writing and reading, dropping any queued input, then
    /// sends SIGTERM to the child. Never reaps it. Safe to call more than
    /// once; later calls do nothing.
    func terminate() {
        let pid = shutDown()
        // Claimed from the state, so no exit handler can have reaped it: the
        // pid still names this child, alive or a zombie.
        if pid != 0 {
            kill(pid, SIGTERM)
        }
    }

    deinit {
        _ = shutDown()
    }

    /// Claims everything `startProcess` published and stops it, except the
    /// child. Returns the claimed pid, or 0.
    private func shutDown() -> pid_t {
        let taken = state.withLockUnchecked { state in
            defer {
                state.shellPid = 0
                state.childfd = -1
                state.monitor = nil
                state.reader = nil
            }
            return (pid: state.shellPid, monitor: state.monitor, reader: state.reader)
        }
        // With `shellPid` already 0, a handler invocation that is still queued
        // returns before its `waitpid`; cancelling stops later ones.
        taken.monitor?.cancel()
        taken.reader?.stop()
        return taken.pid
    }

    /// The exit monitor's handler, on `dispatchQueue`.
    private func childExited() {
        let claim = state.withLockUnchecked { state -> (pid: pid_t, monitor: (any DispatchSourceProcess)?, delegate: (any PTYProcessDelegate)?)? in
            guard state.shellPid != 0 else { return nil }
            defer {
                state.shellPid = 0
                state.monitor = nil
            }
            return (state.shellPid, state.monitor, state.delegate)
        }
        guard let claim else { return }
        let status = Self.reapExitedChild(claim.pid)
        claim.monitor?.cancel()
        claim.delegate?.processTerminated(self, exitCode: status)
    }

    /// Reaps a child whose exit was just reported and returns its raw status.
    ///
    /// `WNOHANG` first, then a blocking wait only when the child is not yet
    /// waitable. The exit event can arrive before the kernel makes the child
    /// waitable: a kqueue probe that waited for `NOTE_EXIT` and then called
    /// `waitpid(WNOHANG)` found 7 and 54 of 3,000 children not yet waitable in
    /// two runs on macOS 27, and the blocking wait then returned within
    /// 0.75 ms. `WNOHANG` alone would report status 0 for those children and
    /// leave them unreaped.
    private static func reapExitedChild(_ pid: pid_t) -> Int32 {
        var status: Int32 = 0
        var result: pid_t
        repeat {
            result = waitpid(pid, &status, WNOHANG)
        } while result == -1 && errno == EINTR
        if result == 0 {
            repeat {
                result = waitpid(pid, &status, 0)
            } while result == -1 && errno == EINTR
        }
        if result == -1 {
            let code = errno
            ptyProcessLogger.error(
                "waitpid(\(pid, privacy: .public)) for an exited pty child failed: errno \(code, privacy: .public)")
        }
        return status
    }

    private static func setCloseOnExec(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFD)
        if flags >= 0, fcntl(fd, F_SETFD, flags | FD_CLOEXEC) >= 0 { return }
        let code = errno
        ptyProcessLogger.error(
            "could not mark pty descriptor \(fd, privacy: .public) close-on-exec: errno \(code, privacy: .public)")
    }

    /// One past the highest descriptor the child closes. Read in the parent
    /// because `getrlimit` is not async-signal-safe. The cap also covers an
    /// unlimited soft limit, whose `RLIM_INFINITY` is 2^63-1.
    private static func descriptorCeiling() -> Int32 {
        let cap: Int32 = 65_536
        var limits = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limits) == 0, limits.rlim_cur < rlim_t(cap) else { return cap }
        return max(3, Int32(limits.rlim_cur))
    }

    /// Returns `errno` on failure, nil on success.
    private static func setNonBlocking(_ fd: Int32) -> Int32? {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 { return nil }
        return errno
    }
}

/// One `PTYProcess`'s mutable state, behind its lock.
private struct PTYProcessState {
    weak var delegate: (any PTYProcessDelegate)?
    var started = false
    var shellPid: pid_t = 0
    var childfd: Int32 = -1
    var monitor: (any DispatchSourceProcess)?
    var reader: PTYReader?
    var input = PendingInput()
}

/// Input `send` queued that the master has not taken yet, oldest first. Only
/// the reader thread takes from it.
private struct PendingInput {
    private var bytes: [UInt8] = []
    /// Where the untaken bytes start, so a partial write costs no copy.
    private var start = 0

    var isEmpty: Bool { start == bytes.count }

    mutating func append(_ data: ArraySlice<UInt8>) {
        if isEmpty {
            bytes.removeAll(keepingCapacity: true)
            start = 0
        }
        bytes.append(contentsOf: data)
    }

    /// Writes to `fd` until it would block. Returns `errno` when the master
    /// refused the bytes, which drops them all: the slave side is gone.
    mutating func write(to fd: Int32) -> Int32? {
        while !isEmpty {
            let written = bytes.withUnsafeBytes { raw in
                Darwin.write(fd, raw.baseAddress! + start, raw.count - start)
            }
            if written > 0 {
                start += written
                continue
            }
            if written == 0 { return nil }
            let code = errno
            switch code {
            case EINTR: continue
            case EAGAIN: return nil
            default:
                discard()
                return code
            }
        }
        return nil
    }

    mutating func discard() {
        bytes = []
        start = 0
    }
}

/// The I/O side of a `PTYProcess`: one thread polling the master and a wake
/// pipe, reading output and writing queued input.
///
/// It owns the master and closes it as it exits, whether at end of file or
/// when `stop()` wakes it. It holds the process's state lock, not the
/// process, so it never keeps a `PTYProcess` alive.
private final class PTYReader: @unchecked Sendable {
    private static let readSize = 65_536
    private static let markerKey = "com.tbd.app.pty-reader"

    private let primaryFD: Int32
    /// Both ends live as long as this reader, so a wake can never meet a
    /// closed read end. Both are non-blocking.
    private let wakePipe: Pipe
    private let state: OSAllocatedUnfairLock<PTYProcessState>
    private let stopRequested = OSAllocatedUnfairLock(initialState: false)
    private let finished = DispatchSemaphore(value: 0)
    private let marker = UUID().uuidString

    init(primaryFD: Int32, wakePipe: Pipe, state: OSAllocatedUnfairLock<PTYProcessState>) {
        self.primaryFD = primaryFD
        self.wakePipe = wakePipe
        self.state = state
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "com.tbd.app.pty-reader"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Makes the thread look at the state again: for new input, or a stop.
    /// A full pipe fails the write, harmlessly: the thread is due to wake.
    func wake() {
        var byte: UInt8 = 1
        _ = write(wakePipe.fileHandleForWriting.fileDescriptor, &byte, 1)
    }

    /// Wakes the thread and waits for it to close the master and exit. The
    /// wait is bounded: the thread blocks only in `poll`, which the wake pipe
    /// ends, and in `dataReceived`. Called on the reader thread itself — a
    /// delegate that drops the last reference to its process from
    /// `dataReceived` — it only wakes, and the thread exits once that call
    /// returns.
    func stop() {
        stopRequested.withLock { $0 = true }
        wake()
        guard !isReaderThread else { return }
        finished.wait()
    }

    private var isReaderThread: Bool {
        Thread.current.threadDictionary[Self.markerKey] as? String == marker
    }

    private func run() {
        Thread.current.threadDictionary[Self.markerKey] = marker
        defer {
            // -1 first, under the lock `setWindowSize` holds for its `ioctl`
            // and `send` holds to queue, so nothing uses the descriptor once
            // it is closed and nothing is queued that no one will write.
            state.withLockUnchecked { state in
                state.childfd = -1
                state.input.discard()
            }
            close(primaryFD)
            finished.signal()
        }
        var buffer = [UInt8](repeating: 0, count: Self.readSize)
        var descriptors = [
            pollfd(fd: primaryFD, events: 0, revents: 0),
            pollfd(fd: wakePipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0),
        ]
        let hangUp = Int16(POLLHUP | POLLERR | POLLNVAL)
        let readable = Int16(POLLIN) | hangUp
        while true {
            let hasInput = state.withLockUnchecked { !$0.input.isEmpty }
            descriptors[0].events = Int16(POLLIN) | (hasInput ? Int16(POLLOUT) : 0)
            descriptors[0].revents = 0
            descriptors[1].revents = 0
            if poll(&descriptors, nfds_t(descriptors.count), -1) < 0 {
                let code = errno
                if code == EINTR { continue }
                ptyProcessLogger.error("pty reader poll failed: errno \(code, privacy: .public)")
                return
            }
            if descriptors[1].revents != 0 { drainWake() }
            // Checked on every pass, before any read, so a child that never
            // stops writing cannot hold the reader past a stop. A stop after
            // an exit report needs no last read (see **Exit** above).
            if stopRequested.withLock({ $0 }) { return }
            let events = descriptors[0].revents
            if (events & Int16(POLLOUT)) != 0 {
                let refused = state.withLockUnchecked { $0.input.write(to: primaryFD) }
                if let refused {
                    ptyProcessLogger.debug("pty input dropped: write failed, errno \(refused, privacy: .public)")
                }
            }
            guard (events & readable) != 0 else { continue }
            let (count, ended) = readAvailable(into: &buffer)
            if count > 0 {
                let delegate = state.withLockUnchecked { $0.delegate }
                delegate?.dataReceived(slice: buffer[0..<count])
            }
            // A hang-up with nothing left to read ends the stream too, rather
            // than polling a descriptor that reports ready forever.
            if ended || (count == 0 && (events & hangUp) != 0) { return }
        }
    }

    /// Empties the wake pipe, which only ever says "look at the state".
    private func drainWake() {
        var bytes = [UInt8](repeating: 0, count: 64)
        let fd = wakePipe.fileHandleForReading.fileDescriptor
        while bytes.withUnsafeMutableBytes({ read(fd, $0.baseAddress, $0.count) }) > 0 {}
    }

    /// Reads until the master would block, the stream ends, or the buffer is
    /// full. `ended` is end of file, or a read error such as the `EIO` a
    /// closed slave side gives.
    private func readAvailable(into buffer: inout [UInt8]) -> (count: Int, ended: Bool) {
        buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return (0, true) }
            var total = 0
            while total < raw.count {
                let bytesRead = read(primaryFD, base + total, raw.count - total)
                if bytesRead > 0 {
                    total += bytesRead
                    continue
                }
                if bytesRead == 0 { return (total, true) }
                switch errno {
                case EINTR: continue
                case EAGAIN: return (total, false)
                default: return (total, true)
                }
            }
            return (total, false)
        }
    }
}

/// A nil-terminated array of C strings for `execve`, built before the fork.
private struct CStringArray {
    let pointers: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
    private let count: Int

    init?(_ strings: [String]) {
        pointers = .allocate(capacity: strings.count + 1)
        count = strings.count
        for (index, string) in strings.enumerated() {
            guard let copy = strdup(string) else {
                for copied in 0..<index { free(pointers[copied]) }
                pointers.deallocate()
                return nil
            }
            pointers[index] = copy
        }
        pointers[strings.count] = nil
    }

    func deallocate() {
        for index in 0..<count { free(pointers[index]) }
        pointers.deallocate()
    }
}


/// The line a child writes to its terminal when `execve` fails: the
/// executable and the errno, such as `tbd: cannot execute /no/such: errno 2`.
///
/// The child of a `fork` may call only async-signal-safe functions, so the
/// text and its buffer are built in the parent. The child fills in the digits
/// by hand and calls `write`, which is on the safe list. `strerror` is not.
struct ExecFailureMessage: @unchecked Sendable {
    /// A sign and the 10 digits of the longest `Int32`, with room to spare.
    private static let digitCapacity = 12

    private let buffer: UnsafeMutablePointer<UInt8>
    private let prefixCount: Int

    init(executable: String) {
        let prefix = Array("tbd: cannot execute \(executable): errno ".utf8)
        prefixCount = prefix.count
        buffer = .allocate(capacity: prefix.count + Self.digitCapacity + 2)
        buffer.initialize(from: prefix, count: prefix.count)
    }

    func deallocate() { buffer.deallocate() }

    /// Writes the whole line for `code` into the buffer and returns its
    /// length. Async-signal-safe: plain arithmetic on preallocated memory.
    func fill(errno code: Int32) -> Int {
        var value = Int64(code)
        var length = prefixCount
        if value < 0 {
            buffer[length] = UInt8(ascii: "-")
            length += 1
            value = -value
        }
        var divisor: Int64 = 1
        while value / divisor >= 10 { divisor *= 10 }
        while divisor > 0 {
            buffer[length] = UInt8(ascii: "0") + UInt8(truncatingIfNeeded: (value / divisor) % 10)
            length += 1
            divisor /= 10
        }
        buffer[length] = 13
        buffer[length + 1] = 10
        return length + 2
    }

    /// The line for `code`, as text.
    func line(errno code: Int32) -> String {
        let length = fill(errno: code)
        let bytes = UnsafeBufferPointer(start: buffer, count: length)
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }

    /// Writes the line to descriptor 1, the pty. A short or failed write is
    /// ignored: the child is about to exit.
    func writeToStdout(errno code: Int32) {
        let length = fill(errno: code)
        _ = write(1, buffer, length)
    }
}
