import Darwin
import Foundation
import os
import TBDKernel

/// How one `--launch` ended: the daemon's pid, or why the launcher should fall
/// back to a direct launch.
enum LaunchResult: Equatable {
    case launched(pid_t)
    case failed(String)
}

/// `TBD Server --launch`: submits the one-shot launchd job that starts the
/// daemon outside the launcher's coalition, and reports the daemon's pid.
///
/// The sequence is the spec's "Launch sequence" (`docs/specs/2026-11-22-
/// daemon-launch-helper-design.md`): write the job into a private launch
/// directory, `launchctl bootstrap` it, then wait for the `pid` file `--serve`
/// writes. At the pid deadline `--launch` tries to take the launch's `claim`
/// itself, so a late `--serve` and the launcher's direct fallback can never
/// both start a daemon. Once the directory exists, every failure boots the job
/// out at once and removes the directory; a success first waits for the job to
/// finish, because booting out a running job SIGTERMs its process.
///
/// The launchers give `--launch` 15 seconds. Every `launchctl` call is killed
/// at `launchctlTimeout`, and a success's wait for the job to finish shares
/// `jobFinishWait` with its bootout. So the longest run takes the bootstrap's
/// `launchctlTimeout`, `pidDeadline` and `claimedResultWait`, then
/// `jobFinishWait` on success or the bootout's `launchctlTimeout` on failure:
/// 14 seconds.
struct LaunchCommand: Sendable {
    /// How long `--serve` has to report the daemon's pid.
    static let pidDeadline: Duration = .seconds(5)
    /// How much longer `--launch` waits once `--serve` holds the claim.
    static let claimedResultWait: Duration = .seconds(5)
    /// How long a successful launch has to see the job's process exit and
    /// boot the job out. Past it the registration is left to `OrphanGC`.
    static let jobFinishWait: Duration = .seconds(2)
    /// How long one `launchctl` call may run before it is killed.
    static let launchctlTimeout: Duration = .seconds(2)
    static let pollInterval: Duration = .milliseconds(20)

    private static let logger = Logger(subsystem: "com.tbd.server", category: "launch")

    let daemonPath: String
    let logPath: String
    let environment: [String: String]
    let helperExecutable: String
    let processContext: JobPlist.ProcessContext
    let labelPrefix: String
    let userID: uid_t
    let launchctl: any LaunchctlRunning
    let disclaimAvailable: @Sendable () -> Bool
    let bootOutOnSuccess: Bool
    let clock: any Clock<Duration>

    /// - Parameters:
    ///   - environment: the launcher's environment. It locates `TBD_HOME` and
    ///     becomes the job's environment.
    ///   - processContext: the launcher's working directory, umask and file
    ///     limits. `main` reads them with `JobPlist.currentProcessContext()`;
    ///     a test passes fixed values, since reading the umask sets it.
    ///   - bootOutOnSuccess: false leaves a successful job registered, with no
    ///     `print` and no `bootout`. Only the live launchd tests pass it.
    init(daemonPath: String, logPath: String, environment: [String: String], helperExecutable: String,
         processContext: JobPlist.ProcessContext,
         labelPrefix: String = HelperLaunchJob.daemonLabelPrefix, userID: uid_t = getuid(),
         launchctl: any LaunchctlRunning = SystemLaunchctl(timeout: LaunchCommand.launchctlTimeout),
         disclaimAvailable: @escaping @Sendable () -> Bool = { HelperSpawn.disclaimIsAvailable },
         bootOutOnSuccess: Bool = true,
         clock: any Clock<Duration> = ContinuousClock()) {
        self.daemonPath = daemonPath
        self.logPath = logPath
        self.environment = environment
        self.helperExecutable = helperExecutable
        self.processContext = processContext
        self.labelPrefix = labelPrefix
        self.userID = userID
        self.launchctl = launchctl
        self.disclaimAvailable = disclaimAvailable
        self.bootOutOnSuccess = bootOutOnSuccess
        self.clock = clock
    }

    /// Whether `launchctl print gui/<uid>/<label>` says the job has no running process: exit 0, and
    /// the first line whose trimmed text begins "state = " is exactly "state = not running".
    /// Anything else, a non-zero exit included, reads as still running.
    ///
    /// Only the first such line counts: a running job's nested endpoint
    /// sections print `state = active` lines of their own further down.
    static func jobHasFinished(_ result: LaunchctlResult) -> Bool {
        guard result.status == 0 else { return false }
        for line in result.output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("state = ") {
                return trimmed == "state = not running"
            }
        }
        return false
    }

    func run() async -> LaunchResult {
        let result = await launch()
        switch result {
        case .launched(let pid):
            Self.logger.info("launched the daemon, pid \(pid, privacy: .public)")
        case .failed(let reason):
            Self.logger.error("launch failed: \(reason, privacy: .public)")
        }
        return result
    }

    // MARK: - The sequence

    private func launch() async -> LaunchResult {
        // `--job` cannot start `--serve` without it, and nothing has been
        // created yet that would need undoing.
        guard disclaimAvailable() else {
            return .failed("\(HelperSpawn.disclaimSymbol) is unavailable")
        }

        // Held until this returns. `OrphanGC` takes the lock exclusively before
        // it reclaims a version directory, so under it the check below cannot
        // go stale.
        let lockFD: Int32
        switch Self.takeSharedVersionsLock(at: KernelPaths.helperVersionsLock(environment: environment)) {
        case .held(let fd):
            lockFD = fd
        case .failed(let reason):
            return .failed(reason)
        }
        defer { close(lockFD) }

        // Never created here: the install reads its presence. A missing one was
        // reclaimed after the launcher started this binary.
        let versionDirectory = KernelPaths.helperVersionDir(version: HelperVersion.current, environment: environment)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: versionDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            return .failed(Self.versionDirectoryGone)
        }
        touchLastUsedStamp()

        let launchID = UUID()
        let directory: URL
        do {
            directory = try LaunchDirectory.create(id: launchID, in: KernelPaths.helperLaunchesDir(environment: environment))
        } catch {
            return .failed(error.localizedDescription)
        }
        let job = JobPlist.make(
            launchID: launchID, labelPrefix: labelPrefix, helperExecutable: helperExecutable,
            launchDirectory: directory.path, daemonPath: daemonPath, logPath: logPath,
            launcherEnvironment: environment, helperVersion: HelperVersion.current,
            workingDirectory: processContext.workingDirectory, umask: processContext.umask,
            fileLimits: (soft: processContext.softFileLimit, hard: processContext.hardFileLimit))

        let result = await submit(job, in: directory)
        await finish(result, label: job.label, directory: directory)
        return result
    }

    /// Writes and bootstraps the job, then waits for its result or takes the claim.
    private func submit(_ job: JobPlist, in directory: URL) async -> LaunchResult {
        let plistPath = directory.appendingPathComponent(HelperLaunchJob.jobPlistName)
        do {
            try LaunchDirectory.writeJobPlist(try job.xmlData(), in: directory)
        } catch {
            return .failed("could not write the job plist: \(error.localizedDescription)")
        }

        let bootstrap = await launchctl.run(["bootstrap", HelperLaunchJob.domain(userID: userID), plistPath.path])
        guard bootstrap.status == 0 else {
            return await failBootstrap(bootstrap, in: directory)
        }

        if case .reported(let result) = await waitForResult(in: directory, within: Self.pidDeadline) {
            return result
        }

        switch LaunchDirectory.claim(in: directory) {
        case .claimed:
            // `--serve` can no longer claim it, so no daemon starts from this launch.
            return .failed("the daemon's pid did not arrive within \(Self.seconds(Self.pidDeadline)) seconds")
        case .directoryGone:
            return .failed("the launch directory disappeared")
        case .alreadyClaimed:
            break
        case .failed(let reason):
            // Neither side can be shown to hold it. Treated as held, so a daemon
            // that may be starting is never raced by a fallback early.
            Self.logger.error("could not take the launch claim, waiting as if TBD Server held it: \(reason, privacy: .public)")
        }

        if case .reported(let result) = await waitForResult(in: directory, within: Self.claimedResultWait) {
            return result
        }
        return .failed("TBD Server claimed the launch but reported no result within a further "
            + "\(Self.seconds(Self.claimedResultWait)) seconds")
    }

    /// A bootstrap that failed or was killed. A killed one may have reached
    /// launchd, so `--launch` takes the claim before it fails: a `--serve`
    /// that claimed first is spawning the daemon, and gets the further wait.
    private func failBootstrap(_ bootstrap: LaunchctlResult, in directory: URL) async -> LaunchResult {
        let reason = Self.bootstrapFailure(bootstrap)
        switch LaunchDirectory.claim(in: directory) {
        case .claimed, .directoryGone:
            return .failed(reason)
        case .alreadyClaimed:
            break
        case .failed(let claimFailure):
            Self.logger.error("could not take the launch claim, waiting as if TBD Server held it: \(claimFailure, privacy: .public)")
        }
        if case .reported(let result) = await waitForResult(in: directory, within: Self.claimedResultWait) {
            return result
        }
        return .failed("\(reason), and TBD Server claimed the launch but reported no result within "
            + "\(Self.seconds(Self.claimedResultWait)) seconds")
    }

    /// Success waits for the job to finish before booting it out; failure boots
    /// it out at once. Either way the launch directory goes.
    private func finish(_ result: LaunchResult, label: String, directory: URL) async {
        let target = HelperLaunchJob.serviceTarget(label: label, userID: userID)
        switch result {
        case .launched:
            if bootOutOnSuccess {
                switch await bootOutOnceFinished(target: target) {
                case .bootedOut:
                    break
                case .stillRunning:
                    // Booting out a running job would SIGTERM `--job`; OrphanGC
                    // boots the registration out once it is not running.
                    Self.logger.info("\(label, privacy: .public) still running after the finish wait; leaving it registered")
                case .bootoutUnfinished:
                    Self.logger.info("\(label, privacy: .public): the bootout did not finish within the finish wait; OrphanGC boots out what it left")
                }
            }
        case .failed:
            // Nothing from a failed launch should keep running, and the launcher
            // is about to start the daemon directly.
            _ = await launchctl.run(["bootout", target])
        }
        do {
            try FileManager.default.removeItem(at: directory)
        } catch {
            Self.logger.error("could not remove \(directory.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Races

    private enum Wait: Sendable {
        case reported(LaunchResult)
        case timedOut
    }

    /// Polls the `pid` file every `pollInterval`, raced against `limit`.
    ///
    /// When the limit wins, the file is read once more before the wait times
    /// out: a result written while the poll slept its last interval is a
    /// result, not a timeout, and reporting it as one would send the launcher
    /// to a direct launch beside a daemon that is starting.
    private func waitForResult(in directory: URL, within limit: Duration) async -> Wait {
        let first = await withTaskGroup(of: Wait.self) { group in
            group.addTask { await pollForResult(in: directory) }
            group.addTask {
                try? await clock.sleep(for: limit)
                return .timedOut
            }
            let first = await group.next() ?? .timedOut
            group.cancelAll()
            return first
        }
        if case .timedOut = first, let result = Self.readResult(in: directory) {
            return .reported(result)
        }
        return first
    }

    /// The launch's result, if the `pid` file holds one.
    private static func readResult(in directory: URL) -> LaunchResult? {
        switch LaunchDirectory.readPid(in: directory) {
        case .pid(let pid):
            return .launched(pid)
        case .error(let reason):
            return .failed(reason)
        case .malformed, nil:
            return nil
        }
    }

    private func pollForResult(in directory: URL) async -> Wait {
        while true {
            if let result = Self.readResult(in: directory) {
                return .reported(result)
            }
            do {
                try await clock.sleep(for: Self.pollInterval)
            } catch {
                return .timedOut
            }
        }
    }

    private enum FinishWait: Sendable {
        case bootedOut
        case stillRunning
        case bootoutUnfinished
    }

    /// Asks launchd every `pollInterval` whether the job's process has exited,
    /// and boots the job out once it has, all raced against `jobFinishWait`.
    /// The race's cancellation kills a `launchctl` still running at the
    /// deadline, so the wait ends there.
    private func bootOutOnceFinished(target: String) async -> FinishWait {
        let progress = FinishProgress()
        return await withTaskGroup(of: FinishWait?.self) { group in
            group.addTask {
                while true {
                    if Self.jobHasFinished(await launchctl.run(["print", target])) { break }
                    do {
                        try await clock.sleep(for: Self.pollInterval)
                    } catch {
                        return nil
                    }
                }
                progress.markFinished()
                _ = await launchctl.run(["bootout", target])
                return Task.isCancelled ? nil : .bootedOut
            }
            group.addTask {
                try? await clock.sleep(for: Self.jobFinishWait)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if let first { return first }
            return progress.finished ? .bootoutUnfinished : .stillRunning
        }
    }

    // MARK: - The versions lock and the stamp

    static let versionDirectoryGone = "the helper version directory is gone"

    private enum VersionsLock {
        case held(Int32)
        case failed(String)
    }

    /// Opens `versions.lock`, creating it at `0600` when absent, and takes
    /// `flock(LOCK_SH)` on it. The file is never removed, so no lock is ever
    /// taken on an unlinked file.
    private static func takeSharedVersionsLock(at url: URL) -> VersionsLock {
        let path = url.path
        var fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, LaunchDirectory.fileMode)
        if fd >= 0 {
            // Only the creator sets the mode. A failure leaves a lock that
            // still works through this descriptor.
            _ = fchmod(fd, LaunchDirectory.fileMode)
        } else if errno == EEXIST {
            fd = open(path, O_RDONLY | O_CLOEXEC)
        }
        guard fd >= 0 else {
            let code = errno
            // ENOENT here means the helper directory itself is gone, and the
            // version directory inside it with it.
            if code == ENOENT { return .failed(versionDirectoryGone) }
            return .failed(LaunchDirectoryError("open", path, errno: code).message)
        }
        while flock(fd, LOCK_SH) != 0 {
            let code = errno
            if code == EINTR { continue }
            close(fd)
            return .failed(LaunchDirectoryError("lock", path, errno: code).message)
        }
        return .held(fd)
    }

    /// Sets `last-used` to now, creating it when absent. A failure is logged,
    /// not fatal: the stamp only keeps `OrphanGC` from reclaiming a version
    /// that is still in use now and then.
    private func touchLastUsedStamp() {
        let path = KernelPaths.helperLastUsedStamp(version: HelperVersion.current, environment: environment).path
        let fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            let code = errno
            Self.logger.error("could not open \(path, privacy: .public): \(String(cString: strerror(code)), privacy: .public)")
            return
        }
        defer { close(fd) }
        if futimens(fd, nil) != 0 {
            let code = errno
            Self.logger.error("could not touch \(path, privacy: .public): \(String(cString: strerror(code)), privacy: .public)")
        }
    }

    // MARK: - Reasons

    /// `launchctl bootstrap failed (exit <n>): <first line of stderr>`, or
    /// `launchctl bootstrap did not finish within <n> seconds` for a run
    /// killed at its limit.
    static func bootstrapFailure(_ result: LaunchctlResult) -> String {
        let firstLine = result.errorOutput
            .split(whereSeparator: \.isNewline)
            .lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        if result.wasCutOff {
            return "launchctl bootstrap \(firstLine ?? "did not finish")"
        }
        guard let firstLine else { return "launchctl bootstrap failed (exit \(result.status))" }
        return "launchctl bootstrap failed (exit \(result.status)): \(firstLine)"
    }

    private static func seconds(_ duration: Duration) -> Int64 {
        duration.components.seconds
    }
}

/// Whether the finish wait saw the job's process exit, read once the race
/// that sets it has ended.
private final class FinishProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var sawFinish = false

    func markFinished() {
        lock.lock()
        sawFinish = true
        lock.unlock()
    }

    var finished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return sawFinish
    }
}
