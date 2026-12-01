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
/// **Spawn.** `startProcess` builds `argv` and `envp` as C strings and asks
/// the delegate for the window size, then calls `forkpty`, which gives the
/// child a new session with the pty as its controlling terminal. The child
/// runs `execve` and, if that fails, `_exit(127)`, and nothing else: between
/// `fork` and `exec` only async-signal-safe calls are allowed, so no
/// allocation and no locks. The environment is passed verbatim, with nothing
/// added, not even `TERM`. The child inherits the app's signal mask and
/// dispositions, which is why the app suppresses SIGPIPE per socket rather
/// than process-wide (`SocketSIGPIPE`).
///
/// **Descriptors.** The parent marks the master and its `dup` close-on-exec
/// right after `forkpty`, so a child that another thread starts later does
/// not hold this pty open. A child started in the few instructions between
/// the two calls can still inherit them; Darwin has no atomic alternative.
///
/// **Exit.** A `DispatchSourceProcess` on `dispatchQueue` watches the pid. Its
/// handler is installed before `activate()`, and `shellPid` and `childfd` are
/// published before that, so a child that exits at once is still reported.
/// The handler claims `shellPid` (setting it to 0), reaps the child, cancels
/// the source and reports the raw status. That handler is the only `waitpid`
/// here.
///
/// **Read.** One thread polls the master and a wake pipe, and hands output to
/// `dataReceived` on that thread. It is a `Thread` of its own rather than a
/// libdispatch worker because it parks in `poll` for the child's whole life
/// (the reason `ChildReaper` gives for its threads). End of file, or `EIO`,
/// means the slave side closed: `childfd` becomes -1 and the master is
/// closed, while the exit monitor stays armed, so the exit is still reported
/// when it comes.
///
/// **Write.** `send` queues bytes on a `DispatchIO` channel over a `dup` of
/// the master, which carries them through partial writes and `EAGAIN`.
///
/// **Teardown.** `terminate()` claims the state, cancels the exit monitor
/// without reaping, closes the write channel, wakes the reader and waits for
/// it, then sends SIGTERM to the pid, never to its process group. It never
/// reaps: a torn-down child is `ChildReaper`'s to collect. `deinit` does the
/// same without the signal.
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
    private let writeQueue = DispatchQueue(label: "com.tbd.app.pty-process.write")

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

        let wake: Pipe
        do {
            wake = try Pipe.closeOnExec()
        } catch {
            throw SpawnError(step: .wakePipe, errnoValue: (error as? CloseOnExecPipeError)?.errno ?? 0)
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

        var primaryFD: Int32 = -1
        let pid = forkpty(&primaryFD, nil, nil, &size)
        if pid == 0 {
            // The child. Only async-signal-safe calls from here: everything
            // it needs was built before the fork.
            _ = execve(path, argv.pointers, envp.pointers)
            _exit(127)
        }
        guard pid > 0 else {
            throw SpawnError(step: .forkpty, errnoValue: errno)
        }

        Self.setCloseOnExec(primaryFD)
        // Before the `dup` and the channel: the two descriptors share one
        // open file, and libdispatch restores the flags it found when it
        // closes a channel, so they must already include O_NONBLOCK.
        Self.setNonBlocking(primaryFD)
        let writeChannel: DispatchIO?
        let writeFD = dup(primaryFD)
        if writeFD >= 0 {
            Self.setCloseOnExec(writeFD)
            writeChannel = DispatchIO(
                type: .stream, fileDescriptor: writeFD, queue: writeQueue,
                cleanupHandler: { _ in close(writeFD) })
        } else {
            // The reader keeps the output flowing; only input is lost.
            let code = errno
            ptyProcessLogger.error(
                "pty child \(pid, privacy: .public) has no input: dup failed, errno \(code, privacy: .public)")
            writeChannel = nil
        }

        let reader = PTYReader(primaryFD: primaryFD, wake: wake, state: state)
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
            state.writeChannel = writeChannel
            state.monitor = monitor
            state.reader = reader
        }
        reader.start()
        monitor.activate()
    }

    /// Queues `data` for the child. Dropped when there is no child or no
    /// write channel.
    func send(data: ArraySlice<UInt8>) {
        guard !data.isEmpty, let channel = state.withLockUnchecked({ $0.writeChannel }) else { return }
        let bytes = data.withUnsafeBytes { DispatchData(bytes: $0) }
        channel.write(offset: 0, data: bytes, queue: writeQueue) { _, _, error in
            // ECANCELED is a teardown that closed the channel mid-write.
            guard error != 0, error != ECANCELED else { return }
            ptyProcessLogger.debug("pty write failed: errno \(error, privacy: .public)")
        }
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

    /// Stops watching, writing and reading, then sends SIGTERM to the child.
    /// Never reaps it. Safe to call more than once; later calls do nothing.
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
                state.writeChannel = nil
                state.reader = nil
            }
            return (
                pid: state.shellPid, monitor: state.monitor,
                writeChannel: state.writeChannel, reader: state.reader)
        }
        // With `shellPid` already 0, a handler invocation that is still queued
        // returns before its `waitpid`; cancelling stops later ones.
        taken.monitor?.cancel()
        taken.writeChannel?.close(flags: .stop)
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

    private static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 { return }
        let code = errno
        ptyProcessLogger.error(
            "could not make pty descriptor \(fd, privacy: .public) non-blocking: errno \(code, privacy: .public)")
    }
}

/// One `PTYProcess`'s mutable state, behind its lock.
private struct PTYProcessState {
    weak var delegate: (any PTYProcessDelegate)?
    var started = false
    var shellPid: pid_t = 0
    var childfd: Int32 = -1
    var monitor: (any DispatchSourceProcess)?
    var writeChannel: DispatchIO?
    var reader: PTYReader?
}

/// The read side of a `PTYProcess`: one thread polling the master and a wake
/// pipe.
///
/// It owns the master and closes it as it exits, whether at end of file or
/// when `stop()` wakes it. It holds the process's state lock, not the
/// process, so it never keeps a `PTYProcess` alive.
private final class PTYReader: @unchecked Sendable {
    private static let readSize = 65_536
    private static let markerKey = "com.tbd.app.pty-reader"

    private let primaryFD: Int32
    /// Both ends live as long as this reader, so the wake write in `stop()`
    /// can never meet a closed read end.
    private let wake: Pipe
    private let state: OSAllocatedUnfairLock<PTYProcessState>
    private let finished = DispatchSemaphore(value: 0)
    private let marker = UUID().uuidString

    init(primaryFD: Int32, wake: Pipe, state: OSAllocatedUnfairLock<PTYProcessState>) {
        self.primaryFD = primaryFD
        self.wake = wake
        self.state = state
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "com.tbd.app.pty-reader"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Wakes the thread and waits for it to close the master and exit. The
    /// wait is bounded: the thread blocks only in `poll`, which the wake pipe
    /// ends, and in `dataReceived`. Called on the reader thread itself — a
    /// delegate that drops the last reference to its process from
    /// `dataReceived` — it only wakes, and the thread exits once that call
    /// returns.
    func stop() {
        var byte: UInt8 = 1
        _ = write(wake.fileHandleForWriting.fileDescriptor, &byte, 1)
        guard !isReaderThread else { return }
        finished.wait()
    }

    private var isReaderThread: Bool {
        Thread.current.threadDictionary[Self.markerKey] as? String == marker
    }

    private func run() {
        Thread.current.threadDictionary[Self.markerKey] = marker
        defer {
            // -1 first, under the lock `setWindowSize` holds for its `ioctl`,
            // so nothing uses the descriptor once it is closed.
            state.withLockUnchecked { $0.childfd = -1 }
            close(primaryFD)
            finished.signal()
        }
        var buffer = [UInt8](repeating: 0, count: Self.readSize)
        var descriptors = [
            pollfd(fd: primaryFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: wake.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0),
        ]
        let hangUp = Int16(POLLHUP | POLLERR | POLLNVAL)
        while true {
            descriptors[0].revents = 0
            descriptors[1].revents = 0
            if poll(&descriptors, nfds_t(descriptors.count), -1) < 0 {
                let code = errno
                if code == EINTR { continue }
                ptyProcessLogger.error("pty reader poll failed: errno \(code, privacy: .public)")
                return
            }
            // Checked first and on every pass, so a child that never stops
            // writing cannot hold the reader past a stop.
            if descriptors[1].revents != 0 { return }
            let events = descriptors[0].revents
            guard events != 0 else { continue }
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
