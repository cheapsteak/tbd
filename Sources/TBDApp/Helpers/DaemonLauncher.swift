import Darwin
import Foundation
import TBDKernel
import TBDShared
import os

private let daemonLauncherLogger = Logger(subsystem: "com.tbd.app", category: "DaemonLauncher")

/// How a `TBD Server --launch` run ended.
struct HelperLaunchRun: Equatable, Sendable {
    /// The exit status, 128 plus the signal for a run a signal ended, or nil
    /// for a run cut off at its limit.
    let status: Int32?
    let output: String
    let errorOutput: String
}

/// The processes the app's daemon launches run, behind a seam so
/// `DaemonLauncher`'s decisions run against a fake in tests.
protocol DaemonLaunchRunning: Sendable {
    /// What `<daemonPath> --launch-mode --home <home>` printed. nil when it
    /// could not run, exited non-zero, or was cut off at `limit`.
    func launchModeOutput(daemonPath: String, home: String, limit: Duration) async -> String?
    func isExecutableFile(atPath path: String) -> Bool
    /// Runs `<helperPath> --launch <daemonPath> <logPath>` for at most `limit`.
    func runHelperLaunch(helperPath: String, daemonPath: String, logPath: String,
                         limit: Duration) async -> HelperLaunchRun
    /// Starts the daemon as a child of the app and returns its pid. Its
    /// output goes to `logPath` when that names a file that exists, and to
    /// the null device otherwise.
    func launchDirect(daemonPath: String, logPath: String?, fallbackReason: String?) throws -> Int32
}

enum DaemonLaunchOutcome: Equatable, Sendable {
    case direct(pid: Int32)
    case helper(pid: Int32)
    /// TBD Server could not launch the daemon, for `reason`, so it was
    /// launched directly with `TBD_LAUNCH_FALLBACK_REASON=<reason>`.
    case fallback(pid: Int32, reason: String)
    case failed(String)
}

/// How the app launches the daemon: asks the daemon binary how to launch it
/// (`--launch-mode`), then launches it directly or through TBD Server,
/// falling back to a direct launch when TBD Server cannot. Both of the app's
/// launch paths, `DaemonClient.connect`'s auto-start and
/// `AppState.startDaemonAndConnect`, reach it through
/// `DaemonClient.launchDaemon(at:logPath:)`, which runs one launch at a time.
///
/// The same decisions as `launch_daemon_for_handover` in
/// `scripts/restart-bundle-lib.sh`, with the same fallback reasons word for
/// word, so `TBD_LAUNCH_FALLBACK_REASON` reads alike whoever launched.
struct DaemonLauncher: Sendable {
    /// How long `TBD Server --launch` may take: its 5-second wait for the
    /// pid, a further 5 seconds when the job has claimed the launch, and a
    /// margin. The shell's `DAEMON_HELPER_LAUNCH_LIMIT`.
    static let helperLaunchLimit: Duration = .seconds(15)
    /// The log path TBD Server gets when the caller keeps no daemon log, as
    /// `DaemonClient.connect`'s auto-start does.
    static let helperLogPath = "/dev/null"
    /// What `TBD Server` puts before each line it writes to stderr.
    private static let helperErrorPrefix = "TBDServer: "

    private let runner: any DaemonLaunchRunning
    private let home: String

    init(runner: any DaemonLaunchRunning = ProcessDaemonLaunchRunner(),
         home: String = TBDConstants.configDir.path) {
        self.runner = runner
        self.home = home
    }

    /// - Parameter logPath: where the daemon's output goes. nil keeps no
    ///   log: a direct launch writes to the null device, and TBD Server gets
    ///   `helperLogPath`. A path is handed to TBD Server as it is, while a
    ///   direct launch writes to it only when the file already exists.
    func launch(daemonPath: String, logPath: String? = nil) async -> DaemonLaunchOutcome {
        let answer = await runner.launchModeOutput(
            daemonPath: daemonPath, home: home, limit: DaemonLaunchMode.probeTimeLimit)
        let mode = answer.map(DaemonLaunchMode.init(outputLine:)) ?? .direct
        guard case .helper(let helperPath) = mode else {
            return launchDirect(daemonPath: daemonPath, logPath: logPath, fallbackReason: nil)
        }
        guard runner.isExecutableFile(atPath: helperPath) else {
            return launchDirect(daemonPath: daemonPath, logPath: logPath,
                                fallbackReason: "no helper at \(helperPath)")
        }
        let run = await runner.runHelperLaunch(
            helperPath: helperPath, daemonPath: daemonPath,
            logPath: logPath ?? Self.helperLogPath, limit: Self.helperLaunchLimit)
        if run.status == 0, let pid = Self.launchedPid(in: run.output) {
            return .helper(pid: pid)
        }
        return launchDirect(daemonPath: daemonPath, logPath: logPath,
                            fallbackReason: Self.fallbackReason(for: run))
    }

    private func launchDirect(daemonPath: String, logPath: String?,
                              fallbackReason: String?) -> DaemonLaunchOutcome {
        do {
            let pid = try runner.launchDirect(
                daemonPath: daemonPath, logPath: logPath, fallbackReason: fallbackReason)
            guard let fallbackReason else { return .direct(pid: pid) }
            return .fallback(pid: pid, reason: fallbackReason)
        } catch {
            guard let fallbackReason else { return .failed(error.localizedDescription) }
            return .failed("""
                TBD Server could not launch the daemon (\(fallbackReason)), and the direct \
                launch failed: \(error.localizedDescription)
                """)
        }
    }

    /// The pid `--launch` printed: one whole number above zero with no
    /// leading zero, after the trailing newlines a shell's `$(…)` strips.
    /// The shell's `_is_pid`.
    static func launchedPid(in output: String) -> Int32? {
        var text = Substring(output)
        while text.hasSuffix("\n") { text.removeLast() }
        guard let first = text.utf8.first, first != UInt8(ascii: "0"),
              text.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) })
        else { return nil }
        return Int32(text)
    }

    /// Why `--launch` gave no pid, in the shell's words.
    static func fallbackReason(for run: HelperLaunchRun) -> String {
        guard let status = run.status else {
            return "TBD Server did not finish within \(helperLaunchLimit.components.seconds)s"
        }
        if status != 0, let last = lastLine(of: run.errorOutput) {
            return last.hasPrefix(helperErrorPrefix) ? String(last.dropFirst(helperErrorPrefix.count)) : last
        }
        return "TBD Server printed no pid"
    }

    /// The last line holding anything but whitespace, as awk's `NF` reads it.
    private static func lastLine(of text: String) -> String? {
        text.split(whereSeparator: \.isNewline)
            .last { line in line.contains { !$0.isWhitespace } }
            .map(String.init)
    }
}

/// Runs the app's daemon launches for real.
///
/// Every run waits on `Process.terminationHandler` through a continuation,
/// never `waitUntilExit()`, so no thread blocks, and races the limit on the
/// injected clock. A child still running at the limit gets SIGKILL by its pid.
struct ProcessDaemonLaunchRunner: DaemonLaunchRunning {
    private let fenceParent: String
    private let baseEnvironment: @Sendable () -> [String: String]
    private let clock: any Clock<Duration>

    /// - Parameters:
    ///   - fenceParent: where the probe's fence directory is made. Short on
    ///     purpose: the probe's `TBD_SOCKET_PATH` sits two components below
    ///     it and must fit `sun_path`.
    ///   - baseEnvironment: the environment every child starts from.
    init(fenceParent: String = "/tmp",
         baseEnvironment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
         clock: any Clock<Duration> = ContinuousClock()) {
        self.fenceParent = fenceParent
        self.baseEnvironment = baseEnvironment
        self.clock = clock
    }

    /// Runs the probe fenced (`DaemonLaunchMode.fencedProbeEnvironment`), in
    /// a directory made for it and removed after it whatever the outcome, so a
    /// daemon binary from before `--launch-mode` serves harmlessly until the
    /// kill. A fence that cannot be made reads as nil, and the launch goes
    /// direct.
    func launchModeOutput(daemonPath: String, home: String, limit: Duration) async -> String? {
        guard let fence = Self.makeFence(in: fenceParent) else {
            daemonLauncherLogger.info(
                "launch-mode probe skipped: could not make a fence under \(fenceParent, privacy: .public)")
            return nil
        }
        defer { try? FileManager.default.removeItem(atPath: fence) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: daemonPath)
        process.arguments = DaemonLaunchMode.probeArguments(home: home)
        process.environment = DaemonLaunchMode.fencedProbeEnvironment(base: baseEnvironment(), fence: fence)
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        switch await BoundedChildRun.run(process, captureOutput: true, captureErrors: false,
                                         limit: limit, clock: clock) {
        case .finished(0, let output, _):
            return String(bytes: output, encoding: .utf8) ?? ""
        case .finished(let status, _, _):
            daemonLauncherLogger.info("launch-mode probe exited \(status, privacy: .public)")
            return nil
        case .cutOff:
            daemonLauncherLogger.info(
                "launch-mode probe did not finish within \(String(describing: limit), privacy: .public)")
            return nil
        case .spawnFailed(let message):
            daemonLauncherLogger.info("launch-mode probe could not start: \(message, privacy: .public)")
            return nil
        }
    }

    func isExecutableFile(atPath path: String) -> Bool {
        FileManager.default.isExecutableFile(atPath: path)
    }

    /// The environment passes through unchanged: TBD Server builds the
    /// daemon's from it, labels and all.
    func runHelperLaunch(helperPath: String, daemonPath: String, logPath: String,
                         limit: Duration) async -> HelperLaunchRun {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: helperPath)
        process.arguments = ["--launch", daemonPath, logPath]
        process.environment = baseEnvironment()
        process.standardInput = FileHandle.nullDevice
        switch await BoundedChildRun.run(process, captureOutput: true, captureErrors: true,
                                         limit: limit, clock: clock) {
        case .finished(let status, let output, let errorOutput):
            return HelperLaunchRun(status: status, output: String(bytes: output, encoding: .utf8) ?? "",
                                   errorOutput: String(bytes: errorOutput, encoding: .utf8)
                                       ?? String(bytes: errorOutput, encoding: .isoLatin1) ?? "")
        case .cutOff:
            return HelperLaunchRun(status: nil, output: "", errorOutput: "")
        case .spawnFailed(let message):
            return HelperLaunchRun(status: -1, output: "", errorOutput: message)
        }
    }

    func launchDirect(daemonPath: String, logPath: String?, fallbackReason: String?) throws -> Int32 {
        let process = Self.makeDirectProcess(
            daemonPath: daemonPath, fallbackReason: fallbackReason, logPath: logPath,
            environment: baseEnvironment())
        try process.run()
        return process.processIdentifier
    }

    /// `DaemonClient.makeDaemonProcess(executablePath:)` with `environment`
    /// always set: `environment` minus `TBD_LAUNCH_MODE`, `TBD_HELPER_VERSION`
    /// and `TBD_LAUNCH_FALLBACK_REASON`, plus `TBD_LAUNCH_FALLBACK_REASON=<reason>`
    /// when one is given. A daemon passes its environment on to what it
    /// starts, so a label left in place would describe some earlier launch.
    ///
    /// With a `logPath` naming a file that exists, stdout and stderr share
    /// one handle on it, opened for writing at its start without truncating;
    /// a file that does not exist leaves both on the null device.
    static func makeDirectProcess(daemonPath: String, fallbackReason: String?, logPath: String? = nil,
                                  environment: [String: String] = ProcessInfo.processInfo.environment) -> Process {
        let process = DaemonClient.makeDaemonProcess(executablePath: daemonPath)
        if let logPath, let log = FileHandle(forWritingAtPath: logPath) {
            process.standardOutput = log
            process.standardError = log
        }
        var environment = environment
        environment.removeValue(forKey: HelperLaunchEnvironment.mode)
        environment.removeValue(forKey: HelperLaunchEnvironment.helperVersion)
        environment.removeValue(forKey: HelperLaunchEnvironment.fallbackReason)
        if let fallbackReason {
            environment[HelperLaunchEnvironment.fallbackReason] = fallbackReason
        }
        process.environment = environment
        return process
    }

    /// `mkdtemp("<parent>/tbd-probe.XXXXXX")`, or nil.
    private static func makeFence(in parent: String) -> String? {
        var template = Array("\(parent)/tbd-probe.XXXXXX".utf8CString)
        return template.withUnsafeMutableBufferPointer { buffer -> String? in
            guard let base = buffer.baseAddress, mkdtemp(base) != nil else { return nil }
            return String(cString: base)
        }
    }
}

// MARK: - A child run under a time limit

/// One run of a `Process` to its exit or to a limit on a clock, whichever
/// comes first, collecting what it writes to the streams asked for.
private enum BoundedChildRun {
    enum Result {
        /// `status` is the exit status, or 128 plus the signal that ended it.
        case finished(status: Int32, output: Data, errorOutput: Data)
        /// Still running at the limit, and killed; or exited with a stream
        /// still held open by something it left behind.
        case cutOff
        case spawnFailed(String)
    }

    static func run(_ process: Process, captureOutput: Bool, captureErrors: Bool,
                    limit: Duration, clock: any Clock<Duration>) async -> Result {
        let exited = OneShotSignal()
        let streams = StreamCollector(openStreams: (captureOutput ? 1 : 0) + (captureErrors ? 1 : 0))
        let outputPipe = captureOutput ? Pipe() : nil
        let errorPipe = captureErrors ? Pipe() : nil
        if let outputPipe {
            process.standardOutput = outputPipe
            streams.drain(outputPipe.fileHandleForReading, into: .output)
        }
        if let errorPipe {
            process.standardError = errorPipe
            streams.drain(errorPipe.fileHandleForReading, into: .errorOutput)
        }
        process.terminationHandler = { _ in exited.fire() }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            outputPipe?.fileHandleForReading.readabilityHandler = nil
            errorPipe?.fileHandleForReading.readabilityHandler = nil
            return .spawnFailed(error.localizedDescription)
        }
        let pid = process.processIdentifier

        // Finished means exited with every stream at end of file. The limit
        // races it; a cancelled caller ends both.
        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await exited.wait()
                await streams.closed.wait()
                return !Task.isCancelled
            }
            group.addTask {
                do { try await clock.sleep(for: limit) } catch {}
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }

        if !finished {
            if process.isRunning {
                kill(pid, SIGKILL)
                // SIGKILL cannot be caught, so the exit follows; waiting for
                // it keeps the child from outliving the call.
                await exited.wait()
            }
            outputPipe?.fileHandleForReading.readabilityHandler = nil
            errorPipe?.fileHandleForReading.readabilityHandler = nil
            return .cutOff
        }
        let status = process.terminationReason == .exit
            ? process.terminationStatus : 128 + process.terminationStatus
        let (output, errorOutput) = streams.snapshot()
        return .finished(status: status, output: output, errorOutput: errorOutput)
    }
}

/// A one-shot event a task can await, and stop awaiting when cancelled.
private final class OneShotSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    func fire() {
        lock.lock()
        guard !fired else {
            lock.unlock()
            return
        }
        fired = true
        let pending = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        for waiter in pending { waiter.resume() }
    }

    /// Returns once `fire()` has run, or once the calling task is cancelled.
    func wait() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                // `Task.isCancelled` is already true when `onCancel` runs, so
                // a cancellation that came first is seen here.
                if fired || Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                waiters[id] = continuation
                lock.unlock()
            }
        } onCancel: {
            lock.lock()
            let waiter = waiters.removeValue(forKey: id)
            lock.unlock()
            waiter?.resume()
        }
    }
}

/// Collects a child's piped streams until each reaches end of file.
private final class StreamCollector: @unchecked Sendable {
    enum Stream { case output, errorOutput }

    /// Fires once every stream has reached end of file.
    let closed = OneShotSignal()
    private let lock = NSLock()
    private var output = Data()
    private var errorOutput = Data()
    private var openStreams: Int

    init(openStreams: Int) {
        self.openStreams = openStreams
        if openStreams == 0 { closed.fire() }
    }

    func drain(_ handle: FileHandle, into stream: Stream) {
        handle.readabilityHandler = { [self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                close()
            } else {
                append(data, to: stream)
            }
        }
    }

    func snapshot() -> (Data, Data) {
        lock.lock()
        defer { lock.unlock() }
        return (output, errorOutput)
    }

    private func append(_ data: Data, to stream: Stream) {
        lock.lock()
        defer { lock.unlock() }
        switch stream {
        case .output: output.append(data)
        case .errorOutput: errorOutput.append(data)
        }
    }

    private func close() {
        lock.lock()
        openStreams -= 1
        let allClosed = openStreams == 0
        lock.unlock()
        if allClosed { closed.fire() }
    }
}
