import Darwin
import Foundation
import os
import TBDKernel

/// How `--serve`'s start ended.
enum ServeStart: Equatable {
    /// The daemon is running with this pid. The pid has been reported where
    /// that was possible: when its write fails the daemon runs unreported,
    /// `--launch` gives up at its deadline, and the launcher falls back.
    case spawned(pid_t)
    /// `--launch` gave this launch up before `--serve` could claim it, so
    /// nothing was opened or spawned.
    case notClaimed
    /// Nothing is running from this launch; the reason has been reported as
    /// `error: <reason>` where that was possible.
    case failed(String)
}

/// Spawns the daemon with `logFD` as its stdout and stderr.
typealias DaemonSpawner = (_ daemonPath: String, _ logFD: Int32) -> Result<pid_t, HelperSpawnFailure>

/// How long `--serve` lives: until nothing but itself is left in its coalition.
///
/// Parentage cannot answer this. Holders outlive their daemon across handovers
/// and re-parent to launchd, but they stay in the coalition, and so does
/// anything an agent left running. Each still has `--serve` as its responsible
/// process, so `--serve` stays for as long as any of them does.
struct ServeLifetime: Sendable {
    static let pollInterval: Duration = .seconds(30)

    private static let logger = Logger(subsystem: "com.tbd.server", category: "serve")

    private let otherMembers: @Sendable () -> CoalitionScan
    private let clock: any Clock<Duration>

    /// - Parameter otherMembers: a scan of `--serve`'s coalition, which names
    ///   the other processes in it or gives no answer.
    init(otherMembers: @escaping @Sendable () -> CoalitionScan, clock: any Clock<Duration> = ContinuousClock()) {
        self.otherMembers = otherMembers
        self.clock = clock
    }

    /// Sleeps `pollInterval`, then lists the coalition, and returns once two
    /// listings in a row find no other member. It never decides before the
    /// first interval has passed, and a listing that gives no answer keeps it
    /// waiting.
    ///
    /// The pid list and each pid's coalition are separate reads, so a member
    /// can start a child after the pid list is taken and exit before its own
    /// read. The child is in the coalition and not in the pid list, so such a
    /// listing gives no answer (`CoalitionScan.lostProcess`) rather than an
    /// empty one. The second listing, begun once the first has ended, covers
    /// the one case a listing cannot detect: a member that starts a child and
    /// exits, and whose pid a new process takes, all before its read. The
    /// read then finds the new process, and the child is in the second pid
    /// list.
    func waitUntilAlone() async {
        while true {
            do {
                try await clock.sleep(for: Self.pollInterval)
            } catch {
                // Only cancellation ends a sleep early, and nothing in
                // `--serve` cancels this; returning keeps a cancelled wait
                // from spinning.
                return
            }
            switch otherMembers() {
            case .members(let members) where members.isEmpty:
                break
            case .members(let members):
                Self.logger.debug("\(members.count, privacy: .public) other coalition members remain")
                continue
            case .lostProcess(let pid):
                Self.logger.debug("""
                    pid \(pid, privacy: .public) exited during the listing, which may have missed a process \
                    it started; staying
                    """)
                continue
            case .failed:
                Self.logger.error("could not list the coalition; staying")
                continue
            }
            switch otherMembers() {
            case .members(let members) where members.isEmpty:
                return
            case .members(let members):
                Self.logger.debug("""
                    a second listing found \(members.count, privacy: .public) other coalition members; staying
                    """)
            case .lostProcess(let pid):
                Self.logger.debug("""
                    pid \(pid, privacy: .public) exited during the second listing, which may have missed a \
                    process it started; staying
                    """)
            case .failed:
                Self.logger.error("could not list the coalition again to confirm it is empty; staying")
            }
        }
    }
}

/// `TBD Server --serve`: the daemon's parent and the sessions' privacy
/// identity (spec, "Launch sequence" step 5 and "Lifetime of `--serve`").
///
/// It claims the launch first, so a `--launch` that has given up and a late
/// `--serve` can never both lead to a daemon. Having claimed it, it opens the
/// log, spawns the daemon, and reports the pid or the failure. It then reaps
/// the daemon and lives until its coalition holds nothing but itself.
///
/// It handles no signals: launchers stop a daemon by the daemon's own pid,
/// and a SIGTERM to `--serve` ends only `--serve`.
enum ServeCommand {
    private static let logger = Logger(subsystem: "com.tbd.server", category: "serve")

    /// Where `waitpid` blocks for the daemon's whole life.
    private static let reapQueue = DispatchQueue(label: "com.tbd.server.serve.reap")

    /// Claim, open the log, spawn, report.
    ///
    /// - Parameter spawn: defaults to `HelperSpawn.spawn` with this process's
    ///   environment, no arguments, and neither a new session nor a disclaim:
    ///   the daemon belongs to `--serve`'s session and has `--serve` as its
    ///   responsible process.
    static func start(launchDirectory: URL, daemonPath: String, logPath: String,
                      spawn: DaemonSpawner = spawnDaemon) -> ServeStart {
        switch LaunchDirectory.claim(in: launchDirectory) {
        case .claimed:
            break
        case .alreadyClaimed, .directoryGone:
            return .notClaimed
        case .failed(let reason):
            return fail(reason, launchDirectory: launchDirectory)
        }

        // `>>` in a shell: create or append, 0644 under the umask. A spawn
        // that fails leaves the last daemon's output in place; launchers that
        // want a fresh log rotate it before they launch.
        let logFD = open(logPath, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        guard logFD >= 0 else {
            let code = errno
            return fail("could not open \(logPath): \(String(cString: strerror(code)))", launchDirectory: launchDirectory)
        }
        // The daemon holds its own copies on 1 and 2.
        defer { close(logFD) }

        switch spawn(daemonPath, logFD) {
        case .failure(let failure):
            return fail(failure.reason, launchDirectory: launchDirectory)
        case .success(let pid):
            do {
                try LaunchDirectory.writePid(pid, in: launchDirectory)
            } catch {
                // The daemon is running whatever happens here, so `--serve`
                // still stays as its responsible process. `--launch` reports
                // its own deadline and the launcher falls back; the pid-file
                // gate lets one of the two daemons past.
                logger.error("""
                    could not report daemon pid \(pid, privacy: .public): \
                    \(error.localizedDescription, privacy: .public)
                    """)
            }
            return .spawned(pid)
        }
    }

    /// `start`, then reap the daemon and live until alone. Exit status: 0 when
    /// the launch was not this `--serve`'s to start or once it is alone, 1 when
    /// the start failed.
    static func run(launchDirectory: String, daemonPath: String, logPath: String) async -> Int32 {
        let directory = URL(fileURLWithPath: launchDirectory, isDirectory: true)
        switch start(launchDirectory: directory, daemonPath: daemonPath, logPath: logPath) {
        case .notClaimed:
            logger.info("""
                launch \(directory.lastPathComponent, privacy: .public) was given up before --serve \
                could claim it; spawning nothing
                """)
            return 0
        case .failed:
            // `start` has logged and reported the reason.
            return 1
        case .spawned(let pid):
            logger.info("spawned the daemon, pid \(pid, privacy: .public)")
            reap(pid)
            await ServeLifetime(otherMembers: {
                ProcessCoalition.otherMembers(ofCoalitionOf: getpid())
            }).waitUntilAlone()
            logger.info("nothing else is left in the coalition; exiting")
            return 0
        }
    }

    /// `exited <code>`, or `killed by signal <n>`, for a `waitpid` status.
    static func describe(waitStatus status: Int32) -> String {
        // WIFEXITED, WEXITSTATUS and WTERMSIG are macros Swift does not import.
        let low = status & 0o177
        if low == 0 {
            return "exited \((status >> 8) & 0xff)"
        }
        if low != 0o177 {
            return "killed by signal \(low)"
        }
        return "stopped, wait status \(status)"
    }

    /// The default `DaemonSpawner`.
    static func spawnDaemon(_ daemonPath: String, _ logFD: Int32) -> Result<pid_t, HelperSpawnFailure> {
        HelperSpawn.spawn(path: daemonPath, arguments: [], environment: ProcessInfo.processInfo.environment,
                          outputFD: logFD,
                          options: HelperSpawn.Options(newSession: false, disclaimResponsibility: false))
    }

    // MARK: - Private

    /// Logs `reason`, writes it as `error: <reason>` if it can, and returns
    /// `.failed(reason)`.
    private static func fail(_ reason: String, launchDirectory: URL) -> ServeStart {
        logger.error("--serve failed: \(reason, privacy: .public)")
        do {
            try LaunchDirectory.writeError(reason, in: launchDirectory)
        } catch {
            logger.error("could not report the failure: \(error.localizedDescription, privacy: .public)")
        }
        return .failed(reason)
    }

    /// Waits for the daemon on a queue of its own and logs how it ended, so a
    /// crash leaves a record and no zombie.
    private static func reap(_ pid: pid_t) {
        reapQueue.async {
            var status: Int32 = 0
            while true {
                if waitpid(pid, &status, 0) == pid {
                    Self.logger.info("daemon \(pid, privacy: .public) \(Self.describe(waitStatus: status), privacy: .public)")
                    return
                }
                let code = errno
                if code == EINTR { continue }
                Self.logger.error("""
                    waitpid \(pid, privacy: .public) failed: \(String(cString: strerror(code)), privacy: .public)
                    """)
                return
            }
        }
    }
}
